# Argo CD's NetworkPolicies, created before its pods. The cluster runs in
# strict mode (DECISIONS 74), so these cannot come from Git like the rest: with
# no DNS and no way out, Argo CD could not fetch them.
#
#   every pod           out to CoreDNS, nothing else in or out
#   controller, server  out to the API server, repo-server and redis
#   redis-secret-init   out to the API server (a Job that runs first)
#   repo-server         out to redis, and to the internet on 443 (Git, charts)
#
# Nothing lets a pod in to server: its UI is reached by port-forward, which
# enters through the node. Ports are numbers, not names.

locals {
  argocd = kubernetes_namespace_v1.argocd.metadata[0].name

  name_label  = "app.kubernetes.io/name"
  controller  = "argocd-application-controller"
  server      = "argocd-server"
  repo_server = "argocd-repo-server"
  redis       = "argocd-redis"
  redis_init  = "argocd-redis-secret-init"
  appset      = "argocd-applicationset-controller" # the chart's app.kubernetes.io/name for it
}

resource "kubernetes_network_policy_v1" "default_deny" {
  metadata {
    name      = "default-deny"
    namespace = local.argocd
  }
  spec {
    pod_selector {}
    policy_types = ["Ingress", "Egress"]
  }
}

resource "kubernetes_network_policy_v1" "dns" {
  metadata {
    name      = "allow-dns"
    namespace = local.argocd
  }
  spec {
    pod_selector {}
    policy_types = ["Egress"]
    egress {
      to {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = "kube-system" }
        }
        pod_selector {
          match_labels = { "k8s-app" = "kube-dns" }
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
  }
}

# The API server at its service address, the first in the service range, as in
# live/cluster/coredns-policy.tf.
resource "kubernetes_network_policy_v1" "api_server" {
  metadata {
    name      = "allow-api-server"
    namespace = local.argocd
  }
  spec {
    pod_selector {
      match_expressions {
        key      = local.name_label
        operator = "In"
        values   = [local.controller, local.server, local.redis_init, local.appset]
      }
    }
    policy_types = ["Egress"]
    egress {
      to {
        ip_block {
          cidr = "${cidrhost(local.service_cidr, 1)}/32"
        }
      }
      ports {
        protocol = "TCP"
        port     = "443"
      }
    }
  }
}

# repo-server fetches from Git and from chart repositories. Not from the VPC,
# the cluster's services, or the node's metadata and credential addresses.
#
# Trivy KUBE-0002, accepted: GitHub and the chart repositories sit behind CDNs
# whose addresses change, and a NetworkPolicy cannot name a host. Port 443 only.
#trivy:ignore:KUBE-0002
resource "kubernetes_network_policy_v1" "repo_server" {
  metadata {
    name      = "repo-server"
    namespace = local.argocd
  }
  spec {
    pod_selector {
      match_labels = { (local.name_label) = local.repo_server }
    }
    policy_types = ["Ingress", "Egress"]
    ingress {
      from {
        pod_selector {
          match_expressions {
            key      = local.name_label
            operator = "In"
            values   = [local.controller, local.server]
          }
        }
      }
      ports {
        protocol = "TCP"
        port     = "8081"
      }
    }
    egress {
      to {
        ip_block {
          cidr   = "0.0.0.0/0"
          except = [local.vpc_cidr, local.service_cidr, "169.254.0.0/16"]
        }
      }
      ports {
        protocol = "TCP"
        port     = "443"
      }
    }
  }
}

resource "kubernetes_network_policy_v1" "repo_server_clients" {
  metadata {
    name      = "repo-server-clients"
    namespace = local.argocd
  }
  spec {
    pod_selector {
      match_expressions {
        key      = local.name_label
        operator = "In"
        values   = [local.controller, local.server]
      }
    }
    policy_types = ["Egress"]
    egress {
      to {
        pod_selector {
          match_labels = { (local.name_label) = local.repo_server }
        }
      }
      ports {
        protocol = "TCP"
        port     = "8081"
      }
    }
  }
}

resource "kubernetes_network_policy_v1" "redis" {
  metadata {
    name      = "redis"
    namespace = local.argocd
  }
  spec {
    pod_selector {
      match_labels = { (local.name_label) = local.redis }
    }
    policy_types = ["Ingress"]
    ingress {
      from {
        pod_selector {
          match_expressions {
            key      = local.name_label
            operator = "In"
            values   = [local.controller, local.server, local.repo_server]
          }
        }
      }
      ports {
        protocol = "TCP"
        port     = "6379"
      }
    }
  }
}

resource "kubernetes_network_policy_v1" "redis_clients" {
  metadata {
    name      = "redis-clients"
    namespace = local.argocd
  }
  spec {
    pod_selector {
      match_expressions {
        key      = local.name_label
        operator = "In"
        values   = [local.controller, local.server, local.repo_server]
      }
    }
    policy_types = ["Egress"]
    egress {
      to {
        pod_selector {
          match_labels = { (local.name_label) = local.redis }
        }
      }
      ports {
        protocol = "TCP"
        port     = "6379"
      }
    }
  }
}
