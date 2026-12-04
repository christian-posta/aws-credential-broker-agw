#!/usr/bin/env bash
# Starts the local spike. agentgateway runs as the agwcb-gateway role (assumed here, max 1h).
set -euo pipefail
. "$(dirname "$0")/../aws/env.sh"
"$DEMO_DIR/local/render.sh"
(umask 077; aws sts assume-role --role-arn "arn:aws:iam::${ACCOUNT_ID}:role/${GATEWAY_ROLE}" \
	--role-session-name agentgateway-local --duration-seconds 3600 \
	--query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text |
	awk -v r="$AWS_REGION" '{printf "AWS_ACCESS_KEY_ID=%s\nAWS_SECRET_ACCESS_KEY=%s\nAWS_SESSION_TOKEN=%s\nAWS_REGION=%s\n",$1,$2,$3,r}' \
	>"$DEMO_DIR/local/generated/gateway-aws.env")
(umask 077; printf 'SEARCH_API_KEY=%s\n' "$(cat "$DEMO_DIR/local/mock-saas/search-api-key")" \
	>"$DEMO_DIR/local/generated/mock-saas.env")
docker compose -f "$DEMO_DIR/local/docker-compose.yaml" up -d --force-recreate
