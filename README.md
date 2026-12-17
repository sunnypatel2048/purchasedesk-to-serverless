# PurchaseDesk to Serverless

**A live migration of a legacy .NET Framework and SQL Server application to AWS serverless, with every step measured.**

PurchaseDesk is a small purchase-order application built the way many real ones
still run: ASP.NET Web API 2 on .NET Framework 4.8, hosted in IIS on Windows
Server, with its business rules in SQL Server stored procedures. This repository
migrates it to AWS Lambda, Amazon API Gateway and Amazon Aurora PostgreSQL while
traffic keeps flowing.

[![legacy](https://github.com/sunnypatel2048/purchasedesk-to-serverless/actions/workflows/legacy.yml/badge.svg)](https://github.com/sunnypatel2048/purchasedesk-to-serverless/actions/workflows/legacy.yml)
[![app](https://github.com/sunnypatel2048/purchasedesk-to-serverless/actions/workflows/app.yml/badge.svg)](https://github.com/sunnypatel2048/purchasedesk-to-serverless/actions/workflows/app.yml)
[![infra](https://github.com/sunnypatel2048/purchasedesk-to-serverless/actions/workflows/infra.yml/badge.svg)](https://github.com/sunnypatel2048/purchasedesk-to-serverless/actions/workflows/infra.yml)
[![nightly leftovers check](https://github.com/sunnypatel2048/purchasedesk-to-serverless/actions/workflows/nightly.yml/badge.svg)](https://github.com/sunnypatel2048/purchasedesk-to-serverless/actions/workflows/nightly.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

## Highlights

All numbers are measured, from [`docs/measurements.md`](docs/measurements.md).

- **The whole migration, unattended, four times in a row.** `make up && make migrate; make down` took 87 to 89
  minutes each time. Every stage passed, no alarm fired, and nothing was left in the account afterwards.
- **Reads moved with no failed request.** Each run sent 10,298 to 10,332 requests while every read route went to
  10%, 50% and 100% on the new side, and none failed. `make rollback` returns every route to legacy in 62 to 66 s.
- **One write cutover, and no order lost.** In seven cutovers under load, writes were frozen for 158 to 218 s. In
  the four unattended runs, all 2,490 orders that clients were told were created are in Aurora, none twice. An
  aborted cutover was rehearsed under the same load: all 485 orders stayed on SQL Server, and no write reached the
  new side.
- **"The same behaviour" has a precise meaning.** 38 API responses and 2 export files were recorded from the legacy
  app on Windows before anything moved. The new side matches every one of them, except 2 listed differences. The
  249 lines of T-SQL in the stored procedures became a tested C# library.
- **The data is proven, not assumed.** Each database hashes its own rows, table by table, and the hashes must be
  equal at every cutover. A change on SQL Server reached Aurora in 0.15 to 0.54 s.
- **The Windows server was removed under load.** `make decommission` took 11m41s to 12m29s, while 13,804 to 13,854
  requests went through the front door. None failed, and none was answered by legacy.

## Architecture

During the migration both systems run, and one CloudFront distribution decides which answers each request. A
CloudFront Function reads each route's weight from a KeyValueStore, so moving traffic, or rolling it back, is a key
update, not a deployment ([ADR-0004](docs/adr/0004-cloudfront-function-front-door.md)).

```mermaid
flowchart LR
  clients["Clients<br/>API key + Cognito token"] -->|HTTPS| cf["CloudFront<br/>router function,<br/>weights in a KeyValueStore"]
  cf -->|"VPC origin<br/>(private)"| iis["Windows Server 2022, IIS<br/>ASP.NET Web API 2<br/>.NET Framework 4.8"]
  iis --> sql[("SQL Server 2019<br/>7 stored procedures")]
  cf --> apigw["API Gateway HTTP API<br/>Cognito JWT authorizer"]
  apigw --> fns["Lambda, .NET 10, arm64<br/>suppliers-read, orders-read,<br/>orders-write"]
  fns -->|IAM sign-in| aurora[("Aurora PostgreSQL<br/>Serverless v2")]
  fns --> ddb[("DynamoDB<br/>idempotency keys")]
  sql -->|"AWS DMS<br/>full load + ongoing changes"| aurora
  sched["EventBridge Scheduler<br/>01:30 UTC"] --> export["export function"]
  export --> aurora
  export --> s3[("S3<br/>nightly CSV")]
```

After `make decommission` the Windows server, SQL Server, DMS and the legacy origin are gone. The front door keeps
its URL, with API Gateway as its only origin, and nothing left bills by the hour while idle.

```mermaid
flowchart LR
  clients["Clients<br/>Cognito token"] -->|HTTPS| cf["CloudFront<br/>router function"]
  cf --> apigw["API Gateway HTTP API<br/>Cognito JWT authorizer"]
  apigw --> fns["Lambda, .NET 10, arm64<br/>suppliers-read, orders-read,<br/>orders-write"]
  fns -->|IAM sign-in| aurora[("Aurora PostgreSQL<br/>Serverless v2, 0 to 2 ACU")]
  fns --> ddb[("DynamoDB<br/>idempotency keys")]
  sched["EventBridge Scheduler"] --> export["export function"]
  export --> aurora
  export --> s3[("S3<br/>nightly CSV")]
```

Everything runs in one VPC with no public subnets and no NAT gateway
([ADR-0011](docs/adr/0011-private-network-without-nat.md)). Terraform builds it in three layers: a persistent
bootstrap layer, the Windows image, and the platform that each session creates and destroys
([ADR-0007](docs/adr/0007-terraform-three-layers.md)).

## How the migration runs

`make migrate` runs the whole migration in one command after a fresh `make up`, in the order the
[assessment](docs/assessment.md#6-sequence-and-rollback) set. Each stage has a check that must pass before the next
one starts.

1. **Prove parity while nothing has moved.** `make parity` sends every recorded read through the front door to both
   sides and compares the answers with the golden files. `make export-check` compares the nightly export in S3 with
   the legacy program's CSV, byte for byte.
2. **Move the reads.** `make shift-load` takes every read route to 10%, 50% and 100% on the new side under k6 load,
   waiting at each step until the nearest CloudFront edge serves the new weight. Clients are split by a hash of
   their client ID, so each one stays on one side. No request may fail.
3. **Cut over the writes, once.** `make cutover-load` runs `make cutover` two minutes into a 10-minute k6 run.
   Every order a client was told was created must then be in Aurora, once.
4. **Decommission.** `make decommission` removes the Windows server, DMS and the legacy origin while k6 keeps
   sending requests. Every request must be answered, and by the new side.

Afterwards no project alarm may have gone into ALARM since the run started. `make migrate` stops at the first stage
that fails and says what to do; a rerun starts at the first stage not done.

The write cutover is the one step with no way back after it, so it is the most guarded:

```mermaid
sequenceDiagram
  autonumber
  participant C as make cutover
  participant E as Front door (KeyValueStore)
  participant L as SQL Server
  participant D as AWS DMS
  participant A as Aurora
  C->>E: writes-frozen = true (writes answered 503)
  C->>L: deny the app its two writing procedures
  C->>E: write weights to 100, still frozen
  C->>L: heartbeat row
  L-->>A: replicated by DMS: drained
  C->>L: make verify --freeze
  C->>A: row counts and checksums, table by table
  C->>D: stop the task
  C->>A: sequences moved past the copied ids
  Note over C,E: at least 90 s after the weights, so every edge has them
  C->>E: writes-frozen = false
  C->>E: one test order, answered by the new side
```

A failure before the switch undoes every step, and `make cutover-load ABORT=1` rehearses that under load. After the
switch, Aurora holds orders SQL Server does not, so the way out is to fix forward
([ADR-0001](docs/adr/0001-staged-migration.md)).

## Results

From four unattended runs of `make up && make migrate; make down` on 2026-12-16, unless the row says otherwise.

| Measurement | Result |
|---|---|
| The whole cycle: `make up`, `make migrate`, `make down` | 87m17s to 88m50s (about 18, 47 and 23 minutes) |
| Read parity; export | 22 of 22 reads equal (1 listed difference); 4 of 4 days of exports equal, byte for byte |
| Requests while every read route moved to 100%; failed | 10,298 to 10,332; 0 |
| p95 latency from a Mac, legacy against new, during the read shift | 54 to 59 ms against 73 to 110 ms |
| `make rollback`: every route back to legacy (Phase 7.3) | 62 to 66 s from 100%; 63 s from 50% under load |
| Write freeze, from the freeze to the first order on new (target 180 s) | 158 to 218 s; 197 s after the verify fix ([why](docs/measurements.md#phase-94-four-unattended-runs-of-the-whole-migration-2026-12-16)) |
| Orders acknowledged during the cutovers, and in Aurora | 2,490 and 2,490: none lost, none twice, none with the wrong status |
| Aborted cutover under load (Phase 8.6) | 485 orders acknowledged, 485 on SQL Server, 0 written to new |
| Replication lag, SQL Server to Aurora (Phase 5.5) | 0.15 to 0.54 s |
| `make decommission` under load | 11m41s to 12m29s; 13,804 to 13,854 requests, 0 failed, 0 answered by legacy |
| Aurora Serverless v2, capped at 2 capacity units, through each `make migrate` | 1.56 to 1.71 units on average, CPU 35% |
| Lambda cold start, .NET 10 on arm64 (Phase 6.6) | 1.95 to 2.55 s, of which init 342 to 487 ms; SnapStart did not help ([ADR-0016](docs/adr/0016-managed-runtime-without-snapstart.md)) |
| Alarms during the runs; left in the account afterwards | 0; nothing |

Full results and method: [`docs/measurements.md`](docs/measurements.md).

**What did not go to plan.**
- **Throttled requests.** The account's Lambda concurrency quota was 10. The first read shift under load
  (Phase 7.2) had 11 failed requests out of 10,336, because the shift's own edge check used up that quota. A cutover
  under load in Phase 9.2 had 2 throttled reads. The edge check was changed, the quota was raised to 1,000, and no
  run since has had a failed request.
- **The freeze target.** Four of the seven cutovers under load missed the 180 s target. Before the fix, `make verify`
  waited for DMS to validate the last rows written; `make verify --freeze` removed that wait. The one miss after it
  (197 s) was CloudFront: what remains is the time each change to the KeyValueStore takes to reach the edge, at
  both ends of the freeze.

## What's here so far

| Folder | Contents |
|---|---|
| [`legacy/`](legacy) | The "before" system, frozen: the ASP.NET Web API 2 app, the nightly CSV export, the SQL Server schema, deterministic seed data and seven stored procedures, and their tests |
| [`src/`](src) | The "after" system: .NET 10 Lambda functions (ASP.NET Core minimal APIs, Npgsql and Dapper) and the `PurchaseDesk.Domain` library that holds what the stored procedures did. The read functions `suppliers-read` and `orders-read`, the nightly `export`, and `orders-write` (create, approve and reject; deployed, but sent no writes until the cutover) |
| [`golden/`](golden) | What the legacy system actually returns, recorded on Windows: 38 API responses and 2 export files. The definition of "equivalent" for the new system ([ADR-0009](docs/adr/0009-golden-files-define-equivalent.md)) |
| [`docs/assessment.md`](docs/assessment.md) | The migration assessment: current state, risks, strategy per component, target architecture, sequence and rollback |
| [`docs/sqlserver-to-postgresql.md`](docs/sqlserver-to-postgresql.md) | Column-by-column type map and the behaviour differences between the two engines |
| [`docs/measurements.md`](docs/measurements.md) | Every measured number, with how and when it was taken |
| [`docs/adr/`](docs/adr) | Decision records: why the migration is built the way it is |

The legacy app targets .NET Framework 4.8 and compiles on a Mac with `dotnet build`; it runs and is tested on
GitHub's Windows runners against SQL Server 2019 ([`legacy.yml`](.github/workflows/legacy.yml)).

The new functions run on a Mac with no AWS. `make dev-db` starts PostgreSQL 17 in Docker holding exactly the legacy
seed: SQL Server 2019 loads the legacy scripts, the rows are copied across, and `verify.sh`'s checksums prove the copy.
`make run-suppliers` and `make run-orders` serve the read routes on ports 5101 and 5102, and `make run-orders-write`
the write routes on 5103, against a second copy of the seed so writes never change what the read tests count, and
DynamoDB Local for order creation's idempotency keys.
`make app-test` runs the unit and integration tests ([`app.yml`](.github/workflows/app.yml) runs it on every pull
request), each function signed in as its own database user. `make package-app` builds the Lambda zips and their manifest; on merge,
[`app-release.yml`](.github/workflows/app-release.yml) publishes them to the artifact bucket keyed by commit.

## Running a session

Everything that costs money by the hour is created at the start of a session and destroyed at the end. Once per
AWS account: the bootstrap layer ([`infra/bootstrap`](infra/bootstrap)), `make image` (about an hour) and
`make secrets`. Then, each session:

```bash
make up        # about 13 minutes; ends with the legacy app answering over HTTPS through CloudFront
make migrate   # the whole migration under k6 load: the checks, reads, writes, then decommission (about 45 minutes)
make parity    # every read golden request through the front door to legacy and to new, compared
make coldstart # cold starts of the new functions, as Lambda reports them
make shift ROUTE=orders-get PCT=10   # send 10% of clients to new on one read route (ROUTE=reads: all four)
make rollback  # every route back to legacy, timed until the front door answers from legacy
make cutover   # the write cutover, once every read route is at 100: freeze, drain, verify, writes to new
make cutover-load # the same under k6 load: failed requests, the freeze as k6 saw it, every order counted
make cutover-load ABORT=1 # the abort rehearsal: undone just before the switch, every order counted on SQL Server
make decommission # after the cutover: the Windows server, DMS and the legacy origin removed; new answers everything
make shift-load   # every read route to 10%, 50% and 100% under k6 load: failed requests and latency per side
make export-check # the nightly export from S3 against the legacy program's CSV, byte for byte, day by day
make status    # what is running and roughly what it costs (about $0.13 an hour, plus Aurora while awake)
make down      # about 23 minutes; ends with a leftovers report that must be empty
make cost      # this month's spend by service, from Cost Explorer ($0.01 a run; any time, no session needed)
make cost FROM=2026-12-16 TO=2026-12-17 # those days by usage type: legacy, serverless, migration, persistent, other
```

`make up` also deploys the newest app release as two Lambda functions behind an API Gateway HTTP API, which accepts
Cognito client credentials tokens ([ADR-0015](docs/adr/0015-function-identity-iam-database-and-cognito.md)), and checks
each answers with a token and refuses without one. The front door has the API as a second origin, at 0% of traffic.
API Gateway calls each function's `live` alias. A third function, the nightly export, has no route: EventBridge
Scheduler invokes it at 01:30 UTC, and it writes yesterday's approved orders to an S3 bucket in the legacy CSV's exact
bytes (Windows-1252, CRLF, en-US formats). `TF_VAR_app_snapstart=true make up` publishes the functions with
SnapStart snapshots, so `make coldstart` can measure cold starts with and without it.

Every function sends X-Ray traces, with a subsegment for each AWS call and each database operation. Alarms on front
door and API errors, throttles, export failures and the legacy server's status checks email the alerts topic, and one
CloudWatch dashboard shows legacy against new, the API, each function and Aurora; `make status` lists each alarm's state
and links the dashboard ([ADR-0017](docs/adr/0017-observability-traces-alarms-dashboard.md)).

`make up` also creates Aurora and applies the schema migrations in `database/migrations` through the RDS Data API
([ADR-0013](docs/adr/0013-schema-migrations-through-the-data-api.md)). Then AWS DMS copies the legacy data into it and keeps
it current ([ADR-0014](docs/adr/0014-dms-replication-from-sql-server.md)), and `make verify` (which `make up` runs)
compares the two databases: DMS's validation, then row counts and checksums per table. `make lag` (also run by
`make up`) times heartbeat rows from SQL Server to Aurora, and alarms email the alerts topic if the task fails or
changes take over a minute to arrive. With no AWS, `make db-test`
checks the migrations against PostgreSQL 17 in Docker, and `make verify-test` checks those checksums against SQL Server
2019 and PostgreSQL 17.

`make cutover` moves the three write routes to new in one step, with a short write freeze: the front door answers
writes 503 and the legacy app is denied its two writing procedures on SQL Server, a heartbeat proves DMS has drained,
`make verify --freeze` must pass (no failed DMS validation record, and the checksums equal), DMS stops, the PostgreSQL
sequences move past the copied ids, and the freeze lifts once the write weights have reached every edge server. It
sends one test order and prints the freeze window. A failure before the switch is undone; after it there is no way
back to legacy. `make cutover-load` runs it two minutes into a 10-minute k6 run: no read may fail, a write may be
refused only inside the cutover's own freeze, and Aurora must then hold exactly the orders k6 was answered for. With
`ABORT=1` the cutover runs up to the moment before the switch (DMS stopped, sequences reset) and is then undone, under
the same load: no write may reach new, SQL Server must hold exactly the orders k6 was answered for, and afterwards
everything is as before the cutover, with Aurora equal to SQL Server again. `make cutover-test` runs the cutover's
steps, refusals and undo against fake AWS commands, and checks that analysis on fixture files, in seconds.

`make decommission` ends the migration: the same Terraform with `legacy_enabled` and `replication_enabled` false
([ADR-0007](docs/adr/0007-terraform-three-layers.md)). It runs only once the cutover is done (every route at 100, no
freeze, DMS stopped), and applies in two steps, each plan checked first. The detach changes only the distribution
and its router, so the front door stops using the legacy origin (CloudFront will not delete a VPC origin a
distribution still uses). The delete may remove only the legacy server, DMS, the VPC origin and the Systems Manager
endpoints. The front door keeps its URL and KeyValueStore, with API Gateway as its only origin. Afterwards every
request through it must be answered by new, even one forced to legacy, and the legacy API key alone gets 401.
`make up` then refuses until `make down`, and `make down` destroys what is left. `make decommission-test` checks
all this against fake AWS commands, in seconds.

`make migrate` runs the whole migration as one command after a fresh `make up`. First come `make parity` and
`make export-check`, as gates while nothing has moved. Then `make shift-load` and `make cutover-load` run, each under
its own k6 run. Last, `make decommission` runs with k6 going through it: every request must be answered, and by new.
It stops at the first stage that fails and says what to do next; a rerun starts at the first stage not done.
Afterwards no project alarm may have gone into ALARM during the run, and it reports Aurora's highest capacity and its
minutes at the maximum. `make migrate-test` checks the order, reruns and refusals against fake stages, in seconds.

`make cost` counts usage before credits, since credits would make any project look free. With `FROM` and `TO` it
lists every usage type with its quantity and rate, labelled with the part of the system it pays for: the Windows
server, its disk and endpoints are legacy; DMS, the front door's KeyValueStore API calls and the RDS Data API are
migration. A day is settled 48 hours after it ends; until then, or while a day has no data, it reports
`status=INCOMPLETE`. `make cost-test` checks the labels and totals against fake Cost Explorer answers.

## License

[MIT](LICENSE)
