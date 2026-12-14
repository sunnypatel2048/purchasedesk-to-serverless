#!/usr/bin/env bash
# A local PostgreSQL 17 holding exactly the legacy seed data, for running and testing the new functions.
#
#   make dev-db         (re)creates it, then leaves it running on 127.0.0.1:55432 (DEV_DB_PORT to change)
#   make dev-db-down    removes it
#
# The rows come from the legacy scripts themselves, not from a port of the seed generator, so they are the rows the
# golden files were recorded from: SQL Server 2019 in Docker loads legacy/database (schema and seed), each table is
# exported row by row with FOR JSON (NULLs included, rowversion as hex), and PostgreSQL loads it after our migrations, as DMS
# would. scripts/verify.sh's checksums then prove the two databases hold the same rows. The SQL Server container is
# removed at the end. The PostgreSQL password is a fixed local one: the port listens on 127.0.0.1 only. The read
# functions' users get the same local password, so the tests run each function as its own user, as on AWS (where
# they have no password and sign in with IAM).
#
# It also starts DynamoDB Local on 127.0.0.1:58000 (DEV_DYNAMODB_PORT to change) holding an empty idempotency table,
# for order creation's idempotency keys. It keeps nothing on disk and accepts any credentials.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERIFY="$ROOT/scripts/verify.sh"
POSTGRES=purchasedesk-dev-postgres
DYNAMODB=purchasedesk-dev-dynamodb
PORT="${DEV_DB_PORT:-55432}"
DYNAMODB_PORT="${DEV_DYNAMODB_PORT:-58000}"
IDEMPOTENCY_TABLE=purchasedesk-idempotency
PASSWORD=purchasedesk-dev

if [[ "${1:-}" == "--down" ]]; then
  docker rm -f "$POSTGRES" "$DYNAMODB" >/dev/null 2>&1 || true
  echo "Removed $POSTGRES and $DYNAMODB"
  exit 0
fi

work="$(mktemp -d)"
chmod 755 "$work"
sqlserver="purchasedesk-dev-sqlserver-$$"
cleanup() { docker rm -f "$sqlserver" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT

echo "Starting SQL Server 2019 CU32 (for the legacy seed), PostgreSQL 17 and DynamoDB Local in Docker"
docker rm -f "$POSTGRES" "$DYNAMODB" >/dev/null 2>&1 || true
docker run -d --name "$sqlserver" --platform linux/amd64 -e ACCEPT_EULA=Y -e MSSQL_PID=Developer \
  -e MSSQL_SA_PASSWORD="Pd1-$(openssl rand -hex 16)" -v "$ROOT:/repo:ro" -v "$work:/work:ro" \
  mcr.microsoft.com/mssql/server:2019-CU32-GDR8-ubuntu-20.04 >/dev/null
docker run -d --name "$POSTGRES" -e POSTGRES_PASSWORD="$PASSWORD" -e POSTGRES_DB=purchasedesk \
  -p "127.0.0.1:$PORT:5432" -v "$ROOT:/repo:ro" -v "$work:/work:ro" postgres:17 >/dev/null
# -sharedDb: one database whatever the region and access key the caller signs with.
docker run -d --name "$DYNAMODB" -p "127.0.0.1:$DYNAMODB_PORT:8000" amazon/dynamodb-local:3.3.2 \
  -jar DynamoDBLocal.jar -inMemory -sharedDb >/dev/null

ss() { # sqlcmd in the SQL Server container; the sa password stays in the container's environment
  docker exec "$sqlserver" bash -c \
    '/opt/mssql-tools18/bin/sqlcmd -S localhost -U sa -P "$MSSQL_SA_PASSWORD" -C -b "$@"' sqlcmd "$@"
}
pg() { docker exec -e PGHOST=localhost -e PGUSER=postgres -e PGPASSWORD="$PASSWORD" -e PGDATABASE=purchasedesk \
  "$POSTGRES" psql -X -q -v ON_ERROR_STOP=1 "$@"; }

for _ in $(seq 60); do pg -c 'select 1' >/dev/null 2>&1 && break; sleep 2; done
for _ in $(seq 90); do ss -Q 'SELECT 1' >/dev/null 2>&1 && break; sleep 2; done
ss -Q 'SELECT 1' >/dev/null || { echo "SQL Server did not start"; docker logs "$sqlserver" | tail -20; exit 1; }

echo "Loading the legacy schema and seed into SQL Server, and the migrations into PostgreSQL"
for script in 00-create-database.sql 01-schema.sql 02-seed.sql; do
  ss -i "/repo/legacy/database/$script" >/dev/null
done
pg -c "create role rds_iam" >/dev/null # predefined on RDS only (migration 0004)
for migration in "$ROOT"/database/migrations/*.sql; do
  pg -f "/repo/database/migrations/${migration##*/}" >/dev/null
done
for role in suppliers_read orders_read export_read orders_write; do
  pg -c "alter role $role password '$PASSWORD'" >/dev/null
done

# One FOR JSON query per table, from verify.sh's column spec (so a new column cannot be missed): each column under
# its PostgreSQL name; a rowversion as '\x' and its hex, which is how PostgreSQL reads bytea text.
echo "Copying the rows: SQL Server -> JSON -> PostgreSQL"
while read -r table legacy columns; do
  select=""
  for column in $columns; do
    IFS=: read -r name target kind <<<"$column"
    if [[ "$kind" == bytes ]]; then
      expression="'\\x' + CONVERT(varchar(16), CONVERT(binary(8), $name), 2)"
    else
      expression="$name"
    fi
    select+="${select:+, }$expression AS $target"
  done
  # One JSON object per row, one row per line: sqlcmd pads long output with spaces and cuts it into pieces, but a
  # row's JSON is short and ends at its '}', so the padding after it can go and no value is ever split. Joined with
  # commas, the lines are one JSON array.
  ss -d PurchaseDesk -f 65001 -h -1 -y 8000 \
    -Q "SET NOCOUNT ON; SELECT (SELECT $select FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES)
        FROM dbo.$legacy ORDER BY Id" \
    | tr -d '\r' | grep '^{' | sed 's/ *$//' | { printf '['; paste -sd, -; printf ']'; } > "$work/$table.json"
  pg -c "insert into purchasedesk.$table select * from json_populate_recordset(null::purchasedesk.$table,
           pg_read_file('/work/$table.json')::json)"
  # Identity values were copied, so the sequence moves past them (as make cutover will do on Aurora).
  pg -At -c "select setval(pg_get_serial_sequence('purchasedesk.$table', 'id'),
               greatest((select max(id) from purchasedesk.$table), 1))" >/dev/null
  printf '    %-22s %s rows\n' "$table" "$(pg -At -c "select count(*) from purchasedesk.$table")"
done < <("$VERIFY" --spec)

echo "Checking the copy with make verify's checksums"
"$VERIFY" --sql sqlserver > "$work/verify-sqlserver.sql"
ss -d PurchaseDesk -f 65001 -h -1 -W -s '|' -i /work/verify-sqlserver.sql | tr -d '\r' | grep '|' | tr '|' '\t' \
  > "$work/sqlserver.out"
"$VERIFY" --sql postgres > "$work/verify-postgres.sql"
pg -At -F $'\t' -f /work/verify-postgres.sql > "$work/postgres.out"
"$VERIFY" --compare "$work/sqlserver.out" "$work/postgres.out" | sed 's/^/    /'

# The write tests get their own copy, so the orders they create never change what the read tests count.
pg -d postgres -c "create database purchasedesk_writes template purchasedesk" >/dev/null
# And an untouched one that nothing connects to: write parity copies it before each replay of the golden scenario,
# which needs the seed exactly as recorded (the first new order is 2001).
pg -d postgres -c "create database purchasedesk_seed template purchasedesk" >/dev/null
pg -d postgres -c "alter database purchasedesk_seed allow_connections false" >/dev/null

# The idempotency table, keyed as on AWS (infra/modules/serverless): Powertools' default attribute names.
dynamodb() { AWS_ACCESS_KEY_ID=local AWS_SECRET_ACCESS_KEY=local AWS_REGION=us-east-1 AWS_PAGER="" \
  aws dynamodb --endpoint-url "http://127.0.0.1:$DYNAMODB_PORT" "$@"; }
for _ in $(seq 30); do dynamodb list-tables >/dev/null 2>&1 && break; sleep 1; done
dynamodb create-table --table-name "$IDEMPOTENCY_TABLE" --billing-mode PAY_PER_REQUEST \
  --attribute-definitions AttributeName=id,AttributeType=S --key-schema AttributeName=id,KeyType=HASH >/dev/null
echo "    DynamoDB Local: table $IDEMPOTENCY_TABLE"

cat <<EOF

PostgreSQL is running in the container $POSTGRES. Connection string for the functions and the tests:
  Host=127.0.0.1;Port=$PORT;Database=purchasedesk;Username=postgres;Password=$PASSWORD
The functions' own users (as on AWS, but with this local password): suppliers_read, orders_read, export_read and orders_write.
The write tests use a copy of the seed, the database purchasedesk_writes; write parity copies purchasedesk_seed.
DynamoDB Local runs in the container $DYNAMODB on http://127.0.0.1:$DYNAMODB_PORT, with the table $IDEMPOTENCY_TABLE.
Remove it with: make dev-db-down
EOF
