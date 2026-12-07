# Feasibility checks

Small, self-cleaning scripts that settle one design question each. Each one creates throwaway
IAM roles or endpoints and deletes them on exit. None of them prints credentials (token values
are redacted). Results are recorded in `../docs/decisions.md` and in the checklist at the end of
`../docs/trust-models.md`.

Run them from anywhere with `bash`, not zsh, because `aws/env.sh` relies on `BASH_SOURCE`.

| Script | Question | Result (2026-12-01 unless noted) | Decision |
|---|---|---|---|
| `3a-oidc.sh` | C1: can IAM trust the account's own outbound-federation issuer (`*.tokens.sts.global.api.aws`) as an OIDC provider, so the gateway can do `AssumeRoleWithWebIdentity` with the agent's JWT? | **No.** `InvalidInput`: "Creating an OIDC provider with an STS issuer URL from the same partition is not supported." Stops after C1. | D17 |
| `3a-vpce-NOT-RUN.sh` | C4: is `aws:SourceVpce` evaluated on `AssumeRoleWithWebIdentity`? | Never run; moot after C1. Kept as a record. | D17 |
| `3c-vpce.sh` | C5: does an agent-signed `GetOAuthToken` work when another party sends it through a Credential Broker VPC endpoint, and does IAM enforce `aws:SourceVpce`? Uses a temporary endpoint and an ECS task as the sender. | **Yes.** 200 through the endpoint. IAM denies the same request sent over the internet. | D20 |
| `3c-forward/run.sh` | C6: can stock agentgateway 1.7, with no AWS credentials, forward the agent's signature in its `extAuthz` callout and inject the token? Needs the local compose stack. | **Yes.** 200 from the mock SaaS. A tampered body or `:443` in the signed Host fails with a signature mismatch. | D20 |
| `3c-agent-body/run.sh` | C7: can stock agentgateway 1.7 send the body the agent signed, after checking with CEL that it is exactly the route's allowed request in any JSON serialization? Local only, no AWS: a fake broker returns a hash of the bytes it received. | **Yes** (2026-12-03). Compact, SDK-style, and reordered bodies arrive byte for byte. A different or extra scope, an extra field, another provider, duplicate keys, an escaped character, non-JSON, and a missing header are refused with no broker call. Without the length check, duplicate keys (other provider first) and escapes get through. | D25 |

Not scripted, run once by hand (recorded in D20 and D21):

- **C5b redo:** with a correct signature and `aws:SourceVpce` required for a different endpoint,
  the request is denied with `AccessDenied`. The first run of `3c-vpce.sh` produced an invalid
  denial, because a duplicated `content-type` header broke the signature. That bug is fixed in
  the script.
- **C5c replay:** the same signed request sent twice, 30 s apart, returned 200 both times. The
  window was measured later (2026-12-02, `docs/walkthrough-5b.md` step 3.8, now `docs/walkthrough.md` 7.9): accepted at 0–4 min,
  rejected from 5 min.
- **D21:** different IAM principals got the same cached token for the same provider and scopes.

Things to know when re-running:

- A newly created interface endpoint reports `available` but can time out for the first several
  seconds. `3c-vpce.sh` retries.
- `3c-vpce.sh` creates the endpoint with private DNS **off**, so other workloads in the default
  VPC (for example `ci-poc`) keep reaching Credential Broker the way they did before.
- Sign Host without `:443`. agentgateway sends Host without the port for 443.
