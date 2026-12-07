# agentgateway as a credential proxy for AWS IAM Credential Broker: trust models

Status: draft, updated 2026-12-03. Checks are in `../checks/`. Decisions are in `decisions.md` (D-n).
Based on agentgateway v1.7.0 (`26f5aebe`) and the AWS IAM Credential Broker public preview
(data plane API `2026-07-01`, AWS CLI 2.42.7: `aws credentialbroker`, `aws credentialbroker-control`).

## Goal

The agent never holds the downstream credential (OAuth access token or API key).
agentgateway gets the credential from Credential Broker and injects it on the upstream
request. The credential it gets depends on the agent's authenticated identity.

## Facts that constrain the design

- **IAM identity policies are the only access control.** Credential Broker has no
  resource-based policies on pools or providers.
- **The caller's IAM session is the only identity input.** `GetOAuthToken` takes
  `credentialProviderArn`, `grantType`, `scopes`, `audiences`, `resources`,
  `customParameters`, `forceAuthentication`, `sessionUri`. There is no agent or subject
  field. Whoever signs the SigV4 request is "who".
- **Provider tags work in conditions.** AWS documents `aws:ResourceTag/<key>` on
  `GetOAuthToken`.
- **The broker does not set token lifetime.** The issuing authorization server does.
  The broker caches a token for at most 1 hour, but that does not shorten the token.
  `expiresAt` is absent when the server reports no expiry. API keys are static.
- **Whoever calls the broker holds the raw credential.** So for each model the real
  question is: *who is able to call the broker as agent A?*

## Evaluation questions

1. Can the agent get the raw credential? (This must be **no**.)
2. Does AWS IAM enforce which providers agent A can use, or does only the gateway?
3. Who can get agent A's credentials *without agent A taking part*? This is the blast
   radius if the gateway is compromised.
4. Does CloudTrail attribute each broker call to the agent?
5. Does it work with stock agentgateway 1.7.0 config?

## Summary

| # | Model | Agent can get raw credential | Per-agent enforcement in IAM | Can act as agent A without A | CloudTrail shows agent | Stock 1.7 config |
|---|---|---|---|---|---|---|
| 0 | Agent calls broker directly (AWS default) | **Yes** | Yes (agent role) | n/a | Yes | n/a |
| 1 | Gateway role granted all providers | No | No | Gateway, at any time | No | Yes |
| 2 | Gateway + ABAC session tag (**demo**) | No | Yes (tag match) | Gateway, at any time | Yes | Yes |
| 3 | Gateway + one IAM role per agent | No | Yes (role lists provider ARNs) | Gateway, at any time | Yes | No |
| 4 | Agent JWT → `AssumeRoleWithWebIdentity`, as is | **Yes (gap)** | Yes | Only with A's live token | Yes | No |
| 5a | Identity-provider two-party exchange + audience separation | No | Yes | No single party; needs A's live token **and** the gateway's client credential | Yes | No (ext_authz service + identity provider) |
| 5b | **Agent signs, gateway sends**, bound to a broker VPC endpoint | No | Yes (the agent's own role) | No single party; needs A's fresh signature over the exact request **and** the gateway's network position | Yes (A's own role session is the caller) | **Yes** (running on ECS), plus signing in the agent (a normal AWS SDK call stopped before sending, D25) |

Model 4 is stronger than model 3 against a compromised gateway, but it fails the main goal. Model
5 closes that gap, in two variants:
- **5a** leans on an identity provider.
- **5b** leans on SigV4 plus a VPC endpoint, and runs on stock agentgateway 1.7.

With AWS-issued agent JWTs, model 4 (and anything built on it) can't be set up: IAM refuses to
trust AWS's own STS issuer within the same partition (see model 4).

Mapping to the phase plan (`plan.md`):
- Phase 1 = model 2.
- Phase 3 design 3a = model 4 + network binding (not possible).
- 3b = model 5a.
- 3c = model 5b (chosen; built and running on ECS, `ecs/30-model5b.sh`).

---

## Model 0: agent calls the broker directly (baseline)

The agent's IAM role has `credentialbroker:GetOAuthToken` / `GetApiKey` on its
providers. The agent's code gets the access token or API key and calls the API itself.

- The token is in agent memory. It can reach the model context, logs, and tool output,
  and prompt injection can exfiltrate it.
- Its useful life is whatever the authorization server issued (often hours). For API
  keys it never expires.
- Use this as the "before" in the demo.

## Model 1: the gateway role is granted every provider

agentgateway calls the broker with its own role. That role has
`GetOAuthToken`/`GetApiKey` on `*`. The gateway alone decides which agent gets which
provider (`jwtAuth` + `authorization` CEL).

- The agent never sees the token.
- IAM does not enforce per-agent access, so a config mistake hands any credential to
  any agent.
- CloudTrail shows only the gateway.
- A gateway compromise exposes every credential in the pool.

## Model 2: gateway + ABAC session tag (demo target, stock 1.7)

Flow:

1. The agent calls agentgateway with its JWT. Example: an EKS projected
   service-account token with `aud=agentgateway`.
2. `jwtAuth` validates the token. `authorization` CEL limits which routes the agent can
   use.
3. `extAuthz` (HTTP protocol) calls
   `POST https://credentialbroker.<region>.api.aws/oauth2/token` (or `/GetApiKey`).
   The callout target carries `backendAuth.aws`. That signs the call with SigV4 under
   `assumeRole: credbroker-access`, with session tag `agent=<id>` and session name
   `<id>` (both CEL).
4. CEL response metadata puts `accessToken` / `apiKey` into `extauthz.*`. The result is
   cached per (agent, provider, scopes) with a TTL taken from `expiresAt`.
5. `backendAuth.key` with `expression: '"Bearer " + extauthz.token'` injects the
   credential into the upstream request.

agentgateway features this relies on (v1.7.0):

| Feature | Source |
|---|---|
| `extAuthz` HTTP callout with CEL body, cache, and response metadata | `examples/traffic-token-exchange/extauthz/config.yaml` |
| Backend policies, including `backendAuth`, on the `extAuthz` target | `crates/agentgateway/src/types/local.rs:2786` |
| `aws.assumeRole` with CEL session name and session tags | `crates/agentgateway/src/http/auth/aws.rs:132` |
| `backendAuth.key` value from a CEL expression | `crates/agentgateway/src/http/auth/mod.rs:182` |

The callout request does not carry the original request's JWT claims
(`http/ext_authz.rs:792` copies only the tracing span). So the agent id goes onto the
callout as a header set with `addRequestHeaders` (CEL over the original request). The tag
expressions then read it with `request.headers["x-agent-id"]`. The agent cannot spoof
that header, for two reasons:

- `includeRequestHeaders` lists exactly which agent headers reach the callout.
- `addRequestHeaders` overwrites any header with the same name.

IAM:

- **Gateway role** (agentgateway's own IAM role, through EKS Pod Identity or IRSA):
  only `sts:AssumeRole` + `sts:TagSession` on `credbroker-access`.
- **`credbroker-access` trust policy:**
  - The principal is the gateway role.
  - `ForAllValues:StringEquals aws:TagKeys = ["agent"]`.
  - `aws:RequestTag/agent` must match the agent-id pattern.
- **`credbroker-access` permission policy:**
  ```json
  { "Effect": "Allow",
    "Action": ["credentialbroker:GetOAuthToken", "credentialbroker:GetApiKey"],
    "Resource": "*",
    "Condition": { "StringEquals": { "aws:ResourceTag/agent": "${aws:PrincipalTag/agent}" } } }
  ```
- **Providers:** tag each one `agent=<id>`.
- **Agent roles:** no `credentialbroker:*` and no access to `credbroker-access`.
- **Client secrets in Secrets Manager:** grant `GetSecretValue` only with
  `aws:CalledVia = credentialbroker.amazonaws.com`, so no one reads the long-term client
  secret directly.
- **Tagging is now an access grant.** Restrict `credentialbroker-control:TagResource` /
  `UntagResource` (and tags at create time) to an admin role, with an SCP or a
  permissions boundary.

What it gives you:

- The agent never sees the token.
- AWS enforces which providers each agent can use.
- CloudTrail records the agent's session name and tag on every `GetOAuthToken`.

What is still open:

- **The gateway decides who the agent is.** A compromised gateway can tag itself as any
  agent at any time.
- **A tag holds one value.** Several agents per provider needs a shared team tag, or a
  delimited list matched with `StringLike "*:${aws:PrincipalTag/agent}:*"`. IAM does not
  allow policy variables in condition key names.

## Model 3: gateway + one IAM role per agent

Each agent has a role `agw-agent-<id>` that lists its provider ARNs explicitly. The
gateway role may call `sts:AssumeRole` on `arn:aws:iam::<acct>:role/agw-agent-*` and
picks the role from the authenticated agent identity.

- The trust model is the same as model 2: the gateway can still act as any agent at any
  time.
- The IAM is easier to audit, because one role equals one agent's entitlements.
- Stock 1.7 doesn't support it: `aws.assumeRole.roleArn` is a fixed string, not CEL.
  Making it work needs per-agent routes (doesn't scale), the ext_authz service, or a
  small native change that makes `roleArn` a CEL expression.
- **Variant 3b:** agentgateway signs a per-agent JWT (`jwtSign`), and IAM trusts the
  gateway as an OIDC issuer for `AssumeRoleWithWebIdentity`. The gateway role then
  needs no `sts:AssumeRole`, but its signing key is the same standing privilege. It is
  no stronger.

## Model 4: the agent's own token goes to STS (has a gap)

- Each per-agent role trusts an OIDC issuer (for example the EKS cluster issuer), with:
  - `<issuer>:sub = system:serviceaccount:agents:<id>`
  - `<issuer>:aud = sts.amazonaws.com`
- The agent sends that JWT to the gateway. The gateway calls
  `AssumeRoleWithWebIdentity` with it, then calls the broker with the resulting
  credentials.
- The gateway role has no broker or STS permissions. The gateway can act as agent A
  only while it holds A's live token.

**The gap:** `AssumeRoleWithWebIdentity` needs no AWS credentials. Anyone holding the JWT
who can reach STS can call it. The agent holds the JWT, so it can call STS, then the
broker, and get the raw token. That is model 0 with extra steps.

**With AWS-issued agent JWTs, this model can't be built at all** (check C1,
`checks/3a-oidc.sh`, 2026-12-01). IAM refuses to create an OIDC provider for the account's
outbound-federation issuer:

> Creating an OIDC provider with an STS issuer URL from the same partition is not supported.
> Within a partition, use AssumeRole instead of web identity federation.

Models 4 and 5a therefore need a non-AWS issuer, such as an EKS cluster OIDC issuer or a
separate identity provider. The design that also closed model 4's gap with network binding
(phase 3a in `plan.md`) is dead for AWS-issued tokens.

## Model 5a: closing the gap with an identity-provider two-party exchange

This section was written with EKS projected tokens in mind. For the AWS-native alternative,
see model 5b.

No single control closes the gap. Each control below closes part of it.

### 5.1 Audience separation: the agent's token is useless at STS

- The agent's token is issued only with `aud=agentgateway`.
  - The platform controls this through the projected token volume in the pod spec.
  - The agent's service account has no RBAC on `serviceaccounts/token`, so it cannot
    mint other audiences.
- The IAM OIDC provider for the STS-audience issuer lists only a dedicated audience
  (client ID), for example `credbroker-sts`. STS rejects the agent's token.
- Each per-agent role's trust policy requires `<issuer>:aud = credbroker-sts` and
  `<issuer>:sub = <agent>`.

### 5.2 Two-party exchange: only the gateway can get an STS-audience token, and only with the agent's live token

- The gateway calls an identity provider's token endpoint with an RFC 8693 token exchange:
  - `subject_token` = the agent's JWT
  - `audience=credbroker-sts`
  - client authentication = **the gateway's own credential** (prefer `private_key_jwt`
    over a shared secret)
- The identity provider's policy:
  - Issue `credbroker-sts` only to the gateway client.
  - Require a valid subject token with `aud=agentgateway`.
  - Copy the subject's `sub`.
  - Use a short `exp` (about 5 minutes).
  - Optionally add `act: {sub: agentgateway}` for the record.
- Result:
  - **The agent alone** has a token but no client credential, so it cannot get an
    STS-audience token.
  - **The gateway alone** has a client credential but no live subject token, so it cannot
    get one for an idle agent.
- **Issuer choice matters.** The EKS issuer cannot fill this role.
  - Kubernetes `TokenRequest` is gated by RBAC.
  - Granting the gateway RBAC to mint service-account tokens is a standing privilege,
    which puts you back at model 3.
  - The issuer of the STS-audience token must be an identity provider that enforces the
    exchange. Candidates: Keycloak (standard token exchange, per-client audiences), an
    Okta custom authorization server, or Entra (on-behalf-of, JWT bearer shape).
- **Why the audience does the enforcing.** IAM web-identity trust policies can check
  only a few claims (`aud`, `sub`, and a few provider-specific ones), not `act` or `azp`
  in general. *(Verify.)* So the exclusive audience is what enforces "only through the
  gateway".

### 5.3 Network binding: a leaked token or credential is still useless elsewhere

- **Endpoints:** the gateway calls STS and Credential Broker through its own VPC
  interface endpoints. Their security groups allow only the gateway's security group.
- **Per-agent role permission policy:** allow `credentialbroker:*` only when
  `aws:SourceVpce` is the gateway's broker endpoint. *(Verified 2026-12-01: the endpoint
  `com.amazonaws.<region>.credentialbroker` exists, and IAM enforces `aws:SourceVpce` on
  `GetOAuthToken`. See model 5b.)*
- **Per-agent role trust policy:** condition `AssumeRoleWithWebIdentity` on
  `aws:SourceVpce` or `aws:SourceIp`. *(Not tested. Moot for AWS-issued tokens, because IAM
  can't trust AWS's own issuer; see model 4.)*
- **Fallback without VPC endpoints:** use `aws:SourceIp` = the gateway's own NAT Elastic
  IP, separate from the agents' NAT.

### 5.4 Egress lockdown

- The agents' only way out is agentgateway.
- agentgateway denies agent traffic to `sts.*.amazonaws.com`,
  `credentialbroker.*.api.aws`, and the identity provider's token endpoint.
- Agents have no AWS credentials that could reach the broker.

### 5.5 Hygiene (applies to models 2–5)

- Strip `Authorization` and other credential headers from agent requests before
  injection. Never forward the agent's JWT upstream.
- Do not log `extauthz.*` token fields, and review access-log CEL fields.
- **Responses can carry the token back.** Upstreams that echo request headers (httpbin,
  debug endpoints, verbose error bodies) return the injected credential to the agent.
  Deny or scrub them.
- Cache per (agent, provider, scopes). Never share entries across agents.
- Set `sts:SourceIdentity` = agent id so the attribution survives role chaining in
  CloudTrail.

### Risk that remains at model 5

- **The identity provider is trusted.** This is true of every model.
- **A compromised gateway can act for agents that are sending it traffic**, for the
  lifetime of their tokens. It cannot act for idle agents.
- **The upstream still receives a plain bearer token.** The broker does not support
  DPoP, so sender-constraining the upstream token is not possible today.

### Implementing model 5a in agentgateway

The 1.7 config cannot chain token exchange → `AssumeRoleWithWebIdentity` → broker call
in one policy. Two paths:

- **ext_authz service (option B):** a small gRPC service that does the three calls and
  returns the header. This is the fastest path.
- **Native `backendAuth` kind (option C):** compose the existing `oauthTokenExchange`
  client, an AWS web-identity credential provider, and SigV4 signing of the broker
  call. This is the product path.

## Model 5b: the agent signs, the gateway sends (VPC-endpoint bound)

Idea: let the agent's own IAM role make the broker call, while the request physically leaves
from the gateway. The agent proves it wants this exact request (SigV4 signature), and the
gateway is the only party that can deliver it (network). The response, which holds the token,
goes to whoever sent the request: the gateway.

Setup:

- **A Credential Broker VPC endpoint** (`com.amazonaws.<region>.credentialbroker`, PrivateLink)
  with private DNS turned off. Its security group admits only the gateway's security group.
  Nothing else in the VPC changes how it reaches the broker.
- **Each agent's role** has `credentialbroker:GetOAuthToken` / `GetApiKey` on its own
  providers, only with `aws:SourceVpce = <that endpoint>`. It also has
  `secretsmanager:GetSecretValue` on `credentialbroker!*` with `aws:CalledVia`, because the
  broker reads provider secrets as the caller.
- **The gateway** has no broker or STS permissions. In this demo the 5b gateway's ECS task has no
  task role at all. (The model 2 gateway and its roles keep running next to it for comparison,
  D22. A 5b-only deployment would delete `agwcb-credbroker-access`.)

Per request:

1. The agent builds the broker request for the route: `POST /oauth2/token` with the route's
   provider ARN, grant type, and scopes, and Host set to the endpoint's DNS name (no port). This is
   the request an AWS SDK builds for a direct call, with `endpoint_url` set to the endpoint.
2. The agent SigV4-signs it with its role, without sending it. The signed headers are
   `content-type`, `host`, `x-amz-date`, and `x-amz-security-token`. Either a normal SDK call with
   a hook that stops it before sending (`ecs/sdk_sign.py`, boto3), or a small signer
   (`ecs/sigv4_sign.py`).
3. The agent calls the gateway with its identity JWT, plus `x-agent-amz-date`,
   `x-agent-amz-security-token`, `x-agent-amz-authorization`, and `x-agent-amz-body` (the signed
   bytes, base64).
4. `jwtAuth` and the allow list run as in model 2. The `extAuthz` condition also checks the signed
   body: exactly the route's allowed request, in any JSON spacing or key order, with no extra or
   duplicate keys and no escapes (D25). Otherwise no broker call is made and the request gets 403.
5. The `extAuthz` HTTP callout goes to the endpoint:
   - `addRequestHeaders` copies the three signature headers into `x-amz-date`,
     `x-amz-security-token`, and `authorization`.
   - `body` is the agent's bytes, unchanged.
   - The callout has no `backendAuth`; the gateway doesn't sign anything.
6. The token comes back to the gateway. `backendAuth.key` injects it, and `requestHeaderModifier`
   strips `x-agent-amz-*` before the upstream.

Properties:

| Question | Answer |
|---|---|
| Can the agent get the raw credential? | No. It can't reach the endpoint (security group). From anywhere else, IAM denies it (`aws:SourceVpce`). Verified (C5b). |
| Can the gateway act as agent A without A? | No. It has no AWS permissions. It can only send what A signed: that provider and those scopes, until the signature expires. Changing the body breaks the signature (C6, and `swap5b` on ECS). |
| Can the agent ask for more than the route allows? | Not through a checked route. The gateway refuses a body with another provider, other scopes, extra fields, duplicate keys, or escapes before calling the broker (C7, `tamper5b`). IAM separately limits the agent to its own providers. |
| Replay | The gateway, or anyone who captures the agent→gateway traffic, can resend A's signed request for about **5 minutes** after its `x-amz-date`: accepted at 0–4 min, rejected (`403`) from 5 min on (2026-12-02). Same provider, same scopes, nothing else. |
| Who does CloudTrail show? | A's own role session, the strongest attribution of any model. |
| Stock 1.7? | Yes. A gateway with no AWS credentials forwarded the signature and injected the token (C6, and on ECS). |

Verified on ECS (2026-12-02, rerun 2026-12-03 after D25, `ecs/demo.sh 5b`; gateway `agentgateway-5b` with no task role):

| Step | Result |
|---|---|
| billing-agent → `/orders` (JWT + signature) | `200`, Cognito token injected |
| research-agent → `/search` (JWT + signature of `GetApiKey`) | `200`, API key injected |
| research-agent → `/orders`, billing-agent → `/search` | `403` from the gateway allow list; no broker call |
| research-agent → `/misconfigured/orders` (no allow list) | `403`: IAM denied the research agent's own role through the endpoint |
| billing-agent → `/misconfigured/orders` | `200` |
| billing-agent `/orders` and research-agent `/search`, signed by a normal boto3 call that is never sent (SDK-style JSON) | `200` (2026-12-03, D25) |
| JWT and allowed body, no signature | `403`, broker: "Missing Authentication Token" |
| Valid signature over a body the route doesn't allow (`orders/write`) | `403` from the gateway's body check; no broker call |
| Allowed body sent, signature over `orders/write` | `403`, broker: signature mismatch |
| The agent sends its signed request to the endpoint itself | connection timeout (security group) |
| The agent calls the public broker endpoint with its role | `AccessDeniedException` (`aws:SourceVpce`) |
| CloudTrail | each call is `assumed-role/agwcb-<agent>/<task id>` with `vpcEndpointId` set, and the same access key id the gateway logs as `signer.accessKeyId` |

Costs and caveats:

- **Agent ergonomics.**
  - The agent signs with its AWS SDK: the same call it would make to call the broker directly,
    stopped before sending (about 30 lines with boto3, `ecs/sdk_sign.py`), or a small
    standard-library signer (`ecs/sigv4_sign.py`). Other SDKs expose the same thing as middleware
    or a generic SigV4 signer.
  - It must know the endpoint's DNS name and each route's provider and scopes. It no longer needs
    the exact bytes: the gateway checks fields, not bytes (D25). The gateway could publish these.
  - It signs on every request (a signature lasts about 5 minutes), where a direct caller caches
    the token.
- **The network is part of the trust boundary.** Anything placed in the gateway's security group
  can use the endpoint. This is an operational control, not IAM. Restrict who can attach that
  security group (an SCP on `ec2:*` / `ecs:*` network configuration, if you need it enforced).
- **The gateway's `extAuthz` cache defeats the two-party property.** A cached token can be reused
  without a fresh signature. Turn the cache off, or key it on the signature. The broker caches
  tokens itself (D21), so each call costs little.
- **agentgateway's `extAuthz` callout times out after 2 s by default.** On the first run after the
  endpoint was created, every signed callout hit that timeout and none reached CloudTrail; later
  runs took 0.1–0.9 s. The 5b config sets `http.requestTimeout: 10s` on the callout target.
- **The agent still holds AWS credentials with broker permissions.** They are useless outside
  the gateway's endpoint, but a misconfigured endpoint security group would reopen model 0.
- **Compared with 5a:**
  - 5b needs no identity provider and no ext_authz service.
  - It binds the gateway to the exact request, not just to "this agent for a few minutes".
  - It relies on the network, where 5a relies on an identity provider's client authentication.

---

## Items to check in the spike

**Model 2** (spike run 2026-11-30, us-west-2; details in the README)

- [x] SigV4 signing works on the `extAuthz` HTTP callout through `backendAuth.aws` on
      the callout target. It also needs a `User-Agent` header: the broker returns an HTML
      403 without one.
- [x] `assumeRole.tags` / `sessionName` CEL can read `request.headers[...]` on the
      callout request. The agent id travels in a header the gateway sets itself.
- [x] `${aws:PrincipalTag/agent}` substitution works against `aws:ResourceTag/agent`
      for `GetOAuthToken`.
- [x] `aws:ResourceTag` is supported on `GetApiKey`.
- [ ] The cache TTL can be computed from `expiresAt`, which is a timestamp rather than a
      lifetime in seconds. The demo uses a fixed 5-minute TTL for now.
- [x] Agent identity without EKS: the AWS-signed JWT from `sts:GetWebIdentityToken`
      (`sub` = role ARN), restricted to `aud=agentgateway` with
      `sts:IdentityTokenAudience`. This also gives 5.1 (audience separation) natively for
      AWS-issued tokens.

**Model 4 / 5a with AWS-issued tokens** (2026-12-01)

- [x] C1: IAM OIDC provider for the account's outbound-federation issuer. **Refused**:
      "same partition is not supported". (`checks/3a-oidc.sh`)
- [ ] ~~`aws:SourceVpce` / `aws:SourceIp` in `AssumeRoleWithWebIdentity` trust policies.~~
      Moot after C1. Never run (`checks/3a-vpce-NOT-RUN.sh`).
- [ ] Which claims IAM web-identity trust conditions can check, for a non-AWS issuer (only
      relevant to 5a).

**Model 5b** (2026-12-01)

- [x] A Credential Broker VPC endpoint exists (`com.amazonaws.us-west-2.credentialbroker`).
- [x] C5a: a request signed by one role and sent by a different party through the endpoint
      returns a token. (`checks/3c-vpce.sh`)
- [x] C5b: IAM enforces `aws:SourceVpce` on `GetOAuthToken`. Signed correctly but sent outside
      the endpoint, it is denied.
- [x] C5c: the same signed request is accepted again 30 s later (replay within the window).
- [x] C6: stock agentgateway 1.7, with no AWS credentials, forwards the agent's signature and
      injects the token. A mismatched body or `:443` in the signed Host fails.
      (`checks/3c-forward/`)
- [x] The signature replay window: about 5 minutes. One signature, sent through the gateway once a
      minute with a fresh JWT, was accepted at 0–4 min and rejected from 5 min (2026-12-02,
      the old 5b walkthrough step 3.8, now `walkthrough.md` 7.9).
- [x] The full flow on ECS, with the endpoint security group admitting only the gateway
      (2026-12-02, `ecs/demo.sh 5b`). Includes `GetApiKey` through the endpoint with
      `aws:SourceVpce`, and CloudTrail attribution to the agent's own role session.
- [x] C7: stock agentgateway 1.7 can send the body the agent signed after a CEL check that it is
      exactly the route's allowed request, in any JSON serialization. Duplicate keys and escapes
      are refused only with the length check (2026-12-03, `checks/3c-agent-body/`, D25).
- [x] A normal boto3 call, stopped before sending, signs requests the gateway accepts:
      `GetOAuthToken` and `GetApiKey` returned 200 on ECS (2026-12-03, `ecs/demo.sh 5b`, D25).
- [ ] Other SDKs (JS v3, Go v2), which probably sign more headers than boto3 (D25).
