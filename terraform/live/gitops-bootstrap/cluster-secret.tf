# The account this cluster runs in, read from whoever runs terraform apply.
data "aws_caller_identity" "current" {}

# Argo CD knows its own cluster without a Secret, but the clusters generator
# only selects clusters that have one. This Secret describes in-cluster and
# carries the account ID as an annotation, so the ApplicationSet can build
# ECR and SQS addresses without an account number in Git.
resource "kubernetes_secret_v1" "in_cluster" {
  metadata {
    name      = "in-cluster"
    namespace = local.argocd
    labels = {
      "argocd.argoproj.io/secret-type" = "cluster" # what makes Argo CD read it as a cluster
    }
    annotations = {
      "ticketdrop.io/account-id" = data.aws_caller_identity.current.account_id
    }
  }

  # Plain text here; the provider base64-encodes it.
  data = {
    name   = "in-cluster"
    server = "https://kubernetes.default.svc" # the API from inside the cluster
    config = jsonencode({ tlsClientConfig = { insecure = false } })
  }

  depends_on = [helm_release.argocd]
}
