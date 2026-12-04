#!/usr/bin/env bash
# Runs the demo on ECS. Each agent is a one-off Fargate task whose task role is the agent's
# identity. The two tasks run in parallel; their output comes back from CloudWatch Logs.
#
#   ./ecs/demo.sh       model 2: gateway agentgateway, which calls the broker as agwcb-credbroker-access
#   ./ecs/demo.sh 5b    model 5b: gateway agentgateway-5b, which has no AWS credentials (ecs/30-model5b.sh)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
. "$here/../aws/env.sh"
. "$here/common.sh"
MODEL=${1:-2}

steps_for() {
	case $MODEL/$1 in
	2/research-agent) echo "whoami:- call:/search call:/orders call:/misconfigured/orders" ;;
	2/billing-agent) echo "whoami:- call:/orders call:/search call:/misconfigured/orders noid:/orders bypass:/orders broker:-" ;;
	5b/research-agent) echo "whoami:- call5b:/search sdk5b:/search call5b:/orders call5b:/misconfigured/orders" ;;
	5b/billing-agent) echo "whoami:- call5b:/orders sdk5b:/orders call5b:/search call5b:/misconfigured/orders jwtonly5b:/orders tamper5b:/orders swap5b:/orders direct5b:/orders broker:-" ;;
	*) echo "unknown model $MODEL (use 2 or 5b)" >&2; exit 1 ;;
	esac
}

if [ "$MODEL" = 5b ]; then
	: "${CB_VPCE_ID:?run ecs/30-model5b.sh first}"
	printf '\033[1m==== model 5b: what the gateway holds ====\033[0m\n'
	td=$(aws ecs describe-services --cluster "$CLUSTER" --services agentgateway-5b --query 'services[0].taskDefinition' --output text)
	echo "   agentgateway-5b task role: $(aws ecs describe-task-definition --task-definition "$td" \
		--query 'taskDefinition.taskRoleArn || `none (no AWS credentials)`' --output text)"
	echo "   broker endpoint $CB_VPCE_ID: private DNS off, reachable only from security group ${ECS_SG_GATEWAY_5B}"
	echo "   agent roles may call the broker only with aws:SourceVpce = $CB_VPCE_ID"
fi

run() { # run AGENT -> prints task id
	local overrides
	overrides=$(python3 -I -c 'import json,sys; print(json.dumps({"containerOverrides":[{"name":"agent",
		"environment":[{"name":"STEPS","value":sys.argv[1]}]}]}))' "$(steps_for "$1")")
	aws ecs run-task --cluster "$CLUSTER" --task-definition "${PREFIX}-$1" --launch-type FARGATE \
		--network-configuration "awsvpcConfiguration={subnets=[${ECS_SUBNETS}],securityGroups=[${ECS_SG_AGENTS}],assignPublicIp=ENABLED}" \
		--overrides "$overrides" --tags "key=${PROJECT_TAG_KEY},value=${PROJECT_TAG_VALUE}" \
		--query 'tasks[0].taskArn' --output text | sed 's|.*/||'
}

research=$(run research-agent); echo "started research-agent: $research"
billing=$(run billing-agent); echo "started billing-agent:  $billing"
echo "waiting for the agent tasks to finish (2-3 minutes in model 5b: each installs boto3 for the SDK step)..."
aws ecs wait tasks-stopped --cluster "$CLUSTER" --tasks "$research" "$billing"

show() { # show AGENT TASK_ID
	printf '\n\033[1m==== %s (task %s) ====\033[0m\n' "$1" "$2"
	aws logs get-log-events --log-group-name "$LOG_GROUP" --log-stream-name "agent/agent/$2" \
		--start-from-head --query 'events[].message' --output text | tr '\t' '\n' | sed 's/^/   /'
	aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$2" \
		--query 'tasks[0].[containers[0].exitCode,stoppedReason]' --output text | sed 's/^/   exit: /'
}
show research-agent "$research"
show billing-agent "$billing"
