#!/usr/bin/env bash
# Credential Broker pool and two providers, each tagged with the one agent allowed to use it:
#
#   agwcb-orders-oauth   OAuth CLIENT_CREDENTIALS against Cognito   agent=agwcb-billing-agent
#   agwcb-search-apikey  static API key for the mock "search" API   agent=agwcb-research-agent
set -euo pipefail
. "$(dirname "$0")/env.sh"
CB="aws credentialbroker-control"

if [ -z "${POOL_ID:-}" ]; then
	out=$($CB create-credential-provider-pool --name "${PREFIX}-pool" \
		--encryption-configuration '{"serviceManaged":{}}' \
		--tags "${PROJECT_TAG_KEY}=${PROJECT_TAG_VALUE}" \
		--query '[credentialProviderPoolId,credentialProviderPoolArn]' --output text)
	save_state POOL_ID "$(echo "$out" | cut -f1)"
	save_state POOL_ARN "$(echo "$out" | cut -f2)"
	echo "created pool: $POOL_ID"
fi
$CB wait credential-provider-pool-ready --credential-provider-pool-identifier "$POOL_ID"

create_provider() { # create_provider STATE_PREFIX NAME AGENT_TAG CONFIG_JSON
	local var_arn="${1}_PROVIDER_ARN" var_id="${1}_PROVIDER_ID"
	if [ -n "${!var_arn:-}" ]; then return; fi
	local input
	input=$(python3 -I -c 'import json,sys; print(json.dumps({"credentialProviderPoolIdentifier":sys.argv[1],"name":sys.argv[2],
		"providerConfigurationInput":json.loads(sys.argv[4]),
		"tags":{"agent":sys.argv[3],sys.argv[5]:sys.argv[6]}}))' \
		"$POOL_ID" "$2" "$3" "$4" "$PROJECT_TAG_KEY" "$PROJECT_TAG_VALUE")
	local out
	out=$($CB create-credential-provider --cli-input-json "$input" \
		--query '[credentialProviderId,credentialProviderArn,status]' --output text)
	save_state "$var_id" "$(echo "$out" | cut -f1)"
	save_state "$var_arn" "$(echo "$out" | cut -f2)"
	echo "created provider $2: $(echo "$out" | cut -f1) ($(echo "$out" | cut -f3))"
	$CB wait credential-provider-ready --credential-provider-pool-identifier "$POOL_ID" \
		--credential-provider-identifier "${!var_id}"
}

# --- OAuth client credentials (Cognito) -> billing-agent --------------------
if [ -z "${ORDERS_PROVIDER_ARN:-}" ]; then
	secret=$(aws cognito-idp describe-user-pool-client --user-pool-id "$COGNITO_POOL_ID" \
		--client-id "$COGNITO_CLIENT_ID" --query UserPoolClient.ClientSecret --output text)
	cfg=$(python3 -I -c 'import json,sys; print(json.dumps({"oauthConfiguration":{
		"allowedGrantTypes":["CLIENT_CREDENTIALS"],
		"vendorConfigurationInput":{"cognitoConfiguration":{
			"userPoolId":sys.argv[1],"cognitoRegion":sys.argv[2],
			"clientAuthenticationConfiguration":{"clientId":sys.argv[3],
				"clientAuthenticationMethod":"CLIENT_SECRET_BASIC",
				"clientSecret":{"clientSecret":sys.stdin.read().strip()}}}}}}))' \
		"$COGNITO_POOL_ID" "$AWS_REGION" "$COGNITO_CLIENT_ID" <<<"$secret")
	unset secret
	create_provider ORDERS "${PREFIX}-orders-oauth" "${PREFIX}-billing-agent" "$cfg"
fi

# --- static API key -> research-agent ----------------------------------------
# The mock "search" SaaS needs to know the key to validate it. In real life the
# SaaS issued it; here we generate it and hand it to both the broker and the mock.
KEY_FILE=${DEMO_DIR}/local/mock-saas/search-api-key
if [ -z "${SEARCH_PROVIDER_ARN:-}" ]; then
	mkdir -p "$(dirname "$KEY_FILE")"
	[ -f "$KEY_FILE" ] || (umask 077; echo "srch_$(openssl rand -hex 16)" >"$KEY_FILE")
	cfg=$(python3 -I -c 'import json,sys; print(json.dumps({"apiKeyConfiguration":{
		"apiKeySecretInput":{"apiKey":sys.stdin.read().strip()}}}))' <"$KEY_FILE")
	create_provider SEARCH "${PREFIX}-search-apikey" "${PREFIX}-research-agent" "$cfg"
fi

echo "Broker done."
grep -E "POOL|PROVIDER" "$STATE_FILE"
