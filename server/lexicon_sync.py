#!/usr/bin/env python3
"""Cross-device personal lexicon incremental sync & Rime dictionary exporter.

Zero third-party dependencies (Python 3.9+ stdlib only).
Uses explicit UTF-8, threading.Lock, monotonic revision numbers, tombstones,
and atomic os.replace for Windows/macOS/Linux safety.
"""

from __future__ import annotations

import base64
import hashlib
import json
import re
import shutil
import sys
import threading
import time
import uuid
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Tuple

import transform_log

_CJK_RE = re.compile(r"[\u4e00-\u9fff]")
_NON_PINYIN_TOKEN_RE = re.compile(r"[^a-z\s]+")
LEARNING_TOMBSTONE_TTL = 90 * 86400

# Standard Mandarin pinyin syllables (longest-match segmentation for compact pinyin -> Rime spaced pinyin)
_MANDARIN_SYLLABLES = frozenset({
    "a", "ai", "an", "ang", "ao",
    "ba", "bai", "ban", "bang", "bao", "bei", "ben", "beng", "bi", "bian", "biao", "bie", "bin", "bing", "bo", "bu",
    "ca", "cai", "can", "cang", "cao", "ce", "cen", "ceng", "cha", "chai", "chan", "chang", "chao", "che", "chen", "cheng", "chi", "chong", "chou", "chu", "chua", "chuai", "chuan", "chuang", "chui", "chun", "chuo", "ci", "cong", "cou", "cu", "cuan", "cui", "cun", "cuo",
    "da", "dai", "dan", "dang", "dao", "de", "dei", "den", "deng", "di", "dia", "dian", "diao", "die", "ding", "diu", "dong", "dou", "du", "duan", "dui", "dun", "duo",
    "e", "ei", "en", "eng", "er",
    "fa", "fan", "fang", "fei", "fen", "feng", "fo", "fou", "fu",
    "ga", "gai", "gan", "gang", "gao", "ge", "gei", "gen", "geng", "gong", "gou", "gu", "gua", "guai", "guan", "guang", "gui", "gun", "guo",
    "ha", "hai", "han", "hang", "hao", "he", "hei", "hen", "heng", "hong", "hou", "hu", "hua", "huai", "huan", "huang", "hui", "hun", "huo",
    "ji", "jia", "jian", "jiang", "jiao", "jie", "jin", "jing", "jiong", "jiu", "ju", "juan", "jue", "jun",
    "ka", "kai", "kan", "kang", "kao", "ke", "kei", "ken", "keng", "kong", "kou", "ku", "kua", "kuai", "kuan", "kuang", "kui", "kun", "kuo",
    "la", "lai", "lan", "lang", "lao", "le", "lei", "leng", "li", "lia", "lian", "liang", "liao", "lie", "lin", "ling", "liu", "lo", "long", "lou", "lu", "luan", "lue", "lun", "luo", "lv", "lve",
    "ma", "mai", "man", "mang", "mao", "me", "mei", "men", "meng", "mi", "mian", "miao", "mie", "min", "ming", "miu", "mo", "mou", "mu",
    "na", "nai", "nan", "nang", "nao", "ne", "nei", "nen", "neng", "ni", "nian", "niang", "niao", "nie", "nin", "ning", "niu", "nong", "nou", "nu", "nuan", "nue", "nun", "nuo", "nv", "nve",
    "o", "ou",
    "pa", "pai", "pan", "pang", "pao", "pei", "pen", "peng", "pi", "pian", "piao", "pie", "pin", "ping", "po", "pou", "pu",
    "qi", "qia", "qian", "qiang", "qiao", "qie", "qin", "qing", "qiong", "qiu", "qu", "quan", "que", "qun",
    "ran", "rang", "rao", "re", "ren", "reng", "ri", "rong", "rou", "ru", "rua", "ruan", "rui", "run", "ruo",
    "sa", "sai", "san", "sang", "sao", "se", "sen", "seng", "sha", "shai", "shan", "shang", "shao", "she", "shei", "shen", "sheng", "shi", "shou", "shu", "shua", "shuai", "shuan", "shuang", "shui", "shun", "shuo", "si", "song", "sou", "su", "suan", "sui", "sun", "suo",
    "ta", "tai", "tan", "tang", "tao", "te", "tei", "teng", "ti", "tian", "tiao", "tie", "ting", "tong", "tou", "tu", "tuan", "tui", "tun", "tuo",
    "wa", "wai", "wan", "wang", "wei", "wen", "weng", "wo", "wu",
    "xi", "xia", "xian", "xiang", "xiao", "xie", "xin", "xing", "xiong", "xiu", "xu", "xuan", "xue", "xun",
    "ya", "yan", "yang", "yao", "ye", "yi", "yin", "ying", "yo", "yong", "you", "yu", "yuan", "yue", "yun",
    "za", "zai", "zan", "zang", "zao", "ze", "zei", "zen", "zeng", "zha", "zhai", "zhan", "zhang", "zhao", "zhe", "zhei", "zhen", "zheng", "zhi", "zhong", "zhou", "zhu", "zhua", "zhuai", "zhuan", "zhuang", "zhui", "zhun", "zhuo", "zi", "zong", "zou", "zu", "zuan", "zui", "zun", "zuo",
})


def compact_pinyin(raw: str) -> str:
    return "".join(ch for ch in (raw or "").lower() if "a" <= ch <= "z")


def segment_pinyin_syllables(compact: str) -> Optional[List[str]]:
    """Segment compact lowercase pinyin into Mandarin syllables via DP (fewest syllables)."""
    s = compact_pinyin(compact)
    if not s:
        return None
    n = len(s)
    # dp[i] = best list of syllables for s[:i], or None if unreachable
    dp: List[Optional[List[str]]] = [None] * (n + 1)
    dp[0] = []
    for i in range(n):
        prev = dp[i]
        if prev is None:
            continue
        for length in range(1, min(6, n - i) + 1):
            piece = s[i : i + length]
            if piece in _MANDARIN_SYLLABLES:
                cand = prev + [piece]
                existing = dp[i + length]
                if existing is None or len(cand) < len(existing):
                    dp[i + length] = cand
    return dp[n]


def learned_pinyin(term: str, code: str) -> str:
    """Only infer readings from one complete Mandarin syllable per Han character."""
    if not re.fullmatch(r"[一-鿿]{1,16}", term) or not re.fullmatch(r"[a-z]+", code):
        return ""
    parts = segment_pinyin_syllables(code)
    if not parts or len(parts) > len(term):
        return ""
    if len(parts) == len(term):
        return " ".join(parts)
    # xian → xi an. Never pad a short reading with single vowels (ni hao → ni ha o).
    paths = {0: []}
    for _ in term:
        following = {}
        for start, prefix in paths.items():
            for end in range(start + 2, min(start + 6, len(code)) + 1):
                syllable = code[start:end]
                if syllable in _MANDARIN_SYLLABLES:
                    following[end] = prefix + [syllable]
        paths = following
    return " ".join(paths.get(len(code), []))


def format_rime_pinyin(raw_pinyin: str, term: str = "") -> str:
    """Normalize pinyin to Rime dictionary code format (space-separated syllables for CJK)."""
    cleaned = _NON_PINYIN_TOKEN_RE.sub(" ", (raw_pinyin or "").lower()).strip()
    tokens = [t for t in cleaned.split() if t]
    if not tokens:
        # Pure ASCII / mixed term fallback: use lowercase ASCII letters as code
        fallback = compact_pinyin(term)
        return fallback
    if len(tokens) > 1:
        return " ".join(tokens)
    single = tokens[0]
    if _CJK_RE.search(term or ""):
        segmented = segment_pinyin_syllables(single)
        if segmented:
            return " ".join(segmented)
    return single


def _sanitize_rime_cell(value: str) -> str:
    return re.sub(r"[\t\r\n]+", " ", value).strip()


class LexiconSyncStore:
    """Thread-safe cross-device personal lexicon store with monotonic revision & tombstones."""

    def __init__(self, data_dir: Path) -> None:
        self._data_dir = Path(data_dir)
        self._lock = threading.Lock()
        self._version: int = 0
        self._entries: Dict[str, Dict[str, Any]] = {}
        self._load_locked()

    @property
    def lexicon_path(self) -> Path:
        return self._data_dir / "lexicon_sync.json"

    def revision(self) -> int:
        with self._lock:
            return self._version

    def update_data_dir(self, data_dir: Path) -> None:
        with self._lock:
            new_dir = Path(data_dir)
            if new_dir != self._data_dir:
                self._data_dir = new_dir
                self._load_locked()

    def _load_locked(self) -> None:
        path = self.lexicon_path
        if not path.exists():
            self._version = 0
            self._entries = {}
            return
        try:
            with path.open("r", encoding="utf-8") as f:
                loaded = json.load(f)
            if not isinstance(loaded, dict) or not isinstance(loaded.get("entries", {}), dict):
                raise ValueError("Invalid lexicon_sync.json structure")
            self._version = max(0, int(loaded.get("version", 0)))
            self._entries = {
                str(k): dict(v)
                for k, v in loaded.get("entries", {}).items()
                if isinstance(v, dict)
            }
        except Exception as e:
            sys.stderr.write(f"[TypeFlowHost] Warning: corrupted lexicon_sync.json, backing up to .bak: {e}\n")
            try:
                bak = path.with_suffix(path.suffix + ".bak")
                shutil.copyfile(path, bak)
            except OSError:
                pass
            self._version = 0
            self._entries = {}

    def _save_locked(self) -> None:
        try:
            payload = {
                "version": self._version,
                "entries": self._entries,
            }
            content = json.dumps(payload, ensure_ascii=False, indent=2) + "\n"
            transform_log.atomic_write_text(self.lexicon_path, content)
        except OSError as e:
            sys.stderr.write(f"[TypeFlowHost] Warning: failed to save lexicon_sync.json: {e}\n")

    def _find_by_term_locked(self, term: str) -> Optional[Dict[str, Any]]:
        for entry in self._entries.values():
            if entry.get("term") == term:
                return entry
        return None

    def _upsert_locked(
        self,
        term: str,
        pinyin: str = "",
        weight: int = 100,
        source: str = "client_sync",
        note: str = "",
        device_id: str = "host",
        updated_at: Optional[int] = None,
        additive_weight: bool = False,
    ) -> Optional[Dict[str, Any]]:
        term_clean = _sanitize_rime_cell(term or "")
        if not term_clean:
            raise ValueError("term 不能为空")

        now_ts = int(updated_at) if updated_at is not None else int(time.time())
        rime_py = format_rime_pinyin(pinyin, term=term_clean)
        comp_py = compact_pinyin(rime_py)
        weight_val = max(1, min(100000, int(weight)))
        source_clean = str(source or "client_sync").strip() or "client_sync"
        note_clean = _sanitize_rime_cell(note or "")
        dev_clean = str(device_id or "host").strip() or "host"

        existing = self._find_by_term_locked(term_clean)
        if existing is not None:
            if (source_clean in ("commit_learned", "trim_learned") and not existing.get("deleted")
                    and existing.get("source") not in ("commit_learned", "trim_learned")):
                return None  # Automatic learning must not replace a manual or pinned reading.
            existing_ts = int(existing.get("updated_at", 0))
            if int(existing.get("learning_blocked_until", 0)) > time.time():
                # A local pin or asynchronous pinyin completion may arrive while
                # hidden. Retain it without publishing a live sync entry.
                if source_clean == "pinned" and dev_clean == "host-memory":
                    existing.update(source="pinned", note=note_clean, learning_restore_pin=True,
                                    pinyin=rime_py, compact_pinyin=comp_py, weight=weight_val)
                    self._save_locked()
                return None
            # Tombstone guard: ignore stale offline upsert older than a recorded delete
            if existing.get("deleted") and updated_at is not None and now_ts < existing_ts:
                return None

            self._version += 1
            if (existing.pop("learning_blocked_until", None) is not None
                    and not existing.pop("learning_restore_pin", False)):
                existing["weight"] = 0
                existing["source"] = source_clean
                existing["note"] = ""
            existing["deleted"] = False
            if rime_py:
                existing["pinyin"] = rime_py
                existing["compact_pinyin"] = comp_py
            if additive_weight:
                existing["weight"] = min(100000, int(existing.get("weight", 0)) + weight_val)
            else:
                existing["weight"] = max(int(existing.get("weight", 0)), weight_val)
            # Preserve pinned precedence over ai_learned/client_sync unless explicitly changed
            if existing.get("source") != "pinned" or source_clean == "pinned":
                existing["source"] = source_clean
            if note_clean:
                existing["note"] = note_clean
            existing["device_id"] = dev_clean
            existing["updated_at"] = max(now_ts, existing_ts)
            existing["version"] = self._version
            return dict(existing)

        self._version += 1
        entry_id = f"lex_{uuid.uuid4().hex[:8]}"
        entry = {
            "id": entry_id,
            "term": term_clean,
            "pinyin": rime_py,
            "compact_pinyin": comp_py,
            "weight": weight_val,
            "source": source_clean,
            "note": note_clean,
            "device_id": dev_clean,
            "version": self._version,
            "updated_at": now_ts,
            "deleted": False,
        }
        self._entries[entry_id] = entry
        return dict(entry)

    def upsert_entry(
        self,
        term: str,
        pinyin: str = "",
        weight: int = 100,
        source: str = "client_sync",
        note: str = "",
        device_id: str = "host",
        updated_at: Optional[int] = None,
        additive_weight: bool = False,
    ) -> Optional[Dict[str, Any]]:
        with self._lock:
            result = self._upsert_locked(
                term=term,
                pinyin=pinyin,
                weight=weight,
                source=source,
                note=note,
                device_id=device_id,
                updated_at=updated_at,
                additive_weight=additive_weight,
            )
            if result is not None:
                self._save_locked()
            return result

    def _delete_locked(
        self,
        identifier: str,
        device_id: str = "host",
        updated_at: Optional[int] = None,
    ) -> Optional[Dict[str, Any]]:
        target = (identifier or "").strip()
        if not target:
            return None
        entry = self._entries.get(target)
        if entry is None:
            entry = self._find_by_term_locked(target)
        if entry is None:
            return None
        if entry.get("deleted"):
            if not entry.get("learning_blocked_until") or entry.get("source") != "pinned":
                return dict(entry)
            entry["learning_restore_pin"] = False

        now_ts = int(updated_at) if updated_at is not None else int(time.time())
        self._version += 1
        entry["deleted"] = True
        entry["device_id"] = str(device_id or "host").strip() or "host"
        entry["updated_at"] = max(now_ts, int(entry.get("updated_at", 0)))
        entry["version"] = self._version
        return dict(entry)

    def delete_entry(
        self,
        identifier: str,
        device_id: str = "host",
        updated_at: Optional[int] = None,
    ) -> Optional[Dict[str, Any]]:
        with self._lock:
            deleted = self._delete_locked(identifier, device_id=device_id, updated_at=updated_at)
            if deleted is not None:
                self._save_locked()
            return deleted

    def block_learning_term(self, term: str, code: str, device_id: str, deleted_at: int) -> None:
        with self._lock:
            entry = self._find_by_term_locked(term)
            if code and (entry is None or entry.get("compact_pinyin") != code):
                return
            if entry is None:
                entry = self._upsert_locked(term, device_id=device_id, updated_at=deleted_at)
                if entry is None:
                    return
                entry = self._entries[entry["id"]]
            expires = deleted_at + LEARNING_TOMBSTONE_TTL
            if int(entry.get("learning_blocked_until", 0)) >= expires:
                return
            if entry.get("source") == "pinned" and not entry.get("learning_blocked_until"):
                entry["learning_restore_pin"] = not entry.get("deleted")
            self._version += 1
            entry.update(
                deleted=True, device_id=device_id, version=self._version,
                updated_at=max(deleted_at, int(entry.get("updated_at", 0))),
                learning_blocked_until=expires,
            )
            self._save_locked()

    def reconcile_learning_block(self, term: str, remaining: Dict[str, int]) -> None:
        """Keep any overlapping whole-term or code block, otherwise release the sync guard."""
        with self._lock:
            entry = self._find_by_term_locked(term)
            if not entry or "learning_blocked_until" not in entry:
                return
            expires = max(remaining.get("", 0), remaining.get(entry["compact_pinyin"], 0))
            if expires:
                entry["learning_blocked_until"] = expires
            else:
                entry.pop("learning_blocked_until")
                # Older snapshots predate learning_restore_pin.
                if entry.pop("learning_restore_pin", entry.get("source") == "pinned"):
                    entry["deleted"] = False
                else:
                    # Keep the sync deletion, but let a fresh upsert start at its own weight.
                    entry["weight"] = 0
                    entry["note"] = ""
                    entry["source"] = "client_sync"
            self._version += 1
            entry.update(version=self._version, updated_at=int(time.time()))
            self._save_locked()

    def reset_learning_term(self, term: str, code: str = "", device_id: str = "learning-reset") -> bool:
        """Remove an auto-learned or pinned lexicon entry without adding a block guard."""
        term_clean = _sanitize_rime_cell(term or "")
        if not term_clean:
            return False
        comp = compact_pinyin(code) if code else ""
        with self._lock:
            entry = self._find_by_term_locked(term_clean)
            if entry is None or entry.get("deleted"):
                return False
            if comp and entry.get("compact_pinyin") != comp:
                return False
            if entry.get("source") not in ("commit_learned", "trim_learned", "ai_learned", "pinned"):
                return False
            entry.pop("learning_blocked_until", None)
            entry.pop("learning_restore_pin", None)
            self._version += 1
            entry.update(
                deleted=True,
                weight=0,
                note="",
                source="client_sync",
                device_id=str(device_id or "learning-reset").strip() or "learning-reset",
                version=self._version,
                updated_at=int(time.time()),
            )
            self._save_locked()
            return True

    def list_entries(self, include_deleted: bool = False) -> Dict[str, Any]:
        with self._lock:
            items = [
                dict(e)
                for e in self._entries.values()
                if include_deleted or not e.get("deleted")
            ]
            items.sort(key=lambda e: (-int(e.get("weight", 0)), str(e.get("term", ""))))
            return {
                "version": self._version,
                "entries": items,
                "count": len(items),
            }

    def pull(self, since: int = 0) -> Dict[str, Any]:
        since_rev = max(0, int(since))
        with self._lock:
            full_sync = since_rev == 0
            entries: List[Dict[str, Any]] = []
            deleted_ids: List[str] = []
            deleted_terms: List[str] = []

            for e in self._entries.values():
                ver = int(e.get("version", 0))
                if full_sync:
                    if not e.get("deleted"):
                        entries.append(dict(e))
                else:
                    if ver <= since_rev:
                        continue
                    if e.get("deleted"):
                        deleted_ids.append(str(e.get("id", "")))
                        if e.get("term"):
                            deleted_terms.append(str(e["term"]))
                    else:
                        entries.append(dict(e))

            entries.sort(key=lambda e: (int(e.get("version", 0)), str(e.get("term", ""))))
            return {
                "version": self._version,
                "since": since_rev,
                "full_sync": full_sync,
                "entries": entries,
                "deleted_ids": deleted_ids,
                "deleted_terms": deleted_terms,
            }

    def push(
        self,
        device_id: str,
        base_version: int = 0,
        upserts: Optional[List[Dict[str, Any]]] = None,
        deletes: Optional[List[str]] = None,
    ) -> Dict[str, Any]:
        dev = str(device_id or "").strip() or "unknown"
        base_rev = max(0, int(base_version))
        upsert_list = upserts if isinstance(upserts, list) else []
        delete_list = deletes if isinstance(deletes, list) else []

        with self._lock:
            # Snapshot remote changes from other devices since client's base_version before applying push
            remote_entries: List[Dict[str, Any]] = []
            remote_deleted_ids: List[str] = []
            remote_deleted_terms: List[str] = []
            if base_rev > 0:
                for e in self._entries.values():
                    if int(e.get("version", 0)) > base_rev and e.get("device_id") != dev:
                        if e.get("deleted"):
                            remote_deleted_ids.append(str(e.get("id", "")))
                            if e.get("term"):
                                remote_deleted_terms.append(str(e["term"]))
                        else:
                            remote_entries.append(dict(e))

            applied_upserts = 0
            applied_deletes = 0
            mutated = False

            for item in upsert_list:
                if not isinstance(item, dict):
                    continue
                term = str(item.get("term", "") or "").strip()
                if not term:
                    continue
                res = self._upsert_locked(
                    term=term,
                    pinyin=str(item.get("pinyin", "") or ""),
                    weight=int(item.get("weight", 100) or 100),
                    source=str(item.get("source", "client_sync") or "client_sync"),
                    note=str(item.get("note", "") or ""),
                    device_id=dev,
                    updated_at=int(item["updated_at"]) if item.get("updated_at") is not None else None,
                    additive_weight=bool(item.get("additive_weight", False)),
                )
                if res is not None:
                    applied_upserts += 1
                    mutated = True

            for del_id in delete_list:
                res = self._delete_locked(str(del_id or ""), device_id=dev)
                if res is not None:
                    applied_deletes += 1
                    mutated = True

            if mutated:
                self._save_locked()

            return {
                "ok": True,
                "version": self._version,
                "applied_upserts": applied_upserts,
                "applied_deletes": applied_deletes,
                "changes_since_base": {
                    "entries": remote_entries,
                    "deleted_ids": remote_deleted_ids,
                    "deleted_terms": remote_deleted_terms,
                },
            }

    def export_rime_dict(self) -> Tuple[int, str]:
        """Export all active synced entries as a valid Rime `typeflow_user.dict.yaml`."""
        with self._lock:
            ver = self._version
            active = [dict(e) for e in self._entries.values() if not e.get("deleted")]

        active.sort(key=lambda e: (-int(e.get("weight", 0)), str(e.get("term", ""))))
        lines = [
            "# Rime dictionary",
            "# encoding: utf-8",
            "# Auto-exported by TypeFlow Host Server (/v1/lexicon/sync?format=rime)",
            "---",
            "name: typeflow_user",
            f'version: "{ver}"',
            "sort: by_weight",
            "use_preset_vocabulary: false",
            "...",
        ]
        for entry in active:
            term = _sanitize_rime_cell(str(entry.get("term", "")))
            code = _sanitize_rime_cell(str(entry.get("pinyin", "")))
            if entry.get("source") in ("commit_learned", "trim_learned"):
                # Old clients may already have promoted a short code to a dictionary reading.
                code = learned_pinyin(term, compact_pinyin(code))
            weight = max(1, int(entry.get("weight", 100)))
            if not term or not code:
                continue
            lines.append(f"{term}\t{code}\t{weight}")
        return ver, "\n".join(lines) + "\n"


CLIPBOARD_TTL_SECONDS = 24 * 3600
CLIPBOARD_MAX_ITEMS = 20
CLIPBOARD_MAX_CIPHERTEXT_B64 = 32768
_CLIPBOARD_HASH_RE = re.compile(r"^[0-9a-fA-F]{16,128}$")


class ClipboardSyncStore:
    """End-to-end encrypted (enc_v=1, AES-256-GCM) cross-device clipboard ring buffer.

    The server stores only opaque client-encrypted ciphertext and keyed HMAC dedup hashes;
    no plaintext or preview is ever inspected, redacted, logged, or persisted on disk.
    """

    def __init__(
        self,
        data_dir: Path,
        config_getter: Optional[Callable[[], Dict[str, Any]]] = None,
    ) -> None:
        self._lock = threading.RLock()
        self._data_dir = Path(data_dir)
        self._file_path = self._data_dir / "clipboard_sync.json"
        self._config_getter = config_getter
        self._version = 0
        self._items: List[Dict[str, Any]] = []
        self._load()

    def update_data_dir(self, data_dir: Path) -> None:
        with self._lock:
            target = Path(data_dir)
            if target != self._data_dir:
                self._data_dir = target
                self._file_path = self._data_dir / "clipboard_sync.json"
                self._load()

    def _load(self) -> None:
        with self._lock:
            if not self._file_path.exists():
                self._version = 0
                self._items = []
                return
            try:
                raw = json.loads(self._file_path.read_text(encoding="utf-8"))
                if isinstance(raw, dict):
                    self._version = max(0, int(raw.get("version", 0)))
                    items = raw.get("items", [])
                    self._items = [
                        dict(x) for x in items
                        if isinstance(x, dict)
                        and x.get("id")
                        and int(x.get("enc_v", 0)) == 1
                        and isinstance(x.get("ciphertext"), str)
                        and x.get("ciphertext")
                    ]
                else:
                    self._version = 0
                    self._items = []
            except Exception:
                self._version = 0
                self._items = []

    def _save_locked(self) -> None:
        payload = {"version": self._version, "items": self._items}
        transform_log.atomic_write_text(self._file_path, json.dumps(payload, ensure_ascii=False, indent=2))

    def _prune_expired_locked(self, now: float) -> bool:
        before = len(self._items)
        self._items = [it for it in self._items if float(it.get("expires_at", 0)) > now]
        return len(self._items) != before

    def list_items(self, since: int = 0, limit: int = CLIPBOARD_MAX_ITEMS) -> Dict[str, Any]:
        now = time.time()
        cap = max(1, min(CLIPBOARD_MAX_ITEMS, int(limit or CLIPBOARD_MAX_ITEMS)))
        since_rev = max(0, int(since or 0))
        with self._lock:
            if self._prune_expired_locked(now):
                self._version += 1
                self._save_locked()
            if since_rev > 0 and since_rev == self._version:
                return {
                    "ok": True,
                    "not_modified": True,
                    "version": self._version,
                    "items": [],
                }
            return {
                "ok": True,
                "not_modified": False,
                "version": self._version,
                "items": [dict(x) for x in self._items[:cap]],
            }

    def push_encrypted(
        self,
        enc_v: Any,
        ciphertext: Any,
        item_hash: Any = "",
        device_id: str = "",
        device_name: str = "",
    ) -> Dict[str, Any]:
        try:
            ver_num = int(enc_v)
        except (TypeError, ValueError):
            raise ValueError("剪贴板必须使用端到端加密（enc_v=1）")
        if ver_num != 1:
            raise ValueError("不支持的剪贴板加密版本，仅支持 enc_v=1")
        if not isinstance(ciphertext, str) or not ciphertext.strip():
            raise ValueError("缺少加密密文 ciphertext")
        b64 = ciphertext.strip()
        if len(b64) > CLIPBOARD_MAX_CIPHERTEXT_B64:
            raise ValueError("剪贴板密文过大")
        try:
            raw_bytes = base64.b64decode(b64, validate=True)
        except Exception:
            raise ValueError("剪贴板密文不是有效的 Base64")
        # AES-256-GCM combined payload requires at least 12-byte nonce + 16-byte auth tag
        if len(raw_bytes) < 28:
            raise ValueError("剪贴板密文长度不合法")

        digest = str(item_hash or "").strip().lower()
        if digest:
            if not _CLIPBOARD_HASH_RE.fullmatch(digest):
                raise ValueError("剪贴板去重摘要格式无效")
        else:
            digest = hashlib.sha256(raw_bytes).hexdigest()

        now = time.time()
        with self._lock:
            if self._prune_expired_locked(now):
                self._version += 1
                self._save_locked()

            dev_id = str(device_id or "").strip()[:80] or "unknown"
            dev_name = str(device_name or "").strip()[:60] or dev_id
            now_int = int(now)
            expires = now_int + CLIPBOARD_TTL_SECONDS

            existing_id: Optional[str] = None
            remaining: List[Dict[str, Any]] = []
            for it in self._items:
                if it.get("hash") == digest:
                    existing_id = str(it.get("id", ""))
                else:
                    remaining.append(it)

            item = {
                "id": existing_id or f"cb_{uuid.uuid4().hex[:12]}",
                "enc_v": 1,
                "ciphertext": b64,
                "hash": digest,
                "device_id": dev_id,
                "device_name": dev_name,
                "ts": now_int,
                "expires_at": expires,
            }
            self._items = [item] + remaining[: CLIPBOARD_MAX_ITEMS - 1]
            self._version += 1
            self._save_locked()
            return {
                "ok": True,
                "version": self._version,
                "item": dict(item),
            }

    def delete_item(self, item_id: str) -> Optional[Dict[str, Any]]:
        target = str(item_id or "").strip()
        if not target:
            return None
        with self._lock:
            before = len(self._items)
            self._items = [it for it in self._items if str(it.get("id", "")) != target]
            if len(self._items) == before:
                return None
            self._version += 1
            self._save_locked()
            return {"ok": True, "version": self._version, "deleted_id": target}

    def clear_all(self) -> Dict[str, Any]:
        with self._lock:
            cleared = len(self._items)
            self._items = []
            self._version += 1
            self._save_locked()
            return {"ok": True, "version": self._version, "cleared": cleared}
