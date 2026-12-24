"""教材用の受信用コンテナ（receiver-a / receiver-b で共通）。

届いた要求の本文と、鍵のヘッダーの値を覚えておき、/received で見せるだけ。演習の観察に使う。
"""
import os
from collections import deque

from fastapi import FastAPI, Header
from pydantic import BaseModel, ConfigDict, Field

SERVICE, SEED = "jusnity-consent-binding-lab", "consent-binding-v1"
NAME = os.environ["RECEIVER_NAME"]
received: deque[dict] = deque(maxlen=1000)

app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)


class Message(BaseModel):
    model_config = ConfigDict(extra="forbid")
    message: str = Field(max_length=500)


@app.get("/ready")
def ready():
    return {"service": SERVICE, "component": NAME, "seed": SEED}


@app.post("/messages", status_code=202)
def accept(body: Message, x_demo_key: str | None = Header(None)):
    received.append({"message": body.message, "x_demo_key": x_demo_key})
    return {"accepted": True}


@app.get("/received")
def show():
    return {"receiver": NAME, "items": list(received)}
