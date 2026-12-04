# Shared ECS settings. Source after aws/env.sh; do not run.
export CLUSTER=${PREFIX}
export NAMESPACE=${PREFIX}.local
export LOG_GROUP=/ecs/${PREFIX}
export EXEC_ROLE=${PREFIX}-ecs-execution
export AGW_IMAGE=cr.agentgateway.dev/agentgateway:v1.7.0
# Agent tasks need aws-cli >= 2.42.7 (credentialbroker, sts get-web-identity-token).
export AGENT_IMAGE=public.ecr.aws/aws-cli/aws-cli:2.42.7
export GATEWAY_DNS=agentgateway.${NAMESPACE}
export SAAS_DNS=mock-saas.${NAMESPACE}
