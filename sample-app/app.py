#!/usr/bin/env python3
"""sample-app — the "before" shape this cookbook improves on.

A tiny app whose entire state is a local SQLite DB plus an uploads/ directory.
This is the classic "my only backup is on the production box" starting point:
if this host dies, the data dies with it. The cookbook's tracks back this exact
shape up to S3 durably. See ../README.md.

Usage:
    python3 app.py init                 # create the DB + seed a row
    python3 app.py add "a note"         # insert a note
    python3 app.py add-upload NAME TEXT # write a file into uploads/
    python3 app.py stats                # print row count + uploads count
"""
from __future__ import annotations

import sqlite3
import sys
from pathlib import Path

APP_DIR = Path(__file__).resolve().parent
DB_PATH = APP_DIR / "app.db"
UPLOADS_DIR = APP_DIR / "uploads"


def _connect() -> sqlite3.Connection:
    conn = sqlite3.connect(DB_PATH)
    conn.execute(
        "CREATE TABLE IF NOT EXISTS notes ("
        "  id INTEGER PRIMARY KEY AUTOINCREMENT,"
        "  body TEXT NOT NULL,"
        "  created_at TEXT NOT NULL DEFAULT (datetime('now'))"
        ")"
    )
    return conn


def cmd_init() -> None:
    UPLOADS_DIR.mkdir(exist_ok=True)
    conn = _connect()
    with conn:
        conn.execute("INSERT INTO notes (body) VALUES (?)", ("seed note",))
    conn.close()
    print(f"initialized {DB_PATH.name} and {UPLOADS_DIR.name}/")


def cmd_add(body: str) -> None:
    conn = _connect()
    with conn:
        conn.execute("INSERT INTO notes (body) VALUES (?)", (body,))
    conn.close()
    print(f"added note: {body!r}")


def cmd_add_upload(name: str, text: str) -> None:
    UPLOADS_DIR.mkdir(exist_ok=True)
    # Plain file names only: no directories, no "..", nothing outside uploads/.
    if not name or name in (".", "..") or Path(name).name != name:
        sys.exit(f"invalid upload name {name!r}: use a plain file name")
    dest = UPLOADS_DIR / name
    dest.write_text(text, encoding="utf-8")
    print(f"wrote uploads/{name}")


def cmd_stats() -> None:
    conn = _connect()
    (count,) = conn.execute("SELECT COUNT(*) FROM notes").fetchone()
    conn.close()
    uploads = len(list(UPLOADS_DIR.glob("*"))) if UPLOADS_DIR.exists() else 0
    print(f"notes={count} uploads={uploads}")


def main(argv: list[str]) -> int:
    if not argv:
        print(__doc__)
        return 2
    cmd, *rest = argv
    if cmd == "init":
        cmd_init()
    elif cmd == "add" and len(rest) == 1:
        cmd_add(rest[0])
    elif cmd == "add-upload" and len(rest) == 2:
        cmd_add_upload(rest[0], rest[1])
    elif cmd == "stats":
        cmd_stats()
    else:
        print(__doc__)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
