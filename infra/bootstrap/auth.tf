# Who may call the new API (ADR-0015): machines, with the OAuth client credentials grant, checked by API Gateway's
# JWT authorizer before any function runs. Lives in the bootstrap layer because it costs nothing at rest and its app
# client must outlive a session.
#
# The app client is NOT here: its secret would be copied into Terraform state. make secrets creates it, and stores
# only its client ID (not secret) in /purchasedesk/config/api-client-id. The pool's ID goes beside it for the
# platform layer, which reads both.
resource "aws_cognito_user_pool" "clients" {
  name           = "${var.project}-clients"
  user_pool_tier = "LITE" # no users sign in; clients are machines, billed per token request
  # Holds no people; it only issues machine tokens, and removing it would break every client at once.
  deletion_protection = "ACTIVE"

  admin_create_user_config {
    allow_admin_create_user_only = true # no self sign-up
  }
}

# The token endpoint's host: https://<domain>.auth.<region>.amazoncognito.com/oauth2/token. The prefix must be
# unique across AWS: the project name and a hash of the pool's own random ID (not of the account ID, which a short
# hash would reveal to anyone willing to try every account number).
resource "aws_cognito_user_pool_domain" "clients" {
  domain       = "${var.project}-${substr(sha1(aws_cognito_user_pool.clients.id), 0, 10)}"
  user_pool_id = aws_cognito_user_pool.clients.id
}

# The scopes a token can carry: purchasedesk/read for the read routes, purchasedesk/write for creating, approving and
# rejecting orders (the orders-write function). API Gateway checks each route's scope.
resource "aws_cognito_resource_server" "api" {
  identifier   = var.project
  name         = "${var.project}-api"
  user_pool_id = aws_cognito_user_pool.clients.id

  scope {
    scope_name        = "read"
    scope_description = "Read suppliers and purchase orders"
  }

  scope {
    scope_name        = "write"
    scope_description = "Create purchase orders, and approve or reject them"
  }
}

resource "aws_ssm_parameter" "user_pool_id" {
  #checkov:skip=CKV2_AWS_34:A user pool ID is not secret; the platform layer and CI's plan read it
  name        = "/${var.project}/config/user-pool-id"
  description = "Cognito user pool that issues API tokens (infra/bootstrap/auth.tf); read by the platform layer"
  type        = "String"
  value       = aws_cognito_user_pool.clients.id
}
