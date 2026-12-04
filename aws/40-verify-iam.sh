#!/usr/bin/env bash
# Checks the model 2 IAM design with the CLI only, before agentgateway is involved.
# Never prints a credential: OAuth tokens are shown as decoded claims, API keys as length only.
set -uo pipefail
. "$(dirname "$0")/env.sh"

assume() { # assume ROLE_ARN SESSION [TAGS...] -> prints env exports
	local arn=$1 name=$2; shift 2
	local tagargs=()
	[ $# -gt 0 ] && tagargs=(--tags "$@")
	aws sts assume-role --role-arn "$arn" --role-session-name "$name" "${tagargs[@]}" \
		--query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text |
		awk '{printf "export AWS_ACCESS_KEY_ID=%s AWS_SECRET_ACCESS_KEY=%s AWS_SESSION_TOKEN=%s\n",$1,$2,$3}'
}
keylen() { python3 -I -c 'import sys,json;print("apiKey length",len(json.load(sys.stdin)["apiKey"]))'; }
expiresat() { python3 -I -c 'import sys,json;print("expiresAt",json.load(sys.stdin).get("expiresAt"))'; }
claims() { python3 -I -c 'import sys,json,base64;p=sys.stdin.read().strip().split(".")[1];print(json.dumps({k:v for k,v in json.loads(base64.urlsafe_b64decode(p+"="*(-len(p)%4))).items() if k in("iss","client_id","scope","sub","aud","exp")}))'; }
result() { # result LABEL EXPECT(ok|deny) CMD...
	local label=$1 expect=$2; shift 2
	local out rc
	out=$("$@" 2>&1); rc=$?
	local got=ok; [ $rc -ne 0 ] && got=deny
	local mark=PASS; [ "$got" != "$expect" ] && mark=FAIL
	printf '%-4s %-62s expected=%-4s got=%-4s %s\n' "$mark" "$label" "$expect" "$got" \
		"$(echo "$out" | grep -oE '\((AccessDenied[A-Za-z]*|[A-Za-z]+Exception)\)' | head -1)"
	[ "$got" = ok ] && [ -n "${SHOW:-}" ] && echo "     -> $(echo "$out" | $SHOW)"
}

ACCT=arn:aws:iam::${ACCOUNT_ID}:role
echo "== as gateway role (${GATEWAY_ROLE})"
eval "$(assume "$ACCT/$GATEWAY_ROLE" gw-verify)"
result "gateway: GetApiKey directly (no broker perms)" deny \
	aws credentialbroker get-api-key --credential-provider-arn "$SEARCH_PROVIDER_ARN"
result "gateway: assume credbroker-access WITHOUT agent tag" deny \
	aws sts assume-role --role-arn "$ACCT/$BROKER_ACCESS_ROLE" --role-session-name x
result "gateway: assume credbroker-access with non-agwcb tag" deny \
	aws sts assume-role --role-arn "$ACCT/$BROKER_ACCESS_ROLE" --role-session-name x --tags Key=agent,Value=evil

for agent in research-agent billing-agent; do
	(
		eval "$(assume "$ACCT/$BROKER_ACCESS_ROLE" "${PREFIX}-${agent}" Key=agent,Value=${PREFIX}-${agent})"
		echo "== as credbroker-access tagged agent=${PREFIX}-${agent}"
		exp_search=deny exp_orders=deny
		[ $agent = research-agent ] && exp_search=ok
		[ $agent = billing-agent ] && exp_orders=ok
		SHOW=keylen \
			result "GetApiKey   search provider" $exp_search \
			aws credentialbroker get-api-key --credential-provider-arn "$SEARCH_PROVIDER_ARN" --output json
		SHOW=expiresat \
			result "GetOAuthToken orders provider (expiresAt shown)" $exp_orders \
			aws credentialbroker get-o-auth-token --credential-provider-arn "$ORDERS_PROVIDER_ARN" \
			--grant-type CLIENT_CREDENTIALS --scopes orders/read --output json
		if [ $exp_orders = ok ]; then
			echo "     -> orders token claims: $(aws credentialbroker get-o-auth-token --credential-provider-arn "$ORDERS_PROVIDER_ARN" \
				--grant-type CLIENT_CREDENTIALS --scopes orders/read --query accessToken --output text | claims)"
		fi
	)
done
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN

for agent in research-agent billing-agent; do
	(
		echo "== as agent role ${PREFIX}-${agent}"
		eval "$(assume "$ACCT/${PREFIX}-${agent}" "${agent}-verify")"
		result "agent: GetApiKey directly" deny \
			aws credentialbroker get-api-key --credential-provider-arn "$SEARCH_PROVIDER_ARN"
		result "agent: GetOAuthToken directly" deny \
			aws credentialbroker get-o-auth-token --credential-provider-arn "$ORDERS_PROVIDER_ARN" --grant-type CLIENT_CREDENTIALS
		result "agent: assume credbroker-access" deny \
			aws sts assume-role --role-arn "$ACCT/$BROKER_ACCESS_ROLE" --role-session-name x --tags Key=agent,Value=${PREFIX}-${agent}
		result "agent: identity JWT aud=sts.amazonaws.com" deny \
			aws sts get-web-identity-token --audience sts.amazonaws.com --signing-algorithm ES384
		SHOW=claims result "agent: identity JWT aud=${AGENT_JWT_AUDIENCE}" ok \
			aws sts get-web-identity-token --audience "$AGENT_JWT_AUDIENCE" --signing-algorithm ES384 \
			--duration-seconds 60 --query WebIdentityToken --output text
	)
done
