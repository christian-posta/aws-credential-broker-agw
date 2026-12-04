#!/usr/bin/env bash
# Opens an interactive shell inside a running agent task (ECS Exec), as that agent.
#
#   ./ecs/agent-shell.sh billing-agent|research-agent [minutes, default 30]
#
# The task runs the normal agent task definition with no steps, and stays up for the given time.
# Inside, `. /tmp/agent-lib.sh` gives the helpers jwt, broker_req, sign_headers, and sdk_headers. See
# docs/walkthrough-5b.md.
#
# ECS Exec needs:
#   - the Session Manager plugin on this machine (brew install --cask session-manager-plugin)
#   - ssmmessages:* on the agent's task role. This script adds the policy `ecs-exec-shell` to
#     the role (D24); ecs/99-teardown.sh removes it.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
. "$here/../aws/env.sh"
. "$here/common.sh"
agent=${1:?usage: agent-shell.sh billing-agent|research-agent [minutes]}
minutes=${2:-30}
role=${PREFIX}-${agent}
command -v session-manager-plugin >/dev/null ||
	{ echo "Install the Session Manager plugin first: brew install --cask session-manager-plugin" >&2; exit 1; }

aws iam put-role-policy --role-name "$role" --policy-name ecs-exec-shell --policy-document \
	'{"Version":"2012-10-17","Statement":[{"Sid":"EcsExecOnly","Effect":"Allow","Action":["ssmmessages:CreateControlChannel","ssmmessages:CreateDataChannel","ssmmessages:OpenControlChannel","ssmmessages:OpenDataChannel"],"Resource":"*"}]}'

overrides=$(python3 -I -c 'import json,sys; print(json.dumps({"containerOverrides":[{"name":"agent",
	"environment":[{"name":"STEPS","value":""},{"name":"AGENT_HOLD","value":sys.argv[1]}]}]}))' "$((minutes * 60))")
task=$(aws ecs run-task --cluster "$CLUSTER" --task-definition "$role" --launch-type FARGATE --enable-execute-command \
	--network-configuration "awsvpcConfiguration={subnets=[${ECS_SUBNETS}],securityGroups=[${ECS_SG_AGENTS}],assignPublicIp=ENABLED}" \
	--overrides "$overrides" --tags "key=${PROJECT_TAG_KEY},value=${PROJECT_TAG_VALUE}" \
	--query 'tasks[0].taskArn' --output text | sed 's|.*/||')
echo "started $agent task $task (stops by itself after $minutes min)"
echo -n "waiting for the exec agent "
for i in $(seq 1 60); do
	st=$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$task" \
		--query 'tasks[0].containers[0].managedAgents[?name==`ExecuteCommandAgent`].lastStatus | [0]' --output text)
	[ "$st" = RUNNING ] && break
	echo -n .; sleep 5
done
echo " $st"
cat <<EOF

In the shell, start with:   . /tmp/agent-lib.sh
Stop the task early with:   aws ecs stop-task --cluster $CLUSTER --task $task
Reconnect with:             aws ecs execute-command --cluster $CLUSTER --task $task --container agent --interactive --command bash

EOF
exec aws ecs execute-command --cluster "$CLUSTER" --task "$task" --container agent --interactive --command bash
