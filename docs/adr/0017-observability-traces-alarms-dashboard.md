# ADR-0017: Observability: X-Ray traces, native JSON logs, AWS metrics, five alarms and one dashboard

**Status:** Accepted (Phase 9.2)

## Context

The plan asked for Powertools structured logs, metrics and X-Ray traces, a CloudWatch dashboard and alarms defined in
Terraform, and alarm notifications through SNS. Some of this already existed:
- the functions write Lambda's native JSON logs
- the bootstrap layer has the alerts topic, with a confirmed email subscription
- DMS has a lag alarm and a task-failure rule

The rest has to fit four constraints:
- The functions run in a VPC with no NAT ([ADR-0011](0011-private-network-without-nat.md)).
- HTTP APIs and CloudFront do not send traces to X-Ray.
- The account's Lambda concurrency quota was 10 when this was decided (raised to 1,000 on 2026-12-16).
- The demo must run unattended through the cutover, whose write freeze answers writes 503 on purpose.

## Decision

- **Traces.** Every function has active tracing, so Lambda records each invocation, and Powertools Tracing adds
  subsegments:
  - each AWS SDK call: DynamoDB for idempotency keys, S3 for the export
  - each database operation, from opening the connection (an IAM token, or Aurora resuming) to the last query

  The Domain project does not depend on X-Ray. It has a `DatabaseTrace` hook that does nothing until Hosting points it
  at a Powertools subsegment. Npgsql's own activities were not used: X-Ray keeps the current trace context per async
  flow, and Npgsql starts and stops an activity in different flows. Traces start at the function.
- **Logs.** Logs stay Lambda's native JSON, which carries the request ID and, with tracing on, the trace ID, so a
  log line leads to its trace. Powertools Logging would add a second logger for little.
- **Metrics.** The metrics are AWS's own, with no custom metrics. The new side's requests are API Gateway's count, and
  the legacy side's are the front door's count minus that.
- **Alarms.** Five alarms notify the alerts topic on ALARM only. An OK action would also fire as each new alarm first
  reaches OK, an email per alarm on every `make up`. Each threshold keeps a normal cycle quiet:

  | Alarm | Fires when | Why that threshold |
  |---|---|---|
  | Front door 5xx | Above 30% for 3 minutes in a row, each minute judged on its own; a minute of under 50 requests counts as fine | Writes are about a quarter of traffic, so even a freeze that refuses every write stays under 30%; an origin that is down reads near 100%. With no load, one failed request would be 20% or more |
  | New API 5xx | 5 or more in 5 minutes | The freeze's 503s come from the router, before API Gateway |
  | Function throttles | Any, summed over the functions | Load stays far below the quota, so a throttle is never normal |
  | Export errors | Any | The nightly export |
  | Legacy server status check | Failed for 2 minutes | In the legacy module, so it goes at decommission |

- **No latency or capacity alarms.** Latency and Aurora capacity are on the dashboard instead: a paused Aurora's
  15-second resume would trip a latency alarm in a normal cycle.
- **One dashboard.** It covers:
  - the front door, with legacy against new
  - the API's requests, errors and latency
  - each function
  - Aurora
  - the idempotency table
  - the alarms
  - the legacy server and DMS, while they exist

  `make decommission` may change it in place, and `make status` lists every alarm's state.
- **No health route.** API Gateway has no health checks to call one, and `make status` already sends real requests
  to each side.

## Consequences

- A trace shows where a slow request spent its time: initialisation, the database (including a resume) or an AWS
  call.
- Traces leave the VPC without NAT or an `xray` interface endpoint: the Phase 9.2 session found every function
  segment and its subsegments in X-Ray ([measurements](../measurements.md)).
- Powertools Tracing and the X-Ray SDK add about 0.3 MB to each function's zip and some work at start-up, which
  `make coldstart` measures against Phase 6.6.
- **Cost.** The alarms watch nine metrics (the throttles alarm sums four, the front door's reads two) at $0.10 a
  month each, prorated by the hour, so cents per session. The dashboard is up to $3 a month, or nothing within the
  account's three free dashboards. X-Ray's free tier covers the demo's traces.
- `make leftovers` checks for alarms and the dashboard by name.
- **A partial outage under 30% does not fire the front door alarm**, for example one read route failing while the
  rest answer. On the new side the API 5xx alarm counts errors rather than a rate, so it still fires. On the legacy
  side, an app failing on a healthy server shows only on the dashboard, until decommission removes it.
- The front door alarm first averaged 10 minutes against 5%, assuming a freeze of about 140 s. The Phase 9.2 cutover
  under load fired it: freezes run 137 to 190 s, and the average covers only the minutes with data, which read 6.5%
  ([measurements](../measurements.md)). Judging each minute on its own removes both problems. (Phase 9.4: quiet
  through four more cutovers under load, with freezes of 158 to 218 s.)
- The throttles alarm stayed at any throttle when the quota went from 10 to 1,000. At 10 a throttle meant the quota
  was too small (the Phase 9.2 cutover under load hit it); at 1,000 it points to a runaway or a lowered quota.

## Alternatives considered

- **AWS Distro for OpenTelemetry:** a Lambda layer that would pick up Npgsql's activities directly. It adds a
  collector to every cold start and a layer to keep current, for one more span type.
- **Powertools Metrics:** business metrics (orders created, idempotent replays) as embedded metric format. Possible
  later; whether .NET's EMF lines survive JSON log format would have to be checked first.
- **CloudWatch Synthetics canaries:** a health check from outside, billed per run, for a demo that `make status` and
  load tests already exercise.
