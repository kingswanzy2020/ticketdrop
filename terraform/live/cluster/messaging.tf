# The event bus: what goaws stood in for locally, copied from
# deploy/local/goaws.yaml so the services run unchanged (DECISIONS 75).
#
#   outbox -> relay -> SNS topic -> one SQS queue per consumer, filtered on
#   the event_type attribute -> consumer; three failed receives move a
#   message to that queue's dead-letter queue.

locals {
  # Which event types each consumer's queue receives. A new event type or
  # consumer changes this, deploy/local/goaws.yaml and pkg/contracts together.
  subscriptions = {
    payments      = ["order.created"]
    inventory     = ["drop.opened", "payment.succeeded", "payment.failed"]
    fulfillment   = ["order.confirmed"]
    orders        = ["payment.failed", "hold.expired", "ticket.issued"]
    notifications = ["order.ticketed", "order.failed"]
  }
}

# Encrypted with the AWS-managed SNS key: free, and no key policy to write.
# Trivy's rule wants a customer-managed key (AWS-0136); one would add $1 a
# month and a key policy and protect nothing more here (DECISIONS 75).
#trivy:ignore:AWS-0136
resource "aws_sns_topic" "events" {
  name              = "ticketdrop-events"
  kms_master_key_id = "alias/aws/sns"
}

resource "aws_sqs_queue" "dlq" {
  for_each = local.subscriptions

  name                      = "${each.key}-events-dlq"
  message_retention_seconds = 1209600 # 14 days, the most SQS keeps
  sqs_managed_sse_enabled   = true
}

resource "aws_sqs_queue" "events" {
  for_each = local.subscriptions

  name = "${each.key}-events"
  # Above every consumer's CONSUMER_TIMEOUT (20s by default), or a message
  # still being handled is handed to a second consumer.
  visibility_timeout_seconds = 30
  # SSE-SQS, not a KMS key: SNS can then deliver without a key policy.
  sqs_managed_sse_enabled = true

  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.dlq[each.key].arn
    maxReceiveCount     = 3
  })
}

# Only the dead-letter queue's own source queue may redrive into it.
resource "aws_sqs_queue_redrive_allow_policy" "dlq" {
  for_each = local.subscriptions

  queue_url = aws_sqs_queue.dlq[each.key].id
  redrive_allow_policy = jsonencode({
    redrivePermission = "byQueue"
    sourceQueueArns   = [aws_sqs_queue.events[each.key].arn]
  })
}

# Without this, the subscription looks fine and nothing ever arrives.
data "aws_iam_policy_document" "topic_to_queue" {
  for_each = local.subscriptions

  statement {
    sid       = "FromTheEventsTopicOnly"
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.events[each.key].arn]

    principals {
      type        = "Service"
      identifiers = ["sns.amazonaws.com"]
    }

    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [aws_sns_topic.events.arn]
    }
  }
}

resource "aws_sqs_queue_policy" "events" {
  for_each = local.subscriptions

  queue_url = aws_sqs_queue.events[each.key].id
  policy    = data.aws_iam_policy_document.topic_to_queue[each.key].json
}

resource "aws_sns_topic_subscription" "events" {
  for_each = local.subscriptions

  topic_arn = aws_sns_topic.events.arn
  protocol  = "sqs"
  endpoint  = aws_sqs_queue.events[each.key].arn

  # The event itself in the body, without the SNS envelope around it.
  raw_message_delivery = true
  filter_policy        = jsonencode({ event_type = each.value })

  depends_on = [aws_sqs_queue_policy.events]
}
