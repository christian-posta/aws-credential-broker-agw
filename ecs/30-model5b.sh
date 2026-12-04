#!/usr/bin/env bash
# Phase 3, design 3c = model 5b: the agent signs, the gateway sends. Runs next to the model 2
# deployment (D22); it needs ecs/10-infra.sh and ecs/20-deploy.sh first. Re-running it is safe.
#
#   - security group agwcb-gateway-5b      : 3000 from agents only (like agwcb-gateway)
#   - security group agwcb-cb-vpce         : 443 from agwcb-gateway-5b only
#   - Credential Broker interface endpoint : private DNS OFF, so nothing else in the VPC changes path
#   - agent roles: tag agent=<role name>; allow GetOAuthToken/GetApiKey on providers tagged for the
#     same agent, only with aws:SourceVpce = that endpoint
#   - the mock SaaS also accepts the new gateway
#   - Cloud Map name agentgateway-5b.agwcb.local, task definition agwcb-gateway-5b (NO task role),
#     service agentgateway-5b
#   - agent task definitions re-registered with the endpoint DNS name and the broker request for each route
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
. "$here/../aws/env.sh"
. "$here/common.sh"
: "${ECS_SG_AGENTS:?run ecs/10-infra.sh first}"
TAGS_IAM="Key=${PROJECT_TAG_KEY},Value=${PROJECT_TAG_VALUE}"

ensure_sg() { # ensure_sg NAME DESCRIPTION -> prints id
	local id
	id=$(aws ec2 describe-security-groups --filters Name=vpc-id,Values="$ECS_VPC_ID" Name=group-name,Values="$1" \
		--query 'SecurityGroups[0].GroupId' --output text)
	if [ "$id" = None ]; then
		id=$(aws ec2 create-security-group --vpc-id "$ECS_VPC_ID" --group-name "$1" --description "$2" \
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

# --- network -------------------------------------------------------------------
SG_GW5B=$(ensure_sg "${PREFIX}-gateway-5b" "agwcb demo agentgateway model 5b: 3000 from agents only")
SG_VPCE=$(ensure_sg "${PREFIX}-cb-vpce" "agwcb demo Credential Broker endpoint: 443 from gateway-5b only")
allow_from "$SG_GW5B" 3000 "$ECS_SG_AGENTS"
allow_from "$SG_VPCE" 443 "$SG_GW5B"
allow_from "$ECS_SG_SAAS" 4000 "$SG_GW5B"
save_state ECS_SG_GATEWAY_5B "$SG_GW5B"
save_state ECS_SG_CB_VPCE "$SG_VPCE"

VPCE=$(aws ec2 describe-vpc-endpoints --filters Name=vpc-id,Values="$ECS_VPC_ID" \
	Name=service-name,Values="com.amazonaws.${AWS_REGION}.credentialbroker" Name=tag:Name,Values="${PREFIX}-cb-vpce" \
	Name=vpc-endpoint-state,Values=pendingAcceptance,pending,available \
	--query 'VpcEndpoints[0].VpcEndpointId' --output text)
if [ "$VPCE" = None ]; then
	# One endpoint ENI per default subnet in an AZ the service supports.
	azs=$(aws ec2 describe-vpc-endpoint-services --service-names "com.amazonaws.${AWS_REGION}.credentialbroker" \
		--query 'ServiceDetails[0].AvailabilityZones' --output text | tr '\t' ',')
	subnets=$(aws ec2 describe-subnets --subnet-ids ${ECS_SUBNETS//,/ } --filters Name=availability-zone,Values="$azs" \
		--query 'Subnets[].SubnetId' --output text)
	VPCE=$(aws ec2 create-vpc-endpoint --vpc-id "$ECS_VPC_ID" --vpc-endpoint-type Interface \
		--service-name "com.amazonaws.${AWS_REGION}.credentialbroker" --subnet-ids $subnets \
		--security-group-ids "$SG_VPCE" --no-private-dns-enabled \
		--tag-specifications "ResourceType=vpc-endpoint,Tags=[{Key=${PROJECT_TAG_KEY},Value=${PROJECT_TAG_VALUE}},{Key=Name,Value=${PREFIX}-cb-vpce}]" \
		--query VpcEndpoint.VpcEndpointId --output text)
	echo "created Credential Broker endpoint $VPCE (private DNS off)"
fi
echo -n "waiting for endpoint $VPCE "
for i in $(seq 1 60); do
	st=$(aws ec2 describe-vpc-endpoints --vpc-endpoint-ids "$VPCE" --query 'VpcEndpoints[0].State' --output text)
	[ "$st" = available ] && break
	[ "$st" = failed ] && { echo "failed" >&2; exit 1; }
	echo -n .; sleep 10
done
echo " $st"
# The regional name (first entry), not a per-AZ one, so any gateway task can use it.
VPCE_DNS=$(aws ec2 describe-vpc-endpoints --vpc-endpoint-ids "$VPCE" --query 'VpcEndpoints[0].DnsEntries[0].DnsName' --output text)
save_state CB_VPCE_ID "$VPCE"
save_state CB_VPCE_DNS "$VPCE_DNS"
echo "endpoint DNS: $VPCE_DNS"

# --- agent IAM -----------------------------------------------------------------
# Same ABAC as model 2's agwcb-credbroker-access, but on the agent's own role: the role tag
# agent=<role name> must equal the provider's agent tag. Only through the gateway's endpoint.
for agent in $AGENTS; do
	role=${PREFIX}-${agent}
	aws iam tag-role --role-name "$role" --tags "Key=agent,Value=${role}"
	aws iam put-role-policy --role-name "$role" --policy-name broker-via-gateway-endpoint --policy-document "$(cat <<EOF
{"Version":"2012-10-17","Statement":[
 {"Sid":"OwnProvidersOnlyThroughGatewayEndpoint","Effect":"Allow",
  "Action":["credentialbroker:GetOAuthToken","credentialbroker:GetApiKey"],
  "Resource":"arn:aws:credentialbroker:${AWS_REGION}:${ACCOUNT_ID}:credentialproviderpool/*",
  "Condition":{"StringEquals":{"aws:ResourceTag/agent":"\${aws:PrincipalTag/agent}","aws:SourceVpce":"${VPCE}"}}},
 {"Sid":"BrokerManagedSecretsOnlyViaBroker","Effect":"Allow",
  "Action":["secretsmanager:GetSecretValue","secretsmanager:DescribeSecret"],
  "Resource":"arn:aws:secretsmanager:${AWS_REGION}:${ACCOUNT_ID}:secret:credentialbroker!*",
  "Condition":{"ForAnyValue:StringEquals":{"aws:CalledVia":["credentialbroker.amazonaws.com"]}}}
]}
EOF
)"
	echo "agent role $role: tagged agent=$role, broker access only via $VPCE"
done

# --- the broker request each route allows, for the agents -------------------------
# The gateway checks the fields of whatever body the agent signed (D25), so these are a convenience for
# the agents' own signer; an agent using an AWS SDK builds its own body from the same parameters.
BODY_ORDERS=$(python3 -I -c 'import json,sys; print(json.dumps({"credentialProviderArn":sys.argv[1],"grantType":"CLIENT_CREDENTIALS","scopes":["orders/read"]},separators=(",",":")),end="")' "$ORDERS_PROVIDER_ARN")
BODY_SEARCH=$(python3 -I -c 'import json,sys; print(json.dumps({"credentialProviderArn":sys.argv[1]},separators=(",",":")),end="")' "$SEARCH_PROVIDER_ARN")
# Saved so that ecs/20-deploy.sh keeps them when it re-registers the agent task definitions.
save_state BODY_ORDERS "$BODY_ORDERS"
save_state BODY_SEARCH "$BODY_SEARCH"
save_state GATEWAY_5B_DNS "agentgateway-5b.${NAMESPACE}"
export AGENT_JWT_ISSUER=$(aws iam get-outbound-web-identity-federation-info --query IssuerIdentifier --output text)
export SAAS_HOST=${SAAS_DNS}:4000

out=$here/generated
mkdir -p "$out"; chmod 700 "$out"
(umask 077; python3 -I -c 'import os,sys,string; print(string.Template(open(sys.argv[1]).read()).substitute(os.environ), end="")' \
	"$here/gateway-5b.yaml.tmpl" >"$out/gateway-5b.yaml")
echo "rendered $out/gateway-5b.yaml"

# --- service discovery, task definitions, service ------------------------------
SD=$(aws servicediscovery list-services --filters Name=NAMESPACE_ID,Values="$ECS_NAMESPACE_ID",Condition=EQ \
	--query "Services[?Name=='agentgateway-5b'].Arn | [0]" --output text)
if [ "$SD" = None ]; then
	SD=$(aws servicediscovery create-service --name agentgateway-5b --namespace-id "$ECS_NAMESPACE_ID" \
		--dns-config 'RoutingPolicy=MULTIVALUE,DnsRecords=[{Type=A,TTL=10}]' \
		--health-check-custom-config FailureThreshold=1 \
		--tags "Key=${PROJECT_TAG_KEY},Value=${PROJECT_TAG_VALUE}" --query Service.Arn --output text)
	echo "created discovery name: $GATEWAY_5B_DNS"
fi
save_state ECS_SD_GATEWAY_5B_ARN "$SD"

register() { # register KIND ARG -> prints task definition ARN
	local f
	f=$(mktemp "$out/td.XXXXXX")
	python3 -I "$here/taskdefs.py" "$1" "$2" >"$f"
	aws ecs register-task-definition --cli-input-json "file://$f" \
		--query taskDefinition.taskDefinitionArn --output text
	rm -f "$f"
}
TD=$(register gateway-5b "$out/gateway-5b.yaml")
echo "registered $TD"
for agent in $AGENTS; do
	echo "registered $(register agent "$agent")"
done

status=$(aws ecs describe-services --cluster "$CLUSTER" --services agentgateway-5b \
	--query 'services[0].status' --output text 2>/dev/null || echo MISSING)
if [ "$status" = ACTIVE ]; then
	aws ecs update-service --cluster "$CLUSTER" --service agentgateway-5b --task-definition "$TD" \
		--desired-count 1 --force-new-deployment --query service.serviceName --output text >/dev/null
	echo "updated service agentgateway-5b"
else
	aws ecs create-service --cluster "$CLUSTER" --service-name agentgateway-5b --task-definition "$TD" \
		--desired-count 1 --launch-type FARGATE \
		--network-configuration "awsvpcConfiguration={subnets=[${ECS_SUBNETS}],securityGroups=[${SG_GW5B}],assignPublicIp=ENABLED}" \
		--service-registries "registryArn=$SD" \
		--tags "key=${PROJECT_TAG_KEY},value=${PROJECT_TAG_VALUE}" --propagate-tags SERVICE \
		--query service.serviceName --output text >/dev/null
	echo "created service agentgateway-5b"
fi
echo "waiting for agentgateway-5b to become stable..."
aws ecs wait services-stable --cluster "$CLUSTER" --services agentgateway-5b
aws ecs describe-services --cluster "$CLUSTER" --services agentgateway-5b \
	--query 'services[].[serviceName,runningCount,desiredCount]' --output text
echo "Model 5b deployed. Run ./ecs/demo.sh 5b"
