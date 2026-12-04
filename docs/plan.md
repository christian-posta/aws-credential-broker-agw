# Phased plan

Each phase ends with something that runs. Decisions and evidence are in `decisions.md`, numbered
D-n.

Two deployments share the same AWS resources (IAM roles, Cognito, Credential Broker pool and
providers) and can run at the same time:

- `local/`: Docker on a laptop. Agents borrow the operator's SSO session to assume their roles.
  Fast to iterate on config.
- `ecs/`: Fargate. Every workload runs as its own task role, so nothing borrows the operator's
  identity. This is the deployment to show.

Feasibility checks live in `checks/`.

## Phase 0: local spike, model 2 (done)

`local/demo.sh` passes all nine steps. Findings are in the README.

## Phase 1: ECS, model 2 (done)

Goal: the same demo with real workload identities. (D10, D11, D12)

Status: `ecs/demo.sh` matches `local/demo.sh`. The bypass attempt now fails with a connection
timeout (security group) instead of a 401.

- One cluster `agwcb`, default VPC, public subnets, Cloud Map private DNS namespace `agwcb.local`.
- Services `agentgateway` (task role `agwcb-gateway`) and `mock-saas` (no AWS permissions).
- Agents run as one-off tasks (`aws ecs run-task`) with task roles `agwcb-research-agent` and
  `agwcb-billing-agent`. Each run executes the demo steps for that agent and logs to CloudWatch.
- Security groups:
  - The gateway accepts traffic only from agents.
  - The mock SaaS accepts traffic only from the gateway.
- Stock images only. Config is passed inline with `-c`. Secrets are `${VAR}` references filled
  from ECS `secrets`.

## Phase 2: full network lockdown (dropped, D19)

Private subnets, NAT, and agent egress lockdown are defense in depth and aren't needed for the
POC. The one network control phase 3 depends on, a Credential Broker VPC endpoint that only the
gateway can reach, is part of phase 3.

## Phase 3: remove the gateway's standing broker access, design 3c = model 5b (done, D20, D22, D23)

Mapping to `trust-models.md`: 3a = model 4 + network binding (not possible), 3b = model 5a,
3c = model 5b.

Goal: the gateway has no AWS permissions for the broker. A broker call needs both the agent's
fresh signature and the gateway's network position.

Status (2026-12-02): running on ECS next to model 2 (D22). `ecs/30-model5b.sh` deploys it and
`ecs/demo.sh 5b` passes. The gateway `agentgateway-5b` has no task role. Results are in
`trust-models.md` (model 5b) and D23.

- **3a (AWS-native `AssumeRoleWithWebIdentity`) is not possible.** IAM refuses an OIDC provider
  for AWS's own STS issuer (D17).
- **3c, "the agent signs, the gateway sends" (checks C5, C6 pass):**
  - Each agent's role may call the broker for its own providers, only via
    `aws:SourceVpce = <the gateway's Credential Broker endpoint>`.
  - The endpoint's security group admits only the gateway. Private DNS is off.
  - The agent signs the broker request (Host = the endpoint's DNS name, body = the route's
    request in whatever bytes its SDK writes) and sends the signature headers and the signed body
    to the gateway along with its JWT.
  - **Stock agentgateway 1.7 forwards the signature** with `extAuthz` `addRequestHeaders`, and
    sends the agent's body after a CEL field check (D25; first built with a pinned body, D23).
    No ext_authz service and no custom build.
  - In a 5b-only deployment, remove `agwcb-gateway`'s `sts:AssumeRole` permission and the
    `agwcb-credbroker-access` role. This demo keeps them for the model 2 gateway (D22).
- **Build steps (all done):**
  1. Create the Credential Broker VPC endpoint and a security group that admits only the gateway.
  2. Add per-agent broker permissions with `aws:SourceVpce`, plus the `credentialbroker!*`
     secret read with `aws:CalledVia`.
  3. Write an agent-side signing helper for the agent task image (the image's Python, or a
     static binary).
  4. Gateway config:
     - forward `x-agent-amz-*` into the callout
     - pin the body (later replaced by a CEL check of the agent's own signed body, D25)
     - strip `x-agent-amz-*` before the upstream
     - turn off the `extAuthz` cache, or key it on the signature
  5. Update `ecs/demo.sh` to show:
     - the gateway's role can't reach the broker
     - an agent can't use the endpoint directly
     - a tampered body fails
  6. (D25) Let agents sign with the stock AWS SDK: the gateway checks the signed body's fields
     instead of pinning bytes; the demo signs with boto3 too.
- **3b (identity-provider two-party exchange)** stays as the fallback. It doesn't depend on the
  network, but needs an identity provider and an ext_authz service.

## Phase 2b (candidate): agent identity from IAM agent and workload identity (D18)

Goal: agents get attested SPIFFE identities, issued per workload, instead of "the agent is its
IAM role". Optionally, agents reach the gateway over mTLS with an X.509-SVID.

- Requires EKS (Pod Identity Agent ≥ v1.5.0-eksbuild.3) or AgentCore. Not available on
  ECS/Fargate in preview.
- Gateway changes: a new issuer and JWKS URL, and the allow list on SPIFFE IDs. Optionally,
  client-certificate validation on the listener (to verify in agentgateway 1.7).
- Under 3c the broker side is unchanged, as long as the workload's role session can sign broker
  requests.
- Needs a newer AWS CLI than 2.42.7.

## Phase 4 (optional): AAuth on ingress (D15)

Goal: replace the agent's bearer JWT with per-request signatures (proof of possession).

- Uses the `aauth` policy on the `ceposta-aauth-v2` branch, which verifies AAuth on ingress only.
- Needs a custom agentgateway build and an AAuth agent-token issuer.
- Under 3c, the agent already proves possession of its AWS key to the *broker* on every call. AAuth
  would add proof of possession on the agent→gateway hop.
