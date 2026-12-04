#!/usr/bin/env bash
# Acts as an agent: assumes the agent's IAM role (the same role an ECS task would have),
# mints an AWS-signed identity JWT for aud=agentgateway, and calls agentgateway.
#   ./local/agent.sh research-agent /search
#   ./local/agent.sh billing-agent  /orders
set -euo pipefail
. "$(dirname "$0")/../aws/env.sh"
agent=$1 path=$2
creds=$(aws sts assume-role --role-arn "arn:aws:iam::${ACCOUNT_ID}:role/${PREFIX}-${agent}" \
	--role-session-name "$agent" --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text)
read -r AK SK ST <<<"$creds"
jwt=$(AWS_ACCESS_KEY_ID=$AK AWS_SECRET_ACCESS_KEY=$SK AWS_SESSION_TOKEN=$ST \
	aws sts get-web-identity-token --audience "$AGENT_JWT_AUDIENCE" --signing-algorithm ES384 \
	--duration-seconds 300 --query WebIdentityToken --output text)
echo "> ${agent} GET ${path}" >&2
curl -sS -w '\n< HTTP %{http_code}\n' -H "Authorization: Bearer ${jwt}" "${AGW_URL:-http://localhost:3300}${path}"
