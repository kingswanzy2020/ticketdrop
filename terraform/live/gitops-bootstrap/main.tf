# Argo CD and one Application, `root`, which reads the GitOps repo's bootstrap/
# folder. This is the one install Argo CD cannot do for itself; everything after
# it is a file in that repo, not a resource here (DECISIONS 79).
#
# Its own layer and its own state, applied after live/cluster and destroyed
# before it (scripts/aws-up.sh, aws-down.sh).

provider "aws" {
  region = var.aws_region
}

# Looked up from AWS, not read from the cluster layer's state, so the two
# layers share only a name.
data "aws_eks_cluster" "this" {
  name = var.cluster_name
}

data "aws_vpc" "this" {
  id = data.aws_eks_cluster.this.vpc_config[0].vpc_id
}

locals {
  cluster_endpoint = data.aws_eks_cluster.this.endpoint
  cluster_ca       = base64decode(data.aws_eks_cluster.this.certificate_authority[0].data)
  service_cidr     = data.aws_eks_cluster.this.kubernetes_network_config[0].service_ipv4_cidr
  vpc_cidr         = data.aws_vpc.this.cidr_block

  # Short-lived tokens from the caller's own AWS session, as kubectl does it.
  get_token = ["eks", "get-token", "--cluster-name", var.cluster_name, "--region", var.aws_region]
}

provider "kubernetes" {
  host                   = local.cluster_endpoint
  cluster_ca_certificate = local.cluster_ca

  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = local.get_token
  }
}

provider "helm" {
  kubernetes = {
    host                   = local.cluster_endpoint
    cluster_ca_certificate = local.cluster_ca

    exec = {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = local.get_token
    }
  }
}

resource "kubernetes_namespace_v1" "argocd" {
  metadata {
    name = "argocd"
    labels = {
      "pod-security.kubernetes.io/enforce" = "restricted"
    }
  }
}

# The same as `helm upgrade --install argocd argo/argo-cd --version 10.20.0
# -n argocd -f values-argocd.yaml --wait`.
resource "helm_release" "argocd" {
  name       = "argocd"
  namespace  = kubernetes_namespace_v1.argocd.metadata[0].name
  repository = "https://argoproj.github.io/argo-helm"
  chart      = "argo-cd"
  version    = "10.20.0" # Argo CD v3.6.3
  values     = [file("${path.module}/values-argocd.yaml")]
  wait       = true
  timeout    = 600

  # In strict mode a pod with no policy is denied everything, and the chart's
  # first pod is a Job that calls the API before anything else is installed.
  depends_on = [
    kubernetes_network_policy_v1.default_deny,
    kubernetes_network_policy_v1.dns,
    kubernetes_network_policy_v1.api_server,
    kubernetes_network_policy_v1.repo_server,
    kubernetes_network_policy_v1.repo_server_clients,
    kubernetes_network_policy_v1.redis,
    kubernetes_network_policy_v1.redis_clients,
  ]
}

# A second release, because the Application kind does not exist until the first
# has installed its CRDs, and a kubernetes_manifest would be refused at plan.
resource "helm_release" "root" {
  name       = "argocd-apps"
  namespace  = kubernetes_namespace_v1.argocd.metadata[0].name
  repository = "https://argoproj.github.io/argo-helm"
  chart      = "argocd-apps"
  version    = "2.0.10"
  wait       = true
  # Mostly for the uninstall, which waits until root has deleted every app it
  # made. One slow Deployment took all of the 10 minutes this used to be
  # (TROUBLESHOOTING 37). A destroy uses the value from the last apply.
  timeout = 1200

  values = [yamlencode({
    applications = {
      root = {
        namespace = kubernetes_namespace_v1.argocd.metadata[0].name
        # Deleting root deletes what it made, rather than leaving it behind.
        finalizers = ["resources-finalizer.argocd.argoproj.io"]
        project    = "default"
        source = {
          repoURL        = var.gitops_repo_url
          targetRevision = var.gitops_revision
          path           = "bootstrap"
        }
        destination = {
          server    = "https://kubernetes.default.svc"
          namespace = kubernetes_namespace_v1.argocd.metadata[0].name
        }
        syncPolicy = {
          automated = {
            prune    = true
            selfHeal = true
          }
        }
      }
    }
  })]

  # And so destroyed first, while Argo CD is still there to clean up.
  depends_on = [helm_release.argocd]
}
