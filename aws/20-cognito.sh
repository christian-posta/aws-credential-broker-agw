#!/usr/bin/env bash
# Cognito user pool as the OAuth authorization server for the mock "orders" API.
# One confidential app client with client_credentials and scope orders/read.
# Credential Broker holds this client's secret; nobody else needs it.
set -euo pipefail
. "$(dirname "$0")/env.sh"

if [ -z "${COGNITO_POOL_ID:-}" ]; then
	id=$(aws cognito-idp create-user-pool --pool-name "${PREFIX}-orders" \
		--user-pool-tags "${PROJECT_TAG_KEY}=${PROJECT_TAG_VALUE}" \
		--query UserPool.Id --output text)
	save_state COGNITO_POOL_ID "$id"
	echo "created user pool: $id"
fi

if [ -z "${COGNITO_DOMAIN:-}" ]; then
	domain="${PREFIX}-orders-$(echo "$ACCOUNT_ID" | tail -c 7)"
	aws cognito-idp create-user-pool-domain --user-pool-id "$COGNITO_POOL_ID" --domain "$domain" >/dev/null
	save_state COGNITO_DOMAIN "$domain"
	echo "created domain: $domain"
fi

if ! aws cognito-idp describe-resource-server --user-pool-id "$COGNITO_POOL_ID" --identifier orders >/dev/null 2>&1; then
	aws cognito-idp create-resource-server --user-pool-id "$COGNITO_POOL_ID" \
		--identifier orders --name orders \
		--scopes ScopeName=read,ScopeDescription="Read orders" >/dev/null
	echo "created resource server: orders"
fi

if [ -z "${COGNITO_CLIENT_ID:-}" ]; then
	cid=$(aws cognito-idp create-user-pool-client --user-pool-id "$COGNITO_POOL_ID" \
		--client-name "${PREFIX}-broker-orders" --generate-secret \
		--allowed-o-auth-flows client_credentials --allowed-o-auth-flows-user-pool-client \
		--allowed-o-auth-scopes orders/read --access-token-validity 60 \
		--token-validity-units AccessToken=minutes \
		--query UserPoolClient.ClientId --output text)
	save_state COGNITO_CLIENT_ID "$cid"
	echo "created app client: $cid"
fi

save_state COGNITO_ISSUER "https://cognito-idp.${AWS_REGION}.amazonaws.com/${COGNITO_POOL_ID}"
echo "Cognito done."
