#!/usr/bin/env bash
# Registers task definitions and creates or updates the gateway and mock SaaS services.
# Re-run after changing local/*.yaml.tmpl; it rolls the services to the new config.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
. "$here/../aws/env.sh"
. "$here/common.sh"
: "${ECS_SUBNETS:?run ecs/10-infra.sh first}"

out=$here/generated
SAAS_HOST=${SAAS_DNS}:4000 RENDER_OUT=$out "$DEMO_DIR/local/render.sh"

register() { # register KIND ARG -> prints task definition ARN
	local f
	f=$(mktemp "$out/td.XXXXXX")
	python3 -I "$here/taskdefs.py" "$1" "$2" >"$f"
	aws ecs register-task-definition --cli-input-json "file://$f" \
		--query taskDefinition.taskDefinitionArn --output text
	rm -f "$f"
}

TD_GATEWAY=$(register gateway "$out/gateway.yaml")
TD_SAAS=$(register mock-saas "$out/mock-saas.yaml")
for agent in $AGENTS; do
	echo "registered $(register agent "$agent")"
done
echo "registered $TD_GATEWAY"
echo "registered $TD_SAAS"

ensure_service() { # ensure_service NAME TASKDEF SG DISCOVERY_ARN
	local status
	status=$(aws ecs describe-services --cluster "$CLUSTER" --services "$1" \
		--query 'services[0].status' --output text 2>/dev/null || echo MISSING)
	if [ "$status" = ACTIVE ]; then
		aws ecs update-service --cluster "$CLUSTER" --service "$1" --task-definition "$2" \
			--desired-count 1 --force-new-deployment --query service.serviceName --output text >/dev/null
		echo "updated service $1"
	else
		aws ecs create-service --cluster "$CLUSTER" --service-name "$1" --task-definition "$2" \
			--desired-count 1 --launch-type FARGATE \
			--network-configuration "awsvpcConfiguration={subnets=[${ECS_SUBNETS}],securityGroups=[$3],assignPublicIp=ENABLED}" \
			--service-registries "registryArn=$4" \
			--tags "key=${PROJECT_TAG_KEY},value=${PROJECT_TAG_VALUE}" --propagate-tags SERVICE \
			--query service.serviceName --output text >/dev/null
		echo "created service $1"
	fi
}
ensure_service mock-saas "$TD_SAAS" "$ECS_SG_SAAS" "$ECS_SD_SAAS_ARN"
ensure_service agentgateway "$TD_GATEWAY" "$ECS_SG_GATEWAY" "$ECS_SD_GATEWAY_ARN"

echo "waiting for services to become stable (a few minutes)..."
aws ecs wait services-stable --cluster "$CLUSTER" --services mock-saas agentgateway
aws ecs describe-services --cluster "$CLUSTER" --services mock-saas agentgateway \
	--query 'services[].[serviceName,runningCount,desiredCount]' --output text
echo "Deploy done. Run ./ecs/demo.sh"
