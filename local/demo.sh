#!/usr/bin/env bash
# Walks through the model 2 demo: allowed calls, gateway denials, IAM denial behind a
# misconfigured route, and attempts to go around the gateway.
set -uo pipefail
here=$(dirname "$0")
. "$here/../aws/env.sh"
AGW=${AGW_URL:-http://localhost:3300}
SAAS=${SAAS_URL:-http://localhost:4400}

step() { printf '\n\033[1m## %s\033[0m\n' "$*"; }
call() { "$here/agent.sh" "$@" 2>&1 | sed 's/^/   /'; }

step "1. billing-agent -> /orders  (gateway gets a Cognito token from Credential Broker and injects it)"
call billing-agent /orders

step "2. research-agent -> /search  (gateway gets an API key from Credential Broker and injects it)"
call research-agent /search

step "3. research-agent -> /orders  (gateway allow list denies, Credential Broker is never called)"
call research-agent /orders

step "4. billing-agent -> /search  (gateway allow list denies)"
call billing-agent /search

step "5. research-agent -> /misconfigured/orders  (route has no allow list; IAM refuses the orders provider to research-agent)"
call research-agent /misconfigured/orders

step "6. billing-agent -> /misconfigured/orders  (same route, right agent: allowed)"
call billing-agent /misconfigured/orders

step "7. no identity -> /orders"
curl -sS -w '\n< HTTP %{http_code}\n' "$AGW/orders" | sed 's/^/   /'

step "8. agent goes around the gateway, straight to the SaaS, with no credential"
curl -sS -w '\n< HTTP %{http_code}\n' "$SAAS/orders" | sed 's/^/   /'

step "9. agent tries Credential Broker directly with its own IAM role"
read -r AK SK ST <<<"$(aws sts assume-role --role-arn "arn:aws:iam::${ACCOUNT_ID}:role/${PREFIX}-billing-agent" \
	--role-session-name billing-agent --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text)"
AWS_ACCESS_KEY_ID=$AK AWS_SECRET_ACCESS_KEY=$SK AWS_SESSION_TOKEN=$ST \
	aws credentialbroker get-o-auth-token --credential-provider-arn "$ORDERS_PROVIDER_ARN" \
	--grant-type CLIENT_CREDENTIALS --scopes orders/read 2>&1 | sed 's/^/   /'
