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
