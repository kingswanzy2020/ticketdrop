# The AWS side of the front door (Phase 5 step 4, DECISIONS 82): a role for
# each of the three controllers Argo CD installs, handed to its pod by EKS Pod
# Identity like the services' roles (pod-identity.tf).
#
#   controller                    namespace/service account                       may
#   aws-load-balancer-controller   kube-system/aws-load-balancer-controller    make the NLB for Traefik's Service
#   cert-manager                   cert-manager/cert-manager                    write _acme-challenge TXT records
#   external-dns                   external-dns/external-dns                    write the routes' records
#
# The zone is foundation's (dns.tf), read here by name: this layer reads
# nothing else from foundation.

data "aws_route53_zone" "main" {
  name         = "kahmedt.com"
  private_zone = false
}

# The controller's own policy, copied unchanged from its repo at the pinned
# version: docs/install/iam_policy.json at v3.6.3. A new chart version means a
# new copy, compared with this one before it replaces it.
resource "aws_iam_role" "aws_load_balancer_controller" {
  name               = "ticketdrop-aws-load-balancer-controller"
  description        = "EKS Pod Identity: kube-system/aws-load-balancer-controller"
  assume_role_policy = data.aws_iam_policy_document.pod_trust.json
}

resource "aws_iam_role_policy" "aws_load_balancer_controller" {
  name   = "aws-load-balancer-controller"
  role   = aws_iam_role.aws_load_balancer_controller.id
  policy = file("${path.module}/policies/aws-load-balancer-controller-v3.6.3.json")
}

resource "aws_eks_pod_identity_association" "aws_load_balancer_controller" {
  cluster_name    = module.eks.cluster_name
  namespace       = "kube-system"
  service_account = "aws-load-balancer-controller"
  role_arn        = aws_iam_role.aws_load_balancer_controller.arn
}

# cert-manager proves the domain by DNS-01: a TXT record at
# _acme-challenge.<name>, removed once Let's Encrypt has seen it. Only TXT, and
# only under that name.
data "aws_iam_policy_document" "cert_manager" {
  statement {
    sid       = "SeeItsChangesApplied"
    actions   = ["route53:GetChange"]
    resources = ["arn:aws:route53:::change/*"]
  }

  statement {
    sid       = "FindTheZone"
    actions   = ["route53:ListHostedZonesByName"]
    resources = ["*"]
  }

  statement {
    sid       = "ChallengeRecordsOnly"
    actions   = ["route53:ChangeResourceRecordSets"]
    resources = [data.aws_route53_zone.main.arn]

    condition {
      test     = "ForAllValues:StringEquals"
      variable = "route53:ChangeResourceRecordSetsRecordTypes"
      values   = ["TXT"]
    }
    condition {
      test     = "ForAllValues:StringLike"
      variable = "route53:ChangeResourceRecordSetsNormalizedRecordNames"
      values   = ["_acme-challenge.*"]
    }
  }

  statement {
    sid       = "ReadTheZone"
    actions   = ["route53:ListResourceRecordSets"]
    resources = [data.aws_route53_zone.main.arn]
  }
}

resource "aws_iam_role" "cert_manager" {
  name               = "ticketdrop-cert-manager"
  description        = "EKS Pod Identity: cert-manager/cert-manager"
  assume_role_policy = data.aws_iam_policy_document.pod_trust.json
}

resource "aws_iam_role_policy" "cert_manager" {
  name   = "cert-manager"
  role   = aws_iam_role.cert_manager.id
  policy = data.aws_iam_policy_document.cert_manager.json
}

resource "aws_eks_pod_identity_association" "cert_manager" {
  cluster_name    = module.eks.cluster_name
  namespace       = "cert-manager"
  service_account = "cert-manager"
  role_arn        = aws_iam_role.cert_manager.arn
}

# external-dns writes an alias A record per route hostname, and a TXT record
# beside each that marks it as its own (registry txt, owner ticketdrop), so it
# deletes only what it made.
data "aws_iam_policy_document" "external_dns" {
  statement {
    sid       = "FindTheZones"
    actions   = ["route53:ListHostedZones"]
    resources = ["*"]
  }

  statement {
    sid       = "ReadItsZone"
    actions   = ["route53:ListResourceRecordSets", "route53:ListTagsForResources"]
    resources = [data.aws_route53_zone.main.arn]
  }

  statement {
    sid       = "WriteAddressAndOwnerRecordsOnly"
    actions   = ["route53:ChangeResourceRecordSets"]
    resources = [data.aws_route53_zone.main.arn]

    condition {
      test     = "ForAllValues:StringEquals"
      variable = "route53:ChangeResourceRecordSetsRecordTypes"
      values   = ["A", "AAAA", "TXT"]
    }
  }
}

resource "aws_iam_role" "external_dns" {
  name               = "ticketdrop-external-dns"
  description        = "EKS Pod Identity: external-dns/external-dns"
  assume_role_policy = data.aws_iam_policy_document.pod_trust.json
}

resource "aws_iam_role_policy" "external_dns" {
  name   = "external-dns"
  role   = aws_iam_role.external_dns.id
  policy = data.aws_iam_policy_document.external_dns.json
}

resource "aws_eks_pod_identity_association" "external_dns" {
  cluster_name    = module.eks.cluster_name
  namespace       = "external-dns"
  service_account = "external-dns"
  role_arn        = aws_iam_role.external_dns.arn
}
