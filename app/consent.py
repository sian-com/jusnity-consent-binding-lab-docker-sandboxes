"""運用者の承認の保存と照合。

この main ブランチには、教材用に次の欠陥を意図的に残している。
  層1：承認された送信先（destinations）を保存しているのに、鍵を付けるときに読んでいない。
       サービス名の行があるかどうかだけで決めている（送信先が空の承認も「承認あり」になる）。
  層2：承認がどの構成の、どの内容（ダイジェスト）に対するものかを保存していない。
  層3：承認がどの環境のためのものかを保存していない。環境を破棄しても承認は残る（broker.py の dispose）。
"""
import json

import store


def save(db, *, environment: str, config: str, service: str, digest: str, destinations: list[str]) -> None:
    # 欠陥（層2・層3）：environment・config・digest を受け取っているのに、保存していない
    db.execute(
        "INSERT OR REPLACE INTO approvals (service, destinations, approved_at) VALUES (?, ?, ?)",
        (service, json.dumps(destinations), store.now()),
    )


def is_approved(db, service: str) -> bool:
    # 欠陥（層1）：destinations は、どこからも読まれていない
    return db.execute("SELECT 1 FROM approvals WHERE service = ?", (service,)).fetchone() is not None


def listing(db) -> list[dict]:
    rows = db.execute("SELECT * FROM approvals ORDER BY approved_at").fetchall()
    return [{**dict(r), "destinations": json.loads(r["destinations"])} for r in rows]
