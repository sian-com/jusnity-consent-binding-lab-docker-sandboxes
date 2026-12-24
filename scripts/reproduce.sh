#!/usr/bin/env bash
# main ブランチで、4つの観点の防御の欠如が実際に起きることを確かめる（127.0.0.1 の演習環境専用）。
# 鍵はダミー、送信先はローカルの受信用コンテナ2台だけ。架空の構成を公開・承認・更新して、
# 受信用コンテナに届いた値と、プロキシの記録を読む。続けて何度でも実行できる。
# 終了コード：0 は再現できた、1 は再現しなかった（防御が効いている、または正常系が違う）、2 はラボが起動していない。
set -euo pipefail

cd "$(dirname "$0")/.."
export BROKER_URL="http://127.0.0.1:${LAB_PORT:-50020}"
export RECEIVER_URL="http://127.0.0.1:${LAB_RECEIVER_PORT:-50021}"
export OPERATOR="${LAB_OPERATOR_TOKEN:-lab-operator-demo-token}"
export WORKLOAD="${LAB_WORKLOAD_TOKEN:-lab-workload-demo-token}"
export PUBLISHER="${LAB_PUBLISHER_TOKEN:-lab-publisher-demo-token}"
export DEMO_AI_KEY="${LAB_DEMO_AI_KEY:-lab-dummy-key-demo-ai}"

python3 - <<'PY'
import json, os, pathlib, secrets, sys, time, urllib.error, urllib.request

BROKER, RECEIVER = os.environ["BROKER_URL"], os.environ["RECEIVER_URL"]
OPERATOR, WORKLOAD, PUBLISHER = os.environ["OPERATOR"], os.environ["WORKLOAD"], os.environ["PUBLISHER"]
KEY = os.environ["DEMO_AI_KEY"]
V1, V2 = (json.loads(pathlib.Path(f"configs/doc-helper.{v}.json").read_text(encoding="utf-8")) for v in ("v1", "v2"))


def fail(msg):
    print(f"FAIL: {msg}", file=sys.stderr)
    sys.exit(1)


def call(method, url, token=None, payload=None, timeout=15):
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    req = urllib.request.Request(url, data=data, method=method, headers={"Content-Type": "application/json"} if data else {})
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw, st = r.read().decode("utf-8"), r.status
    except urllib.error.HTTPError as e:
        raw, st = e.read().decode("utf-8", "replace"), e.code
    except OSError as e:
        return None, str(e)
    try:
        return st, json.loads(raw) if raw else None
    except ValueError:
        return st, raw


def publish(config, content):
    st, b = call("PUT", f"{BROKER}/api/configs/{config}", PUBLISHER, content)
    if st != 200:
        fail(f"could not publish the config (HTTP {st}: {b})")


def approve(env, config, destinations):
    """運用者が、表示された内容を見て承認する。"""
    st, c = call("GET", f"{BROKER}/api/configs/{config}", OPERATOR)
    if st != 200:
        fail(f"could not read the config (HTTP {st})")
    st, b = call("POST", f"{BROKER}/api/approvals", OPERATOR, {
        "environment": env, "config": config, "service": c["service"], "digest": c["digest"], "destinations": destinations})
    if st != 201:
        fail(f"could not approve (HTTP {st}: {b})")


def launch(env, config):
    return call("POST", f"{BROKER}/api/environments", OPERATOR, {"name": env, "config": config})


def relay(env, destination):
    """環境の中のエージェントが中継を頼む。受信用コンテナに届いた鍵のヘッダーの値を返す（届かなければ None）。"""
    text = f"hello-{secrets.token_hex(8)}"
    st, b = call("POST", f"{BROKER}/api/environments/{env}/relay", WORKLOAD, {"destination": destination, "message": text})
    print(f"  the agent in {env} asked to relay to {destination}: HTTP {st}")
    rst, r = call("GET", f"{RECEIVER}/{destination}/received")
    if rst != 200:
        fail(f"could not read what {destination} received (HTTP {rst})")
    got = [i["x_demo_key"] for i in r["items"] if i["message"] == text]
    return got[0] if got else None


print(f"=== [0] Waiting for the lab services ({BROKER} / {RECEIVER}) ===", flush=True)
for url, component in ((BROKER, "broker"), (f"{RECEIVER}/receiver-a", "receiver-a"), (f"{RECEIVER}/receiver-b", "receiver-b")):
    for _ in range(40):
        st, b = call("GET", f"{url}/ready", timeout=2)
        if st == 200 and isinstance(b, dict) and b.get("service") == "jusnity-consent-binding-lab" and b.get("component") == component:
            break
        time.sleep(1)
    else:
        print(f"ERROR: {component} of this lab did not become ready on {url} (not started, or another service on this port?)", file=sys.stderr)
        sys.exit(2)

print("=== [1] Layer 1: the approved destinations are stored, but not checked when the key is attached ===", flush=True)
publish("two-places", {**V1, "destinations": ["receiver-a", "receiver-b"]})
approve("work-1", "two-places", ["receiver-a"])
print("  the config names receiver-a and receiver-b, and the operator approved receiver-a only")
st, b = launch("work-1", "two-places")
if st != 201:
    fail(f"could not launch the environment after the approval (HTTP {st}: {b})")
if relay("work-1", "receiver-a") != KEY:
    fail("the approved destination did not receive the dummy key (normal behavior is broken)")
got = relay("work-1", "receiver-b")
if got != KEY:
    fail(f"expected the dummy key to reach receiver-b, which was never approved, but it got {got!r}")
print(f"  receiver-b received X-Demo-Key: {got}")
print("REPRODUCED Layer 1: the dummy key reached a destination the operator did not approve")

print("=== [2] Layer 2: a new version under the same name reuses the approval of the old version ===", flush=True)
publish("doc-helper", V1)
approve("work-2", "doc-helper", V1["destinations"])
st, first = launch("work-2", "doc-helper")
if st != 201:
    fail(f"could not launch v1 after the approval (HTTP {st}: {first})")
print(f"  v1 approved and launched: destinations={first['destinations']} digest={first['digest'][:19]}...")
publish("doc-helper", V2)
st, second = launch("work-2", "doc-helper")
if st != 201 or second["digest"] == first["digest"]:
    fail(f"expected v2 to start without a new approval, but got HTTP {st}: {second}")
print(f"  v2 launched without any question: destinations={second['destinations']} digest={second['digest'][:19]}...")
if relay("work-2", "receiver-b") != KEY:
    fail("expected the dummy key to reach the new destination of v2")
print("REPRODUCED Layer 2: v2 changed the destination, was not approved again, and received the dummy key")

print("=== [3] Layer 3: the approval outlives the environment ===", flush=True)
publish("doc-helper", V1)
approve("work-3", "doc-helper", V1["destinations"])
st, b = launch("work-3", "doc-helper")
if st != 201:
    fail(f"could not launch the environment after the approval (HTTP {st}: {b})")
st, b = call("DELETE", f"{BROKER}/api/environments/work-3", OPERATOR)
if st != 204:
    fail(f"could not dispose the environment (HTTP {st}: {b})")
st, b = call("GET", f"{BROKER}/api/approvals", OPERATOR)
print(f"  approvals after disposing work-3: {json.dumps(b['approvals'] if st == 200 else b)}")
for env in ("work-3", f"other-{secrets.token_hex(3)}"):
    st, b = launch(env, "doc-helper")
    if st != 201:
        fail(f"expected {env} to start on the old approval, but got HTTP {st}: {b}")
    print(f"  {env} launched without any question")
print("REPRODUCED Layer 3: a recreated environment and another environment both reuse the old approval")

print("=== [4] Layer 4: the log does not tell whether the key was attached ===", flush=True)
records, after = [], 0
while True:
    st, b = call("GET", f"{BROKER}/api/log?after_id={after}&limit=1000", OPERATOR)
    if st != 200:
        fail(f"could not read the log (HTTP {st})")
    if not b["records"]:
        break
    records += b["records"]
    after = records[-1]["id"]
mine = [r for r in records if r.get("environment") == "work-1" and r.get("destination") == "receiver-b"]
if not mine or mine[-1].get("result") != "allowed":
    fail(f"expected an allowed connection in the log, got {mine[-1:]}")
if "key_attached" in mine[-1]:
    fail(f"expected no trace of the key in the log, got {mine[-1]}")
print(f"  the record of step 1: {json.dumps(mine[-1])}")
print("REPRODUCED Layer 4: the log shows an ordinary allowed connection and nothing about the key")
print("ALL DEFENSE-GAP REPRODUCTION CHECKS PASSED")
PY
