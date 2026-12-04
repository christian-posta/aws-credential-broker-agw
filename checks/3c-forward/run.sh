#!/usr/bin/env bash
# Phase 3c check C6: can stock agentgateway 1.7 forward an agent's SigV4 signature to Credential Broker?
#
#   - Starts a throwaway agentgateway (port 3301) with NO AWS credentials. Its extAuthz callout copies
#     x-agent-amz-{date,security-token,authorization} from the agent's request into the broker call and
#     sends a body the gateway pins (gateway.yaml.tmpl).
#   - A throwaway role agwcb-p3c-check3 plays the agent: GetOAuthToken on the orders provider.
#   - Three calls:
#       signed for Host without port, same body     -> expect 200 from the mock SaaS (token injected)
#       signed for Host with :443                   -> expect signature mismatch
#       signed over a different body (orders/write) -> expect signature mismatch (gateway can't alter it)
#   Needs the local compose stack (network local_default, mock-saas). Cleans up the role; stops the container.
set -uo pipefail
S=$(cd "$(dirname "$0")" && pwd); D=$(cd "$S/../.." && pwd)
. "$D/aws/env.sh"
ROLE=${PREFIX}-p3c-check3; HOST=credentialbroker.${AWS_REGION}.api.aws
WORK=$S/generated; mkdir -p "$WORK"
python3 -I -c 'import json,sys; print(json.dumps({"credentialProviderArn":sys.argv[1],"grantType":"CLIENT_CREDENTIALS","scopes":["orders/read"]},separators=(",",":")),end="")' "$ORDERS_PROVIDER_ARN" >"$WORK/body.json"
sed 's#orders/read#orders/write#' "$WORK/body.json" >"$WORK/body-tampered.json"
python3 -I -c 'import os,sys,string; print(string.Template(open(sys.argv[1]).read()).substitute(os.environ), end="")' "$S/gateway.yaml.tmpl" >"$WORK/gateway.yaml"

docker run -d --rm --name agwcb-c6-check --network local_default -p 3301:3000 -v "$WORK/gateway.yaml:/c.yaml:ro" \
	cr.agentgateway.dev/agentgateway:v1.7.0 -f /c.yaml >/dev/null
trap 'docker stop agwcb-c6-check >/dev/null 2>&1; aws iam delete-role-policy --role-name $ROLE --policy-name p >/dev/null 2>&1; aws iam delete-role --role-name $ROLE >/dev/null 2>&1 && echo "deleted $ROLE"' EXIT

aws iam create-role --role-name $ROLE --tags Key=$PROJECT_TAG_KEY,Value=$PROJECT_TAG_VALUE --assume-role-policy-document "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Principal\":{\"AWS\":\"arn:aws:iam::${ACCOUNT_ID}:root\"},\"Action\":\"sts:AssumeRole\",\"Condition\":{\"ArnLike\":{\"aws:PrincipalArn\":\"${OPERATOR_ROLE_PATTERN}\"}}}]}" >/dev/null
aws iam put-role-policy --role-name $ROLE --policy-name p --policy-document "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":\"credentialbroker:GetOAuthToken\",\"Resource\":\"${ORDERS_PROVIDER_ARN}\"},{\"Effect\":\"Allow\",\"Action\":[\"secretsmanager:GetSecretValue\",\"secretsmanager:DescribeSecret\"],\"Resource\":\"arn:aws:secretsmanager:${AWS_REGION}:${ACCOUNT_ID}:secret:credentialbroker!*\",\"Condition\":{\"ForAnyValue:StringEquals\":{\"aws:CalledVia\":[\"credentialbroker.amazonaws.com\"]}}}]}"
sleep 20
read -r AK SK ST <<<"$(aws sts assume-role --role-arn arn:aws:iam::${ACCOUNT_ID}:role/$ROLE --role-session-name agent-signer --duration-seconds 900 --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text)"
call() { # call SIGNED_HOST BODY_FILE LABEL
	local h; h=$(AWS_ACCESS_KEY_ID=$AK AWS_SECRET_ACCESS_KEY=$SK AWS_SESSION_TOKEN=$ST python3 -I "$D/ecs/sigv4_sign.py" POST "$1" /oauth2/token credentialbroker "$AWS_REGION" <"$2")
	python3 -I -c 'import json,sys; h=json.loads(sys.argv[1]); print("x-agent-amz-date: %s\nx-agent-amz-security-token: %s\nx-agent-amz-authorization: %s" % (h["x-amz-date"], h["x-amz-security-token"], h["authorization"]))' "$h" |
		curl -sS -m 20 -H @- -w ' <HTTP %{http_code}>' http://localhost:3301/orders | cut -c1-300 | sed "s/^/  $3: /"; echo
}
call "$HOST" "$WORK/body.json" "signed for '$HOST', same body"
call "$HOST:443" "$WORK/body.json" "signed for '$HOST:443', same body"
call "$HOST" "$WORK/body-tampered.json" "agent signed a DIFFERENT body than the gateway sends"
