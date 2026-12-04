# Walkthrough: model 5b by hand

Model 5b is "the agent signs, the gateway sends" (`trust-models.md`, D20, D22, D23, D25). This guide
walks through it step by step:

- **Part 1:** from your laptop, look at what each party holds.
- **Part 2:** in a shell inside an agent task, do what the agent does by hand.
- **Part 3:** try to break it.
- **Part 4:** watch the gateway log and CloudTrail while you go.

`ecs/demo.sh 5b` runs the same flow unattended.

## Before you start

- Deploy the ECS stack: `ecs/10-infra.sh`, `ecs/20-deploy.sh`, `ecs/30-model5b.sh`.
- Install the Session Manager plugin for ECS Exec: `brew install --cask session-manager-plugin`.
- Run everything in **bash**, not zsh. `aws/env.sh` uses `BASH_SOURCE` to find the state file; in
  zsh the variables below come out empty and the commands quietly match the wrong things.

```bash
cd agentgateway-credbroker-demo
bash
. aws/env.sh && . ecs/common.sh
```

## Part 1: what each party holds (laptop)

**The gateway holds no AWS identity.** Its task definition has no task role:

```bash
aws ecs describe-task-definition --task-definition agwcb-gateway-5b \
  --query 'taskDefinition.{taskRole:taskRoleArn,image:containerDefinitions[0].image}'
# taskRole: null, image: cr.agentgateway.dev/agentgateway:v1.7.0
```

**The agent's role:**

```bash
aws iam list-role-policies --role-name agwcb-billing-agent
# agent-identity-jwt           mint a JWT with aud=agentgateway (as in model 2)
# broker-via-gateway-endpoint  model 5b
# ecs-exec-shell               only after Part 2 (ECS Exec, D24)
aws iam get-role-policy --role-name agwcb-billing-agent --policy-name broker-via-gateway-endpoint \
  --query PolicyDocument
aws iam list-role-tags --role-name agwcb-billing-agent
```

The policy allows `GetOAuthToken`/`GetApiKey` only when both conditions hold:
- `aws:ResourceTag/agent` equals `${aws:PrincipalTag/agent}`. The role is tagged
  `agent=agwcb-billing-agent`.
- `aws:SourceVpce` is the gateway's endpoint.

**The providers carry the matching tag:**

```bash
aws credentialbroker-control list-tags-for-resource --resource-arn "$ORDERS_PROVIDER_ARN"   # agent=agwcb-billing-agent
aws credentialbroker-control list-tags-for-resource --resource-arn "$SEARCH_PROVIDER_ARN"   # agent=agwcb-research-agent
```

**The endpoint, and who can reach it:**

```bash
aws ec2 describe-vpc-endpoints --vpc-endpoint-ids "$CB_VPCE_ID" \
  --query 'VpcEndpoints[0].{state:State,privateDns:PrivateDnsEnabled,securityGroups:Groups[].GroupName,dns:DnsEntries[0].DnsName}'
aws ec2 describe-security-groups --group-ids "$ECS_SG_CB_VPCE" \
  --query 'SecurityGroups[0].IpPermissions[].{port:FromPort,from:UserIdGroupPairs[].GroupId}'
echo "gateway-5b security group: $ECS_SG_GATEWAY_5B   agents security group: $ECS_SG_AGENTS"
```

Private DNS is off, so `credentialbroker.us-west-2.api.aws` still resolves to the public endpoint
for everything in the VPC. Port 443 on the endpoint is open only to the gateway-5b security group.

**The gateway config** (rendered by `ecs/30-model5b.sh` from `ecs/gateway-5b.yaml.tmpl`):

```bash
sed -n '/- name: orders$/,/- name: search$/p' ecs/generated/gateway-5b.yaml
```

Things to look for in the `orders` route:
- `extAuthz.conditional`: the broker is called only for billing-agent's JWT, and only if the body the
  agent signed (`x-agent-amz-body`, base64) is exactly the request this route allows: same provider,
  grant type, and scopes; no extra or duplicate keys; no escaped characters. Any JSON spacing or key
  order is fine, so any AWS SDK can produce it (D25).
- `host:` is the endpoint's DNS name.
- `addRequestHeaders` copies `x-agent-amz-*` into `x-amz-date`, `x-amz-security-token`, and
  `authorization`.
- `body:` sends the agent's own bytes, decoded from `x-agent-amz-body`.
- There is no `backendAuth.aws` on the callout. The gateway signs nothing.
- `requestHeaderModifier` strips the agent's signature and body headers before the upstream call.

## Part 2: be the agent (shell inside an agent task)

In one terminal, follow the gateway log (Part 4). In another, open a shell as billing-agent:

```bash
./ecs/agent-shell.sh billing-agent        # task stays up for 30 min; add a number for more
```

The script adds a small ECS Exec policy to the agent role (`ecs-exec-shell`, D24), starts the
task in the agents' security group, and opens `bash` in it. Everything below runs inside that
shell.

```bash
. /tmp/agent-lib.sh             # helpers: jwt, broker_req, sign_headers, sdk_headers
GW=http://$GATEWAY_5B_DNS:3000
```

### 2.1 Who am I, and what do I hold?

```bash
aws sts get-caller-identity --query Arn --output text
# arn:aws:sts::<acct>:assumed-role/agwcb-billing-agent/<task id>

# The task role's temporary AWS credentials. Needed to sign. The secret never leaves this task.
aws configure export-credentials --format env | sed -E 's/(SECRET_ACCESS_KEY|SESSION_TOKEN)=.*/\1=<hidden>/'

env | grep -E '^(GATEWAY_5B_DNS|CB_VPCE_DNS|BODY_ORDERS|BODY_SEARCH)='
```

`BODY_ORDERS` and `BODY_SEARCH` are the broker request each route allows, as compact JSON. They're a
convenience for the small signer below. The gateway doesn't compare bytes; it checks the fields of
whatever body you signed (D25), so an SDK's own serialization works too (2.3b).

### 2.2 Mint the identity JWT (same as model 2)

```bash
JWT=$(jwt)
python3 -c 'import sys,json,base64; p=sys.argv[1].split(".")[1]; print(json.dumps(json.loads(base64.urlsafe_b64decode(p+"="*(-len(p)%4))),indent=2))' "$JWT"
# aud: agentgateway, sub: the role ARN, iss: the account's outbound-federation issuer, exp: 5 minutes,
# plus AWS context under "https://sts.amazonaws.com/": org id, account, OU path, source region, principal id
# (no task id: every task of this role gets the same sub)
```

On its own, the JWT gets you nothing from the broker (see 3.1).

### 2.3 Build and sign the broker request

```bash
read -r BPATH BODY <<<"$(broker_req /orders)"
echo "$BPATH"; echo "$BODY"
# /oauth2/token
# {"credentialProviderArn":"arn:aws:credentialbroker:...:credentialprovider/...","grantType":"CLIENT_CREDENTIALS","scopes":["orders/read"]}

sign_headers "$BPATH" "$BODY" >/tmp/sig
sed -E 's/(security-token: .{24}).*/\1.../' /tmp/sig
```

`sign_headers` gets the task role's credentials and runs `/tmp/sigv4_sign.py`
(`ecs/sigv4_sign.py`) over:
- `POST`, the broker path, and the body;
- `Host` = the endpoint's DNS name, with no port;
- the signed headers `content-type`, `host`, `x-amz-date`, `x-amz-security-token`.

It prints the four headers you send to the gateway:
- `x-agent-amz-date`: the signing time.
- `x-agent-amz-security-token`: the session token. It's useless without the secret key.
- `x-agent-amz-authorization`: `AWS4-HMAC-SHA256 Credential=<access key id>/<date>/us-west-2/credentialbroker/aws4_request, SignedHeaders=content-type;host;x-amz-date;x-amz-security-token, Signature=<hex>`.
- `x-agent-amz-body`: the exact bytes you signed, base64. The gateway checks them and sends them.

### 2.3b The same, with the stock AWS SDK

The agent can make the normal boto3 call it would make to call the broker directly. A `before-send`
hook takes the signed request and stops it from going out (`/tmp/sdk_sign.py`, from
`ecs/sdk_sign.py`). The first call installs Python 3.12 and boto3 1.44.18 in the task, which takes
about a minute: the image's Python 3.9 can't run a boto3 that knows the broker.

```bash
sdk_headers "$BPATH" "$BODY" >/tmp/sig-sdk
sed -n 's/^x-agent-amz-body: //p' /tmp/sig-sdk | base64 -d; echo
# {"credentialProviderArn": "arn:...", "grantType": "CLIENT_CREDENTIALS", "scopes": ["orders/read"]}
#  (botocore's spacing, not the compact form above; same request, different bytes)
curl -sS -w '\n< HTTP %{http_code}\n' -H @/tmp/sig-sdk -H "Authorization: Bearer $(jwt)" $GW/orders
# ... < HTTP 200
```

`sdk_headers` takes the parameters from `$BODY` only to save typing. In real agent code they are the
arguments of `client.get_o_auth_token(...)`.

### 2.4 Call the gateway

```bash
curl -sS -w '\n< HTTP %{http_code}\n' -H @/tmp/sig -H "Authorization: Bearer $JWT" $GW/orders
# {"service":"orders","authenticated_as_oauth_client":"...","scope":"orders/read",...}  < HTTP 200
```

The mock SaaS saw a Cognito access token in `Authorization`. You never did.

What happened in the gateway:
1. `jwtAuth` validated the JWT.
2. The `extAuthz` condition checked your body against the route's allowed request. The callout then
   sent `POST /oauth2/token` to the endpoint, with your signature headers and your exact body bytes.
3. IAM evaluated **your** role: tag match and `aws:SourceVpce`, both true.
4. The broker returned the token, `backendAuth` put it on the upstream request, and the
   `x-agent-amz-*` headers were stripped.

The gateway log line shows `agent=` and `signer.accessKeyId=`.

## Part 3: try to break it

Each attempt runs in the same agent shell and gives a fresh JWT where that matters.

### 3.1 JWT only, no signature

```bash
curl -sS -w '\n< HTTP %{http_code}\n' -H "Authorization: Bearer $(jwt)" $GW/orders
# authorization failed  < HTTP 403   (the gateway: no body to check, so no broker call)

curl -sS -w '\n< HTTP %{http_code}\n' -H "Authorization: Bearer $(jwt)" \
  -H "x-agent-amz-body: $(printf '%s' "$BODY" | base64 -w0)" $GW/orders
# {"message":"Missing Authentication Token"}  < HTTP 403   (from the broker: the gateway has nothing to sign with)
```

This is the "agent holds a JWT it can exchange" gap: a JWT alone isn't enough here.

### 3.2 Ask for more than the route allows

A valid signature over a body the route doesn't allow (`orders/write`). The gateway refuses it
before calling the broker:

```bash
sign_headers "$BPATH" "${BODY/orders\/read/orders\/write}" >/tmp/sig-write
curl -sS -w '\n< HTTP %{http_code}\n' -H @/tmp/sig-write -H "Authorization: Bearer $(jwt)" $GW/orders
# authorization failed  < HTTP 403   (gateway log: reason=Authorization, duration=0ms)
```

Smuggle another provider in with a duplicate key. The gateway's `json()` keeps the last value (the
allowed provider), but the broker might read the first. The length check catches it:

```bash
SEARCH_ARN=$(python3 -c 'import json,os; print(json.loads(os.environ["BODY_SEARCH"])["credentialProviderArn"])')
DUP="{\"credentialProviderArn\":\"$SEARCH_ARN\",${BODY#\{}"
echo "$DUP"
sign_headers "$BPATH" "$DUP" | curl -sS -w '\n< HTTP %{http_code}\n' -H @- -H "Authorization: Bearer $(jwt)" $GW/orders
# authorization failed  < HTTP 403
```

### 3.2b Send one body, sign another

Send the allowed body, but sign `orders/write`. This is what a gateway (or anyone in between) that
swapped the body would produce:

```bash
sign_headers "$BPATH" "${BODY/orders\/read/orders\/write}" "$BODY" >/tmp/sig-swap
curl -sS -w '\n< HTTP %{http_code}\n' -H @/tmp/sig-swap -H "Authorization: Bearer $(jwt)" $GW/orders
# "The request signature we calculated does not match..."  < HTTP 403   (from the broker)
```

### 3.3 Sign the Host with a port

```bash
CB_VPCE_DNS=$CB_VPCE_DNS:443 sign_headers "$BPATH" "$BODY" >/tmp/sig-port
curl -sS -w '\n< HTTP %{http_code}\n' -H @/tmp/sig-port -H "Authorization: Bearer $(jwt)" $GW/orders
# signature mismatch, 403. agentgateway sends Host without :443, so sign without it.
```

### 3.4 A route this agent isn't allowed on

```bash
read -r SPATH SBODY <<<"$(broker_req /search)"
sign_headers "$SPATH" "$SBODY" | curl -sS -w '\n< HTTP %{http_code}\n' -H @- -H "Authorization: Bearer $(jwt)" $GW/search
# authorization failed  < HTTP 403   (the gateway allow list; no broker call is made)
```

### 3.5 The gateway's allow list is missing; IAM still decides

`/misconfigured/orders` has no allow list, so the gateway forwards any agent's signature. As
billing-agent this returns `200`. Run the same thing as research-agent
(`./ecs/agent-shell.sh research-agent`) and IAM denies research-agent's own role:

```bash
sign_headers "$BPATH" "$BODY" | curl -sS -w '\n< HTTP %{http_code}\n' -H @- -H "Authorization: Bearer $(jwt)" $GW/misconfigured/orders
# billing-agent: 200      research-agent: 403, "... is not authorized to perform: credentialbroker:GetOAuthToken ..."
```

### 3.6 Skip the gateway: send your signed request to the endpoint yourself

```bash
grep -v '^x-agent-amz-body' /tmp/sig | sed -e 's/^x-agent-amz-authorization/authorization/' -e 's/^x-agent-amz-/x-amz-/' >/tmp/sig-direct
curl -sS -m 10 -w '\n< HTTP %{http_code}\n' -X POST -H @/tmp/sig-direct \
  -H 'content-type: application/json' -H 'user-agent: me' --data-binary "$BODY" "https://$CB_VPCE_DNS$BPATH"
# Connection timed out  < HTTP 000   (the endpoint's security group admits only the gateway)
```

### 3.7 Skip the gateway: use the public broker endpoint

```bash
aws credentialbroker get-o-auth-token --credential-provider-arn "$(python3 -c 'import json,os; print(json.loads(os.environ["BODY_ORDERS"])["credentialProviderArn"])')" \
  --grant-type CLIENT_CREDENTIALS --scopes orders/read
# AccessDeniedException ... because no identity-based policy allows ...   (aws:SourceVpce doesn't match)
```

This is the agent's AWS credential, with broker permission, failing everywhere except through the
gateway. It's also the weak spot: the control is the network. If the agent ends up in the gateway's
security group, or the endpoint's security group is loosened, 3.6 succeeds and the agent gets the raw
token.

### 3.8 Replay: how long does a signature stay usable?

The gateway, or anyone who captures the agent→gateway traffic (plain HTTP in this demo), can resend
a signed request. Measure the window: reuse one signature, with a fresh JWT each time.

```bash
sign_headers "$BPATH" "$BODY" >/tmp/sig-replay
for m in $(seq 0 17); do
  printf '%2d min: ' $m
  curl -s -o /dev/null -w '%{http_code}\n' -H @/tmp/sig-replay -H "Authorization: Bearer $(jwt)" $GW/orders
  sleep 60
done
```

Measured 2026-12-02: `200` at 0–4 min, `403` from 5 min on. A captured signature is good for about 5
minutes, for exactly that provider and those scopes. The agent→gateway hop should be TLS in anything
beyond a demo.

## Part 4: watch it from the laptop

Gateway access log, live (a second terminal, in bash with `aws/env.sh` loaded):

```bash
aws logs tail /ecs/agwcb --log-stream-name-prefix gateway-5b --follow --format short |
  grep -o 'route=[^ ]*\|http.status=[0-9]*\|reason=[A-Za-z]*\|duration=[0-9]*ms\|agent="[^"]*"\|signer.accessKeyId="[^"]*"'
```

CloudTrail. Events show up 5–15 minutes later:

```bash
aws cloudtrail lookup-events --lookup-attributes AttributeKey=EventName,AttributeValue=GetOAuthToken \
  --start-time "$(date -u -v-30M +%Y-%m-%dT%H:%M:%SZ)" --query 'Events[].CloudTrailEvent' --output json |
  python3 -c '
import json,sys
for e in map(json.loads, json.load(sys.stdin)):
    u=e["userIdentity"]
    print(e["eventTime"], u["arn"].split(":")[-1], "akid="+u.get("accessKeyId",""), "vpce="+str(e.get("vpcEndpointId")), "err="+str(e.get("errorCode")))'
```

What to look for:
- The caller is `assumed-role/agwcb-billing-agent/<task id>`, the agent itself, not a gateway role.
- `vpce=` is set for calls that went through the gateway, and `None` for 3.7.
- `akid=` matches the gateway log's `signer.accessKeyId`.
- 3.6 doesn't appear at all: it never reached AWS.

Compare with model 2 (`ecs/demo.sh`): there the caller is `assumed-role/agwcb-credbroker-access/<agent>`,
a role the gateway assumed and tagged.

## Clean up

`exit` the shell. The task stops by itself when its time is up, or stop it with the command
`agent-shell.sh` printed. `ecs/99-teardown.sh` removes the whole ECS deployment, including
`ecs-exec-shell`.
