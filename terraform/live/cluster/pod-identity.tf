# One IAM role per service that touches AWS, each allowed only its own queue
# and its own secret, plus publishing to the topic for the services that
# publish (DECISIONS 76). EKS Pod Identity hands a pod its role by namespace
# and service account; no OIDC provider, no keys.
#
#   service        publishes  its queue  its db secret
#   catalog            yes                   yes
#   orders             yes       yes         yes
#   inventory          yes       yes         yes
#   payments           yes       yes         yes
#   fulfillment        yes       yes         yes
#   notifications               yes
#   scheduler                                yes
#
# gateway and web touch nothing in AWS and get no role.

locals {
  publishers = toset(["catalog", "orders", "inventory", "payments", "fulfillment"])

  pod_roles = toset(["catalog", "orders", "inventory", "payments", "fulfillment", "notifications", "scheduler"])
}

data "aws_iam_policy_document" "pod_trust" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]

    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "pod" {
  for_each = local.pod_roles

  dynamic "statement" {
    for_each = contains(local.publishers, each.key) ? [1] : []
    content {
      # The topic's AWS-managed key (alias/aws/sns) lets any principal in the
      # account use it through SNS, so no KMS permission is needed here.
      sid       = "PublishEvents"
      actions   = ["sns:Publish"]
      resources = [aws_sns_topic.events.arn]
    }
  }

  # GetQueueAttributes is not called by the code; KEDA reads queue depth
  # through it in Phase 5.
  dynamic "statement" {
    for_each = contains(keys(local.subscriptions), each.key) ? [1] : []
    content {
      sid = "ConsumeOwnQueue"
      actions = [
        "sqs:ReceiveMessage",
        "sqs:DeleteMessage",
        "sqs:ChangeMessageVisibility",
        "sqs:GetQueueAttributes",
      ]
      resources = [aws_sqs_queue.events[each.key].arn]
    }
  }

  dynamic "statement" {
    for_each = contains(local.db_services, each.key) ? [1] : []
    content {
      sid       = "ReadOwnDatabaseSecret"
      actions   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
      resources = [aws_secretsmanager_secret.db[each.key].arn]
    }
  }
}

resource "aws_iam_role" "pod" {
  for_each = local.pod_roles

  name               = "ticketdrop-pod-${each.key}"
  description        = "EKS Pod Identity: ticketdrop/${each.key}"
  assume_role_policy = data.aws_iam_policy_document.pod_trust.json
}

resource "aws_iam_role_policy" "pod" {
  for_each = local.pod_roles

  name   = each.key
  role   = aws_iam_role.pod[each.key].id
  policy = data.aws_iam_policy_document.pod[each.key].json
}

resource "aws_eks_pod_identity_association" "pod" {
  for_each = local.pod_roles

  cluster_name    = module.eks.cluster_name
  namespace       = "ticketdrop"
  service_account = each.key
  role_arn        = aws_iam_role.pod[each.key].arn
}

# Two controllers Argo CD installs for Postgres on EKS (Phase 6 step 3), each
# with a role of its own, handed out the same way:
#
#   controller           namespace/service account                may
#   aws-ebs-csi-driver   kube-system/ebs-csi-controller-sa         make, attach and delete EBS volumes
#   external-secrets     external-secrets/external-secrets         read the six database secrets
#
# The EBS CSI driver gets AWS's managed policy, which the driver's own docs
# name. Its volumes are encrypted with the account's aws/ebs key, which EBS
# uses on the driver's behalf, so no KMS permission is added.
resource "aws_iam_role" "ebs_csi" {
  name               = "ticketdrop-ebs-csi"
  description        = "EKS Pod Identity: kube-system/ebs-csi-controller-sa"
  assume_role_policy = data.aws_iam_policy_document.pod_trust.json
}

resource "aws_iam_role_policy_attachment" "ebs_csi" {
  role       = aws_iam_role.ebs_csi.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}

resource "aws_eks_pod_identity_association" "ebs_csi" {
  cluster_name    = module.eks.cluster_name
  namespace       = "kube-system"
  service_account = "ebs-csi-controller-sa"
  role_arn        = aws_iam_role.ebs_csi.arn
}

# External Secrets copies the six database secrets into the cluster
# (DECISIONS 83): pg-<svc> in data for CloudNativePG, and <svc>-db in
# ticketdrop for the services. One role reads all six and nothing else. The
# secrets use the AWS-managed key (aws/secretsmanager), which Secrets Manager
# uses on the caller's behalf, so no KMS permission is added.
data "aws_iam_policy_document" "external_secrets" {
  statement {
    sid       = "ReadDatabaseSecrets"
    actions   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
    resources = [for s in aws_secretsmanager_secret.db : s.arn]
  }
}

resource "aws_iam_role" "external_secrets" {
  name               = "ticketdrop-external-secrets"
  description        = "EKS Pod Identity: external-secrets/external-secrets"
  assume_role_policy = data.aws_iam_policy_document.pod_trust.json
}

resource "aws_iam_role_policy" "external_secrets" {
  name   = "external-secrets"
  role   = aws_iam_role.external_secrets.id
  policy = data.aws_iam_policy_document.external_secrets.json
}

resource "aws_eks_pod_identity_association" "external_secrets" {
  cluster_name    = module.eks.cluster_name
  namespace       = "external-secrets"
  service_account = "external-secrets"
  role_arn        = aws_iam_role.external_secrets.arn
}

# KEDA's operator reads each queue's depth to decide how many pods to run.
# It signs those calls as itself, not as the service (entry 54), so it gets
# a role of its own: GetQueueAttributes on the five queues, nothing else.
data "aws_iam_policy_document" "keda" {
  statement {
    sid       = "ReadQueueDepth"
    actions   = ["sqs:GetQueueAttributes"]
    resources = [for q in aws_sqs_queue.events : q.arn] # the five <svc>-events queues
  }
}

resource "aws_iam_role" "keda" {
  name               = "ticketdrop-keda"
  description        = "EKS Pod Identity: keda/keda-operator"
  assume_role_policy = data.aws_iam_policy_document.pod_trust.json # pods.eks.amazonaws.com, as for the others
}

resource "aws_iam_role_policy" "keda" {
  name   = "keda"
  role   = aws_iam_role.keda.id
  policy = data.aws_iam_policy_document.keda.json
}

# Pod Identity hands the role to the pod running as keda/keda-operator.
resource "aws_eks_pod_identity_association" "keda" {
  cluster_name    = module.eks.cluster_name
  namespace       = "keda"
  service_account = "keda-operator"
  role_arn        = aws_iam_role.keda.arn
}

# YACE reads the queues' metrics from CloudWatch for the dashboards and alerts
# (Phase 7). It finds the queues by their Project tag, then asks CloudWatch
# for their numbers. None of the three calls can be narrowed to a resource:
# CloudWatch metrics and the tagging API have no ARNs. They read metrics and
# tags, and change nothing.
data "aws_iam_policy_document" "yace" {
  statement {
    sid       = "ReadMetrics"
    actions   = ["cloudwatch:GetMetricData", "cloudwatch:ListMetrics"]
    resources = ["*"]
  }

  statement {
    sid       = "FindQueuesByTag"
    actions   = ["tag:GetResources"]
    resources = ["*"]
  }
}

resource "aws_iam_role" "yace" {
  name               = "ticketdrop-yace"
  description        = "EKS Pod Identity: monitoring/yace"
  assume_role_policy = data.aws_iam_policy_document.pod_trust.json
}

resource "aws_iam_role_policy" "yace" {
  name   = "yace"
  role   = aws_iam_role.yace.id
  policy = data.aws_iam_policy_document.yace.json
}

# The service account is named in ticketdrop-gitops,
# platform/yace/values.yaml (fullnameOverride).
resource "aws_eks_pod_identity_association" "yace" {
  cluster_name    = module.eks.cluster_name
  namespace       = "monitoring"
  service_account = "yace"
  role_arn        = aws_iam_role.yace.arn
}
