#!/usr/bin/env bash
# Test scripts/verify.sh, and the write cutover's freeze on SQL Server, without AWS: SQL Server 2019 CU32 and
# PostgreSQL 17 in Docker, the legacy schema on one and our migrations on the other, the same rows in both, then
# nothing left behind.
#
#   make verify-test    (CI runs it on every pull request that touches the database, the scripts or the legacy schema)
#
# 1. The same rows give the same checksums, with the awkward values in them: non-ASCII and emoji text, NULL next to
#    '', a tab and a newline inside text, datetime milliseconds (.003, .567, .997), money, decimals, a rowversion.
# 2. One changed value, a missing row, NULL instead of '' and one millisecond are each caught, in the right table and
#    the right block of ids, and nothing else is reported.
# 3. The column spec covers every column of both schemas, so a column added later cannot go unchecked.
# 4. scripts/sql/legacy-writes.sql (make cutover): frozen, the app's user cannot run the two procedures that write
#    but can still read; thawed, it can write again. Freezing twice and thawing twice are harmless.
# 5. DMS validation states: make verify waits for every table to be Validated; make cutover's --freeze also takes
#    pending rows; both refuse a failed or suspended record, any other state and a missing table.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERIFY="$ROOT/scripts/verify.sh"

work="$(mktemp -d)"
chmod 755 "$work"
sqlserver="purchasedesk-verify-sqlserver-$$"
postgres="purchasedesk-verify-postgres-$$"
cleanup() { docker rm -f "$sqlserver" "$postgres" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT

failures=0
ok() { printf '    ok    %s\n' "$*"; }
bad() { printf '    FAIL  %s\n' "$*"; failures=$((failures + 1)); }

# ---------------------------------------------------------------- two databases

echo "Starting SQL Server 2019 CU32 and PostgreSQL 17 in Docker"
docker run -d --name "$sqlserver" --platform linux/amd64 -e ACCEPT_EULA=Y -e MSSQL_PID=Developer \
  -e MSSQL_SA_PASSWORD="Pd1-$(openssl rand -hex 16)" -v "$ROOT:/repo:ro" -v "$work:/work:ro" \
  mcr.microsoft.com/mssql/server:2019-CU32-GDR8-ubuntu-20.04 >/dev/null
docker run -d --name "$postgres" -e POSTGRES_PASSWORD=test -e POSTGRES_DB=purchasedesk \
  -v "$ROOT:/repo:ro" -v "$work:/work:ro" postgres:17 >/dev/null

ss() { # sqlcmd in the SQL Server container; the sa password stays in the container's environment
  docker exec "$sqlserver" bash -c \
    '/opt/mssql-tools18/bin/sqlcmd -S localhost -U sa -P "$MSSQL_SA_PASSWORD" -C -b "$@"' sqlcmd "$@"
}
pg() { docker exec -e PGHOST=localhost -e PGUSER=postgres -e PGPASSWORD=test -e PGDATABASE=purchasedesk "$postgres" \
  psql -X -q -v ON_ERROR_STOP=1 "$@"; }

for _ in $(seq 60); do pg -c 'select 1' >/dev/null 2>&1 && break; sleep 2; done
for _ in $(seq 90); do ss -Q 'SELECT 1' >/dev/null 2>&1 && break; sleep 2; done
ss -Q 'SELECT 1' >/dev/null || { echo "SQL Server did not start"; docker logs "$sqlserver" | tail -20; exit 1; }

echo "Loading the legacy schema into SQL Server and the migrations into PostgreSQL"
ss -i /repo/legacy/database/00-create-database.sql >/dev/null
ss -i /repo/legacy/database/01-schema.sql >/dev/null
pg -c "create role rds_iam" >/dev/null # predefined on RDS only (migration 0004)
for migration in "$ROOT"/database/migrations/*.sql; do
  pg -f "/repo/database/migrations/${migration##*/}" >/dev/null
done

# ---------------------------------------------------------------- the same rows on both sides

cat > "$work/fixture-sqlserver.sql" <<'SQL'
SET NOCOUNT ON;
SET IDENTITY_INSERT dbo.Suppliers ON;
INSERT dbo.Suppliers (Id, Code, Name, Email, IsActive, CreatedAt) VALUES
  (1,   'ACME', N'Acme Ltd',                                            'orders@acme.example', 1, '2026-01-05T14:26:51.567'),
  (2,   'MUE',  N'M' + NCHAR(252) + N'ller GmbH',                       NULL,                  0, '2026-02-01T00:00:00.003'),
  (3,   'SOC',  N'Soci' + NCHAR(233) + N't' + NCHAR(233) + N' Fournitures', '',               1, '2026-02-01T08:00:00.000'),
  (600, 'ZETA', N'Zeta Supplies',                                       'z@zeta.example',      1, '2026-03-01T12:00:00.997');
SET IDENTITY_INSERT dbo.Suppliers OFF;
SET IDENTITY_INSERT dbo.PurchaseOrders ON;
INSERT dbo.PurchaseOrders (Id, OrderNumber, SupplierId, Status, OrderDate, RequiredBy, Notes, TotalAmount, CreatedBy, DecidedBy, DecidedAt) VALUES
  (1,   'PO-000001', 1,   'Pending',  '2026-01-05T14:26:51.567', '2026-01-16', N'URGENT ' + NCHAR(8211) + N' dock 4', 13323.16, N'A.Kumar', NULL,    NULL),
  (2,   'PO-000002', 2,   'Approved', '2026-01-06T09:00:00.000', NULL,         NULL,                                  0,        N'J.Smith', N'M.Lee', '2026-12-12T21:48:16.567'),
  (501, 'PO-000501', 600, 'Rejected', '2026-10-23T21:59:55.000', '2026-11-01', N'Rush ' + NCHAR(0xD83D) + NCHAR(0xDE80), 5689.25, N'A.Kumar', N'M.Lee', '2026-10-24T10:00:00.003');
SET IDENTITY_INSERT dbo.PurchaseOrders OFF;
SET IDENTITY_INSERT dbo.PurchaseOrderLines ON;
INSERT dbo.PurchaseOrderLines (Id, PurchaseOrderId, LineNumber, Sku, Description, Quantity, UnitPrice, DiscountPercent, LineAmount) VALUES
  (1,    1,   1, 'SKU-1', N'Widget',                                      3,  34.00,  7.50,   94.35),
  (2,    1,   2, 'SKU-2', N'Gro' + NCHAR(223) + N'e bolt',                11, 126.79, 0,      1394.69),
  (1000, 501, 1, 'SKU-3', N'Tab' + NCHAR(9) + N'inside',                  1,  0.0001, 100,    0);
SET IDENTITY_INSERT dbo.PurchaseOrderLines OFF;
SET IDENTITY_INSERT dbo.AuditLog ON;
INSERT dbo.AuditLog (Id, OccurredAt, Action, PurchaseOrderId, Actor, Detail) VALUES
  (1,    '2026-01-05T14:26:51.570', 'OrderCreated',  1,    N'A.Kumar', NULL),
  (2,    '2026-12-12T21:48:16.570', 'OrderApproved', 2,    N'M.Lee',   N'Approved PO-000002'),
  (3,    '2026-12-12T22:00:00.000', 'Note',          NULL, N'system',  N''),
  (2000, '2026-12-12T22:00:00.007', 'OrderRejected', 501,  N'M.Lee',   N'Line 1' + NCHAR(10) + N'Line 2');
SET IDENTITY_INSERT dbo.AuditLog OFF;
SQL
ss -d PurchaseDesk -i /work/fixture-sqlserver.sql >/dev/null

# The rowversion values are SQL Server's own, so PostgreSQL gets them from there, as DMS copies them.
row_version() { ss -d PurchaseDesk -h -1 -W -Q "SET NOCOUNT ON; SELECT CONVERT(varchar(20), CONVERT(binary(8), RowVer), 2) FROM dbo.PurchaseOrders WHERE Id = $1" | tr -d '\r[:space:]'; }
rv1="$(row_version 1)"; rv2="$(row_version 2)"; rv501="$(row_version 501)"

cat > "$work/fixture-postgres.sql" <<SQL
insert into purchasedesk.suppliers (id, code, name, email, is_active, created_at) values
  (1,   'ACME', 'Acme Ltd',               'orders@acme.example', true,  '2026-01-05 14:26:51.567'),
  (2,   'MUE',  'Müller GmbH',            null,                  false, '2026-02-01 00:00:00.003'),
  (3,   'SOC',  'Société Fournitures',    '',                    true,  '2026-02-01 08:00:00.000'),
  (600, 'ZETA', 'Zeta Supplies',          'z@zeta.example',      true,  '2026-03-01 12:00:00.997');
insert into purchasedesk.purchase_orders (id, order_number, supplier_id, status, order_date, required_by, notes, total_amount, created_by, decided_by, decided_at, row_version) values
  (1,   'PO-000001', 1,   'Pending',  '2026-01-05 14:26:51.567', '2026-01-16', 'URGENT – dock 4', 13323.16, 'A.Kumar', null,    null,                      decode('$rv1', 'hex')),
  (2,   'PO-000002', 2,   'Approved', '2026-01-06 09:00:00.000', null,         null,              0,        'J.Smith', 'M.Lee', '2026-12-12 21:48:16.567', decode('$rv2', 'hex')),
  (501, 'PO-000501', 600, 'Rejected', '2026-10-23 21:59:55.000', '2026-11-01', 'Rush 🚀',         5689.25,  'A.Kumar', 'M.Lee', '2026-10-24 10:00:00.003', decode('$rv501', 'hex'));
insert into purchasedesk.purchase_order_lines (id, purchase_order_id, line_number, sku, description, quantity, unit_price, discount_percent, line_amount) values
  (1,    1,   1, 'SKU-1', 'Widget',           3,  34.00,  7.50, 94.35),
  (2,    1,   2, 'SKU-2', 'Große bolt',       11, 126.79, 0,    1394.69),
  (1000, 501, 1, 'SKU-3', E'Tab\tinside',     1,  0.0001, 100,  0);
insert into purchasedesk.audit_log (id, occurred_at, action, purchase_order_id, actor, detail) values
  (1,    '2026-01-05 14:26:51.570', 'OrderCreated',  1,    'A.Kumar', null),
  (2,    '2026-12-12 21:48:16.570', 'OrderApproved', 2,    'M.Lee',   'Approved PO-000002'),
  (3,    '2026-12-12 22:00:00.000', 'Note',          null, 'system',  ''),
  (2000, '2026-12-12 22:00:00.007', 'OrderRejected', 501,  'M.Lee',   E'Line 1\nLine 2');
SQL
pg -f /work/fixture-postgres.sql >/dev/null

# ---------------------------------------------------------------- the checks

"$VERIFY" --sql sqlserver > "$work/verify-sqlserver.sql"
ss -d PurchaseDesk -f 65001 -h -1 -W -s '|' -i /work/verify-sqlserver.sql | tr -d '\r' | grep '|' | tr '|' '\t' \
  > "$work/sqlserver.out"

# postgres_hashes <change>: PostgreSQL's hashes after the change, in a transaction that is rolled back.
postgres_hashes() {
  { printf 'begin;\n%s\n' "$1"; "$VERIFY" --sql postgres; printf 'rollback;\n'; } > "$work/verify-postgres.sql"
  pg -At -F $'\t' -f /work/verify-postgres.sql
}

# expect <what> <change> <expected exit> <text the output must contain>...
expect() {
  local what=$1 change=$2 want=$3 got=0 text
  shift 3
  postgres_hashes "$change" > "$work/postgres.out"
  "$VERIFY" --compare "$work/sqlserver.out" "$work/postgres.out" > "$work/compare.out" || got=$?
  for text in "$@"; do
    grep -qF -- "$text" "$work/compare.out" || { bad "$what: no \"$text\""; sed 's/^/          /' "$work/compare.out"; return; }
  done
  if [[ "$got" == "$want" ]]; then ok "$what"; else bad "$what: exit $got, expected $want"; sed 's/^/          /' "$work/compare.out"; fi
}

echo "1. The same rows give the same checksums"
expect "identical rows: every table PASS" "" 0 \
  "table=suppliers rows=4/4" "table=purchase_orders rows=3/3" "table=purchase_order_lines rows=3/3" \
  "table=audit_log rows=4/4" "tables=4 matched=4 status=PASS"

echo "2. Differences are caught, in the right place"
expect "one changed amount" \
  "update purchasedesk.purchase_orders set total_amount = total_amount + 0.0001 where id = 501;" 1 \
  "table=purchase_orders rows=3/3" "status=FAIL" "differs: ids 500-999 (rows 1/1)" "matched=3"
expect "a missing row" "delete from purchasedesk.audit_log where id = 3;" 1 \
  "table=audit_log rows=4/3" "differs: ids 0-499 (rows 3/2)" "matched=3"
expect "NULL instead of ''" "update purchasedesk.suppliers set email = null where id = 3;" 1 \
  "differs: ids 0-499 (rows 3/3)" "matched=3"
expect "one millisecond" \
  "update purchasedesk.audit_log set occurred_at = occurred_at + interval '1 millisecond' where id = 2000;" 1 \
  "differs: ids 2000-2499 (rows 1/1)" "matched=3"
expect "a changed rowversion" "update purchasedesk.purchase_orders set row_version = '\\x0000000000000001' where id = 1;" 1 \
  "differs: ids 0-499 (rows 2/2)" "matched=3"

echo "3. The spec covers every column of both schemas"
while read -r table legacy columns; do
  want_legacy="$(tr ' ' '\n' <<<"$columns" | cut -d: -f1 | sort | tr '\n' ' ')"
  want_target="$(tr ' ' '\n' <<<"$columns" | cut -d: -f2 | sort | tr '\n' ' ')"
  have_legacy="$(ss -d PurchaseDesk -h -1 -W -Q "SET NOCOUNT ON; SELECT COLUMN_NAME FROM INFORMATION_SCHEMA.COLUMNS WHERE TABLE_SCHEMA = 'dbo' AND TABLE_NAME = '$legacy'" | tr -d '\r' | sed '/^$/d' | sort | tr '\n' ' ')"
  have_target="$(pg -At -c "select column_name from information_schema.columns where table_schema = 'purchasedesk' and table_name = '$table'" | sort | tr '\n' ' ')"
  if [[ "$want_legacy" == "$have_legacy" ]]; then ok "dbo.$legacy: every column"
  else bad "dbo.$legacy: spec [$want_legacy] schema [$have_legacy]"; fi
  if [[ "$want_target" == "$have_target" ]]; then ok "purchasedesk.$table: every column"
  else bad "purchasedesk.$table: spec [$want_target] schema [$have_target]"; fi
done < <("$VERIFY" --spec)

echo "4. The write freeze on SQL Server"
for script in 03-types.sql procedures/usp_ListSuppliers.sql procedures/usp_CreatePurchaseOrder.sql \
              procedures/usp_SetPurchaseOrderStatus.sql; do
  ss -i "/repo/legacy/database/$script" >/dev/null
done
# A stand-in for the app pool's user, with the same permission: EXECUTE on the schema.
ss -d PurchaseDesk -Q "CREATE USER app WITHOUT LOGIN; GRANT EXECUTE ON SCHEMA::dbo TO app;" >/dev/null
writes() { # writes <action>: runs legacy-writes.sql and prints its state line
  ss -d PurchaseDesk -h -1 -W -v Action="$1" AppLogin=app -i /repo/scripts/sql/legacy-writes.sql | tr -d '\r' | sed '/^$/d'
}
# As the app: the error number each call ends with (0 for the read that worked). Neither write can succeed: 50001 is
# "no lines", 50002 "no such order", 229 "permission denied", so nothing is written either way. A procedure that
# throws under XACT_ABORT leaves its transaction doomed, so each CATCH rolls it back.
as_app() {
  ss -d PurchaseDesk -h -1 -W -Q "SET NOCOUNT ON; EXECUTE AS USER = 'app';
    DECLARE @lines dbo.PurchaseOrderLineInput, @create int = 0, @decide int = 0, @read int = 0;
    BEGIN TRY EXEC dbo.usp_CreatePurchaseOrder @SupplierId = 1, @CreatedBy = N'app', @Lines = @lines; END TRY
    BEGIN CATCH SET @create = ERROR_NUMBER(); IF XACT_STATE() <> 0 ROLLBACK; END CATCH;
    BEGIN TRY EXEC dbo.usp_SetPurchaseOrderStatus @Id = 999999, @NewStatus = 'Approved', @DecidedBy = N'app',
      @ApprovalLimit = 1, @RowVer = 0x0000000000000001; END TRY
    BEGIN CATCH SET @decide = ERROR_NUMBER(); IF XACT_STATE() <> 0 ROLLBACK; END CATCH;
    BEGIN TRY DECLARE @s TABLE (Id int, Code varchar(20), Name nvarchar(200), Email varchar(254), IsActive bit);
      INSERT @s EXEC dbo.usp_ListSuppliers; END TRY
    BEGIN CATCH SET @read = ERROR_NUMBER(); IF XACT_STATE() <> 0 ROLLBACK; END CATCH;
    REVERT;
    SELECT CONCAT('create=', @create, ' decide=', @decide, ' read=', @read);" | tr -d '\r' | sed '/^$/d'
}
check_writes() { # check_writes <what> <expected state> <expected calls> <action>
  local state calls
  state="$(writes "$4")"
  calls="$(as_app)"
  if [[ "$state" == "legacy-writes|$2" && "$calls" == "$3" ]]; then ok "$1"
  else bad "$1: state [$state] calls [$calls], expected [legacy-writes|$2] [$3]"; fi
}
check_writes "before: open, and the procedures run" open "create=50001 decide=50002 read=0" state
check_writes "frozen: both writes denied, reads still run" frozen "create=229 decide=229 read=0" freeze
check_writes "frozen again: no change" frozen "create=229 decide=229 read=0" freeze
check_writes "thawed: the procedures run again" open "create=50001 decide=50002 read=0" thaw
check_writes "thawed again: no change" open "create=50001 decide=50002 read=0" thaw
if ss -d PurchaseDesk -v Action=freeze AppLogin=nobody -i /repo/scripts/sql/legacy-writes.sql >/dev/null 2>&1; then
  bad "a user that does not exist is refused"
else ok "a user that does not exist is refused"; fi

echo "5. DMS validation states"
# states <list>: a table-statistics file, as dms_validation saves it, from "name:state:failed:suspended,..."
states() { tr ',:' '\n\t' <<<"$1" > "$work/validation"; }
judge() { # judge <what> <wait exit> <freeze exit>: both modes against $work/validation
  local mode want got
  for mode in wait freeze; do
    if [[ "$mode" == wait ]]; then want=$2; else want=$3; fi
    got=0; "$VERIFY" --validation "$mode" "$work/validation" || got=$?
    if [[ "$got" == "$want" ]]; then ok "$1 ($mode)"; else bad "$1 ($mode): exit $got, expected $want"; fi
  done
}
all="Suppliers:Validated:0:0,PurchaseOrders:Validated:0:0,PurchaseOrderLines:Validated:0:0,AuditLog:Validated:0:0"
states "$all,ReplicationHeartbeat:Validated:0:0"; judge "every table Validated" 0 0
states "${all/PurchaseOrders:Validated/PurchaseOrders:Pending records},ReplicationHeartbeat:Pending revalidation:0:0"
judge "rows still pending" 1 0
states "${all/AuditLog:Validated/AuditLog:Pending validation}"; judge "a table waiting for validation" 1 0
states "${all/AuditLog:Validated:0:0/AuditLog:Pending records:1:0}"; judge "a failed record" 1 1
states "${all/Suppliers:Validated:0:0/Suppliers:Validated:0:2}"; judge "a suspended record" 1 1
states "${all/PurchaseOrderLines:Validated/PurchaseOrderLines:Mismatched records}"; judge "mismatched records" 1 1
states "${all/AuditLog:Validated/AuditLog:Table error}"; judge "a table error" 1 1
states "${all%,*}"; judge "a table missing" 1 1
states "suppliers:Validated:0:0,purchase_orders:Validated:0:0,purchase_order_lines:Validated:0:0,audit_log:Pending records:0:0"
judge "Aurora names count too" 1 0

echo
if (( failures )); then echo "RESULT verify-test failures=$failures status=FAIL"; exit 1; fi
echo "RESULT verify-test status=PASS"
