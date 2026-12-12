#!/usr/bin/env python3
"""Offline learning backup and recovery. Never writes to the live data directory."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sqlite3
from contextlib import closing
from pathlib import Path
from typing import Any

FORMAT = "typeflow.learning.v1"
RECEIPTS = "learning_receipts.sqlite3"
STATE, LEXICON, MEMORY = "learning_state.json", "lexicon_sync.json", "user_memory.json"
SCHEMA = {
    STATE: {"unigrams": dict, "bigrams": dict, "typos": dict, "typo_patterns": dict,
            "blocked": dict, "tombstones": list},
    LEXICON: {"entries": dict},
    MEMORY: {"pinned": list, "learned": list},
}


def canonical(data: Any) -> bytes:
    return json.dumps(data, ensure_ascii=False, sort_keys=True, allow_nan=False,
                      separators=(",", ":")).encode("utf-8")


def check(files: dict) -> None:
    if not isinstance(files, dict) or not files or not set(files).issubset(set(SCHEMA) | {RECEIPTS}):
        raise ValueError("备份为空或含未允许的文件")
    for name, obj in files.items():
        if name == RECEIPTS:
            if not isinstance(obj, list) or not all(isinstance(key, str) and re.fullmatch(
                    r"e:[0-9a-f]{32}|f:[0-9a-f]{64}", key) for key in obj):
                raise ValueError("学习去重索引无效")
            continue
        if not isinstance(obj, dict) or not set(obj).intersection(SCHEMA[name]):
            raise ValueError(f"{name} 结构无效")
        if name != MEMORY and (type(obj.get("version")) is not int or obj["version"] < 0):
            raise ValueError(f"{name} 缺少版本号")
        for key, shape in SCHEMA[name].items():
            if key in obj and not isinstance(obj[key], shape):
                raise ValueError(f"{name} 字段 {key} 无效")
            if key in obj:
                rows = obj[key].values() if shape is dict else obj[key]
                if not all(isinstance(row, dict) for row in rows):
                    raise ValueError(f"{name} 字段 {key} 含无效记录")


def read_directory(directory: Path) -> dict:
    if not directory.is_dir():
        raise ValueError("请指定现有主机数据目录")
    files = {}
    index = directory / RECEIPTS
    if index.is_symlink():
        raise ValueError("不读取符号链接形式的去重索引")
    if index.exists():
        with closing(sqlite3.connect(index.resolve().as_uri() + "?mode=ro", uri=True)) as db:
            files[RECEIPTS] = [row[0] for row in db.execute("SELECT id FROM receipts ORDER BY id")]
    for name in SCHEMA:
        path = directory / name
        if path.is_symlink():
            raise ValueError(f"不读取符号链接 {name}")
        if path.exists():
            files[name] = json.loads(path.read_text(encoding="utf-8"))
    if files:
        check(files)
    return files


def write_new(path: Path, data: bytes) -> None:
    with open(path, "xb", opener=lambda p, flags: os.open(p, flags, 0o600)) as out:
        out.write(data)


def backup(directory: Path, archive: Path) -> None:
    files = read_directory(directory)
    check(files)
    digest = hashlib.sha256(canonical(files)).hexdigest()
    write_new(archive, canonical({"format": FORMAT, "files": files, "sha256": digest}) + b"\n")


def read_backup(archive: Path) -> dict:
    data = json.loads(archive.read_text(encoding="utf-8"))
    if not isinstance(data, dict) or data.get("format") != FORMAT:
        raise ValueError("备份格式不正确")
    files = data.get("files")
    check(files)
    if hashlib.sha256(canonical(files)).hexdigest() != data.get("sha256"):
        raise ValueError("备份内容校验失败")
    return files


def prepare(current: Path, destination: Path, archive: Path | None) -> None:
    # Reset and restore both produce a fresh offline directory, leaving the original untouched.
    previous = read_directory(current)
    files = read_backup(archive) if archive else {}
    for name in (STATE, LEXICON):
        obj = files.setdefault(name, {key: shape() for key, shape in SCHEMA[name].items()})
        obj["version"] = max(previous.get(name, {}).get("version", 0), obj.get("version", 0)) + 1
    for entry in files[LEXICON]["entries"].values():
        entry["version"] = files[LEXICON]["version"]
    files.setdefault(MEMORY, {"pinned": [], "learned": []})
    check(files)
    destination.mkdir(mode=0o700, exist_ok=False)
    for name in SCHEMA:
        write_new(destination / name, canonical(files[name]) + b"\n")
    if files.get(RECEIPTS):
        index = destination / RECEIPTS
        write_new(index, b"")
        with closing(sqlite3.connect(index)) as db, db:
            db.execute("CREATE TABLE receipts (id TEXT PRIMARY KEY) WITHOUT ROWID")
            db.executemany("INSERT INTO receipts VALUES (?)", ((key,) for key in files[RECEIPTS]))


def main() -> None:
    parser = argparse.ArgumentParser(description="停服后使用。学习备份为明文，请保存在受保护的目录。")
    subs = parser.add_subparsers(dest="command", required=True)
    for command in ("backup", "verify", "restore", "reset"):
        action = subs.add_parser(command)
        if command != "verify":
            action.add_argument("--data", type=Path, required=True, help="当前主机数据目录")
        if command != "reset":
            action.add_argument("--archive", type=Path, required=True, help="备份文件")
        if command in ("restore", "reset"):
            action.add_argument("--output", type=Path, required=True, help="新的数据目录，不覆盖现有路径")
    args = parser.parse_args()
    try:
        if args.command == "backup":
            backup(args.data, args.archive)
        elif args.command == "verify":
            read_backup(args.archive)
        else:
            prepare(args.data, args.output, getattr(args, "archive", None))
    except (OSError, ValueError, sqlite3.Error) as exc:
        parser.error(str(exc))
    print("完成。未修改当前主机数据。")


if __name__ == "__main__":
    main()
