#!/usr/bin/env bash
# Renders local/*.yaml.tmpl using aws/.state.env.
# Defaults are for local/; ecs/ overrides SAAS_HOST and RENDER_OUT.
set -euo pipefail
. "$(dirname "$0")/../aws/env.sh"
export AGENT_JWT_ISSUER=$(aws iam get-outbound-web-identity-federation-info --query IssuerIdentifier --output text)
export SAAS_HOST=${SAAS_HOST:-mock-saas:4000}
out=${RENDER_OUT:-$DEMO_DIR/local/generated}
mkdir -p "$out"; chmod 700 "$out"
for t in "$DEMO_DIR"/local/*.yaml.tmpl; do
	f=$out/$(basename "$t" .tmpl)
	(umask 077; python3 -I -c 'import os,sys,string; print(string.Template(open(sys.argv[1]).read()).substitute(os.environ), end="")' "$t" >"$f")
	echo "rendered $f"
done
