# ADR-0015: The functions sign in to Aurora with IAM, and clients authenticate with Cognito client credentials

**Status:** Accepted (Phase 6.3)

## Context

The new functions need a way into Aurora, and their callers need a way to prove who they are. The legacy app does
both with secrets in `Web.config`: a SQL login's password and one shared API key. The standing rule is that
application secrets are never managed by Terraform, because Terraform copies every value it manages into state.
The functions run in private subnets with no route to the internet ([ADR-0011](0011-private-network-without-nat.md)).

## Decision

**Database: one IAM-only user per function.**

- Migration `0004` creates `suppliers_read` (reads `suppliers`) and `orders_read` (reads `purchase_orders`,
  `purchase_order_lines` and `suppliers`). Each is granted `rds_iam` and has no password, so Aurora accepts only an
  IAM token for it. A function's IAM role may request a token (`rds-db:connect`) for its own user alone.
- Npgsql gets a fresh token every 10 minutes (tokens last 15) through `UsePeriodicPasswordProvider`. The token is
  signed locally with the role's credentials: no call leaves the function, so no NAT or endpoint is needed.
  Aurora requires TLS for IAM sign-in; the connection uses `SSL Mode=Require`.
- `make db-test` checks each user's privileges, and `make app-test` runs each function as its own user (with a local
  password), so a query its grants do not cover fails in CI.

**Callers: Cognito client credentials, checked by API Gateway.**

- A Cognito user pool in the bootstrap layer (it costs nothing at rest) with a resource server and the scope
  `purchasedesk/read` (`write` arrives with the write function). Clients are machines, so they use the OAuth client
  credentials grant: $0 per app client and $0.00225 per token in us-east-1 (AWS Price List API, 2026-12-13).
- The app client is created by `make secrets`, not Terraform, because its secret would land in state. Only its
  client ID, which is not secret, goes to Parameter Store, where the platform layer reads it for the API Gateway JWT
  authorizer's audience. CI's plan role is denied `cognito-idp:DescribeUserPoolClient`, which returns the secret.
- API Gateway rejects a request without a valid token before any function runs. During the migration clients send
  both credentials: `X-Api-Key` for legacy, `Authorization: Bearer` for the new side.

(Phases 7.4 and 8.1: the export and the write function got their own IAM-only users in the same way, `export_read`
in migration `0005` and `orders_write` in `0006`, and the write routes need the `purchasedesk/write` scope.)

## Consequences

- No database password and no client secret exists in code, configuration, Terraform state or the functions'
  environment.
- A function can read only what its queries need; the write function will get its own user and grants.
- The golden file `suppliers-no-api-key` (401 from the application) is a documented difference: the new side's 401
  comes from API Gateway.
- TLS to Aurora is encrypted but the server certificate is not verified (`Require`, not `VerifyFull`): the
  connection stays inside the VPC. Production would ship the RDS CA bundle and use `VerifyFull`.
- IAM sign-in has a per-second connection rate limit; production at scale would add RDS Proxy (ADR-0006).

## Alternatives considered

- **A password in Secrets Manager per function:** needs a Secrets Manager interface endpoint (about $0.01 an hour)
  or a NAT gateway, plus rotation, for a credential IAM already provides.
- **One shared database user for both functions:** simpler, but each function could read the other's tables.
- **API keys on API Gateway (usage plans):** a shared secret like the legacy key, and HTTP APIs do not support them.
- **The Cognito app client in Terraform:** simplest, but its secret would be in state.
- **No authentication on the new side, left as a limitation:** an SA reviewer would ask; this is the smallest
  honest answer.
