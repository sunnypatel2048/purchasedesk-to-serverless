# Measurements

Every number the project claims, recorded on the day it was measured, with how it was taken. Nothing here is
estimated or rounded to look tidy; estimates are labelled as such. Later phases add rows; earlier rows are not
rewritten.

## Phase 0: proving the setup (2026-11-16 to 2026-11-21)

| Measurement | Value | How | Evidence |
|---|---|---|---|
| `net48` Web API 2 project built on macOS (Apple Silicon) | 0 warnings, 0 errors | `dotnet build`, .NET SDK 10.0.400, after a stub for the missing web targets ([ADR-0002](adr/0002-real-net-framework-legacy.md)) | spike, PR #1 |
| SQL Server 2019 install on GitHub's `windows-2022` runner | 3m17s and 3m54s | Step duration, two runs | [43924180581](https://github.com/sunnypatel2048/purchasedesk-to-serverless/actions/runs/43924180581), [43925410342](https://github.com/sunnypatel2048/purchasedesk-to-serverless/actions/runs/43925410342) |
| SQL Server 2019 CU32 in Docker on Apple Silicon (Rosetta): clean cycles | 3 of 3 passed; ready in 12 s, 6 s, 6 s | Wipe, start, load, check, three times in a row | spike, PR #3 ([ADR-0003](adr/0003-sql-server-2019-cu32-everywhere.md)) |
| Same container under a burst | 20,000 procedure calls in about 2 s, all correct; no restart, no OOM; 878 MiB | One T-SQL loop; `docker inspect`, `docker stats` | spike, PR #3 |
| CloudFront VPC origin, create / delete | 8m14s / 7m23s | Terraform "complete after" | spike, PR #4 ([ADR-0004](adr/0004-cloudfront-function-front-door.md)) |
| CloudFront distribution, create / delete | 3m00s / 3m14s | Terraform "complete after" | spike, PR #4 |
| Whole edge spike, `up` / `down` | 11m36s / 12m07s | Script timer | spike, PR #4 |
| KeyValueStore weight change, 0 to 100, fully applied at one edge location | about 75 s (first edge hosts at about 35 s) | 50 requests every 10 s from one client until all reached the new origin; then 650 in a row did | spike, PR #4 |
| 50% weight, 200 distinct client ids | 92 new, 108 legacy | Split test | spike, PR #4 |
| CloudFront Function compute utilisation | 8% | `aws cloudfront test-function` | spike, PR #4 |
| Leftovers after the edge spike's teardown | 0 of 11 resource checks | Leftovers script by tag and name | spike, PR #4 |

## Phase 1: the legacy application (2026-11-21)

| Measurement | Value | How | Evidence |
|---|---|---|---|
| Seed data | 50 suppliers, 2,000 orders, 8,109 lines, 3,482 audit rows; 288 half-cent lines, 403 NULL `RequiredBy` | `checks/seed-facts.sql`, pinned in `seed-expected.txt` | [seed-expected.txt](../legacy/database/seed-expected.txt) |
| Seed determinism, Docker on macOS vs Windows runner | Identical on all 19 facts, including 4 SHA-256 fingerprints | Same check in both places | [44932112917](https://github.com/sunnypatel2048/purchasedesk-to-serverless/actions/runs/44932112917) |
| Local load from nothing (schema, seed, procedures) | about 21 s | `dev.sh reset` | local |
| Stored procedure tests | 40 of 40 | `checks/procedure-tests.sql`, each case rolled back | [44936669346](https://github.com/sunnypatel2048/purchasedesk-to-serverless/actions/runs/44936669346) |
| Mutation check on the procedure tests | 3 failures with truncating `ROUND`, 0 restored | Deliberately broken procedure | local |
| API and export tests | 17 of 17 (11 smoke, 6 export) | `dotnet test` on `windows-2022` | [44936669346](https://github.com/sunnypatel2048/purchasedesk-to-serverless/actions/runs/44936669346) |
| Golden files | 40 recorded (38 API responses, 2 export files); 40 of 40 match | Characterization test on a fresh database ([ADR-0009](adr/0009-golden-files-define-equivalent.md)) | [44936669346](https://github.com/sunnypatel2048/purchasedesk-to-serverless/actions/runs/44936669346) |
| Legacy CI test job duration | 4m30s to 4m45s | Job duration, several runs | runs above |
| T-SQL to retire | 249 lines | Non-blank, non-comment lines in `legacy/database/procedures/` | `legacy-v1` |
| Legacy C# | about 800 lines | Non-blank, non-comment lines in `PurchaseDesk.Web` and `PurchaseDesk.Export` | `legacy-v1` |

## Phases 3 and 4: the image and the legacy server on AWS (2026-11-22)

| Measurement | Value | How | Evidence |
|---|---|---|---|
| Windows image build (`make image`) | 56 min (3,363 s): SQL Server download, checks and setup 19 min; saving the AMI about 30 min | Script timer and Packer timestamps; the first attempt stopped at 18 min (WinRM never came up, fixed) | PR #17 ([ADR-0008](adr/0008-prebuilt-windows-image.md)) |
| Image checks before saving | 10 of 10 (SQL Server 15.0.4510.2 Developer, `@@SERVERNAME`, Windows auth only, replication agents, Agent, IIS, ASP.NET 4.8, .NET 528449, SSM agent) | `verify.ps1` RESULT lines | PR #17 |
| Image snapshot | 31.6 GB used of 40 GB | `FullSnapshotSizeInBytes` | PR #17 |
| Legacy server: launch to registered with Systems Manager | about 3 min | Polling `describe-instance-information`; no NAT, no `ec2messages` endpoint ([ADR-0011](adr/0011-private-network-without-nat.md)) | Phase 4.2 session |
| Legacy server: launch to ready (boot script passed) | about 9.5 min; the boot script itself 353 s | Boot script RESULT lines ([ADR-0012](adr/0012-legacy-server-configured-by-ssm.md)) | Phase 4.2 session |
| Boot script re-run on the same server | 150 s, database kept, seed check skipped | Second association run | Phase 4.2 session |
| Golden `write-01-create` replayed on the server | Identical key fields: 201, id 2001, total 6.7500, line amounts 2.3500 and 4.4000 | `AWS-RunPowerShellScript` on the instance | Phase 4.2 session |
| Memory on `t3.medium` (4 GB), SQL Server capped at 1.5 GB | 1.2 to 1.3 GB free right after boot, 2.5 GB free a few minutes later; SQL Server working set 294 MB, IIS 80 MB | `Win32_OperatingSystem`, process working sets | Phase 4.2 session |
| CPU credits, unlimited mode | Balance started at 0.0; 0.26 surplus credits during boot, repaid within 5 min; `CPUSurplusCreditsCharged` 0 | CloudWatch, 5-minute periods | Phase 4.2 session |
| Platform destroy (network and legacy server) | 187 s; interface endpoints took up to 2m21s | Terraform "complete after" | Phase 4.2 session |
| Tag listings after that destroy | 11 deleted EC2 resources still listed by both the tagging API and `describe-tags`; each answered NotFound when described | Leftovers check, then per-resource describe calls | Phase 4.2 session |

## Phase 4.3: the front door (2026-12-10)

| Measurement | Value | How | Evidence |
|---|---|---|---|
| Platform apply: network, legacy server and front door | 775 s (about 13 min); VPC origin 8m15s and distribution 3m01s, alongside the server's boot | Terraform "complete after"; the boot wait ended at 11m26s | Phase 4.3 session |
| Boot script, now with `X-Served-By` | 381 s, all steps passed | Boot script RESULT lines | Phase 4.3 session |
| Through `https://<id>.cloudfront.net` | 200 with the key, 401 without, 403 over plain HTTP, 404 for an unknown path; `X-Served-By: legacy`; HSTS, `nosniff`, `SAMEORIGIN` and referrer-policy headers; `X-Cache: Miss` | `curl` | Phase 4.3 session |
| Golden `write-01-create` through the front door | 201, id 2001, total 6.7500, line amounts 2.3500 and 4.4000 (identical) | `curl` | Phase 4.3 session |
| Latency from a Mac in North America, 20 sequential GETs | median 107 ms (72 to 138 ms), new TLS connection each time | `curl` `time_total` | Phase 4.3 session |
| Write freeze set: first 503 | 41 s; the next 20 write probes gave 17 503s, 3 still reached legacy | KeyValueStore `writes-frozen=true`, probing a harmless write every 5 s | Phase 4.3 session |
| Write freeze cleared: first write through | 26 s | Same probe | Phase 4.3 session |
| Router in CloudFront's runtime | No errors; compute utilisation 8 to 9% | `aws cloudfront test-function` on the LIVE stage, three events | Phase 4.3 session |
| Router unit tests | 13 of 13; 2 of 2 deliberate bugs caught | `make test-edge`, and CI | PR #25 |
| CPU credits | `CPUSurplusCreditsCharged` 0 | CloudWatch | Phase 4.3 session |
| Platform destroy | 1,028 s (about 17 min): distribution 3m15s, then VPC origin 7m02s, then instance 4m13s, then endpoints about 2m20s | Terraform "complete after" | Phase 4.3 session |
| Tag listings after that destroy | Again 11 deleted EC2 resources listed, each NotFound when described; CloudFront name checks 0 | Leftovers check, then describe calls | Phase 4.3 session |

## Phases 4.4 and 4.5: the session scripts and the legacy baseline (2026-12-10)

| Measurement | Value | How | Evidence |
|---|---|---|---|
| `make up` | 12m32s and 13m01s (two runs); the apply about 12m30s of it | Script timer (`logs/up-*.log`) | Phase 4.4 and 4.5 sessions |
| `make down` | 17m53s and 13m53s (two runs), leftovers clean on the first check both times | Script timer (`logs/down-*.log`) | Phase 4.4 and 4.5 sessions |
| Legacy baseline, 10 requests/s for 5 min through the front door | 3,573 requests, 0.00% failed; all routes p50 30 ms, p95 49 ms, p99 63 ms | k6 2.4.0 from a Mac in North America (`make load`), 1 min warm-up excluded | Phase 4.5 session |
| Same window, the server's own time | all routes p50 1 ms, p95 18 ms, p99 31 ms; search (`GET /api/purchase-orders`) p95 28 ms, the slowest; get by id p95 1 to 2 ms; writes p95 3 to 7 ms | The legacy app's request log, fetched through Systems Manager | Phase 4.5 session |
| Baseline per route, client p95 | get order 38 ms, search 60 ms, get supplier 36 ms, list suppliers 35 ms, create 43 ms, approve 41 ms, reject 40 ms | k6, tagged by route | Phase 4.5 session |
| Step test, 10 rising to 60 requests/s over 6 min | 12,774 requests, 0.00% failed; client p50 56 ms, p95 85 ms; server p50 2 ms, p95 28 ms | k6 `PROFILE=step` and the server log | Phase 4.5 session |
| Legacy server CPU at 40 to 60 requests/s | average 36%, peak 41% (about 10% at the baseline); 0.61 surplus credits, repaid, 0 charged | CloudWatch, 5-minute periods | Phase 4.5 session |
| Legacy capacity on `t3.medium` | Above 60 requests/s: no knee in latency, no errors, more than half the CPU free (the limit itself not measured) | Step test | Phase 4.5 session |

The client's median rose from 30 to 56 ms during the step test while the server's rose by 1 ms: the difference is
outside the server, most likely the load generator itself (up to 55 k6 users in Docker on a laptop) and the network.
A load generator inside AWS would be needed to measure the server's limit.

## Phase 5.1: Aurora and the schema migrations (2026-12-11)

| Measurement | Value | How | Evidence |
|---|---|---|---|
| Aurora cluster, then its Serverless v2 writer, created | 33 s, then 6m17s, both inside the 8-minute VPC origin | Terraform apply log | Phase 5.1 session |
| `make up` with Aurora | 13m13s (Terraform 12m35s): no longer than without it | Script timer (`logs/up-*.log`) | Phase 5.1 session |
| Schema migrations through the Data API | First run 35 s (one 10-second retry before the new writer accepted calls, then 8 statements); a second run 9 s, nothing applied | `make up`, `make db-migrate` | Phase 5.1 session |
| Data API with the RDS-managed master secret | Works: no secret of our own, no password in state | `scripts/db-migrate.sh aurora` | Phase 5.1 session |
| Resume from auto-pause | 14.8 s to the first successful `select 1`; meanwhile the Data API answers `DatabaseResumingException` at once, so callers retry | A Data API call every second after the capacity metric read 0 | Phase 5.1 session |
| Time to pause | 6 to 9 minutes after the last query with the 5-minute setting; meanwhile the writer read 1.5 to 2 capacity units (per-minute maximum) | CloudWatch `ServerlessDatabaseCapacity` | Phase 5.1 session |
| `make down` with Aurora | 17m34s (destroy 17m14s); leftovers clean on the first check | Script timer (`logs/down-*.log`) | Phase 5.1 session |
| Aurora writer, then cluster, deleted | 13m13s, then 51 s: now the slowest part of `make down` (the VPC origin took 7m13s) | Terraform destroy log | Phase 5.1 session |
| RDS-managed master secret after the cluster is deleted | Gone at once (not scheduled for deletion) | `aws secretsmanager describe-secret`: ResourceNotFoundException | Phase 5.1 session |

A resume of about 15 seconds is what ADR-0005 assumed, and it is right at Npgsql's default 15-second connect timeout:
the functions raise it (Phase 6). Each wake keeps the writer at up to 2 units for several minutes, about $0.03 a wake
at list price; a database that is queried every few minutes never pauses.

## Phase 5.2: SQL Server as the DMS source (2026-12-11)

| Measurement | Value | How | Evidence |
|---|---|---|---|
| Boot script with the `dms-source` step (mixed authentication and a SQL Server restart, full recovery, full backup, local distributor, `dms` login) | 386 s, all steps passed; 381 s before the step (Phase 4.3) | Boot script RESULT lines | Phase 5.2 session |
| DMS source facts, read as `dms` over `tcp:localhost,1433` | `recovery=FULL publish=1 adr=0 distributor=1 mixed_auth=1 sysadmin=1`, a full backup, SQL Server Agent running | `dms-source` RESULT line | Phase 5.2 session |
| Smoke tests after the SQL Server restart | API 200 with the key, 401 without, `X-Served-By: legacy`; export task exit 0 | `smoke` RESULT line | Phase 5.2 session |
| Boot script re-run on the same server | 256 s, all steps passed; no restart (`restarted=no`), a new full backup, database kept | Second association run | Phase 5.2 session |
| `make up` | 13m41s; the server's boot wait ended at 11m11s, the Aurora writer took 6m48s | Script timer, Terraform apply log | Phase 5.2 session |
| `make down` | 16m52s (destroy 16m23s; Aurora writer 14m14s, VPC origin 7m02s); leftovers clean on the first check | Script timer, Terraform destroy log | Phase 5.2 session |

The step was also run twice against SQL Server 2019 CU32 in Docker before the session: the second run changed
nothing. Creating the distributor prints a warning that the `distribution` database has no master key; it is
a warning only (nothing failed); in the Phase 5.3 session DMS created its publication anyway, so it does not matter.

## Phase 5.3: AWS DMS from SQL Server to Aurora (2026-12-12)

| Measurement | Value | How | Evidence |
|---|---|---|---|
| Replication instance (`dms.t3.small`) create | 9m01s, alongside the Aurora writer (6m18s) and the server's boot wait (10m24s) | Terraform apply log | Phase 5.3 session |
| Endpoints and task create | Endpoints 0s each; task 1m42s | Terraform apply log | Phase 5.3 session |
| Connection tests from the replication instance, `ssl_mode = require` | Both successful: SQL Server (self-signed certificate) and Aurora | `scripts/dms.sh start` | Phase 5.3 session |
| Full load, one table at a time, parents first, foreign keys on | 9.7 s for 13,641 rows (suppliers 50, orders 2,000, lines 8,109, audit log 3,482); no errors, no foreign key violations | Task statistics | Phase 5.3 session |
| Row counts after the full load and one change | Identical on both sides: 50, 2,000, 8,109, 3,483 | `COUNT(*)` on SQL Server (SSM) and Aurora (Data API) | Phase 5.3 session |
| DMS validation | All four tables `Validated`, 0 failed, 0 suspended, including the ongoing changes | `describe-table-statistics` | Phase 5.3 session |
| One change through the front door (approve an order on legacy) | In Aurora after 6 s: status, `decided_by`, `decided_at` and the new 8-byte `row_version`, byte for byte (behaviour 11) | Polling Aurora through the Data API | Phase 5.3 session |
| Values as DMS writes them | `money` to `numeric(19,4)` and `datetime` milliseconds unchanged; PostgreSQL's `::text` drops a `.000` that SQL Server shows, so checksums must format timestamps explicitly | One order and its lines read on both sides | Phase 5.3 session |
| `make up` run again while up | 44 s: no Terraform changes, migrations skipped, task left running | Script timer | Phase 5.3 session |
| `make down` | 15m10s: task stop 31 s, then the destroy (replication instance 8m18s, Aurora writer 8m08s, VPC origin 7m03s); leftovers clean on the first check | Script timer, Terraform destroy log | Phase 5.3 session |

The first `make up` stopped at the endpoints: DMS will not create one without a password. They now get a fixed
placeholder that Terraform ignores, and `scripts/dms.sh` sets the real ones (ADR-0014). The second stopped at the
connection test: changing an endpoint's password starts a DMS test of its own, so `dms.sh` now waits for that one.
No full `make up` from nothing was timed in this session. The task log held 882 lines, all informational. DMS
publishes its latency metrics only every 5 minutes while idle, so a lag figure needs a probe that makes a change.

## Phases 5.4 and 5.5: verification and replication lag (2026-12-12)

| Measurement | Value | How | Evidence |
|---|---|---|---|
| `make up` from nothing, with DMS, verification and the lag probe | 16m48s and 16m46s (two builds) | Script timer | Phase 5.4/5.5 session |
| `make verify` | PASS in 21 to 29 s: DMS validation clean, then counts and SHA-256 equal on all four tables (50, 2,000, 8,109, 3,482 rows) | `scripts/verify.sh` | Phase 5.4/5.5 session |
| Replication lag, SQL Server to Aurora (5 heartbeats, 2 s apart) | Median 0.145 to 0.514 s, maximum 0.150 to 0.536 s; 1.219 s for the first heartbeat after the task started | `make lag`: Aurora's arrival time minus SQL Server's send time, four runs | Phase 5.4/5.5 session |
| DMS `CDCLatencySource` / `CDCLatencyTarget` | 0 s, or nothing published in the last 15 minutes | CloudWatch, maximum per minute | Phase 5.4/5.5 session |
| Lag alarm to email | ALARM email received after `set-alarm-state`; one OK email when the alarm is created | CloudWatch alarm history, inbox | Phase 5.4/5.5 session |
| Task-failure rule | Matches a DMS `Failure` event, not a `StateChange` | `aws events test-event-pattern` | Phase 5.4/5.5 session |
| `make status` | Replication section shows DMS's latency (`source=0 target=0`) and the lag alarm's state (`OK`) | `scripts/dms.sh status` | Phase 5.4/5.5 session |
| `make down` | 15m07s and 15m40s; leftovers clean, alarms and rules included | Script timer | Phase 5.4/5.5 session |

The first build's heartbeat used `datetime2(3)`. DMS copied every row, but its validation reported each one as
mismatched (`.702` against `.702000`), so `make verify` failed once `make lag` had run. An audit row inserted with
the application's `datetime` type stayed `Validated`, so the heartbeat now uses `datetime`. On the rebuild, 10
heartbeats stayed `Validated` and `make verify` passed before and after `make lag`.

## Phases 6.1 to 6.3: the read functions, local parity and packaging (2026-12-13)

| What | Result | How | When |
|---|---|---|---|
| `make dev-db` | About 20 s; 4 of 4 tables match SQL Server 2019 by `verify.sh`'s checksums, identical to the AWS DMS copy's | Script timer, `verify.sh` | Phase 6.1 |
| `make app-test` | 23 s on a Mac (copy, build, tests); 1m07s for the CI job on GitHub's Linux runner | Script timer, Actions | Phase 6.1 |
| Local parity, read golden files | 22 of 22 equivalent; the 15 write files wait for orders-write (Phase 8); `suppliers-no-api-key` is a documented difference | `GoldenParityTests`: each recorded request sent to its function in memory against `make dev-db`, compared under ADR-0009's rules | Phase 6.2 |
| Parity catching a change | `nulls last` on `RequiredBy` ascending fails `search-requiredby-asc-nulls-first`; money rounded to 2 places fails 4 search files | Deliberate breakage, then restored | Phase 6.2 |
| Lambda packages | `suppliers-read.zip` 2.04 MB, `orders-read.zip` 2.05 MB (framework-dependent, linux-arm64); `make package-app` 9 s; no vulnerable packages | `scripts/package-app.sh` | Phase 6.3 |
| Package runs on Lambda's runtime | `suppliers-read` in the `public.ecr.aws/lambda/dotnet:10` image (arm64, its runtime emulator), given an HTTP API event: `/api/suppliers/47` equals the golden file, `/999` is 404 | Local emulator against `make dev-db`; not a cold-start figure (6.6 measures those on AWS) | Phase 6.3 |
| Per-function grants catching a query | Revoking `orders_read`'s `SELECT` on `suppliers` fails 24 tests | Deliberate breakage, then restored | Phase 6.3 |
| `make up` with the functions | Terraform 12m46s for 86 resources; the whole run about 15 minutes. The first run stopped at DMS on a momentary `stopped` status (now retried); the rerun found no changes and passed verify, lag (median 0.428 s) and both smoke checks in 1m31s | Script timer | Phase 6.3 session |
| New API, first request per function | `suppliers-read` 13.4 s, `orders-read` 2.2 s (cold start, IAM token, first connection; Aurora awake, DMS running) | API Gateway access log, `integrationLatency` | Phase 6.3 session |
| New API, warm | 0.15 to 0.26 s per request from a Mac, 15 requests over 5 routes, including 404s | `curl` with a token, direct to `execute-api` | Phase 6.3 session |
| New API without a token | 401 in 0 ms, the function never called | Access log: `missing: token not provided` | Phase 6.3 session |
| 404 through API Gateway | No `Content-Type`, empty body: the same as the golden file | `curl -D -` | Phase 6.3 session |
| `make down` with the functions | 22m54s (was 15 to 16 min): the functions' security group waited 21m06s for Lambda to release its network interfaces; leftovers clean | Script timer, Terraform log | Phase 6.3 session |
| Parity on the deployed pair | 22 of 22 read golden files equal, new against legacy, and legacy equal to every golden file; `suppliers-no-api-key` reported as the known difference (401 on both sides, different bodies); 15 writes wait for Phase 8. `make parity` 15 s | `make parity`: each request through CloudFront, forced to each side with the override header, both credentials sent | Phase 6.4 session |
| `Authorization` through CloudFront | Forwarded to API Gateway with CachingDisabled and AllViewerExceptHostHeader: 200 through the front door, as direct | `make parity`'s first check | Phase 6.4 session |
| Parity catching a request that was not forced | With a wrong override token the router ignores the override, legacy answers both requests, and all 22 fail on `X-Served-By` (exit 1) | The checker run by hand with a wrong token | Phase 6.4 session |
| `make up` and `make down`, second cycle with the functions | 17m05s (one run, no retries) and 23m05s (security group 21m25s); leftovers clean | Script timer | Phase 6.4 session |

The 13.4 s first request is below API Gateway's 30-second limit but would not survive an Aurora resume (about 15 s)
on top; Phase 6.6 measures cold starts properly (below). The functions logged at system level `WARN`, which hides
Lambda's `platform.report` (init duration, memory); 6.6 lowered it to `INFO`.

Phase 6.5 had nothing to fix: the deployed pair showed no difference that local parity (Phase 6.2) had not already
caught and fixed, and the one deliberate difference is recorded below.

## Phase 6.6: cold starts, with and without SnapStart (2026-12-13)

Both functions at 1024 MB, arm64, .NET 10 managed runtime, app release `88d0072`. Each round of `make coldstart`
publishes a fresh version of each function, wakes Aurora through the old one, then sends 5 concurrent requests that
each read the database; every request found no environment and started one. Figures from Lambda's `platform.report`
records, as the median of each round's 5 cold starts (range over 2 rounds × 2 functions = 20 cold starts a mode).

| What | SnapStart off | SnapStart on | How |
|---|---|---|---|
| Init (off) or restore (on) | 342 to 487 ms (max 508) | 607 to 646 ms (max 816) | `initDurationMs`, `restoreDurationMs` |
| First request's duration | 1.56 to 2.05 s | 1.55 to 1.81 s | `durationMs` of the cold request |
| Cold start in all | 1.95 to 2.55 s (max 2.60) | 2.15 to 2.50 s (max 2.63) | Init or restore + first duration |
| Seen by the client | 2.24 to 2.88 s | 2.34 to 2.74 s | `curl` from a Mac, direct to `execute-api` |
| A warm request | 4 to 7 ms | (same) | `durationMs` |

| What | Result | How | When |
|---|---|---|---|
| A burst against a warm environment | No cold start: 5 requests arrived about 9 ms apart and one environment answered all in 4 to 7 ms each. `make coldstart` now publishes a fresh version to measure, then points `live` back and deletes it (Terraform's next plan showed no drift) | `platform.report`, `platform.start` | Phase 6.6 session |
| First request after `make up` | `suppliers-read`: init 360 ms, then 8.2 s for the request | `platform.report` | Phase 6.6 session |
| SnapStart on arm64 for `dotnet10` | Accepted. Publishing both functions with snapshots: 56 s of Terraform; `make up` again 2m40s | Terraform log | Phase 6.6 session |
| The snapshot's init | 0.70 to 0.89 s (start-up plus the warm-up requests), run several times per version | `platform.initReport`, `initializationType` `snap-start` | Phase 6.6 session |
| `make coldstart` | 1m05s off, 2m35s on (each fresh version waits for its snapshot) | Script timer | Phase 6.6 session |
| `make up` and `make down` | 17m29s and 23m21s (the functions' security group 21m36s); leftovers clean | Script timer | Phase 6.6 session |

SnapStart does not pay here: starting this app on .NET 10 takes about 0.4 s and restoring a snapshot about 0.6 s. Most
of a cold start is the first request, about 1.6 s: the first database connection (credentials, IAM token, TLS to
Aurora) and the request path running for the first time. The warm-up before a snapshot stops short of the database on
purpose, so SnapStart does not touch that cost. The decision is
[ADR-0016](adr/0016-managed-runtime-without-snapstart.md).

## Phases 7.1 to 7.3: shifting the reads under load, and rolling back (2026-12-13)

k6 from a Mac through the front door at 10 requests a second. The mix: 85% reads and 15% writes (the writes stayed on
legacy). Every request carried the API key and a Cognito token, from one of 100 client IDs. All four read routes moved
together (`make shift ROUTE=reads`), one step every 4 minutes after 2 minutes of warm-up. Latency is k6's, measured
from the Mac. App release `d1e7314`. "Edge" is the time until the nearest CloudFront edge served the new weight.

| What | Requests | Failed | Edge time per step | Legacy p50 / p95 | New p50 / p95 | How |
|---|---|---|---|---|---|---|
| 7.1: `orders-get` to 10%, then back to 0, no load | | | 44 s, 35 s | | | `make shift`; 2 of the 20 check clients on new, as the hash predicts |
| 7.2, first run: 10%, 50%, 100% | 10,336 | 11 (0.11%) | 65, 71, 290 s | 28 / 48 ms | 45 / 100 ms | `make shift-load` |
| 7.2, after the fixes below: 10%, 50%, 100% | 10,325 | 0 | 79, 72, 52 s | 28 / 49 ms | 44 / 57 ms | `make shift-load` |
| 7.3: 50%, then `make rollback`, under load | 7,604 | 0 | 52 s; rollback 63 s | 53 / 90 ms | 69 / 99 ms | `make shift-load STEPS="50 rollback"` |
| `make rollback` from 100%, no load | | | 62 s, 66 s (target 90 s) | | | `make rollback` |
| `make up` and `make down` | | | | | | 19m06s and 23m30s; leftovers clean |

Per route on new, in the second 7.2 run, p50 was 43 to 45 ms and p95 was 56 to 58 ms. Writes stayed on legacy, at a
p50 of 26 to 30 ms. Legacy's own server time had a p50 of 2 ms in every run. So new's extra 15 ms or so at p50 is the
API Gateway and Lambda hop, not the database. In the 7.3 run both sides were about 25 ms slower than in the 7.2 rerun,
while the server times stayed the same: that difference was the network from the Mac.

**The first 7.2 run's 11 failures.** This account's Lambda concurrency limit is 10, shared by both functions. At 100%,
`make shift`'s edge check sent 20 requests at once to each route. Together with the load, that went past the limit.
Lambda throttled about 270 invocations, and 11 of k6's requests got API Gateway's 503. The check's own throttled
answers also kept the 100% step waiting for 290 s. The summary still said 0 failed: k6's `http_req_failed` counts every
503 as expected, because a 503 is also the write freeze's answer. Two fixes followed:
- `make shift-load` now counts failed checks. A request fails unless it is a 2xx, a 409, or the freeze's 503 with
  `Retry-After`.
- The edge check sends its 20 requests one after another.

In the rerun, Lambda throttled nothing, and at most 2 executions ran at once in each function. The limit of 10 will
matter when writes move (Phase 8).

## Phase 7.4: the nightly export (2026-12-14)

App release `c5d658d`, deployed from `663bccf`, with every read route at 100% on new. For each day, `make export-check`
ran the legacy program with `--date` on the server (as SYSTEM, through Systems Manager). It then invoked the export
function's `live` alias for the same day and compared the SHA-256 of the two files.

| Day | Rows | Bytes | Result |
|---|---|---|---|
| 2026-01-14 (golden file) | 24 | 3,518 | Identical to legacy, and to `golden/export` |
| 2026-05-27 (golden file) | 44 | 6,432 | Identical to legacy, and to `golden/export` |
| 2001-01-01 (no approvals) | 0 | 145 | Identical: the header alone |
| 2026-12-14, before any approvals | 0 | 145 | Identical |
| 2026-12-14, after a k6 run | 55 | 7,252 | Identical. The rows were approved on legacy during the run and copied to Aurora by DMS |

| What | Result | How |
|---|---|---|
| The schedule | `cron(30 1 * * ? *)` in UTC, input `{}`, targeting the `live` alias | `make export-check`, from `aws scheduler get-schedule` |
| Invoked with `{}`, as the schedule does | Exported the previous UTC day (2026-12-13) | `make export-check` |
| `make export-check`, 4 days | 29 s | Script timer |
| k6 at 5 requests a second for 2 minutes, reads at 100% | 507 reads on new and 188 writes on legacy (55 of them approvals), 0 failed checks. Legacy p50 / p95 36 / 49 ms, new 59 / 115 ms | `make load PROFILE=steady RATE=5 DURATION=2m` |
| `make shift ROUTE=reads PCT=100`, then `make rollback` | 93 s and 64 s at the edge | Script timers |
| `make up` and `make down` | 19m31s and 24m35s; leftovers clean, the export bucket and schedule included | Script timers |

Phase 7 is done: every read route ran at 100% on new with no failed requests (the second 7.2 run above, and this
run), and the export files match.

## Phases 8.1 to 8.3: the write function, idempotency keys and write parity (2026-12-14)

Local, against `make dev-db`; nothing here ran on AWS yet.

| What | Result | How |
|---|---|---|
| Write parity, response by response | 14 of 14 write golden files equivalent. `write-12` (over-long Sku) is reported as a known difference, not compared | `WriteParityTests`: the recorded scenario replayed in order against a fresh copy of the seed (first new order 2001), each legacy `Version` mapped to the version it stood for, each response compared under ADR-0009's rules |
| Write parity, rows | Orders 2001 to 2004 read back through `orders-read` equal their last golden response (2001 approved, 2002 rejected, 2003 and 2004 as created); exactly 4 orders and their lines added; 6 audit rows, as the legacy procedures write them (`Created PO-002001 for 6.75`, `Approved PO-002001`, `Created PO-002002 for 30000.00`, `Rejected PO-002002`, and the two double-submitted orders) | The same replay, then SQL and `orders-read` |
| Parity catching a change | An approval limit of 1.00 fails `write-02`, `-03` and `-04` | Deliberate breakage, then restored |
| Concurrent decisions | 4 approvals sent at once with one version: exactly 1 succeeds, 3 answer 409 stale, 1 audit row | `WriteCommandsTests` (`select ... for update`) |
| Idempotency keys | The same key twice: one order, the same id. A different body under the key: 422. 5 requests at once with one key: one order. Two clients, one key: two orders | `IdempotencyTests` against DynamoDB Local 3.3.2 |
| `make app-test` | 32 s on a Mac from scratch (SQL Server copy, DynamoDB Local, build, 163 tests); 163 passed, none skipped | Script timer |
| `orders-write.zip` | 2.43 MB with Powertools and the DynamoDB SDK (2.06 MB before 8.2); no vulnerable packages | `make package-app` |

## Phase 8.5: the write cutover under load (2026-12-14)

`make cutover-load`, twice, each from a fresh `make up`, with every read route at 100% first. App release `49bbe33`,
deployed from `fb5084f`. k6 ran from a Mac through the front door at 10 requests a second for 10 minutes (the 7.2
mix: 85% reads, 15% writes), and `make cutover` started 2 minutes in. Each order k6 created carried the run's tag in
`Notes`. After the run, every create that k6 was answered 201 for was looked up in Aurora by that tag.

| What | Run 1 | Run 2 | How |
|---|---|---|---|
| Freeze: from `writes-frozen=true` to the test order created on new | **178 s** | **164 s** | `make cutover` (target under 180 s) |
| Writes refused, as k6 saw them | 174 s | 165 s | First to last 503 |
| Writes unavailable, as k6 saw them | 175 s | 161 s | First refusal to the first 201 from new after the switch |
| Requests | 6,611, 0 failed checks | 6,607, 0 failed checks | k6 |
| Writes | 1,490 | 1,451 | k6's write log |
| ...on legacy before the deny | 394 | 436 | |
| ...refused by the front door (503) | 233 | 203 | |
| ...refused by legacy (500, after the deny, at an edge not yet frozen) | 39 | 36 | All inside their window |
| ...on new after the switch | 824 | 776 | |
| Orders acknowledged (201) and in Aurora | 609 and 609 | 606 and 606 | The tag in `Notes` |
| Lost, unacknowledged, duplicated, wrong status | 0, 0, 0, 0 | 0, 0, 0, 0 | Status checked against the last decision k6 was answered 200 for |
| Legacy p50 / p95 | 29 / 43 ms | 56 / 74 ms | k6, from the Mac |
| New p50 / p95 | 47 / 93 ms | 72 / 97 ms | k6, from the Mac |
| `make up`; reads to 100% at the edge | 17m28s; 59 s | 17m35s; 73 s | Script timers |
| Lambda throttles; most executions at once per function | 0; 2 | 0; 2 | CloudWatch, both runs |

Where each freeze went, in seconds from `writes-frozen=true`:

| Step | Run 1 | Run 2 |
|---|---|---|
| Legacy's two write procedures denied | 6 | 7 |
| The nearest edge answers writes 503 | 47 | 12 |
| Write weights at 100 (still frozen) | 48 | 13 |
| Drained: a heartbeat from SQL Server reached Aurora | 56 | 20 |
| `make verify` passed | 74 | 102 |
| DMS stopped | 92 | 125 |
| Sequences reset | 92 | 126 |
| The switch: `writes-frozen=false` | 139 | 126 |
| The test order created on new | 178 | 164 |

The work itself (drain, verify, stop DMS, reset the sequences) took 44 s in run 1 and 113 s in run 2; the difference
is `make verify`, 18 s and 82 s. The rest is the edge. The freeze took 12 to 47 s to reach the nearest edge. The
switch waits until the write weights have had 90 s to spread, which in run 1 held it back 47 s after the work was
done. Lifting the freeze took 38 to 39 s to reach the nearest edge. Run 1 met the target by 2 s.

| What | Result | How |
|---|---|---|
| Idempotency through the front door, after run 1's switch | The same `Idempotency-Key` twice: 201 both times, one order (PO-002611); one new item in the idempotency table, `COMPLETED` | Two POSTs with one key, then a count of the DynamoDB table's items before and after |
| The slowest request | One order search on new took 29 s in run 1, and still passed its check. No Lambda call took over 2.1 s, so the time was spent between the Mac and API Gateway | k6's maximum, and Lambda's `Duration` maximum per minute |
| `make down` | 23m34s after run 1, 22m51s after run 2; leftovers clean both times | Script timers |

## Phase 8.6: aborting the cutover before the switch (2026-12-14)

`make cutover-load ABORT=1` from a fresh `make up`, with every read route at 100% first. App release `49bbe33`,
deployed from `539d6cb`. The load was the same as Phase 8.5: k6 from a Mac at 10 requests a second for 10 minutes,
with the cutover starting 2 minutes in. The cutover ran to the last moment before the switch (DMS stopped, sequences
reset), then undid itself. Each order k6 created carried the run's tag in `Notes`, and was then looked up on SQL
Server, the system of record again.

| What | Result | How |
|---|---|---|
| Freeze: from `writes-frozen=true` to `writes-frozen=false` | 240 s | `make cutover ABORT=1` |
| ...of which from the abort to the freeze lifted | 92 s | The same |
| Writes refused, as k6 saw them | 246 s | First to last 503 |
| Writes unavailable, as k6 saw them | 272 s | First refusal to the first write legacy accepted after its writes were restored |
| Requests | 6,486, 0 failed checks | k6 |
| Writes | 1,365: 970 on legacy, 345 refused by the front door (503), 50 refused by legacy (500), **0 on new** | k6's write log |
| Refusals outside their windows | 0 | Each 503 between the freeze and 90 s after the freeze was lifted; each 500 between the deny and the thaw |
| Orders acknowledged (201) and on SQL Server | 485 and 485 | The tag in `Notes`, read through Systems Manager 500 rows at a time |
| Lost, unacknowledged, duplicated, wrong status | 0, 0, 0, 0 | Status checked against the last decision k6 was answered 200 for |
| Afterwards | Write weights 0, not frozen, legacy open, DMS running; one heartbeat in 0.48 s; `make verify` 4 of 4 tables equal, DMS validation clean | `make cutover-load ABORT=1` |
| Legacy p50 / p95; new (reads) p50 / p95 | 29 / 44 ms; 46 / 91 ms | k6, from the Mac |

Where the freeze went, in seconds from `writes-frozen=true`:

| Step | Seconds |
|---|---|
| Legacy's two write procedures denied | 7 |
| The nearest edge answers writes 503 | 33 |
| Write weights at 100 (still frozen) | 34 |
| Drained | 42 |
| `make verify` passed | 91 |
| DMS stopped | 147 |
| Sequences reset; the abort | 148 |
| DMS resuming, write weights back to 0, legacy's writes restored | 156 |
| `writes-frozen=false`, once the weights at 0 had 90 s | 240 |
| k6's first write accepted by legacy | 276 |
| k6's last 503 | 282 |

The abort itself costs the 90 s that the write weights at 0 need to reach every edge server, plus 36 s here for
the lifted freeze to reach the nearest edge. Lifting the freeze sooner would let an edge that still has the weights
at 100 send a write to new, into Aurora, where SQL Server would never see it.

The run's own verdict was FAIL, from a bug in the check made afterwards, not in the abort: the check matched the
weights with `(0|)`, an empty alternative that macOS's regex library rejects, so `0,0,0` did not match. Every value
it printed was as expected (above). The fix is in the same change as these figures.

**A retry after the abort.** A plain `make cutover` straight afterwards, on the same platform:

| What | Result | How |
|---|---|---|
| Freeze | 173 s (target under 180 s) | `make cutover` |
| `make verify` | 4 of 4 tables equal: 2,485 orders (the 2,000 copied and the run's 485), 8,594 lines, 4,452 audit rows | Inside `make cutover` |
| Sequences | Each moved past the highest id again, including the rows legacy wrote after the abort | Inside `make cutover` |
| Test order | PO-002486, created on new and read back | Inside `make cutover` |

`make up` took 17m52s, and the reads reached 100% at the edge in 55 s. `make down` took 22m53s; leftovers clean. The lag median after `make up` was -0.113 s:
the two servers' clocks differed by more than the lag itself.

## Phase 9.1: decommissioning under load (2026-12-15)

A fresh `make up`, every read route at 100%, `make cutover`, then `make decommission` with k6 running from a Mac
through the front door at 10 requests a second for 25 minutes (the 7.2 mix). App release `49bbe33`.

| What | Result | How |
|---|---|---|
| `make up`; reads to 100% at the edge | 17m32s; 80 s | Script timers |
| `make cutover` | Freeze 137 s (target under 180 s); test order PO-002001 | `make cutover` |

**The first attempt, one apply (`a1f603c`), failed part-way.** The plan check passed: 29 deletions, all on the legacy
side, and the distribution and router changed in place. The router went live in 3 s, sending every request to new,
and 20 resources were deleted (DMS's replication instance took 6m37s). Then CloudFront refused to delete the VPC
origin, because the distribution still used it: in one apply Terraform deletes a dependency before it updates what
uses it. The run stopped after 461 s, with the server, the VPC origin and the Systems Manager endpoints still there.
k6 saw none of it: 17,292 requests over the 25 minutes, 0 failed, and the legacy app's own log shows no request in
that window.

**The fix, two applies, finished from that state.** `make decommission` now checks the delete plan, applies a plan
targeted at the front door that detaches the legacy origin, then plans the delete again, checks it and applies it.

| What | Result | How |
|---|---|---|
| Detach | 51 s (the distribution deployed in 46 s) | `detach_s` |
| Delete | 601 s for the remaining 9 resources: the VPC origin 7m3s, the two endpoints 2m22s, the server 31s | `apply_s`, Terraform's timers |
| Checks through the front door | Every read route 200 from new; a request forced to legacy 200 from new; an order with no lines 400 from new; the legacy API key alone 401 | `make decommission` |
| Left in the account | No instance, no DMS replication instance, no VPC origin | `make decommission` |
| Whole run | 11m54s | Script timer |
| k6 during it | 17,254 requests, 0 failed; p50 / p95 / p99 52 / 68 / 105 ms, maximum 2.9 s | k6, from the Mac |
| A rerun | 23 s: nothing left to plan, the checks again, PASS | `make decommission` |
| `make status` afterwards | Legacy server none, DMS none, front door 200 with the key and a token, weights all 100, not frozen | `make status` |
| `make down` | 22m43s, destroying with both switches off; leftovers clean | Script timer |

A whole decommission in one run, both applies from the start, is still to be timed (Phase 9.4's clean cycles).

## Phase 9.2: traces, alarms and the dashboard on AWS (2026-12-15)

A fresh `make up` with app release `048cf88` (X-Ray tracing, the alarms and the dashboard), then `make coldstart`
twice, every read route to 100%, `make cutover-load` (k6 from a Mac at 10 requests a second for 10 minutes, the 8.5
mix), `make decommission` without load, and `make down`.

**Traces**

| What | Result | How |
|---|---|---|
| Traces from functions in a VPC with no NAT | Arrive: each request has Lambda's segment and the function's own, with its subsegments. No `xray` endpoint needed | `get-trace-summaries`, `batch-get-traces`, seconds after the requests |
| Read subsegments, warm | "Aurora suppliers list" 1 to 2 ms, "supplier get" 61 ms, "order get" 2 to 15 ms, "orders search" 36 ms | X-Ray |
| Write subsegments, under load | "Aurora order create" 6 ms, "order decision" 5 to 6 ms, "order get" 1 ms | X-Ray |
| With an `Idempotency-Key` | The first create: DynamoDB `PutItem` 365 ms and `UpdateItem` 14 ms on `purchasedesk-idempotency`, "Aurora order create" 727 ms (a new connection). The repeat: `PutItem` 63 ms, then the order read back; one order | X-Ray, two POSTs with one key (k6 sends no key, so its creates make no DynamoDB call) |
| A cold start, traced | Init 364 to 454 ms, then the first "Aurora order get" 767 to 843 ms (IAM token, TLS, first connection); the rest of the first request about 400 ms | X-Ray, `make coldstart` |
| The trace ID in the logs | Every request's `platform.report` line carries it (`record.tracing.value`) with the request ID. The functions wrote no app lines at their log level, so none to check | CloudWatch Logs |

Powertools prefixes subsegment names with "## ".

**Cold starts against Phase 6.6** (SnapStart off, 2 rounds × 2 functions × 5 requests)

| What | Phase 6.6 | With tracing |
|---|---|---|
| Init, median per round | 342 to 487 ms (max 508) | 373 to 576 ms (max 889) |
| First request's duration | 1.56 to 2.05 s | 1.63 to 1.70 s |
| Cold start in all | 1.95 to 2.55 s (max 2.60) | 2.00 to 2.26 s (max 2.53) |
| Seen by the client | 2.24 to 2.88 s | 2.37 to 2.65 s (max 2.93) |

Init is about 50 to 90 ms slower at the median; a cold start in all is unchanged.

**Alarms**

| What | Result | How |
|---|---|---|
| After `make up` | 6 alarms, all OK; no email (ALARM action only) | `make status` |
| An alarm's email | `set-alarm-state` put the API 5xx alarm in ALARM; SNS delivered 1, failed 0; back to OK 79 s later at its next evaluation | Alarm history, SNS `NumberOfNotificationsDelivered` |
| Function throttles during the cutover load | **Fired** (ALARM 21:32, OK 21:37 UTC): 2 `orders-read` invocations throttled, which API Gateway answered 5xx | Alarm history, Lambda `Throttles` |
| Front door 5xx during the cutover load | **Fired** (21:38 UTC), and went between ALARM and OK until 21:47 as the 10-minute window moved over the freeze | Alarm history |
| `make decommission` | Its plan check allowed the dashboard update; the dashboard lost its legacy and DMS widgets (12 left) and the legacy status-check and DMS lag alarms went with their resources; no alarm from the decommission itself | `make decommission`, `get-dashboard` |

**Why the front door alarm fired.** The freeze's 503s made the front door's per-minute 5xx rate 3.1%, 17.4%, 14.8%
and 14.3%. The alarm averages the minutes it has: its window began before k6 started, so the freeze filled more of
it, and it read 6.5% against the 5% threshold. ADR-0017 assumed a freeze of about 140 s (Phase 9.1's 137 s); Phase
8.5's were 164 and 178 s and this one 190 s. Three minutes at about 15% is 4.5% even over a full window, so 5% left
no margin. The threshold needs to change.

**Why reads were throttled.** At 21:31:07 UTC, 40 s before the freeze, one warm `orders-read` request spent 1,751 ms
in "Aurora order get" (no Init: not a cold start). At about 11 requests a second the requests behind it each started
an environment: X-Ray shows 8 cold starts of 2.2 to 2.8 s at 21:31:07 to 21:31:09, and Lambda's concurrency reached
the account's quota of 10, so 2 reads were throttled. From `make up` until DMS stopped at the cutover, Aurora ran at
or near its maximum of 2 capacity units (5-minute averages 1 to 2, CPU 33 to 69%), and its CPU reached 100% within
each minute around the stall; once DMS stopped it ran at about 1. Phase 8.5's two runs had no throttles.

**The cutover under load**

| What | Result | How |
|---|---|---|
| Freeze | 190 s (target 180: the cutover passed and noted it) | `make cutover` |
| Where it went, seconds from the freeze | Deny 7; nearest edge 503 38; write weights 39; drained 46; `make verify` 96; DMS stopped 151; sequences 152; the switch 153; test order PO-002227 at 190 | `make cutover` RESULT lines |
| Requests | 6,627; **2 failed checks**: the 2 throttled reads | k6 |
| Writes | 1,539: 440 on legacy, 234 refused by the front door (503), 53 refused by legacy (500), 812 on new; none outside their window | k6's write log |
| Orders acknowledged (201) and in Aurora | 626 and 626; lost, unacknowledged, duplicated, wrong status 0, 0, 0, 0 | `make cutover-load` |
| Latency, all requests | p50 / p95 / p99 52 / 91 / 117 ms, maximum 2.8 s | k6, from the Mac |

**Times**

| What | Result | How |
|---|---|---|
| `make up`; reads to 100% at the edge | 18m06s; 63 s | Script timers |
| `make coldstart` | 1m03s and 1m02s | Script timer |
| `make decommission` | 11m50s: detach 39 s, delete 601 s for 30 resources (with DMS's), every check passed | Script timer |
| `make down` | 22m47s (destroy 22m01s, 100 resources); leftovers clean, alarms and dashboards included | Script timer |

## Phase 9.4: four unattended runs of the whole migration (2026-12-16)

Each cycle was one command, `make up && make migrate; make down`, from a fresh account state, with nobody touching it.
App release `6f5c8b6` every time. Cycles 1 to 3 ran on `635bd45`; cycle 4 on `dd1bb8a`, after the cutover's verify
stopped waiting for DMS validation (below). `make migrate` runs parity, the export check, the read shift at 10, 50 and
100%, the write cutover under k6 load (the 8.5 mix, 10 requests a second for 10 minutes) and the decommission under k6
load (20 minutes), then reads the alarm history and Aurora's capacity since it started.

| What | Cycle 1 | Cycle 2 | Cycle 3 | Cycle 4 | How |
|---|---|---|---|---|---|
| Whole cycle | 87m30s | 87m17s | 88m50s | 88m22s | Script timer |
| `make up` / `make migrate` / `make down` | 17m00s / 47m26s / 22m57s | 17m04s / 47m29s / 22m35s | 18m51s / 47m28s / 22m23s | 17m55s / 47m25s / 22m54s | Script timers |
| Every stage | PASS | PASS | PASS | PASS | `make migrate` |
| Parity; export check | 22 of 22 (1 known difference); 4 of 4 days | The same | The same | The same | `make parity`, `make export-check` |
| Read shift: requests, failed | 10,332, 0 | 10,315, 0 | 10,332, 0 | 10,298, 0 | k6 |
| Read shift: legacy p95 / new p95 | 59 / 110 ms | 56 / 101 ms | 59 / 73 ms | 54 / 104 ms | k6, from the Mac |
| Freeze (target under 180 s) | 218 s | **158 s** | 186 s | 197 s | `make cutover` |
| Writes during the cutover | 1,564 | 1,516 | 1,482 | 1,568 | k6's write log |
| ...refused by the front door (503); by legacy (500) | 275; 49 | 173; 59 | 230; 50 | 224; 90 | All inside their windows |
| Orders acknowledged (201) and in Aurora | 620 and 620 | 642 and 642 | 601 and 601 | 627 and 627 | The tag in `Notes` |
| Lost, unacknowledged, duplicated, wrong status; failed checks | 0, 0, 0, 0; 0 | The same | The same | The same | `make cutover-load` |
| `make decommission`: whole; detach; delete (30 resources) | 11m56s; 38 s; 601 s | 11m41s; 53 s; 632 s | 11m57s; 54 s; 601 s | 12m29s; 38 s; 611 s | Script timer, `detach_s`, `apply_s` |
| Decommission load: requests, failed, on legacy; new p95 | 13,854, 0, 0; 71 ms | 13,804, 0, 0; 70 ms | 13,811, 0, 0; 86 ms | 13,811, 0, 0; 66 ms | k6 (`covered=yes`: it spanned the whole decommission) |
| Alarms that went into ALARM | 0 | 0 | 0 | 0 | Alarm history since `make migrate` started, deleted alarms included |
| Left in the account after `make down` | Nothing | Nothing | Nothing | Nothing | `make leftovers` |

A whole decommission in one run, both applies from the start, took 11m41s to 12m29s (Phase 9.1 left this to be
timed here). The front door alarm, judged minute by minute since Phase 9.2, stayed quiet through all four freezes.

Where each freeze went, in seconds from `writes-frozen=true`:

| Step | Cycle 1 | Cycle 2 | Cycle 3 | Cycle 4 |
|---|---|---|---|---|
| Legacy's two write procedures denied | 7 | 7 | 7 | 7 |
| The nearest edge answers writes 503 | 38 | 48 | 38 | 58 |
| Write weights at 100 (still frozen) | 39 | 50 | 39 | 59 |
| Drained: a heartbeat from SQL Server reached Aurora | 46 | 57 | 46 | 67 |
| `make verify` passed (`--freeze` in cycle 4) | 119 | 107 | 108 | 85 |
| DMS stopped | 169 | 124 | 158 | 102 |
| Sequences reset | 170 | 125 | 158 | 103 |
| Earliest switch: the weights plus 90 s | 129 | 140 | 129 | 149 |
| The switch: `writes-frozen=false` | 171 | 141 | 159 | 150 |
| The test order created on new | 218 | 158 | 186 | 197 |

**Why cycles 1 and 3 missed the target.** `make verify` took 73, 50 and 62 s in cycles 1 to 3 (18 s in Phase 8.5's
first run, 82 s in its second). Most of it was waiting, at 10 s a poll, for DMS to report every table
`Validated`. DMS validates a change only after the replication latency, so under load the rows written just before
the freeze were still pending. Stopping DMS added 17 to 50 s, which is AWS's time. In cycles 1 and 3 the work ended
after the earliest switch, so the freeze waited on it.

**The fix (`dd1bb8a`).** During the freeze `make cutover` now runs `make verify --freeze`: one look at DMS validation,
where pending rows pass, and a failed or suspended record, a table in any other state or a missing table fails; the
row counts and checksums then decide (ADR-0014). `make verify` on its own still waits for `Validated`. In cycle 4
verify took 18 s and the work was done at 103 s, 46 s before the switch was allowed.

**What is left is CloudFront.** With the work inside the 90 s spread, the freeze is the time the freeze takes to
reach the nearest edge, plus 91 s, plus the time the lifted freeze takes to let a write through. Cycle 4 had the
slowest of both seen so far: 58 + 91 + 47 = 197 s (cutovers since Phase 8.5: 12 to 58 s to the edge, 17 to 47 s to
lift). From those ranges the freeze should land between about 120 and 196 s (an estimate, not a measurement), under
the 180 s target unless CloudFront is slow at both ends. `make cutover` reports a miss and still passes.

**Aurora at its maximum of 2 capacity units** (ADR-0005), over each `make migrate`:

| What | Cycle 1 | Cycle 2 | Cycle 3 | Cycle 4 | How |
|---|---|---|---|---|---|
| Minutes in which it reached 2 | 19 | 35 | 48 | 40 | `make migrate`, `ServerlessDatabaseCapacity` maximum per minute |
| Capacity, average over the run (lowest minute) | 1.56 (1.5) | 1.60 (1.5) | 1.60 (1.5) | 1.71 (1.5) | The same metric, average per minute |
| CPU, average over the run (busiest minute) | 35% (38%) | 35% (39%) | 36% (40%) | 35% (39%) | `CPUUtilization`, average per minute |

It stays at 2. The load was the same in every cycle, the CPU averaged 35% each time, and nothing slowed: no failed
request, new p95 66 to 110 ms, `make verify --freeze` 18 s. The minutes at 2 grew from 19 to 48 because Aurora
scaled down less often between bursts, not because it ran short. CPU still touches 100% within some minutes (as in
Phase 9.2), and no request failed in them.

## Phase 9.5: cost before and after (the 2026-12-16 runs, read on 2026-12-20)

`make cost FROM=2026-12-16 TO=2026-12-17`, once both days were settled: the four runs of Phase 9.4, usage before
credits and tax. The four cycles cost **$2.00**, about $0.50 each.

| Label | Cost | Per cycle | Mostly |
|---|---|---|---|
| Legacy | $0.310 | $0.08 | `t3.medium` with Windows, 3.549 h: $0.213; two interface endpoints: $0.080; gp3 disk: $0.017 |
| Serverless | $1.106 | $0.28 | Aurora, 7.467 capacity-unit hours: $0.896; 44 Cognito tokens: $0.099; 95,021 API Gateway requests: $0.095 |
| Migration | $0.584 | $0.15 | 472 KeyValueStore API calls: $0.472; DMS, 3 h: $0.112 |
| Persistent | $0.095 | Not per cycle | The Windows image's snapshot, two days: about $1.47 a month |
| Other | $0.067 | Not per cycle | Cost Explorer's own requests; another project's container images |

Lambda, CloudFront requests and functions, X-Ray and CloudWatch were billed $0: the free tiers covered them.

**An hour of each system.** Legacy is the billed rates. Serverless is worked out, not billed as such: Aurora's average
capacity over the 37 whole minutes in which the Windows server was gone and the decommission load was still running,
plus the cost per request over all four cycles, at that load's 11.5 requests a second.

| Per hour | Legacy | Serverless, 11.5 requests/s | How |
|---|---|---|---|
| Server; 45 GB disk; two interface endpoints | $0.060; $0.005; $0.020 | None | Cost Explorer rates |
| Aurora capacity | None | $0.196 | 1.63 units on average (1.51 to 1.79 by cycle) at $0.12, `ServerlessDatabaseCapacity` per minute |
| API Gateway; Aurora I/O | None | $0.042; $0.003 | 41,518 requests an hour; the I/O of all four cycles, per request |
| **As billed** | **$0.085** | **$0.241** | |
| What the free tiers covered, at list price | None | $0.315 | X-Ray $0.204, CloudFront $0.054, logs $0.045, Lambda $0.013 |
| **At list price, no free tier** | **$0.085** | **$0.556** | |

The serverless column leaves out Cognito tokens, because a client reuses one, and Aurora's storage ($0.10 per
GB-month, the only charge while Aurora is paused). Dividing legacy's $0.310 by its 3.549 hours gives $0.087 instead of
$0.085, because endpoint hours are billed whole.

**Under steady load the new system costs more per hour, about 2.8 times as billed.** Legacy costs the same busy or
idle: $2.04 a day. Serverless is cheaper below these hours of this load a day, if Aurora is paused for the rest (an
estimate; a whole day was not measured):

| Legacy counted as | As billed | At list price |
|---|---|---|
| Server, disk and endpoints ($2.04 a day) | 8.5 h | 3.7 h |
| Server and disk only ($1.56 a day) | 6.5 h | 2.8 h |

- **Aurora is the cost**, about 80% of the billed hour. It held 1.5 to 2 units at about 35% CPU, so its cost per
  request should fall with more traffic before it needs a higher maximum (not tested).
- **X-Ray stored 93,340 traces for 95,021 API requests.** At list price it is the largest cost after Aurora, so a
  production system should sample.
- **KeyValueStore API calls cost four times as much as DMS**: 118 a cycle at $0.001, from the scripts that move and
  check the weights.
- **The SQL Server licence is not in legacy's figure.** The demo runs Developer edition, which is free and not
  licensed for production. By list price, Standard adds $0.48 an hour to a server with 4 vCPUs (`m6i.xlarge`), more
  than the whole serverless hour as billed.

## Behaviour differences caught

| Found | Behaviour | Legacy | New system |
|---|---|---|---|
| Phase 1.6 | Order line Sku longer than 40 characters | 500 "An error has occurred." (SQL Server 2629 on CU32; deadlock 1205 on RTM) | 400 "A value is longer than the field allows." (Phase 8.1); write parity reports `write-12` as this known difference |
| Phase 4.3 | `Location` header of a create, through the front door | `http://ip-10-60-0-38.ec2.internal/api/purchase-orders/2001`: the server's private name, because CloudFront does not forward `Host` (ADR-0004) | A usable URL (planned); parity compares the path only |
| Phase 6.1 | Search text containing `[...]` (`q=[a-c]`) | A `LIKE` character class: matches `a`, `b` or `c` | Plain text, as PostgreSQL's `ILIKE` has no character classes; `%` and `_` still match as before (behaviour map, row 3) |
| Phase 8.1 | A create or decision whose body cannot be read as the request | 400 `{"Message":"The request is invalid.","ModelState":{...}}` with Web API's details | 400 `{"Message":"The request is invalid."}`, without the details |
| Phase 8.2 | The same order submitted twice | Two orders (`write-14`, `write-15`) | The same without a key; with an `Idempotency-Key`, one order and the same answer (behaviour 17) |
| Phase 8.3 | Over-long Sku and order numbers | The refusal takes no number: the next order is the next id | The refusal uses up one sequence value, so the next order skips a number (behaviour 15); write parity leaves `write-12` out of its replay so the recorded ids match |
| Phase 6.2 | A request with no `X-Api-Key` (`suppliers-no-api-key`) | 401 `{"Message":"A valid X-Api-Key header is required."}` from the application | Rejected by API Gateway with Cognito before any function runs: 401 with API Gateway's own body when the token is missing (confirmed on the deployed pair, Phase 6.4); the functions never see it |

## List prices checked (not measurements)

AWS Price List API, us-east-1, 2026-11-21: Windows `t3.medium` $0.060/h; gp3 $0.08/GB-month; Aurora Serverless v2
PostgreSQL $0.12 per capacity-unit hour (I/O-Optimized $0.16); DMS `t3.small` single-AZ $0.0372/h; interface endpoint
$0.01/h per zone; EBS snapshot $0.05/GB-month; S3 Standard $0.023/GB-month; ALB $0.0225/h; T3 surplus CPU credits
$0.05 (Linux) / $0.096 (Windows) per vCPU-hour.

The same API, 2026-12-20, for Phase 9.5: Lambda on arm64 $0.0000133334 per GB-second and $0.20 per million requests;
CloudFront $1.00 per million HTTPS requests, $0.10 per million function runs, $0.03 per million KeyValueStore reads and
$0.085/GB out; X-Ray $5.00 per million traces stored; Lambda's logs $0.50/GB; Aurora storage $0.10/GB-month; Windows
`m6i.xlarge` $0.376/h, with SQL Server Standard $0.856/h.
