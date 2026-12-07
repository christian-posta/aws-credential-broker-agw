# Runs inside an agent task. Embedded in the agent task definitions by ecs/taskdefs.py, which writes
# it to /tmp/agent-lib.sh and sources it. In a shell (ecs/agent-shell.sh), `. /tmp/agent-lib.sh`
# with STEPS empty defines the helpers (jwt, claims, broker_req, sign_headers, sdk_headers, http, redact)
# without running anything.
# The task role IS the agent identity; no credentials are passed in.
# STEPS is a space-separated list of kind:arg
#   whoami:-      print the task's IAM session
#   call:/path    mint an AWS-signed identity JWT (aud=agentgateway) and call the gateway
#   noid:/path    call the gateway with no identity
#   bypass:/path  call the mock SaaS directly, going around the gateway
#   broker:-      call Credential Broker directly with the task role (public endpoint)
# Model 5b (gateway agentgateway-5b, which has no AWS credentials):
#   call5b:/path    JWT + the agent's SigV4 signature of the broker request for that route, and the
#                   signed body (x-agent-amz-body); signed with the small standard-library signer
#   sdk5b:/path     the same, but the request is built and signed by the stock AWS SDK (boto3), D25
#   jwtonly5b:/path JWT + the allowed body, no signature
#   tamper5b:/path  JWT + a correct signature over a body the route does not allow (scope orders/write)
#   swap5b:/path    JWT + the allowed body, but a signature over a different one (orders/write)
#   direct5b:/path  sign the broker request and send it to the broker endpoint yourself, skipping the gateway
GW=http://${GATEWAY_DNS}:3000
GW5B=http://${GATEWAY_5B_DNS}:3000
SAAS=http://${SAAS_DNS}:4000
http() { curl -sS -w '\n< HTTP %{http_code}\n' "$@" 2>&1; }
redact() { sed -E 's/("(accessToken|apiKey)" *: *")[^"]+/\1<redacted>/g'; }
jwt() {
	aws sts get-web-identity-token --audience "$AGENT_JWT_AUDIENCE" --signing-algorithm ES384 \
		--duration-seconds 300 --query WebIdentityToken --output text
}
claims() { # claims [JWT] (or from stdin) -> the JWT's payload, as indented JSON
	python3 -I -c 'import base64,json,sys; p=sys.argv[1].split(".")[1]; print(json.dumps(json.loads(base64.urlsafe_b64decode(p+"="*(-len(p)%4))),indent=2))' "${1:-$(cat)}"
}
broker_req() { # broker_req /route -> "BROKER_PATH BODY": the broker call the gateway makes for that route
	case $1 in
	*/orders) echo "/oauth2/token $BODY_ORDERS" ;;
	/search) echo "/GetApiKey $BODY_SEARCH" ;;
	esac
}
sign_headers() { # sign_headers BROKER_PATH BODY [SEND_BODY] -> curl headers x-agent-amz-*: the agent's own
	# signature of BODY, plus x-agent-amz-body (base64), the body the gateway sends: SEND_BODY if given, else BODY.
	( eval "$(aws configure export-credentials --format env)"
	  printf '%s' "$2" | python3 -I /tmp/sigv4_sign.py POST "$CB_VPCE_DNS" "$1" credentialbroker "$AWS_REGION" |
		python3 -I -c 'import base64,json,sys; h=json.load(sys.stdin)
print("x-agent-amz-date: %s\nx-agent-amz-security-token: %s\nx-agent-amz-authorization: %s" % (h["x-amz-date"], h["x-amz-security-token"], h["authorization"]))
print("x-agent-amz-body: " + base64.b64encode(sys.argv[1].encode()).decode())' "${3:-$2}" )
}
sdk_setup() { # Python 3.12 + boto3 in /tmp/sdk, once per task (the image's Python 3.9 can't run a boto3 that knows the broker)
	[ -x /tmp/sdk/bin/python ] && return
	echo "(installing python3.12 + boto3 1.44.18 in the task, about a minute)" >&2
	{ dnf install -y -q python3.12 python3.12-pip && python3.12 -m venv /tmp/sdk &&
		/tmp/sdk/bin/pip install -q --disable-pip-version-check boto3==1.44.18; } >/tmp/sdk-setup.log 2>&1 ||
		{ tail -5 /tmp/sdk-setup.log >&2; rm -rf /tmp/sdk; return 1; }
}
sdk_headers() { # sdk_headers BROKER_PATH BODY -> the same headers, from a normal boto3 call that is never sent
	sdk_setup && /tmp/sdk/bin/python -I /tmp/sdk_sign.py "$1" "$2"
}
for s in ${STEPS:-}; do
	kind=${s%%:*} arg=${s#*:}
	case $kind in
	whoami)
		echo "## ${AGENT_NAME}: task IAM session"
		aws sts get-caller-identity --query Arn --output text ;;
	call)
		echo "## ${AGENT_NAME} -> gateway GET ${arg} (with its identity JWT)"
		t=$(jwt) || { echo "could not mint JWT"; continue; }
		http -m 20 -H "Authorization: Bearer ${t}" "${GW}${arg}" | redact ;;
	noid)
		echo "## no identity -> gateway GET ${arg}"
		http -m 20 "${GW}${arg}" ;;
	bypass)
		echo "## ${AGENT_NAME} -> mock SaaS directly GET ${arg} (around the gateway)"
		http -m 5 "${SAAS}${arg}" || true ;;
	broker)
		echo "## ${AGENT_NAME} -> Credential Broker directly with its own task role"
		aws credentialbroker get-o-auth-token --credential-provider-arn "$ORDERS_PROVIDER_ARN" \
			--grant-type CLIENT_CREDENTIALS --scopes orders/read 2>&1 | redact ;;
	call5b|tamper5b|swap5b)
		read -r bpath body <<<"$(broker_req "$arg")"
		other=${body/orders\/read/orders\/write}
		case $kind in
		call5b) echo "## ${AGENT_NAME} -> gateway-5b GET ${arg} (JWT + its signature of POST ${bpath}, and that body)" ;;
		tamper5b) echo "## ${AGENT_NAME} -> gateway-5b GET ${arg} (JWT + a valid signature over a body the route does not allow: orders/write)" ;;
		swap5b) echo "## ${AGENT_NAME} -> gateway-5b GET ${arg} (JWT + the allowed body, but the signature is over orders/write)" ;;
		esac
		t=$(jwt) || { echo "could not mint JWT"; continue; }
		case $kind in
		call5b) sign_headers "$bpath" "$body" ;;
		tamper5b) sign_headers "$bpath" "$other" ;;
		swap5b) sign_headers "$bpath" "$other" "$body" ;;
		esac | http -m 20 -H @- -H "Authorization: Bearer ${t}" "${GW5B}${arg}" | redact ;;
	sdk5b)
		read -r bpath body <<<"$(broker_req "$arg")"
		echo "## ${AGENT_NAME} -> gateway-5b GET ${arg} (JWT + a signature made by a normal boto3 call that is never sent)"
		t=$(jwt) || { echo "could not mint JWT"; continue; }
		h=$(sdk_headers "$bpath" "$body") || { echo "SDK signing failed"; continue; }
		echo "   body the SDK signed: $(printf '%s' "$h" | sed -n 's/^x-agent-amz-body: //p' | base64 -d)"
		printf '%s\n' "$h" | http -m 20 -H @- -H "Authorization: Bearer ${t}" "${GW5B}${arg}" | redact ;;
	jwtonly5b)
		read -r bpath body <<<"$(broker_req "$arg")"
		echo "## ${AGENT_NAME} -> gateway-5b GET ${arg} (JWT + the allowed body, no signature)"
		t=$(jwt) || { echo "could not mint JWT"; continue; }
		http -m 20 -H "Authorization: Bearer ${t}" -H "x-agent-amz-body: $(printf '%s' "$body" | base64 -w0)" "${GW5B}${arg}" | redact ;;
	direct5b)
		read -r bpath body <<<"$(broker_req "$arg")"
		echo "## ${AGENT_NAME} -> Credential Broker endpoint ${CB_VPCE_DNS} directly, with its own signature"
		sign_headers "$bpath" "$body" | grep -v '^x-agent-amz-body' | sed -e 's/^x-agent-amz-authorization/authorization/' -e 's/^x-agent-amz-/x-amz-/' |
			http -m 10 -X POST -H @- -H "content-type: application/json" -H "user-agent: agwcb-agent" \
				--data-binary "$body" "https://${CB_VPCE_DNS}${bpath}" | redact ;;
	esac
	echo
done
