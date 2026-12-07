# Walkthrough: models 2 and 5b

This page goes through both models step by step against the ECS deployment: first model 2 (the
gateway calls the broker under its own role), then model 5b (the agent signs, the gateway sends).
`./walkthrough.sh` runs the same steps, one command at a time; the step and command numbers here
match what it prints. For background, read the README first, in particular "AWS IAM concepts used
here".

## Running it

```bash
aws sso login
./walkthrough.sh status        # what is deployed and running, and what is missing
./walkthrough.sh up            # create or start whatever is missing (≈15 min from nothing; seconds if all is up)
./walkthrough.sh --list        # the step numbers and titles
./walkthrough.sh               # every step, 1 to 8
```

To run only some steps, give their numbers:

```bash
./walkthrough.sh 2-4           # steps 2 to 4: model 2 only
./walkthrough.sh 5-7           # steps 5 to 7: model 5b only
./walkthrough.sh 6-            # step 6 to the end
./walkthrough.sh 1,8           # just steps 1 and 8
./walkthrough.sh 3             # just step 3
```

For each command the script prints its number and title, where it runs, the command itself, and
what to look for. Then:

- **Enter** runs it, **s** skips it, **q** quits. Ctrl-C stops the command that's running, not the
  walkthrough.
- `--yes` runs everything without stopping, except the commands marked ⏱ (long ones). `--yes
  --all` runs those too.
- `--no-setup` skips "Before you start", which runs `./walkthrough.sh up`.

When you're done:

```bash
./walkthrough.sh reset         # stop agent tasks, remove the ECS Exec policy, restart both gateways
./walkthrough.sh down          # delete the ECS deployment; down --all deletes everything (both ask first)
```

`reset` is also the way back to a clean starting point. It matters for model 2: the gateway keeps
each agent's credential (and each denial) for 5 minutes, so without a restart a second run skips
the broker calls, and CloudTrail has nothing new to show.

### Where the commands run

- **[laptop]** commands run on your machine, from the repo root.
- **[billing-agent's task]** and **[research-agent's task]** commands run inside a Fargate task
  whose task role is that agent, in the agents' security group. That is the only place an agent
  can reach the gateways from, and the task role is the agent's identity.
  - With the Session Manager plugin installed (`brew install --cask session-manager-plugin`), the
    script starts one task per agent that stays up for an hour, and runs each command in it over
    ECS Exec. It adds a small policy, `ecs-exec-shell`, to the agent roles for that; `reset` removes
    it.
  - Without the plugin, each command runs as its own one-off task. That takes about a minute per
    command.

### Running the commands yourself

Laptop commands, in bash (not zsh: `aws/env.sh` needs `BASH_SOURCE`):

```bash
bash
. aws/env.sh && . ecs/common.sh
```

Agent commands, in a shell inside an agent task:

```bash
./ecs/agent-shell.sh billing-agent     # needs the Session Manager plugin; stays up for 30 min
. /tmp/agent-lib.sh                    # inside the task: the helpers below
```

The helpers inside the agent task (`ecs/agent-task.sh`):

| Helper | Does |
|---|---|
| `jwt` | mints the agent's identity token (`sts:GetWebIdentityToken`, audience `agentgateway`, 5 minutes) |
| `claims` | decodes a JWT's payload |
| `http` | `curl -sS` that also prints `< HTTP <status>` |
| `redact` | hides `accessToken` and `apiKey` values in output |
| `broker_req /route` | the broker path and request body that route allows (model 5b) |
| `sign_headers PATH BODY [SEND_BODY]` | signs the broker request with the task role and prints the four `x-agent-amz-*` headers (model 5b) |
| `sdk_headers PATH BODY` | the same, from a normal boto3 call that is never sent (model 5b) |

`$GW`, `$GW5B`, and `$SAAS` are the model 2 gateway, the model 5b gateway, and the mock SaaS.

## Step 1: Who is who: the agents, the providers, and the agent tag

Two agents, research-agent and billing-agent, each an IAM role. Two credentials in Credential
Broker: an OAuth client for the orders API (Cognito) and an API key for the search API. Each
provider carries a tag `agent=<the one agent allowed to use it>`. Both models decide access by
comparing that tag with the caller's `agent` tag.

### 1.1 The agent roles: their policies and tags

**[laptop]**

```bash
for a in research-agent billing-agent; do
  echo "agwcb-$a"
  echo "  policies: $(aws iam list-role-policies --role-name agwcb-$a --query PolicyNames --output text | tr '\t' ' ')"
  echo "  tags:     $(aws iam list-role-tags --role-name agwcb-$a --query 'Tags[].[Key,Value]' --output text | tr '\t' '=' | tr '\n' ' ')"
done
```

Look for:
- `agent-identity-jwt`: lets the role mint its identity token. Both models use it.
- `broker-via-gateway-endpoint` and the tag `agent=agwcb-<agent>`: added by `ecs/30-model5b.sh` for
  model 5b. Model 2 doesn't need either.
- `ecs-exec-shell`: only while ECS Exec shell tasks are in use.

### 1.2 What agent-identity-jwt allows

**[laptop]**

```bash
aws iam get-role-policy --role-name agwcb-billing-agent --policy-name agent-identity-jwt --query PolicyDocument.Statement
```

Look for: `sts:GetWebIdentityToken` only, and only for the audience `agentgateway`
(`sts:IdentityTokenAudience`). The agent can't mint a token for any other audience, such as
`sts.amazonaws.com`.

### 1.3 The two providers and their agent tags

**[laptop]**

```bash
for p in "$ORDERS_PROVIDER_ARN" "$SEARCH_PROVIDER_ARN"; do
  echo "${p##*/}: $(aws credentialbroker-control list-tags-for-resource --resource-arn "$p" --output json | jq -c .)"
done
```

Look for: the orders provider has `agent=agwcb-billing-agent`, the search provider
`agent=agwcb-research-agent`. Only an admin can change these tags.

In the console: IAM → Roles → agwcb-billing-agent → Permissions and Tags.

## Step 2: Model 2: the agent proves who it is

An agent proves who it is with a JWT that AWS signs: `sts:GetWebIdentityToken` with audience
`agentgateway`. AWS sets `sub` to the role that asked, so an agent can only get a token that names
itself. The token grants nothing in AWS; the gateway verifies it with AWS's public keys.

### 2.1 Who the task is

**[billing-agent's task]**

```bash
aws sts get-caller-identity --query Arn --output text
```

Look for: `arn:aws:sts::<account>:assumed-role/agwcb-billing-agent/<task id>`. ECS assumed the task
role for the task; nothing was passed in. The session name is the task id.

### 2.2 What the agent holds: temporary credentials for its own role

**[billing-agent's task]**

```bash
aws configure export-credentials --format env | sed -E 's/(SECRET_ACCESS_KEY|SESSION_TOKEN)=.*/\1=<hidden>/'
```

Look for: `AWS_ACCESS_KEY_ID=ASIA…` and an expiration: a role session from the task role. In
model 2 these credentials can only mint the JWT. In model 5b they also sign broker requests.

### 2.3 Mint the identity token and read it

**[billing-agent's task]**

```bash
jwt | claims
```

Look for:
- `sub`: `arn:aws:iam::<account>:role/agwcb-billing-agent`. The gateway's allow list compares this.
- `aud`: `agentgateway`. `iss`: the account's outbound-federation issuer
  (`https://<id>.tokens.sts.global.api.aws`). `exp`: 5 minutes after `iat`.
- Under `https://sts.amazonaws.com/`: the account, organization, OU path, source region, and
  `principal_tags`, the role's tags (`agent=agwcb-billing-agent` once model 5b is deployed). No task
  id: every task of this role gets the same `sub`.

## Step 3: Model 2: the gateway gets the credential for the agent

The agent sends only its JWT. The gateway (`agentgateway`, task role `agwcb-gateway`) validates it.
If the route allows this agent, it assumes `agwcb-credbroker-access` with the session tag
`agent=<agent>` and the session name `<agent>`, calls Credential Broker, and puts the credential on
the upstream request. IAM checks the provider's `agent` tag against the session's. The agent never
sees the credential.

![Model 2 request flow: the agent sends a JWT; the gateway assumes a role tagged with the agent's name, calls the broker, and injects the token](diagrams/model-2-flow.svg)

### 3.1 billing-agent calls the orders API

**[billing-agent's task]**

```bash
http -H "Authorization: Bearer $(jwt)" $GW/orders | redact
```

Look for: `HTTP 200` from the mock orders API, with `authenticated_as_oauth_client` and
`"scope":"orders/read"`. The API checked a Cognito access token that the gateway got from the broker
and sent. The agent only sent its JWT.

### 3.2 research-agent calls the search API

**[research-agent's task]**

```bash
http -H "Authorization: Bearer $(jwt)" $GW/search | redact
```

Look for: `HTTP 200` and `"authenticated_with_api_key":true`. The gateway got the API key from the
broker and sent it as `x-api-key`.

### 3.3 How the gateway does it: the orders route

**[laptop]**

```bash
sed -n '/- name: orders$/,/- name: search$/p' local/gateway.yaml.tmpl | sed -n '/extAuthz:/,/authorization:$/p'
```

This is the config template; `${...}` values are filled in when it's deployed. Look for:
- `condition`: only billing-agent's JWT triggers the broker call. The same expression is the
  route's allow list (`authorization`), because `authorization` runs after `extAuthz`.
- `assumeRole`: `roleArn` is `agwcb-credbroker-access`; `sessionName` and the `agent` tag come from
  `x-agwcb-agent`.
- `x-agwcb-agent` is set by the gateway from `jwt.sub` (`addRequestHeaders`).
  `includeRequestHeaders: [x-agwcb-none]` passes none of the agent's headers to the callout, so the
  agent can't supply its own value.
- `cache`: the token is reused for 5 minutes per agent.
- `body`: the broker request is fixed in the config. The agent has no say in which provider or
  scopes.

### 3.4 The role the gateway assumes: who may assume it, and what it may do

**[laptop]**

```bash
aws iam get-role --role-name agwcb-credbroker-access --query 'Role.AssumeRolePolicyDocument.Statement[0].{who:Principal.AWS,actions:Action,condition:Condition}'
aws iam get-role-policy --role-name agwcb-credbroker-access --policy-name credbroker-abac --query 'PolicyDocument.Statement[0].{actions:Action,condition:Condition}'
```

Look for:
- Trust: only `agwcb-gateway`, with `sts:AssumeRole` and `sts:TagSession`, and only with an `agent`
  tag (`aws:TagKeys` is `agent`, `aws:RequestTag/agent` matches `agwcb-*`).
- Permissions: `GetOAuthToken` and `GetApiKey` where `aws:ResourceTag/agent` equals
  `${aws:PrincipalTag/agent}`.

### 3.5 The gateway's access log

**[laptop]**

```bash
./walkthrough.sh logs 2 15
```

Look for one line per request, for example:

```
route=default/orders http.status=200 duration=98ms agent="agwcb-billing-agent" credential.provider="agwcb-orders-oauth"
route=default/search http.status=200 duration=110ms agent="agwcb-research-agent" credential.provider="agwcb-search-apikey"
```

The credential itself is never logged.

In the console: IAM → Roles → agwcb-credbroker-access → Trust relationships and Permissions;
CloudWatch → Log groups → /ecs/agwcb → the `gateway/…` streams.

## Step 4: Model 2: try to break it

Model 2 has two checks: the gateway's allow list per route, and IAM's tag check on every broker
call. Then try going around the gateway.

![Model 2: which check stops each attempt in step 4](diagrams/model-2-checks.svg)

### 4.1 research-agent asks for the orders API

**[research-agent's task]**

```bash
http -H "Authorization: Bearer $(jwt)" $GW/orders
```

Look for: `authorization failed`, `HTTP 403`. The gateway's allow list refused it, and the broker
was never called (the log line says `reason=Authorization duration=0ms`).

### 4.2 A route with no allow list: IAM still decides

**[research-agent's task]**

```bash
http -H "Authorization: Bearer $(jwt)" $GW/misconfigured/orders | redact
```

`/misconfigured/orders` deliberately has no allow list, so the gateway calls the broker for any
agent. Look for: `HTTP 403` and `User: arn:aws:sts::<account>:assumed-role/agwcb-credbroker-access/agwcb-research-agent
is not authorized to perform: credentialbroker:GetOAuthToken`. The gateway tagged the session
`agent=agwcb-research-agent`, and the orders provider is tagged for billing-agent. This is the
broker's error, passed through to the agent; a production config should replace the body.

### 4.3 The same route as billing-agent

**[billing-agent's task]**

```bash
http -H "Authorization: Bearer $(jwt)" $GW/misconfigured/orders | redact
```

Look for: `HTTP 200`. The tags match.

### 4.4 No identity token

**[billing-agent's task]**

```bash
http $GW/orders
```

Look for: `authentication failed`, `HTTP 401` from the gateway.

### 4.5 Go around the gateway, straight to the API

**[billing-agent's task]**

```bash
http -m 5 $SAAS/orders
```

Look for: `Connection timed out`, `HTTP 000`. The mock SaaS's security group admits only the
gateways. Without a credential it would be a 401 anyway.

### 4.6 Call Credential Broker yourself, with the agent's own role

**[billing-agent's task]**

```bash
aws credentialbroker get-o-auth-token --credential-provider-arn "$ORDERS_PROVIDER_ARN" --grant-type CLIENT_CREDENTIALS --scopes orders/read 2>&1 | redact
```

Look for: `AccessDeniedException … assumed-role/agwcb-billing-agent/<task id> is not authorized`.
In model 2 alone, the agent role has no broker permission at all. With model 5b deployed, it has
permission only through the VPC endpoint, and this call goes to the public one.

### 4.7 IAM alone, without the gateway (assumes the roles from your laptop)

**[laptop]** ⏱ about 30 seconds

```bash
./aws/40-verify-iam.sh
```

This takes each role in turn from your laptop and tries the calls directly. Look for `PASS` on
every line:
- The gateway role can't call the broker, and can't assume `agwcb-credbroker-access` without an
  `agent` tag, or with a tag outside `agwcb-*`.
- `agwcb-credbroker-access` tagged for one agent gets only that agent's provider. API keys are shown
  as a length and OAuth tokens as decoded claims, never the credential.
- The agent roles can't call the broker or assume `agwcb-credbroker-access`, and can mint a JWT only
  for `agentgateway`.

## Step 5: Model 5b: what each party holds

In model 5b the gateway (`agentgateway-5b`) has no AWS identity at all. The agent's own role may
call the broker for its own providers, but only through a private broker endpoint (a VPC endpoint)
that only `agentgateway-5b` can reach. So the agent signs the broker request and the gateway sends
it: neither can get a credential alone.

![Model 5b network: only agentgateway-5b can reach the broker endpoint; the agent's direct and public paths fail](diagrams/model-5b-network.svg)

The README explains how the endpoint works and what it does and doesn't stop: "The private
endpoint, and what it does and doesn't stop".

### 5.1 The two gateways' task roles

**[laptop]**

```bash
for f in gateway gateway-5b; do
  echo "agwcb-$f task role: $(aws ecs describe-task-definition --task-definition agwcb-$f --query 'taskDefinition.taskRoleArn || `none: no AWS credentials`' --output text)"
done
```

Look for: `agwcb-gateway` has the role `agwcb-gateway` (model 2); `agwcb-gateway-5b` has none.

### 5.2 The agent role's broker permission

**[laptop]**

```bash
aws iam get-role-policy --role-name agwcb-billing-agent --policy-name broker-via-gateway-endpoint --query 'PolicyDocument.Statement[0].{actions:Action,condition:Condition}'
```

Look for both conditions:
- `aws:ResourceTag/agent` equals `${aws:PrincipalTag/agent}`: the same check as model 2's, but on
  the agent's own role, which is tagged `agent=agwcb-billing-agent`.
- `aws:SourceVpce` is the endpoint: only requests that arrive through it.

### 5.3 The endpoint, and who can reach it

**[laptop]**

```bash
aws ec2 describe-vpc-endpoints --vpc-endpoint-ids "$CB_VPCE_ID" --query 'VpcEndpoints[0].{state:State,privateDns:PrivateDnsEnabled,securityGroups:Groups[].GroupName,dns:DnsEntries[0].DnsName}'
aws ec2 describe-security-groups --group-ids "$ECS_SG_CB_VPCE" --query 'SecurityGroups[0].IpPermissions[].{port:FromPort,from:UserIdGroupPairs[].GroupId}'
echo "agentgateway-5b's security group: $ECS_SG_GATEWAY_5B   the agents': $ECS_SG_AGENTS"
```

Look for:
- `privateDns: false`: `credentialbroker.us-west-2.api.aws` still resolves to the public endpoint
  for everything in the VPC. Only `agentgateway-5b` uses the endpoint's own DNS name.
- Port 443 is open to one security group, and it is `agentgateway-5b`'s, not the agents'.

### 5.4 How the gateway does it: the orders route

**[laptop]**

```bash
sed -n '/- name: orders$/,/- name: search$/p' ecs/gateway-5b.yaml.tmpl
```

Look for:
- `condition`: billing-agent's JWT, and the signed body (`x-agent-amz-body`, base64) is exactly this
  route's request: same provider, grant type, and scopes, no extra or duplicate keys. Any JSON
  spacing or key order is fine, so any AWS SDK's body works (D25).
- `host:` the endpoint's DNS name. `addRequestHeaders` copies the agent's `x-agent-amz-*` headers
  into `x-amz-date`, `x-amz-security-token`, and `authorization`. `body:` sends the agent's own
  bytes.
- No `backendAuth.aws`: the gateway signs nothing. No `cache`: every request needs a fresh
  signature.
- `requestHeaderModifier` strips the signature and body headers before the upstream call.

In the console: ECS → Task definitions → agwcb-gateway-5b → JSON (no `taskRoleArn`); VPC → Endpoints
→ agwcb-cb-vpce (security group, private DNS off).

## Step 6: Model 5b: the agent signs, the gateway sends

The agent builds the broker request for the route, signs it with its role's credentials for the
endpoint's host name, and sends the gateway its JWT, the signature headers, and the body.

![Model 5b request flow: the agent signs the broker request; agentgateway-5b checks it and sends it through the VPC endpoint, then injects the token](diagrams/model-5b-flow.svg)

### What the agent sends, header by header

A normal AWS SDK call does three things: it builds the HTTP request, signs it with the caller's
secret key (SigV4), and sends it. In model 5b the agent does the first two but can't send: only the
gateway can reach the endpoint. So the agent puts its finished, signed broker request into headers
on its ordinary API call, and the gateway sends it on. This is the request from 6.2 and 6.3:

```
GET /orders HTTP/1.1
Host: agentgateway-5b.agwcb.local:3000
Authorization: Bearer eyJ…                      ← the JWT, as in model 2: for the gateway
x-agent-amz-date: 20261205T010901Z              ┐
x-agent-amz-security-token: IQoJb3JpZ2luX2Vj…   │ the signed broker request: for AWS,
x-agent-amz-authorization: AWS4-HMAC-SHA256 …   │ carried by the gateway
x-agent-amz-body: eyJjcmVkZW50aWFsUHJvdmlk…     ┘
```

The `x-agent-` prefix keeps the broker request's headers apart from the agent's own
`Authorization`, which carries the JWT.

| Header | What it is | Sent to the broker as |
|---|---|---|
| `Authorization: Bearer <JWT>` | Who is calling. The gateway checks it and the route's allow list, as in model 2. AWS never sees it. | (not sent) |
| `x-agent-amz-date` | The signing time. AWS refuses a signature more than about 5 minutes old, which limits replay (7.9). | `X-Amz-Date` |
| `x-agent-amz-security-token` | The session token of the agent's temporary task-role credentials (the access key starts with `ASIA`). AWS uses it to find the session. It is useless without the secret key, which never leaves the task. | `X-Amz-Security-Token` |
| `x-agent-amz-authorization` | The signature (details below). | `Authorization` |
| `x-agent-amz-body` | The exact bytes that were signed, base64-encoded so they survive unchanged in a header. The gateway decodes it, checks the fields against the route's allowed request (7.2, 7.3), and sends those bytes. | the request body |

The signature header has four parts:
- `AWS4-HMAC-SHA256`: the algorithm.
- `Credential=ASIAY2NDMRED2XBM4ILW/20261205/us-west-2/credentialbroker/aws4_request`: the access key
  that signed it (AWS finds the agent's role from it), and the scope the signature is valid for:
  that day, us-west-2, the `credentialbroker` service.
- `SignedHeaders=content-type;host;x-amz-date;x-amz-security-token`: the headers the signature
  covers. `host` is the endpoint's DNS name, so the signature is valid only for the endpoint.
- `Signature=c06ffb50…`: an HMAC-SHA256 made with the secret key. It covers `POST`, the path
  `/oauth2/token`, those four headers, and a hash of the body. The broker recomputes it, and any
  change, even one byte of the body, makes it fail (7.4).

Decoded, the body is exactly what 6.1 prints: the orders provider's ARN, the client-credentials
grant, and the scope `orders/read`. That is, "an OAuth token from the orders provider, for reading
orders". The gateway rebuilds `POST https://<endpoint>/oauth2/token` with those headers and that
body. It can't change anything the signature covers, and it has no keys to sign a request of its
own.

### What the client has to do: model 2 vs model 5b

The two clients below are complete. Each calls `/orders` and prints the response. They are
[`ecs/client_model2.py`](../ecs/client_model2.py) and
[`ecs/client_model5b.py`](../ecs/client_model5b.py), and both were run in a billing-agent task
(Python 3.12, boto3 1.44.18) on 2026-12-07, and both printed the orders response. The walkthrough
itself uses shell helpers that do the same: `jwt`, `broker_req`, `sign_headers`, `sdk_headers`.

**Model 2:** get a JWT, then call the API.

```python
import os
import urllib.request

import boto3

GATEWAY = "http://" + os.environ["GATEWAY_DNS"] + ":3000"  # agentgateway

# 1. Prove who you are: an AWS-signed JWT for your own role (credentials from the task role).
sts = boto3.client("sts", region_name="us-west-2")
jwt = sts.get_web_identity_token(Audience=["agentgateway"], SigningAlgorithm="ES384",
                                 DurationSeconds=300)["WebIdentityToken"]

# 2. Call the API through the gateway. That's all: the gateway gets the credential.
req = urllib.request.Request(GATEWAY + "/orders", headers={"Authorization": "Bearer " + jwt})
print(urllib.request.urlopen(req).read().decode())
```

**Model 5b:** the same JWT, plus build and sign the broker call yourself, and send the result.

```python
import base64
import os
import urllib.request

import boto3
from botocore.awsrequest import AWSResponse

GATEWAY = "http://" + os.environ["GATEWAY_5B_DNS"] + ":3000"  # agentgateway-5b
ENDPOINT = "https://" + os.environ["CB_VPCE_DNS"]  # the broker's VPC endpoint (the name only; the agent can't connect to it)
# The broker request the /orders route allows. It must match the gateway's config field for field.
ORDERS = {"credentialProviderArn": os.environ["ORDERS_PROVIDER_ARN"],
          "grantType": "CLIENT_CREDENTIALS", "scopes": ["orders/read"]}

# 1. Prove who you are: the same JWT as model 2.
sts = boto3.client("sts", region_name="us-west-2")
jwt = sts.get_web_identity_token(Audience=["agentgateway"], SigningAlgorithm="ES384",
                                 DurationSeconds=300)["WebIdentityToken"]

# 2. Have the SDK build and sign the broker call, and stop it before it is sent.
broker = boto3.client("credentialbroker", region_name="us-west-2", endpoint_url=ENDPOINT)
signed = {}


def stop_before_send(request, **_):
    signed["headers"], signed["body"] = request.headers, request.body
    return AWSResponse(request.url, 200, {}, None)  # a fake response: nothing goes out


broker.meta.events.register("before-send", stop_before_send)
try:
    broker.get_o_auth_token(**ORDERS)
except Exception:
    pass  # the fake response doesn't parse; only the signed request matters


def text(v):
    return v.decode() if isinstance(v, bytes) else v


body = signed["body"] if isinstance(signed["body"], bytes) else signed["body"].encode()

# 3. Call the API through the gateway with the JWT, the signature, and the exact bytes signed.
#    The signature is good for about 5 minutes, so sign again for each request.
req = urllib.request.Request(GATEWAY + "/orders", headers={
    "Authorization": "Bearer " + jwt,
    "x-agent-amz-date": text(signed["headers"]["X-Amz-Date"]),
    "x-agent-amz-security-token": text(signed["headers"]["X-Amz-Security-Token"]),
    "x-agent-amz-authorization": text(signed["headers"]["Authorization"]),
    "x-agent-amz-body": base64.b64encode(body).decode(),
})
print(urllib.request.urlopen(req).read().decode())
```

What model 5b adds for the client:

| The client has to… | Model 2 | Model 5b |
|---|---|---|
| Get a JWT and send it as `Bearer` | yes | yes |
| Know about Credential Broker | no | yes: for each route, the operation, provider ARN, grant type and scopes, exactly as the gateway's route allows them |
| Know the endpoint's DNS name | no | yes: it signs for that host |
| Sign | no | once per call. Signing is local (no network call), but a signature lasts about 5 minutes, and the gateway calls the broker every time (no cache) |
| Send extra headers | no | the four `x-agent-amz-*` |
| Have a broker-aware SDK, and a way to sign without sending | no | boto3 1.44.18 or later plus the `before-send` hook above (other SDKs need their own way to stop before sending; untested here), or a small SigV4 signer like [`ecs/sigv4_sign.py`](../ecs/sigv4_sign.py) (about 40 lines, standard library only) |
| Change when an admin changes a route's provider or scopes | no | yes, or the gateway refuses the body |
| Its role needs broker permission | no | yes, limited to its own providers and to the endpoint (set up by the admin, not in client code) |

A shared client library could hide steps 2 and 3, but the client would still have to know each
route's broker request, and would still change when that changes. Model 2 keeps all of that in the
gateway's config.

### 6.1 The broker request the orders route allows

**[billing-agent's task]**

```bash
broker_req /orders
```

Look for: `/oauth2/token {"credentialProviderArn":"…/credentialprovider/…","grantType":"CLIENT_CREDENTIALS","scopes":["orders/read"]}`.
These come from `BODY_ORDERS` and `BODY_SEARCH` in the agent's environment, for convenience. An
agent using an AWS SDK passes the same values as call parameters.

### 6.2 Sign it: the four headers the agent sends the gateway

**[billing-agent's task]**

```bash
read -r P B <<<"$(broker_req /orders)"
sign_headers "$P" "$B" | sed -E 's/(security-token: .{20}).*/\1…/'
```

`sign_headers` runs `/tmp/sigv4_sign.py` (`ecs/sigv4_sign.py`, standard library only) over `POST`,
the path, the body, and `Host` = the endpoint's DNS name with no port. Look for:
- `x-agent-amz-date`: the signing time.
- `x-agent-amz-security-token`: the session token, useless without the secret key, which stays in
  the task.
- `x-agent-amz-authorization`: `AWS4-HMAC-SHA256 Credential=ASIA…/<date>/us-west-2/credentialbroker/aws4_request,
  SignedHeaders=content-type;host;x-amz-date;x-amz-security-token, Signature=…`.
- `x-agent-amz-body`: the exact bytes that were signed, base64.

### 6.3 Call the orders API through agentgateway-5b

**[billing-agent's task]**

```bash
read -r P B <<<"$(broker_req /orders)"
sign_headers "$P" "$B" | http -H @- -H "Authorization: Bearer $(jwt)" $GW5B/orders | redact
```

Look for: `HTTP 200`, the same response as 3.1. What happened:
1. `jwtAuth` validated the JWT, and the route's condition checked the body against the allowed
   request.
2. The callout sent `POST /oauth2/token` to the endpoint, with the agent's signature headers and
   exact body bytes.
3. IAM evaluated the agent's own role: the tag match and `aws:SourceVpce`, both true.
4. The broker returned the token, `backendAuth` put it on the upstream request, and the
   `x-agent-amz-*` headers were stripped.

### 6.4 The same with the stock AWS SDK (boto3)

**[billing-agent's task]** ⏱ 1–2 minutes: installs Python 3.12 and boto3 in the task

```bash
read -r P B <<<"$(broker_req /orders)"
sdk_headers "$P" "$B" >/tmp/sig-sdk && echo "body boto3 signed: $(sed -n 's/^x-agent-amz-body: //p' /tmp/sig-sdk | base64 -d)"
http -H @/tmp/sig-sdk -H "Authorization: Bearer $(jwt)" $GW5B/orders | redact
```

`sdk_headers` makes the normal `client.get_o_auth_token(...)` call an agent would make to call the
broker directly, with `endpoint_url` set to the endpoint. A `before-send` hook takes the signed
request and stops it from going out (`ecs/sdk_sign.py`). Look for:
- `body boto3 signed: {"credentialProviderArn": "…", "grantType": "CLIENT_CREDENTIALS", "scopes": ["orders/read"]}`:
  boto3 puts spaces after `:` and `,`. Different bytes from 6.1, same request.
- `HTTP 200`: the gateway checks the fields, not the bytes (D25).

The image's Python 3.9 can't run a boto3 that knows Credential Broker, so the first call installs
Python 3.12 and boto3 1.44.18.

### 6.5 research-agent, the search API

**[research-agent's task]**

```bash
read -r P B <<<"$(broker_req /search)"
sign_headers "$P" "$B" | http -H @- -H "Authorization: Bearer $(jwt)" $GW5B/search | redact
```

Look for: `HTTP 200` and `"authenticated_with_api_key":true`.

### 6.6 The gateway's access log

**[laptop]**

```bash
./walkthrough.sh logs 5b 15
```

Look for `route=default/orders http.status=200 … agent="agwcb-billing-agent" signer.accessKeyId="ASIA…"`.
That key id is the agent's own, from its signature; CloudTrail records the same id for the broker
call (step 8).

## Step 7: Model 5b: try to break it

The gateway checks the JWT, the route's allow list, and the signed body. The broker checks the
signature. IAM checks the agent's tag and that the call came through the endpoint. Try each one.

![Model 5b: which check stops each attempt in step 7](diagrams/model-5b-checks.svg)

### 7.1 A JWT and no signature

**[billing-agent's task]**

```bash
http -H "Authorization: Bearer $(jwt)" $GW5B/orders
read -r P B <<<"$(broker_req /orders)"
http -H "Authorization: Bearer $(jwt)" -H "x-agent-amz-body: $(printf '%s' "$B" | base64 -w0)" $GW5B/orders
```

Look for:
- First: `authorization failed`, `HTTP 403` from the gateway. There's no body to check, so no
  broker call.
- Second, with the body: `{"message":"Missing Authentication Token"}`, `HTTP 403` from the broker.
  The gateway has nothing to sign with.

This is the gap model 5b closes: a JWT alone, or a JWT the agent could exchange itself, gets no
credential.

### 7.2 Ask for more than the route allows (a valid signature over scope orders/write)

**[billing-agent's task]**

```bash
read -r P B <<<"$(broker_req /orders)"
sign_headers "$P" "${B/orders\/read/orders\/write}" | http -H @- -H "Authorization: Bearer $(jwt)" $GW5B/orders
```

Look for: `authorization failed`, `HTTP 403`. The gateway's body check refused it before calling
the broker (`reason=Authorization duration=0ms` in its log).

### 7.3 Smuggle in another provider with a duplicate key

**[billing-agent's task]**

```bash
read -r P B <<<"$(broker_req /orders)"
S=$(python3 -c 'import json,os; print(json.loads(os.environ["BODY_SEARCH"])["credentialProviderArn"])')
DUP="{\"credentialProviderArn\":\"$S\",${B#\{}"; echo "$DUP"
sign_headers "$P" "$DUP" | http -H @- -H "Authorization: Bearer $(jwt)" $GW5B/orders
```

The body names the search provider first and the orders provider second. The gateway's JSON parser
keeps the last value, which is the allowed provider, but the broker might read the first. Look for:
`authorization failed`, `HTTP 403`. The check also compares the body's length with the allowed
request's, which catches this (checks C7).

### 7.4 Send one body, sign another (what a gateway that changed the body would produce)

**[billing-agent's task]**

```bash
read -r P B <<<"$(broker_req /orders)"
sign_headers "$P" "${B/orders\/read/orders\/write}" "$B" | http -H @- -H "Authorization: Bearer $(jwt)" $GW5B/orders
```

The allowed body is sent, but the signature covers `orders/write`. Look for:
`"The request signature we calculated does not match the signature you provided…"`, `HTTP 403`
from the broker. Neither the gateway nor anyone in between can change the request without breaking
the signature.

### 7.5 research-agent signs the orders request

**[research-agent's task]**

```bash
read -r P B <<<"$(broker_req /orders)"
sign_headers "$P" "$B" | http -H @- -H "Authorization: Bearer $(jwt)" $GW5B/orders
```

Look for: `authorization failed`, `HTTP 403`. The JWT says research-agent, so the gateway's allow
list refuses it.

### 7.6 …on the route with no checks: IAM still decides

**[research-agent's task]**

```bash
read -r P B <<<"$(broker_req /orders)"
sign_headers "$P" "$B" | http -H @- -H "Authorization: Bearer $(jwt)" $GW5B/misconfigured/orders
```

The misconfigured route forwards whatever the agent signed, unchecked. Look for: `HTTP 403` and
`User: arn:aws:sts::<account>:assumed-role/agwcb-research-agent/<task id> is not authorized`. Compare
4.2: there IAM refused the gateway's role session named after the agent; here it refuses the
agent's own role session.

### 7.7 Skip the gateway: send the signed request to the endpoint yourself

**[billing-agent's task]**

```bash
read -r P B <<<"$(broker_req /orders)"
sign_headers "$P" "$B" | grep -v '^x-agent-amz-body' | sed -e 's/^x-agent-amz-authorization/authorization/' -e 's/^x-agent-amz-/x-amz-/' |
  http -m 10 -X POST -H @- -H 'content-type: application/json' -H 'user-agent: agent' --data-binary "$B" "https://$CB_VPCE_DNS$P" | redact
```

Look for: `Connection timed out`, `HTTP 000`. The endpoint's security group admits only
`agentgateway-5b`.

This is model 5b's weak spot: the control is the network. If the agent ends up in the gateway's
security group, or the endpoint's security group is loosened, this succeeds and the agent gets the
raw token.

### 7.8 Skip the gateway: the public broker endpoint

**[billing-agent's task]**

```bash
aws credentialbroker get-o-auth-token --credential-provider-arn "$ORDERS_PROVIDER_ARN" --grant-type CLIENT_CREDENTIALS --scopes orders/read 2>&1 | redact
```

Look for: `AccessDeniedException`. The agent's role has broker permission, but the call didn't come
through the endpoint (`aws:SourceVpce`).

### 7.9 Replay: how long one signature stays usable

**[billing-agent's task]** ⏱ about 7 minutes

```bash
read -r P B <<<"$(broker_req /orders)"; sign_headers "$P" "$B" >/tmp/sig-replay
for m in 0 1 2 3 4 5 6; do
  printf '%d min: ' $m
  curl -s -o /dev/null -w '%{http_code}\n' -H @/tmp/sig-replay -H "Authorization: Bearer $(jwt)" $GW5B/orders
  [ $m -lt 6 ] && sleep 60
done
```

The same signature, with a fresh JWT each time. Look for: `200` for about 5 minutes, then `403`.
Measured on 2026-12-02 and again on 2026-12-04: `200` at 0–4 minutes, `403` from 5 minutes on. Anyone who captures a signed
request (the agent→gateway hop is plain HTTP in this demo) can use it for that long, for exactly
that provider and those scopes. Anything beyond a demo should use TLS on that hop.

## Step 8: What AWS saw: gateway logs and CloudTrail

The gateways log which agent called and what happened, never the credential. CloudTrail is AWS's
own record, which no workload can write. In model 2 every broker call is the gateway's assumed
role, named after the agent. In model 5b it is the agent's own role session, through the endpoint.
CloudTrail is 5–15 minutes behind.

### 8.1 Model 2 gateway, last hour

**[laptop]**

```bash
./walkthrough.sh logs 2 60
```

Look for one line per request: route, status, agent, and `credential.provider` on successes.
Refusals show `reason=`: `JwtAuth` (no or bad JWT), `Authorization` (allow list), `DirectResponse`
(the broker refused, as in 4.2).

### 8.2 Model 5b gateway, last hour

**[laptop]**

```bash
./walkthrough.sh logs 5b 60
```

Look for the same fields, plus `signer.accessKeyId`: the key id in the agent's signature.

### 8.3 Credential Broker calls in CloudTrail, last hour

**[laptop]**

```bash
./walkthrough.sh trail 60
```

Look for:
- Model 2: `caller=assumed-role/agwcb-credbroker-access/agwcb-<agent>`, `vpce=-`. The gateway's
  session, named after the agent, through the public endpoint.
- Model 5b: `caller=assumed-role/agwcb-<agent>/<task id>`, `vpce=vpce-…`. The agent itself, through
  the endpoint. Its `akid` is the `signer.accessKeyId` in 8.2's log line for the same request.
- `AccessDenied` rows: research-agent on the routes with no allow list (4.2, 7.6), and the agents'
  own calls to the public endpoint (4.6, 7.8).
- Rows with session names `gw-verify` and `<agent>-verify`: step 4.7's IAM check, from your laptop.
- Not there: 7.7 (it never reached AWS), 7.1's unsigned request, and everything the gateways refused
  themselves.

For example (model 2, then model 5b, then 7.6):

```
GetOAuthToken ok           caller=assumed-role/agwcb-credbroker-access/agwcb-billing-agent   akid=ASIA…  vpce=-
GetOAuthToken ok           caller=assumed-role/agwcb-billing-agent/<task id>                 akid=ASIA…  vpce=vpce-…
GetOAuthToken AccessDenied caller=assumed-role/agwcb-research-agent/<task id>                akid=ASIA…  vpce=vpce-…
```

In the console: CloudTrail → Event history, lookup attribute Event source =
`credentialbroker.amazonaws.com`. Open an event for `userIdentity` and `vpcEndpointId`.

## Going further (not in the script)

**Sign the Host with a port.** agentgateway sends `Host` without `:443`, so a signature over
`host:443` doesn't match. In an agent shell:

```bash
read -r P B <<<"$(broker_req /orders)"
CB_VPCE_DNS=$CB_VPCE_DNS:443 sign_headers "$P" "$B" | http -H @- -H "Authorization: Bearer $(jwt)" $GW5B/orders
# signature mismatch, HTTP 403
```

**Watch a gateway's log live** while you run the steps, in a second terminal (bash, with
`aws/env.sh` loaded):

```bash
aws logs tail /ecs/agwcb --log-stream-name-prefix gateway-5b/ --follow --format short |
  grep -o 'route=[^ ]*\|http.status=[0-9]*\|reason=[A-Za-z]*\|duration=[0-9]*ms\|agent="[^"]*"\|signer.accessKeyId="[^"]*"'
```

Use `gateway/` for model 2.

**Run each model unattended:** `./ecs/demo.sh` (model 2) and `./ecs/demo.sh 5b` run every agent
step in one task per agent and print the output from CloudWatch.

**Model 2 in Docker:** `./local/up.sh` and `./local/demo.sh` run model 2 on your laptop. The agents
borrow your SSO session to assume their roles, so the network steps (4.5) don't apply.
