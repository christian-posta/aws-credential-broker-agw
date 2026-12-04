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
  `ecs/demo.sh` (or `local/demo.sh` in Docker).
- **Model 5b** (`agentgateway-5b`): the gateway has no AWS credentials and forwards the agent's
  own signature. `ecs/demo.sh 5b`.

See [docs/trust-models.md](docs/trust-models.md) for these and the other models, weakest to
strongest.

## Reviewing this repo

Read in this order:

1. **This README:** what runs today and what was found.
2. **[docs/trust-models.md](docs/trust-models.md):** models 0–5b, weakest to strongest, with the
   evaluation questions and the check results at the end.
3. **[docs/decisions.md](docs/decisions.md):** every decision (D1–D25) with why, alternatives,
   tradeoffs, and status. Incidents are included (D12).
4. **[docs/plan.md](docs/plan.md):** the phases and how they map to the models.
5. **[checks/README.md](checks/README.md):** the feasibility checks behind the phase 3 decision,
   with results.
6. **[docs/walkthrough-5b.md](docs/walkthrough-5b.md):** model 5b by hand, from a shell inside an
   agent task (`ecs/agent-shell.sh`): inspect, sign, call, then try to break it.

Layout:

| Path | What |
|---|---|
| `aws/` | Shared AWS resources (IAM, Cognito, broker pool and providers, search key), verification, and full teardown. State is in `aws/.state.env` (gitignored). |
| `local/` | Docker compose deployment, config templates (`*.yaml.tmpl`, shared with ECS), and `demo.sh`. |
| `ecs/` | Fargate deployment (model 2: `10-infra.sh`, `20-deploy.sh`; model 5b: `30-model5b.sh`, `gateway-5b.yaml.tmpl`), the agent task script, task definitions, `demo.sh [5b]`, the two agent signers (`sigv4_sign.py`, standard library; `sdk_sign.py`, boto3), `agent-shell.sh`, and ECS teardown. |
| `checks/` | Self-cleaning feasibility checks for phase 3 (C1–C7; C7 is local only). |
| `docs/` | Trust models, decisions, and the plan. |

## How it works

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
| `agwcb-research-agent`, `agwcb-billing-agent` | Only `sts:GetWebIdentityToken` with `sts:IdentityTokenAudience = agentgateway`. No broker access. |
| `agwcb-gateway` | Only `sts:AssumeRole` + `sts:TagSession` on `agwcb-credbroker-access`. No broker access. |
| `agwcb-credbroker-access` | Trusts only the gateway role, and only with an `agent` tag. Allows `GetOAuthToken`/`GetApiKey` where `aws:ResourceTag/agent == ${aws:PrincipalTag/agent}`. |

Providers are tagged with the one agent allowed to use them:

| Provider | Type | Tag |
|---|---|---|
| `agwcb-orders-oauth` | OAuth client credentials (Cognito) | `agent=agwcb-billing-agent` |
| `agwcb-search-apikey` | API key | `agent=agwcb-research-agent` |

## Run it

Requirements: AWS CLI ≥ 2.42.7 (`aws credentialbroker`), Docker, outbound identity federation
enabled in the account (`aws iam get-outbound-web-identity-federation-info`).

Shared AWS resources, used by both deployments:

```bash
./aws/10-iam.sh          # IAM roles and policies (re-run is safe)
./aws/20-cognito.sh      # Cognito pool + M2M client for the orders API
./aws/30-broker.sh       # Credential Broker pool + two tagged providers
./aws/35-search-key.sh   # sets (or rotates) the search API key in the broker and Secrets Manager
./aws/40-verify-iam.sh   # checks the IAM design with the CLI only
./aws/99-teardown.sh     # deletes everything, including ECS (asks first)
```

Local (Docker). Agents borrow your SSO session to assume their roles:

```bash
./local/up.sh            # renders config, assumes agwcb-gateway (1h), starts containers
./local/demo.sh          # the walkthrough
```

Ports: agentgateway on `localhost:3300`, mock SaaS on `localhost:4400`.

ECS (Fargate, default VPC). Every workload runs as its own task role:

```bash
./ecs/10-infra.sh        # execution role, log group, security groups, Cloud Map agwcb.local, cluster
./ecs/20-deploy.sh       # task definitions + gateway and mock SaaS services (re-run to roll config)
./ecs/demo.sh            # runs each agent as a one-off task and prints its output from CloudWatch
./ecs/30-model5b.sh      # model 5b: broker VPC endpoint, agent role policy, gateway agentgateway-5b
./ecs/demo.sh 5b         # the model 5b walkthrough, unattended (2-3 min: the SDK step installs boto3)
./ecs/agent-shell.sh billing-agent   # a shell inside an agent task (ECS Exec), for docs/walkthrough-5b.md
./ecs/99-teardown.sh     # removes only the ECS deployment, including model 5b (asks first)
```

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

## Model 5b (`ecs/demo.sh 5b`)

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
identity) can get a credential. The demo signs with both a small standard-library signer and a
normal boto3 call that is never sent. It shows a JWT without a signature, a body the route
doesn't allow, a body that differs from the signed one, the agent going to the endpoint itself,
and the agent going to the public endpoint all failing. CloudTrail records each broker call as the agent's own role session. See
the results table under model 5b in `docs/trust-models.md`.

## What the demo shows (`local/demo.sh`)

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
