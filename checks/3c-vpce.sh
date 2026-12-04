#!/usr/bin/env bash
# Phase 3c check C5: "agent signs, gateway sends", bound to a Credential Broker VPC endpoint.
#
#   1. Creates a Credential Broker interface endpoint in the default VPC, private DNS OFF, with a
#      security group allowing 443 from the agents' security group (stands in for the gateway's).
#   2. Creates a throwaway role agwcb-p3c-check: GetOAuthToken on the orders provider, only when
#      aws:SourceVpce = that endpoint. The laptop operator can assume it (it plays the "agent").
#   3. The laptop signs GetOAuthToken as that role:
#        (a) for the endpoint's DNS name   -> an ECS task (the "gateway") sends it -> expect 200
#        (b) for the public broker endpoint -> the laptop sends it                  -> expect 403
#      The ECS task sends (a) twice, to see whether the broker accepts a replayed signature.
#   4. Deletes the role, the endpoint, and its security group.
# Token values are redacted. The signed headers are passed to the task as env overrides; they are
# valid only for that request, and only until the 15-minute role session expires.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
. "$here/../aws/env.sh"
. "$here/../ecs/common.sh"
ROLE=${PREFIX}-p3c-check
BODY=$(python3 -I -c 'import json,sys; print(json.dumps({"credentialProviderArn":sys.argv[1],"grantType":"CLIENT_CREDENTIALS","scopes":["orders/read"]},separators=(",",":")),end="")' "$ORDERS_PROVIDER_ARN")

# --- 1. endpoint ---------------------------------------------------------------
SG=$(aws ec2 create-security-group --vpc-id "$ECS_VPC_ID" --group-name "${PREFIX}-p3c-check-cb-vpce" \
	--description "agwcb phase 3c check: Credential Broker endpoint, 443 from agents" \
	--tag-specifications "ResourceType=security-group,Tags=[{Key=${PROJECT_TAG_KEY},Value=${PROJECT_TAG_VALUE}}]" \
	--query GroupId --output text)
aws ec2 authorize-security-group-ingress --group-id "$SG" \
	--ip-permissions "IpProtocol=tcp,FromPort=443,ToPort=443,UserIdGroupPairs=[{GroupId=${ECS_SG_AGENTS}}]" >/dev/null
VPCE=$(aws ec2 create-vpc-endpoint --vpc-id "$ECS_VPC_ID" --vpc-endpoint-type Interface \
	--service-name "com.amazonaws.${AWS_REGION}.credentialbroker" --subnet-ids "${ECS_SUBNETS%%,*}" \
	--security-group-ids "$SG" --no-private-dns-enabled \
	--tag-specifications "ResourceType=vpc-endpoint,Tags=[{Key=${PROJECT_TAG_KEY},Value=${PROJECT_TAG_VALUE}}]" \
	--query VpcEndpoint.VpcEndpointId --output text)
cleanup() {
	aws iam delete-role-policy --role-name "$ROLE" --policy-name broker-via-vpce >/dev/null 2>&1
	aws iam delete-role --role-name "$ROLE" >/dev/null 2>&1 && echo "deleted $ROLE"
	[ -n "${VPCE:-}" ] && aws ec2 delete-vpc-endpoints --vpc-endpoint-ids "$VPCE" >/dev/null && echo "deleting endpoint $VPCE"
	for i in $(seq 1 30); do
		aws ec2 delete-security-group --group-id "$SG" 2>/dev/null && { echo "deleted security group $SG"; return; }
		sleep 10
	done
	echo "security group $SG not deleted yet; delete it later"
}
trap cleanup EXIT
echo "endpoint $VPCE (private DNS off), waiting until available..."
for i in $(seq 1 60); do
	st=$(aws ec2 describe-vpc-endpoints --vpc-endpoint-ids "$VPCE" --query 'VpcEndpoints[0].State' --output text)
	[ "$st" = available ] && break; [ "$st" = failed ] && { echo "endpoint failed"; exit 1; }; sleep 10
done
VPCE_DNS=$(aws ec2 describe-vpc-endpoints --vpc-endpoint-ids "$VPCE" --query 'VpcEndpoints[0].DnsEntries[0].DnsName' --output text)
echo "endpoint DNS: $VPCE_DNS"

# --- 2. role -------------------------------------------------------------------
aws iam create-role --role-name "$ROLE" --max-session-duration 3600 \
	--tags "Key=${PROJECT_TAG_KEY},Value=${PROJECT_TAG_VALUE}" --assume-role-policy-document "$(cat <<EOF
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"AWS":"arn:aws:iam::${ACCOUNT_ID}:root"},
 "Action":"sts:AssumeRole","Condition":{"ArnLike":{"aws:PrincipalArn":"${OPERATOR_ROLE_PATTERN}"}}}]}
EOF
)" >/dev/null
aws iam put-role-policy --role-name "$ROLE" --policy-name broker-via-vpce --policy-document "$(cat <<EOF
{"Version":"2012-10-17","Statement":[
 {"Effect":"Allow","Action":"credentialbroker:GetOAuthToken","Resource":"${ORDERS_PROVIDER_ARN}",
  "Condition":{"StringEquals":{"aws:SourceVpce":"${VPCE}"}}},
 {"Effect":"Allow","Action":["secretsmanager:GetSecretValue","secretsmanager:DescribeSecret"],
  "Resource":"arn:aws:secretsmanager:${AWS_REGION}:${ACCOUNT_ID}:secret:credentialbroker!*",
  "Condition":{"ForAnyValue:StringEquals":{"aws:CalledVia":["credentialbroker.amazonaws.com"]}}}
]}
EOF
)"
echo "created $ROLE; waiting for IAM propagation..."
sleep 20

# --- 3. sign as the "agent", send as the "gateway" -----------------------------
read -r AK SK ST <<<"$(aws sts assume-role --role-arn "arn:aws:iam::${ACCOUNT_ID}:role/${ROLE}" \
	--role-session-name agent-signer --duration-seconds 900 \
	--query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text)"
signed() { # signed HOST -> JSON headers
	printf '%s' "$BODY" | AWS_ACCESS_KEY_ID=$AK AWS_SECRET_ACCESS_KEY=$SK AWS_SESSION_TOKEN=$ST \
		python3 -I "$here/../ecs/sigv4_sign.py" POST "$1" /oauth2/token credentialbroker "$AWS_REGION"
}
redact() { sed -E 's/("accessToken" *: *")[^"]+/\1<redacted>/g'; }

H_VPCE=$(signed "$VPCE_DNS")
SCRIPT=$(cat <<'EOF'
set -u
send() {
	curl -sS -m 15 -w '\n< HTTP %{http_code}\n' -X POST "https://${VPCE_DNS}/oauth2/token" \
		-H "content-type: application/json" -H "user-agent: agwcb-3c-check" \
		-H "x-amz-date: ${S_DATE}" -H "x-amz-security-token: ${S_TOKEN}" -H "authorization: ${S_AUTH}" \
		--data-binary "$BODY" 2>&1 | sed -E 's/("accessToken" *: *")[^"]+/\1<redacted>/g'
}
# A newly "available" endpoint can time out for the first several seconds; retry only on no response.
echo "SEND1:"
for i in 1 2 3 4 5 6; do r=$(send); grep -q '< HTTP 000' <<<"$r" || break; sleep 10; done
echo "$r"
sleep 20
echo "SEND2 (same signature, 20 s later):"; send
EOF
)
overrides=$(python3 -I -c '
import json,sys
h=json.loads(sys.argv[2])
env={"VPCE_DNS":sys.argv[3],"BODY":sys.argv[4],"S_DATE":h["x-amz-date"],"S_TOKEN":h["x-amz-security-token"],"S_AUTH":h["authorization"]}
print(json.dumps({"containerOverrides":[{"name":"agent","command":[sys.argv[1]],"environment":[{"name":k,"value":v} for k,v in env.items()]}]}))' \
	"$SCRIPT" "$H_VPCE" "$VPCE_DNS" "$BODY")
task=$(aws ecs run-task --cluster "$CLUSTER" --task-definition "${PREFIX}-billing-agent" --launch-type FARGATE \
	--network-configuration "awsvpcConfiguration={subnets=[${ECS_SUBNETS}],securityGroups=[${ECS_SG_AGENTS}],assignPublicIp=ENABLED}" \
	--overrides "$overrides" --query 'tasks[0].taskArn' --output text | sed 's|.*/||')
echo "sender task $task running..."

H_PUB=$(signed "credentialbroker.${AWS_REGION}.api.aws")
pub=$(python3 -I -c 'import json,sys; h=json.loads(sys.argv[1]); print("\n".join(f"{k}: {v}" for k,v in h.items()))' "$H_PUB" |
	curl -sS -m 15 -w '\n< HTTP %{http_code}\n' -X POST "https://credentialbroker.${AWS_REGION}.api.aws/oauth2/token" \
		-H @- -H "user-agent: agwcb-3c-check" --data-binary "$BODY" 2>&1 | redact)
# (content-type comes from the signed headers; sending it twice breaks the signature)

aws ecs wait tasks-stopped --cluster "$CLUSTER" --tasks "$task"
out=$(aws logs get-log-events --log-group-name "$LOG_GROUP" --log-stream-name "agent/agent/$task" \
	--start-from-head --query 'events[].message' --output text | tr '\t' '\n')
echo "$out" | sed 's/^/  gateway-task: /'
echo "$pub" | sed 's/^/  laptop-public: /'

echo "C5  agent-signed request, sent by another party through the broker VPC endpoint"
grep -A2 '^SEND1' <<<"$out" | grep -q '< HTTP 200' && echo "  PASS allowed through the endpoint" || echo "  FAIL through the endpoint"
grep -q 'AccessDenied\|not authorized' <<<"$pub" && echo "  PASS IAM denied it through the public endpoint" || echo "  FAIL public endpoint (expect an IAM denial, not a signature error)"
grep -A2 '^SEND2' <<<"$out" | grep -q '< HTTP 200' && echo "  NOTE replay of the same signature 20 s later was ACCEPTED" ||
	echo "  NOTE replay of the same signature 20 s later was rejected"
