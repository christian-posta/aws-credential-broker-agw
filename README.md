# agentgateway as a credential proxy for AWS IAM Credential Broker

AWS IAM Credential Broker (preview, Nov 2026) returns the OAuth access token or API key to
the code that calls it. In this demo the agent never calls the broker and never sees the
credential. agentgateway authenticates the agent, calls the broker on the agent's behalf,
and injects the credential into the upstream request. AWS IAM still enforces which
credentials each agent may use, and CloudTrail attributes every broker call to the agent.

Built on stock **agentgateway v1.7.0** (`cr.agentgateway.dev/agentgateway:v1.7.0`, rev
`26f5aebe`). It uses config only, with no custom code. Region `us-west-2`.

Two models run side by side on ECS Fargate, and both work:

- **Model 2** (`agentgateway`): the gateway calls the broker under a gateway-held role.
- **Model 5b** (`agentgateway-5b`): the gateway has no AWS credentials and forwards the agent's
  own signature.

`./walkthrough.sh` sets the demo up and walks through both, one command at a time (see "Run it").

See [docs/trust-models.md](docs/trust-models.md) for these and the other models, weakest to
strongest.

## Reviewing this repo

Read in this order:

1. **This README:** what runs today and what was found.
2. **[docs/trust-models.md](docs/trust-models.md):** models 0–5b, weakest to strongest, with the
   evaluation questions and the check results at the end.
3. **[docs/decisions.md](docs/decisions.md):** every decision (D1–D28) with why, alternatives,
   tradeoffs, and status. Incidents are included (D12).
4. **[docs/plan.md](docs/plan.md):** the phases and how they map to the models.
5. **[checks/README.md](checks/README.md):** the feasibility checks behind the phase 3 decision,
   with results.
6. **[docs/walkthrough.md](docs/walkthrough.md):** both models step by step against the live
   deployment: every command, where it runs, and what to look for. `./walkthrough.sh` runs the same
   steps one command at a time.

Layout:

| Path | What |
|---|---|
| `aws/` | Shared AWS resources (IAM, Cognito, broker pool and providers, search key), verification, and full teardown. State is in `aws/.state.env` (gitignored). |
| `local/` | Docker compose deployment, config templates (`*.yaml.tmpl`, shared with ECS), and `demo.sh`. |
| `ecs/` | Fargate deployment (model 2: `10-infra.sh`, `20-deploy.sh`; model 5b: `30-model5b.sh`, `gateway-5b.yaml.tmpl`), the agent task script, task definitions, `demo.sh [5b]`, the two agent signers (`sigv4_sign.py`, standard library; `sdk_sign.py`, boto3), complete Python clients for both models for comparison (`client_model2.py`, `client_model5b.py`), `agent-shell.sh`, and ECS teardown. |
| `walkthrough.sh` | The entry point: status, up, reset, down, and the step-by-step walkthrough of both models. |
| `checks/` | Self-cleaning feasibility checks for phase 3 (C1–C7; C7 is local only). |
| `docs/` | Trust models, decisions, the plan, and the walkthrough. |

## AWS IAM concepts used here

Both models rely on a few IAM building blocks. If you know them, skip to model 2.

- **Role.** An AWS identity with permissions but no password or long-term keys. Each agent
  has one (`agwcb-research-agent`, `agwcb-billing-agent`), and so does the model 2 gateway. A
  role's **trust policy** says who may use it. Its **permissions policy** says what it may do.
- **Role session (assuming a role).** Using a role means "assuming" it: STS (AWS's token
  service) checks the trust policy and returns **temporary credentials**: an access key ID, a
  secret key, and a session token, valid for a limited time (an hour in this demo). That set of credentials is a *role
  session*. On ECS, the task's **task role** is assumed for you, and the AWS SDK in the container
  picks up the credentials automatically.
- **Session name.** A label the caller chooses when it assumes a role. It appears in the
  session's ARN, `arn:aws:sts::<account>:assumed-role/<role>/<session name>`, and so in every
  CloudTrail entry for calls made with that session.
- **Tags.** Key/value labels on AWS things.
  - A *resource tag* is on the thing being accessed. Each Credential Broker provider here
    carries `agent=<the one agent allowed to use it>`.
  - A *principal tag* is on the caller. It is either set on the role itself, or passed as a
    **session tag** when the role is assumed (this needs `sts:TagSession` permission). A session
    tag applies only to that one session.
- **ABAC (attribute-based access control).** A policy that compares tags instead of listing
  resources. Both models use the same condition:
  `aws:ResourceTag/agent == ${aws:PrincipalTag/agent}`, which means "the caller may use a
  provider only if the provider's `agent` tag matches the caller's `agent` tag". Adding an
  agent or a provider means tagging it, not editing the policy.
- **SigV4 signing.** Every AWS API call is signed with the secret key over the method, path,
  chosen headers, a hash of the body, and a timestamp. AWS recomputes the signature to know who
  is calling and that nothing changed. The secret key never travels; the session token does,
  but is useless without the key. A signature expires after about 5 minutes. A signed request
  can be sent by anyone, but changing any signed part breaks it. Model 5b depends on this.
- **VPC endpoint (PrivateLink).** A private entrance to an AWS service inside your own network
  (VPC), with a security group that controls who can reach it. A policy condition on
  `aws:SourceVpce` allows a call only if it arrived through that endpoint.
- **AWS-signed identity token** (`sts:GetWebIdentityToken`, outbound identity federation). A
  role can ask STS for a JWT, signed by AWS, that says "the caller is this role" (`sub` = the
  role ARN) for a given audience. Non-AWS systems such as agentgateway can verify it with AWS's
  public keys. It grants no AWS access by itself. Here it is how an agent proves its identity
  to the gateway.
- **CloudTrail.** AWS's audit log. It records each API call with the session ARN that made it,
  so you can see which role and session name fetched each credential.

How the models use them:

| | Model 2 | Model 5b |
|---|---|---|
| Who signs the broker call | The gateway, as role `agwcb-credbroker-access` | The agent, as its own task role |
| Where the agent's `agent` tag comes from | A session tag the gateway sets when it assumes `agwcb-credbroker-access` once per agent (session name = agent name) | A tag on the agent's own role |
| Why the agent can't call the broker itself | Its role has no broker permission | Its permission requires `aws:SourceVpce` = the endpoint, and only the gateway can reach the endpoint |
| CloudTrail shows | `assumed-role/agwcb-credbroker-access/<agent>` | the agent's own task role session |

### Can an agent tag itself as another agent?

No. In both models the `agent` tag comes from something the agent doesn't control.

**Model 5b: the tag is on the agent's role.**
- Changing a role's tags takes its own permissions (`iam:TagRole`, `iam:UntagRole`). The agent
  roles have only two permissions: get the identity token, and call the broker through the
  endpoint. Only an admin can retag them.
- The tag reaches the broker call through the signature. AWS works out the caller from the
  signature and reads that role's tags itself; nothing in the request claims a tag. If
  research-agent signs a request for billing-agent's provider, IAM still sees
  `agent=agwcb-research-agent` and refuses.
- The one way to override a role's tag is a session tag with the same key, passed when the role
  is assumed. That needs permission to call `sts:AssumeRole` and `sts:TagSession` on the role,
  and a trust policy that allows it. The agent has neither: ECS assumes the task role for it
  without tags, and the agent can't assume roles.
- Gap in this demo: the agent roles' trust policy (`aws/10-iam.sh`, `Operator` statement) lets
  the operator's SSO role use `sts:TagSession`. In principle, the operator could assume
  `agwcb-research-agent` with `agent=agwcb-billing-agent` and get billing-agent's provider. The
  operator is an admin anyway, and nothing in the demo passes session tags to agent roles. In a
  real setup, the agent roles' trust policy should not allow `sts:TagSession`.

**Model 2: the gateway sets the tag.** The agent never touches IAM tags.
1. The agent's JWT comes from `sts:GetWebIdentityToken`, and AWS sets `sub` to the role that
   actually made the call. research-agent can only get a token that says research-agent, and
   the gateway checks AWS's signature on it.
2. The gateway derives the tag from `sub` (strips the ARN prefix) and puts it in a header that
   it sets itself. The callout passes on none of the agent's headers
   (`includeRequestHeaders: [x-agwcb-none]`), so the agent can't slip in its own value.
3. Only the gateway may assume `agwcb-credbroker-access`. Its trust policy allows just the
   gateway role, requires an `agent` tag, and allows only `agent` as a tag key, with a value
   matching `agwcb-*`.

So in model 2 the tag is only as trustworthy as the gateway. A compromised or misconfigured
gateway can tag a session as any agent, and IAM will believe it. Model 5b removes this: the
gateway holds no AWS credentials, and the tag comes from the agent's own role.

In both models, tagging a broker provider wrongly takes permission to tag provider resources,
which only an admin has. Which agent may use which provider comes down to who can write tags.

## Model 2: the gateway calls the broker

```
agent (IAM role agwcb-<agent>)
  │  sts:GetWebIdentityToken aud=agentgateway  → AWS-signed JWT, sub = agent's role ARN
  ▼
agentgateway (IAM role agwcb-gateway)
  1. jwtAuth        validate the JWT against the account's outbound-federation JWKS
  2. extAuthz HTTP  POST credentialbroker.us-west-2.api.aws/{oauth2/token | GetApiKey}
                    signed with SigV4 as agwcb-credbroker-access, assumed with session tag
                    agent=<agent> and session name <agent>
  3. authorization  the gateway's per-route allow list
  4. backendAuth    inject "Authorization: Bearer <token>" or "x-api-key: <key>"
  ▼
mock SaaS (orders: Cognito OAuth M2M; search: static API key)
```

IAM (see `aws/10-iam.sh`):

| Role | Can do |
|---|---|
| `agwcb-research-agent`, `agwcb-billing-agent` | Only `sts:GetWebIdentityToken` with `sts:IdentityTokenAudience = agentgateway`. No broker access (model 5b adds it, but only through the VPC endpoint). |
| `agwcb-gateway` | Only `sts:AssumeRole` + `sts:TagSession` on `agwcb-credbroker-access`. No broker access. |
| `agwcb-credbroker-access` | Trusts only the gateway role, and only with an `agent` tag. Allows `GetOAuthToken`/`GetApiKey` where `aws:ResourceTag/agent == ${aws:PrincipalTag/agent}`. |

Providers are tagged with the one agent allowed to use them:

| Provider | Type | Tag |
|---|---|---|
| `agwcb-orders-oauth` | OAuth client credentials (Cognito) | `agent=agwcb-billing-agent` |
| `agwcb-search-apikey` | API key | `agent=agwcb-research-agent` |

### What the model 2 demo shows

Step by step: `./walkthrough.sh 2-4`. Unattended: `./ecs/demo.sh`, or `./local/demo.sh` in Docker.
The same steps run locally and on ECS. On ECS, step 8 fails with a connection timeout
instead of a 401, because the mock SaaS accepts traffic only from the gateway.

1. billing-agent → `/orders`: 200. A Cognito token is fetched by the gateway and injected.
2. research-agent → `/search`: 200. An API key is fetched by the gateway and injected.
3. research-agent → `/orders`: 403 from the gateway allow list. The broker is not called.
4. billing-agent → `/search`: 403 from the gateway allow list.
5. research-agent → `/misconfigured/orders`: this route has no allow list, so the gateway
   calls the broker anyway, and **IAM** denies it (`AccessDeniedException`). This is defense
   in depth.
6. billing-agent → `/misconfigured/orders`: 200.
7. No identity: 401.
8. The agent goes straight to the SaaS without a credential: 401.
9. The agent calls Credential Broker with its own role: `AccessDeniedException`.

The gateway access log records `agent` and `credential.provider` and never the credential.
CloudTrail shows each `GetOAuthToken`/`GetApiKey` as
`assumed-role/agwcb-credbroker-access/<agent>`.

## Model 5b: the agent signs, the gateway sends

```
agent (IAM role agwcb-<agent>, tagged agent=agwcb-<agent>)
  │  JWT (as model 2) + x-agent-amz-{date,security-token,authorization,body}:
  │  the agent's own SigV4 signature of POST /oauth2/token (or /GetApiKey), for Host = the broker
  │  VPC endpoint's DNS name, and the body it signed. Any AWS SDK can produce it (D25).
  ▼
agentgateway-5b (no task role, no AWS credentials)
  1. jwtAuth + allow list, as model 2
  2. extAuthz HTTP  only if the signed body is exactly the route's allowed request (CEL),
                    copies the signature headers, sends those bytes to the endpoint
  3. backendAuth    injects the token; the x-agent-amz-* headers are stripped
  ▼
mock SaaS
```

The agent's role may call the broker for providers tagged with its own `agent` tag, only with
`aws:SourceVpce` = the endpoint. Only `agentgateway-5b`'s security group can reach the endpoint.
So neither the agent alone (no network path) nor the gateway alone (no signature, no AWS
identity) can get a credential. CloudTrail records each broker call as the agent's own role
session.

The cost is on the client. Besides the JWT, the agent must know each route's broker request,
sign it for every call, and send four extra headers. Model 2's client only sends the JWT.
[docs/walkthrough.md](docs/walkthrough.md) step 6 explains each header and shows both clients
side by side, in full.

### The private endpoint, and what it does and doesn't stop

![Model 5b network: only agentgateway-5b can reach the broker endpoint; the agent's direct and public paths fail](docs/diagrams/model-5b-network.svg)

`ecs/30-model5b.sh` creates an interface endpoint (PrivateLink) for Credential Broker in the
demo's VPC. It is a set of network interfaces with private IP addresses, one per subnet. A request
sent to them reaches Credential Broker over AWS's own network, and AWS records which endpoint it
came through. Three settings make the endpoint the only way an agent can use its broker
permission:

1. **A security group on the endpoint.** `agwcb-cb-vpce` admits port 443 only from the security
   group `agwcb-gateway-5b`. The agents run in `agwcb-agents`. The agent knows the endpoint's name
   (it signs for it), but its connections time out (7.7).
2. **`aws:SourceVpce` in the agent role's policy.** AWS sets this key from the endpoint the
   request actually came through. It isn't a header, so the caller can't supply it. A call
   through the public endpoint has no `aws:SourceVpce`, and IAM denies it (7.8). A call through
   any other endpoint, in another VPC or account, has a different id and is also denied.
3. **Private DNS off.** `credentialbroker.us-west-2.api.aws` still resolves to the public
   endpoint for everything in the VPC. That includes the model 2 gateway, which the endpoint's
   security group would otherwise block. Only `agentgateway-5b` uses the endpoint's own DNS name.

So every way to get a credential needs both the agent's signature, which only the agent can make,
and a connection from `agwcb-gateway-5b`, which only the gateway has. Nothing the agent's role
can do changes that. It has no IAM, EC2 or ECS permissions: only the identity token, the broker
through the endpoint, and, during the walkthrough, `ssmmessages` for ECS Exec. It can't retag
itself, edit its policy, change a security group, or start a task somewhere else.

**The endpoint is not airtight, though.** It is a network control. People who can change the
network or IAM can get around it, even though the agent can't:
- **Whoever launches a task chooses its security groups.** Someone allowed to run tasks with an
  agent role (`ecs:RunTask` and `iam:PassRole`) could start an agent task in
  `agwcb-gateway-5b`. 7.7 would then succeed, and the agent would get the raw token.
- **Whoever can edit `agwcb-cb-vpce`'s rules,** or the agent roles' policy, can reopen the path.
- **A compromised `agentgateway-5b`** is in the right place but has no keys. It can't request new
  credentials. It can resend a signed request it receives, but only for that exact request and
  for about 5 minutes (7.9). Like any credential proxy, it also sees the tokens it injects.
- **The endpoint has no endpoint policy** (the default allows everything). An endpoint policy
  limited to the agent roles and the two broker actions would add a second check at the
  endpoint. Whether Credential Broker supports endpoint policies is untested.

### Locking down the network for production

Model 5b is only as strong as the controls on the endpoint's security group. The demo does not
set up the controls below. Each one is marked with what is known about it.

1. **Make the boundary an account boundary.** Put `agentgateway-5b` and the broker VPC endpoint
   in a dedicated egress account or VPC, and run the agents in a different account. People who
   can launch agent tasks then can't place one in the gateway's security group unless they also
   have access to the egress account.
   - **Untested:** whether Credential Broker honors `aws:SourceVpce` when the endpoint is owned by
     a different account than the agent role. The demo tested a same-account endpoint only (C5b).
     The [condition key reference](https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_policies_condition-keys.html)
     does not cover this case. The newer `aws:VpceAccount` key does not list Credential Broker,
     and AWS warns that using it with unlisted services can give unintended results.
2. **Restrict who can launch agent tasks.** IAM conditions can't restrict the security groups of a
   task (checked 2026-12-07 in the
   [ECS service authorization reference](https://docs.aws.amazon.com/service-authorization/latest/reference/list_amazonelasticcontainerservice.html)):
   - There is no ECS condition key for security groups.
   - `ecs:subnet` and `ecs:auto-assign-public-ip` exist, but only on `CreateService` and
     `UpdateService`. `RunTask` and `StartTask` don't support them.

   So restrict the actions themselves. Allow `ecs:RunTask`, `ecs:StartTask`, `ecs:CreateService`,
   `ecs:UpdateService`, and `iam:PassRole` on the agent roles (with
   `iam:PassedToService = ecs-tasks.amazonaws.com`) only for the deployment pipeline.
3. **Restrict who can change the boundary.** Use SCPs so that only the platform team can:
   - modify or delete the endpoint (`ec2:ModifyVpcEndpoint`, `ec2:DeleteVpcEndpoints`);
   - change the endpoint's security group rules (`ec2:AuthorizeSecurityGroupIngress`,
     `ec2:ModifySecurityGroupRules`, `ec2:RevokeSecurityGroupIngress`);
   - change the agent roles' policies and tags (`iam:PutRolePolicy`, `iam:AttachRolePolicy`,
     `iam:UpdateAssumeRolePolicy`, `iam:TagRole`, `iam:UntagRole`).
4. **Detect a bypass.** Each broker call in CloudTrail records the signer's access key id and the
   `vpcEndpointId`. The gateway logs the same access key id as `signer.accessKeyId` (verified on
   ECS, see model 5b in [docs/trust-models.md](docs/trust-models.md)). A broker call through the
   endpoint with no matching gateway log line means something other than the gateway used the
   endpoint. Alert on it. Also alert on changes to the endpoint, its security group, and the
   agent roles (EventBridge rules on the CloudTrail events above).
5. **Add an endpoint policy, if Credential Broker supports one.** Limit it to the agent roles,
   `GetOAuthToken` and `GetApiKey`, and the pool's providers. **Untested.** It adds a check at the
   endpoint, but it does not stop an agent task that runs in the gateway's security group: that
   task is an allowed agent role.

See also "The network is part of the trust boundary" in [docs/trust-models.md](docs/trust-models.md).

### What the model 5b demo shows

Step by step: `./walkthrough.sh 5-7`. Unattended: `./ecs/demo.sh 5b`.

The agent signs with a small standard-library signer and with a normal boto3 call that is never
sent; both get a credential. These all fail: a JWT without a signature, a body the route doesn't
allow, a body that differs from the signed one, the agent going to the endpoint itself, and the
agent going to the public endpoint. See the results table under model 5b in
`docs/trust-models.md`.

## Run it

Requirements: AWS CLI ≥ 2.42.7 (`aws credentialbroker`), bash, jq, outbound identity federation
enabled in the account (`aws iam get-outbound-web-identity-federation-info`). Optional: the Session
Manager plugin (`brew install --cask session-manager-plugin`), so agent commands run over ECS Exec in
seconds instead of as one-off tasks (about a minute each).

One script manages the ECS demo and walks through both models:

```bash
aws sso login
./walkthrough.sh status        # what is deployed and running, and what is missing
./walkthrough.sh up            # create or start whatever is missing, then status (≈15 min from nothing)
./walkthrough.sh               # the walkthrough: steps 1-8, one command at a time (--list, --help)
./walkthrough.sh 6-            # start at step 6 (model 5b)
./walkthrough.sh reset         # back to the starting point: stop agent tasks, restart the gateways
./walkthrough.sh down          # delete the ECS deployment (down --all: everything, including IAM and the broker)
./walkthrough.sh logs 2|5b     # a gateway's access log, one line per request
./walkthrough.sh trail         # Credential Broker calls in CloudTrail
```

Each walkthrough command is shown before it runs, with what to look for. Laptop commands can be pasted
as they are. Agent commands run inside a Fargate task whose task role is the agent, the same shell
that `./ecs/agent-shell.sh` opens. [docs/walkthrough.md](docs/walkthrough.md) has every command with
a fuller explanation, under the same numbers; `./walkthrough.sh check-doc` checks the two match.

What `walkthrough.sh` calls, if you want the pieces:

| Script | Does |
|---|---|
| `aws/10-iam.sh` | IAM roles and policies (re-run is safe) |
| `aws/20-cognito.sh` | Cognito pool and M2M client for the orders API |
| `aws/30-broker.sh` | Credential Broker pool and the two tagged providers |
| `aws/35-search-key.sh` | sets (or rotates) the search API key in the broker and Secrets Manager |
| `aws/40-verify-iam.sh` | checks the IAM design with the CLI only (walkthrough step 4) |
| `ecs/10-infra.sh` | execution role, log group, security groups, Cloud Map `agwcb.local`, cluster |
| `ecs/20-deploy.sh` | task definitions, gateway and mock SaaS services (re-run to roll config) |
| `ecs/30-model5b.sh` | model 5b: broker VPC endpoint, agent role policy and tag, `agentgateway-5b` |
| `ecs/99-teardown.sh`, `aws/99-teardown.sh` | delete the ECS deployment, or everything (both ask first) |

Also there: `./ecs/demo.sh` and `./ecs/demo.sh 5b` run each model's demo unattended (one task per
agent, output from CloudWatch), and `./ecs/agent-shell.sh billing-agent` opens a shell as an agent
to type the walkthrough's agent commands yourself.

Local Docker (model 2 only; agents borrow your SSO session to assume their roles):

```bash
./local/up.sh            # renders config, assumes agwcb-gateway (1h), starts containers
./local/demo.sh          # model 2's demo steps
```

Ports: agentgateway on `localhost:3300`, mock SaaS on `localhost:4400`.

On ECS:
- The gateway's task role is `agwcb-gateway`. The AWS SDK's default chain picks it up, with no
  credentials file.
- Each agent's task role is its identity. `GetWebIdentityToken` gives `sub =
  arn:aws:iam::<acct>:role/agwcb-<agent>`, the same as in the local setup.
- Security groups:
  - The gateway accepts traffic only from agents.
  - The mock SaaS accepts traffic only from the gateway, so step 8 fails with a connection
    timeout instead of a 401.
- Agents find the gateway at `agentgateway.agwcb.local` (Cloud Map).

## Findings from the spike

- **Credential Broker rejects requests with no `User-Agent`.** The response is an HTML
  `403 Forbidden` page from the front end, not a JSON AWS error. agentgateway's `extAuthz`
  callout sends no User-Agent by default, so the config sets one in `addRequestHeaders`.
  This cost the most time: HTTP/2 vs 1.1 and `host:port` were both ruled out first.
- **The callout request does not carry the agent's JWT claims.** CEL in the callout's
  `backendAuth.aws.assumeRole` (session name, tags) is evaluated against the callout
  request, not the agent's request. The agent id is therefore passed in a header that
  agentgateway sets itself (`x-agwcb-agent` via `addRequestHeaders`), and the tag
  expressions read `request.headers["x-agwcb-agent"]`. The agent cannot inject that header,
  because `includeRequestHeaders` lists only a header that is never present.
- **`authorization` runs after `extAuthz`** (`proxy/httpproxy.rs`), so the broker call is
  wrapped in `extAuthz.conditional` with the same condition as the allow list. Otherwise a
  denied agent would still trigger a broker call.
- **The extAuthz cache also caches denials** (401/403) for the TTL. Restart the gateway
  after fixing IAM, or the old denial sticks for 5 minutes.
- **Broker error bodies reach the agent.** On an IAM denial (step 5) the agent sees AWS's
  error message, including role and provider ARNs. It is not a credential, but a
  production config should replace the body.
- **IAM checks that work:** the agent tag check (`aws:ResourceTag` vs
  `${aws:PrincipalTag/...}`) works for both `GetOAuthToken` and `GetApiKey`.
  `sts:IdentityTokenAudience` restricts which audiences an agent may mint.
- **`expiresAt` is a timestamp.** The demo uses a fixed 5-minute cache TTL rather than
  deriving it.
- **agentgateway logs its raw config at startup** (`state_manager.rs`, `loaded config from
  ...`). With `-c` (inline config, which the shell-less image needs on ECS), the log line holds
  the whole config. The first ECS deploy put the mock SaaS's API key into CloudWatch this way.
  The key was rotated (`aws/35-search-key.sh`), and the log stream and task definition were
  deleted. The fix uses agentgateway's own `${VAR}` expansion: expansion happens after the log
  line, so the config keeps a literal `${SEARCH_API_KEY}`. ECS injects the value from Secrets
  Manager, and local compose injects it from an env file. The gateway's config holds no secrets.
- **No Intel-Mac build.** The v1.7.0 release has no `darwin-amd64` binary, so locally the
  official container image is used.

Phase 3 findings (2026-12-01; details in `checks/README.md` and `docs/decisions.md`):

- **AWS won't let an AWS-issued JWT become AWS credentials again in the same partition.**
  `CreateOpenIDConnectProvider` for the account's outbound-federation issuer fails with "same
  partition is not supported". So "the gateway calls `AssumeRoleWithWebIdentity` with the
  agent's token" is impossible with AWS-issued agent JWTs (D17).
- **Credential Broker has a PrivateLink endpoint** (`com.amazonaws.<region>.credentialbroker`),
  and IAM enforces `aws:SourceVpce` on `GetOAuthToken`.
- **A SigV4-signed broker request can be sent by someone other than the signer.**
  - The response, which holds the token, goes to the sender.
  - Stock agentgateway, with no AWS credentials, can forward an agent's signature with
    `extAuthz` `addRequestHeaders` plus a `body`: first pinned in the config, now the agent's own
    signed bytes after a CEL field check (D25).
  - Neither side can change the request alone.
  - Sign Host without `:443`.
- **Signed requests can be replayed within the signature window, about 5 minutes.** One signature
  was accepted through the gateway at 0–4 min and rejected from 5 min.
- **Credential Broker returns the same cached token to different IAM callers** for the same
  provider and scopes (D21). Tokens are per provider, not per agent.
- **A newly available VPC endpoint can time out** on the first requests for several seconds.

Phase 3 build findings (2026-12-02; details in D23):

- **The `extAuthz` callout has a 2 s default timeout.** On the first model 5b run every signed
  callout hit it. Set `http.requestTimeout` in the callout target's `policies`.
- **agentgateway shell-expands the whole config, comments included.** A `$` in CEL (a regex end
  anchor, `$1`) or in a comment breaks loading or gets substituted.
- **Headers removed by `requestHeaderModifier` are gone by the time the access log is written.**
  To log something from them, capture it in `extAuthz` `metadata`, which is evaluated against
  the agent's request.
- **agentgateway tries to write a generated session key back into its config file.** With a
  read-only file it logs a warning and carries on.
- **SDKs don't produce the same JSON bytes** (D25). boto3 writes spaces after `,` and `:`, so a body
  pinned in the gateway breaks SDK signatures. The gateway now checks the fields of the body the
  agent signed and sends those bytes. The check needs a length comparison as well as a field
  comparison: CEL `json()` keeps the last duplicate key, so a duplicate-key body passes the
  comparison alone (C7).

## Next

See [docs/plan.md](docs/plan.md). Phases 0 (local), 1 (ECS, model 2), and 3 (ECS, model 5b) are
done. Phase 2 is dropped. Phase 2b (EKS with IAM agent and workload identity) and phase 4
(AAuth) are optional.

## License

Apache License 2.0. See [LICENSE](LICENSE).
