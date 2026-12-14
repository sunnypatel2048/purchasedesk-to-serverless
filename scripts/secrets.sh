#!/usr/bin/env bash
# Creates the project's application secrets in Parameter Store, once (ADR-0007: never managed by Terraform, which
# would copy them into state).
#
#   scripts/secrets.sh        (or: make secrets; uses the current AWS credentials)
#
# Existing secrets are never changed or printed. Each is a SecureString under /purchasedesk/secrets/, tagged
# Layer=secrets so the leftovers check knows it is meant to persist between sessions.
#
#   /purchasedesk/secrets/legacy-api-key          the legacy API's shared X-Api-Key; written into Web.config at boot
#   /purchasedesk/secrets/dms-sqlserver-password  the password of the dms SQL login AWS DMS reads SQL Server with;
#                                                 set on the login at boot (Phase 5.2)
#   /purchasedesk/secrets/dms-aurora-password     the password of the dms PostgreSQL role AWS DMS writes Aurora with;
#                                                 set on the role by scripts/dms.sh (Phase 5.3)
#   /purchasedesk/secrets/override-token          the front door's override token (x-override-token), which lets
#                                                 make parity force a side; put in the KeyValueStore by make up
#
# Values are 32 random bytes in URL-safe base64: no quotes, and none of the characters AWS DMS refuses in endpoint
# passwords (; . : + { } * & , % \).
#
# It also creates the new API's Cognito app client (ADR-0015), once, after the bootstrap layer has made the user
# pool, allowed the scopes purchasedesk/read and purchasedesk/write; a client made earlier gets the scopes it lacks. Cognito generates and keeps the client's secret; it is never printed or stored here. Only the client ID,
# which is not secret, goes to /purchasedesk/config/api-client-id, where the platform layer reads it for the API's
# JWT authorizer. Scripts that need a token read the secret from Cognito at that moment.
set -euo pipefail

REGION="${AWS_REGION:-us-east-1}"
export AWS_PAGER=""

tmp="$(mktemp)"
chmod 600 "$tmp"
trap 'rm -f "$tmp"' EXIT

create() { # create <name> <description>: a random value, created only if the parameter does not exist yet
  local name="$1" description="$2" existing
  existing="$(aws ssm describe-parameters --region "$REGION" \
    --parameter-filters "Key=Name,Option=Equals,Values=$name" --query 'length(Parameters)' --output text)"
  if [[ "$existing" != "0" ]]; then
    echo "RESULT secret $name status=exists (unchanged)"
    return
  fi
  # 32 random bytes, URL-safe base64. Passed through a private temporary file, never on a command line.
  openssl rand -base64 32 | tr '+/' '-_' | tr -d '=\n' > "$tmp"
  aws ssm put-parameter --region "$REGION" --name "$name" --description "$description" \
    --type SecureString --value "file://$tmp" \
    --tags Key=Project,Value=purchasedesk Key=Layer,Value=secrets Key=ManagedBy,Value=make-secrets > /dev/null
  : > "$tmp"
  echo "RESULT secret $name status=created"
}

create /purchasedesk/secrets/legacy-api-key "Legacy API shared key (X-Api-Key), written into Web.config at boot"
create /purchasedesk/secrets/dms-sqlserver-password "Password of the dms SQL login (AWS DMS source), set on the login at boot"
create /purchasedesk/secrets/dms-aurora-password "Password of the dms PostgreSQL role (AWS DMS target), set by scripts/dms.sh"
create /purchasedesk/secrets/override-token "Front door override token (x-override-token) for make parity; put in the KeyValueStore by make up"

# ---------------------------------------------------------------- the new API's client (Cognito client credentials)
client_parameter=/purchasedesk/config/api-client-id
scopes=(purchasedesk/read purchasedesk/write)
pool="$(aws ssm get-parameter --region "$REGION" --name /purchasedesk/config/user-pool-id \
  --query Parameter.Value --output text 2>/dev/null)" \
  || { echo "No /purchasedesk/config/user-pool-id: apply the bootstrap layer first (infra/bootstrap/README.md)" >&2; exit 1; }
# Every setting the client has. update-user-pool-client resets any setting it is not given, so an update passes them
# all, exactly as a create does.
settings=(--client-name purchasedesk-api-client
  --allowed-o-auth-flows-user-pool-client --allowed-o-auth-flows client_credentials
  --allowed-o-auth-scopes "${scopes[@]}"
  --access-token-validity 60 --token-validity-units AccessToken=minutes
  --prevent-user-existence-errors ENABLED)
if [[ "$(aws ssm describe-parameters --region "$REGION" \
      --parameter-filters "Key=Name,Option=Equals,Values=$client_parameter" --query 'length(Parameters)' --output text)" != "0" ]]; then
  client_id="$(aws ssm get-parameter --region "$REGION" --name "$client_parameter" --query Parameter.Value --output text)"
  # A client made before the write scope existed: give it the scopes it lacks. Its ID and secret stay as they are.
  current="$(aws cognito-idp describe-user-pool-client --region "$REGION" --user-pool-id "$pool" --client-id "$client_id" \
    --query 'UserPoolClient.AllowedOAuthScopes' --output text | tr '\t' '\n' | sort | tr '\n' ' ')"
  wanted="$(printf '%s\n' "${scopes[@]}" | sort | tr '\n' ' ')"
  if [[ "$current" == "$wanted" ]]; then
    echo "RESULT client $client_parameter status=exists (unchanged)"
  else
    aws cognito-idp update-user-pool-client --region "$REGION" --user-pool-id "$pool" --client-id "$client_id" \
      "${settings[@]}" --query UserPoolClient.ClientId --output text > /dev/null
    echo "RESULT client $client_parameter status=updated scopes=${scopes[*]}"
  fi
else
  # Only the ID is taken from the answer; the response's secret is never printed or kept.
  client_id="$(aws cognito-idp create-user-pool-client --region "$REGION" --user-pool-id "$pool" \
    --generate-secret "${settings[@]}" --query UserPoolClient.ClientId --output text)"
  aws ssm put-parameter --region "$REGION" --name "$client_parameter" --type String --value "$client_id" \
    --description "Cognito app client of the new API's callers (client credentials); not secret, the secret stays in Cognito" \
    --tags Key=Project,Value=purchasedesk Key=Layer,Value=secrets Key=ManagedBy,Value=make-secrets > /dev/null
  echo "RESULT client $client_parameter status=created"
fi
