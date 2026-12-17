# ADR-0018: The business rules move out of the stored procedures into a tested C# library

**Status:** Accepted (Phases 6 to 8)

## Context

The legacy app's rules live in seven SQL Server stored procedures: 249 lines of T-SQL, not counting blank lines and
comments ([measurements](../measurements.md)). They cover:
- line amounts and their rounding
- the 50-line limit and the checks on each line
- the active-supplier check
- order numbering
- the approval limit
- the status change from Pending, with its concurrency check
- the audit rows
- the nightly export's selection

The rules are tested only through the database ([assessment](../assessment.md), risk F1). Clients see each
procedure's `THROW` message, and the API maps its number to a status.

The target is Aurora PostgreSQL ([ADR-0005](0005-aurora-postgresql-serverless-v2.md)), which cannot run T-SQL. The
new side must still give the same answers, as the golden files record them
([ADR-0009](0009-golden-files-define-equivalent.md)).

## Decision

The rules move into `src/PurchaseDesk.Domain`, one C# library that every function uses. Each procedure has one
counterpart:

| Procedure | In `PurchaseDesk.Domain` |
|---|---|
| `usp_ListSuppliers`, `usp_GetSupplier` | `Suppliers` |
| `usp_SearchPurchaseOrders`, `usp_GetPurchaseOrder` | `PurchaseOrders`, with `PurchaseOrderSearch` for the arguments |
| `usp_CreatePurchaseOrder`, `usp_SetPurchaseOrderStatus` | `PurchaseOrderCommands`, with the checks the legacy controller made first |
| `usp_ExportApprovedOrders` and the export program | `ApprovedOrdersExport` |

- **The rules are C#; the queries stay SQL.** Data access is plain SQL through Dapper, so collation, NULL ordering and
  the other engine differences are written where they can be read
  ([behaviour map](../sqlserver-to-postgresql.md)). There is no ORM, and no PL/pgSQL.
- **The same rules in the same order, with the same words.** Each write is one transaction, and its checks run in
  legacy's order, so a request that breaks two rules gets the same message on both sides. Each `THROW` number
  becomes an exception type (behaviour 14): 50001 answers 400, 50002 404, 50003 and 50004 409, and 50005 422, each
  with the procedure's message.
- **What the procedures did with the engine is done by hand, and named:**
  - rounding half away from zero (behaviour 1)
  - `nextval` before the one insert, instead of a placeholder row (behaviour 13)
  - a new 8-byte `row_version` on every change, where SQL Server's `rowversion` did it on its own (behaviour 11)
  - always UTC for "now" (behaviour 12)
- **Configuration moves with the rule.** The approval limit came from `Web.config` (`ApprovalLimit`, 25000.00). It
  now comes from the platform layer's `app_approval_limit`, set as `Orders__ApprovalLimit` on the write function.
- **The database user is the boundary.** Each function's user may do only what its procedures did
  ([ADR-0015](0015-function-identity-iam-database-and-cognito.md)). For example, `orders_write` inserts orders, lines
  and audit rows, changes only an order's decision and token, and deletes nothing.

## Consequences

- The rules run without Windows and without SQL Server. `make app-test` runs the functions' unit and integration
  tests against PostgreSQL 17 holding exactly the legacy seed, and CI runs them on every pull request
  (`app.yml`).
- Every golden file has its test. Of the 38 API responses, the parity tests compare the 22 reads and replay the 14
  writes against `orders-write`. The other 2 are listed differences, not hidden ones: the over-long Sku answers 400
  instead of 500 (behaviour 15), and API Gateway answers a missing token. The 2 export files are compared byte for
  byte.
- Through the migration the rules existed twice: in T-SQL on legacy and in C# on new. Reads ran both side by side
  while weights moved. Writes moved in one step ([ADR-0001](0001-staged-migration.md)), so only one copy ever wrote.
- The database no longer enforces the rules itself: any client with a function's database user could skip them.
  Only that function's IAM role can sign in as it. The master user is used only by the `make` scripts, through the
  Data API (ADR-0013).
- `make decommission` retires the T-SQL with the legacy server. The procedures stay in the frozen `legacy/` folder
  as the record of what was replaced.

## Alternatives considered

- **Babelfish for Aurora PostgreSQL:** runs the T-SQL as it is, which keeps the rules in the database, the very thing
  being moved out (ADR-0005).
- **Port the procedures to PL/pgSQL:** the rules would stay in the database, tested only through it. The schema
  migration runner also refuses dollar quoting ([ADR-0013](0013-schema-migrations-through-the-data-api.md)).
- **An ORM such as Entity Framework Core:** it would generate the SQL whose engine differences have to be matched
  exactly, and hide them.
- **The rules inside each function, without a shared library:** the read and write functions share the order's
  shape and messages, and two copies could drift apart.
