#!/usr/bin/env bash
# ECS infrastructure for phase 1. Re-running it is safe.
#   - task execution role (image pull + CloudWatch Logs only; workloads never see it)
#   - log group
#   - security groups in the default VPC:
#       agents  : no inbound
#       gateway : 3000 from agents only
#       saas    : 4000 from gateway only (agents cannot go around the gateway)
#   - Cloud Map private DNS namespace agwcb.local, one name each for the gateway and the mock SaaS
#   - ECS cluster
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
. "$here/../aws/env.sh"
. "$here/common.sh"
TAGS_IAM="Key=${PROJECT_TAG_KEY},Value=${PROJECT_TAG_VALUE}"
TAGS_KV="key=${PROJECT_TAG_KEY},value=${PROJECT_TAG_VALUE}"

# --- task execution role -------------------------------------------------------
trust='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ecs-tasks.amazonaws.com"},"Action":"sts:AssumeRole","Condition":{"StringEquals":{"aws:SourceAccount":"'"$ACCOUNT_ID"'"}}}]}'
if ! aws iam get-role --role-name "$EXEC_ROLE" >/dev/null 2>&1; then
	aws iam create-role --role-name "$EXEC_ROLE" --assume-role-policy-document "$trust" --tags "$TAGS_IAM" >/dev/null
	echo "created role: $EXEC_ROLE"
fi
aws iam attach-role-policy --role-name "$EXEC_ROLE" \
	--policy-arn arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy
: "${SEARCH_KEY_SECRET_ARN:?run aws/35-search-key.sh first}"
# ECS injects the mock SaaS's API key from Secrets Manager at task start. Only the execution
# role reads it; no workload task role can.
aws iam put-role-policy --role-name "$EXEC_ROLE" --policy-name read-mock-saas-secret --policy-document \
	'{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":"secretsmanager:GetSecretValue","Resource":"'"$SEARCH_KEY_SECRET_ARN"'"}]}'
save_state ECS_EXEC_ROLE_ARN "arn:aws:iam::${ACCOUNT_ID}:role/${EXEC_ROLE}"

# --- logs ----------------------------------------------------------------------
if [ -z "$(aws logs describe-log-groups --log-group-name-prefix "$LOG_GROUP" --query "logGroups[?logGroupName=='$LOG_GROUP'].logGroupName" --output text)" ]; then
	aws logs create-log-group --log-group-name "$LOG_GROUP" --tags "${PROJECT_TAG_KEY}=${PROJECT_TAG_VALUE}"
	echo "created log group: $LOG_GROUP"
fi
aws logs put-retention-policy --log-group-name "$LOG_GROUP" --retention-in-days 7

# --- network -------------------------------------------------------------------
VPC_ID=$(aws ec2 describe-vpcs --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId' --output text)
[ "$VPC_ID" != None ] || { echo "no default VPC in $AWS_REGION" >&2; exit 1; }
SUBNETS=$(aws ec2 describe-subnets --filters Name=vpc-id,Values="$VPC_ID" Name=default-for-az,Values=true \
	--query 'Subnets[].SubnetId' --output text | tr '\t' ',')
save_state ECS_VPC_ID "$VPC_ID"
save_state ECS_SUBNETS "$SUBNETS"

ensure_sg() { # ensure_sg NAME DESCRIPTION -> prints id
	local id
	id=$(aws ec2 describe-security-groups --filters Name=vpc-id,Values="$VPC_ID" Name=group-name,Values="$1" \
		--query 'SecurityGroups[0].GroupId' --output text)
	if [ "$id" = None ]; then
		id=$(aws ec2 create-security-group --vpc-id "$VPC_ID" --group-name "$1" --description "$2" \
			--tag-specifications "ResourceType=security-group,Tags=[{Key=${PROJECT_TAG_KEY},Value=${PROJECT_TAG_VALUE}},{Key=Name,Value=$1}]" \
			--query GroupId --output text)
		echo "created security group: $1 $id" >&2
	fi
	echo "$id"
}
allow_from() { # allow_from TARGET_SG PORT SOURCE_SG
	aws ec2 authorize-security-group-ingress --group-id "$1" \
		--ip-permissions "IpProtocol=tcp,FromPort=$2,ToPort=$2,UserIdGroupPairs=[{GroupId=$3}]" >/dev/null 2>&1 || true
}
SG_AGENTS=$(ensure_sg "${PREFIX}-agents" "agwcb demo agents: no inbound")
SG_GATEWAY=$(ensure_sg "${PREFIX}-gateway" "agwcb demo agentgateway: 3000 from agents only")
SG_SAAS=$(ensure_sg "${PREFIX}-saas" "agwcb demo mock SaaS: 4000 from gateway only")
allow_from "$SG_GATEWAY" 3000 "$SG_AGENTS"
allow_from "$SG_SAAS" 4000 "$SG_GATEWAY"
save_state ECS_SG_AGENTS "$SG_AGENTS"
save_state ECS_SG_GATEWAY "$SG_GATEWAY"
save_state ECS_SG_SAAS "$SG_SAAS"

# --- service discovery ---------------------------------------------------------
NS_ID=$(aws servicediscovery list-namespaces --filters Name=TYPE,Values=DNS_PRIVATE,Condition=EQ \
	--query "Namespaces[?Name=='$NAMESPACE'].Id | [0]" --output text)
if [ "$NS_ID" = None ]; then
	op=$(aws servicediscovery create-private-dns-namespace --name "$NAMESPACE" --vpc "$VPC_ID" \
		--tags "Key=${PROJECT_TAG_KEY},Value=${PROJECT_TAG_VALUE}" --query OperationId --output text)
	echo -n "creating namespace $NAMESPACE "
	while :; do
		st=$(aws servicediscovery get-operation --operation-id "$op" --query Operation.Status --output text)
		[ "$st" = SUCCESS ] && break
		[ "$st" = FAIL ] && { echo "failed" >&2; exit 1; }
		echo -n .; sleep 5
	done
	echo
	NS_ID=$(aws servicediscovery get-operation --operation-id "$op" --query 'Operation.Targets.NAMESPACE' --output text)
fi
save_state ECS_NAMESPACE_ID "$NS_ID"

ensure_sd_service() { # ensure_sd_service NAME -> prints ARN
	local arn
	arn=$(aws servicediscovery list-services --filters Name=NAMESPACE_ID,Values="$NS_ID",Condition=EQ \
		--query "Services[?Name=='$1'].Arn | [0]" --output text)
	if [ "$arn" = None ]; then
		arn=$(aws servicediscovery create-service --name "$1" --namespace-id "$NS_ID" \
			--dns-config 'RoutingPolicy=MULTIVALUE,DnsRecords=[{Type=A,TTL=10}]' \
			--health-check-custom-config FailureThreshold=1 \
			--tags "Key=${PROJECT_TAG_KEY},Value=${PROJECT_TAG_VALUE}" --query Service.Arn --output text)
		echo "created discovery name: $1.$NAMESPACE" >&2
	fi
	echo "$arn"
}
save_state ECS_SD_GATEWAY_ARN "$(ensure_sd_service agentgateway)"
save_state ECS_SD_SAAS_ARN "$(ensure_sd_service mock-saas)"

# --- cluster -------------------------------------------------------------------
aws ecs create-cluster --cluster-name "$CLUSTER" --tags "$TAGS_KV" --query cluster.status --output text >/dev/null
echo "cluster: $CLUSTER"
echo "ECS infrastructure done."
