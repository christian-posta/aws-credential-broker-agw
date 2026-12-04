#!/usr/bin/env bash
# Removes the ECS deployment: services, task definitions, Cloud Map namespace, security groups,
# log group, execution role, cluster, and the model 5b pieces (broker endpoint, the agent roles'
# broker-via-gateway-endpoint policy and agent tag). Leaves the shared AWS resources (agent/gateway IAM roles,
# Cognito, Credential Broker) for aws/99-teardown.sh. Asks first unless AGWCB_CONFIRMED=1.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
. "$here/../aws/env.sh"
. "$here/common.sh"

if [ "${AGWCB_CONFIRMED:-}" != 1 ]; then
	echo "This deletes the ECS deployment in ${AWS_REGION} / account ${ACCOUNT_ID}: cluster ${CLUSTER},"
	echo "its services and task definitions, namespace ${NAMESPACE}, security groups ${PREFIX}-*, ${LOG_GROUP}, ${EXEC_ROLE},"
	echo "the Credential Broker endpoint ${CB_VPCE_ID:-(none)}, and the agent roles' model 5b policy."
	read -r -p "Type 'delete' to continue: " ok
	[ "$ok" = delete ] || { echo "aborted"; exit 1; }
fi

# services and any leftover tasks
for svc in agentgateway agentgateway-5b mock-saas; do
	aws ecs delete-service --cluster "$CLUSTER" --service "$svc" --force >/dev/null 2>&1 && echo "deleting service $svc"
done
aws ecs wait services-inactive --cluster "$CLUSTER" --services agentgateway agentgateway-5b mock-saas 2>/dev/null
for t in $(aws ecs list-tasks --cluster "$CLUSTER" --query taskArns --output text 2>/dev/null); do
	aws ecs stop-task --cluster "$CLUSTER" --task "$t" >/dev/null
done
tasks=$(aws ecs list-tasks --cluster "$CLUSTER" --desired-status STOPPED --query taskArns --output text 2>/dev/null)
[ -n "$tasks" ] && aws ecs wait tasks-stopped --cluster "$CLUSTER" --tasks $tasks 2>/dev/null

# task definitions (all revisions)
for fam in gateway gateway-5b mock-saas $AGENTS; do
	for td in $(aws ecs list-task-definitions --family-prefix "${PREFIX}-${fam}" --query taskDefinitionArns --output text); do
		aws ecs deregister-task-definition --task-definition "$td" >/dev/null 2>&1
		aws ecs delete-task-definitions --task-definitions "$td" >/dev/null && echo "deleted ${td##*/}"
	done
	for td in $(aws ecs list-task-definitions --family-prefix "${PREFIX}-${fam}" --status INACTIVE --query taskDefinitionArns --output text); do
		aws ecs delete-task-definitions --task-definitions "$td" >/dev/null 2>&1 && echo "deleted ${td##*/}"
	done
done

# service discovery
for arn in ${ECS_SD_GATEWAY_ARN:-} ${ECS_SD_GATEWAY_5B_ARN:-} ${ECS_SD_SAAS_ARN:-}; do
	for i in 1 2 3 4 5 6; do
		aws servicediscovery delete-service --id "${arn##*/}" >/dev/null 2>&1 && { echo "deleted discovery service ${arn##*/}"; break; }
		sleep 10
	done
done
if [ -n "${ECS_NAMESPACE_ID:-}" ]; then
	aws servicediscovery delete-namespace --id "$ECS_NAMESPACE_ID" >/dev/null && echo "deleting namespace $NAMESPACE"
fi

# model 5b: agent role policy and tag, then the broker endpoint
for agent in $AGENTS; do
	aws iam delete-role-policy --role-name "${PREFIX}-${agent}" --policy-name broker-via-gateway-endpoint 2>/dev/null &&
		echo "deleted broker-via-gateway-endpoint from ${PREFIX}-${agent}"
	aws iam untag-role --role-name "${PREFIX}-${agent}" --tag-keys agent 2>/dev/null
	aws iam delete-role-policy --role-name "${PREFIX}-${agent}" --policy-name ecs-exec-shell 2>/dev/null &&
		echo "deleted ecs-exec-shell from ${PREFIX}-${agent}"
done
if [ -n "${CB_VPCE_ID:-}" ]; then
	aws ec2 delete-vpc-endpoints --vpc-endpoint-ids "$CB_VPCE_ID" >/dev/null && echo "deleting endpoint $CB_VPCE_ID"
	for i in $(seq 1 30); do
		st=$(aws ec2 describe-vpc-endpoints --vpc-endpoint-ids "$CB_VPCE_ID" --query 'VpcEndpoints[0].State' --output text 2>/dev/null || echo deleted)
		case $st in deleted|None) break ;; esac
		sleep 10
	done
fi

# security groups (task ENIs can take a minute to release)
for sg in ${ECS_SG_GATEWAY:-} ${ECS_SG_GATEWAY_5B:-} ${ECS_SG_CB_VPCE:-} ${ECS_SG_SAAS:-} ${ECS_SG_AGENTS:-}; do
	aws ec2 revoke-security-group-ingress --group-id "$sg" \
		--ip-permissions "$(aws ec2 describe-security-groups --group-ids "$sg" --query 'SecurityGroups[0].IpPermissions' --output json)" >/dev/null 2>&1
done
for sg in ${ECS_SG_GATEWAY:-} ${ECS_SG_GATEWAY_5B:-} ${ECS_SG_CB_VPCE:-} ${ECS_SG_SAAS:-} ${ECS_SG_AGENTS:-}; do
	for i in $(seq 1 18); do
		aws ec2 delete-security-group --group-id "$sg" 2>/dev/null && { echo "deleted security group $sg"; break; }
		sleep 10
	done
done

aws logs delete-log-group --log-group-name "$LOG_GROUP" 2>/dev/null && echo "deleted log group $LOG_GROUP"
aws iam detach-role-policy --role-name "$EXEC_ROLE" \
	--policy-arn arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy 2>/dev/null
aws iam delete-role-policy --role-name "$EXEC_ROLE" --policy-name read-mock-saas-secret 2>/dev/null
aws iam delete-role --role-name "$EXEC_ROLE" 2>/dev/null && echo "deleted role $EXEC_ROLE"
aws ecs delete-cluster --cluster "$CLUSTER" >/dev/null 2>&1 && echo "deleted cluster $CLUSTER"

if [ -f "$STATE_FILE" ]; then
	grep -Ev '^export (ECS_|CB_VPCE_|BODY_|GATEWAY_5B_)' "$STATE_FILE" >"$STATE_FILE.tmp" && mv "$STATE_FILE.tmp" "$STATE_FILE"
fi
rm -rf "${here:?}/generated"
echo "ECS teardown done."
