# The role EC2 uses to launch and manage Spot instances. It must exist before
# the account's first Spot launch, and this account has never had one, so
# Karpenter's first Spot node (Phase 5 step 3) would fail without it. Here,
# not in live/cluster, because it is account-wide and free, and the cluster
# layer comes and goes.
resource "aws_iam_service_linked_role" "spot" {
  aws_service_name = "spot.amazonaws.com"

  # On merge the apply role first gives itself the right to make it.
  depends_on = [aws_iam_role_policy.apply]
}
