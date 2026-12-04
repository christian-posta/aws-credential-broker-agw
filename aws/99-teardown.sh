#!/usr/bin/env bash
# Removes everything the demo created: local containers, Credential Broker providers and pool,
# the Cognito user pool, and the agwcb-* IAM roles. Asks before deleting.
set -uo pipefail
. "$(dirname "$0")/env.sh"

echo "This deletes in ${AWS_REGION} / account ${ACCOUNT_ID}:"
echo "  Credential Broker pool ${POOL_ID:-<none>} and its providers"
echo "  Cognito user pool ${COGNITO_POOL_ID:-<none>} (domain ${COGNITO_DOMAIN:-<none>})"
echo "  the ECS deployment (cluster ${PREFIX}), if present, and secret ${PREFIX}/mock-saas/search-api-key"
echo "  IAM roles:$(for a in $AGENTS; do printf '%s-%s ' "$PREFIX" "$a"; done)${GATEWAY_ROLE} ${BROKER_ACCESS_ROLE}"
read -r -p "Type 'delete' to continue: " ok
[ "$ok" = delete ] || { echo "aborted"; exit 1; }

docker compose -f "$DEMO_DIR/local/docker-compose.yaml" down 2>/dev/null
[ -n "${ECS_VPC_ID:-}" ] && AGWCB_CONFIRMED=1 "$DEMO_DIR/ecs/99-teardown.sh"

if [ -n "${SEARCH_KEY_SECRET_ARN:-}" ]; then
	aws secretsmanager delete-secret --secret-id "$SEARCH_KEY_SECRET_ARN" --force-delete-without-recovery >/dev/null &&
		echo "deleted secret ${PREFIX}/mock-saas/search-api-key"
fi

CB="aws credentialbroker-control"
if [ -n "${POOL_ID:-}" ]; then
	for id in ${ORDERS_PROVIDER_ID:-} ${SEARCH_PROVIDER_ID:-}; do
		$CB delete-credential-provider --credential-provider-pool-identifier "$POOL_ID" --credential-provider-identifier "$id" >/dev/null &&
			$CB wait credential-provider-deleted --credential-provider-pool-identifier "$POOL_ID" --credential-provider-identifier "$id" 2>/dev/null
		echo "deleted provider $id"
	done
	$CB delete-credential-provider-pool --credential-provider-pool-identifier "$POOL_ID" >/dev/null &&
		$CB wait credential-provider-pool-deleted --credential-provider-pool-identifier "$POOL_ID" 2>/dev/null
	echo "deleted pool $POOL_ID"
fi

if [ -n "${COGNITO_POOL_ID:-}" ]; then
	[ -n "${COGNITO_DOMAIN:-}" ] && aws cognito-idp delete-user-pool-domain --user-pool-id "$COGNITO_POOL_ID" --domain "$COGNITO_DOMAIN"
	aws cognito-idp delete-user-pool --user-pool-id "$COGNITO_POOL_ID" && echo "deleted user pool $COGNITO_POOL_ID"
fi

for role in $(for a in $AGENTS; do echo "${PREFIX}-${a}"; done) "$GATEWAY_ROLE" "$BROKER_ACCESS_ROLE"; do
	for p in $(aws iam list-role-policies --role-name "$role" --query PolicyNames --output text 2>/dev/null); do
		aws iam delete-role-policy --role-name "$role" --policy-name "$p"
	done
	aws iam delete-role --role-name "$role" 2>/dev/null && echo "deleted role $role"
done

rm -f "$STATE_FILE" "$DEMO_DIR/local/mock-saas/search-api-key"
rm -rf "$DEMO_DIR/local/generated"
echo "Teardown done."
