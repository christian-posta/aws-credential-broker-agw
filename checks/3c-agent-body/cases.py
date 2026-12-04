# Sends each candidate body to the gateway and reports what happened. Standard library only.
# The "sdk" case uses json.dumps defaults, which is exactly how botocore 1.44 serializes this request.
import base64, hashlib, json, sys, urllib.request, urllib.error
GW = sys.argv[1]
ARN = "arn:aws:credentialbroker:us-west-2:111122223333:credentialproviderpool/p/credentialprovider/orders"
OTHER = ARN.replace("/orders", "/search")
want = {"credentialProviderArn": ARN, "grantType": "CLIENT_CREDENTIALS", "scopes": ["orders/read"]}
cases = [
    ("allow", "compact (our signer)", json.dumps(want, separators=(",", ":"))),
    ("allow", "SDK style (botocore)", json.dumps(want)),
    ("allow", "keys reordered, pretty-printed", json.dumps(dict(reversed(list(want.items()))), indent=2)),
    ("deny", "different scope", json.dumps({**want, "scopes": ["orders/write"]})),
    ("deny", "extra scope", json.dumps({**want, "scopes": ["orders/read", "orders/write"]})),
    ("deny", "extra field", json.dumps({**want, "x": "y"})),
    ("deny", "other provider", json.dumps({**want, "credentialProviderArn": OTHER})),
    ("deny", "duplicate key, other provider first", '{"credentialProviderArn":"%s",%s' % (OTHER, json.dumps(want, separators=(",", ":"))[1:])),
    ("deny", "duplicate key, other provider last", json.dumps(want, separators=(",", ":"))[:-1] + ',"credentialProviderArn":"%s"}' % OTHER),
    ("deny", "escaped character (\\/) in a value", json.dumps(want, separators=(",", ":")).replace("orders/read", "orders\\/read")),
    ("deny", "not JSON", "hello"),
    ("deny", "header missing", None),
]
def count():
    return json.load(urllib.request.urlopen(GW.replace(":3307", ":3308") + "/count"))["calls"]
ok = True
for expect, label, body in cases:
    req = urllib.request.Request(GW + "/orders")
    if body is not None:
        req.add_header("x-agent-amz-body", base64.b64encode(body.encode()).decode())
    before = count()
    try:
        r = urllib.request.urlopen(req); code, out = r.status, json.load(r)
    except urllib.error.HTTPError as e:
        code, out = e.code, None
    broker_calls = count() - before
    verbatim = ""
    if code == 200:
        got = out["upstream_saw_authorization"]
        verbatim = "broker got the exact bytes" if got == "Bearer sha256:" + hashlib.sha256(body.encode()).hexdigest() else "BYTES CHANGED"
    passed = (code == 200 and verbatim == "broker got the exact bytes") if expect == "allow" else (code != 200 and broker_calls == 0)
    ok &= passed
    print(f"{'PASS' if passed else 'FAIL'}  expect {expect:5}  HTTP {code}  broker calls {broker_calls}  {label}  {verbatim}")
sys.exit(0 if ok else 1)
