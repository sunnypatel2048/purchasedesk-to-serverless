#!/usr/bin/env bash
# Tear the platform down to zero hourly cost, then prove nothing is left (scripts/leftovers.sh).
#
#   make down      (uses the current AWS credentials; about 23 minutes)
#
# Everything in the platform is in Terraform, and one destroy removes it in dependency order: the distribution, then
# the VPC origin, then the server, then the network (measured in Phase 4.3). Later phases add steps before the
# destroy for what AWS creates on its own and Terraform cannot see, such as the network interfaces of Lambda
# functions in the VPC and of the DMS replication instance.
#
# Safe to rerun after a partial failure: the destroy picks up where it stopped.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
log_to down

aws sts get-caller-identity >/dev/null 2>&1 \
  || fail "No AWS credentials. Run: aws sso login --profile <profile>, with AWS_PROFILE set."

tf_init
if [[ -n "$(tf_output dms_task_arn)" ]]; then
  step "Replication: stop the DMS task"
  "$ROOT/scripts/dms.sh" stop
fi

step "Terraform: destroy the platform (about 22 minutes: Lambda releases the functions' network interfaces last)"
# After make decommission the destroy uses the same switches, so its plan matches the state.
vars=()
if legacy_retired; then
  vars=("${TF_DECOMMISSIONED[@]}")
  note "decommissioned: destroying with legacy_enabled and replication_enabled false"
fi
if [[ -z "$("${TF_PLATFORM[@]}" state list 2>/dev/null)" ]]; then
  note "the platform state is empty: nothing to destroy"
else
  "${TF_PLATFORM[@]}" destroy -auto-approve -input=false ${vars[@]+"${vars[@]}"}
fi
tf_done=$(elapsed)

step "Checking for leftovers (retried for up to 10 minutes: deletions can take a while to finish)"
deadline=$(( $(date +%s) + 600 ))
until "$ROOT/scripts/leftovers.sh" >/dev/null 2>&1; do
  if (( $(date +%s) >= deadline )); then
    "$ROOT/scripts/leftovers.sh" || true
    fail "make down finished in $(elapsed), but the leftovers above are still there."
  fi
  note "something is still being deleted; checking again in 30 s"
  sleep 30
done
"$ROOT/scripts/leftovers.sh"

printf '\n================ make down: done in %s (destroy finished at %s), nothing left ================\n' \
  "$(elapsed)" "$tf_done"
