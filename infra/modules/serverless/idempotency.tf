# Order creation's idempotency keys (Phase 8.2, behaviour 17): Powertools for AWS Lambda keeps one item per key while
# the order is being created, then the new order's id, for 24 hours. DynamoDB's TTL deletes expired items.
#
# The function reaches DynamoDB through the network module's free gateway endpoint, and its role may use this table
# only, and only the four calls Powertools makes.

resource "aws_dynamodb_table" "idempotency" {
  #checkov:skip=CKV_AWS_28:Point-in-time recovery would restore 24-hour keys; losing them only lets a later retry create an order, as legacy always did
  #checkov:skip=CKV_AWS_119:Encrypted with the AWS owned key; a customer managed key would cost a key per session and protect nothing more here
  name         = "${var.name}-idempotency"
  billing_mode = "PAY_PER_REQUEST" # no traffic between sessions, so nothing to provision

  # Powertools' default attribute names (DynamoDBPersistenceStore); make dev-db's local table matches.
  hash_key = "id"

  attribute {
    name = "id"
    type = "S"
  }

  ttl {
    attribute_name = "expiration"
    enabled        = true
  }

  server_side_encryption {
    enabled = false # false means the AWS owned key, which DynamoDB always uses at the least
  }

  tags = { Name = "${var.name}-idempotency" }
}

data "aws_iam_policy_document" "idempotency" {
  statement {
    actions   = ["dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:UpdateItem", "dynamodb:DeleteItem"]
    resources = [aws_dynamodb_table.idempotency.arn]
  }
}

resource "aws_iam_role_policy" "idempotency" {
  name   = "idempotency-keys"
  role   = aws_iam_role.function["orders-write"].id
  policy = data.aws_iam_policy_document.idempotency.json
}

data "aws_ec2_managed_prefix_list" "dynamodb" {
  name = "com.amazonaws.${var.region}.dynamodb"
}

resource "aws_vpc_security_group_egress_rule" "to_dynamodb" {
  security_group_id = aws_security_group.functions.id
  description       = "DynamoDB through the gateway endpoint"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  prefix_list_id    = data.aws_ec2_managed_prefix_list.dynamodb.id
}
