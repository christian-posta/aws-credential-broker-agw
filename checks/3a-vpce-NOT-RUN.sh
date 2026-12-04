#!/usr/bin/env bash
# OBSOLETE, never run: C1 (checks/3a-oidc.sh) showed IAM refuses an OIDC provider for AWS's own STS issuer.
# Phase 3a check C4: is aws:SourceVpce evaluated on AssumeRoleWithWebIdentity?
#
#   1. Creates an STS interface endpoint in the default VPC with private DNS OFF. Nothing else in
#      the VPC changes how it reaches STS; only callers that name the endpoint's own DNS use it.
#      Its security group accepts 443 from the agents' security group only.
#   2. Creates a throwaway role agwcb-p3check-vpce that trusts the outbound-issuer OIDC provider
#      (created by checks/3a-oidc.sh) with sub = billing-agent and aws:SourceVpce = that endpoint.
#   3. Runs a billing-agent task that mints its JWT and calls AssumeRoleWithWebIdentity
#      (a) through the endpoint      -> expect allowed
#      (b) through public STS        -> expect AccessDenied
#      and the laptop tries the same -> expect AccessDenied
#   4. Deletes the role, the endpoint, and its security group.
# Prints no credentials.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
. "$here/../aws/env.sh"
. "$here/../ecs/common.sh"

ISSUER=$(aws iam get-outbound-web-identity-federation-info --query IssuerIdentifier --output text)
HOST=${ISSUER#https://}
PROVIDER_ARN=arn:aws:iam::${ACCOUNT_ID}:oidc-provider/${HOST}
ROLE=${PREFIX}-p3check-vpce
BILLING=arn:aws:iam::${ACCOUNT_ID}:role/${PREFIX}-billing-agent
aws iam get-open-id-connect-provider --open-id-connect-provider-arn "$PROVIDER_ARN" >/dev/null ||
	{ echo "run checks/3a-oidc.sh first (creates the OIDC provider)"; exit 1; }

# --- 1. endpoint ---------------------------------------------------------------
SG=$(aws ec2 create-security-group --vpc-id "$ECS_VPC_ID" --group-name "${PREFIX}-p3check-sts-vpce" \
	--description "agwcb phase 3a check: STS endpoint, 443 from agents" \
	--tag-specifications "ResourceType=security-group,Tags=[{Key=${PROJECT_TAG_KEY},Value=${PROJECT_TAG_VALUE}}]" \
	--query GroupId --output text)
aws ec2 authorize-security-group-ingress --group-id "$SG" \
	--ip-permissions "IpProtocol=tcp,FromPort=443,ToPort=443,UserIdGroupPairs=[{GroupId=${ECS_SG_AGENTS}}]" >/dev/null
SUBNET=${ECS_SUBNETS%%,*}
VPCE=$(aws ec2 create-vpc-endpoint --vpc-id "$ECS_VPC_ID" --vpc-endpoint-type Interface \
	--service-name "com.amazonaws.${AWS_REGION}.sts" --subnet-ids "$SUBNET" --security-group-ids "$SG" \
	--no-private-dns-enabled \
	--tag-specifications "ResourceType=vpc-endpoint,Tags=[{Key=${PROJECT_TAG_KEY},Value=${PROJECT_TAG_VALUE}}]" \
	--query VpcEndpoint.VpcEndpointId --output text)
echo "endpoint $VPCE (private DNS off), waiting until available..."
while [ "$(aws ec2 describe-vpc-endpoints --vpc-endpoint-ids "$VPCE" --query 'VpcEndpoints[0].State' --output text)" != available ]; do sleep 10; done
VPCE_DNS=$(aws ec2 describe-vpc-endpoints --vpc-endpoint-ids "$VPCE" \
	--query 'VpcEndpoints[0].DnsEntries[0].DnsName' --output text)
echo "endpoint DNS: $VPCE_DNS"

cleanup() {
	aws iam delete-role --role-name "$ROLE" >/dev/null 2>&1 && echo "deleted $ROLE"
	aws ec2 delete-vpc-endpoints --vpc-endpoint-ids "$VPCE" >/dev/null && echo "deleting endpoint $VPCE"
	for i in $(seq 1 30); do
		aws ec2 delete-security-group --group-id "$SG" 2>/dev/null && { echo "deleted security group $SG"; return; }
		sleep 10
	done
	echo "security group $SG not deleted yet; delete it later"
}
trap cleanup EXIT

# --- 2. role -------------------------------------------------------------------
aws iam create-role --role-name "$ROLE" --tags "Key=${PROJECT_TAG_KEY},Value=${PROJECT_TAG_VALUE}" \
	--assume-role-policy-document "$(cat <<EOF
{"Version":"2012-10-17","Statement":[{"Effect":"Allow",
 "Principal":{"Federated":"${PROVIDER_ARN}"},
 "Action":"sts:AssumeRoleWithWebIdentity",
 "Condition":{"StringEquals":{"${HOST}:aud":"${AGENT_JWT_AUDIENCE}","${HOST}:sub":"${BILLING}",
                              "aws:SourceVpce":"${VPCE}"}}}]}
EOF
)" >/dev/null
sleep 15

# --- 3. run the check inside the VPC ------------------------------------------
SCRIPT=$(cat <<'EOF'
set -u
jwt=$(aws sts get-web-identity-token --audience "$AGENT_JWT_AUDIENCE" --signing-algorithm RS256 \
	--duration-seconds 300 --query WebIdentityToken --output text)
try() {
	aws sts assume-role-with-web-identity --no-sign-request "$@" --role-arn "$CHECK_ROLE_ARN" \
		--role-session-name p3check --web-identity-token "$jwt" --query AssumedRoleUser.Arn --output text 2>&1
}
echo "VIA_VPCE: $(try --endpoint-url "https://$VPCE_DNS")"
echo "VIA_PUBLIC: $(try --endpoint-url "https://sts.$AWS_REGION.amazonaws.com")"
EOF
)
overrides=$(python3 -I -c 'import json,sys; print(json.dumps({"containerOverrides":[{"name":"agent","command":[sys.argv[1]],
	"environment":[{"name":"CHECK_ROLE_ARN","value":sys.argv[2]},{"name":"VPCE_DNS","value":sys.argv[3]}]}]}))' \
	"$SCRIPT" "arn:aws:iam::${ACCOUNT_ID}:role/${ROLE}" "$VPCE_DNS")
task=$(aws ecs run-task --cluster "$CLUSTER" --task-definition "${PREFIX}-billing-agent" --launch-type FARGATE \
	--network-configuration "awsvpcConfiguration={subnets=[${ECS_SUBNETS}],securityGroups=[${ECS_SG_AGENTS}],assignPublicIp=ENABLED}" \
	--overrides "$overrides" --query 'tasks[0].taskArn' --output text | sed 's|.*/||')
echo "check task $task running..."
aws ecs wait tasks-stopped --cluster "$CLUSTER" --tasks "$task"
out=$(aws logs get-log-events --log-group-name "$LOG_GROUP" --log-stream-name "agent/agent/$task" \
	--start-from-head --query 'events[].message' --output text | tr '\t' '\n')
echo "$out" | sed 's/^/  task: /'

laptop=$(aws sts assume-role-with-web-identity --no-sign-request --role-arn "arn:aws:iam::${ACCOUNT_ID}:role/${ROLE}" \
	--role-session-name p3check --query AssumedRoleUser.Arn --output text \
	--web-identity-token "$(read -r AK SK ST <<<"$(aws sts assume-role --role-arn "$BILLING" --role-session-name billing-agent \
		--query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text)"
		AWS_ACCESS_KEY_ID=$AK AWS_SECRET_ACCESS_KEY=$SK AWS_SESSION_TOKEN=$ST aws sts get-web-identity-token \
		--audience "$AGENT_JWT_AUDIENCE" --signing-algorithm RS256 --duration-seconds 300 --query WebIdentityToken --output text)" 2>&1)
echo "  laptop: $laptop"

echo "C4  aws:SourceVpce on AssumeRoleWithWebIdentity"
grep -q "^VIA_VPCE: arn:aws:sts::" <<<"$out" && echo "  PASS allowed through the endpoint" || echo "  FAIL through the endpoint"
grep -q "^VIA_PUBLIC: .*AccessDenied" <<<"$out" && echo "  PASS denied through public STS from inside the VPC" || echo "  FAIL public STS from inside the VPC"
[[ $laptop == *AccessDenied* ]] && echo "  PASS denied from the laptop" || echo "  FAIL laptop"
