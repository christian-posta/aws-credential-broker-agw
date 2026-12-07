"""The whole model 2 client in Python, for comparing what each model asks of the agent
(docs/walkthrough.md, step 6). Not used by the demo scripts. Runs in an agent task with boto3
1.44.18 (after sdk_setup: /tmp/sdk/bin/python -I client_model2.py); the addresses come from the
task's environment. Verified in a billing-agent task on 2026-12-07: the orders response, exit 0.
"""
import os
import urllib.request

import boto3

GATEWAY = "http://" + os.environ["GATEWAY_DNS"] + ":3000"  # agentgateway

# 1. Prove who you are: an AWS-signed JWT for your own role (credentials from the task role).
sts = boto3.client("sts", region_name="us-west-2")
jwt = sts.get_web_identity_token(Audience=["agentgateway"], SigningAlgorithm="ES384",
                                 DurationSeconds=300)["WebIdentityToken"]

# 2. Call the API through the gateway. That's all: the gateway gets the credential.
req = urllib.request.Request(GATEWAY + "/orders", headers={"Authorization": "Bearer " + jwt})
print(urllib.request.urlopen(req).read().decode())
