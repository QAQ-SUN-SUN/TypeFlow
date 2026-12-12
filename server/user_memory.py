#!/usr/bin/env python3
"""Host-local personal vocabulary memory (pinned + word-level diff learned).

Zero third-party dependencies (Python 3.9+ stdlib only).
Uses explicit UTF-8, threading.Lock, and atomic os.replace for Windows/macOS/Linux safety.
"""

from __future__ import annotations

import difflib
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

_ASCII_LETTERS_RE = re.compile(r"[a-z]+")
_CJK_RE = re.compile(r"[\u4e00-\u9fff]")
_SYLLABLE_INIT_RE = re.compile(r"(?:zh|ch|sh|[bpmfdtnlgkhjqxzcsryw])?[aeiouüv]+(?:ng|n)?")


def normalize_pinyin(raw: str) -> str:
    return "".join(ch for ch in (raw or "").lower() if "a" <= ch <= "z")


def extract_initials(pinyin: str) -> str:
    """Extract approximate pinyin initials (声母简拼) for fast abbreviation matching."""
    norm = normalize_pinyin(pinyin)
    if not norm:
        return ""
    syllables = _SYLLABLE_INIT_RE.findall(norm)
    if len(syllables) < 2:
        return ""
    return "".join(s[0] for s in syllables if s)


def _is_cjk_char(ch: str) -> bool:
    return bool(_CJK_RE.match(ch))


def extract_word_diffs(
    rejected: str,
    accepted: str,
    original_input: str = "",
) -> List[Tuple[str, str, str]]:
    """Extract local 2-8 char word-level diffs between rejected and accepted candidates.

    Returns a list of (wrong_term, accepted_term, coarse_pinyin) tuples.
    Never returns whole long sentences.
    """
    rej = (rejected or "").strip()
    acc = (accepted or "").strip()
    if not rej or not acc or rej == acc:
        return []

    matcher = difflib.SequenceMatcher(None, rej, acc)
    # Anti-poisoning: if a long sentence was mostly rewritten (low similarity), skip learning
    if len(acc) > 8 and matcher.ratio() < 0.45:
        return []
    py_norm = normalize_pinyin(original_input)
    acc_len = len(acc)
    results: List[Tuple[str, str, str]] = []
    seen = set()

    for tag, i1, i2, j1, j2 in matcher.get_opcodes():
        if tag != "replace":
            continue

        # Expand single-char CJK homophone diffs by 1 char on each side when available
        # (e.g. "今天哈吉米又在摸鱼" vs "今天哈基米又在摸鱼" -> "哈吉米" vs "哈基米")
        ri1, ri2, aj1, aj2 = i1, i2, j1, j2
        if (aj2 - aj1) == 1 and (ri2 - ri1) == 1:
            if aj1 > 0 and ri1 > 0 and _is_cjk_char(acc[aj1 - 1]) and _is_cjk_char(rej[ri1 - 1]):
                aj1 -= 1
                ri1 -= 1
            if aj2 < len(acc) and ri2 < len(rej) and _is_cjk_char(acc[aj2]) and _is_cjk_char(rej[ri2]):
                aj2 += 1
                ri2 += 1

        wrong_seg = rej[ri1:ri2].strip()
        acc_seg = acc[aj1:aj2].strip()

        if not acc_seg or not wrong_seg or acc_seg == wrong_seg:
            continue
        # Enforce 2-8 char local span; never store whole long sentences
        if not (2 <= len(acc_seg) <= 8) or len(wrong_seg) > 10:
            continue
        if acc_len > 8 and len(acc_seg) == acc_len:
            continue

        coarse_py = ""
        if py_norm and acc_len > 0:
            if acc_len <= 8 and aj1 == 0 and aj2 == acc_len:
                coarse_py = py_norm
            else:
                start_idx = max(0, int((aj1 / acc_len) * len(py_norm)) - 1)
                end_idx = min(len(py_norm), int((aj2 / acc_len) * len(py_norm)) + 1)
                if end_idx - start_idx >= 2:
                    coarse_py = py_norm[start_idx:end_idx]

        key = (wrong_seg, acc_seg)
        if key not in seen:
            seen.add(key)
            results.append((wrong_seg, acc_seg, coarse_py))

    return results


class UserMemoryStore:
    """Thread-safe host-local store for pinned and learned personal vocabulary."""

    def __init__(
        self,
        data_dir: Path,
        config_getter: Callable[[], Dict[str, Any]],
        pinyin_completer: Optional[Callable[[str], str]] = None,
        on_auto_sync: Optional[Callable[[Dict[str, Any]], None]] = None,
        on_pinned_sync: Optional[Callable[[Dict[str, Any]], None]] = None,
        blocked_terms: Optional[Callable[[], set[str]]] = None,
    ) -> None:
        self._data_dir = Path(data_dir)
        self._config_getter = config_getter
        self._pinyin_completer = pinyin_completer
        self._on_auto_sync = on_auto_sync
        self._on_pinned_sync = on_pinned_sync
        self._blocked_terms = blocked_terms or set
        self._pending_receipts: List[str] = []
        self._lock = threading.Lock()
        self._data: Dict[str, List[Dict[str, Any]]] = {"pinned": [], "learned": []}
        self._load_locked()

    @property
    def memory_path(self) -> Path:
        return self._data_dir / "user_memory.json"

    def update_data_dir(self, data_dir: Path) -> None:
        with self._lock:
            new_dir = Path(data_dir)
            if new_dir != self._data_dir:
                self._data_dir = new_dir
                self._load_locked()

    def _memory_cfg(self) -> Dict[str, Any]:
        cfg = self._config_getter() or {}
        raw = cfg.get("memory")
        if not isinstance(raw, dict):
            raw = {}
        return {
            "enabled": bool(raw.get("enabled", True)),
            "min_hits_to_inject": max(1, int(raw.get("min_hits_to_inject", 1))),
            "max_inject_items": max(1, min(8, int(raw.get("max_inject_items", 8)))),
            "auto_complete_pinyin": bool(raw.get("auto_complete_pinyin", True)),
            "auto_sync_enabled": bool(raw.get("auto_sync_enabled", True)),
            "auto_sync_min_hits": max(1, int(raw.get("auto_sync_min_hits", 2))),
        }

    def _load_locked(self) -> None:
        self._pending_receipts = []
        path = self.memory_path
        if not path.exists():
            self._data = {"pinned": [], "learned": []}
            return
        try:
            with path.open("r", encoding="utf-8") as f:
                loaded = json.load(f)
            if (
                not isinstance(loaded, dict)
                or not isinstance(loaded.get("pinned", []), list)
                or not isinstance(loaded.get("learned", []), list)
            ):
                raise ValueError("Invalid user_memory.json structure")
            self._data = {
                "pinned": [item for item in loaded.get("pinned", []) if isinstance(item, dict)],
                "learned": [item for item in loaded.get("learned", []) if isinstance(item, dict)],
            }
            self._pending_receipts = loaded.get("feedback_receipts", [])
        except Exception as e:
            sys.stderr.write(f"[TypeFlowHost] Warning: corrupted user_memory.json, backing up to .bak: {e}\n")
            try:
                bak = path.with_suffix(path.suffix + ".bak")
                shutil.copyfile(path, bak)
            except OSError:
                pass
            self._data = {"pinned": [], "learned": []}

    def _save_locked(self) -> None:
        try:
            payload = {**self._data, "feedback_receipts": self._pending_receipts}
            content = json.dumps(payload, ensure_ascii=False, indent=2) + "\n"
            transform_log.atomic_write_text(self.memory_path, content)
        except OSError as e:
            sys.stderr.write(f"[TypeFlowHost] Warning: failed to save user_memory.json: {e}\n")
            self._load_locked()
            raise

    def get_all(self) -> Dict[str, List[Dict[str, Any]]]:
        with self._lock:
            return {
                "pinned": [dict(x) for x in self._data["pinned"]],
                "learned": [dict(x) for x in self._data["learned"]],
            }

    def add_pinned(self, term: str, pinyin: str = "", note: str = "") -> Dict[str, Any]:
        term_clean = (term or "").strip()
        if not term_clean:
            raise ValueError("term 不能为空")
        py_clean = normalize_pinyin(pinyin)
        note_clean = (note or "").strip()

        with self._lock:
            for existing in self._data["pinned"]:
                if existing.get("term") == term_clean:
                    if py_clean:
                        existing["pinyin"] = py_clean
                    if note_clean:
                        existing["note"] = note_clean
                    self._save_locked()
                    item_copy = dict(existing)
                    need_complete = not item_copy.get("pinyin")
                    break
            else:
                item = {
                    "id": f"pin_{uuid.uuid4().hex[:8]}",
                    "term": term_clean,
                    "pinyin": py_clean,
                    "note": note_clean,
                }
                self._data["pinned"].append(item)
                self._save_locked()
                item_copy = dict(item)
                need_complete = not py_clean

        self._emit_pinned_sync(item_copy)

        if need_complete and self._pinyin_completer is not None and self._memory_cfg().get("auto_complete_pinyin", True):
            self._spawn_pinyin_completion(item_copy["id"], term_clean)

        return item_copy

    def _emit_pinned_sync(self, item: Dict[str, Any]) -> None:
        if self._on_pinned_sync is None:
            return
        try:
            self._on_pinned_sync(dict(item))
        except Exception as e:
            sys.stderr.write(f"[TypeFlowHost] Warning: pinned-sync callback failed: {e}\n")

    def _spawn_pinyin_completion(self, item_id: str, term: str) -> None:
        completer = self._pinyin_completer
        if completer is None:
            return

        def _worker() -> None:
            try:
                completed = normalize_pinyin(completer(term))
                if not completed:
                    return
                updated_copy: Optional[Dict[str, Any]] = None
                with self._lock:
                    for item in self._data["pinned"]:
                        if item.get("id") == item_id and not item.get("pinyin"):
                            item["pinyin"] = completed
                            self._save_locked()
                            updated_copy = dict(item)
                            break
                if updated_copy is not None:
                    self._emit_pinned_sync(updated_copy)
            except Exception as e:
                sys.stderr.write(f"[TypeFlowHost] Warning: async pinyin completion failed: {e}\n")

        threading.Thread(target=_worker, name="typeflow-pinyin-complete", daemon=True).start()

    def promote_learned(self, learned_id: str, pinyin: str = "", note: str = "") -> Optional[Dict[str, Any]]:
        target_id = (learned_id or "").strip()
        if not target_id:
            return None

        with self._lock:
            found_idx = -1
            for idx, item in enumerate(self._data["learned"]):
                if item.get("id") == target_id:
                    found_idx = idx
                    break
            if found_idx < 0:
                return None

            learned = self._data["learned"].pop(found_idx)
            term = str(learned.get("term", "")).strip()
            py = normalize_pinyin(pinyin) or normalize_pinyin(str(learned.get("pinyin", "")))
            note_val = (note or "").strip() or (f"由自动学习转正（曾误写为 {learned.get('wrong', '')}）" if learned.get("wrong") else "由自动学习转正")

            for existing in self._data["pinned"]:
                if existing.get("term") == term:
                    if py and not existing.get("pinyin"):
                        existing["pinyin"] = py
                    self._save_locked()
                    result_copy = dict(existing)
                    need_complete = not result_copy.get("pinyin")
                    break
            else:
                pinned = {
                    "id": f"pin_{uuid.uuid4().hex[:8]}",
                    "term": term,
                    "pinyin": py,
                    "note": note_val,
                }
                self._data["pinned"].append(pinned)
                self._save_locked()
                result_copy = dict(pinned)
                need_complete = not py

        self._emit_pinned_sync(result_copy)
        if need_complete and self._pinyin_completer is not None and self._memory_cfg().get("auto_complete_pinyin", True):
            self._spawn_pinyin_completion(result_copy["id"], term)

        return result_copy

    def pop_entry(self, entry_id: str) -> Optional[Dict[str, Any]]:
        target_id = (entry_id or "").strip()
        if not target_id:
            return None
        with self._lock:
            for bucket in ("pinned", "learned"):
                items = self._data[bucket]
                for idx, item in enumerate(items):
                    if item.get("id") == target_id:
                        removed = dict(items.pop(idx))
                        self._save_locked()
                        return removed
        return None

    def delete_entry(self, entry_id: str) -> bool:
        return self.pop_entry(entry_id) is not None

    def learn_from_feedback(self, feedback: Dict[str, Any]) -> List[Dict[str, Any]]:
        """Process accepted_other feedback with word-level diff extraction."""
        if not self._memory_cfg().get("enabled", True):
            return []
        if feedback.get("outcome") != "accepted_other":
            return []

        rejected = str(feedback.get("rejected", "") or "")
        accepted = str(feedback.get("accepted", "") or "")
        original = str(feedback.get("original", "") or "")

        diffs = extract_word_diffs(rejected, accepted, original)
        if not diffs:
            return []

        now_ts = int(feedback.get("ts") or time.time())
        updated: List[Dict[str, Any]] = []

        with self._lock:
            request_id = str(feedback.get("request_id") or "").strip()
            if request_id:
                receipt = "f:" + hashlib.sha256(request_id.encode("utf-8")).hexdigest()
                if transform_log.known_receipts(self._data_dir, self._pending_receipts, [receipt]):
                    return []
                self._pending_receipts = [receipt]
            blocked = self._blocked_terms()
            for wrong_seg, acc_seg, coarse_py in diffs:
                if acc_seg in blocked or wrong_seg in blocked:
                    continue
                matched_item = None
                for item in self._data["learned"]:
                    if item.get("term") == acc_seg and item.get("wrong") == wrong_seg:
                        matched_item = item
                        break
                if matched_item is not None:
                    matched_item["hits"] = int(matched_item.get("hits", 0)) + 1
                    matched_item["last_used"] = now_ts
                    if coarse_py and not matched_item.get("pinyin"):
                        matched_item["pinyin"] = coarse_py
                    updated.append(dict(matched_item))
                else:
                    new_item = {
                        "id": f"lrn_{uuid.uuid4().hex[:8]}",
                        "term": acc_seg,
                        "wrong": wrong_seg,
                        "pinyin": coarse_py,
                        "hits": 1,
                        "last_used": now_ts,
                    }
                    self._data["learned"].append(new_item)
                    updated.append(dict(new_item))
            self._save_locked()

        cfg = self._memory_cfg()
        if self._on_auto_sync is not None and cfg.get("auto_sync_enabled", True):
            min_sync_hits = int(cfg.get("auto_sync_min_hits", 2))
            for item in updated:
                if int(item.get("hits", 0)) >= min_sync_hits:
                    try:
                        self._on_auto_sync(item)
                    except Exception as e:
                        sys.stderr.write(f"[TypeFlowHost] Warning: auto-sync callback failed: {e}\n")

        return updated

    def match_top_k(self, user_input: str, k: Optional[int] = None) -> List[Dict[str, Any]]:
        """In-memory millisecond Top-K matching against pinned + qualified learned entries."""
        cfg = self._memory_cfg()
        if not cfg.get("enabled", True):
            return []

        input_norm = normalize_pinyin(user_input)
        if not input_norm:
            return []

        limit = min(8, max(1, int(k if k is not None else cfg["max_inject_items"])))
        min_hits = int(cfg["min_hits_to_inject"])
        blocked = self._blocked_terms()
        scored: List[Tuple[Tuple[int, int, int, int], Dict[str, Any]]] = []

        with self._lock:
            pinned_copy = list(self._data["pinned"])
            learned_copy = list(self._data["learned"])

        def score_entry(entry: Dict[str, Any], is_pinned: bool) -> Optional[Tuple[int, int, int, int]]:
            if entry.get("term") in blocked or entry.get("wrong") in blocked:
                return None
            py = normalize_pinyin(str(entry.get("pinyin", "")))
            if not py:
                return None
            match_type = 0
            if py in input_norm:
                match_type = 2  # full pinyin substring match
            else:
                initials = extract_initials(py)
                if len(initials) >= 2 and initials in input_norm:
                    match_type = 1  # initials / jianpin match
            if match_type == 0:
                return None
            hits = int(entry.get("hits", 1)) if not is_pinned else 1000
            return (1 if is_pinned else 0, match_type, len(py), hits)

        for item in pinned_copy:
            sc = score_entry(item, is_pinned=True)
            if sc is not None:
                scored.append((sc, {**item, "_source": "pinned"}))

        for item in learned_copy:
            if int(item.get("hits", 0)) < min_hits:
                continue
            sc = score_entry(item, is_pinned=False)
            if sc is not None:
                scored.append((sc, {**item, "_source": "learned"}))

        if not scored:
            return []

        scored.sort(key=lambda pair: pair[0], reverse=True)
        out: List[Dict[str, Any]] = []
        seen_terms = set()
        for _, item in scored:
            term = str(item.get("term", "")).strip()
            if not term or term in seen_terms:
                continue
            seen_terms.add(term)
            out.append(item)
            if len(out) >= limit:
                break
        return out


def format_memory_prompt_section(matched_items: List[Dict[str, Any]]) -> str:
    """Format matched Top-K memory items for dynamic System Prompt injection."""
    if not matched_items:
        return ""
    lines = ["用户个人词库（仅当与当前输入拼音匹配时优先采用）："]
    for item in matched_items:
        term = str(item.get("term", "")).strip()
        py = str(item.get("pinyin", "")).strip()
        wrong = str(item.get("wrong", "")).strip()
        note = str(item.get("note", "")).strip()
        details = []
        if py:
            details.append(f"拼音: {py}")
        if wrong:
            details.append(f"避免误写为: {wrong}")
        if note and not wrong:
            details.append(note)
        suffix = f"（{'，'.join(details)}）" if details else ""
        lines.append(f"- {term}{suffix}")
    return "\n".join(lines)
