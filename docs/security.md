# Security notes

What protects what, the trade-offs accepted for a single-user demo project, and what production would do
instead. Each later phase adds to this file.

## Accounts and CI

- **No long-lived AWS keys.** GitHub Actions uses OIDC: two roles, each trusting only this repository's exact
  subject, including the owner's and repository's numeric IDs. Fork pull requests cannot obtain credentials.
- **No apply role.** CI can plan and upload releases; only a person applies infrastructure.
- **The plan role has `ReadOnlyAccess`**, because `terraform plan` refreshes every resource type it manages. Explicit
  denies stop it reading secrets in Parameter Store (this project's and the other project's in the account), any
  Secrets Manager value, any Cognito app client (whose description includes its secret), and the other project's
  Terraform state.
  Production would scope the read permissions to the resource types actually managed.
- **The push role** can only write and read under `releases/` in the artifact bucket, and only jobs on `main` can
  assume it.
- **Releases** (`release.yml`, ADR-0010) are immutable: every object is created with a conditional put, so a
  published release is never overwritten. Each zip's SHA-256 is in the release manifest and checked before upload
  and before use. Shipped packages are scanned for known vulnerabilities; High or Critical stops the release.
  Packages are not signed; production would add signed build provenance.
- **The GitHub OIDC provider is shared** with another project in the same AWS account, which owns it. This project
  only reads it.
- **Branch ruleset** (`.github/rulesets/main.json`, `make ruleset`): every change reaches `main` through a pull request;
  "app passed", "infra passed", "legacy passed" and "legacy/ and golden/ are frozen" must succeed, reported by GitHub
  Actions itself; no force pushes or deletion of `main`; no bypass.
- **Workflows**: every action pinned to a commit SHA and kept current by Dependabot; least-privilege `permissions`
  per job; `pull_request`, never `pull_request_target`; fork and Dependabot pull requests are validated and linted but
  never get AWS credentials. Plan comments list resource addresses and actions only, never values.
- **Nightly leftovers check**: anything tagged `Project=purchasedesk` outside the bootstrap and image layers and the
  application secrets fails the run, using the read-only role.

## Buckets

- State and artifact buckets: SSE-S3 encryption, versioning with 90 days of history, Block Public Access, object
  ACLs disabled, TLS-only bucket policies, `prevent_destroy`.
- Accepted: no customer-managed KMS key (about $1/month each) and no access-log bucket. CloudTrail records
  configuration changes. Production would add both.

## Network

- No public subnets and no NAT gateway (ADR-0011): nothing in the VPC has an internet address or a route to the
  internet. The internet gateway exists only because CloudFront VPC origins require one; no route uses it.
- AWS services are reached through endpoints: S3 and DynamoDB gateway endpoints, and `ssm` and `ssmmessages`
  interface endpoints that admit HTTPS from the VPC only. The VPC's default security group has no rules.
- Accepted: no VPC flow logs, the default S3 endpoint policy, and interface endpoints in one zone. Production would
  turn on flow logs, scope the endpoint policies and use both zones.

## Legacy server

- Private subnet, no public address, no key pair, IMDSv2 only, encrypted disks. No RDP or WinRM: the build's WinRM
  listener is removed on first start, and administration is through Systems Manager.
- Its security group admits HTTP only from CloudFront's origin-facing prefix list, and allows HTTPS out only to the
  VPC (the endpoints) and the S3 prefix list.
- Its role can read only its own release and two parameters: the API key and the DMS login's password. An explicit
  deny stops the AWS-managed `AmazonSSMManagedInstanceCore` policy reading any other parameter, including another
  project's secrets.
- SQL logins for the IIS app pool and the export task (Network Service) have EXECUTE on the procedures only; neither
  is a sysadmin. The write cutover denies the app pool EXECUTE on the two procedures that write
  (`scripts/sql/legacy-writes.sql`), and only a rollback before the switch restores it.
- For AWS DMS (Phase 5.2), SQL Server also accepts SQL logins (mixed authentication), and listens on 1433, which the
  security group opens to the DMS replication instance only (Phase 5.3). The `dms` login's password is a random SecureString from
  `make secrets`, set on the login at boot.
- Accepted: the `dms` login is a **sysadmin**, so DMS can create its own replication publication. AWS documents a
  way without sysadmin: signed wrapper procedures in `master` whose certificate logins are themselves sysadmin, and
  `enableNonSysadminWrapper` on the endpoint. It was left out because AWS's own steps for it disagree in places and
  it adds a failure path to the riskiest step of the plan, for a login that exists only during a session, is
  reachable only from the DMS instance, and goes away with the server at decommission. Production would use the
  wrapper, or give DMS a login scoped by it.
- Application secrets come from `make secrets`: SecureString parameters, created once, never in Terraform or its
  state, never printed. The other project's CI plan role should deny `/purchasedesk/secrets/*` as this project's
  denies its secrets (a change in that repository).

## Database

- Aurora sits in the database subnets, which have no route to the internet. Its security group admits the DMS
  replication instance and the functions only. Nothing else can connect.
- No database password in code, configuration or Terraform state: RDS creates the master password in Secrets
  Manager and rotates it. Storage is encrypted with the AWS managed key.
- The functions sign in with IAM database authentication ([ADR-0015](adr/0015-function-identity-iam-database-and-cognito.md)):
  each has its own database user with no password (`rds_iam`) and only `SELECT` on the tables its queries use, and
  each function's role may request a token for its own user alone. The write function's user, `orders_write`
  (migration 0006), can also insert orders, their lines and audit rows, and change only an order's decision and its
  row version: it cannot delete anything or rewrite an order's lines, total or supplier. `make db-test` checks the grants, and
  `make app-test` runs each function as its own user.
- Schema migrations use the RDS Data API ([ADR-0013](adr/0013-schema-migrations-through-the-data-api.md)): IAM-signed
  calls plus the master secret, so only someone who can read that secret can change the schema. CI's plan role is
  denied every Secrets Manager value.
- Accepted: no deletion protection or final snapshot (the cluster is recreated each session from a copy of the
  legacy data), one day of backups, no log exports, Performance Insights or enhanced monitoring, the AWS managed key.
  Production would keep logs, backups and a customer managed key, and turn deletion protection on.

## The nightly export

- The bucket is private (every public access setting blocked, no ACLs), refuses requests without TLS, encrypts with
  SSE-S3, and keeps an overwritten file for 30 days. It is part of the platform layer, so `make down` deletes it
  and every export in it.
- The export function's role may only `PutObject` under `approved-orders/` in that bucket: no reads, no deletes.
  It signs in to Aurora as `export_read` (migration 0005), which can only read orders, their lines and suppliers.
- The functions' security group allows out 443 to S3's prefix list, for the gateway endpoint; the read functions'
  roles have no S3 permission, so it gives them nothing to use.
- EventBridge Scheduler's role may invoke the export's `live` alias and nothing else. Its trust policy accepts only
  this account's schedules (`aws:SourceAccount`).

## Replication (AWS DMS)

- The replication instance is in the private subnets with no public address. Its security group admits nothing and
  allows out only SQL Server 1433 to the legacy server and PostgreSQL 5432 to Aurora; those two accept the instance
  and nothing else. Both connections are encrypted (`ssl_mode = require`).
- No database password is in code, configuration or Terraform state. DMS will not create an endpoint without a
  password, so Terraform gives each a fixed placeholder that matches no login and then ignores it; `scripts/dms.sh`
  sets the real ones, and the Aurora `dms` role's, from Parameter Store through private temporary files.
- On Aurora, the `dms` role can read and change rows in the four application tables and the lag probe's
  `replication_heartbeat`, and create DMS's control tables
  in `awsdms_control`; it has no superuser, ownership or DDL rights and cannot read `migrations.applied`
  (`make db-test` checks each). Foreign keys stay on during the load: tables load parents first, so DMS needs no
  `session_replication_role` and no `rds_superuser` ([ADR-0014](adr/0014-dms-replication-from-sql-server.md)).
- `make dev-db` runs PostgreSQL in Docker with a fixed, non-secret local password, listening on 127.0.0.1 only; it
  holds the synthetic seed data and nothing else. There the functions' users get the same local password; on AWS
  they have none.
- `make verify` only reads: on SQL Server through a Systems Manager command run as SYSTEM (as the boot script is),
  on Aurora through the Data API with the cluster's managed secret. Only row counts and hashes come back.
- `make lag` writes only heartbeat rows (a number and a time) to `dbo.ReplicationHeartbeat`, a table the boot script
  adds outside the application, and reads them back from Aurora the same two ways.
- The alerts topic's policy lets only CloudWatch alarms and EventBridge rules named `purchasedesk-*` in this account
  publish to it (`aws:SourceArn`).
- DMS's account roles (`dms-vpc-role`, `dms-cloudwatch-logs-role`) are AWS managed policies, trusted by DMS for this
  account only (`aws:SourceAccount`).
- Accepted: the AWS managed keys for the instance's storage, the endpoints and the task log group (kept one day).
  Production would use customer managed keys.

## Front door

- CloudFront is the only way in: viewers must use HTTPS; the legacy server has no public address and admits only
  CloudFront's origin-facing prefix list, through a VPC origin. Caching is off; AWS's managed security headers
  (HSTS, `X-Content-Type-Options`, `X-Frame-Options`, referrer policy) are added to every response.
- The router's override header works only with the token in the KeyValueStore's `override-token` key. The token is an
  application secret (`make secrets`, Parameter Store), never in Terraform; `make up` copies it into the store through
  a private file. The router removes both override headers before forwarding, so the token never reaches either
  origin or its logs, and `make status` shows only that it is set. The override chooses a side and nothing more:
  each side still needs its own credentials.
- Accepted: CI's read-only plan role can read the store's keys (Terraform reads the route weights), so it could read
  the override token. Production would keep the override out of the store, or rotate it per test run.
- Accepted: the default `cloudfront.net` certificate (no TLS 1.2 minimum without a custom domain), no access logs,
  no WAF (about $5 a month), HTTP between CloudFront and IIS inside the VPC. Production would use a custom domain
  with `TLSv1.2_2021`, logging, WAF and a certificate on IIS.

## New API (functions and API Gateway)

- **Who may call it**: machines with a Cognito client credentials token carrying the `purchasedesk/read` scope for
  the read routes, and `purchasedesk/write` to create, approve or reject orders, checked by API Gateway's JWT
  authorizer (issuer, audience = the app client, expiry, scope) before any function runs.
  Tokens last 60 minutes. The app client's secret is generated and kept by Cognito: `make secrets` creates the client
  and stores only its ID; scripts read the secret into a private file to fetch a token, and neither appears on a
  command line or in logs ([ADR-0015](adr/0015-function-identity-iam-database-and-cognito.md)).
- **The functions** run in the private subnets with no route to the internet. Their security group admits nothing
  and allows out only PostgreSQL 5432 to Aurora, and 443 to the S3 and DynamoDB prefix lists for the gateway
  endpoints. Each has its own role: network interfaces, its own log group, and `rds-db:connect` for its own database
  user only. Their environment holds the database host and user name, never a password.
- **Idempotency keys** (order creation): only `orders-write`'s role may use the DynamoDB table, and only to get, put,
  update and delete items. An item holds a hash of the caller's client ID and key, a hash of the request, and the new
  order's id, never the request itself; DynamoDB's TTL deletes it after 24 hours. Keys are scoped to the caller's
  Cognito client, so one caller cannot replay another's orders. The table is encrypted with the AWS owned key, has
  no point-in-time recovery, and goes with `make down`.
- **The API** throttles at 200 requests a second (burst 100), a cost cap above any planned load test. Access logs
  (route, status, latency, client ID, never the token) and function logs are kept 7 days.
- **SnapStart** (off unless `app_snapstart` is set): a snapshot holds the function's memory after start-up, so
  nothing secret may be in it. The requests sent before the snapshot never reach the database, so it holds no
  connection and no IAM token (a test checks this), and the function's credentials come from Lambda after the restore.
- **Traces** (X-Ray, [ADR-0017](adr/0017-observability-traces-alarms-dashboard.md)) carry each AWS call, with its
  table or bucket, and each database operation by name and timing, never a query's parameters or a request's body.
  Each function may only write traces (`AWSXRayDaemonWriteAccess`).
- Accepted: the API's own `execute-api` URL is reachable directly as well as through CloudFront (a token is needed
  either way); the AWS managed keys for logs and the functions' environment. Production would accept only CloudFront
  (a private integration or a WAF rule) and use customer managed keys.

## Known limitations

- TLS between the functions and Aurora is required but the server certificate is not verified (`SSL Mode=Require`);
  the connection never leaves the VPC. Production would ship the RDS CA bundle and use `VerifyFull` (ADR-0015).
- The alerts SNS topic is not KMS-encrypted: CloudWatch alarms cannot publish to a topic using the AWS-managed
  `aws/sns` key. Alarm messages contain nothing sensitive.
- The legacy app's shared API key and secrets in `Web.config` are legacy traits by design; committed values are
  placeholders only. `make decommission` retires them: with the legacy origin gone nothing accepts the key, which it
  checks (the key alone gets 401), and Aurora's `dms` role loses its login. The parameters stay in Parameter Store,
  because the next session's `make up` rebuilds the legacy server from them.
