# In strict mode (DECISIONS 74) CoreDNS starts denied like every other pod, so
# it cannot reach the API server or the VPC resolver, never turns Ready, and
# the coredns add-on times out after 20 minutes (TROUBLESHOOTING 24). Its
# policy has to exist before the add-on can finish, so it lives here and not
# in Git with the platform's other policies.
#
# Tested on the cluster on 28 November 2026: these three rules are enough.
# Kubelet's health probes are let through by the policy agent without a rule,
# and the API server is reached at its service address, before kube-proxy
# rewrites it.

provider "kubernetes" {
  host                   = module.eks.cluster_endpoint
  cluster_ca_certificate = base64decode(module.eks.cluster_certificate_authority_data)

  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = ["eks", "get-token", "--cluster-name", module.eks.cluster_name, "--region", var.aws_region]
  }
}

resource "kubernetes_network_policy_v1" "coredns" {
  metadata {
    name      = "coredns"
    namespace = "kube-system"
  }

  spec {
    pod_selector {
      match_labels = { "k8s-app" = "kube-dns" }
    }
    policy_types = ["Ingress", "Egress"]

    # DNS from every pod in every namespace.
    ingress {
      from {
        namespace_selector {}
      }
      ports {
        protocol = "UDP"
        port     = "53"
      }
      ports {
        protocol = "TCP"
        port     = "53"
      }
    }

    # Names outside the cluster, forwarded to the VPC's resolver (.2).
    egress {
      to {
        ip_block {
          cidr = "${cidrhost(var.vpc_cidr, 2)}/32"
        }
      }
      ports {
        protocol = "UDP"
        port     = "53"
      }
      ports {
        protocol = "TCP"
        port     = "53"
      }
    }

    # The API server, to watch Services and EndpointSlices.
    egress {
      to {
        ip_block {
          cidr = "${cidrhost(module.eks.cluster_service_cidr, 1)}/32"
        }
      }
      ports {
        protocol = "TCP"
        port     = "443"
      }
    }
  }

  # The SSO role can call the API only once its access policy is attached.
  # Not depends_on the whole module: that includes the coredns add-on, which
  # waits for this policy.
  depends_on = [module.eks.access_policy_associations]
}
