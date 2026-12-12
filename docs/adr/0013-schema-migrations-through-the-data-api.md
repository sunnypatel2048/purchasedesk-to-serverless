# ADR-0013: Schema migrations run through the RDS Data API

**Status:** Accepted (Phase 5.1)

## Context

The PostgreSQL schema is created by the project's own migrations before AWS DMS starts
([ADR-0005](0005-aurora-postgresql-serverless-v2.md)). Aurora sits in subnets with no route to the internet
([ADR-0011](0011-private-network-without-nat.md)), and its security group admits only DMS and the functions. A
migration therefore needs some path into the VPC, and it runs at every `make up`, because the cluster is created
fresh each session. The cluster also pauses when idle, and resumes in about 15 seconds.

## Decision

Migrations are plain SQL files, `database/migrations/NNNN_name.sql`, applied in order by `scripts/db-migrate.sh`.
Against Aurora it uses the **RDS Data API** (`enable_http_endpoint`), which takes SQL over the regular AWS API, signed
with IAM, and signs in to the database with the master user secret that RDS manages. `make up` runs it after
`terraform apply`; `make db-migrate` runs it alone.

- **Once each, atomically.** Each file runs in one transaction with its row in `migrations.applied` (name and
  SHA-256). An applied file is skipped. One that changed or disappeared after it was applied stops the run.
- **One statement per call.** The Data API does not accept several statements in one call, so the runner splits files
  at a `;` that ends a line, and refuses dollar quoting. There is no PL/pgSQL to need it: the business rules move
  into C# (ADR-0005).
- **Waking the database.** A Data API call resumes a paused cluster, but does not wait for it: until the writer is
  back it answers `DatabaseResumingException` at once (measured: 14.8 s to the first answer). The runner retries
  `select 1` for up to five minutes before it starts.
- **Tested without AWS.** The same runner has a `local` transport, `psql`. `make db-test` runs every migration
  twice against PostgreSQL 17 in Docker, checks the legacy rules the schema keeps, and checks the runner's guards.
  CI runs it on every pull request that touches `database/` or the scripts.
- **Version.** Aurora PostgreSQL 17, pinned to a minor version. The Data API needs 17.4 or later, auto-pause needs
  16.3 or later, and AWS DMS supports PostgreSQL 17 targets from engine 3.5.4.

## Consequences

- No network path, VPC endpoint, bastion or extra function is needed to change the schema, and nothing about it
  depends on the legacy server, which is decommissioned later.
- Whoever can call `rds-data:ExecuteStatement` and read the master secret can change the database. That is the
  person running `make up`. CI's plan role is denied every Secrets Manager value, so it cannot use the Data API.
- Each statement is one HTTPS call, so a migration takes about a second per statement. A Data API call times out
  after 45 seconds and a transaction must not sit idle for more than three minutes between calls: fine for a schema
  of this size, not for large data changes.
- The splitting rule is a constraint on how migrations are written; the runner enforces it rather than guessing.

## Alternatives considered

- **Port forwarding through the legacy server** (Session Manager to the Aurora endpoint): ties database
  administration to the Windows server the migration removes, and needs a rule from it to Aurora.
- **A migration Lambda function in the VPC**: the most production-like, but brings the .NET build and deployment
  forward from Phase 6 only to run DDL.
- **A migration tool (Flyway, DbUp, EF Core migrations)**: each still needs a network path to the database, which is
  the actual problem; the runner here is about a hundred lines.
