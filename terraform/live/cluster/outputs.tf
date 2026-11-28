output "vpc_id" {
  description = "The cluster's VPC."
  value       = module.vpc.vpc_id
}

output "private_subnets" {
  description = "Private subnet IDs, one per zone, for nodes and internal load balancers."
  value       = module.vpc.private_subnets
}

output "public_subnets" {
  description = "Public subnet IDs, one per zone, for internet-facing load balancers."
  value       = module.vpc.public_subnets
}

output "cluster_name" {
  description = "The EKS cluster's name."
  value       = module.eks.cluster_name
}

output "cluster_endpoint" {
  description = "The EKS API's address; it answers admin_cidr only."
  value       = module.eks.cluster_endpoint
}

output "kubeconfig_command" {
  description = "Adds the cluster to kubeconfig under a context that cannot be mistaken for docker-desktop."
  value       = "aws eks update-kubeconfig --name ${module.eks.cluster_name} --alias ticketdrop-eks"
}

output "node_security_group_id" {
  description = "The nodes' security group, for rules that let pods reach something outside the cluster."
  value       = module.eks.node_security_group_id
}

output "events_topic_arn" {
  description = "EVENTS_TOPIC_ARN for every service that publishes."
  value       = aws_sns_topic.events.arn
}

output "events_queue_urls" {
  description = "EVENTS_QUEUE_URL for each consumer, by service."
  value       = { for k, q in aws_sqs_queue.events : k => q.url }
}

output "db_secret_arns" {
  description = "Each service's database secret in Secrets Manager."
  value       = { for k, s in aws_secretsmanager_secret.db : k => s.arn }
}

output "karpenter_queue_name" {
  description = "Karpenter's interruption queue, for its Helm values."
  value       = module.karpenter.queue_name
}

output "karpenter_node_role_name" {
  description = "The role Karpenter's nodes run as, for the EC2NodeClass."
  value       = module.karpenter.node_iam_role_name
}
