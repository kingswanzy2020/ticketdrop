# One database secret per service with a database (DECISIONS 77). The
# password is an ephemeral value written to a write-only attribute, so it is
# never in a plan or in state. A recovery window of 0 deletes the secret
# outright at destroy, so the next apply can create the same name again.

locals {
  db_services = toset(["catalog", "orders", "inventory", "payments", "fulfillment", "scheduler"])
}

ephemeral "random_password" "db" {
  for_each = local.db_services

  length  = 32
  special = false # it goes into a postgres:// URL
}

resource "aws_secretsmanager_secret" "db" {
  for_each = local.db_services

  name                    = "ticketdrop/${each.key}/db"
  description             = "Postgres credentials for ${each.key}"
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "db" {
  for_each = local.db_services

  secret_id = aws_secretsmanager_secret.db[each.key].id
  secret_string_wo = jsonencode({
    username = each.key
    password = ephemeral.random_password.db[each.key].result
  })
  # Raise it to write a new password; nothing else changes the value.
  secret_string_wo_version = 1
}
