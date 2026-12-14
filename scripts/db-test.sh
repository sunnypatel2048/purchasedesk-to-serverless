#!/usr/bin/env bash
# Test the schema migrations and their runner against PostgreSQL 17 in Docker: no AWS, nothing left behind.
#
#   make db-test    (CI runs it on every pull request that touches database/ or the scripts)
#
# 1. Every migration applies to an empty database, and a second run applies nothing.
# 2. The schema keeps the legacy rules that matter: case-insensitive supplier codes, the decision check, 8-byte row
#    versions, explicit id values accepted (DMS copies them), and foreign keys enforced (DMS loads parents first,
#    ADR-0014). The dms role can change the four tables' rows, the lag probe's heartbeat and its control schema,
#    and nothing else; Aurora stamps each heartbeat's arrival. Each read function's user can read only its tables;
#    the write function's user can create orders and decide them, and change nothing else.
# 3. The write cutover's sequence reset moves every identity sequence past rows copied with their own ids.
# 4. The runner refuses an applied migration that changed, dollar quoting, and a file without a final ';', and a
#    failing migration leaves nothing behind.
set -euo pipefail

if [[ "${1:-}" != "--inside" ]]; then
  ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  container="purchasedesk-db-test-$$"
  trap 'docker rm -f "$container" >/dev/null 2>&1 || true' EXIT
  docker run -d --name "$container" -e POSTGRES_PASSWORD=test -e POSTGRES_DB=purchasedesk \
    -v "$ROOT:/repo:ro" postgres:17 >/dev/null
  # Over TCP: during its first start the image runs a temporary server on the socket only.
  for _ in $(seq 60); do
    docker exec "$container" pg_isready -q -h localhost -U postgres -d purchasedesk && break
    sleep 1
  done
  docker exec -e PGHOST=localhost -e PGUSER=postgres -e PGPASSWORD=test -e PGDATABASE=purchasedesk \
    "$container" bash /repo/scripts/db-test.sh --inside
  exit
fi

# ---------------------------------------------------------------- inside the container

cd /repo
failures=0
ok() { printf '    ok    %s\n' "$*"; }
bad() { printf '    FAIL  %s\n' "$*"; failures=$((failures + 1)); }
assert() { local what="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$what"; else bad "$what"; fi; }
q() { psql -X -q -v ON_ERROR_STOP=1 -At -c "$1"; }
check() { if q "$2" >/dev/null 2>&1; then ok "$1"; else bad "$1"; fi; }        # check <what> <sql that must work>
refused() { if q "$2" >/dev/null 2>&1; then bad "$1"; else ok "$1"; fi; }      # refused <what> <sql that must fail>
runner_refuses() { # runner_refuses <what> <expected message> <migrations dir>
  local out
  if out="$(MIGRATIONS_DIR="$3" scripts/db-migrate.sh local 2>&1)"; then bad "$1 (the run succeeded)";
  elif grep -q -- "$2" <<<"$out"; then ok "$1";
  else bad "$1 (unexpected error: $(tail -1 <<<"$out"))"; fi
}

files=$(find database/migrations -name '*.sql' | wc -l | tr -d ' ')
echo "== PostgreSQL $(q 'show server_version'), $files migration(s)"

# Only RDS predefines rds_iam, the role that makes a user sign in with an IAM token (migration 0004).
q "create role rds_iam" >/dev/null

echo "== 1. Apply, then apply again"
out="$(scripts/db-migrate.sh local)" || true
printf '%s\n' "$out" | while IFS= read -r line; do printf '  %s\n' "$line"; done
assert "first run applies all $files" grep -q "RESULT migrations applied=$files skipped=0 status=OK" <<<"$out"
out="$(scripts/db-migrate.sh local)" || true
assert "second run applies nothing" grep -q "RESULT migrations applied=0 skipped=$files status=OK" <<<"$out"
tables="$(q "select string_agg(table_name, ',' order by table_name) from information_schema.tables where table_schema = 'purchasedesk'")"
assert "four tables and the lag probe's: $tables" \
  test "$tables" == "audit_log,purchase_order_lines,purchase_orders,replication_heartbeat,suppliers"

echo "== 2. Legacy rules the schema keeps"
check   "supplier ACME" "insert into purchasedesk.suppliers (code, name) values ('ACME', 'Acme')"
refused "supplier acme collides with ACME (case-insensitive code)" "insert into purchasedesk.suppliers (code, name) values ('acme', 'Acme again')"
check   "explicit id values are accepted (DMS copies the legacy ids)" "insert into purchasedesk.suppliers (id, code, name) values (500, 'S500', 'Copied')"
check   "order with an 8-byte row version" "insert into purchasedesk.purchase_orders (order_number, supplier_id, created_by, row_version) values ('PO-1', 500, 'test', '\\x00000000000017a3')"
refused "row version that is not 8 bytes" "insert into purchasedesk.purchase_orders (order_number, supplier_id, created_by, row_version) values ('PO-2', 500, 'test', '\\x01')"
refused "Approved without decided_by and decided_at" "insert into purchasedesk.purchase_orders (order_number, supplier_id, status, created_by, row_version) values ('PO-3', 500, 'Approved', 'test', '\\x0000000000000001')"
refused "status outside Pending, Approved, Rejected" "insert into purchasedesk.purchase_orders (order_number, supplier_id, status, created_by, row_version) values ('PO-4', 500, 'pending', 'test', '\\x0000000000000001')"
refused "order line for a missing order (foreign key)" "insert into purchasedesk.purchase_order_lines (purchase_order_id, line_number, sku, description, quantity, unit_price, line_amount) values (999, 1, 'X', 'x', 1, 1, 1)"

echo "== 2b. The dms role (DMS target user): least privilege"
assert "dms cannot log in until scripts/dms.sh sets its password" \
  test "$(q "select rolcanlogin from pg_roles where rolname = 'dms'")" == f
assert "dms is not a superuser and cannot create roles or databases" \
  test "$(q "select rolsuper or rolcreaterole or rolcreatedb or rolbypassrls from pg_roles where rolname = 'dms'")" == f
q "alter role dms login password 'dms-test'" >/dev/null
qd() { PGUSER=dms PGPASSWORD=dms-test psql -X -q -v ON_ERROR_STOP=1 -At -c "$1"; }
as_dms()      { if qd "$2" >/dev/null 2>&1; then ok "$1"; else bad "$1"; fi; }
as_dms_refused() { if qd "$2" >/dev/null 2>&1; then bad "$1"; else ok "$1"; fi; }
as_dms "dms inserts a copied supplier" "insert into purchasedesk.suppliers (id, code, name) values (600, 'S600', 'From DMS')"
as_dms "dms updates and deletes it" "update purchasedesk.suppliers set name = 'x' where id = 600; delete from purchasedesk.suppliers where id = 600"
as_dms "dms creates its control tables in awsdms_control" "create table awsdms_control.awsdms_apply_exceptions (id int)"
as_dms "dms copies a heartbeat row; Aurora stamps its arrival" \
  "insert into purchasedesk.replication_heartbeat (id, sent_at) values (1, '2026-01-01 00:00:00.000')"
assert "received_at is Aurora's clock, set as the row lands" \
  test "$(q "select received_at > sent_at and received_at <= now() at time zone 'utc' from purchasedesk.replication_heartbeat where id = 1")" == t
as_dms_refused "dms cannot change the heartbeat table" "alter table purchasedesk.replication_heartbeat add column x int"
as_dms_refused "dms cannot read migrations.applied" "select * from migrations.applied"
as_dms_refused "dms cannot create tables in purchasedesk" "create table purchasedesk.t_dms (id int)"
as_dms_refused "dms cannot change the schema" "alter table purchasedesk.suppliers add column x int"
as_dms_refused "dms cannot set session_replication_role" "set session_replication_role = replica"

echo "== 2c. The functions' users (IAM sign-in only): their tables, nothing more"
as_role()         { if q "set role $2; $3" >/dev/null 2>&1; then ok "$1"; else bad "$1"; fi; }
as_role_refused() { if q "set role $2; $3" >/dev/null 2>&1; then bad "$1"; else ok "$1"; fi; }
for role in suppliers_read orders_read export_read orders_write; do
  assert "$role signs in with IAM only: rds_iam, no password, not privileged" test "$(q "
    select pg_has_role('$role', 'rds_iam', 'member') and rolpassword is null
           and not (rolsuper or rolcreaterole or rolcreatedb or rolbypassrls)
    from pg_authid where rolname = '$role'")" == t
done
as_role         "suppliers_read reads suppliers" suppliers_read "select count(*) from purchasedesk.suppliers"
as_role_refused "suppliers_read cannot read orders" suppliers_read "select count(*) from purchasedesk.purchase_orders"
as_role_refused "suppliers_read cannot change suppliers" suppliers_read "update purchasedesk.suppliers set name = name"
as_role         "orders_read reads orders, their lines and suppliers" orders_read \
  "select count(*) from purchasedesk.purchase_orders o join purchasedesk.purchase_order_lines l on l.purchase_order_id = o.id join purchasedesk.suppliers s on s.id = o.supplier_id"
as_role_refused "orders_read cannot read the audit log" orders_read "select count(*) from purchasedesk.audit_log"
as_role_refused "orders_read cannot change orders" orders_read "update purchasedesk.purchase_orders set notes = notes"
as_role_refused "orders_read cannot insert an order line" orders_read \
  "insert into purchasedesk.purchase_order_lines (purchase_order_id, line_number, sku, description, quantity, unit_price, line_amount) values (1, 1, 'X', 'x', 1, 1, 1)"
as_role         "export_read reads approved orders, their lines and suppliers" export_read \
  "select count(*) from purchasedesk.purchase_orders o join purchasedesk.purchase_order_lines l on l.purchase_order_id = o.id join purchasedesk.suppliers s on s.id = o.supplier_id where o.status = 'Approved'"
as_role_refused "export_read cannot read the audit log" export_read "select count(*) from purchasedesk.audit_log"
as_role_refused "export_read cannot change orders" export_read "update purchasedesk.purchase_orders set notes = notes"
as_role         "orders_write takes an order id, inserts the order, a line and an audit row" orders_write "
  insert into purchasedesk.purchase_orders (id, order_number, supplier_id, total_amount, created_by, row_version)
    select nextval('purchasedesk.purchase_orders_id_seq'), 'PO-W1', 500, 1, 'test', '\\x0000000000000002' returning id;
  insert into purchasedesk.purchase_order_lines (purchase_order_id, line_number, sku, description, quantity, unit_price, line_amount)
    select id, 1, 'X', 'x', 1, 1, 1 from purchasedesk.purchase_orders where order_number = 'PO-W1';
  insert into purchasedesk.audit_log (action, purchase_order_id, actor, detail) values ('OrderCreated', null, 'test', 'x')"
as_role         "orders_write decides an order and sets its row version" orders_write \
  "update purchasedesk.purchase_orders set status = 'Approved', decided_by = 'test', decided_at = now() at time zone 'utc', row_version = '\\x0000000000000003' where order_number = 'PO-W1'"
as_role_refused "orders_write cannot change an order's other columns" orders_write "update purchasedesk.purchase_orders set notes = 'x'"
as_role_refused "orders_write cannot change a total" orders_write "update purchasedesk.purchase_orders set total_amount = 0"
as_role_refused "orders_write cannot change order lines" orders_write "update purchasedesk.purchase_order_lines set quantity = 2"
as_role_refused "orders_write cannot delete an order" orders_write "delete from purchasedesk.purchase_orders where order_number = 'PO-W1'"
as_role_refused "orders_write cannot read the audit log" orders_write "select count(*) from purchasedesk.audit_log"
as_role_refused "orders_write cannot change suppliers" orders_write "update purchasedesk.suppliers set is_active = true"

echo "== 3. The write cutover's sequence reset"
# Rows copied with their legacy ids, as DMS copies them, leave the sequences behind: the next insert would collide.
check   "copied rows keep their ids" "
  insert into purchasedesk.purchase_orders (id, order_number, supplier_id, created_by, row_version)
    values (7000, 'PO-007000', 500, 'copied', '\\x0000000000000004');
  insert into purchasedesk.purchase_order_lines (id, purchase_order_id, line_number, sku, description, quantity, unit_price, line_amount)
    values (9000, 7000, 1, 'X', 'x', 1, 1, 1);
  insert into purchasedesk.audit_log (id, action, purchase_order_id, actor, detail) values (5000, 'OrderCreated', 7000, 'copied', 'x')"
reset="$(psql -X -q -v ON_ERROR_STOP=1 -At -f scripts/sql/reset-sequences.sql)"
assert "the reset sets each identity table's sequence to its highest id" test "$reset" == "audit_log|5000|5000
purchase_order_lines|9000|9000
purchase_orders|7000|7000
suppliers|500|500"
check   "after the reset a new order, line and audit row take new ids" "
  insert into purchasedesk.purchase_orders (order_number, supplier_id, created_by, row_version)
    values ('PO-NEXT', 500, 'new', '\\x0000000000000005');
  insert into purchasedesk.purchase_order_lines (purchase_order_id, line_number, sku, description, quantity, unit_price, line_amount)
    values (7000, 2, 'X', 'x', 1, 1, 1);
  insert into purchasedesk.audit_log (action, purchase_order_id, actor, detail) values ('OrderCreated', 7000, 'new', 'x')"
assert "  ...each one past the copied ids" test "$(q "
  select (select max(id) from purchasedesk.purchase_orders) = 7001
     and (select max(id) from purchasedesk.purchase_order_lines) = 9001
     and (select max(id) from purchasedesk.audit_log) = 5001")" == t
assert "running the reset again changes nothing it should not" \
  grep -qx 'purchase_orders|7001|7001' <<<"$(psql -X -q -v ON_ERROR_STOP=1 -At -f scripts/sql/reset-sequences.sql)"

echo "== 4. The runner's guards"
work="$(mktemp -d)"
cp -R database/migrations "$work/changed"
printf '\n-- edited after it was applied\n' >> "$work/changed/0001_create_schema.sql"
runner_refuses "an applied migration that changed" "changed after it was applied" "$work/changed"

cp -R database/migrations "$work/dollar"
printf 'do $$ begin end $$;\n' > "$work/dollar/9998_dollar.sql"
runner_refuses "dollar quoting" "dollar quoting" "$work/dollar"

cp -R database/migrations "$work/unterminated"
printf 'create table purchasedesk.t_unterminated (id int)\n' > "$work/unterminated/9998_unterminated.sql"
runner_refuses "a statement without a final ;" "could not split" "$work/unterminated"

cp -R database/migrations "$work/failing"
printf 'create table purchasedesk.t_rollback (id int);\ncreate table purchasedesk.t_rollback (id int);\n' \
  > "$work/failing/9999_failing.sql"
runner_refuses "a failing migration stops the run" "rolled back" "$work/failing"
assert "  ...and its first statement was rolled back" \
  test "$(q "select count(*) from information_schema.tables where table_name = 't_rollback'")" == 0
assert "  ...and it is not recorded as applied" \
  test "$(q "select count(*) from migrations.applied where name = '9999_failing.sql'")" == 0

cp -R database/migrations "$work/missing"
rm "$work/missing/0001_create_schema.sql"
printf 'select 1;\n' > "$work/missing/0002_placeholder.sql"
runner_refuses "an applied migration that disappeared" "no longer in" "$work/missing"

echo "RESULT db-test failures=$failures status=$([[ $failures -eq 0 ]] && echo PASS || echo FAIL)"
[[ $failures -eq 0 ]]
