# ADR-0004: The front door is CloudFront, with a CloudFront Function reading weights from a KeyValueStore

**Status:** Accepted (measured in Phase 0.5)

## Context

During the migration one endpoint must serve both systems and decide per request which one answers: the
legacy server, which must stay private, or API Gateway. Weights change during the migration and must be
reversible. There is no custom domain, and nothing should bill by the hour when idle.

## Decision

- One CloudFront distribution on its default `cloudfront.net` domain, with two origins: the legacy EC2 instance
  through a **VPC origin** (private subnet, no public address) and the API Gateway HTTP API.
- A viewer-request **CloudFront Function** (runtime `cloudfront-js-2.0`) reads the route's weight from a
  **KeyValueStore** and calls `cf.selectRequestOriginById()`. A hash of an `X-Client-Id` header keeps each client
  on one side; a token-gated override header forces a side for parity tests.
- Caching is off for the API; the origin request policy forwards every viewer header except `Host`
  (API Gateway rejects a foreign `Host`).
- The legacy server's security group admits CloudFront's managed prefix list
  (`com.amazonaws.global.cloudfront.origin-facing`). The VPC needs an internet gateway attached, though the
  private subnet has no route to it.
- Weights are runtime state, changed by scripts. Terraform ignores them.
- The function's logic is unit-tested in CI before merge (`infra/modules/edge/tests`, `make test-edge`), including
  the runtime rule below, and checked with `aws cloudfront test-function` in AWS. Terraform publishes it on apply.
  (Phase 4.3: this first said `test-function` would run before every publish to `LIVE`, which a Terraform apply
  cannot do; the CI tests take that place.)
- A write freeze (`writes-frozen` in the KeyValueStore) makes the function answer every write with 503 and
  `Retry-After` while reads keep flowing: the switch for the single write cutover (ADR-0001). The flag reaches edge
  servers over about a minute (Phase 4.3: first 503 after 41 s, then 3 of 20 writes still reached legacy), so the
  cutover waits for a long run of consecutive 503s, not for the flag to be set, before moving writes.
  (Phase 8.4: `make cutover` does not rely on the flag alone. Right after setting it, it denies the legacy app its two
  writing procedures on SQL Server, so a write that reaches legacy through an edge server without the flag fails
  instead of landing. It moves the write weights while still frozen, and lifts the freeze no sooner than 90 seconds
  later, because the store does not promise that two keys reach an edge server together.)
- Accepted side effect of not forwarding `Host`: the legacy server sees its own private DNS name as the host, so the
  `Location` header of a create carries that name. The parity tests compare the `Location` path only.

## Consequences

Measured in Phase 0.5:

| What | Result |
|---|---|
| VPC origin create / delete | 8m14s / 7m23s |
| Distribution create / delete | 3m00s / 3m14s |
| Whole edge spike up / down | 11m36s / 12m07s |
| Weight change to fully applied at one edge location | about 75 s (first edge hosts at about 35 s) |
| 50% split, 200 clients | 92 new, 108 legacy |
| Function compute utilisation | 8% |

- **Rollback takes about 90 seconds, not seconds.** No CloudFront mechanism is faster than a KeyValueStore update.
  (Phase 7.3: `make rollback` took 62 to 66 s from 100%, and 63 s from 50% under load.)
- **The edge flag alone cannot guarantee single-writer.** For about 40 seconds during a change, some edge hosts
  still route writes the old way. At freeze, SQL Server is also set read-only. The freeze window target is set
  in Phase 8; about 2 minutes is realistic.
  (Phase 8.4: not read-only; the legacy app is denied its two writing procedures, above. The target was set at
  180 s. Phase 9.4: seven cutovers under load froze writes for 158 to 218 s, three of them within the target. Since
  `make verify` stopped waiting for DMS validation, what is left is the edge: the freeze reaching it, the 90 s the
  write weights get to spread, and the lifted freeze reaching it ([measurements](../measurements.md)).)
- About 11-12 minutes of each `make up` and `make down` is CloudFront, overlapping Aurora and DMS.
- A function with a syntax error the runtime rejects is still published, and fails at the edge as
  `FunctionThrottledError`. Hence the `test-function` check.

## Alternatives considered

- **Application Load Balancer with weighted target groups:** weight changes in seconds and about 3 minutes to
  create. But HTTP-only without a domain, billed hourly ($0.0225/h), and a public load balancer in front of the
  legacy server. Kept as the fallback.
- **Lambda@Edge for routing:** changes origins at the origin-request stage. It is slower to deploy, adds more
  latency and costs more per request than a CloudFront Function, and the routing logic needs none of its extra power.
- **Weights in Terraform:** every change would be an apply; weights are runtime state.
