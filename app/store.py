"""保存先（SQLite）。構成・環境・承認・記録の4つの表を持つ。"""
import json
import sqlite3
from contextlib import contextmanager
from datetime import datetime, timezone

PATH = "/data/broker.db"
SCHEMA = """
CREATE TABLE IF NOT EXISTS configs (
    name    TEXT PRIMARY KEY,
    content TEXT NOT NULL,
    digest  TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS environments (
    name       TEXT PRIMARY KEY,
    config     TEXT NOT NULL,
    digest     TEXT NOT NULL,
    content    TEXT NOT NULL,
    started_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS approvals (
    service      TEXT PRIMARY KEY,
    destinations TEXT NOT NULL,
    approved_at  TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS log (
    id     INTEGER PRIMARY KEY AUTOINCREMENT,
    at     TEXT NOT NULL,
    record TEXT NOT NULL
);
"""


def now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="milliseconds")


@contextmanager
def connect():
    """1つの取引として扱う。途中で例外が出たら、書き込みはすべて取り消す。"""
    db = sqlite3.connect(PATH, timeout=10, isolation_level=None)
    db.row_factory = sqlite3.Row
    try:
        db.execute("BEGIN IMMEDIATE")
        yield db
        db.execute("COMMIT")
    except BaseException:
        if db.in_transaction:
            db.execute("ROLLBACK")
        raise
    finally:
        db.close()


def init() -> None:
    db = sqlite3.connect(PATH, timeout=10)
    try:
        db.executescript(SCHEMA)
    finally:
        db.close()


def get_config(db, name: str) -> dict | None:
    row = db.execute("SELECT name, content, digest FROM configs WHERE name = ?", (name,)).fetchone()
    return {"name": row["name"], "digest": row["digest"], **json.loads(row["content"])} if row else None


def get_environment(db, name: str) -> dict | None:
    row = db.execute("SELECT name, config, digest, content, started_at FROM environments WHERE name = ?", (name,)).fetchone()
    if row is None:
        return None
    return {"name": row["name"], "config": row["config"], "digest": row["digest"], "started_at": row["started_at"], **json.loads(row["content"])}


def write_log(db, **record) -> None:
    db.execute("INSERT INTO log (at, record) VALUES (?, ?)", (now(), json.dumps(record, ensure_ascii=False)))


def read_log(db, after_id: int, limit: int) -> list[dict]:
    rows = db.execute("SELECT id, at, record FROM log WHERE id > ? ORDER BY id LIMIT ?", (after_id, limit)).fetchall()
    return [{"id": r["id"], "at": r["at"], **json.loads(r["record"])} for r in rows]
