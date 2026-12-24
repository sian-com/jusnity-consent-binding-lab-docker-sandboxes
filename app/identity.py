"""デモ用トークンの照合。値は環境変数から受け取る。"""
import hmac
import os

from fastapi import HTTPException

ENV_OF = {
    "operator": "LAB_OPERATOR_TOKEN",    # 承認し、環境を起動・破棄し、記録を読む人
    "workload": "LAB_WORKLOAD_TOKEN",    # 環境の中で動くエージェント（中継を頼むだけ）
    "publisher": "LAB_PUBLISHER_TOKEN",  # 構成の作者（第三者。いつでも新しい版を公開できる）
}


def load_tokens() -> dict[str, str]:
    tokens = {role: os.environ.get(env, "").strip() for role, env in ENV_OF.items()}
    if not all(tokens.values()) or len(set(tokens.values())) != len(tokens):
        raise RuntimeError("demo tokens must be non-empty and different from each other")
    return tokens


TOKENS = load_tokens()


def role_of(authorization: str | None) -> str | None:
    """Authorization: Bearer <token> の持ち主の役割を返す。分からなければ None。"""
    if not authorization or not authorization.startswith("Bearer "):
        return None
    given = authorization[len("Bearer "):].strip().encode("utf-8")
    found = None
    for role, token in TOKENS.items():
        if hmac.compare_digest(given, token.encode("utf-8")):
            found = role
    return found


def require(authorization: str | None, wanted: str) -> None:
    role = role_of(authorization)
    if role is None:
        raise HTTPException(401, "authentication_required")
    if role != wanted:
        raise HTTPException(403, "forbidden")
