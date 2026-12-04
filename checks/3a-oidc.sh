#!/usr/bin/env bash
# Phase 3a feasibility checks (see docs/plan.md, docs/decisions.md D17). Run from the laptop.
#
#   C1  IAM accepts AWS's own outbound-federation issuer as an OIDC identity provider.
#   C2  A role that trusts that provider, with sub = agent role ARN, accepts AssumeRoleWithWebIdentity
#       with the agent's JWT (aud=agentgateway). It rejects a different agent's JWT.
#   C3  aws:SourceIp in that trust policy is evaluated on AssumeRoleWithWebIdentity:
#       allowed from this laptop's IP, denied when the condition names another IP.
#   (C4, aws:SourceVpce, needs a VPC endpoint and a task inside the VPC: checks/3a-vpce-NOT-RUN.sh, moot if C1 fails.)
#
# Creates: the OIDC provider (kept for phase 3) and a throwaway role agwcb-p3check (deleted at the end).
# Prints no credentials.
set -uo pipefail
. "$(dirname "$0")/../aws/env.sh"

ISSUER=$(aws iam get-outbound-web-identity-federation-info --query IssuerIdentifier --output text)
HOST=${ISSUER#https://}
PROVIDER_ARN=arn:aws:iam::${ACCOUNT_ID}:oidc-provider/${HOST}
CHECK_ROLE=${PREFIX}-p3check
BILLING=arn:aws:iam::${ACCOUNT_ID}:role/${PREFIX}-billing-agent
pass() { printf '  \033[32mPASS\033[0m %s\n' "$*"; }
fail() { printf '  \033[31mFAIL\033[0m %s\n' "$*"; }

mint() { # mint AGENT -> agent's AWS-signed JWT, aud=agentgateway
	local AK SK ST
	read -r AK SK ST <<<"$(aws sts assume-role --role-arn "arn:aws:iam::${ACCOUNT_ID}:role/${PREFIX}-$1" \
		--role-session-name "$1" --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text)"
	AWS_ACCESS_KEY_ID=$AK AWS_SECRET_ACCESS_KEY=$SK AWS_SESSION_TOKEN=$ST \
		aws sts get-web-identity-token --audience "$AGENT_JWT_AUDIENCE" --signing-algorithm RS256 \
		--duration-seconds 300 --query WebIdentityToken --output text
}
awiwi() { # awiwi JWT -> assumed role ARN, or the error. Unsigned call: no AWS credentials are used.
	aws sts assume-role-with-web-identity --no-sign-request --role-arn "arn:aws:iam::${ACCOUNT_ID}:role/${CHECK_ROLE}" \
		--role-session-name p3check --web-identity-token "$1" \
		--query AssumedRoleUser.Arn --output text 2>&1
}
trust() { # trust [EXTRA_CONDITION_JSON]
	cat <<EOF
{"Version":"2012-10-17","Statement":[{"Effect":"Allow",
 "Principal":{"Federated":"${PROVIDER_ARN}"},
 "Action":"sts:AssumeRoleWithWebIdentity",
 "Condition":{"StringEquals":{"${HOST}:aud":"${AGENT_JWT_AUDIENCE}","${HOST}:sub":"${BILLING}"}${1:+,$1}}}]}
EOF
}
set_trust() { aws iam update-assume-role-policy --role-name "$CHECK_ROLE" --policy-document "$1"; sleep 15; }

echo "issuer: $ISSUER"
echo "C1  IAM OIDC provider for AWS's outbound issuer"
if aws iam get-open-id-connect-provider --open-id-connect-provider-arn "$PROVIDER_ARN" >/dev/null 2>&1; then
	pass "provider already exists: $PROVIDER_ARN"
elif out=$(aws iam create-open-id-connect-provider --url "$ISSUER" --client-id-list "$AGENT_JWT_AUDIENCE" \
	--tags "Key=${PROJECT_TAG_KEY},Value=${PROJECT_TAG_VALUE}" 2>&1); then
	pass "created $PROVIDER_ARN"
else
	fail "IAM refused: $out"; echo "3a is not possible this way; fall back to 3b."; exit 1
fi

echo "C2  trust on sub = billing-agent role ARN"
aws iam create-role --role-name "$CHECK_ROLE" --assume-role-policy-document "$(trust)" \
	--tags "Key=${PROJECT_TAG_KEY},Value=${PROJECT_TAG_VALUE}" >/dev/null 2>&1 ||
	aws iam update-assume-role-policy --role-name "$CHECK_ROLE" --policy-document "$(trust)"
sleep 15
BJWT=$(mint billing-agent); RJWT=$(mint research-agent)
r=$(awiwi "$BJWT"); [[ $r == arn:aws:sts::*:assumed-role/${CHECK_ROLE}/* ]] && pass "billing-agent JWT -> $r" || fail "billing-agent JWT -> $r"
r=$(awiwi "$RJWT"); [[ $r == *AccessDenied* ]] && pass "research-agent JWT denied" || fail "research-agent JWT -> $r"

echo "C3  aws:SourceIp on AssumeRoleWithWebIdentity"
MYIP=$(curl -sS https://checkip.amazonaws.com | tr -d '\n')
set_trust "$(trust "\"IpAddress\":{\"aws:SourceIp\":\"${MYIP}/32\"}")"
r=$(awiwi "$BJWT"); [[ $r == arn:* ]] && pass "allowed from this IP -> $r" || fail "from this IP -> $r"
set_trust "$(trust '"IpAddress":{"aws:SourceIp":"192.0.2.1/32"}')"
r=$(awiwi "$BJWT"); [[ $r == *AccessDenied* ]] && pass "denied when the condition names another IP" || fail "other IP -> $r"

echo "C2b token claims available to IAM (decoded payload, no signature)"
python3 -I -c 'import base64,json,sys; p=sys.argv[1].split(".")[1]; print(json.dumps(json.loads(base64.urlsafe_b64decode(p+"="*(-len(p)%4))),indent=1))' "$BJWT"

aws iam delete-role --role-name "$CHECK_ROLE" >/dev/null && echo "deleted $CHECK_ROLE"
