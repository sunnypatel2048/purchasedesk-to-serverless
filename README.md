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

## Contents

- [Architecture](#architecture)
- [How the migration runs](#how-the-migration-runs)
- [Results](#results)
- [Cost](#cost)
- [Quickstart](#quickstart)
- [Operating it](#operating-it)
- [Local development](#local-development)
- [CI/CD](#cicd)
- [Observability](#observability)
- [Security model](#security-model)
- [Failure modes](#failure-modes)
- [Design decisions](#design-decisions)
- [What production would change](#what-production-would-change)
- [Repository layout](#repository-layout)
- [Known limitations and next steps](#known-limitations-and-next-steps)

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

## Cost

From Cost Explorer for the four unattended runs, before credits
([how](docs/measurements.md#phase-95-cost-before-and-after-the-2026-12-16-runs-read-on-2026-12-20)).

| Per hour | Legacy, busy or idle | Serverless, at 11.5 requests a second |
|---|---|---|
| Windows server, disk and two interface endpoints | $0.085 | None |
| Aurora, 1.63 capacity units on average | None | $0.196 |
| API Gateway and Aurora I/O | None | $0.045 |
| **As billed** | **$0.085** | **$0.241** |
| At list price, without the free tiers | $0.085 | $0.556 |

**Serverless is not cheaper under steady load.** It costs about 2.8 times as much per hour here. It saves money when
traffic has quiet periods: legacy costs $2.04 a day whether anyone uses it or not, while a paused Aurora is billed only
for storage. By estimate, serverless is cheaper below about 8.5 hours of this load a day, or 3.7 at list price.

- **The licence is the saving this demo cannot show.** It runs SQL Server Developer edition, which is free and not
  licensed for production. By list price, Standard adds $0.48 an hour to a server with 4 vCPUs.
- **Tracing is not free at scale.** X-Ray stored a trace for nearly every request. At list price that is $0.20 an
  hour, the largest cost after Aurora.
- **The migration itself** cost about $0.50 a run, everything included. Between sessions, the Windows image's snapshot
  costs about $1.47 a month.

## Quickstart

### Prerequisites

| Tool | Used for |
|---|---|
| AWS account, [AWS CLI v2](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html) and admin credentials | Everything in AWS |
| [Terraform](https://developer.hashicorp.com/terraform/install) 1.10 or later | The bootstrap and platform layers |
| [Packer](https://developer.hashicorp.com/packer/install) 1.16 or later | `make image`, the Windows image |
| [.NET 10 SDK](https://dotnet.microsoft.com/download) | Building and testing the functions, and building the legacy app |
| Docker | k6, PostgreSQL 17, SQL Server 2019 and DynamoDB Local, for the load tests and local development |
| `jq`, [GitHub CLI](https://cli.github.com/) | The scripts; CI setup and the branch ruleset |
| tflint, Checkov (optional) | `make lint-infra` |

### One-time setup

```bash
git clone https://github.com/sunnypatel2048/purchasedesk-to-serverless.git && cd purchasedesk-to-serverless
```

**1. The persistent layer**: the state and artifact buckets, the CI roles, the alerts topic, DMS's account roles and
the Cognito user pool. Copy `infra/bootstrap/terraform.tfvars.example` to `terraform.tfvars`, set `alerts_email`,
then follow [`infra/bootstrap/README.md`](infra/bootstrap/README.md): it creates the state bucket and moves its own
state into it. Confirm the subscription email that arrives.

**2. Secrets.** Kept in Parameter Store, never in Terraform or Git:

```bash
make secrets   # the legacy API key, the two DMS passwords, the override token and the API's Cognito client
```

**3. The Windows image** (about an hour): Windows Server 2022 with IIS and SQL Server 2019 Developer.

```bash
make image
```

**4. CI and the first releases.** Every merge to `main` publishes the legacy and app releases that `make up`
deploys. Set the repository secrets, protect `main`, then publish the first releases by hand:

```bash
terraform -chdir=infra/bootstrap output -json ci_role_arns | jq -r .plan | gh secret set AWS_PLAN_ROLE_ARN
terraform -chdir=infra/bootstrap output -json ci_role_arns | jq -r .push | gh secret set AWS_PUSH_ROLE_ARN
terraform -chdir=infra/bootstrap output -raw state_bucket | gh secret set TF_STATE_BUCKET
terraform -chdir=infra/bootstrap output -raw artifact_bucket | gh secret set ARTIFACT_BUCKET
sed -n 's/^alerts_email *= *"\(.*\)".*/\1/p' infra/bootstrap/terraform.tfvars | gh secret set TF_VAR_ALERTS_EMAIL
make ruleset
gh workflow run release.yml --ref main
gh workflow run app-release.yml --ref main
```

> **Running it from a fork?** Set `github_repository`, `github_owner_id` and `github_repository_id` in
> `infra/bootstrap/variables.tf`, so the CI roles trust your repository, and `other_projects` to the prefixes of
> anything else in the account whose secrets CI must not read.

### Every session

```bash
make up        # about 18 minutes: legacy, DMS, Aurora and the functions, each checked; prints the front door's URL
make migrate   # about 47 minutes: the whole migration under load, ending with the Windows server removed
make down      # about 23 minutes: everything the session created, then a leftovers report that must be empty
```

While both systems run, `make status` estimates about $0.13 an hour, plus Aurora while it is awake. `make down`
after every session matters, and a nightly CI job checks for anything left behind.

## Operating it

Each step of the migration can also be run on its own. The scripts print a `RESULT` line for each thing they
check, which is what `make migrate` and the measurements read.

| Command | What it does |
|---|---|
| `make up` / `make down` | The whole platform up from nothing, every part checked / down to the persistent layer, with a leftovers report |
| `make status` | What is running, the routes' weights, the replication, each alarm's state and the dashboard's link, and roughly what it costs |
| `make verify` / `make lag` | SQL Server against Aurora: DMS validation, then row counts and checksums per table / how long a change takes to reach Aurora |
| `make parity` | Every recorded read through the front door to legacy and to new, compared with the golden files |
| `make export-check` | The nightly export in S3 against the legacy program's CSV, byte for byte, day by day |
| `make shift ROUTE=orders-get PCT=10` | Send 10% of clients to new on one read route (`ROUTE=reads`: all four), waiting for the edge |
| `make shift-load` | Every read route to 10%, 50% and 100% under k6 load: failed requests and latency per side |
| `make rollback` | Every route back to legacy, timed until the front door answers from legacy. Refuses after the write switch |
| `make cutover` | The write cutover, once every read route is at 100 ([above](#how-the-migration-runs)) |
| `make cutover-load` | The same under k6 load: failed requests, the freeze as clients saw it, and every order counted in Aurora. `ABORT=1` rehearses an abort and counts on SQL Server |
| `make decommission` | After the cutover: removes the Windows server, DMS and the legacy origin, applying two plans each checked first, then checks new answers everything |
| `make migrate` | All of the above in order, under load; a rerun starts at the first stage not done |
| `make load` | k6 through the front door: `PROFILE=baseline`, `step` or `steady` |
| `make coldstart` | Cold starts of the new functions, as Lambda reports them |
| `make cost` | Spend before credits, from Cost Explorer: this month by service, or `FROM=` and `TO=` by usage type, labelled legacy, serverless, migration, persistent or other. $0.01 a run; no session needed |
| `make leftovers` | Anything this project left in AWS outside the persistent layers |

`make up` refuses once a platform has been decommissioned, so every cycle starts from nothing. `make decommission`
refuses until the cutover is done, and fails if its plan would change anything other than what it removes.

`make cost` counts usage before credits, since credits would make any project look free. A day is settled 48 hours
after it ends; until then, or while a day has no data, it reports `status=INCOMPLETE`.

## Local development

The new side runs on a Mac with no AWS:

```bash
make dev-db            # PostgreSQL 17 in Docker holding exactly the legacy seed, and DynamoDB Local
make app-test          # the functions' unit and integration tests, each function signed in as its own user
make run-orders        # orders-read on http://127.0.0.1:5102 (run-suppliers: 5101; run-orders-write: 5103)
make package-app       # the Lambda zips and their manifest, as CI builds them
```

`make dev-db` loads the legacy scripts into SQL Server 2019 in Docker, copies the rows into PostgreSQL, and proves
the copy with the same checksums as `make verify`. The write function runs against a second copy, so writes never
change what the read tests count.

The legacy app targets .NET Framework 4.8 and compiles on a Mac with `dotnet build`. It runs and is tested on
GitHub's Windows runners against SQL Server 2019 ([`legacy.yml`](.github/workflows/legacy.yml)).

The scripts that drive AWS are tested without it: against fake AWS commands in seconds, or against the real
databases in Docker.

```bash
make cutover-test decommission-test migrate-test cost-test   # the migration's scripts and their refusals
make db-test verify-test   # the schema migrations; the checksums against SQL Server 2019 and PostgreSQL 17
make test-edge             # the front door's router function
make lint-infra            # terraform fmt, tflint, Checkov and packer validate, as CI runs them
```

## CI/CD

| Workflow | Runs on | What it does |
|---|---|---|
| [`legacy.yml`](.github/workflows/legacy.yml) | Every pull request; works when `legacy/` or `golden/` changed | Builds the legacy app and its IIS layout on GitHub's Windows runners, loads SQL Server 2019, and runs the golden-file, procedure and API tests |
| [`legacy-frozen.yml`](.github/workflows/legacy-frozen.yml) | Every pull request | Fails if `legacy/` or `golden/` changed, unless the pull request carries the `legacy-build-fix` label |
| [`app.yml`](.github/workflows/app.yml) | Every pull request; works when `src/` changed | Builds the functions, runs the unit and integration tests against PostgreSQL 17 holding exactly the legacy seed, and the parity tests against the golden files |
| [`infra.yml`](.github/workflows/infra.yml) | Every pull request; works when `infra/`, the migrations or their scripts changed | `terraform fmt`, tflint, Checkov, `packer validate`, the script tests, and a plan of each layer, summarised in a comment |
| [`release.yml`](.github/workflows/release.yml), [`app-release.yml`](.github/workflows/app-release.yml) | Pull requests; merges to `main` | Package and scan; on `main`, publish an immutable release keyed by commit ([ADR-0010](docs/adr/0010-releases-keyed-by-commit.md)) |
| [`nightly.yml`](.github/workflows/nightly.yml) | Every night | Fails if anything the platform layer creates is still in the account |

`main` takes changes only through pull requests, and "app passed", "infra passed", "legacy passed" and "legacy/ and
golden/ are frozen" must pass ([`main.json`](.github/rulesets/main.json), `make ruleset`). CI reaches AWS through
OIDC with two roles: a read-only one for plans and the nightly check, and one that may only write releases. There is
no apply role: only a person applies infrastructure.

## Observability

- **Traces.** Every function sends X-Ray traces, with a subsegment for each AWS call and each database operation by
  name, never a query's parameters. A cold start shows its init, then the first connection's IAM token and TLS.
- **Logs.** The functions log JSON through Lambda's own log format, so every line carries its request and trace ID.
- **Alarms.** Five alarms email the alerts topic: front door 5xx, API 5xx, function throttles, export errors, and the
  legacy server's status check. DMS adds two more alerts: a task failure and a lag of over a minute. Each threshold
  keeps a normal cycle quiet, the write freeze included, and `make migrate` fails if any alarm fired during the run.
- **One dashboard** shows legacy against new at the front door, the API, each function and Aurora. `make status`
  lists each alarm's state and links it ([ADR-0017](docs/adr/0017-observability-traces-alarms-dashboard.md)).

## Security model

The full notes, with every trade-off and what production would do instead, are in
[`docs/security.md`](docs/security.md).

- **No long-lived AWS keys.** CI uses OIDC roles that trust only this repository, and fork pull requests get no AWS
  credentials. The plan role is read-only and is denied the secrets in Parameter Store and Secrets Manager.
- **Nothing in the VPC is reachable from the internet.** There are no public subnets and no NAT gateway. The Windows
  server has no public address and no RDP or WinRM, admits HTTP only from CloudFront's origin-facing addresses, and
  is administered through Systems Manager.
- **Every caller and every function has its own identity.** Clients use Cognito client credentials: the read routes
  need the `purchasedesk/read` scope and the write routes `purchasedesk/write`, checked by API Gateway before any
  function runs. Each function has its own IAM role and signs in to Aurora as its own database user with an IAM
  token, with only the grants its queries need: `orders_write` cannot delete anything.
- **No secret in Terraform, Git or logs.** The application secrets are created by `make secrets` in Parameter Store.
  RDS keeps and rotates Aurora's master password, and Cognito keeps the client secret.
- **Releases cannot be overwritten.** Each is written once. Every package's SHA-256 is checked before upload and
  before use, and a known vulnerability rated High or Critical stops the release.
- **Accepted for a demo:** the DMS login is a SQL Server sysadmin; CI's read-only role can read the front door's
  override token from the KeyValueStore; the front door uses CloudFront's default certificate with no WAF; and
  encryption uses AWS managed keys.

## Failure modes

| What goes wrong | What happens | Rehearsed |
|---|---|---|
| A read route misbehaves on new | `make rollback` returns every route to legacy | 62 to 66 s from 100%; 63 s from 50% under load |
| A cutover step fails before the switch | The cutover undoes every step: writes go back to legacy and DMS restarts | `make cutover-load ABORT=1`: 485 of 485 orders on SQL Server, 0 on new |
| A client writes during the freeze | The front door answers 503 with `Retry-After: 30`; nothing reaches either side | Every refusal fell inside its freeze window |
| A client sends the same order twice | With an `Idempotency-Key`, one order and the same answer (legacy made two) | Unit and integration tests |
| A decision carries a stale version | 409, as legacy answered: the order changed since the client read it | Write parity (`write-03`) |
| DMS fails or falls behind | An email: on a task failure, or a lag of over a minute | `set-alarm-state`, and an EventBridge pattern test |
| A stage of `make migrate` fails | It stops, says what to do, and a rerun starts at that stage | `make migrate-test` |
| `make decommission` would change anything else | It refuses before applying | `make decommission-test` |
| A session is not torn down | The nightly check fails and emails; the account's budget alerts are the second net | The nightly run |

## Design decisions

Each decision has a short record with its context, consequences and the alternatives turned down, in
[`docs/adr/`](docs/adr/README.md).

| Decision | Chosen | Instead of |
|---|---|---|
| [Strategy](docs/adr/0001-staged-migration.md) | Replicate the data, move reads by percentage, cut writes over once | A big-bang cutover; dual writes from the application |
| [The legacy app](docs/adr/0002-real-net-framework-legacy.md) | A real .NET Framework 4.8 app on IIS, built without a Windows machine | A modern app written in the old style, in a container |
| [Front door](docs/adr/0004-cloudfront-function-front-door.md) | A CloudFront Function reading weights from a KeyValueStore | An ALB with weighted target groups; Lambda@Edge |
| [Database](docs/adr/0005-aurora-postgresql-serverless-v2.md) | Aurora PostgreSQL Serverless v2, 0 to 2 capacity units | Babelfish; RDS for SQL Server; DynamoDB |
| [Business rules](docs/adr/0018-business-rules-out-of-stored-procedures.md) | A tested C# library, with plain SQL through Dapper | PL/pgSQL; an ORM |
| [Compute](docs/adr/0006-lambda-dotnet10-arm64.md) | Lambda on the .NET 10 managed runtime, arm64 | ECS on Fargate; x86 |
| [Cold starts](docs/adr/0016-managed-runtime-without-snapstart.md) | The managed runtime, without SnapStart: measured, it does not pay | SnapStart; Native AOT; provisioned concurrency |
| ["Equivalent"](docs/adr/0009-golden-files-define-equivalent.md) | Responses recorded from the legacy app (golden files) | Hand-written expected values; comparing with a live legacy server |
| [Replication](docs/adr/0014-dms-replication-from-sql-server.md) | AWS DMS, full load and ongoing changes, checked by its own checksums | A full load only, with a long write freeze |
| [Identity](docs/adr/0015-function-identity-iam-database-and-cognito.md) | IAM sign-in per function; Cognito client credentials for callers | Database passwords; API Gateway API keys |
| [Network](docs/adr/0011-private-network-without-nat.md) | Private subnets, gateway endpoints, no NAT | A NAT gateway; public subnets |
| [Infrastructure](docs/adr/0007-terraform-three-layers.md) | Terraform in three layers: bootstrap, image, platform | One layer; CDK or SAM for the serverless half |
| [The Windows server](docs/adr/0008-prebuilt-windows-image.md) | A Packer image, configured at boot by Systems Manager ([ADR-0012](docs/adr/0012-legacy-server-configured-by-ssm.md)) | Installing SQL Server at boot; AWS's SQL Server images |
| [Schema changes](docs/adr/0013-schema-migrations-through-the-data-api.md) | Plain SQL migrations through the RDS Data API | Flyway or EF Core migrations; a migration function in the VPC |
| [Releases](docs/adr/0010-releases-keyed-by-commit.md) | Immutable releases keyed by commit, with a latest pointer in S3 | Version numbers committed back; GitHub Releases |
| [Observability](docs/adr/0017-observability-traces-alarms-dashboard.md) | X-Ray, native JSON logs, AWS metrics, five alarms, one dashboard | AWS Distro for OpenTelemetry; synthetic canaries |

## What production would change

| Area | This project | Production |
|---|---|---|
| The way back | None after the write switch: fix forward | Reverse replication from Aurora to SQL Server for a bake period |
| SQL Server | Developer edition, no licence charge | Standard or Enterprise: the licence is much of the saving |
| Database | One writer, 0 to 2 capacity units, one day of backups, no deletion protection | A reader in a second zone, a higher maximum, longer backups, deletion protection, Performance Insights |
| Replication | The DMS login is a sysadmin | AWS's non-sysadmin wrapper procedures |
| Edge | CloudFront's default certificate, no WAF or access logs, HTTP to IIS inside the VPC | A custom domain with TLS 1.2 or later, WAF, logging, a certificate on IIS |
| Network | Interface endpoints in one zone, no flow logs | Both zones, flow logs, scoped endpoint policies |
| Testing override | A token in the KeyValueStore, readable by CI's plan role | Kept out of the store, or rotated per test run |
| Tracing | Nearly every request, within the free tier | Sampled: at list price it is the largest cost after Aurora |
| Encryption | AWS managed keys | Customer managed KMS keys |
| Supply chain | Scanned, checksummed releases | Signed build provenance |
| Accounts | One account, shared with another project | Separate accounts per environment, with a plan role scoped to the managed types |

## Repository layout

```text
.
├── legacy/                  # The "before" system, frozen: Web API 2 app, nightly export, schema, seed, 7 procedures
├── golden/                  # What legacy returns: 38 API responses and 2 export files (the definition of equivalent)
├── src/                     # The "after" system: PurchaseDesk.Domain, the four functions, parity and tests
├── database/migrations/     # The PostgreSQL schema, applied in order through the Data API
├── infra/
│   ├── bootstrap/           # Persistent layer: buckets, CI roles, alerts topic, DMS roles, Cognito
│   ├── image/               # The Windows image (Packer)
│   ├── platform/            # Per-session layer, from the modules below
│   └── modules/             # network, legacy, database, dms, serverless, edge, observability
├── scripts/                 # Every make target, and its tests against fake AWS commands
├── tests/load/              # The k6 script
├── docs/                    # Assessment, measurements, security, the SQL Server to PostgreSQL map, ADRs
└── .github/                 # Workflows, Dependabot, the branch ruleset
```

## Known limitations and next steps

- **The freeze still depends on CloudFront.** After the verify fix, what is left is the time a KeyValueStore change
  takes to reach the edge, at both ends of the freeze. That is about 120 to 196 s by estimate, so a slow edge can
  still miss the 180 s target.
- **The load is synthetic.** k6 from one Mac at 10 requests a second, with 100 client IDs, on a small seeded
  database (50 suppliers, 2,000 orders). Real traffic and real volumes would need their own runs.
- **Aurora runs at its cap of 2 capacity units** for 19 to 48 minutes of each migration, at about 35% CPU, with no
  failed request. A larger load would need a higher maximum.
- **The cost of a whole day was not measured.** The serverless hour comes from 37 minutes under load, and the
  break-even assumes that Aurora stays paused whenever there is no traffic.

## License

[MIT](LICENSE)
