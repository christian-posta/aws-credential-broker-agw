#!/usr/bin/env bash
# Generates a new search API key (or rotates the current one) and puts it in both places
# that hold it:
#   - the Credential Broker provider agwcb-search-apikey (what the gateway fetches)
#   - Secrets Manager agwcb/mock-saas/search-api-key (what the mock SaaS validates against;
#     the ECS task reads it as an environment variable)
# It also writes local/mock-saas/search-api-key for the local docker compose setup.
# The key never appears in argv or in a config file that agentgateway logs.
set -euo pipefail
. "$(dirname "$0")/env.sh"
: "${SEARCH_PROVIDER_ID:?run aws/30-broker.sh first}"
KEY_FILE=${DEMO_DIR}/local/mock-saas/search-api-key
SECRET_NAME=${PREFIX}/mock-saas/search-api-key
tmp=$(mktemp -d "${DEMO_DIR}/aws/.tmp.XXXXXX"); trap 'rm -rf "$tmp"' EXIT
umask 077

mkdir -p "$(dirname "$KEY_FILE")"
echo "srch_$(openssl rand -hex 16)" >"$KEY_FILE"

python3 -I -c 'import json,sys; print(json.dumps({"credentialProviderPoolIdentifier":sys.argv[1],
	"credentialProviderIdentifier":sys.argv[2],
	"providerConfigurationInput":{"apiKeyConfiguration":{"apiKeySecretInput":{"apiKey":sys.stdin.read().strip()}}}}))' \
	"$POOL_ID" "$SEARCH_PROVIDER_ID" <"$KEY_FILE" >"$tmp/update.json"
aws credentialbroker-control update-credential-provider --cli-input-json "file://$tmp/update.json" >/dev/null
aws credentialbroker-control wait credential-provider-ready --credential-provider-pool-identifier "$POOL_ID" \
	--credential-provider-identifier "$SEARCH_PROVIDER_ID"
echo "updated Credential Broker provider ${PREFIX}-search-apikey"

tr -d '\n' <"$KEY_FILE" >"$tmp/key"
if arn=$(aws secretsmanager describe-secret --secret-id "$SECRET_NAME" --query ARN --output text 2>/dev/null); then
	aws secretsmanager put-secret-value --secret-id "$SECRET_NAME" --secret-string "file://$tmp/key" >/dev/null
else
	arn=$(aws secretsmanager create-secret --name "$SECRET_NAME" --secret-string "file://$tmp/key" \
		--description "agwcb demo: API key the mock search SaaS accepts" \
		--tags "Key=${PROJECT_TAG_KEY},Value=${PROJECT_TAG_VALUE}" --query ARN --output text)
fi
save_state SEARCH_KEY_SECRET_ARN "$arn"
echo "stored in Secrets Manager: $SECRET_NAME"
echo "Restart the mock SaaS to pick up the new key (local/up.sh, ecs/20-deploy.sh)."
