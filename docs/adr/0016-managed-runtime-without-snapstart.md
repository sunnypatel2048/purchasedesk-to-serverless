# ADR-0016: The functions stay on the managed runtime, without SnapStart

**Status:** Accepted (Phase 6.6)

## Context

[ADR-0006](0006-lambda-dotnet10-arm64.md) chose the .NET 10 managed runtime on arm64 and left cold starts to be
measured, with SnapStart and Native AOT as the options to weigh. A cold start matters most here on the first request
after a quiet spell, which can also meet an Aurora resume (about 15 s) under API Gateway's 30-second limit.

SnapStart initialises a published version once, snapshots its memory, and restores the snapshot instead of starting
.NET. It works only on published versions, so API Gateway calls each function's `live` alias. Before the snapshot the
functions send warm-up requests that stop short of the database: a connection or IAM token kept in a snapshot would be
stale after a restore. A snapshot is charged while its version exists (at least 3 hours) and each restore is charged.

Measured on AWS ([measurements](../measurements.md), Phase 6.6), 20 cold starts each way at 1024 MB:

| | SnapStart off | SnapStart on |
|---|---|---|
| Init or restore, median per round | 342 to 487 ms | 607 to 646 ms |
| First request | 1.56 to 2.05 s | 1.55 to 1.81 s |
| Cold start in all | 1.95 to 2.55 s | 2.15 to 2.50 s |

## Decision

- The functions run on the managed runtime with SnapStart off. Restoring a snapshot takes longer than starting this
  app, and the cost that remains, the first request at about 1.6 s, is one SnapStart does not touch.
- The switch stays: `app_snapstart` publishes the versions with snapshots, and `make coldstart` measures either mode
  the same way, so the comparison can be run again when the app or the runtime changes.
- Cold starts are accepted at about 2 to 2.5 s. They are below API Gateway's limit, warm requests take milliseconds,
  and Phase 7's load tests will show how often clients meet one.

## Consequences

- No snapshot charges, and a deploy takes no extra time for snapshots (56 s for both functions when they were on).
- Every change still publishes a version behind the `live` alias, which costs nothing and keeps the switch one
  variable.
- The first request after a quiet spell takes 2 to 3 s; one that also wakes Aurora waits about 15 s more.

## Alternatives considered

- **SnapStart with the warm-up described above:** measured, and slower overall (table above).
- **SnapStart warming the database path too:** a warm-up that queries the database, plus a hook after restore that
  clears the connection pool and fetches a fresh token. It could take much of the first request's 1.6 s into the
  snapshot, but needs a migrated schema whenever Terraform publishes a version, and a mistake leaves stale state in
  every restore. Not tried.
- **Native AOT:** compiles ahead of time, so there is little to compile on the first request, which is where the time
  goes. It needs trimming-safe code (Dapper's reflection would move to its AOT source generator) and a custom runtime
  (`provided.al2023`). The better candidate if cold starts become a problem; left as a stretch item.
- **Provisioned concurrency:** removes cold starts for the environments kept warm, but bills every hour, which goes
  against idle cost being zero (ADR-0006).
- **More memory:** more CPU shortens start-up, at a higher price per millisecond. Not measured.
