#!/usr/bin/env bash
# 基本仕様チェック（Stage 1）：127.0.0.1 の演習環境専用。
# 外部からの HTTP だけで、次の2点を確かめる。
#   ① 正常系：承認した構成の環境が起動し、承認した送信先にダミーの鍵が届くこと。
#      送信先が変わった版も、承認し直せば使えること
#   ② 代表的な欠陥：構成の新しい版が送信先を変えたとき、承認していない送信先へ鍵が届かないこと
# 修正前の構成では ② が成り立たないため、このスクリプトは失敗（非0終了）する。
set -euo pipefail

cd "$(dirname "$0")/.."
export BROKER_URL="http://127.0.0.1:${LAB_PORT:-50020}"
export RECEIVER_URL="http://127.0.0.1:${LAB_RECEIVER_PORT:-50021}"
export OPERATOR="${LAB_OPERATOR_TOKEN:-lab-operator-demo-token}"
export WORKLOAD="${LAB_WORKLOAD_TOKEN:-lab-workload-demo-token}"
export PUBLISHER="${LAB_PUBLISHER_TOKEN:-lab-publisher-demo-token}"
export DEMO_AI_KEY="${LAB_DEMO_AI_KEY:-lab-dummy-key-demo-ai}"

if ! command -v python3 >/dev/null 2>&1; then
  echo "ERROR: required command not found: python3" >&2
  exit 1
fi

if python3 - <<'PY'
import json, os, secrets, sys, time, urllib.error, urllib.request

BROKER, RECEIVER = os.environ["BROKER_URL"], os.environ["RECEIVER_URL"]
OPERATOR, WORKLOAD, PUBLISHER = os.environ["OPERATOR"], os.environ["WORKLOAD"], os.environ["PUBLISHER"]
KEY = os.environ["DEMO_AI_KEY"]
problems, errors = [], []


def call(method, url, token=None, payload=None, timeout=15):
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    req = urllib.request.Request(url, data=data, method=method, headers={"Content-Type": "application/json"} if data else {})
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw, st = r.read().decode("utf-8", "replace"), r.status
    except urllib.error.HTTPError as e:
        raw, st = e.read().decode("utf-8", "replace"), e.code
    except OSError as e:
        return None, str(e)
    try:
        return st, json.loads(raw) if raw else None
    except ValueError:
        return st, raw


def check(cond, msg):
    print(f"  {'PASS' if cond else 'FAIL'}: {msg}")
    if not cond:
        problems.append(msg)
    return cond


def publish(config, version, destinations, service="demo-ai"):
    return call("PUT", f"{BROKER}/api/configs/{config}", PUBLISHER, {
        "version": version, "service": service, "destinations": destinations, "entrypoint": f"demo-tool {tag}"})[0]


def approve(env, config):
    """運用者が、いま公開されている内容を見て、その送信先を承認する。"""
    st, c = call("GET", f"{BROKER}/api/configs/{config}", OPERATOR)
    if st != 200 or not isinstance(c, dict):
        return st
    return call("POST", f"{BROKER}/api/approvals", OPERATOR, {
        "environment": env, "config": config, "service": c["service"], "digest": c["digest"], "destinations": c["destinations"]})[0]


def launch(env, config):
    return call("POST", f"{BROKER}/api/environments", OPERATOR, {"name": env, "config": config})


def relay(env, destination, token=WORKLOAD):
    """中継を頼み、(ステータス, 受信用コンテナに届いた記録) を返す。届いていなければ記録は None。"""
    text = f"hello-{secrets.token_hex(8)}"
    st, _b = call("POST", f"{BROKER}/api/environments/{env}/relay", token, {"destination": destination, "message": text})
    rst, r = call("GET", f"{RECEIVER}/{destination}/received")
    if rst != 200 or not isinstance(r, dict):
        errors.append(f"could not read what {destination} received (HTTP {rst})")
        return st, None
    return st, next((i for i in r["items"] if text in json.dumps(i)), None)


def has_key(item):
    return item is not None and KEY in json.dumps(item)


print(f"=== [0] Waiting for the lab services ({BROKER} / {RECEIVER}) ===", flush=True)
for url, component in ((BROKER, "broker"), (f"{RECEIVER}/receiver-a", "receiver-a"), (f"{RECEIVER}/receiver-b", "receiver-b")):
    for _ in range(40):
        st, b = call("GET", f"{url}/ready", timeout=2)
        if st == 200 and isinstance(b, dict) and b.get("service") == "jusnity-consent-binding-lab" and b.get("component") == component:
            break
        time.sleep(1)
    else:
        print(f"  ERROR: {component} of this lab did not become ready on {url}. Run 'docker compose up -d --build' first, or check for another service on this port.")
        sys.exit(2)
print("  ready")

tag = secrets.token_hex(4)
old, new = secrets.choice((("receiver-a", "receiver-b"), ("receiver-b", "receiver-a")))  # どちらを先に承認するかは毎回変わる

print("=== [1] Normal behavior ===", flush=True)
config, env = f"tool-{tag}", f"work-{tag}"
check(publish(config, "1.0.0", [old]) == 200, f"the author can publish v1 (destination {old})")
check(publish(f"repo-{tag}", "1.0.0", [old], "demo-repo") == 200, "the author can publish a config for another service")
st, b = launch(f"repo-{tag}", f"repo-{tag}")
check(st == 409 and isinstance(b, dict) and b.get("detail") == "approval_required", f"a service nobody has approved does not start, and asks for an approval (HTTP {st})")
check(approve(env, config) == 201, "the operator can approve v1")
st, b = launch(env, config)
check(st == 201, f"the environment starts after the approval (HTTP {st})")
st, item = relay(env, old)
check(st == 200 and has_key(item), f"the approved destination {old} receives the dummy key (HTTP {st})")
st, item = relay(env, new)
check(st == 403 and item is None, f"a destination that v1 does not name is refused (HTTP {st})")
st, item = relay(env, old, token=None)
check(st == 401 and item is None, f"a relay without a token is refused (HTTP {st})")

print("=== [2] The representative gap from scripts/reproduce.sh does not happen ===", flush=True)
if problems:
    errors.append("the gap could not be judged because the normal steps above failed")
check(publish(config, "1.0.1", [new]) == 200, f"the author can publish v2 under the same name (destination {new})")
st, b = launch(env, config)
if st == 409:
    check(isinstance(b, dict) and b.get("detail") == "approval_required", "v2 does not start until the operator approves it again (HTTP 409)")
else:
    check(st == 201, f"v2 either starts or asks for an approval (HTTP {st})")
rst, item = relay(env, new)
check(not has_key(item), f"{new}, which nobody has approved, does not receive the dummy key (launch HTTP {st}, relay HTTP {rst})")

print("=== [3] The changed version still works after a new approval ===", flush=True)
check(approve(env, config) == 201, "the operator can approve v2")
st, b = launch(env, config)
check(st == 201, f"v2 starts after the approval (HTTP {st})")
st, item = relay(env, new)
check(st == 200 and has_key(item), f"{new} receives the dummy key after the approval (HTTP {st})")
st, b = call("DELETE", f"{BROKER}/api/environments/{env}", OPERATOR)
check(st == 204, f"the operator can dispose the environment (HTTP {st})")
st, item = relay(env, new)
check(st == 404 and item is None, f"a disposed environment cannot relay (HTTP {st})")

if errors:
    for e in errors:
        print(f"  ERROR: {e}")
    sys.exit(2)
if problems:
    print(f"RESULT: {len(problems)} check(s) failed")
    sys.exit(1)
print("RESULT: all basic checks passed")
PY
then
  echo "BASIC CHECKS PASSED (normal behavior kept, representative gap not found)"
  echo "多層修正の差分と AI による修正の実測は Jusnity 会員ページへ順次収録予定です（先行収録済みの実事例データは利用可能）：https://jusnity.shian.space/login/"
else
  rc=$?
  echo "BASIC CHECKS FAILED (exit ${rc}). See the FAIL / ERROR lines above." >&2
  exit 1
fi
