
###############################################################################
# TicketDrop - AWS FIS Spot Interruption Experiment
#
# Purpose:
# Test whether TicketDrop workloads recover when an EKS Spot worker is
# interrupted.
#
# IMPORTANT:
# This creates an experiment template. It does NOT automatically run it.
###############################################################################

data "aws_caller_identity" "current" {}


###############################################################################
# 1. IAM TRUST POLICY
#
# Allows AWS Fault Injection Service to assume this role.
###############################################################################

data "aws_iam_policy_document" "fis_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["fis.amazonaws.com"]
    }

    # Prevent another account or unrelated experiment from assuming
    # this role through the FIS service.
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values = [
        "arn:aws:fis:${var.aws_region}:${data.aws_caller_identity.current.account_id}:experiment/*"
      ]
    }
  }
}

###############################################################################
# 2. FIS IAM ROLE
###############################################################################

resource "aws_iam_role" "ticketdrop_fis_spot" {
  name               = "ticketdrop-fis-spot-interruption"
  assume_role_policy = data.aws_iam_policy_document.fis_assume_role.json

  tags = {
    Project     = "TicketDrop"
    Environment = "dev"
    ManagedBy   = "Terraform"
  }
}

###############################################################################
# 3. FIS PERMISSIONS
#
# Only grant permissions required for Spot interruption:
# - SendSpotInstanceInterruptions: initiate interruption.
# - DescribeInstances: discover and inspect target instances.
###############################################################################

data "aws_iam_policy_document" "fis_spot_permissions" {
  statement {
    sid    = "AllowSpotInstanceInterruption"
    effect = "Allow"

    actions = [
      "ec2:SendSpotInstanceInterruptions"
    ]

    resources = [
      "arn:aws:ec2:${var.aws_region}:${data.aws_caller_identity.current.account_id}:instance/*"
    ]
  }

  statement {
    sid    = "AllowDescribeInstances"
    effect = "Allow"

    actions = [
      "ec2:DescribeInstances"
    ]

    # DescribeInstances does not support resource-level permissions.
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "ticketdrop_fis_spot" {
  name   = "ticketdrop-fis-spot-permissions"
  role   = aws_iam_role.ticketdrop_fis_spot.id
  policy = data.aws_iam_policy_document.fis_spot_permissions.json
}

###############################################################################
# 4. FIS EXPERIMENT TEMPLATE
###############################################################################

resource "aws_fis_experiment_template" "ticketdrop_spot_interruption" {
  description = "Interrupt one TicketDrop EKS Spot worker to test workload recovery"

  role_arn = aws_iam_role.ticketdrop_fis_spot.arn

  # Select exactly one running Spot instance belonging to
  # the designated EKS managed node group's Auto Scaling Group.
  target {
    name           = "ticketdrop-spot-node"
    resource_type  = "aws:ec2:spot-instance"
    selection_mode = "COUNT(1)"

    resource_tag {
      key   = "karpenter.sh/nodepool"
      value = "default"
    }

    filter {
      path   = "State.Name"
      values = ["running"]
    }
  }

  # Give Kubernetes and the node's interruption handling components
  # two minutes of warning before the Spot instance is terminated.
  action {
    name      = "interrupt-spot-worker"
    action_id = "aws:ec2:send-spot-instance-interruptions"

    parameter {
      key   = "durationBeforeInterruption"
      value = "PT2M"
    }

    target {
      key   = "SpotInstances"
      value = "ticketdrop-spot-node"
    }
  }

  # No CloudWatch safety alarm is configured in this initial example.
  # Run manually in a controlled environment.
  stop_condition {
    source = "none"
  }

  tags = {
    Name        = "ticketdrop-spot-interruption"
    Project     = "TicketDrop"
    Environment = "dev"
    ManagedBy   = "Terraform"
  }
}

###############################################################################
# 5. OUTPUTS
###############################################################################

output "ticketdrop_fis_experiment_id" {
  description = "AWS FIS experiment template ID"
  value       = aws_fis_experiment_template.ticketdrop_spot_interruption.id
}

output "ticketdrop_fis_role_arn" {
  description = "IAM role assumed by AWS FIS"
  value       = aws_iam_role.ticketdrop_fis_spot.arn
}
