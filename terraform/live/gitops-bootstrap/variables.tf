variable "aws_region" {
  description = "The cluster's region."
  type        = string
  default     = "us-east-1"
}

variable "cluster_name" {
  description = "The EKS cluster Argo CD goes into, looked up by name."
  type        = string
  default     = "ticketdrop"
}

variable "gitops_repo_url" {
  description = "The GitOps repository, public, so Argo CD needs no credentials to read it."
  type        = string
  default     = "https://github.com/kingswanzy2020/ticketdrop-gitops.git"
}

variable "gitops_revision" {
  description = "The branch the root app follows."
  type        = string
  default     = "main"
}
