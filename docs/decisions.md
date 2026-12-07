# Decision log

Decisions, architecture choices, and implementation choices, kept for the write-up. Newest at
the bottom. Each entry records what was decided, why, what else was considered, and what it
costs. Status: **accepted**, **superseded** (with a link), or **pending**.

---

## D1. Use the released agentgateway v1.7.0; don't build

- **Decision:** Run `cr.agentgateway.dev/agentgateway:v1.7.0`, rev `26f5aebe`. The source at tag
  `v1.7.0` is used for review only.
- **Why:** The demo shows what agentgateway can do today, with no fork and no custom build.
- **Consequence:** Anything 1.7 config can't express needs a separate component or a later phase.
  There is no darwin-amd64 binary, so the local setup uses the container image too.
- **Status:** accepted. Phase 3 is expected to need code beyond this; see D17.

## D2. agentgateway is the credential proxy; the agent never receives the credential

- **Decision:** The agent sends its identity to agentgateway. The gateway calls Credential Broker,
  receives the OAuth token or API key, and injects it into the upstream request.
- **Why:** By default Credential Broker returns the credential to its caller. An agent that holds
  the credential can leak it, reuse it outside policy, or have it extracted by prompt injection.
- **Alternatives:** The agent calls the broker directly (model 0, AWS's default pattern).
- **Tradeoff:** The gateway becomes a high-value component that sees every credential. Models 3–5
  in `trust-models.md` reduce how much it can do on its own.
- **Status:** accepted.

## D3. Order the trust models from weakest to strongest; demo model 2 first

- **Decision:** Document models 0–5 (`trust-models.md`). Build model 2 (gateway plus an ABAC
  session tag) first.
- **Why:** Model 2 works with stock 1.7 config, and IAM still enforces which agent may use which
  provider, even if the gateway's config is wrong.
- **Alternatives:**
  - Model 1: the gateway role can use every provider. Weakest.
  - Model 3: one IAM role per agent. Same strength against a compromised gateway, more roles.
  - Models 4 and 5: the agent's token is part of getting AWS credentials. Need code.
- **Tradeoff:** In model 2 the gateway has standing access. It can tag a session as any agent at
  any time.
- **Status:** accepted. Phase 3 addresses the tradeoff.

## D4. Agent identity comes from AWS outbound identity federation

- **Decision:** Each agent has an IAM role. The agent calls `sts:GetWebIdentityToken` with
  `aud=agentgateway` and presents the JWT to the gateway, which validates it against AWS's JWKS.
  `sub` is the agent's role ARN.
- **Why:**
  - AWS-native. No identity provider to run.
  - Works the same on a laptop (assumed role) and on ECS (task role).
  - IAM can restrict which audiences an agent may mint (`sts:IdentityTokenAudience`), so the agent
    can only mint tokens for the gateway. This is model 5's audience separation, for free.
- **Alternatives:**
  - EKS projected service account tokens (EKS was too heavy for the demo).
  - Cognito M2M clients per agent (a secret per agent).
  - SPIFFE.
- **Tradeoff:** It is a bearer token, valid for up to 300 s. Anyone who steals it can replay it to
  the gateway until it expires. AAuth (phase 4) would add proof of possession.
- **Status:** accepted.

## D5. Call the broker through `extAuthz` (HTTP), signed with `backendAuth.aws.assumeRole`

- **Decision:** `extAuthz` with `protocol.http` POSTs to
  `credentialbroker.<region>.api.aws/{oauth2/token | GetApiKey}`.
  - The callout target has `backendAuth.aws`, which assumes `agwcb-credbroker-access` with a CEL
    session tag `agent=<agent>`.
  - The response's `accessToken` or `apiKey` is placed in `extauthz.*` metadata.
  - Then `backendAuth.key` injects it into the upstream request.
- **Why:** Only config, using existing 1.7 features.
- **Implementation notes:**
  - The callout request doesn't carry the agent's JWT claims (`ext_authz.rs` copies only the
    span). The gateway therefore sets the agent id in its own header with `addRequestHeaders`,
    and the tag CEL reads that header.
  - `includeRequestHeaders` lists only a header that is never present, so the agent can't inject
    that header.
- **Status:** accepted.

## D6. Wrap the broker call in `extAuthz.conditional`

- **Decision:** The broker callout runs only when the same condition as the route's allow list
  holds.
- **Why:** `authorization` runs after `extAuthz` (`proxy/httpproxy.rs`). Without this, a denied
  agent would still cause a broker call, a token fetch, and a CloudTrail event.
- **Tradeoff:** The allow-list condition is duplicated in two places. YAML anchors keep the copies
  in sync.
- **Status:** accepted.

## D7. Cache broker responses per agent and provider for 5 minutes

- **Decision:** The `extAuthz` cache key is `(jwt.sub, provider)`, with a 300 s TTL.
- **Why:** This avoids a broker call on every request. The key is per agent, so entries are never
  shared across agents.
- **Tradeoffs:**
  - The TTL is fixed. It isn't derived from `expiresAt` (a timestamp), so a token shorter than
    5 minutes would be served stale.
  - Denials (401/403) are cached too, so fixing IAM takes effect only after the TTL or a restart.
- **Status:** accepted for the demo.

## D8. Send a User-Agent on broker calls

- **Decision:** Set `user-agent` in `addRequestHeaders` on every broker callout.
- **Why:** Credential Broker's front end rejects requests that have no User-Agent. It returns an
  HTML 403, not an AWS error. agentgateway's callout sends none by default.
- **Status:** accepted. Worth reporting upstream: the callout could send a default User-Agent.

## D9. Region and account

- **Decision:** Use `us-west-2` and the default CLI profile (SSO).
- **Operator role:** `aws/env.sh` derives the operator's role pattern from the SSO permission set
  the caller is signed in with, so the repo doesn't name it. Without SSO, set
  `OPERATOR_ROLE_PATTERN` first.
- **Status:** accepted.

## D10. Use ECS on Fargate

- **Decision:** Use Fargate. EKS and ECS Managed Instances were considered and not chosen.
- **Why:**
  - EKS is heavier than the demo needs.
  - Fargate runs each task in its own micro-VM. The agent and the gateway never share a host or a
    kernel, and no instance role is reachable. That matches the claim "the agent can't get the
    gateway's credentials".
  - agentgateway needs no host-level configuration.
- **Alternatives:**
  - ECS Managed Instances (the `ci-poc` cluster uses it). Tasks share EC2 hosts, so isolation also
    depends on the host and on blocking IMDS.
  - EKS.
- **Revisit if:** agentgateway needs privileged or host-level configuration.
- **Status:** accepted.

## D11. Phase 1 ECS layout

- **Decision:**
  - Default VPC with public subnets.
  - A Cloud Map private DNS namespace `agwcb.local`.
  - The gateway and the mock SaaS run as services.
  - Agents run as one-off tasks (`run-task`), and their output is read from CloudWatch.
- **Why:**
  - Cloud Map instead of Service Connect: standalone tasks can't use Service Connect, and Cloud
    Map needs no Envoy sidecar.
  - `run-task` instead of ECS Exec: the agent roles need no SSM permissions, and the operator
    needs no plugin.
  - Security groups: the gateway accepts traffic only from agents, and the SaaS accepts traffic
    only from the gateway. Going around the gateway fails at the network.
- **Tradeoff:** Public subnets mean agents can reach the internet, including STS and the broker.
  Only IAM stops them. Phase 2 fixes this.
- **Status:** accepted.

## D12. Pass config inline; keep secrets as `${VAR}` references

- **Decision:**
  - On ECS, config is passed with `-c`, because the image has no shell.
  - Secrets stay out of the config as literal `${VAR}` references, which agentgateway expands from
    its environment.
  - ECS injects the values from Secrets Manager. Local compose injects them from an env file.
- **Why:** agentgateway logs its raw config at startup (`state_manager.rs`, `loaded config from
  ...`). Expansion happens after that log line.
- **Incident:** The first ECS deploy put the mock SaaS's API key into CloudWatch through that log
  line. The key was rotated, and the log stream and the task definition revision were deleted.
- **Status:** accepted. Worth reporting upstream: logging the full inline config is a leak path.

## D13. The mock SaaS is a second agentgateway

- **Decision:** `/orders` validates Cognito JWTs with scope `orders/read`. `/search` validates a
  static API key. Neither route echoes the credential back.
- **Why:** No extra code or images. A SaaS that echoed the credential would return the injected
  credential to the agent (see `trust-models.md` 5.5).
- **Status:** accepted.

## D14. Keep both deployments, local and ECS, on shared AWS resources

- **Decision:** `local/` and `ecs/` share the IAM roles, Cognito, the broker pool, and the
  providers, and can run at the same time.
- **Why:** Local is fast for iterating on config. ECS is the realistic identity story: task roles,
  and no borrowed operator session.
- **Status:** accepted.

## D15. AAuth is not a prerequisite; it is optional phase 4

- **Decision:** Defer AAuth on ingress.
- **Why:**
  - It hardens how the agent proves its identity to the gateway (proof of possession). It is
    independent of the broker side.
  - It needs a custom build. The `ceposta-aauth-v2` branch has ingress verification only.
  - It needs an AAuth agent-token issuer, because AWS's JWT has no `cnf` binding.
- **Status:** accepted.

## D16. Phase order

- **Decision:** Phase 3 (remove the gateway's standing broker access) is the priority. Prefer an
  AWS-native design. Fall back to 3b (an identity provider does a two-party exchange).
- **Outcome:** 3a is not possible (D17). 3c is feasible (D20). Phase 2 is dropped (D19).
- **Status:** accepted.

## D17. Phase 3a (AWS-native web identity) is not possible

- **Check C1** (`checks/3a-oidc.sh`, 2026-12-01): IAM refuses to create an OIDC provider for the
  account's own outbound-federation issuer.
  > `InvalidInput`: Creating an OIDC provider with an STS issuer URL from the same partition is
  > not supported. Within a partition, use AssumeRole instead of web identity federation.
- **Consequence:**
  - An AWS-signed agent JWT can't be turned back into AWS credentials with
    `AssumeRoleWithWebIdentity` in the same partition. This is deliberate on AWS's part.
  - C2–C4 were not run. `checks/3a-vpce-NOT-RUN.sh` is kept only as a record.
  - The same rule very likely also blocks the workload-identity issuer (D18). That is not tested.
- **Status:** rejected. Superseded by D20.

## D18. IAM agent and workload identity (preview, announced 2026-12-01)

Source: the re:Invent announcement and the IAM User Guide pages
(`agent-workload-identity.html`, `workload-identity-attestation-policies`,
`workload-identity-authenticate-external`, `credential-broker`). Read on 2026-12-01. Nothing
below has been tested in the account yet.

**What the docs say**

- **Identity:**
  - Each workload gets a SPIFFE identity, built from a template using facts that AWS attests at
    runtime.
  - The identity is added to the workload's IAM role session; it doesn't replace the role.
  - The attesting service calls `sts:IssueWorkloadIdentityContext`. An attestation policy on the
    template decides who gets an identity.
- **Credentials:**
  - JWT-SVID: `sts:GetWebIdentityToken --token-type JWT_SVID`. Valid for 60–3,600 s, never
    longer than the role session. Issuer `https://<id>.workloads.tokens.sts.global.api.aws`,
    with JWKS at `/.well-known/jwks.json`. `sub` is the SPIFFE ID. Exactly one `aud`.
  - X.509-SVID: `sts:GetCertificate`, signed by your AWS Private CA, valid for 1–12 h, can't be
    revoked.
  - Outbound identity federation does not need to be enabled to get JWT-SVIDs.
- **Policy keys:**
  - `aws:OriginIdentity/Subject` and `aws:OriginIdentity/Issuer`, in identity, resource, and
    trust policies, and SCPs.
  - Attestation-policy keys, for example `aws:WorkloadAttestation/aws/eks/Namespace` and
    `.../ServiceAccount`.
- **Supported compute in preview: EKS (Pod Identity Agent ≥ v1.5.0-eksbuild.3), AgentCore
  Runtime, and AgentCore Gateway only. Not ECS or Fargate.**
- **Credential Broker:** its docs say callers use SigV4 role sessions. They say nothing about
  workload identity or JWT-SVID callers. They also say agents on AgentCore should keep using
  AgentCore Identity.
- **CLI:** aws-cli 2.42.7 has none of these APIs. A newer CLI is needed.

**What it would change here**

- **D4 (agent identity):**
  - Today `sub` is the agent's role ARN, so the agent identity is the role. That means one IAM role
    per agent, and two replicas that share a role look identical.
  - With workload identity, `sub` is a SPIFFE ID per workload (for example per namespace and
    service account). Many agents, including short-lived sub-agents, can share one role and still
    be told apart.
  - The gateway config change is small: a new issuer and JWKS URL in `jwtAuth`, the allow list
    matched on SPIFFE IDs, and the `agent` session tag set to the SPIFFE ID (or a short form of
    it, within the 256-character tag limit).
- **D4 tradeoff (bearer replay):** the X.509-SVID allows mTLS from agent to gateway, which proves
  possession of the key. This is an AWS-native alternative to AAuth (phase 4). It needs to be
  verified:
  - Can agentgateway 1.7 require and validate client certificates on a listener against the
    Private CA trust bundle?
  - Can CEL read the client certificate's SPIFFE ID?
- **Model 2 broker calls:** no change. The gateway's own session can't carry another workload's
  identity (that would be impersonation), so the ABAC session tag stays.
- **Phase 3a:** `aws:OriginIdentity/*` doesn't remove the need for the gateway to obtain
  per-agent AWS credentials. The C1 question ("can IAM trust the issuer as an OIDC provider?")
  would need to be repeated for the `workloads.tokens` issuer.
- **D10 (compute):** using it requires EKS (or AgentCore), not ECS Fargate. This reopens the
  compute choice for the agent identity side.

- **Status:** pending. Logged as an option, and the compute decision is the open question. See
  `plan.md` phase 2b.

## D19. Drop phase 2 (full network lockdown)

- **Decision:** Don't build private subnets, NAT, or agent egress lockdown for the POC.
- **Why:**
  - It is defense in depth. IAM already blocks the shortcuts the demo exercises.
  - The NAT gateway costs money by the hour and adds a lot of setup.
- **What stays:** the single network control that the phase 3 design depends on: one Credential
  Broker VPC endpoint whose security group admits only the gateway (D20).
- **Status:** accepted.

## D20. Phase 3 design 3c: the agent signs, the gateway sends, bound to a broker VPC endpoint

- **Design:**
  - Each agent's IAM role may call `credentialbroker:GetOAuthToken`/`GetApiKey` on its own
    providers, but only with `aws:SourceVpce = <the gateway's Credential Broker endpoint>`.
  - That endpoint (`com.amazonaws.<region>.credentialbroker`) has private DNS turned off, and its
    security group admits only the gateway's security group.
  - The agent SigV4-signs the broker request with its own role. The Host is the endpoint's DNS
    name, and the body is exactly the bytes the gateway pins for that route. (Changed by D25: the
    agent now sends the bytes it signed, and the gateway checks their fields.) The agent sends the
    signature to the gateway in `x-agent-amz-{date,security-token,authorization}` headers, along
    with its identity JWT.
  - The gateway's `extAuthz` HTTP callout copies those headers and sends the pinned body through
    the endpoint. It receives the token, injects it upstream, and strips the `x-agent-amz-*`
    headers.
  - The gateway has **no AWS broker permissions**. `agwcb-gateway` and `agwcb-credbroker-access`
    go away.
- **Why it's two-party:**
  - The agent alone has the permission, but can't reach the endpoint (security group). Through
    any other path, IAM denies it (`aws:SourceVpce`).
  - The gateway alone has no permission. It can only send what an agent signed: that exact
    provider and scopes, within the signature's validity window.
- **Checks (2026-12-01):**
  - **C5a** (`checks/3c-vpce.sh`): a request signed on the laptop by one role and sent from an ECS
    task through the endpoint returned `200` with a token.
  - **C5b:** signed correctly but sent over the internet, with `aws:SourceVpce` required, IAM
    denied it (`AccessDenied`, "no identity-based policy allows").
  - **C5c, replay:** the same signed request sent again 30 s later was accepted (`200`).
  - **C6** (`checks/3c-forward/`): stock agentgateway v1.7.0, **with no AWS credentials**,
    forwarded the agent's signature with `addRequestHeaders`. The broker returned a token, the
    gateway injected it, and the mock SaaS returned `200`.
    - If the agent signs Host with `:443`, the result is a signature mismatch. Sign Host without
      the port.
    - If the agent signs a different body from the one the gateway pins, the result is a
      signature mismatch. Neither side can change the request alone.
- **Tradeoffs and open items:**
  - **Agent ergonomics:** the agent can't just send a JWT any more. It needs a signing helper
    (about 40 lines of standard library code, `ecs/sigv4_sign.py`, or botocore's signer). It also
    needs to know the endpoint's DNS name and the exact body for each route. (Eased by D25: a
    normal SDK call, stopped before sending, now works, and only the fields must match.)
  - **Replay window:** the gateway can reuse an agent's signed request until the signature
    expires. Measured 2026-12-02 through the 5b gateway: one signature was accepted at 0–4 minutes
    after its `x-amz-date` and rejected (`403`) from 5 minutes on. The response body of the
    rejection wasn't captured. Not tested: whether a future-dated signature extends the window.
  - **The gateway's `extAuthz` cache** would let the gateway reuse a token without a fresh
    signature. For strict two-party semantics, turn the cache off or key it on the signature.
    The cost is one broker call per request, though the broker caches tokens itself (D21).
  - **The network is now part of the security boundary.** Anything placed in the gateway's
    security group can use the endpoint. That is an operational control, not IAM.
  - **The agent's role needs `secretsmanager:GetSecretValue` on `credentialbroker!*` with
    `aws:CalledVia`,** because the broker reads provider secrets as the caller.
  - **First requests through a newly available endpoint timed out** for several seconds.
- **Alternative kept:** 3b (an identity provider does a two-party token exchange). It doesn't
  depend on the network, but it needs an identity provider that accepts AWS's JWT as an external
  subject token, plus an ext_authz service.
- **Status:** chosen by the user on 2026-12-02. Built and verified on ECS (D22, D23).

## D21. Finding: Credential Broker caches tokens across callers

- **Observed:** different IAM principals (`agwcb-credbroker-access/<agent>`, `agwcb-p3c-check`,
  `agwcb-p3c-check2`) calling `GetOAuthToken` for the same provider and scopes got the same token
  (the same `expiresAt`) within the hour.
- **Implication:** for client-credentials providers the token belongs to the provider, not to
  each agent. Per-agent attribution has to come from CloudTrail and the gateway's logs, not from
  the token. A per-agent upstream identity needs a per-agent OAuth client (provider).
- **Status:** finding. Not verified against docs.

## D22. Build model 5b next to model 2 on ECS, not in place of it

- **Decision (2026-12-02):** the user chose design 3c (model 5b) for phase 3. It runs as a second
  gateway service, `agentgateway-5b` (`agentgateway-5b.agwcb.local`), in the same cluster and
  sharing the mock SaaS. The model 2 gateway, `agwcb-gateway`, and `agwcb-credbroker-access` stay
  as they are. `ecs/30-model5b.sh` deploys it; `ecs/demo.sh 5b` runs it.
- **Why:** the write-up compares the two models. With both running, the same agents call
  either gateway, and CloudTrail shows the difference side by side (`assumed-role/agwcb-credbroker-access/<agent>`
  vs the agent's own task-role session).
- **Cost:** the agent roles now carry two kinds of access: the model 2 JWT minting and the model 5b
  broker permission. Model 2's step 9 ("the agent calls the broker with its own role") is still
  denied, but now by `aws:SourceVpce`, not by the absence of any broker permission.
- **ECS only.** On a laptop there is no endpoint to bind to, so a local 5b would let the agent call
  the broker directly. `checks/3c-forward/` already shows the gateway mechanics locally.

## D23. Model 5b implementation choices

- **The gateway task has no task role.** Not an empty role: no role. agentgateway has no AWS
  credentials of any kind. The demo prints the task definition's `taskRoleArn` to show it.
- **Agent permissions reuse model 2's ABAC.** Each agent role is tagged `agent=<role name>`,
  which IAM exposes as `aws:PrincipalTag/agent`. The policy `broker-via-gateway-endpoint` allows
  `GetOAuthToken`/`GetApiKey` on pool resources where `aws:ResourceTag/agent` equals it **and**
  `aws:SourceVpce` is the gateway's endpoint. The providers' tags are unchanged.
- **One source for the signed bytes** (superseded by D25: the gateway now checks the agent's body
  instead of pinning bytes). `ecs/30-model5b.sh` builds the compact JSON body for each
  broker call once. It renders the same bytes into the gateway config (a CEL string literal) and
  into the agent task definitions (`BODY_ORDERS`, `BODY_SEARCH`). The agent maps a route to its broker
  call (`/orders` → `POST /oauth2/token`, `/search` → `POST /GetApiKey`).
  - Alternative not taken: the gateway serves the request template to agents (for example a
    `directResponse` route). That removes the coupling but adds a moving part.
- **Signing in the agent.** The agent image (`aws-cli:2.42.7`, Amazon Linux 2023) has `python3`.
  The task definition writes `ecs/sigv4_sign.py` to `/tmp` before the agent script runs. The agent
  gets its task-role credentials with `aws configure export-credentials` and signs for the
  endpoint's DNS name.
- **No `extAuthz` cache** on the 5b gateway, so each request needs a fresh signature (D20).
- **Endpoint:** interface endpoint with private DNS off, one ENI per default subnet in an AZ the
  service supports, security group `agwcb-cb-vpce` that admits 443 only from `agwcb-gateway-5b`.
  The gateway uses the endpoint's regional DNS name.
- **Attribution:** the 5b access log adds `signer.accessKeyId`, the access key id from the agent's
  signature. CloudTrail records the same id for the broker call.
  - The signature headers are stripped before the upstream call, and the access log is written
    after that, so on successful requests the header is gone. Each route's `extAuthz` `metadata`
    also records `signer` (metadata CEL is evaluated against the agent's request,
    `ext_authz.rs`), and the log field uses the header if present, otherwise `extauthz.signer`.
- **Callout timeout 10 s.** agentgateway gives the `extAuthz` callout a default 2 s timeout
  (`ext_authz.rs`, `BackendRequestTimeout`), which a backend `http.requestTimeout` policy on the
  callout target overrides.
  - First deploy: every signed callout failed after exactly 2 s with `external authorization
    failed`, and none of them appear in CloudTrail. The unsigned call in the same run returned
    from the broker in 30 ms.
  - After setting 10 s and redeploying, callouts took 0.1–0.9 s. The likely cause is the new
    endpoint warming up (as in C5), but this isn't proven.
- **Config gotcha:** agentgateway shell-expands the whole config, comments included, so a `$` in
  CEL (regex anchors, `$1`) or in a comment breaks loading. The 5b config avoids `$`.
- **Demo steps (`ecs/demo.sh 5b`, as first built; D25 added `sdk5b` and `swap5b` and changed
  `tamper5b` and `jwtonly5b`):** the gateway's task role (none); billing-agent orders `200`;
  JWT without signature; signature over a different body; billing-agent `/search` (allow list);
  `/misconfigured/orders` for both agents (IAM decides by the signer); the agent sends its
  signed request to the endpoint itself (security group); the agent calls the public broker
  endpoint (`aws:SourceVpce`).
- **Results (2026-12-02, `ecs/demo.sh 5b`):** every step behaved as designed. See the table under
  model 5b in `trust-models.md`. `GetApiKey` works through the endpoint with `aws:SourceVpce` (only
  `GetOAuthToken` had been checked before). CloudTrail shows each broker call as
  `assumed-role/agwcb-<agent>/<task id>` with `vpcEndpointId` set. The model 2 demo
  (`ecs/demo.sh`) still passes with the agent roles' new tag and policy.
- **Status:** built and verified.

## D24. Manual walkthrough through ECS Exec into an agent task

- **Decision (2026-12-02):** the hands-on walkthrough (`docs/walkthrough-5b.md`, since D26
  `docs/walkthrough.md`) runs in a shell
  inside a real agent task, opened with `ecs/agent-shell.sh` (ECS Exec).
- **Why:** the gateways are reachable only from the agents' security group, and the agent's
  identity is its task role. A laptop that assumes the agent role would be a different session in
  a different network position, so the security-group steps (3.6) wouldn't show anything.
- **What changed to allow it:**
  - The agent task writes its script to `/tmp/agent-lib.sh` and sources it. In a shell,
    sourcing it with no `STEPS` gives the helpers `jwt`, `broker_req`, `sign_headers`.
  - `AGENT_HOLD` (seconds) keeps the task up.
  - `agent-shell.sh` adds the policy `ecs-exec-shell` (the four `ssmmessages:*` actions ECS Exec
    needs) to the agent's role. It gives no AWS data-plane access. `ecs/99-teardown.sh` removes it.
- **Not possible:** a shell in the gateway. The agentgateway image has no shell.
- **Verified:** every command in Parts 2–3 was run in a billing-agent task (a throwaway task
  definition with the commands appended) and matched the documented results. ECS Exec itself was
  first used on 2026-12-04, by `walkthrough.sh` (D26); the interactive shell of `agent-shell.sh`
  hasn't been tried.

## D25. Model 5b: the gateway sends the body the agent signed, after checking its fields

- **Decision (2026-12-03):** the agent sends the exact bytes it signed in `x-agent-amz-body`
  (base64). The gateway's `extAuthz` condition checks them against the request the route allows,
  and the callout sends those bytes unchanged. This replaces the body pinned in the gateway config
  (D23).
- **Why:** a pinned body forces every agent to produce the same bytes. The stock SDK doesn't:
  boto3 1.44.18 writes `{"credentialProviderArn": "...", ...}` with spaces after `,` and `:`, and
  the pinned body is compact, so a boto3 signature failed with a signature mismatch. With the
  check, the agent can make the normal SDK call it would make to call the broker directly, signed
  for the endpoint's DNS name and never sent. Path, Host, signing name and signed headers
  (`content-type;host;x-amz-date;x-amz-security-token`) from boto3 already matched the gateway.
- **Alternatives considered:**
  - Pin boto3's serialization in the gateway. Ties the gateway to one SDK's JSON output; others
    may differ in spacing or key order.
  - `generate_presigned_url`. As far as I know, presigned SigV4 outside S3 doesn't sign the body,
    so the gateway could change the provider or scopes. Not tested.
  - The agent's own request body. It belongs to the upstream SaaS call, so the signed broker body
    needs its own channel: a header.
- **The check (CEL, stock 1.7):** decode the header, `json()` it, compare the parsed object with
  the allowed request (provider ARN, grant type, scopes; nothing else), and require the raw body
  without whitespace to be as long as `toJson()` of the parsed object.
  - The length check is needed: `json()` keeps the last of duplicate keys, so
    `{"credentialProviderArn":"<other>","credentialProviderArn":"<allowed>",...}` passes the
    comparison, while the broker might read the first. Escaped characters (`\/`) also pass the
    comparison. With the length check both are refused. Shown by `checks/3c-agent-body` (C7) with
    and without it.
  - Code support (1.7): the callout `body` is CEL evaluated against the agent's request
    (`ext_authz.rs:1010`); a string or bytes result is sent as-is (`cel/helpers.rs:28`);
    `base64Decode`, `json`, `toJson`, `regexReplaceAll`, and `.with()` are in `celx/src/general.rs`.
  - A failed check skips the broker call; the `authorization` rule (the same expression) returns
    403. In the gateway log that is `reason=Authorization` with `duration=0ms`, while a broker
    refusal is `reason=DirectResponse` after 10–33 ms. The agent can't tell a failed body check from
    the allow list; both are `authorization failed`.
  - The misconfigured route sends whatever the agent signed, unchecked. IAM still limits the agent
    to its own providers.
- **SDK in the agent:** `ecs/sdk_sign.py` makes the normal boto3 call with `endpoint_url` set to
  the endpoint, and a `before-send` hook returns a fake response so nothing is sent. It prints the
  four `x-agent-amz-*` headers.
  - The agent image's Python 3.9 only gets boto3 1.42, which has no `credentialbroker` model. The
    `sdk5b` step installs Python 3.12 (dnf) and boto3 1.44.18 on first use, about a minute.
  - dnf was killed (exit 137) in 512 MB, so agent tasks now get 1 GB.
  - The stdlib signer (`ecs/sigv4_sign.py`) stays for the other steps; both must work.
- **Demo changes:** new steps `sdk5b` (boto3) and `swap5b` (allowed body sent, `orders/write`
  signed → broker signature mismatch). `tamper5b` now sends the `orders/write` body it signed and
  is refused by the gateway, with no broker call. `jwtonly5b` sends the allowed body without a
  signature, so the broker answers "Missing Authentication Token" (a JWT with no body stops at the
  gateway). Fixed along the way: `direct5b` and walkthrough 3.6 renamed `x-agent-amz-authorization`
  to `x-amz-authorization` instead of `authorization` (the result, a security-group timeout, was
  the same).
- **Results (2026-12-03, `ecs/demo.sh 5b`):** boto3-signed `GetOAuthToken` (billing-agent `/orders`)
  and `GetApiKey` (research-agent `/search`) returned 200, as did the stdlib signer. Every refusal
  step behaved as described above. The changed walkthrough commands (2.3, 2.3b, 3.1, 3.2, 3.2b,
  3.6) were run in a throwaway task and matched.
- **Open: other SDKs sign more headers.** Only boto3 was tested. boto3 signs exactly
  `content-type;host;x-amz-date;x-amz-security-token`, which the gateway reproduces. As far as I know
  (not tested), the JS v3 (`@smithy/signature-v4`) and Go v2 signers also sign headers such as
  `amz-sdk-invocation-id`, `amz-sdk-request`, and `content-length`. The gateway would then have to
  forward those too (copy them from `x-agent-amz-*` like the others), or the agent would have to
  sign with a generic signer and a fixed header set.
- **Cost:** the agent sends one more header (about 270 bytes for orders). The gateway config holds
  each route's allowed request as a CEL map instead of a byte string.
- **Status:** built and verified.

## D26. One entry script: `walkthrough.sh`

- **Decision:** `./walkthrough.sh` at the repo root is the one command to use. It has subcommands
  `status`, `up`, `reset`, `down [--all]`, `logs 2|5b`, `trail`, and with no subcommand it runs a
  guided walkthrough of both models (steps 1–8). The numbered scripts stay; `walkthrough.sh` calls
  them. It is modeled on the confidential-injector POC's `demo/walkthrough.sh`: each command is
  shown with a title and what to look for, then runs on Enter (s skips, q quits; `--yes` runs
  without stopping).
- **Why:** reviewing the demo meant knowing which of ten scripts to run, in what order, and
  whether something was already deployed. The walkthrough also gives model 2 a step-by-step path,
  which only model 5b had (`docs/walkthrough-5b.md`).
- **`up` only runs what is missing.** `status` checks each piece (IAM roles, Cognito, providers,
  the search key secret, cluster and network, the three services, the endpoint and the agent
  roles' model 5b policy and tag, and whether the registered agent task definitions match
  `ecs/taskdefs.py`). `up` runs the scripts for the missing pieces, in order, starts services that
  are scaled to 0, and re-registers out-of-date agent task definitions. It never re-runs
  `aws/35-search-key.sh` when the key exists, because that script rotates the key.
- **`reset`:** stops agent tasks, removes `ecs-exec-shell` from the agent roles, and restarts both
  gateways. The restart matters for model 2: its `extAuthz` cache keeps each agent's credential,
  and denials, for 5 minutes, so a second run would otherwise skip the broker calls (and their
  CloudTrail events).
- **Running commands as an agent.** The agent must be inside the VPC, in the agents' security
  group, with its own task role.
  - With the Session Manager plugin: one task per agent that stays up for an hour
    (`--started-by agwcb-wt-<agent>`), and each command is an ECS Exec session in it, as in D24.
    The command is passed base64-encoded, and the session sources `/tmp/agent-env.sh` (the task's
    environment, written at task start, in case Exec sessions don't inherit it) and
    `/tmp/agent-lib.sh`.
  - Without the plugin: a one-off task per command. The agent task definition now runs `AGENT_CMD`
    (bash, from a container override) after its steps. Output comes back from CloudWatch. About a
    minute per command.
  - Alternatives not chosen: a task that polls a queue or bucket for commands (gives the agent role
    permissions it doesn't need); running agent commands on the laptop under the agent's role
    (not inside the VPC, so model 5b's network control can't be shown).
- **The doc:** `docs/walkthrough.md` replaces `docs/walkthrough-5b.md` and covers both models. It
  uses the script's step and command numbers, shows each command exactly as the script runs it, and
  explains more than the script's one-line "look for". The script prints `More: docs/walkthrough.md
  → "Step N"` under each step. To keep the two from drifting, `./walkthrough.sh check-doc` lists
  every command the script would run (a dry run) and checks that the doc has it, word for word,
  under the same number. Alternative not chosen: generating the doc from the script, which can't
  drift but puts every explanation into shell strings. Material the script doesn't run (signing the
  Host with a port, a live log tail) is under "Going further".
- **Also changed:** a `claims` helper in the agent (decodes a JWT); `aws/10-iam.sh` stops if
  `OPERATOR_ROLE_PATTERN` is empty, so a failed SSO lookup can't write an empty trust condition.
- **Verified (2026-12-04):** `status` found the agent task definitions out of date; `up`
  re-registered only those. Steps 1–8 ran with `--yes` (as one-off tasks, four runs in parallel);
  every command matched its "look for", after these corrections: log routes are named
  `default/<route>`, the broker's denial reaches the agent as `{"Message":"User: … is not
  authorized…"}` with no exception name, the JWT also carries `principal_tags`, and `trail` now
  prints the access key id. 7.9 (replay, ≈7 min) was not rerun; its 2026-12-02 result is in the
  doc. `check-doc`: 40 commands, all match, and it reports a changed command, a missing heading,
  and an extra heading.
- **ECS Exec, verified (2026-12-04, after the plugin was installed):** the whole walkthrough
  (`--yes --all`, steps 1–8 including boto3 and the replay) ran over ECS Exec in 14m40s, every
  command as expected. Agent commands take seconds once the shell task is up (about 40 s to start).
  Two things had to change:
  - The plugin ends the session as soon as its input reaches EOF, so with input closed a command
    is cut off after its first output (a 30-second test returned only its first line). The script
    now gives the session an input that stays open and sends nothing (a `sleep` on a descriptor the
    script opens itself), and closes it when the command ends.
  - The first version of that ran the `sleep` inside the pipeline. `$!` didn't name it, so it
    outlived the command and held the output pipe open, which hung any run piped into another
    command. Opening it with `exec {fd}< <(…)` gives the script its pid; no `sleep` is left after a
    full run.
  - The plugin's own lines ("Starting session…", "Exiting session…", and the blank lines around
    them) are filtered out; the command's own blank lines are kept.
  - A shell task stops after an hour (`AGENT_HOLD`). A run that reused the shell tasks of an earlier
    run hung in 7.9: the billing-agent task reached its hour six minutes into the replay, and the
    ECS Exec session didn't end when the task stopped. A shell task is now reused only if it has at
    least 15 minutes left (the longest command takes about 7); otherwise a new one is started, and
    the old one stops by itself.
- **Replay rerun (7.9, 2026-12-04):** `200` at 0–4 minutes, `403` at 5 and 6, the same as on
  2026-12-02.
- **Status:** built and verified, both with one-off tasks and over ECS Exec.

## D27. Diagrams: hand-written SVG in `docs/diagrams/`

- **Decision:** four diagrams, embedded in `docs/walkthrough.md` at the start of steps 3, 4, 6 and 7:
  the request flow for each model (`model-2-flow.svg`, `model-5b-flow.svg`) and, for each model,
  which check stops each attempt in the "break it" step (`model-2-checks.svg`,
  `model-5b-checks.svg`). Each attempt is labeled with its walkthrough step number. A fifth,
  `model-5b-network.svg` (step 5 and the README's model 5b section), shows the security groups and
  the endpoint, with the README text on what the endpoint does and doesn't stop: it stops the
  agent, but not someone who can launch an agent task in `agwcb-gateway-5b` or change the endpoint's
  security group or the agent roles' policy. No endpoint policy is set; whether Credential Broker
  supports one is untested.
- **Why:** the flows and the checks are the two things the prose makes you assemble yourself.
  Plain SVG renders on GitHub and in editors with no build step. Mermaid was ruled out (preference).
  Each file switches colors with `prefers-color-scheme`, so it reads in light and dark mode.
- **Source of the results shown:** `walkthrough.log` (the 2026-12-05 run) and the "look for" lines.
  The 7.9 card says "signature too old" for the 403 after 5 minutes; the replay prints only the
  status code, so the broker's exact message wasn't captured.

## D28. Show the client's burden in model 5b with complete clients

- **Decision:** step 6 of `docs/walkthrough.md` explains each header the model 5b agent sends,
  and shows complete Python clients for both models side by side (`ecs/client_model2.py`,
  `ecs/client_model5b.py`), with a table of what model 5b adds for the client.
- **Why:** readers compare model 5b with model 2 on how much work it puts on the agent. The shell
  helpers (`sign_headers`, `sdk_headers`) hide that work.
- **Clients:** standard library HTTP plus boto3 1.44.18. The model 2 client is about 5 lines of
  logic: JWT, then one call. The model 5b client adds a broker client pointed at the endpoint, a
  `before-send` hook that captures the signed request and stops it, and four headers. The demo
  scripts don't use these files. Their code is copied into the walkthrough word for word.
- **Verified (2026-12-07):** both ran in a one-off billing-agent task (`AGENT_CMD`, after
  `sdk_setup`) and printed the orders response, exit 0.
- **Not tested:** signing without sending in SDKs other than boto3.
