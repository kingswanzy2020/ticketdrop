# What Karpenter needs before Phase 5 installs it: its controller role (by
# Pod Identity, kube-system/karpenter), the role its nodes run as with an
# access entry so they can join, and a queue that EventBridge fills with Spot
# interruption and instance-state events. Names are fixed, not prefixed, so
# the Helm values in the GitOps repo can name them.

# The controller's policy needs ec2:RunInstances, CreateFleet and the like on
# "*": it launches instances whose IDs do not exist yet. The module scopes
# them by tag and region where EC2 allows it.
module "karpenter" {
  source  = "terraform-aws-modules/eks/aws//modules/karpenter"
  version = "21.30.2"

  cluster_name = module.eks.cluster_name

  namespace       = "kube-system"
  service_account = "karpenter"

  iam_role_name            = "ticketdrop-karpenter"
  iam_role_use_name_prefix = false

  node_iam_role_name            = "ticketdrop-karpenter-node"
  node_iam_role_use_name_prefix = false

  queue_name = "ticketdrop-karpenter"
}
