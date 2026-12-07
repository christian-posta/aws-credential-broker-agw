#!/usr/bin/env bash
# IAM for model 2 (gateway + ABAC session tag). See docs/trust-models.md.
#
#   agwcb-<agent>            agent identity. Can only mint an AWS-signed JWT with
#                            aud=agentgateway. No Credential Broker access.
#   agwcb-gateway            agentgateway's own role. Can only assume
#                            agwcb-credbroker-access, and only with an `agent` tag.
#   agwcb-credbroker-access  calls Credential Broker. Allowed providers are those
#                            whose `agent` tag equals the session's `agent` tag.
set -euo pipefail
. "$(dirname "$0")/env.sh"
: "${OPERATOR_ROLE_PATTERN:?not set: sign in with aws sso login, or set it (see aws/env.sh)}"

TAGS="Key=${PROJECT_TAG_KEY},Value=${PROJECT_TAG_VALUE}"

# Trust: the operator (local spike) and ECS tasks (later phase).
workload_trust() {
	cat <<EOF
{"Version":"2012-10-17","Statement":[
 {"Sid":"Operator","Effect":"Allow","Principal":{"AWS":"arn:aws:iam::${ACCOUNT_ID}:root"},
  "Action":["sts:AssumeRole","sts:TagSession"],
  "Condition":{"ArnLike":{"aws:PrincipalArn":"${OPERATOR_ROLE_PATTERN}"}}},
 {"Sid":"EcsTasks","Effect":"Allow","Principal":{"Service":"ecs-tasks.amazonaws.com"},
  "Action":"sts:AssumeRole",
  "Condition":{"StringEquals":{"aws:SourceAccount":"${ACCOUNT_ID}"}}}
]}
EOF
}

ensure_role() { # ensure_role NAME TRUST_JSON
	if aws iam get-role --role-name "$1" >/dev/null 2>&1; then
		aws iam update-assume-role-policy --role-name "$1" --policy-document "$2"
		echo "updated trust: $1"
	else
		aws iam create-role --role-name "$1" --assume-role-policy-document "$2" \
			--tags "$TAGS" --max-session-duration 3600 >/dev/null
		echo "created role: $1"
	fi
}

# --- agent roles -------------------------------------------------------------
for agent in $AGENTS; do
	role=${PREFIX}-${agent}
	ensure_role "$role" "$(workload_trust)"
	aws iam put-role-policy --role-name "$role" --policy-name agent-identity-jwt --policy-document "$(cat <<EOF
{"Version":"2012-10-17","Statement":[
 {"Sid":"MintIdentityJwtForGatewayOnly","Effect":"Allow","Action":"sts:GetWebIdentityToken","Resource":"*",
  "Condition":{"ForAllValues:StringEquals":{"sts:IdentityTokenAudience":["${AGENT_JWT_AUDIENCE}"]},
               "Null":{"sts:IdentityTokenAudience":"false"}}}
]}
EOF
)"
done

# --- gateway role ------------------------------------------------------------
ensure_role "$GATEWAY_ROLE" "$(workload_trust)"
aws iam put-role-policy --role-name "$GATEWAY_ROLE" --policy-name assume-credbroker-access --policy-document "$(cat <<EOF
{"Version":"2012-10-17","Statement":[
 {"Sid":"AssumeBrokerAccessWithAgentTag","Effect":"Allow",
  "Action":["sts:AssumeRole","sts:TagSession"],
  "Resource":"arn:aws:iam::${ACCOUNT_ID}:role/${BROKER_ACCESS_ROLE}"}
]}
EOF
)"

# --- credbroker-access role --------------------------------------------------
ensure_role "$BROKER_ACCESS_ROLE" "$(cat <<EOF
{"Version":"2012-10-17","Statement":[
 {"Sid":"GatewayOnlyAndMustTagAgent","Effect":"Allow",
  "Principal":{"AWS":"arn:aws:iam::${ACCOUNT_ID}:role/${GATEWAY_ROLE}"},
  "Action":["sts:AssumeRole","sts:TagSession"],
  "Condition":{
    "ForAllValues:StringEquals":{"aws:TagKeys":["agent"]},
    "StringLike":{"aws:RequestTag/agent":"${PREFIX}-*"}}}
]}
EOF
)"
aws iam put-role-policy --role-name "$BROKER_ACCESS_ROLE" --policy-name credbroker-abac --policy-document "$(cat <<EOF
{"Version":"2012-10-17","Statement":[
 {"Sid":"OnlyProvidersTaggedForThisAgent","Effect":"Allow",
  "Action":["credentialbroker:GetOAuthToken","credentialbroker:GetApiKey"],
  "Resource":"arn:aws:credentialbroker:${AWS_REGION}:${ACCOUNT_ID}:credentialproviderpool/*",
  "Condition":{"StringEquals":{"aws:ResourceTag/agent":"\${aws:PrincipalTag/agent}"}}},
 {"Sid":"BrokerManagedSecretsOnlyViaBroker","Effect":"Allow",
  "Action":["secretsmanager:GetSecretValue","secretsmanager:DescribeSecret"],
  "Resource":"arn:aws:secretsmanager:${AWS_REGION}:${ACCOUNT_ID}:secret:credentialbroker!*",
  "Condition":{"ForAnyValue:StringEquals":{"aws:CalledVia":["credentialbroker.amazonaws.com"]}}}
]}
EOF
)"
echo "IAM done."
