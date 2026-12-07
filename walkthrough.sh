#!/usr/bin/env bash
# One entry point for the demo on ECS: manage it, and walk through models 2 and 5b one command at a time.
#
#   ./walkthrough.sh [STEPS] [--yes [--all]] [--no-setup] [--list]   the walkthrough (the default)
#     STEPS       3 (only step 3), 3- (step 3 to the end), 2-4, or a list: 1,6. Default: all.
#                 "Before you start" (./walkthrough.sh up: a no-op when everything is up) runs first, unless --no-setup.
#     --list      print the steps and exit
#     --yes       don't stop at prompts: run the quick commands, skip the long ones (marked ⏱)
#     --all       with --yes: run the long ones too
#     --no-setup  skip "Before you start"
#   At each prompt: Enter runs the command, s skips it, q quits. Ctrl-C stops only the running command.
#
#   ./walkthrough.sh status         what is deployed and running, and what is missing
#   ./walkthrough.sh up             create or start whatever is missing (calls aws/*.sh and ecs/*.sh), then status
#   ./walkthrough.sh reset          back to the starting point: stop agent tasks, remove the ECS Exec policy,
#                                   restart both gateways (clears the model 2 credential cache), then status
#   ./walkthrough.sh down [--all]   delete the ECS deployment (ecs/99-teardown.sh); --all: everything (aws/99-teardown.sh)
#   ./walkthrough.sh logs 2|5b [MIN]   the gateway's access log for the last MIN minutes (default 15), one line per request
#   ./walkthrough.sh trail [MIN]    Credential Broker calls in CloudTrail for the last MIN minutes (default 60)
#   ./walkthrough.sh check-doc      check that docs/walkthrough.md has every command, word for word, under its number
#
# Laptop commands run from this directory, exactly as shown; paste any of them into bash after
# `. aws/env.sh && . ecs/common.sh`. Commands shown under "[in billing-agent's task]" run inside a Fargate task
# whose task role is that agent: in a shell task over ECS Exec if the Session Manager plugin is installed (the
# same shell as ./ecs/agent-shell.sh), otherwise as a one-off task each (about a minute per command).
set -uo pipefail
cd "$(dirname "$0")"
DEMO=$PWD

TITLES=(
	"Before you start"
	"Who is who: the agents, the providers, and the agent tag"
	"Model 2: the agent proves who it is"
	"Model 2: the gateway gets the credential for the agent"
	"Model 2: try to break it"
	"Model 5b: what each party holds"
	"Model 5b: the agent signs, the gateway sends"
	"Model 5b: try to break it"
	"What AWS saw: gateway logs and CloudTrail"
)
LAST=$((${#TITLES[@]} - 1))

if [ -t 1 ]; then B=$'\033[1m' D=$'\033[2m' Y=$'\033[33m' C=$'\033[36m' G=$'\033[32m' R=$'\033[31m' O=$'\033[0m'; else B= D= Y= C= G= R= O=; fi
W=$(($(tput cols 2>/dev/null || echo 110) - 8)); [ "$W" -gt 112 ] && W=112
die() { echo "$*" >&2; exit 1; }

usage() { sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; }
for a in "$@"; do
	case "$a" in
	-h | --help) usage; exit 0 ;;
	--list) for i in "${!TITLES[@]}"; do printf '  %s  %s\n' "$i" "${TITLES[$i]}"; done; exit 0 ;;
	esac
done

# ---- check-doc: list every walkthrough command (dump mode), and look for each in the doc --------------------------
DUMP=false
case "${1:-}" in
check-doc)
	"$0" __dump | python3 -I -c '
import base64, re, sys
doc = open("docs/walkthrough.md").read()
sections = {m[1]: m[2] for m in re.finditer(r"^### (\d+\.\d+) [^\n]*\n(.*?)(?=^#{2,3} |\Z)", doc, re.M | re.S)}
bad, seen = 0, set()
for line in sys.stdin:
    num, b64 = line.rstrip("\n").split("\t")
    cmd = base64.b64decode(b64).decode()
    seen.add(num)
    if num not in sections:
        print("✗ %s: no \"### %s\" heading in docs/walkthrough.md" % (num, num)); bad += 1
    elif cmd not in sections[num]:
        print("✗ %s: the command differs from the script\n%s" % (num, "\n".join("    " + l for l in cmd.splitlines()))); bad += 1
for num in sorted(set(sections) - seen, key=lambda n: [int(x) for x in n.split(".")]):
    print("✗ %s: in the doc, not in the script" % num); bad += 1
print("%d commands checked, %s" % (len(seen), "all match" if not bad else "%d problems" % bad))
sys.exit(1 if bad else 0)'
	exit ;;
__dump) DUMP=true ;;
esac

# ---- AWS session and settings ---------------------------------------------------------------------------------
if ! $DUMP; then
	aws sts get-caller-identity >/dev/null 2>&1 || die "No AWS session (expired SSO?): run 'aws sso login', then try again."
	. aws/env.sh
	. ecs/common.sh
fi
export AWS_PAGER=
EXEC=false; command -v session-manager-plugin >/dev/null && EXEC=true

# ================================================================================================ management
# Checks set NEED_* for `up`. Each prints one line: ✓ or ✗, what, detail.
ok() { printf '  %s✓%s %-30s %s\n' "$G" "$O" "$1" "${2:-}"; }
no() { printf '  %s✗%s %-30s %s\n' "$R" "$O" "$1" "${2:-}"; }
info() { printf '  %s·%s %-30s %s\n' "$D" "$O" "$1" "${2:-}"; }
head1() { printf '\n%s%s%s\n' "$B" "$1" "$O"; }

reload_state() { [ -f "$STATE_FILE" ] && . "$STATE_FILE"; return 0; }

# agent_td_current AGENT: the registered agent task definition matches what ecs/taskdefs.py writes now
agent_td_current() {
	local want have f='{c: .containerDefinitions[0].command, e: (.containerDefinitions[0].environment | sort_by(.name)), m: .memory}'
	want=$(python3 -I ecs/taskdefs.py agent "$1" 2>/dev/null | jq -S "$f") || return 1
	have=$(aws ecs describe-task-definition --task-definition "${PREFIX}-$1" --query taskDefinition --output json 2>/dev/null | jq -S "$f") || return 1
	[ "$want" = "$have" ]
}

register_agents() {
	local out=ecs/generated f a
	mkdir -p "$out"; chmod 700 "$out"
	for a in $AGENTS; do
		f=$out/td-$a.json
		python3 -I ecs/taskdefs.py agent "$a" >"$f"
		echo "registered $(aws ecs register-task-definition --cli-input-json "file://$f" --query taskDefinition.taskDefinitionArn --output text)"
		rm -f "$f"
	done
}

agent_tasks() { # agent_tasks AGENT -> running task ids of that agent's family
	aws ecs list-tasks --cluster "$CLUSTER" --family "${PREFIX}-$1" --desired-status RUNNING --query taskArns --output text 2>/dev/null |
		tr '\t' '\n' | sed 's|.*/||' | grep -v '^None$' | grep .
}

status() {
	NEED_IAM=false NEED_COGNITO=false NEED_BROKER=false NEED_KEY=false NEED_INFRA=false NEED_DEPLOY=false
	NEED_5B=false NEED_AGENT_TD=false START=()
	local r missing a st arn

	head1 "AWS"
	ok "session" "account $ACCOUNT_ID, $(aws sts get-caller-identity --query Arn --output text | sed 's|.*:assumed-role/||;s|/.*||'), $AWS_REGION"

	head1 "Shared resources (aws/)"
	missing=""
	for r in "${PREFIX}-research-agent" "${PREFIX}-billing-agent" "$GATEWAY_ROLE" "$BROKER_ACCESS_ROLE"; do
		aws iam get-role --role-name "$r" >/dev/null 2>&1 || missing="$missing $r"
	done
	if [ -z "$missing" ]; then ok "IAM roles" "agents, gateway, credbroker-access"; else no "IAM roles" "missing:$missing"; NEED_IAM=true; fi
	if [ -n "${COGNITO_POOL_ID:-}" ] && aws cognito-idp describe-user-pool --user-pool-id "$COGNITO_POOL_ID" >/dev/null 2>&1; then
		ok "Cognito (orders API's OAuth)" "$COGNITO_POOL_ID"
	else no "Cognito (orders API's OAuth)" "missing"; NEED_COGNITO=true; fi
	missing=""
	for a in ORDERS SEARCH; do
		local v=${a}_PROVIDER_ID
		[ -n "${POOL_ID:-}" ] && [ -n "${!v:-}" ] && aws credentialbroker-control get-credential-provider --credential-provider-pool-identifier "$POOL_ID" \
			--credential-provider-identifier "${!v}" >/dev/null 2>&1 || missing="$missing $(echo "$a" | tr '[:upper:]' '[:lower:]')"
	done
	if [ -z "$missing" ]; then ok "Credential Broker providers" "orders (OAuth), search (API key) in pool ${POOL_ID}"
	else no "Credential Broker providers" "missing:$missing"; NEED_BROKER=true; fi
	if [ -n "${SEARCH_KEY_SECRET_ARN:-}" ] && aws secretsmanager describe-secret --secret-id "$SEARCH_KEY_SECRET_ARN" >/dev/null 2>&1; then
		ok "search API key" "in the broker and Secrets Manager"
	else no "search API key" "missing"; NEED_KEY=true; fi

	head1 "ECS (ecs/)"
	st=$(aws ecs describe-clusters --clusters "$CLUSTER" --query 'clusters[0].status' --output text 2>/dev/null)
	if [ "$st" = ACTIVE ] && [ -n "${ECS_SUBNETS:-}" ] && [ -n "${ECS_NAMESPACE_ID:-}" ]; then
		ok "cluster, network, Cloud Map" "$CLUSTER, $NAMESPACE"
	else
		no "cluster, network, Cloud Map" "missing"; NEED_INFRA=true NEED_DEPLOY=true NEED_5B=true
	fi
	local svc line rc dc td
	if ! $NEED_INFRA; then
		while read -r svc st rc dc td; do
			[ -z "$svc" ] && continue
			line="$rc/$dc running, ${td##*/}"
			if [ "$st" != ACTIVE ]; then continue; fi
			eval "SVC_$(echo "$svc" | tr -- '-' '_')=\"\$line\""
			if [ "$dc" -ge 1 ] && [ "$rc" -ge 1 ]; then eval "SVCOK_$(echo "$svc" | tr -- '-' '_')=1"; fi
		done < <(aws ecs describe-services --cluster "$CLUSTER" --services agentgateway mock-saas agentgateway-5b \
			--query 'services[].[serviceName,status,runningCount,desiredCount,taskDefinition]' --output text 2>/dev/null)
	fi
	for svc in mock-saas agentgateway agentgateway-5b; do
		local v=SVC_${svc//-/_} k=SVCOK_${svc//-/_} label=$svc
		case $svc in agentgateway) label="agentgateway (model 2)" ;; agentgateway-5b) label="agentgateway-5b (model 5b)" ;; esac
		if [ -z "${!v:-}" ]; then
			no "$label" "no service"
			case $svc in agentgateway-5b) NEED_5B=true ;; *) NEED_DEPLOY=true ;; esac
		elif [ -z "${!k:-}" ]; then
			no "$label" "${!v} (not running)"; START+=("$svc")
		else ok "$label" "${!v}"; fi
		unset "$v" "$k"
	done

	head1 "Model 5b pieces (ecs/30-model5b.sh)"
	st=None
	[ -n "${CB_VPCE_ID:-}" ] && st=$(aws ec2 describe-vpc-endpoints --vpc-endpoint-ids "$CB_VPCE_ID" --query 'VpcEndpoints[0].State' --output text 2>/dev/null)
	if [ "$st" = available ]; then ok "broker VPC endpoint" "$CB_VPCE_ID, reachable only from agentgateway-5b"
	else no "broker VPC endpoint" "${CB_VPCE_ID:-missing} ${st:-}"; NEED_5B=true; fi
	missing=""
	for a in $AGENTS; do
		r=${PREFIX}-$a
		aws iam get-role-policy --role-name "$r" --policy-name broker-via-gateway-endpoint >/dev/null 2>&1 || missing="$missing $a(policy)"
		[ "$(aws iam list-role-tags --role-name "$r" --query 'Tags[?Key==`agent`].Value | [0]' --output text 2>/dev/null)" = "$r" ] || missing="$missing $a(tag)"
	done
	if [ -z "$missing" ]; then ok "agent roles" "tagged agent=<role>, broker access only via the endpoint"
	else no "agent roles" "missing:$missing"; NEED_5B=true; fi

	head1 "Agents"
	if ! $NEED_INFRA; then
		missing=""
		for a in $AGENTS; do agent_td_current "$a" || missing="$missing $a"; done
		if [ -z "$missing" ]; then ok "agent task definitions" "match ecs/taskdefs.py and ecs/agent-task.sh"
		else no "agent task definitions" "out of date:$missing"; NEED_AGENT_TD=true; fi
		for a in $AGENTS; do
			local t; t=$(agent_tasks "$a" | tr '\n' ' ')
			info "$a tasks running" "${t:-none}"
		done
	fi
	if $EXEC; then info "agent commands" "ECS Exec (Session Manager plugin found)"
	else info "agent commands" "one-off tasks, ≈1 min each (faster: brew install --cask session-manager-plugin)"; fi
	for a in $AGENTS; do
		aws iam get-role-policy --role-name "${PREFIX}-$a" --policy-name ecs-exec-shell >/dev/null 2>&1 &&
			info "${PREFIX}-$a" "has the ECS Exec policy ecs-exec-shell (reset removes it)"
	done

	if $NEED_IAM || $NEED_COGNITO || $NEED_BROKER || $NEED_KEY || $NEED_INFRA || $NEED_DEPLOY || $NEED_5B || $NEED_AGENT_TD || [ ${#START[@]} -gt 0 ]; then
		printf '\n%sNot ready.%s ./walkthrough.sh up creates or starts what is missing.\n' "$Y" "$O"
		return 1
	fi
	printf '\n%sReady.%s\n' "$G" "$O"
}

up() {
	status && return 0
	echo
	set -e
	$NEED_IAM && { head1 "aws/10-iam.sh"; ./aws/10-iam.sh; }
	$NEED_COGNITO && { head1 "aws/20-cognito.sh"; ./aws/20-cognito.sh; reload_state; }
	$NEED_BROKER && { head1 "aws/30-broker.sh"; ./aws/30-broker.sh; reload_state; }
	$NEED_KEY && { head1 "aws/35-search-key.sh"; ./aws/35-search-key.sh; reload_state; }
	$NEED_INFRA && { head1 "ecs/10-infra.sh"; ./ecs/10-infra.sh; reload_state; }
	$NEED_DEPLOY && { head1 "ecs/20-deploy.sh"; ./ecs/20-deploy.sh; reload_state; NEED_AGENT_TD=false; }
	$NEED_5B && { head1 "ecs/30-model5b.sh"; ./ecs/30-model5b.sh; reload_state; NEED_AGENT_TD=false; }
	if [ ${#START[@]} -gt 0 ]; then
		head1 "start ${START[*]}"
		for s in "${START[@]}"; do
			aws ecs update-service --cluster "$CLUSTER" --service "$s" --desired-count 1 --query service.serviceName --output text
		done
		aws ecs wait services-stable --cluster "$CLUSTER" --services "${START[@]}"
	fi
	$NEED_AGENT_TD && { head1 "register the agent task definitions"; register_agents; }
	set +e
	status
}

reset() {
	local a t
	head1 "Stop agent tasks"
	for a in $AGENTS; do
		for t in $(agent_tasks "$a"); do
			aws ecs stop-task --cluster "$CLUSTER" --task "$t" --query task.taskArn --output text | sed 's|.*/|stopped |'
		done
	done
	head1 "Remove the ECS Exec policy from the agent roles"
	for a in $AGENTS; do
		aws iam delete-role-policy --role-name "${PREFIX}-$a" --policy-name ecs-exec-shell 2>/dev/null &&
			echo "removed ecs-exec-shell from ${PREFIX}-$a"
	done
	head1 "Restart the gateways"
	echo "(model 2 caches each agent's credential for 5 minutes, and caches denials too; a restart clears it)"
	for s in agentgateway agentgateway-5b; do
		aws ecs update-service --cluster "$CLUSTER" --service "$s" --desired-count 1 --force-new-deployment \
			--query service.serviceName --output text 2>/dev/null | sed 's/^/restarting /'
	done
	echo "waiting for both to be stable (2-3 minutes)..."
	aws ecs wait services-stable --cluster "$CLUSTER" --services agentgateway agentgateway-5b mock-saas
	status
}

down() {
	case "${1:-}" in
	--all) exec ./aws/99-teardown.sh ;;
	"") exec ./ecs/99-teardown.sh ;;
	*) die "down: unknown option $1 (use --all to delete everything)" ;;
	esac
}

logs() { # logs 2|5b [MIN]
	local prefix
	case "${1:-}" in 2) prefix=gateway/ ;; 5b) prefix=gateway-5b/ ;; *) die "logs: say which gateway: 2 or 5b" ;; esac
	aws logs tail "$LOG_GROUP" --log-stream-name-prefix "$prefix" --since "${2:-15}m" --format short |
		perl -ne 'next unless /route=/; my ($ts) = /^(\S+)/;
			my @m = /(route=\S+|http\.status=\d+|reason=\w+|duration=\d+ms|agent="[^"]*"|signer\.accessKeyId="[^"]*"|credential\.provider="[^"]*")/g;
			s{arn:aws:iam::\d+:role/}{} for @m; print "$ts  @m\n"'
}

trail() { # trail [MIN]
	local since
	since=$(python3 -I -c 'import datetime,sys; print((datetime.datetime.now(datetime.timezone.utc)-datetime.timedelta(minutes=int(sys.argv[1]))).strftime("%Y-%m-%dT%H:%M:%SZ"))' "${1:-60}")
	aws cloudtrail lookup-events --start-time "$since" \
		--lookup-attributes AttributeKey=EventSource,AttributeValue=credentialbroker.amazonaws.com \
		--query 'Events[].CloudTrailEvent' --output json |
		python3 -I -c '
import json, sys
events = [json.loads(e) for e in json.load(sys.stdin)]
events = [e for e in events if e["eventName"] in ("GetOAuthToken", "GetApiKey")]
if not events:
    print("none yet (CloudTrail is 5-15 minutes behind)")
for e in sorted(events, key=lambda e: e["eventTime"]):
    u = e["userIdentity"]
    who = u.get("arn", "?").split(":", 5)[-1]
    print("%s  %-13s %-12s caller=%-62s akid=%-20s vpce=%s" % (e["eventTime"], e["eventName"], e.get("errorCode") or "ok",
          who, u.get("accessKeyId", "-"), e.get("vpcEndpointId") or "-"))'
}

case "${1:-}" in
status) status; exit ;;
up) up; exit ;;
reset) reset; exit ;;
down) shift; down "$@" ;;
logs) shift; logs "$@"; exit ;;
trail) shift; trail "$@"; exit ;;
esac

# ================================================================================================ walkthrough
YES=false ALL=false SETUP=true SPEC=""
$DUMP && { set -- --yes --all --no-setup; }
for a in "$@"; do
	case "$a" in
	--yes | -y) YES=true ;;
	--all) ALL=true ;;
	--no-setup) SETUP=false ;;
	[0-9]*) SPEC=$a ;;
	*) die "unknown argument $a (see --help)" ;;
	esac
done
SEL=()
IFS=, read -r -a parts <<<"${SPEC:-1-}"
for part in "${parts[@]}"; do
	case "$part" in
	*-*) lo=${part%-*}; hi=${part#*-}; hi=${hi:-$LAST}; for ((i = lo; i <= hi; i++)); do SEL[$i]=1; done ;;
	*) SEL[$part]=1 ;;
	esac
done
want() { [ -n "${SEL[$1]:-}" ]; }
trap 'printf "\n"' INT # Ctrl-C stops the command that's running, not the walkthrough
SKIPPED=()
wrap() { fold -s -w "$W" | sed "s/^/${1:-}/"; }

finish() {
	$DUMP && return 0
	printf '\n%s━━ When you are done%s\n' "$B" "$O"
	echo "  ./walkthrough.sh reset      stop the agent tasks, restart the gateways (the starting point for another run)"
	echo "  ./walkthrough.sh down       delete the ECS deployment; ./walkthrough.sh down --all deletes everything"
	if [ ${#SKIPPED[@]} -gt 0 ]; then
		echo "  Skipped this run:"
		printf '    %s\n' "${SKIPPED[@]%%$'\n'*}"
	fi
}

ask() { # Enter = run (0), s = skip (1), q = quit
	$YES && return 0
	local r
	read -r -p "$1" r </dev/tty || r=q
	case "$r" in q | Q) finish; exit 0 ;; s | S | n | N) return 1 ;; *) return 0 ;; esac
}

# cmd VAR <<'EOF' … EOF: a command as you'd type it, into VAR
cmd() { IFS= read -r -d '' "$1"; printf -v "$1" '%s' "${!1%$'\n'}"; }

# ---- running a command as an agent -----------------------------------------------------------------------------
# ECS Exec: one task per agent (started-by agwcb-wt-AGENT) that stays up for an hour; each command is an exec
# session in it. Without the Session Manager plugin: a one-off task per command, with the command in AGENT_CMD.
SHELL_HOLD=3600 # seconds a shell task stays up
shell_task() { # shell_task AGENT -> a running shell task with at least 15 minutes left, or nothing
	# A task that stops in the middle of an ECS Exec session leaves the session hanging, so a task near the
	# end of its hour isn't reused (the longest command, 7.9, takes about 7 minutes). It stops by itself.
	local ids
	ids=$(aws ecs list-tasks --cluster "$CLUSTER" --started-by "agwcb-wt-$1" --desired-status RUNNING --query taskArns --output text 2>/dev/null)
	{ [ -z "$ids" ] || [ "$ids" = None ]; } && return 0
	aws ecs describe-tasks --cluster "$CLUSTER" --tasks $ids --query 'tasks[].[taskArn,startedAt]' --output json |
		python3 -I -c 'import datetime, json, sys
now = datetime.datetime.now(datetime.timezone.utc)
for arn, started in json.load(sys.stdin):
    if started and (now - datetime.datetime.fromisoformat(started)).total_seconds() < int(sys.argv[1]) - 900:
        print(arn.rsplit("/", 1)[1]); break' "$SHELL_HOLD"
}

start_shell() { # start_shell AGENT
	local agent=$1 t st i overrides
	t=$(shell_task "$agent")
	[ -n "$t" ] && { echo "$agent: shell task $t is running"; return 0; }
	aws iam put-role-policy --role-name "${PREFIX}-$agent" --policy-name ecs-exec-shell --policy-document \
		'{"Version":"2012-10-17","Statement":[{"Sid":"EcsExecOnly","Effect":"Allow","Action":["ssmmessages:CreateControlChannel","ssmmessages:CreateDataChannel","ssmmessages:OpenControlChannel","ssmmessages:OpenDataChannel"],"Resource":"*"}]}'
	overrides=$(python3 -I -c 'import json,sys; print(json.dumps({"containerOverrides":[{"name":"agent","environment":[{"name":"STEPS","value":""},{"name":"AGENT_HOLD","value":sys.argv[1]}]}]}))' "$SHELL_HOLD")
	t=$(aws ecs run-task --cluster "$CLUSTER" --task-definition "${PREFIX}-$agent" --launch-type FARGATE --enable-execute-command \
		--network-configuration "awsvpcConfiguration={subnets=[${ECS_SUBNETS}],securityGroups=[${ECS_SG_AGENTS}],assignPublicIp=ENABLED}" \
		--overrides "$overrides" --started-by "agwcb-wt-$agent" --tags "key=${PROJECT_TAG_KEY},value=${PROJECT_TAG_VALUE}" \
		--query 'tasks[0].taskArn' --output text | sed 's|.*/||')
	printf '%s: started shell task %s (stops by itself after %s min); waiting for ECS Exec ' "$agent" "$t" "$((SHELL_HOLD / 60))"
	for i in $(seq 1 60); do
		st=$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$t" \
			--query 'tasks[0].containers[0].managedAgents[?name==`ExecuteCommandAgent`].lastStatus | [0]' --output text)
		[ "$st" = RUNNING ] && { echo " ready"; return 0; }
		printf .; sleep 5
	done
	echo " $st"; return 1
}

start_shells() { local a; for a in $AGENTS; do start_shell "$a"; done; }

as_agent() { # as_agent AGENT COMMAND
	local agent=$1 snippet=$2 t b64 overrides rc out i
	if $EXEC; then
		t=$(shell_task "$agent")
		[ -z "$t" ] && { start_shell "$agent" || return 1; t=$(shell_task "$agent"); }
		b64=$(printf '%s\n' "$snippet" | base64 | tr -d '\n')
		# The plugin ends the session as soon as its input reaches EOF, so give it an input that stays open
		# and sends nothing (a sleep), and stop that when the command is done. Its own messages are dropped:
		# everything up to "Starting session…", and "Exiting session…" with the blank lines before it.
		local hold holdpid
		exec {hold}< <(exec sleep 3600 2>/dev/null)
		holdpid=$!
		aws ecs execute-command --cluster "$CLUSTER" --task "$t" --container agent --interactive \
			--command "bash -c '. /tmp/agent-env.sh; . /tmp/agent-lib.sh; echo $b64 | base64 -d >/tmp/wt-cmd.sh; . /tmp/wt-cmd.sh'" \
			<&"$hold" 2>&1 | tr -d '\r' | awk '
			!started { if (/^Starting session with SessionId/) started = 1; else if (NF && !/Session Manager plugin was installed/) print; next }
			/^Exiting session with sessionId/ { exit }
			/^$/ { blanks++; next }
			{ while (blanks > 0) { print ""; blanks-- } print; fflush() }'
		exec {hold}<&-
		kill "$holdpid" 2>/dev/null
		return 0
	fi
	overrides=$(python3 -I -c 'import json,sys; print(json.dumps({"containerOverrides":[{"name":"agent",
		"environment":[{"name":"STEPS","value":""},{"name":"AGENT_CMD","value":sys.argv[1]}]}]}))' "$snippet")
	t=$(aws ecs run-task --cluster "$CLUSTER" --task-definition "${PREFIX}-$agent" --launch-type FARGATE \
		--network-configuration "awsvpcConfiguration={subnets=[${ECS_SUBNETS}],securityGroups=[${ECS_SG_AGENTS}],assignPublicIp=ENABLED}" \
		--overrides "$overrides" --started-by agwcb-wt-cmd --tags "key=${PROJECT_TAG_KEY},value=${PROJECT_TAG_VALUE}" \
		--query 'tasks[0].taskArn' --output text | sed 's|.*/||')
	[ -z "$t" ] || [ "$t" = None ] && return 1
	printf '      %s(one-off %s task %s, about a minute)%s\n' "$D" "$agent" "$t" "$O"
	aws ecs wait tasks-stopped --cluster "$CLUSTER" --tasks "$t" || return 130
	for i in 1 2 3 4 5; do # CloudWatch can lag the task's stop by a few seconds
		out=$(aws logs get-log-events --log-group-name "$LOG_GROUP" --log-stream-name "agent/agent/$t" --start-from-head \
			--query 'events[].message' --output json 2>/dev/null | jq -r '.[]' 2>/dev/null)
		[ -n "$out" ] && break
		sleep 3
	done
	printf '%s\n' "$out"
	rc=$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$t" --query 'tasks[0].containers[0].exitCode' --output text)
	[ "$rc" = 0 ] || [ "$rc" = None ] || return "$rc"
}

# run TITLE CMD [LOOK] [LONG] [WHERE]
#   TITLE  what this command shows, in a few words
#   CMD    the command, as you'd type it
#   LOOK   what to look for in the output (one line per line)
#   LONG   "≈2 min, …": a long command; --yes skips it unless --all
#   WHERE  empty: runs on the laptop, from this directory. An agent name: runs in that agent's task.
#          fn:NAME: runs the shell function NAME instead (CMD is what it does, for display).
N=0
run() {
	local title=$1 cmd=$2 look=${3:-} long=${4:-} where=${5:-} rc
	N=$((N + 1))
	$DUMP && { printf '%s.%s\t%s\n' "$CUR" "$N" "$(printf '%s' "$cmd" | base64 | tr -d '\n')"; return 0; }
	printf '\n %s%s.%s  %s%s%s\n' "$B" "$CUR" "$N" "$title" "${long:+  ${Y}⏱ $long}" "$O"
	case $where in "" | fn:*) ;; *) printf '      %s[in %s'"'"'s task]%s\n' "$Y" "$where" "$O" ;; esac
	sed "s/^/      ${C}\$ /;2,\$s/\\\$ /  /;s/\$/${O}/" <<<"$cmd"
	[ -n "$look" ] && sed "1s/^/      ${D}look for: /;2,\$s/^/      ${D}          /;s/\$/${O}/" <<<"$look"
	if [ -n "$long" ] && $YES && ! $ALL; then echo "      ${Y}skipped (--all runs it)${O}"; SKIPPED+=("$CUR.$N $title"); return 1; fi
	ask "      [Enter] run · s skip · q quit " || { SKIPPED+=("$CUR.$N $title"); return 1; }
	echo
	case $where in "") bash -c "$cmd" ;; fn:*) ${where#fn:} ;; *) as_agent "$where" "$cmd" ;; esac
	rc=$?
	[ $rc -ne 0 ] && [ $rc -ne 130 ] && echo "      ${Y}(exit $rc)${O}"
	return 0
}

step() {
	CUR=$1 N=0
	$DUMP && return 0
	local t="Step $1: ${TITLES[$1]}"
	[ "$1" = 0 ] && t=${TITLES[0]}
	printf '\n\n%s━━ %s %s%s\n' "$B" "$t" "$(printf '━%.0s' $(seq 1 $((W - ${#t}))))" "$O"
	echo "$2" | wrap " "
	local ref="Step $1"; [ "$1" = 0 ] && ref="Running it"
	printf ' %sMore: docs/walkthrough.md → "%s"%s\n' "$D" "$ref" "$O"
}
section() { $DUMP && return 0; printf '\n %s── %s%s\n' "$B" "$1" "$O"; }
note() { $DUMP && return 0; echo "$1" | wrap "      "; }
console() { # console "Where|What" lines: where to look in the AWS console (us-west-2)
	$DUMP && return 0
	printf '\n %s── In the AWS console%s (%s)\n' "$B" "$O" "$AWS_REGION"
	while IFS='|' read -r where what; do
		[ -z "$where" ] && continue
		printf '      %s%s%s\n' "$C" "$where" "$O"
		echo "$what" | wrap "        "
	done <<<"$1"
	$YES && return 0
	local r; read -r -p "      [Enter] next step · q quit " r </dev/tty; [ "${r:-}" = q ] && { finish; exit 0; }
	return 0
}

if $DUMP; then :
elif $EXEC; then
	printf '%sAgent commands run over ECS Exec, in one shell task per agent.%s\n' "$D" "$O"
else
	printf '%sAgent commands run as one-off tasks (about a minute each). With the Session Manager plugin they run in a shell\ntask instead, in seconds: brew install --cask session-manager-plugin%s\n' "$D" "$O"
fi

# ================================================================================================ Before you start
if $SETUP; then
	step 0 "Check that everything is deployed and running, and create or start what isn't. With everything up, this only checks (≈30 s)."
	run "Check, and fix what is missing" "./walkthrough.sh up" "✓ on every line, then Ready.
(from nothing, up runs aws/10-iam.sh … ecs/30-model5b.sh: ≈15 min)"
	if $EXEC; then
		cmd X <<'EOF'
# for each agent (start_shell in walkthrough.sh; ./ecs/agent-shell.sh does the same and opens the shell):
aws iam put-role-policy --role-name agwcb-$AGENT --policy-name ecs-exec-shell ...   # ssmmessages:* only, for ECS Exec
aws ecs run-task --cluster agwcb --task-definition agwcb-$AGENT --enable-execute-command --started-by agwcb-wt-$AGENT \
  --overrides '{..."environment":[{"name":"STEPS","value":""},{"name":"AGENT_HOLD","value":"3600"}]}' ...   # agents' security group
EOF
		run "Start a shell task for each agent (ECS Exec)" "$X" \
			"each agent: started shell task <id> … ready (or: shell task <id> is running)
the agent roles now also have ecs-exec-shell (reset removes it)" "" fn:start_shells
	fi
fi

# ================================================================================================ Step 1
if want 1; then
	step 1 "Two agents, research-agent and billing-agent, each an IAM role. Two credentials in Credential Broker: an OAuth client for the orders API and an API key for the search API. Each provider carries a tag agent=<the one agent allowed to use it>. Both models decide access by comparing that tag with the caller's agent tag (README: \"AWS IAM concepts used here\")."
	cmd X <<'EOF'
for a in research-agent billing-agent; do
  echo "agwcb-$a"
  echo "  policies: $(aws iam list-role-policies --role-name agwcb-$a --query PolicyNames --output text | tr '\t' ' ')"
  echo "  tags:     $(aws iam list-role-tags --role-name agwcb-$a --query 'Tags[].[Key,Value]' --output text | tr '\t' '=' | tr '\n' ' ')"
done
EOF
	run "The agent roles: their policies and tags" "$X" \
		"agent-identity-jwt: lets the role mint its identity token (both models)
broker-via-gateway-endpoint, and the tag agent=agwcb-<agent>: added for model 5b
ecs-exec-shell: only while ECS Exec shell tasks are in use"
	run "What agent-identity-jwt allows" \
		"aws iam get-role-policy --role-name agwcb-billing-agent --policy-name agent-identity-jwt --query PolicyDocument.Statement" \
		"sts:GetWebIdentityToken only, and only for the audience agentgateway (sts:IdentityTokenAudience)"
	cmd X <<'EOF'
for p in "$ORDERS_PROVIDER_ARN" "$SEARCH_PROVIDER_ARN"; do
  echo "${p##*/}: $(aws credentialbroker-control list-tags-for-resource --resource-arn "$p" --output json | jq -c .)"
done
EOF
	run "The two providers and their agent tags" "$X" \
		"the orders provider: agent=agwcb-billing-agent
the search provider: agent=agwcb-research-agent"
	console "IAM → Roles → agwcb-billing-agent|Permissions (the inline policies) and Tags"
fi

# ================================================================================================ Step 2
if want 2; then
	step 2 "An agent proves who it is with a JWT that AWS signs: sts:GetWebIdentityToken, audience agentgateway. AWS sets sub to the role that asked, so an agent can only get a token that names itself. The token grants nothing in AWS. In the agent's task: jwt mints a token, claims decodes it, http is curl that also prints the status, redact hides tokens and keys."
	run "Who the task is" "aws sts get-caller-identity --query Arn --output text" \
		"assumed-role/agwcb-billing-agent/<task id>: the task role is the agent's identity; nothing was passed in" "" billing-agent
	run "What the agent holds: temporary credentials for its own role" \
		"aws configure export-credentials --format env | sed -E 's/(SECRET_ACCESS_KEY|SESSION_TOKEN)=.*/\\1=<hidden>/'" \
		"AWS_ACCESS_KEY_ID=ASIA…: a role session, from the task role. In model 2 they can only mint the JWT." "" billing-agent
	run "Mint the identity token and read it" "jwt | claims" \
		"sub: arn:aws:iam::<account>:role/agwcb-billing-agent · aud: agentgateway · iss: the account's outbound-federation issuer
exp: 5 minutes · under https://sts.amazonaws.com/: account, org, source region, and principal_tags (the role's tags)" "" billing-agent
fi

# ================================================================================================ Step 3
if want 3; then
	step 3 "The agent sends only its JWT. The gateway (agentgateway, task role agwcb-gateway) validates it, and if the route allows this agent, assumes agwcb-credbroker-access with the session tag agent=<agent> and the session name <agent>, calls Credential Broker, and puts the credential on the upstream request. IAM checks the provider's agent tag against the session's. The agent never sees the credential."
	run "billing-agent calls the orders API" 'http -H "Authorization: Bearer $(jwt)" $GW/orders | redact' \
		"HTTP 200 from the mock orders API: authenticated_as_oauth_client, scope orders/read
the gateway fetched a Cognito access token through the broker and sent it; the agent only sent its JWT" "" billing-agent
	run "research-agent calls the search API" 'http -H "Authorization: Bearer $(jwt)" $GW/search | redact' \
		"HTTP 200 from the mock search API: the gateway fetched the API key and sent it as x-api-key" "" research-agent
	run "How the gateway does it: the orders route" \
		"sed -n '/- name: orders\$/,/- name: search\$/p' local/gateway.yaml.tmpl | sed -n '/extAuthz:/,/authorization:\$/p'" \
		"condition: only billing-agent's JWT triggers the broker call
assumeRole: roleArn agwcb-credbroker-access, sessionName and the agent tag from x-agwcb-agent
x-agwcb-agent: set by the gateway from jwt.sub; includeRequestHeaders passes none of the agent's headers
cache: the token is reused for 5 minutes per agent"
	cmd X <<'EOF'
aws iam get-role --role-name agwcb-credbroker-access --query 'Role.AssumeRolePolicyDocument.Statement[0].{who:Principal.AWS,actions:Action,condition:Condition}'
aws iam get-role-policy --role-name agwcb-credbroker-access --policy-name credbroker-abac --query 'PolicyDocument.Statement[0].{actions:Action,condition:Condition}'
EOF
	run "The role the gateway assumes: who may assume it, and what it may do" "$X" \
		"trust: only agwcb-gateway, only with an agent tag (aws:TagKeys = agent, value agwcb-*)
permissions: GetOAuthToken and GetApiKey where aws:ResourceTag/agent = \${aws:PrincipalTag/agent}"
	run "The gateway's access log" "./walkthrough.sh logs 2 15" \
		"route=default/orders http.status=200 … agent=\"agwcb-billing-agent\" credential.provider=\"agwcb-orders-oauth\"
route=default/search … agent=\"agwcb-research-agent\" … agwcb-search-apikey. No credential is ever logged."
	console "IAM → Roles → agwcb-credbroker-access|Trust relationships (the gateway, with an agent tag) and Permissions (credbroker-abac)
CloudWatch → Log groups → /ecs/agwcb|gateway/… streams: the access log above"
fi

# ================================================================================================ Step 4
if want 4; then
	step 4 "Model 2 has two checks: the gateway's allow list per route, and IAM's tag check on every broker call. Then try going around the gateway."
	run "research-agent asks for the orders API" 'http -H "Authorization: Bearer $(jwt)" $GW/orders' \
		"HTTP 403 authorization failed: the gateway's allow list. The broker is never called." "" research-agent
	run "A route with no allow list: IAM still decides" 'http -H "Authorization: Bearer $(jwt)" $GW/misconfigured/orders | redact' \
		"HTTP 403: User: …assumed-role/agwcb-credbroker-access/agwcb-research-agent is not authorized (the broker's error)
the gateway called the broker, tagged agent=agwcb-research-agent, and the orders provider is tagged for billing-agent" "" research-agent
	run "The same route as billing-agent" 'http -H "Authorization: Bearer $(jwt)" $GW/misconfigured/orders | redact' \
		"HTTP 200: the tags match" "" billing-agent
	run "No identity token" 'http $GW/orders' "authentication failed, HTTP 401 from the gateway" "" billing-agent
	run "Go around the gateway, straight to the API" 'http -m 5 $SAAS/orders' \
		"timeout, HTTP 000: the API's security group admits only the gateways (with no credential it would be a 401 anyway)" "" billing-agent
	cmd X <<'EOF'
aws credentialbroker get-o-auth-token --credential-provider-arn "$ORDERS_PROVIDER_ARN" --grant-type CLIENT_CREDENTIALS --scopes orders/read 2>&1 | redact
EOF
	run "Call Credential Broker yourself, with the agent's own role" "$X" \
		"AccessDeniedException: the agent role may call the broker only through model 5b's endpoint, and this is the public one" "" billing-agent
	run "IAM alone, without the gateway (assumes the roles from your laptop)" "./aws/40-verify-iam.sh" \
		"PASS on every line: the gateway role can't call the broker or assume credbroker-access without an agent tag;
credbroker-access tagged for one agent gets only that agent's provider; agent roles get neither" "≈30 s"
fi

# ================================================================================================ Step 5
if want 5; then
	step 5 "In model 5b the gateway (agentgateway-5b) has no AWS identity at all. The agent's own role may call the broker for its own providers, but only through a private broker endpoint (a VPC endpoint) that only agentgateway-5b can reach. So the agent signs the broker request and the gateway sends it: neither can get a credential alone."
	cmd X <<'EOF'
for f in gateway gateway-5b; do
  echo "agwcb-$f task role: $(aws ecs describe-task-definition --task-definition agwcb-$f --query 'taskDefinition.taskRoleArn || `none: no AWS credentials`' --output text)"
done
EOF
	run "The two gateways' task roles" "$X" \
		"agwcb-gateway: …role/agwcb-gateway (model 2)
agwcb-gateway-5b: none"
	run "The agent role's broker permission" \
		"aws iam get-role-policy --role-name agwcb-billing-agent --policy-name broker-via-gateway-endpoint --query 'PolicyDocument.Statement[0].{actions:Action,condition:Condition}'" \
		"aws:ResourceTag/agent = \${aws:PrincipalTag/agent}: the role's own tag, agent=agwcb-billing-agent (same check as model 2)
aws:SourceVpce = the endpoint: only requests that come through it"
	cmd X <<'EOF'
aws ec2 describe-vpc-endpoints --vpc-endpoint-ids "$CB_VPCE_ID" --query 'VpcEndpoints[0].{state:State,privateDns:PrivateDnsEnabled,securityGroups:Groups[].GroupName,dns:DnsEntries[0].DnsName}'
aws ec2 describe-security-groups --group-ids "$ECS_SG_CB_VPCE" --query 'SecurityGroups[0].IpPermissions[].{port:FromPort,from:UserIdGroupPairs[].GroupId}'
echo "agentgateway-5b's security group: $ECS_SG_GATEWAY_5B   the agents': $ECS_SG_AGENTS"
EOF
	run "The endpoint, and who can reach it" "$X" \
		"privateDns false: nothing else in the VPC changes path
port 443 open only to agentgateway-5b's security group, not the agents'"
	run "How the gateway does it: the orders route" "sed -n '/- name: orders\$/,/- name: search\$/p' ecs/gateway-5b.yaml.tmpl" \
		"condition: billing-agent's JWT, and the signed body (x-agent-amz-body) is exactly this route's request (provider, grant type, scopes)
host: the endpoint · addRequestHeaders: copies the agent's signature headers · body: the agent's own bytes
no backendAuth.aws: the gateway signs nothing · no cache: every request needs a fresh signature"
	console "ECS → Task definitions → agwcb-gateway-5b → JSON|No taskRoleArn
VPC → Endpoints → agwcb-cb-vpce|Security group agwcb-cb-vpce; private DNS off"
fi

# ================================================================================================ Step 6
if want 6; then
	step 6 "The agent builds the broker request for the route, signs it with its role's credentials for the endpoint's host name, and sends the gateway its JWT, the signature headers and the body. In the task: broker_req gives the request a route allows, sign_headers signs it (a small standard-library signer), sdk_headers does the same with a normal boto3 call that is never sent."
	run "The broker request the orders route allows" "broker_req /orders" \
		"/oauth2/token {\"credentialProviderArn\":\"…orders…\",\"grantType\":\"CLIENT_CREDENTIALS\",\"scopes\":[\"orders/read\"]}" "" billing-agent
	cmd X <<'EOF'
read -r P B <<<"$(broker_req /orders)"
sign_headers "$P" "$B" | sed -E 's/(security-token: .{20}).*/\1…/'
EOF
	run "Sign it: the four headers the agent sends the gateway" "$X" \
		"x-agent-amz-date, x-agent-amz-security-token (useless without the secret key, which stays in the task)
x-agent-amz-authorization: AWS4-HMAC-SHA256 Credential=ASIA…/…/credentialbroker/aws4_request, SignedHeaders=…, Signature=…
x-agent-amz-body: the signed bytes, base64" "" billing-agent
	cmd X <<'EOF'
read -r P B <<<"$(broker_req /orders)"
sign_headers "$P" "$B" | http -H @- -H "Authorization: Bearer $(jwt)" $GW5B/orders | redact
EOF
	run "Call the orders API through agentgateway-5b" "$X" \
		"HTTP 200: the gateway checked the body, sent the agent's signed request to the endpoint, and IAM evaluated the agent's own role" "" billing-agent
	cmd X <<'EOF'
read -r P B <<<"$(broker_req /orders)"
sdk_headers "$P" "$B" >/tmp/sig-sdk && echo "body boto3 signed: $(sed -n 's/^x-agent-amz-body: //p' /tmp/sig-sdk | base64 -d)"
http -H @/tmp/sig-sdk -H "Authorization: Bearer $(jwt)" $GW5B/orders | redact
EOF
	run "The same with the stock AWS SDK (boto3)" "$X" \
		"body boto3 signed: {\"credentialProviderArn\": \"…\", \"grantType\": …}: boto3's spacing, different bytes, same request
HTTP 200: the gateway checks the fields, not the bytes (D25)" "≈1–2 min: installs Python 3.12 and boto3 in the task" billing-agent
	cmd X <<'EOF'
read -r P B <<<"$(broker_req /search)"
sign_headers "$P" "$B" | http -H @- -H "Authorization: Bearer $(jwt)" $GW5B/search | redact
EOF
	run "research-agent, the search API" "$X" "HTTP 200" "" research-agent
	run "The gateway's access log" "./walkthrough.sh logs 5b 15" \
		"route=default/orders http.status=200 … agent=\"agwcb-billing-agent\" signer.accessKeyId=\"ASIA…\": the agent's own key id (CloudTrail shows the same, step 8)"
fi

# ================================================================================================ Step 7
if want 7; then
	step 7 "The gateway checks the JWT, the route's allow list, and the signed body. The broker checks the signature. IAM checks the agent's tag and that the call came through the endpoint. Try each one."
	cmd X <<'EOF'
http -H "Authorization: Bearer $(jwt)" $GW5B/orders
read -r P B <<<"$(broker_req /orders)"
http -H "Authorization: Bearer $(jwt)" -H "x-agent-amz-body: $(printf '%s' "$B" | base64 -w0)" $GW5B/orders
EOF
	run "A JWT and no signature" "$X" \
		"first: HTTP 403 authorization failed (the gateway: no body to check, no broker call)
second, with the body: HTTP 403 Missing Authentication Token (the broker: the gateway has nothing to sign with)" "" billing-agent
	cmd X <<'EOF'
read -r P B <<<"$(broker_req /orders)"
sign_headers "$P" "${B/orders\/read/orders\/write}" | http -H @- -H "Authorization: Bearer $(jwt)" $GW5B/orders
EOF
	run "Ask for more than the route allows (a valid signature over scope orders/write)" "$X" \
		"HTTP 403 authorization failed: the gateway's body check; no broker call" "" billing-agent
	cmd X <<'EOF'
read -r P B <<<"$(broker_req /orders)"
S=$(python3 -c 'import json,os; print(json.loads(os.environ["BODY_SEARCH"])["credentialProviderArn"])')
DUP="{\"credentialProviderArn\":\"$S\",${B#\{}"; echo "$DUP"
sign_headers "$P" "$DUP" | http -H @- -H "Authorization: Bearer $(jwt)" $GW5B/orders
EOF
	run "Smuggle in another provider with a duplicate key" "$X" \
		"HTTP 403 authorization failed: the gateway's parser keeps the last key, the broker might read the first; the length check catches it" "" billing-agent
	cmd X <<'EOF'
read -r P B <<<"$(broker_req /orders)"
sign_headers "$P" "${B/orders\/read/orders\/write}" "$B" | http -H @- -H "Authorization: Bearer $(jwt)" $GW5B/orders
EOF
	run "Send one body, sign another (what a gateway that changed the body would produce)" "$X" \
		"HTTP 403 \"The request signature we calculated does not match…\": the broker" "" billing-agent
	cmd X <<'EOF'
read -r P B <<<"$(broker_req /orders)"
sign_headers "$P" "$B" | http -H @- -H "Authorization: Bearer $(jwt)" $GW5B/orders
EOF
	run "research-agent signs the orders request" "$X" \
		"HTTP 403 authorization failed: the gateway's allow list (the JWT says research-agent)" "" research-agent
	cmd X <<'EOF'
read -r P B <<<"$(broker_req /orders)"
sign_headers "$P" "$B" | http -H @- -H "Authorization: Bearer $(jwt)" $GW5B/misconfigured/orders
EOF
	run "…on the route with no checks: IAM still decides" "$X" \
		"HTTP 403: User: …assumed-role/agwcb-research-agent/<task id> is not authorized: the agent's own role, its own tag" "" research-agent
	cmd X <<'EOF'
read -r P B <<<"$(broker_req /orders)"
sign_headers "$P" "$B" | grep -v '^x-agent-amz-body' | sed -e 's/^x-agent-amz-authorization/authorization/' -e 's/^x-agent-amz-/x-amz-/' |
  http -m 10 -X POST -H @- -H 'content-type: application/json' -H 'user-agent: agent' --data-binary "$B" "https://$CB_VPCE_DNS$P" | redact
EOF
	run "Skip the gateway: send the signed request to the endpoint yourself" "$X" \
		"timeout, HTTP 000: the endpoint admits only agentgateway-5b. This is the weak spot: the control is the network." "" billing-agent
	cmd X <<'EOF'
aws credentialbroker get-o-auth-token --credential-provider-arn "$ORDERS_PROVIDER_ARN" --grant-type CLIENT_CREDENTIALS --scopes orders/read 2>&1 | redact
EOF
	run "Skip the gateway: the public broker endpoint" "$X" \
		"AccessDeniedException: the call didn't come through the endpoint (aws:SourceVpce)" "" billing-agent
	cmd X <<'EOF'
read -r P B <<<"$(broker_req /orders)"; sign_headers "$P" "$B" >/tmp/sig-replay
for m in 0 1 2 3 4 5 6; do
  printf '%d min: ' $m
  curl -s -o /dev/null -w '%{http_code}\n' -H @/tmp/sig-replay -H "Authorization: Bearer $(jwt)" $GW5B/orders
  [ $m -lt 6 ] && sleep 60
done
EOF
	run "Replay: how long one signature stays usable" "$X" \
		"200 for about 5 minutes, then 403: anyone who captures a signed request has that long, for that provider and scope" \
		"≈7 min" billing-agent
fi

# ================================================================================================ Step 8
if want 8; then
	step 8 "The gateway logs which agent called and what happened, never the credential. CloudTrail is AWS's own record: in model 2 every broker call is the gateway's assumed role, named after the agent; in model 5b it is the agent's own role session, through the endpoint. CloudTrail is 5–15 minutes behind."
	run "Model 2 gateway, last hour" "./walkthrough.sh logs 2 60" \
		"one line per request: route, status, agent, credential.provider; reason=Authorization for allow-list refusals"
	run "Model 5b gateway, last hour" "./walkthrough.sh logs 5b 60" \
		"the same, plus signer.accessKeyId: the key id in the agent's signature"
	run "Credential Broker calls in CloudTrail, last hour" "./walkthrough.sh trail 60" \
		"model 2: caller=assumed-role/agwcb-credbroker-access/agwcb-<agent>, vpce=- (the gateway, from the public endpoint)
model 5b: caller=assumed-role/agwcb-<agent>/<task id>, vpce=vpce-… (the agent itself, through the endpoint)
model 5b's akid = the signer.accessKeyId in 8.2's log line for the same request
AccessDenied rows: research-agent on the unchecked routes, and the public-endpoint attempts
…/gw-verify and …/<agent>-verify rows: step 4.7's IAM check, from your laptop
not there: the direct-to-endpoint attempt (it never reached AWS) and the gateway's own refusals"
	console "CloudTrail → Event history|Lookup attribute Event source = credentialbroker.amazonaws.com; open an event: userIdentity, vpcEndpointId"
fi

finish
