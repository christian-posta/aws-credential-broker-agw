"""Prints an ECS task definition (JSON) for ecs/20-deploy.sh.

    python3 -I taskdefs.py gateway|gateway-5b|mock-saas|agent <rendered-config-or-agent-name>

Reads settings from the environment (aws/env.sh, aws/.state.env, ecs/common.sh).
The stock agentgateway image has no shell, so its config is passed inline with `-c`.
"""
import json
import os
import sys

e = os.environ
prefix, account, region = e["PREFIX"], e["ACCOUNT_ID"], e["AWS_REGION"]
tags = [{"key": e["PROJECT_TAG_KEY"], "value": e["PROJECT_TAG_VALUE"]}]


def role(name):
    return f"arn:aws:iam::{account}:role/{name}"


def logs(prefix_):
    return {
        "logDriver": "awslogs",
        "options": {
            "awslogs-group": e["LOG_GROUP"],
            "awslogs-region": region,
            "awslogs-stream-prefix": prefix_,
        },
    }


def taskdef(family, container, task_role=None, memory="512"):
    td = {
        "family": family,
        "requiresCompatibilities": ["FARGATE"],
        "networkMode": "awsvpc",
        "cpu": "256",
        "memory": memory,
        "runtimePlatform": {"cpuArchitecture": "X86_64", "operatingSystemFamily": "LINUX"},
        "executionRoleArn": e["ECS_EXEC_ROLE_ARN"],
        "containerDefinitions": [container],
        "tags": tags,
    }
    if task_role:
        td["taskRoleArn"] = role(task_role)
    return td


kind, arg = sys.argv[1], sys.argv[2]

if kind == "gateway":
    print(json.dumps(taskdef(f"{prefix}-gateway", {
        "name": "agentgateway",
        "image": e["AGW_IMAGE"],
        "essential": True,
        "command": ["-c", open(arg).read()],
        "portMappings": [{"containerPort": 3000, "protocol": "tcp"}],
        "environment": [
            {"name": "AWS_REGION", "value": region},
            {"name": "RUST_LOG", "value": e.get("RUST_LOG", "info")},
        ],
        "logConfiguration": logs("gateway"),
    }, task_role=e["GATEWAY_ROLE"])))

elif kind == "gateway-5b":
    # Model 5b (phase 3). No task role: this gateway has no AWS credentials at all. Broker calls
    # carry the agent's own signature.
    print(json.dumps(taskdef(f"{prefix}-gateway-5b", {
        "name": "agentgateway",
        "image": e["AGW_IMAGE"],
        "essential": True,
        "command": ["-c", open(arg).read()],
        "portMappings": [{"containerPort": 3000, "protocol": "tcp"}],
        "environment": [{"name": "RUST_LOG", "value": e.get("RUST_LOG", "info")}],
        "logConfiguration": logs("gateway-5b"),
    })))

elif kind == "mock-saas":
    # No task role: the mock SaaS has no AWS permissions.
    print(json.dumps(taskdef(f"{prefix}-mock-saas", {
        "name": "mock-saas",
        "image": e["AGW_IMAGE"],
        "essential": True,
        "command": ["-c", open(arg).read()],
        "portMappings": [{"containerPort": 4000, "protocol": "tcp"}],
        # The config references ${SEARCH_API_KEY}; agentgateway expands it at load time.
        "secrets": [{"name": "SEARCH_API_KEY", "valueFrom": e["SEARCH_KEY_SECRET_ARN"]}],
        "logConfiguration": logs("mock-saas"),
    })))

elif kind == "agent":
    agent = arg
    here = os.path.dirname(os.path.abspath(__file__))
    # The agent image has python3 but not these signers; write them out before the agent script runs.
    # sigv4_sign.py is standard library only; sdk_sign.py uses boto3, installed on first use (D25).
    signer = open(os.path.join(here, "sigv4_sign.py")).read()
    sdk_signer = open(os.path.join(here, "sdk_sign.py")).read()
    # The agent script goes to /tmp/agent-lib.sh too, so an ECS Exec shell can source its helpers.
    # /tmp/agent-env.sh keeps the task's environment for ECS Exec sessions. AGENT_CMD (bash) runs after
    # the steps: walkthrough.sh uses it to run one command as the agent when ECS Exec isn't available.
    # AGENT_HOLD (seconds) keeps the task up for ecs/agent-shell.sh and walkthrough.sh.
    script = ("cat >/tmp/sigv4_sign.py <<'SIGNER_EOF'\n" + signer + "SIGNER_EOF\n"
              + "cat >/tmp/sdk_sign.py <<'SDK_SIGNER_EOF'\n" + sdk_signer + "SDK_SIGNER_EOF\n"
              + "cat >/tmp/agent-lib.sh <<'AGENT_EOF'\n" + open(os.path.join(here, "agent-task.sh")).read()
              + "AGENT_EOF\n"
              + "set -u\n. /tmp/agent-lib.sh\n"
              + "export -p >/tmp/agent-env.sh\n"
              + 'if [ -n "${AGENT_CMD:-}" ]; then set +u; eval "$AGENT_CMD"; fi\n'
              + 'if [ -n "${AGENT_HOLD:-}" ]; then echo "agent shell ready for ${AGENT_HOLD}s"; sleep "$AGENT_HOLD"; fi\n')
    print(json.dumps(taskdef(f"{prefix}-{agent}", {
        "name": "agent",
        "image": e["AGENT_IMAGE"],
        "essential": True,
        "entryPoint": ["bash", "-c"],
        "command": [script],
        "environment": [
            {"name": "AGENT_NAME", "value": agent},
            {"name": "AWS_REGION", "value": region},
            {"name": "AWS_PAGER", "value": ""},
            {"name": "AGENT_JWT_AUDIENCE", "value": e["AGENT_JWT_AUDIENCE"]},
            {"name": "GATEWAY_DNS", "value": e["GATEWAY_DNS"]},
            {"name": "SAAS_DNS", "value": e["SAAS_DNS"]},
            {"name": "ORDERS_PROVIDER_ARN", "value": e["ORDERS_PROVIDER_ARN"]},
            # Model 5b (set once ecs/30-model5b.sh has run): the second gateway, the broker endpoint
            # the agent signs for, and the broker request each route allows (the gateway checks the
            # fields, not the bytes, D25).
            {"name": "GATEWAY_5B_DNS", "value": e.get("GATEWAY_5B_DNS", "")},
            {"name": "CB_VPCE_DNS", "value": e.get("CB_VPCE_DNS", "")},
            {"name": "BODY_ORDERS", "value": e.get("BODY_ORDERS", "")},
            {"name": "BODY_SEARCH", "value": e.get("BODY_SEARCH", "")},
            {"name": "STEPS", "value": "whoami:-"},
        ],
        "logConfiguration": logs("agent"),
    }, task_role=f"{prefix}-{agent}",
        # 1 GB: dnf, which installs Python 3.12 for the SDK step, is killed (exit 137) in 512 MB (D25).
        memory="1024")))

else:
    sys.exit(f"unknown kind {kind}")
