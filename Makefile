# PurchaseDesk to Serverless: one entry point for the project's commands.
# Later phases add up, down, status, migrate and the rest.

.PHONY: help up down status load db-migrate db-test verify verify-test lag lint-infra test-edge leftovers ruleset image secrets

TFLINT = tflint --config "$(CURDIR)/infra/.tflint.hcl"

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

verify-test:  ## test make verify's checksums against SQL Server 2019 and PostgreSQL 17 in Docker (CI runs it too)
	scripts/verify-test.sh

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

image:  ## build the legacy server's Windows image with Packer and keep only the newest (about an hour; uses the current AWS credentials)
	scripts/build-image.sh

secrets:  ## create the application secrets in Parameter Store if missing; never changes or prints existing ones (uses the current AWS credentials)
	scripts/secrets.sh

ruleset:  ## apply .github/rulesets/main.json to the GitHub repository (branch protection as code)
	scripts/apply-ruleset.sh
