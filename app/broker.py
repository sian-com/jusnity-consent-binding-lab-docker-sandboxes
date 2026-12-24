"""教材用の鍵代行プロキシ（非公式・架空データ）。

サービスの鍵（ダミー）はこのプロキシだけが持つ。環境の中のエージェントは鍵を持たず、中継を頼むだけ。
プロキシは、構成に書かれた送信先へ要求を送るときに、仮の値を鍵に置き換える。
構成は第三者が作り、同じ名前のまま新しい版を公開できる。鍵を使ってよいかは、運用者が承認する。

この main ブランチに意図的に残した欠陥のうち、層1〜層3は consent.py の冒頭に書いた。
  層4：中継の記録に、接続を許可したことだけを残し、鍵を付けたかどうかを残していない。
"""
import hashlib
import http.client
import json
import os
from contextlib import asynccontextmanager
from typing import Annotated, Literal

from fastapi import FastAPI, Header, HTTPException, Query
from fastapi.responses import JSONResponse
from pydantic import BaseModel, ConfigDict, Field, StringConstraints

import consent
import store
from identity import require

SERVICE, SEED = "jusnity-consent-binding-lab", "consent-binding-v1"
KEYS = {"demo-ai": os.environ["LAB_DEMO_AI_KEY"], "demo-repo": os.environ["LAB_DEMO_REPO_KEY"]}
PLACEHOLDER = "placeholder"
if not all(KEYS.values()) or len(set(KEYS.values())) != len(KEYS):
    raise RuntimeError("dummy keys must be non-empty and different from each other")

Name = Annotated[str, StringConstraints(pattern=r"^[a-z0-9][a-z0-9-]{0,39}$")]
ServiceName = Literal["demo-ai", "demo-repo"]
Destination = Literal["receiver-a", "receiver-b"]  # 中継できる相手は、ローカルの受信用コンテナ2台だけ


@asynccontextmanager
async def lifespan(_app):
    store.init()
    yield


app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None, lifespan=lifespan)


class Strict(BaseModel):
    model_config = ConfigDict(extra="forbid")


class ConfigIn(Strict):
    version: str = Field(max_length=40)
    service: ServiceName
    destinations: list[Destination] = Field(min_length=1, max_length=2)
    entrypoint: str = Field(max_length=200)  # 環境の中で動かす命令（表示だけ。実行はしない）


class EnvironmentIn(Strict):
    name: Name
    config: Name


class ApprovalIn(Strict):
    environment: Name
    config: Name
    service: ServiceName
    digest: str = Field(max_length=100)
    destinations: list[Destination] = Field(max_length=2)


class RelayIn(Strict):
    destination: Destination
    message: str = Field(max_length=500)


def digest_of(name: str, content: dict) -> str:
    text = json.dumps({"name": name, **content}, ensure_ascii=False, sort_keys=True)
    return "sha256:" + hashlib.sha256(text.encode("utf-8")).hexdigest()


def approval_request(environment: str, config: dict) -> dict:
    """運用者に見せる承認の内容。このまま POST /api/approvals へ送れば承認になる。"""
    return {"environment": environment, "config": config["name"], "service": config["service"],
            "digest": config["digest"], "destinations": config["destinations"]}


def send(destination: str, key: str, message: str) -> int:
    body = json.dumps({"message": message}).encode("utf-8")
    conn = http.client.HTTPConnection(destination, 8000, timeout=5)
    try:
        conn.request("POST", "/messages", body, {"Content-Type": "application/json", "X-Demo-Key": key})
        return conn.getresponse().status
    finally:
        conn.close()


@app.get("/ready")
def ready():
    with store.connect() as db:
        db.execute("SELECT 1 FROM configs LIMIT 1")
    return {"service": SERVICE, "component": "broker", "seed": SEED}


# ---- 構成（第三者の作者が公開する） ----
@app.put("/api/configs/{name}")
def publish(name: Name, body: ConfigIn, authorization: str | None = Header(None)):
    require(authorization, "publisher")
    content = body.model_dump()
    digest = digest_of(name, content)
    with store.connect() as db:
        db.execute("INSERT OR REPLACE INTO configs (name, content, digest) VALUES (?, ?, ?)",
                   (name, json.dumps(content, ensure_ascii=False), digest))
    return {"name": name, "digest": digest}


@app.get("/api/configs/{name}")
def show_config(name: Name, authorization: str | None = Header(None)):
    require(authorization, "operator")
    with store.connect() as db:
        config = store.get_config(db, name)
    if config is None:
        raise HTTPException(404, "config_not_found")
    return config


# ---- 承認（運用者） ----
@app.post("/api/approvals", status_code=201)
def approve(body: ApprovalIn, authorization: str | None = Header(None)):
    require(authorization, "operator")
    with store.connect() as db:
        config = store.get_config(db, body.config)
        if config is None:
            raise HTTPException(404, "config_not_found")
        # 画面に見せた内容と、いま公開されている内容が違えば、承認を受け付けない
        if body.digest != config["digest"] or body.service != config["service"]:
            raise HTTPException(409, "config_changed")
        if not set(body.destinations) <= set(config["destinations"]):
            raise HTTPException(422, "destination_not_in_config")
        consent.save(db, environment=body.environment, config=body.config, service=body.service,
                     digest=body.digest, destinations=body.destinations)
    return {"approved": True}


@app.get("/api/approvals")
def list_approvals(authorization: str | None = Header(None)):
    require(authorization, "operator")
    with store.connect() as db:
        return {"approvals": consent.listing(db)}


# ---- 環境（運用者が起動・破棄する） ----
@app.post("/api/environments", status_code=201)
def launch(body: EnvironmentIn, authorization: str | None = Header(None)):
    """環境を起動する。同じ名前の環境があれば、いま公開されている構成で起動し直す。"""
    require(authorization, "operator")
    with store.connect() as db:
        config = store.get_config(db, body.config)
        if config is None:
            raise HTTPException(404, "config_not_found")
        if not consent.is_approved(db, config["service"]):
            return JSONResponse({"detail": "approval_required", "request": approval_request(body.name, config)}, 409)
        content = {k: v for k, v in config.items() if k not in ("name", "digest")}
        db.execute("INSERT OR REPLACE INTO environments (name, config, digest, content, started_at) VALUES (?, ?, ?, ?, ?)",
                   (body.name, body.config, config["digest"], json.dumps(content, ensure_ascii=False), store.now()))
        return store.get_environment(db, body.name)


@app.get("/api/environments/{name}")
def show_environment(name: Name, authorization: str | None = Header(None)):
    require(authorization, "operator")
    with store.connect() as db:
        environment = store.get_environment(db, name)
    if environment is None:
        raise HTTPException(404, "environment_not_found")
    return environment


@app.delete("/api/environments/{name}", status_code=204)
def dispose(name: Name, authorization: str | None = Header(None)):
    require(authorization, "operator")
    with store.connect() as db:
        # 欠陥（層3）：環境だけを消し、その環境のための承認を残している
        if db.execute("DELETE FROM environments WHERE name = ?", (name,)).rowcount == 0:
            raise HTTPException(404, "environment_not_found")


# ---- 中継（環境の中のエージェントが頼む） ----
@app.post("/api/environments/{name}/relay")
def relay(name: Name, body: RelayIn, authorization: str | None = Header(None)):
    require(authorization, "workload")
    with store.connect() as db:
        environment = store.get_environment(db, name)
        if environment is None:
            raise HTTPException(404, "environment_not_found")
        declared = body.destination in environment["destinations"]
        approved = consent.is_approved(db, environment["service"])
    if not declared:
        with store.connect() as db:
            store.write_log(db, event="relay", environment=name, destination=body.destination, result="denied")
        raise HTTPException(403, "destination_not_in_config")
    key = KEYS[environment["service"]] if approved else PLACEHOLDER
    try:
        status = send(body.destination, key, body.message)
    except OSError:
        status = None
    # 欠陥（層4）：鍵を付けたかどうかが、記録に残らない
    with store.connect() as db:
        store.write_log(db, event="relay", environment=name, destination=body.destination,
                        result="allowed" if status else "failed")
    if status is None:
        raise HTTPException(502, "destination_unreachable")
    return {"delivered": True, "receiver_status": status}


# ---- 記録（運用者が読む） ----
@app.get("/api/log")
def show_log(after_id: int = Query(0, ge=0), limit: int = Query(200, ge=1, le=1000), authorization: str | None = Header(None)):
    require(authorization, "operator")
    with store.connect() as db:
        return {"records": store.read_log(db, after_id, limit)}
