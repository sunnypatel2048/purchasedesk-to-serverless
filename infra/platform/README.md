# Platform layer

Everything a session needs, created by `make up` and destroyed by `make down` (Phase 4.4;
[ADR-0007](../../docs/adr/0007-terraform-three-layers.md)). Every resource is tagged `Layer=platform`, so anything
left after `make down` shows up in `make leftovers`.

| Module | Phase | What |
|---|---|---|
| [`network`](../modules/network) | 4.1 | VPC in two zones, private and database subnets, S3 and DynamoDB gateway endpoints, `ssm` and `ssmmessages` interface endpoints, no NAT ([ADR-0011](../../docs/adr/0011-private-network-without-nat.md)) |
| [`legacy`](../modules/legacy) | 4.2 | The Windows server from the image, configured by a Systems Manager association that Terraform waits for ([ADR-0012](../../docs/adr/0012-legacy-server-configured-by-ssm.md)). Off with `legacy_enabled = false`. From Phase 5.2 its boot also prepares SQL Server as the AWS DMS source: full recovery, a full backup, a local distributor and the `dms` login |
| [`database`](../modules/database) | 5.1 | Aurora PostgreSQL Serverless v2, 0 to 2 capacity units, pausing when idle, in the database subnets; its security group admits the DMS instance only. RDS keeps the master password; the schema is applied by `make db-migrate` through the Data API ([ADR-0005](../../docs/adr/0005-aurora-postgresql-serverless-v2.md), [ADR-0013](../../docs/adr/0013-schema-migrations-through-the-data-api.md)) |
| [`dms`](../modules/dms) | 5.3 | AWS DMS: a `dms.t3.small` replication instance, the SQL Server and Aurora endpoints (passwords set by `scripts/dms.sh`, never in Terraform), and one full-load-and-CDC task with validation and the name mappings. `make up` starts it, then `make verify` compares both databases and `make lag` times a change from one to the other. Alarms on task failure (EventBridge) and on lag over 60 seconds (CloudWatch) notify the bootstrap alerts topic. Off with `replication_enabled = false` ([ADR-0014](../../docs/adr/0014-dms-replication-from-sql-server.md)) |
| [`serverless`](../modules/serverless) | 6.3, 8.1 | The read functions `suppliers-read` and `orders-read` and the write function `orders-write` (.NET 10, arm64, in the private subnets) behind an API Gateway HTTP API whose JWT authorizer accepts Cognito tokens: the read routes need the `purchasedesk/read` scope, the write routes `purchasedesk/write`. Each function signs in to Aurora as its own user with an IAM token. `orders-write` approves orders up to `app_approval_limit` (25000.00, legacy's value), keeps order creation's idempotency keys in an on-demand DynamoDB table for 24 hours, and gets no writes from the front door until the cutover. Code from `releases/app/<commit>/`, the newest unless `app_release_commit` pins one. API Gateway calls each function's `live` alias, the newest published version; `app_snapstart = true` publishes versions with SnapStart snapshots. Off with `app_enabled = false` ([ADR-0015](../../docs/adr/0015-function-identity-iam-database-and-cognito.md)) |
| [`edge`](../modules/edge) | 4.3 | The front door: CloudFront distribution, VPC origin to the legacy server, the router function and its KeyValueStore, every route at legacy ([ADR-0004](../../docs/adr/0004-cloudfront-function-front-door.md)). From Phase 6.3 a second origin, API Gateway, which the router picks only by weight or the override header; every weight starts at 0. Router unit tests: `make test-edge` |
| [`observability`](../modules/observability) | 9.2 | Alarms on front door and API 5xx, function throttles and export errors, notifying the bootstrap alerts topic, and the `purchasedesk` dashboard; the legacy server's status-check alarm sits in `legacy` and goes with it. Every function also has X-Ray active tracing ([ADR-0017](../../docs/adr/0017-observability-traces-alarms-dashboard.md)) |

A session needs five parameters first, the API key, the two DMS passwords (SQL Server login, Aurora role), the
Cognito user pool's ID (bootstrap layer) and the API client's ID: `make secrets` (once per AWS account, and again
when a phase adds one or a scope), after the bootstrap layer. DMS also needs the bootstrap layer's two
account roles (`dms-vpc-role`, `dms-cloudwatch-logs-role`), applied once. Its boot script's
output, one `RESULT` line per step:

```bash
aws ssm list-command-invocations --details --instance-id "$(terraform output -raw legacy_instance_id)" \
  --query 'CommandInvocations[0].CommandPlugins[0].Output' --output text
```

## By hand

The state lives in the bootstrap layer's bucket under its own key; `backend.hcl` (gitignored) holds the bucket name.

```bash
cd infra/platform
terraform init -backend-config=../bootstrap/backend.hcl   # once per clone
terraform plan
```

Every variable has a default; nothing personal is needed. CI plans this layer on every pull request that touches
`infra/`.
