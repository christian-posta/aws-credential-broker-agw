"""The whole model 5b client in Python, for comparing what each model asks of the agent
(docs/walkthrough.md, step 6). Not used by the demo scripts. Runs in an agent task with boto3
1.44.18 (after sdk_setup: /tmp/sdk/bin/python -I client_model5b.py); the addresses come from the
task's environment. Verified in a billing-agent task on 2026-12-07: the orders response, exit 0.
"""
import base64
import os
import urllib.request

import boto3
from botocore.awsrequest import AWSResponse

GATEWAY = "http://" + os.environ["GATEWAY_5B_DNS"] + ":3000"  # agentgateway-5b
ENDPOINT = "https://" + os.environ["CB_VPCE_DNS"]  # the broker's VPC endpoint (the name only; the agent can't connect to it)
# The broker request the /orders route allows. It must match the gateway's config field for field.
ORDERS = {"credentialProviderArn": os.environ["ORDERS_PROVIDER_ARN"],
          "grantType": "CLIENT_CREDENTIALS", "scopes": ["orders/read"]}

# 1. Prove who you are: the same JWT as model 2.
sts = boto3.client("sts", region_name="us-west-2")
jwt = sts.get_web_identity_token(Audience=["agentgateway"], SigningAlgorithm="ES384",
                                 DurationSeconds=300)["WebIdentityToken"]

# 2. Have the SDK build and sign the broker call, and stop it before it is sent.
broker = boto3.client("credentialbroker", region_name="us-west-2", endpoint_url=ENDPOINT)
signed = {}


def stop_before_send(request, **_):
    signed["headers"], signed["body"] = request.headers, request.body
    return AWSResponse(request.url, 200, {}, None)  # a fake response: nothing goes out


broker.meta.events.register("before-send", stop_before_send)
try:
    broker.get_o_auth_token(**ORDERS)
except Exception:
    pass  # the fake response doesn't parse; only the signed request matters


def text(v):
    return v.decode() if isinstance(v, bytes) else v


body = signed["body"] if isinstance(signed["body"], bytes) else signed["body"].encode()

# 3. Call the API through the gateway with the JWT, the signature, and the exact bytes signed.
#    The signature is good for about 5 minutes, so sign again for each request.
req = urllib.request.Request(GATEWAY + "/orders", headers={
    "Authorization": "Bearer " + jwt,
    "x-agent-amz-date": text(signed["headers"]["X-Amz-Date"]),
    "x-agent-amz-security-token": text(signed["headers"]["X-Amz-Security-Token"]),
    "x-agent-amz-authorization": text(signed["headers"]["Authorization"]),
    "x-agent-amz-body": base64.b64encode(body).decode(),
})
print(urllib.request.urlopen(req).read().decode())
