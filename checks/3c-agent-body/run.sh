#!/usr/bin/env bash
# Check C7: can stock agentgateway 1.7 send the body the AGENT signed (instead of a body pinned in its
# config), after checking with CEL that it is exactly the request the route allows? Local only, no AWS.
#   - c7-fake: fake broker that returns sha256(body it received) as the token, and a fake SaaS that echoes
#     the injected Authorization header. So the client can see whether the bytes arrived unchanged.
#   - c7-agw: agentgateway v1.7.0 with gateway.yaml.
#   - cases.py: allowed bodies in several serializations, and bodies that must be refused before any
#     broker call (wrong scope, extra field, other provider, duplicate keys, escapes, not JSON, missing).
set -uo pipefail
S=$(cd "$(dirname "$0")" && pwd)
docker network create agwcb-c7 >/dev/null 2>&1 || true
docker run -d --rm --name c7-fake --network agwcb-c7 -p 3308:8080 -v "$S/fake.py:/fake.py:ro" python:3.13-slim python -u /fake.py >/dev/null
docker run -d --rm --name c7-agw --network agwcb-c7 -p 3307:3000 -v "$S/gateway.yaml:/c.yaml:ro" cr.agentgateway.dev/agentgateway:v1.7.0 -f /c.yaml >/dev/null
trap 'docker stop c7-agw c7-fake >/dev/null 2>&1; docker network rm agwcb-c7 >/dev/null 2>&1' EXIT
for i in $(seq 1 30); do curl -s -o /dev/null http://localhost:3307/ && curl -s -o /dev/null http://localhost:3308/count && break; sleep 1; done
python3 -I "$S/cases.py" http://localhost:3307; rc=$?
[ $rc -ne 0 ] && docker logs c7-agw 2>&1 | tail -20
exit $rc
