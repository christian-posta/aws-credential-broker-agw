"""Model 5b signing with the stock AWS SDK (boto3) instead of a hand-written signer.

    python sdk_sign.py BROKER_PATH BODY_JSON   ->  prints curl header lines x-agent-amz-*

The agent makes the normal SDK call, exactly as it would to call Credential Broker directly, with
endpoint_url set to the gateway's broker endpoint. A before-send hook takes the request the SDK
built and signed, and returns a fake response, so nothing is sent. The agent hands the signature
and the exact body bytes to the gateway, which sends them (D25).

Credentials come from the SDK's normal chain (in ECS, the task role). The body is whatever the SDK
serializes; the gateway accepts any serialization of the request its route allows.
"""
import base64
import json
import os
import sys

import boto3
from botocore.awsrequest import AWSResponse

path, params = sys.argv[1], json.loads(sys.argv[2])
client = boto3.client("credentialbroker", region_name=os.environ["AWS_REGION"],
                      endpoint_url="https://" + os.environ["CB_VPCE_DNS"])
captured = {}


def stop_before_send(request, **_):
    captured["headers"] = request.headers
    captured["body"] = request.body if isinstance(request.body, bytes) else request.body.encode()
    return AWSResponse(request.url, 200, {}, None)  # short-circuits the send


client.meta.events.register("before-send", stop_before_send)
operation = {"/oauth2/token": client.get_o_auth_token, "/GetApiKey": client.get_api_key}[path]
try:
    operation(**params)
except Exception:
    pass  # the fake response does not parse; only the request matters
if "headers" not in captured:
    sys.exit("the SDK did not build a request")


def header(name):
    v = captured["headers"][name]
    return v.decode() if isinstance(v, bytes) else v


print("x-agent-amz-date: " + header("X-Amz-Date"))
print("x-agent-amz-security-token: " + header("X-Amz-Security-Token"))
print("x-agent-amz-authorization: " + header("Authorization"))
print("x-agent-amz-body: " + base64.b64encode(captured["body"]).decode())
