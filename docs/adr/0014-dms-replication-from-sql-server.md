# ADR-0014: AWS DMS replicates SQL Server to Aurora, loading parents first

**Status:** Accepted (Phase 5.3)

## Context

Reads move to the new stack route by route while writes still go to legacy (ADR-0001), so Aurora must hold a copy
of the legacy data that stays current until the write cutover. The schema already exists: the project's
migrations create it before replication starts ([ADR-0013](0013-schema-migrations-through-the-data-api.md)), with
snake_case names, foreign keys and the legacy `rowversion` kept as `row_version`
([column map](../sqlserver-to-postgresql.md)).

On a self-managed SQL Server, AWS DMS reads changes through SQL Server replication for tables with primary keys,
which all four have. The legacy server's boot prepares that (Phase 5.2): full recovery, a full backup, a local
distributor and a `dms` login. AWS DMS cannot sign in to SQL Server with Windows authentication.

## Decision

One **AWS DMS task, full load and then ongoing changes**, in one direction, on a `dms.t3.small` replication
instance in the private subnets, created and destroyed with every session (`replication_enabled`).

- **The schema is ours.** `TargetTablePrepMode = DO_NOTHING`: DMS fills the tables the migrations created and never
  creates, drops or truncates one. Table rules rename `dbo` to `purchasedesk` and each table; one column rule per
  column maps the PascalCase names to snake_case, generated in Terraform from a single map.
- **Parents load first; foreign keys stay on.** DMS loads tables in parallel by default, and a line can arrive
  before its order. Instead of switching foreign keys off with `session_replication_role = replica`, which needs
  `rds_superuser` on Aurora, the task loads **one table at a time** (`MaxFullLoadSubTasks = 1`) in `load-order`:
  suppliers, orders, lines, then the audit log. Ongoing changes are applied in commit order. The data is a few
  thousand rows, so loading serially costs seconds. If it ever fails on a foreign key, the fallback is to add the
  foreign keys after the full load, which keeps the target user unprivileged.
- **Least privilege on Aurora.** The `dms` role (migration `0002_dms_role.sql`) can read and change rows in the four
  tables (and the lag probe's heartbeat, migration 0003) and keep DMS's control tables in `awsdms_control`, and nothing else: no superuser, no ownership, no DDL.
  `make db-test` proves each of these. On SQL Server the `dms` login is a sysadmin, an accepted trade-off
  (docs/security.md).
- **No real password in Terraform.** DMS refuses an endpoint without a password, so both are created with a fixed,
  non-secret placeholder that Terraform then ignores, and the task is created stopped.
  `scripts/dms.sh start` (run by `make up`) reads the two passwords from Parameter Store (`make secrets`), sets them
  on the endpoints and on the `dms` role through private temporary files, tests both connections from the
  replication instance, starts the task and waits for the full load. Secrets Manager was not used: DMS needs the
  host in such a secret, and the legacy server's address changes every session.
- **Validation on, and checked independently.** DMS compares source and target rows during the full load and for
  every change after it. `make verify` (run by `make up`) requires that state to be clean, then compares row counts
  and SHA-256 checksums per table that it computes itself: each row in one canonical text format, in primary key
  order, hashed as UTF-8 inside each database, so only the hashes travel. During the write freeze the cutover runs it
  with `--freeze`: DMS delays validating each change by the replication latency, so the rows written just before the
  freeze can still be pending, and waiting for them added 30 to 64 s to the freeze. A failed or suspended record
  still fails it; the checksums, which compare every row, decide the rest.
  `make verify-test` proves the format against SQL Server 2019 and PostgreSQL 17 in Docker.
- **Lag measured directly, and alarmed.** DMS publishes `CDCLatencySource` and `CDCLatencyTarget` only while
  changes flow, so an idle task says little. `make lag` (run by `make up`) inserts heartbeat rows into
  `dbo.ReplicationHeartbeat` on SQL Server, stamped with SQL Server's clock; DMS copies them as a fifth table, and
  Aurora stamps each arrival with its own clock (`received_at`, a column DMS does not write). Both clocks are AWS's
  synchronised time, so the difference is the lag itself, without the probe's own round trips. A probe table keeps
  application rows, and their `rowversion`, untouched. `SentAt` is `datetime`, like the application's columns:
  DMS validation reported every `datetime2(3)` value as mismatched (`.702` against `.702000`), while `datetime`
  values copied by ongoing replication validate. An EventBridge rule on DMS task `Failure` events and a
  CloudWatch alarm on `CDCLatencyTarget` over 60 seconds for two 5-minute periods (missing data is not a breach)
  notify the bootstrap layer's alerts topic.
- **Encrypted connections** to both databases (`ssl_mode = require`). The two security group rules admit the
  replication instance only: SQL Server on 1433, PostgreSQL on 5432.
- **Account roles.** DMS needs `dms-vpc-role` and `dms-cloudwatch-logs-role`, fixed names, one per account. They
  live in the bootstrap layer: free, and a role made moments before the instance often fails IAM's propagation delay.

## Consequences

- `make up` gains a replication step and `make down` stops the task before the destroy; the replication instance is
  created alongside the other slow resources. Aurora does not pause while the task is connected.
- What DMS cannot carry is caught elsewhere: sequences are not advanced (behaviour 10, `make cutover`). Ongoing
  changes do carry each new `rowversion` value (behaviour 11): in the Phase 5.3 session an approval made through the
  front door reached Aurora in 6 seconds with the same 8 bytes the legacy API returned.
- The boot script adds `dbo.ReplicationHeartbeat` to the legacy database for the lag probe; the legacy app never
  reads it.
- DMS adds objects to the legacy database: its publication, `syncobj_*` views and an `awsdms_truncation_safeguard`
  table. They are not removed with the task; the server itself is destroyed every session and decommissioned in
  Phase 9. In full recovery with no log backups, the legacy transaction log grows while the server runs; for a
  session that is harmless.
- **Fallback** (the plan's risk table): if ongoing replication cannot be made to work, the task becomes full load
  only, and the write cutover freezes writes for longer.
