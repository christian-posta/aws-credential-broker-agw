"""Signs one HTTPS request with AWS SigV4 and prints the headers to send, as JSON.
Standard library only. The caller sends the request; this only signs it.

    python3 -I sigv4_sign.py METHOD HOST PATH SERVICE REGION < body
    credentials come from AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY / AWS_SESSION_TOKEN

Signed headers: content-type, host, x-amz-date, x-amz-security-token (when present).
The sender must send exactly these values, the same Host, and the same body bytes.
"""
import datetime
import hashlib
import hmac
import json
import os
import sys


def _hmac(key, msg):
    return hmac.new(key, msg.encode(), hashlib.sha256).digest()


def sign(method, host, path, service, region, body, ak, sk, token=None, now=None):
    now = now or datetime.datetime.now(datetime.timezone.utc)
    amz_date = now.strftime("%Y%m%dT%H%M%SZ")
    day = now.strftime("%Y%m%d")
    headers = {"content-type": "application/json", "host": host, "x-amz-date": amz_date}
    if token:
        headers["x-amz-security-token"] = token
    names = sorted(headers)
    canonical = "\n".join([
        method,
        path,
        "",
        "".join(f"{n}:{headers[n].strip()}\n" for n in names),
        ";".join(names),
        hashlib.sha256(body).hexdigest(),
    ])
    scope = f"{day}/{region}/{service}/aws4_request"
    to_sign = "\n".join(["AWS4-HMAC-SHA256", amz_date, scope, hashlib.sha256(canonical.encode()).hexdigest()])
    k = _hmac(_hmac(_hmac(_hmac(("AWS4" + sk).encode(), day), region), service), "aws4_request")
    sig = hmac.new(k, to_sign.encode(), hashlib.sha256).hexdigest()
    headers["authorization"] = (
        f"AWS4-HMAC-SHA256 Credential={ak}/{scope}, SignedHeaders={';'.join(names)}, Signature={sig}"
    )
    del headers["host"]  # the sender sets Host from the URL
    return headers


if __name__ == "__main__":
    method, host, path, service, region = sys.argv[1:6]
    e = os.environ
    print(json.dumps(sign(method, host, path, service, region, sys.stdin.buffer.read(),
                          e["AWS_ACCESS_KEY_ID"], e["AWS_SECRET_ACCESS_KEY"], e.get("AWS_SESSION_TOKEN"))))
