# PurchaseDesk to Serverless: one entry point for the project's commands.

.PHONY: help up down status load db-migrate db-test verify verify-test lag parity coldstart shift rollback cutover cutover-load cutover-test decommission decommission-test migrate migrate-test shift-load export-check dev-db dev-db-down app-test package-app run-suppliers run-orders run-orders-write lint-infra test-edge leftovers cost cost-test ruleset image secrets

TFLINT = tflint --config "$(CURDIR)/infra/.tflint.hcl"

# The local PostgreSQL that make dev-db fills with the legacy seed (a fixed local password; 127.0.0.1 only).
DEV_DB_PORT ?= 55432
DEV_DB = Host=127.0.0.1;Port=$(DEV_DB_PORT);Database=purchasedesk;Username=postgres;Password=purchasedesk-dev
DEV_DB_WRITES = Host=127.0.0.1;Port=$(DEV_DB_PORT);Database=purchasedesk_writes;Username=orders_write;Password=purchasedesk-dev
# DynamoDB Local beside it, holding the idempotency table.
DEV_DYNAMODB_PORT ?= 58000
DEV_DYNAMODB = http://127.0.0.1:$(DEV_DYNAMODB_PORT)

help:  ## list the targets
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-12s %s\n", $$1, $$2}'

up:  ## bring the platform up and prove the legacy app answers through the front door (about 13 minutes)
	scripts/up.sh

down:  ## tear the platform down and prove nothing is left (about 17 minutes)
	scripts/down.sh

status:  ## what is running now, and roughly what it costs
	scripts/status.sh

load:  ## k6 through the front door: PROFILE=baseline (default), step or steady (RATE=, DURATION=); needs make up
	PROFILE="$(PROFILE)" RATE="$(RATE)" DURATION="$(DURATION)" scripts/load-test.sh

db-migrate:  ## apply new schema migrations to Aurora through the Data API (make up runs it; needs make up)
	scripts/db-migrate.sh aurora

db-test:  ## test the schema migrations and their runner against PostgreSQL 17 in Docker (CI runs it too)
	scripts/db-test.sh

verify:  ## compare SQL Server and Aurora: DMS validation, then row counts and checksums per table (make up runs it; needs make up)
	scripts/verify.sh

lag:  ## how long a change in SQL Server takes to reach Aurora: SAMPLES=5 heartbeats, and DMS's own figures (make up runs it; needs make up)
	SAMPLES="$(SAMPLES)" scripts/lag.sh

parity:  ## every read golden request through the front door to legacy and to new, compared (ADR-0009; needs make up)
	scripts/parity.sh

shift:  ## move read traffic at the front door: ROUTE=suppliers-list|suppliers-get|orders-search|orders-get|reads PCT=0-100 (needs make up)
	ROUTE="$(ROUTE)" PCT="$(PCT)" scripts/shift.sh

shift-load:  ## move every read route under k6 load: STEPS="10 50 100" (default) or "50 rollback", RATE=10; failures and latency per side (needs make up)
	STEPS="$(STEPS)" RATE="$(RATE)" scripts/shift-load.sh

export-check:  ## the export function's file against the legacy program's, byte for byte: DAYS="2026-01-14 ..." (default: golden days, an empty day, today); and the schedule (needs make up)
	DAYS="$(DAYS)" scripts/export-check.sh

cutover:  ## the write cutover: freeze writes, drain and verify, stop DMS, reset sequences, writes to new, one test order; reads must be at 100 first; ABORT=1 undoes it just before the switch (needs make up)
	ABORT="$(ABORT)" scripts/cutover.sh

cutover-load:  ## make cutover under k6 load (RATE=10): failed requests, the freeze as k6 saw it, and every acknowledged order counted in Aurora; ABORT=1 rehearses an abort and counts on SQL Server (needs make up, reads at 100)
	ABORT="$(ABORT)" RATE="$(RATE)" scripts/cutover-load.sh

rollback:  ## every route back to legacy and the write freeze cleared, timed at the edge; also undoes a write cutover stopped before the switch (refuses after it)
	scripts/rollback.sh

coldstart:  ## cold starts of the new functions: BURST=5 concurrent requests each, Lambda's init or restore time (needs make up)
	BURST="$(BURST)" scripts/coldstart.sh

decommission:  ## remove the legacy server, DMS and the front door's legacy origin once make cutover is done; the plan is checked first, then everything must answer from new (needs make up)
	scripts/decommission.sh

migrate:  ## the whole migration under k6 load (RATE=10): parity, export check, reads to new, the write cutover, then decommission; reruns start where the last stopped (needs a fresh make up; about 45 minutes)
	RATE="$(RATE)" scripts/migrate.sh

decommission-test:  ## test make decommission's refusals, plan check and checks against fake AWS commands, in seconds (CI runs it too)
	scripts/decommission-test.sh

migrate-test:  ## test make migrate's order, reruns and refusals against fake stages and AWS commands, in seconds (CI runs it too)
	scripts/migrate-test.sh

cutover-test:  ## test make cutover's steps, refusals and undo against fake AWS commands, and make cutover-load's analysis, in seconds (CI runs it too)
	scripts/cutover-test.sh

verify-test:  ## test make verify's checksums against SQL Server 2019 and PostgreSQL 17 in Docker (CI runs it too)
	scripts/verify-test.sh

dev-db:  ## PostgreSQL 17 in Docker with exactly the legacy seed (copied from SQL Server 2019, checked by checksums), and DynamoDB Local; left running
	DEV_DB_PORT="$(DEV_DB_PORT)" DEV_DYNAMODB_PORT="$(DEV_DYNAMODB_PORT)" scripts/dev-db.sh

dev-db-down:  ## remove the make dev-db containers
	scripts/dev-db.sh --down

app-test:  ## build the new functions and run their unit and integration tests against make dev-db (CI runs it too)
	DEV_DB_PORT="$(DEV_DB_PORT)" DEV_DYNAMODB_PORT="$(DEV_DYNAMODB_PORT)" scripts/dev-db.sh
	cd src && PURCHASEDESK_TEST_DB="$(DEV_DB)" PURCHASEDESK_TEST_DYNAMODB="$(DEV_DYNAMODB)" \
	  dotnet test --solution PurchaseDesk.slnx

package-app:  ## package the functions for Lambda (zips and manifest in artifacts/app-release), as CI does on merge
	scripts/package-app.sh

run-suppliers:  ## the suppliers-read function on http://127.0.0.1:5101, against make dev-db
	cd src && ConnectionStrings__PurchaseDesk="$(DEV_DB)" dotnet run --project PurchaseDesk.SuppliersRead --urls http://127.0.0.1:5101

run-orders:  ## the orders-read function on http://127.0.0.1:5102, against make dev-db
	cd src && ConnectionStrings__PurchaseDesk="$(DEV_DB)" dotnet run --project PurchaseDesk.OrdersRead --urls http://127.0.0.1:5102

run-orders-write:  ## the orders-write function on http://127.0.0.1:5103, against make dev-db's purchasedesk_writes and DynamoDB Local
	cd src && ConnectionStrings__PurchaseDesk="$(DEV_DB_WRITES)" Orders__ApprovalLimit=25000.00 \
	  Idempotency__TableName=purchasedesk-idempotency Idempotency__ServiceUrl="$(DEV_DYNAMODB)" \
	  dotnet run --project PurchaseDesk.OrdersWrite --urls http://127.0.0.1:5103

lint-infra:  ## terraform fmt, tflint, Checkov and packer validate over infra/ (the same checks CI runs)
	terraform fmt -check -recursive infra
	$(TFLINT) --init
	cd infra && $(TFLINT) --recursive
	checkov --directory infra --framework terraform --compact --quiet
	packer fmt -check -recursive infra/image
	packer init infra/image
	packer validate -syntax-only infra/image

test-edge:  ## unit tests for the front door's router function (Node, in Docker; CI runs them too)
	docker run --rm -v "$(CURDIR):/repo:ro" -w /repo node:22-alpine node --test infra/modules/edge/tests/router.test.mjs

leftovers:  ## list anything this project left running in AWS (uses the current AWS credentials)
	scripts/leftovers.sh

cost:  ## AWS spend before credits, from Cost Explorer: this month by service, or FROM=YYYY-MM-DD TO=YYYY-MM-DD by usage type, labelled legacy, serverless, migration, persistent or other ($0.01 a run; uses the current AWS credentials)
	FROM="$(FROM)" TO="$(TO)" scripts/cost.sh

cost-test:  ## test make cost against fake Cost Explorer answers, in seconds (CI runs it too)
	scripts/cost-test.sh

image:  ## build the legacy server's Windows image with Packer and keep only the newest (about an hour; uses the current AWS credentials)
	scripts/build-image.sh

secrets:  ## create the application secrets in Parameter Store if missing; never changes or prints existing ones (uses the current AWS credentials)
	scripts/secrets.sh

ruleset:  ## apply .github/rulesets/main.json to the GitHub repository (branch protection as code)
	scripts/apply-ruleset.sh
