# Shared settings for the agentgateway + AWS IAM Credential Broker demo.
# Source this file; do not run it.
export AWS_REGION=us-west-2
export AWS_DEFAULT_REGION=us-west-2
export AWS_PAGER=

export PREFIX=agwcb
export PROJECT_TAG_KEY=project
export PROJECT_TAG_VALUE=agwcb-demo

read -r ACCOUNT_ID CALLER_ARN < <(aws sts get-caller-identity --query '[Account,Arn]' --output text)
export ACCOUNT_ID

# The human operator's role, as an ArnLike pattern (agent roles trust it for the local spike).
# By default it is the IAM Identity Center permission set you are signed in with; the wildcard keeps
# it matching if the permission set is re-provisioned (new role suffix). Without SSO, set
# OPERATOR_ROLE_PATTERN yourself before sourcing this file.
if [ -z "${OPERATOR_ROLE_PATTERN:-}" ]; then
	caller_role=${CALLER_ARN#*:assumed-role/}
	caller_role=${caller_role%%/*}
	case "$caller_role" in
	AWSReservedSSO_*_*)
		OPERATOR_ROLE_PATTERN="arn:aws:iam::${ACCOUNT_ID}:role/aws-reserved/sso.amazonaws.com/${caller_role%_*}_*" ;;
	*) [ -n "${CALLER_ARN:-}" ] && echo "env.sh: not signed in through SSO; set OPERATOR_ROLE_PATTERN" >&2 ;;
	esac
	unset caller_role
fi
export OPERATOR_ROLE_PATTERN

export GATEWAY_ROLE=${PREFIX}-gateway
export BROKER_ACCESS_ROLE=${PREFIX}-credbroker-access
export AGENTS="research-agent billing-agent"

# Audience that agents may request for their AWS-signed identity JWT.
export AGENT_JWT_AUDIENCE=agentgateway

DEMO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
export DEMO_DIR
export STATE_FILE=${DEMO_DIR}/aws/.state.env
[ -f "$STATE_FILE" ] && . "$STATE_FILE"

save_state() { # save_state KEY VALUE
	touch "$STATE_FILE"
	grep -v "^export $1=" "$STATE_FILE" >"$STATE_FILE.tmp" || true
	echo "export $1='$2'" >>"$STATE_FILE.tmp"
	mv "$STATE_FILE.tmp" "$STATE_FILE"
	export "$1=$2"
}
