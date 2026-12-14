#!/usr/bin/env python3
"""
TypeFlow Continuous Learning Engine — 打字全过程自动学习与跨端同步引擎（纯 Python 3 零依赖）

接收客户端脱敏后上报的结构化打字行为事件，
并执行服务端二次隐私兜底，异步聚合产出 3 份带版本号的跨端个人习惯资产：
  1. typeflow_user.dict.yaml   — 个人选词提权 + 专有名词 + 高频手滑错拼直出
  2. typeflow_context.json     — 个人上下文 Bigram 重排表 + 个人选词 Unigram 偏置表
  3. typeflow_typo.custom.yaml — 个人高频物理邻键/倒置手滑容错补丁（speller/algebra）
"""

from __future__ import annotations

import hashlib
import json
import math
import re
import threading
import time
import uuid
from pathlib import Path
from typing import Any, Callable, Dict, Iterable, List, Optional, Tuple

from difflib import SequenceMatcher

import privacy_redactor
import transform_log
from lexicon_sync import LEARNING_TOMBSTONE_TTL, compact_pinyin, learned_pinyin, segment_pinyin_syllables

# QWERTY 物理键位坐标（用于判定高置信度邻键手滑）
_QWERTY_POS: Dict[str, Tuple[float, float]] = {}
for _row_idx, _row_str in enumerate(["qwertyuiop", "asdfghjkl", "zxcvbnm"]):
    _x_offset = [0.0, 0.25, 0.75][_row_idx]
    for _col_idx, _ch in enumerate(_row_str):
        _QWERTY_POS[_ch] = (_col_idx + _x_offset, float(_row_idx))

_HALF_LIFE_SECONDS = 30.0 * 86400.0
_SHORT_HALF_LIFE_SECONDS = 86400.0
_DEMOTE_HALF_LIFE_SECONDS = 14.0 * 86400.0
_MAX_UNIGRAMS = 10000
_MAX_SHORT_UNIGRAMS = 2000
_MAX_BIGRAMS = 5000
_MAX_CONTEXT_NGRAMS = 5000
_MAX_BIGRAMS_PER_PREV = 8
_MAX_DERIVED_TERMS = 256
_MAX_TYPOS = 3000
_MAX_TYPO_RULES = 12
_MAX_DEMOTED = 3000
_MAX_SKIPS = 5000
_MAX_RESET_STAMPS = 5000
_MAX_SCENE_PER_CATEGORY = 500
_MAX_DRAFTS = 6
_HAN_SENTENCE_RE = re.compile(r"[\u3400-\u9fff]{4,80}")
_HAN_CONTEXT_RE = re.compile(r"^[\u4e00-\u9fff]{2,12}$")
_DRAFT_CODE_RE = re.compile(r"[a-z]+(?:[ ']+[a-z]+)*")

_VALID_CODE_RE = re.compile(r"^[a-z]{1,32}$")
_CJK_OR_WORD_RE = re.compile(r"^[\u4e00-\u9fffA-Za-z0-9_\-]{1,16}$")
_MIXED_TERM_RE = re.compile(r"^[\u4e00-\u9fffA-Za-z0-9_\-]+(?: [\u4e00-\u9fffA-Za-z0-9_\-]+)*$")
_PURE_CJK_RE = re.compile(r"^[\u4e00-\u9fff]+$")
_ALLOWED_APP_CATEGORIES = frozenset({
    "chat", "code", "doc", "browser", "mail", "notes", "office", "social", "other",
})

_PINYIN_INITIALS = (
    "zh", "ch", "sh", "b", "p", "m", "f", "d", "t", "n", "l",
    "g", "k", "h", "j", "q", "x", "r", "z", "c", "s", "y", "w",
)
_PINYIN_FINALS = {
    "a", "o", "e", "i", "u", "v", "ai", "ei", "ui", "ao", "ou", "iu", "ie", "ve", "ue", "er",
    "an", "en", "in", "un", "vn", "ang", "eng", "ing", "ong",
    "ia", "iao", "ian", "iang", "iong", "ua", "uo", "uai", "uan", "uang", "van",
}


def _is_valid_pinyin_syllable(s: str) -> bool:
    if s in _PINYIN_FINALS:
        return True
    for ini in _PINYIN_INITIALS:
        if s.startswith(ini) and s[len(ini):] in _PINYIN_FINALS:
            return True
    return False


def infer_prefix_pinyin(full_code: str, total_chars: int, kept_chars: int) -> Optional[str]:
    if not (0 < kept_chars < total_chars):
        return None
    syllables = _aligned_syllables(full_code, total_chars)
    return "".join(syllables[:kept_chars]) if syllables else None


def _aligned_syllables(full_code: str, total_chars: int) -> Optional[List[str]]:
    tokens = full_code.replace("'", " ").lower().split()
    if len(tokens) == total_chars and all(_is_valid_pinyin_syllable(t) for t in tokens):
        return tokens
    clean = re.sub(r"[^a-z]", "", (full_code or "").lower())
    if not clean:
        return None
    segmented = segment_pinyin_syllables(clean)
    if segmented and len(segmented) == total_chars:
        return segmented
    syllables: List[str] = []
    pos = 0
    while pos < len(clean):
        matched = None
        for length in range(min(6, len(clean) - pos), 0, -1):
            cand = clean[pos : pos + length]
            if _is_valid_pinyin_syllable(cand):
                matched = cand
                break
        if matched is None:
            return None
        syllables.append(matched)
        pos += len(matched)
    if len(syllables) != total_chars:
        return None
    return syllables


def _qwerty_distance(a: str, b: str) -> float:
    pa = _QWERTY_POS.get(a.lower())
    pb = _QWERTY_POS.get(b.lower())
    if pa is None or pb is None:
        return 99.0
    return math.hypot(pa[0] - pb[0], pa[1] - pb[1])


def analyze_typo_pair(wrong_code: str, right_code: str) -> Tuple[bool, Optional[str]]:
    """
    判断 (wrong_code, right_code) 是否属于高置信度的物理手滑错拼，
    并尝试提取局部模式签名（如 'sub:i->u' 或 'swap:ng->gn'）。
    """
    w = (wrong_code or "").strip().lower()
    r = (right_code or "").strip().lower()
    if not w or not r or w == r:
        return False, None
    if len(r) < 3 or len(w) < 3 or abs(len(w) - len(r)) > 1:
        return False, None
    if not (_VALID_CODE_RE.match(w) and _VALID_CODE_RE.match(r)):
        return False, None

    # 1. Equal length: single substitution or single adjacent transposition
    if len(w) == len(r):
        diffs = [i for i in range(len(w)) if w[i] != r[i]]
        if len(diffs) == 1:
            i = diffs[0]
            dist = _qwerty_distance(r[i], w[i])
            if dist <= 1.35:
                # Capture suffix/local 2-3 char pattern for algebra induction
                start = max(0, i - 2)
                end = min(len(r), i + 1)
                r_seg = r[start:end]
                w_seg = w[start:end]
                if len(r_seg) >= 2:
                    return True, f"seg:{r_seg}->{w_seg}"
                return True, f"sub:{r[i]}->{w[i]}"
            return False, None
        if len(diffs) == 2 and diffs[1] == diffs[0] + 1:
            i, j = diffs
            if w[i] == r[j] and w[j] == r[i]:
                return True, f"swap:{r[i]}{r[j]}->{w[i]}{w[j]}"
        return False, None

    # 2. Length diff == 1: single duplicate key or single omitted key
    if len(w) == len(r) + 1:
        for i in range(len(w)):
            if w[:i] + w[i + 1 :] == r:
                # Duplicate adjacent key (e.g., shurrufa)
                if (i > 0 and w[i] == w[i - 1]) or (i + 1 < len(w) and w[i] == w[i + 1]):
                    return True, f"dup:{w[i]}"
                # Accidental adjacent key press
                if (i > 0 and _qwerty_distance(w[i], w[i - 1]) <= 1.35) or (
                    i + 1 < len(w) and _qwerty_distance(w[i], w[i + 1]) <= 1.35
                ):
                    return True, None
        return False, None

    if len(r) == len(w) + 1:
        for i in range(len(r)):
            if r[:i] + r[i + 1 :] == w:
                return True, None
        return False, None

    return False, None


def _decay(score: float, last_ts: float, now: float, half_life: float = _HALF_LIFE_SECONDS) -> float:
    dt = max(0.0, now - last_ts)
    if dt <= 0.0:
        return score
    return score * (0.5 ** (dt / half_life))


def _is_valid_word(text: str, max_len: int = 24) -> bool:
    return bool(text and len(text) <= max_len and _MIXED_TERM_RE.fullmatch(text))


def _is_pure_cjk(text: str) -> bool:
    return bool(text and _PURE_CJK_RE.fullmatch(text))


def _is_short_ascii_hijack(code: str, text: str) -> bool:
    return bool(text and text.isascii() and len(code) <= 3)


class ContinuousLearningStore:
    """
    持久化并管理全过程打字学习状态，导出跨端同步 Bundle。
    """

    def __init__(
        self,
        data_dir: Path,
        config_getter: Optional[Callable[[], Dict[str, Any]]] = None,
        on_lexicon_upsert: Optional[Callable[..., Any]] = None,
        lexicon_exporter: Optional[Callable[[], Tuple[int, str]]] = None,
        on_lexicon_block: Optional[Callable[..., Any]] = None,
        on_lexicon_unblock: Optional[Callable[..., Any]] = None,
        lexicon_revision: Optional[Callable[[], int]] = None,
        on_lexicon_reset: Optional[Callable[..., Any]] = None,
    ):
        self.data_dir = Path(data_dir)
        self.file_path = self.data_dir / "learning_state.json"
        self._config_getter = config_getter
        self._on_lexicon_upsert = on_lexicon_upsert
        self._lexicon_exporter = lexicon_exporter
        self._on_lexicon_block = on_lexicon_block
        self._on_lexicon_unblock = on_lexicon_unblock
        self._lexicon_revision = lexicon_revision
        self._on_lexicon_reset = on_lexicon_reset
        self._lock = threading.RLock()
        self._state: Dict[str, Any] = self._empty_state()
        self._load()

    @staticmethod
    def _empty_state() -> Dict[str, Any]:
        return {
            "version": 0,
            "updated_at": 0,
            "event_receipts": [],
            "devices": {},
            "unigrams": {},        # key: "code\ttext" -> {code, text, count, non_top1_count, score, last_ts, source}
            "short_unigrams": {},  # key: "code\ttext" -> {code, text, score, last_ts}
            "bigrams": {},         # key: "prev\tnext" -> {prev, next, count, score, last_ts}
            "context_ngrams": {},  # key: "ctx\tnext" -> {prev, next, count, score, last_ts}
            "scene_unigrams": {},  # key: category -> {"code\ttext" -> {code, text, count, score, last_ts}}
            "pinned": {},          # key: code -> {code, text, pinned_at, source}
            "demoted": {},         # key: "code\ttext" -> {code, text, penalty, count, last_ts, source}
            "skips": {},           # key: "code\ttext" -> {code, text, count, last_ts}
            "reset_stamps": {},    # key: "code\ttext" | "text" | "pin\tcode" | "ctx\tprev\ttext" -> int(ts)
            "typos": {},           # key: "wrong_code\ttext" -> {wrong_code, right_code, text, count, score, last_ts, source}
            "typo_patterns": {},   # key: "seg:zhi->zhu" -> {pattern, count, examples: [str], last_ts}
            "blocked": {},         # key: "code\ttext" or "text" or "ctx\tprev\ttext" -> {id, deleted_at}
            "tombstones": [],      # list of {id, deleted_at}
        }

    def custom_sensitive_terms(self) -> List[str]:
        if not self._config_getter:
            return []
        cfg = self._config_getter() or {}
        raw = cfg.get("sensitive_terms") or cfg.get("privacy_blocked_terms") or []
        return [str(x).strip() for x in raw if str(x).strip()] if isinstance(raw, list) else []

    def _load(self) -> None:
        with self._lock:
            self._last_export_check = None
            self._upgrade_derived = False
            if not self.file_path.exists():
                self._state = self._empty_state()
                return
            try:
                data = json.loads(self.file_path.read_text(encoding="utf-8"))
                if isinstance(data, dict):
                    base = self._empty_state()
                    base.update(data)
                    self._state = base
                    self._upgrade_derived = "derived_digest" not in data and any(
                        pair.get("count", 0) >= 3 for pair in base["bigrams"].values()
                    )
            except Exception:
                self._state = self._empty_state()

    def update_data_dir(self, data_dir: Path) -> None:
        with self._lock:
            if self.data_dir != data_dir:
                self.data_dir = data_dir
                self.file_path = data_dir / "learning_state.json"
                self._load()

    def _save_locked(self) -> None:
        try:
            transform_log.atomic_write_text(self.file_path, json.dumps(self._state, ensure_ascii=False, indent=2))
        except OSError:
            self._load()
            raise

    def _bundle_version_locked(self, lexicon_version: Optional[int] = None) -> int:
        # Both counters are persistent and monotonic. Reserve one revision for
        # upgrading clients whose last version contained only the learning counter.
        version = int(self._state["version"])
        if self._lexicon_exporter is None:
            return version
        if lexicon_version is None:
            lexicon_version = self._lexicon_revision() if self._lexicon_revision else self._lexicon_exporter()[0]
        return version + lexicon_version + 1

    def _bump_version_locked(self, now: float) -> int:
        self._state["version"] = int(self._state.get("version", 0)) + 1
        self._state["updated_at"] = int(now)
        return int(self._state["version"])

    def bundle_version(self) -> int:
        with self._lock:
            return self._bundle_version_locked()

    def _is_blocked_locked(self, code: str, text: str) -> bool:
        blocked = self._state.get("blocked", {})
        return f"{code}\t{text}" in blocked or text in blocked

    def _is_context_blocked_locked(self, prev_text: str, text: str) -> bool:
        blocked = self._state.get("blocked", {})
        return f"ctx\t{prev_text}\t{text}" in blocked

    def _is_pinned_locked(self, code: str, text: str) -> bool:
        pin = self._state.get("pinned", {}).get(code)
        return bool(pin and pin.get("text") == text)

    def _is_stale_locked(self, ev_ts: float, *keys: str) -> bool:
        stamps = self._state.get("reset_stamps", {})
        blocked = self._state.get("blocked", {})
        for key in keys:
            if not key:
                continue
            if key in stamps and ev_ts < float(stamps[key]):
                return True
            if key in blocked and ev_ts < float(blocked[key].get("deleted_at", 0)):
                return True
        return False

    def blocked_terms(self) -> set[str]:
        with self._lock:
            cutoff = time.time() - LEARNING_TOMBSTONE_TTL
            return {key for key, item in self._state["blocked"].items()
                    if "\t" not in key and item["deleted_at"] > cutoff}

    @staticmethod
    def _receipt(ev: Dict[str, Any]) -> str:
        if "event_id" not in ev:
            return ""
        raw = ev["event_id"]
        if not isinstance(raw, str) or len(raw) not in (32, 36):
            raise ValueError("Invalid event_id")
        parsed = uuid.UUID(raw)
        if raw.lower() not in (str(parsed), parsed.hex):
            raise ValueError("Invalid event_id")
        return "e:" + parsed.hex

    @staticmethod
    def _valid_event(ev: Dict[str, Any], kind: str) -> bool:
        def field(key: str) -> str:
            value = ev.get(key)
            return value.strip() if isinstance(value, str) else ""

        def code(key: str) -> bool:
            return bool(_VALID_CODE_RE.fullmatch(field(key).lower().replace(" ", "")))

        def word(key: str, max_len: int = 24) -> bool:
            return _is_valid_word(field(key), max_len=max_len)

        if kind == "commit":
            return code("code") and word("text", max_len=24)
        if kind == "misselect":
            wt = field("wrong_text")
            rt = field("right_text")
            return (code("code") and wt != rt
                    and word("wrong_text", max_len=16) and word("right_text", max_len=16))
        if kind == "ai_fix":
            return (ev.get("outcome", "accepted_other") == "accepted_other" and code("raw_code")
                    and word("accepted", max_len=16) and 2 <= len(field("accepted")) <= 8)
        if kind == "retype":
            return code("abandoned_code") and code("final_code") and word("final_text", max_len=16)
        if kind == "trim_commit":
            return (0 < len(field("original_code")) <= 560 and bool(field("original_text"))
                    and word("kept_text", max_len=16) and ev.get("edge", "first") in ("first", "last"))
        if kind == "multi_retype":
            return (isinstance(ev.get("drafts"), list) and bool(ev["drafts"])
                    and bool(field("final_code")) and bool(field("final_text")))
        if kind in ("explicit", "delete_entry", "tombstone"):
            if not 0 < len(field("text")) <= 120 or re.search(r"[\t\r\n]", ev["text"]):
                if not (kind == "explicit" and field("op").lower() == "unpin" and code("code")):
                    return False
            if kind == "explicit":
                op = field("op").lower()
                if op == "pin":
                    return code("code") and len(field("text")) <= 24
                if op == "unpin":
                    return code("code") and (not ev.get("text") or (len(field("text")) <= 120 and not re.search(r"[\t\r\n]", str(ev["text"]))))
                if op == "demote":
                    return code("code") and len(field("text")) <= 120
                if op == "reset":
                    return not ev.get("code") or code("code")
                if op == "block_context":
                    prev_val = field("prev_text") or field("previous")
                    return 0 < len(prev_val) <= 120 and not re.search(r"[\t\r\n]", prev_val)
                return op in ("block", "delete") and (not ev.get("code") or code("code"))
            return True
        return False

    def ingest_events(self, events: List[Dict[str, Any]], device_id: str = "") -> Dict[str, Any]:
        """
        批量处理客户端上报的打字学习事件，执行服务端二次隐私兜底过滤。
        """
        if not isinstance(events, list):
            raise ValueError("events 必须为数组")

        custom_terms = self.custom_sensitive_terms()
        accepted = 0
        dropped_sensitive = 0
        dropped_invalid = 0
        now = time.time()
        valid = []
        for ev in events:
            if not isinstance(ev, dict):
                dropped_invalid += 1
                continue
            if privacy_redactor.is_event_sensitive(ev, custom_terms=custom_terms)[0]:
                dropped_sensitive += 1
                continue
            ev_type = str(ev.get("type", "") or "").strip().lower()
            if not self._valid_event(ev, ev_type):
                dropped_invalid += 1
                continue
            try:
                receipt = self._receipt(ev)
                ev_ts = float(ev.get("ts") or now)
            except (TypeError, ValueError, OverflowError):
                dropped_invalid += 1
                continue
            if not math.isfinite(ev_ts) or ev_ts <= 0 or abs(ev_ts - now) > 86400 * 365:
                ev_ts = now
            valid.append((receipt, ev_type, ev_ts, ev))

        with self._lock:
            seen = transform_log.known_receipts(
                self.data_dir, self._state["event_receipts"], [key for key, *_ in valid if key],
            )
            acked = {}
            new_receipts = []
            devices = set()
            mutated = self._expire_tombstones_locked(now)
            for receipt, ev_type, ev_ts, ev in valid:
                if receipt in seen:
                    acked.setdefault(receipt, ev["event_id"])
                    continue
                if ev_type == "commit":
                    changed = self._process_commit_locked(ev, ev_ts)
                elif ev_type == "misselect":
                    changed = self._process_misselect_locked(ev, ev_ts)
                elif ev_type == "retype":
                    changed = self._process_retype_locked(ev, ev_ts)
                elif ev_type == "ai_fix":
                    changed = self._process_ai_fix_locked(ev, ev_ts)
                elif ev_type == "trim_commit":
                    changed = self._process_trim_commit_locked(ev, ev_ts)
                elif ev_type == "multi_retype":
                    changed = self._process_multi_retype_locked(ev, ev_ts)
                elif ev_type in ("delete_entry", "tombstone"):
                    deleted_at = min(ev_ts, now)
                    changed = deleted_at > now - LEARNING_TOMBSTONE_TTL and self.block_item(
                        code="", text=ev["text"], now=deleted_at, save=False, device_id=device_id,
                    )
                else:
                    changed = self._process_explicit_locked(ev, ev_ts)

                # A well-formed but blocked or low-confidence signal is a
                # completed no-op (False). Malformed drafts/edges return None.
                if changed is None:
                    dropped_invalid += 1
                    continue
                if receipt:
                    seen.add(receipt)
                    new_receipts.append(receipt)
                    acked[receipt] = ev["event_id"]
                accepted += 1
                device = device_id or ev.get("device")
                if isinstance(device, str) and 0 < len(device) <= 128 and device.isprintable():
                    devices.add(device)
                if changed:
                    mutated = True

            if mutated:
                self._prune_locked(now)
                self._bump_version_locked(now)
            if new_receipts:
                self._state["event_receipts"] = new_receipts
            for device in devices:
                self._state["devices"][device] = int(now)
            if mutated or new_receipts or devices:
                self._save_locked()

            return {
                "ok": True,
                "accepted": accepted,
                "dropped_sensitive": dropped_sensitive,
                "dropped_invalid": dropped_invalid,
                "supports_delete_entry": True,
                "bundle_version": self._bundle_version_locked(),
                "acked_ids": list(acked.values()),
            }

    def _process_commit_locked(self, ev: Dict[str, Any], now: float) -> bool:
        code = str(ev.get("code", "") or "").strip().lower().replace(" ", "")
        text = str(ev.get("text", "") or "").strip()
        prev_text = str(ev.get("prev_text", "") or "").strip()
        top1 = str(ev.get("top1", "") or "").strip()
        app_category = str(ev.get("app_category", "") or "").strip().lower()
        try:
            rank = max(1, int(ev.get("rank", 1)))
        except (TypeError, ValueError, OverflowError):
            rank = 1

        changed = False
        ukey = f"{code}\t{text}"
        short_ascii_guarded = _is_short_ascii_hijack(code, text)

        # 1. Unigram selection preference (e.g. da -> 打 when rank > 1)
        if code and text and _VALID_CODE_RE.match(code) and _is_valid_word(text, max_len=24):
            if (not short_ascii_guarded
                    and not self._is_blocked_locked(code, text)
                    and not self._is_stale_locked(now, ukey, text)):
                unigrams = self._state["unigrams"]
                item = unigrams.get(ukey)
                weight_delta = 1.5 if rank > 1 else 0.5
                if item:
                    decayed = _decay(float(item.get("score", 0.0)), float(item.get("last_ts", now)), now)
                    item["score"] = round(decayed + weight_delta, 4)
                    item["count"] = int(item.get("count", 0)) + 1
                    if rank > 1:
                        item["non_top1_count"] = int(item.get("non_top1_count", 0)) + 1
                    item["last_ts"] = now
                else:
                    item = {
                        "code": code,
                        "text": text,
                        "count": 1,
                        "non_top1_count": 1 if rank > 1 else 0,
                        "score": round(weight_delta, 4),
                        "last_ts": now,
                        "source": "commit_learned",
                    }
                    unigrams[ukey] = item
                changed = True

                # 1b. Short-term memory (24-hour half-life)
                short_unigrams = self._state["short_unigrams"]
                sitem = short_unigrams.get(ukey)
                short_delta = 1.2 if rank > 1 else 0.5
                if sitem:
                    sdecayed = _decay(
                        float(sitem.get("score", 0.0)), float(sitem.get("last_ts", now)),
                        now, half_life=_SHORT_HALF_LIFE_SECONDS,
                    )
                    sitem["score"] = round(min(6.0, sdecayed + short_delta), 4)
                    sitem["last_ts"] = now
                else:
                    short_unigrams[ukey] = {
                        "code": code,
                        "text": text,
                        "score": round(min(6.0, short_delta), 4),
                        "last_ts": now,
                    }

                # 1c. App-category scene preference (30-day half-life)
                if app_category in _ALLOWED_APP_CATEGORIES:
                    cat_bucket = self._state["scene_unigrams"].setdefault(app_category, {})
                    citem = cat_bucket.get(ukey)
                    scene_delta = 1.2 if rank > 1 else 0.35
                    if citem:
                        cdecayed = _decay(float(citem.get("score", 0.0)), float(citem.get("last_ts", now)), now)
                        citem["score"] = round(min(15.0, cdecayed + scene_delta), 4)
                        citem["count"] = int(citem.get("count", 0)) + 1
                        citem["last_ts"] = now
                    else:
                        cat_bucket[ukey] = {
                            "code": code,
                            "text": text,
                            "count": 1,
                            "score": round(min(15.0, scene_delta), 4),
                            "last_ts": now,
                        }

                # Promote strong preference to lexicon_sync as well
                if (self._on_lexicon_upsert and (item["non_top1_count"] >= 2 or item["score"] >= 2.5)
                        and (reading := learned_pinyin(text, code))):
                    self._on_lexicon_upsert(
                        term=text,
                        pinyin=reading,
                        weight=min(1000, 120 + int(item["score"] * 40)),
                        source="commit_learned",
                        note="选词习惯自动学习",
                        device_id=str(ev.get("device", "") or "learning-engine"),
                    )

        # 1d. Homophone competition: rank > 1 with competing top1
        if (rank > 1 and code and top1 and top1 != text
                and not short_ascii_guarded
                and not self._is_blocked_locked(code, text)
                and not self._is_stale_locked(now, ukey, text)
                and _VALID_CODE_RE.match(code) and _CJK_OR_WORD_RE.match(top1)):
            t1_key = f"{code}\t{top1}"
            t1_unigram = self._state["unigrams"].get(t1_key)
            t1_protected = (
                self._is_pinned_locked(code, top1)
                or (t1_unigram is not None and t1_unigram.get("source") in ("user", "pinned"))
            )
            if not t1_protected and not self._is_stale_locked(now, t1_key, top1):
                skips = self._state["skips"]
                sk = skips.get(t1_key)
                if sk:
                    sk["count"] = int(sk.get("count", 0)) + 1
                    sk["last_ts"] = now
                else:
                    sk = {"code": code, "text": top1, "count": 1, "last_ts": now}
                    skips[t1_key] = sk
                if t1_unigram is not None:
                    decayed = _decay(float(t1_unigram.get("score", 0.0)), float(t1_unigram.get("last_ts", now)), now)
                    t1_unigram["score"] = round(max(0.0, decayed - 0.35), 4)
                    t1_unigram["last_ts"] = now
                if sk["count"] >= 3:
                    demoted = self._state["demoted"]
                    ditem = demoted.get(t1_key)
                    if ditem:
                        prev_pen = _decay(
                            float(ditem.get("penalty", 0.0)), float(ditem.get("last_ts", now)),
                            now, half_life=_DEMOTE_HALF_LIFE_SECONDS,
                        )
                        ditem["penalty"] = round(max(prev_pen, min(2.5, prev_pen + 0.8)), 4)
                        ditem["count"] = int(ditem.get("count", 0)) + 1
                        ditem["last_ts"] = now
                    else:
                        demoted[t1_key] = {
                            "code": code,
                            "text": top1,
                            "penalty": 0.8,
                            "count": 1,
                            "last_ts": now,
                            "source": "homophone_skip",
                        }
                changed = True

        # 2. Context bigram (prev_text -> text)
        if (
            prev_text
            and text
            and 1 <= len(prev_text) <= 6
            and 1 <= len(text) <= 6
            and _CJK_OR_WORD_RE.match(prev_text)
            and _CJK_OR_WORD_RE.match(text)
            and not self._is_blocked_locked(code, text)
            and not self._is_blocked_locked("", prev_text)
            and not self._is_blocked_locked("", prev_text + text)
            and not self._is_context_blocked_locked(prev_text, text)
            and not self._is_stale_locked(now, f"ctx\t{prev_text}\t{text}", prev_text, text)
        ):
            bkey = f"{prev_text}\t{text}"
            bigrams = self._state["bigrams"]
            bitem = bigrams.get(bkey)
            if bitem:
                decayed = _decay(float(bitem.get("score", 0.0)), float(bitem.get("last_ts", now)), now)
                bitem["score"] = round(decayed + 1.0, 4)
                bitem["count"] = int(bitem.get("count", 0)) + 1
                bitem["last_ts"] = now
            else:
                bigrams[bkey] = {
                    "prev": prev_text,
                    "next": text,
                    "count": 1,
                    "score": 1.0,
                    "last_ts": now,
                }
            changed = True

        # 3. Multi-word context n-gram (prev_context or prev_words -> text)
        raw_ctx = str(ev.get("prev_context", "") or "").strip()
        if not raw_ctx and isinstance(ev.get("prev_words"), list):
            parts = [w.strip() for w in ev["prev_words"] if isinstance(w, str) and w.strip()]
            if 2 <= len(parts) <= 3:
                raw_ctx = "".join(parts)
        if (
            raw_ctx
            and text
            and _HAN_CONTEXT_RE.fullmatch(raw_ctx)
            and _is_valid_word(text, max_len=16)
            and not self._is_blocked_locked(code, text)
            and not self._is_blocked_locked("", raw_ctx)
            and not self._is_context_blocked_locked(raw_ctx, text)
            and not self._is_stale_locked(now, f"ctx\t{raw_ctx}\t{text}", text)
        ):
            ckey = f"{raw_ctx}\t{text}"
            ngrams = self._state["context_ngrams"]
            nitem = ngrams.get(ckey)
            if nitem:
                decayed = _decay(float(nitem.get("score", 0.0)), float(nitem.get("last_ts", now)), now)
                nitem["score"] = round(decayed + 1.0, 4)
                nitem["count"] = int(nitem.get("count", 0)) + 1
                nitem["last_ts"] = now
            else:
                ngrams[ckey] = {
                    "prev": raw_ctx,
                    "next": text,
                    "count": 1,
                    "score": 1.0,
                    "last_ts": now,
                }
            changed = True

        return changed

    def _process_misselect_locked(self, ev: Dict[str, Any], now: float) -> bool:
        code = str(ev.get("code", "") or "").strip().lower().replace(" ", "")
        wrong_text = str(ev.get("wrong_text", "") or "").strip()
        right_text = str(ev.get("right_text", "") or "").strip()
        prev_text = str(ev.get("prev_text", "") or "").strip()
        try:
            wrong_rank = max(1, int(ev.get("wrong_rank", 1)))
        except (TypeError, ValueError, OverflowError):
            wrong_rank = 1
        if not (code and wrong_text and right_text and wrong_text != right_text):
            return False

        changed = False
        ukey_wrong = f"{code}\t{wrong_text}"
        ukey_right = f"{code}\t{right_text}"

        # 1 & 2. Roll back recent reward on (code, wrong_text) and apply bounded demotion
        if not self._is_stale_locked(now, ukey_wrong, wrong_text):
            witem = self._state["unigrams"].get(ukey_wrong)
            if witem is not None and witem.get("source") not in ("user", "pinned"):
                decayed = _decay(float(witem.get("score", 0.0)), float(witem.get("last_ts", now)), now)
                rollback = 0.5 if wrong_rank == 1 else 1.5
                witem["score"] = round(max(0.0, decayed - rollback), 4)
                witem["last_ts"] = now
            self._state["short_unigrams"].pop(ukey_wrong, None)

            if not self._is_pinned_locked(code, wrong_text):
                demoted = self._state["demoted"]
                ditem = demoted.get(ukey_wrong)
                if ditem:
                    prev_pen = _decay(
                        float(ditem.get("penalty", 0.0)), float(ditem.get("last_ts", now)),
                        now, half_life=_DEMOTE_HALF_LIFE_SECONDS,
                    )
                    ditem["penalty"] = round(min(4.5, prev_pen + 1.2), 4)
                    ditem["count"] = int(ditem.get("count", 0)) + 1
                    ditem["misselect_count"] = int(ditem.get("misselect_count", 0)) + 1
                    ditem["last_ts"] = now
                else:
                    demoted[ukey_wrong] = {
                        "code": code,
                        "text": wrong_text,
                        "penalty": 1.2,
                        "count": 1,
                        "misselect_count": 1,
                        "last_ts": now,
                        "source": "misselect",
                    }
            changed = True

        # 3. Strongly reward (code, right_text) and clear any demotion
        if (not _is_short_ascii_hijack(code, right_text)
                and not self._is_blocked_locked(code, right_text)
                and not self._is_stale_locked(now, ukey_right, right_text)):
            unigrams = self._state["unigrams"]
            ritem = unigrams.get(ukey_right)
            if ritem:
                decayed = _decay(float(ritem.get("score", 0.0)), float(ritem.get("last_ts", now)), now)
                ritem["score"] = round(decayed + 2.0, 4)
                ritem["count"] = int(ritem.get("count", 0)) + 1
                ritem["non_top1_count"] = int(ritem.get("non_top1_count", 0)) + 1
                ritem["last_ts"] = now
            else:
                ritem = {
                    "code": code,
                    "text": right_text,
                    "count": 1,
                    "non_top1_count": 1,
                    "score": 2.0,
                    "last_ts": now,
                    "source": "commit_learned",
                }
                unigrams[ukey_right] = ritem

            short_unigrams = self._state["short_unigrams"]
            sitem = short_unigrams.get(ukey_right)
            if sitem:
                sdecayed = _decay(
                    float(sitem.get("score", 0.0)), float(sitem.get("last_ts", now)),
                    now, half_life=_SHORT_HALF_LIFE_SECONDS,
                )
                sitem["score"] = round(min(6.0, sdecayed + 2.0), 4)
                sitem["last_ts"] = now
            else:
                short_unigrams[ukey_right] = {
                    "code": code,
                    "text": right_text,
                    "score": 2.0,
                    "last_ts": now,
                }

            self._state["demoted"].pop(ukey_right, None)
            self._state["skips"].pop(ukey_right, None)
            changed = True

            if (self._on_lexicon_upsert and (ritem["non_top1_count"] >= 2 or ritem["score"] >= 2.5)
                    and (reading := learned_pinyin(right_text, code))):
                self._on_lexicon_upsert(
                    term=right_text,
                    pinyin=reading,
                    weight=min(1000, 120 + int(ritem["score"] * 40)),
                    source="commit_learned",
                    note="误选纠正自动学习",
                    device_id=str(ev.get("device", "") or "learning-engine"),
                )

        # 4. Adjust context bigrams when prev_text is valid
        if prev_text and 1 <= len(prev_text) <= 6 and _CJK_OR_WORD_RE.match(prev_text):
            bigrams = self._state["bigrams"]
            bkey_wrong = f"{prev_text}\t{wrong_text}"
            if bkey_wrong in bigrams and not self._is_stale_locked(now, f"ctx\t{prev_text}\t{wrong_text}", wrong_text):
                bw = bigrams[bkey_wrong]
                decayed = _decay(float(bw.get("score", 0.0)), float(bw.get("last_ts", now)), now)
                bw["score"] = round(max(0.0, decayed - 0.8), 4)
                bw["last_ts"] = now
                changed = True
            if (1 <= len(right_text) <= 6 and _CJK_OR_WORD_RE.match(right_text)
                    and not self._is_blocked_locked(code, right_text)
                    and not self._is_blocked_locked("", prev_text)
                    and not self._is_blocked_locked("", prev_text + right_text)
                    and not self._is_context_blocked_locked(prev_text, right_text)
                    and not self._is_stale_locked(now, f"ctx\t{prev_text}\t{right_text}", prev_text, right_text)):
                bkey_right = f"{prev_text}\t{right_text}"
                br = bigrams.get(bkey_right)
                if br:
                    decayed = _decay(float(br.get("score", 0.0)), float(br.get("last_ts", now)), now)
                    br["score"] = round(decayed + 1.0, 4)
                    br["count"] = int(br.get("count", 0)) + 1
                    br["last_ts"] = now
                else:
                    bigrams[bkey_right] = {
                        "prev": prev_text,
                        "next": right_text,
                        "count": 1,
                        "score": 1.0,
                        "last_ts": now,
                    }
                changed = True

        return changed

    def _process_code_drafts_locked(self, ev: Dict[str, Any], now: float) -> Optional[bool]:
        syllables = re.split(r"[ '\u2019]+", str(ev.get("final_code") or "").strip().lower())
        final = "".join(syllables)
        text = str(ev.get("final_text") or "")
        drafts = ev.get("drafts")
        if (not isinstance(drafts, list) or not 1 <= len(drafts) <= 8 or len(final) > 128
                or len(syllables) != len(text) or not re.fullmatch(r"[a-z]+", final)
                or not any(isinstance(d, str) and re.fullmatch(r"[a-z]{3,128}", d) for d in drafts)):
            return None
        if self._is_blocked_locked(final, text):
            return False
        changed = False
        learned = set()
        for draft in drafts:
            if not isinstance(draft, str) or not re.fullmatch(r"[a-z]{3,128}", draft):
                continue
            matcher = SequenceMatcher(None, final, draft, autojunk=False)
            if matcher.ratio() < 0.65:
                continue
            # Align the syllable boundaries against unchanged letter runs.
            boundaries = {}
            for block in matcher.get_matching_blocks():
                for offset in range(block.size + 1):
                    boundaries[block.a + offset] = block.b + offset
            boundaries.update({0: 0, len(final): len(draft)})
            start = 0
            for char, right in zip(text, syllables):
                end = start + len(right)
                if start in boundaries and end in boundaries:
                    wrong = draft[boundaries[start]:boundaries[end]]
                    key = (wrong, right, char)
                    if wrong != right and key not in learned:
                        learned.add(key)
                        changed |= self._process_retype_locked(
                            {"abandoned_code": wrong, "final_code": right, "final_text": char}, now)
                start = end
        return changed

    def _process_retype_locked(self, ev: Dict[str, Any], now: float) -> bool:
        abandoned = str(ev.get("abandoned_code", "") or "").strip().lower().replace(" ", "")
        final_code = str(ev.get("final_code", "") or "").strip().lower().replace(" ", "")
        final_text = str(ev.get("final_text", "") or "").strip()

        if not (abandoned and final_code and final_text):
            return False
        if (not _CJK_OR_WORD_RE.match(final_text) or self._is_blocked_locked(abandoned, final_text)
                or self._is_blocked_locked(final_code, final_text)
                or self._is_stale_locked(now, f"{abandoned}\t{final_text}", f"{final_code}\t{final_text}", final_text)):
            return False

        is_typo, pattern_sig = analyze_typo_pair(abandoned, final_code)
        if not is_typo:
            return False

        tkey = f"{abandoned}\t{final_text}"
        typos = self._state["typos"]
        item = typos.get(tkey)
        if item:
            decayed = _decay(float(item.get("score", 0.0)), float(item.get("last_ts", now)), now)
            item["score"] = round(decayed + 1.5, 4)
            item["count"] = int(item.get("count", 0)) + 1
            item["last_ts"] = now
        else:
            item = {
                "wrong_code": abandoned,
                "right_code": final_code,
                "text": final_text,
                "count": 1,
                "score": 1.5,
                "last_ts": now,
                "source": "retype_learned",
            }
            typos[tkey] = item

        # Record abstract finger-habit pattern (e.g. seg:zhi->zhu or swap:ng->gn)
        if pattern_sig:
            patterns = self._state["typo_patterns"]
            pitem = patterns.get(pattern_sig)
            if pitem:
                pitem["count"] = int(pitem.get("count", 0)) + 1
                pitem["last_ts"] = now
                ex = pitem.setdefault("examples", [])
                if final_text not in ex and len(ex) < 10:
                    ex.append(final_text)
            else:
                patterns[pattern_sig] = {
                    "pattern": pattern_sig,
                    "count": 1,
                    "examples": [final_text],
                    "last_ts": now,
                }

        return True

    def _process_ai_fix_locked(self, ev: Dict[str, Any], now: float) -> bool:
        raw_code = str(ev.get("raw_code", "") or "").strip().lower().replace(" ", "")
        accepted = str(ev.get("accepted", "") or "").strip()
        if self._is_blocked_locked(raw_code, accepted) or self._is_stale_locked(now, f"{raw_code}\t{accepted}", accepted):
            return False

        tkey = f"{raw_code}\t{accepted}"
        typos = self._state["typos"]
        item = typos.get(tkey)
        if item:
            decayed = _decay(float(item.get("score", 0.0)), float(item.get("last_ts", now)), now)
            item["score"] = round(decayed + 2.0, 4)
            item["count"] = int(item.get("count", 0)) + 1
            item["last_ts"] = now
        else:
            typos[tkey] = {
                "wrong_code": raw_code,
                "right_code": "",
                "text": accepted,
                "count": 2,  # AI-confirmed fix starts eligible immediately
                "score": 2.5,
                "last_ts": now,
                "source": "ai_learned",
            }
        return True

    def _process_trim_commit_locked(self, ev: Dict[str, Any], now: float) -> Optional[bool]:
        """
        处理「以词定字」信号（例如输入 ciyu 选「词语」后立刻 Backspace 删「语」留「词」→ 提权 ci -> 词）。
        """
        orig_code = str(ev.get("original_code", "") or "").strip().lower()
        orig_text = str(ev.get("original_text", "") or "").strip()
        kept_text = str(ev.get("kept_text", "") or "").strip()
        edge = ev.get("edge", "first")
        if len(kept_text) >= len(orig_text):
            return None
        if not (orig_text.endswith(kept_text) if edge == "last" else orig_text.startswith(kept_text)):
            return None

        syllables = _aligned_syllables(orig_code, len(orig_text))
        if not syllables:
            return None
        if self._is_blocked_locked(compact_pinyin(orig_code), orig_text):
            return False
        kept_code = "".join(syllables[-len(kept_text):] if edge == "last" else syllables[:len(kept_text)])
        if not kept_code or not _VALID_CODE_RE.match(kept_code):
            return None
        if self._is_blocked_locked(kept_code, kept_text) or self._is_stale_locked(now, f"{kept_code}\t{kept_text}", kept_text):
            return False

        ukey = f"{kept_code}\t{kept_text}"
        unigrams = self._state["unigrams"]
        item = unigrams.get(ukey)
        if item:
            decayed = _decay(float(item.get("score", 0.0)), float(item.get("last_ts", now)), now)
            item["score"] = round(decayed + 1.5, 4)
            item["count"] = int(item.get("count", 0)) + 1
            item["non_top1_count"] = int(item.get("non_top1_count", 0)) + 1
            item["last_ts"] = now
        else:
            item = {
                "code": kept_code,
                "text": kept_text,
                "count": 1,
                "non_top1_count": 1,
                "score": 1.5,
                "last_ts": now,
                "source": "trim_learned",
            }
            unigrams[ukey] = item

        if (self._on_lexicon_upsert and (item["non_top1_count"] >= 2 or item["score"] >= 2.5)
                and (reading := learned_pinyin(kept_text, kept_code))):
            self._on_lexicon_upsert(
                term=kept_text,
                pinyin=reading,
                weight=min(1000, 140 + int(item["score"] * 40)),
                source="trim_learned",
                note="以词定字自动学习",
                device_id=str(ev.get("device", "") or "learning-engine"),
            )
        return True

    def _process_multi_retype_locked(self, ev: Dict[str, Any], now: float) -> Optional[bool]:
        drafts = ev.get("drafts")
        if isinstance(drafts, list) and drafts and isinstance(drafts[0], str):
            return self._process_code_drafts_locked(ev, now)
        if not isinstance(drafts, list) or not 2 <= len(drafts) <= _MAX_DRAFTS:
            return None
        final = self._aligned_draft(ev.get("final_text"), ev.get("final_code"))
        if not final:
            return None
        final_text, final_syllables = final
        if self._is_blocked_locked("".join(final_syllables), final_text):
            return False

        aligned_drafts = []
        for draft in drafts:
            if isinstance(draft, dict):
                aligned = self._aligned_draft(draft.get("text"), draft.get("code"))
                if aligned:
                    aligned_drafts.append(aligned)
        if len(aligned_drafts) < 2:
            return None

        corrected_spans = set()
        typo_pairs = set()
        for wrong_text, wrong_syllables in aligned_drafts:
            if wrong_text == final_text:
                continue
            diff = SequenceMatcher(None, wrong_text, final_text, autojunk=False)
            matching = diff.get_matching_blocks()
            if diff.ratio() < 0.6 or sum(match.size for match in matching) < 3:
                continue
            if any(wrong_syllables[i:i + size] != final_syllables[j:j + size] for i, j, size in matching):
                continue
            for tag, i, j, k, l in diff.get_opcodes():
                if tag != "replace" or not (1 <= j - i <= 4 and 1 <= l - k <= 4):
                    continue
                term = final_text[k:l]
                right_code = "".join(final_syllables[k:l])
                wrong_code = "".join(wrong_syllables[i:j])
                corrected_spans.add((right_code, term))
                if analyze_typo_pair(wrong_code, right_code)[0]:
                    typo_pairs.add((wrong_code, right_code, term))

        changed = False
        for code, text in sorted(corrected_spans):
            changed |= self._process_commit_locked({"code": code, "text": text, "rank": 2}, now)
        for wrong_code, right_code, text in sorted(typo_pairs):
            changed |= self._process_retype_locked({
                "abandoned_code": wrong_code, "final_code": right_code, "final_text": text,
            }, now)
        return changed

    @staticmethod
    def _aligned_draft(text: Any, code: Any) -> Optional[Tuple[str, List[str]]]:
        if not isinstance(text, str) or not _HAN_SENTENCE_RE.fullmatch(text):
            return None
        if not isinstance(code, str) or len(code) > 560 or not _DRAFT_CODE_RE.fullmatch(code):
            return None
        syllables = _aligned_syllables(code, len(text))
        return (text, syllables) if syllables else None

    def _process_explicit_locked(self, ev: Dict[str, Any], now: float) -> bool:
        op = str(ev.get("op", "") or "").strip().lower()
        code = str(ev.get("code", "") or "").strip().lower().replace(" ", "")
        text = str(ev.get("text", "") or "").strip()
        device_id = str(ev.get("device", "") or "explicit")

        if op == "pin":
            if not code or not text:
                return False
            if self._is_stale_locked(now, f"pin\t{code}", f"{code}\t{text}", text):
                return False
            return self.pin_item(code=code, text=text, now=now, save=False, device_id=device_id)

        if op == "unpin":
            if not code:
                return False
            return self.unpin_item(code=code, text=text, now=now, save=False, device_id=device_id)

        if op == "demote":
            if not code or not text:
                return False
            return self.demote_item(code=code, text=text, now=now, save=False, device_id=device_id)

        if op == "reset":
            if not text:
                return False
            return self.reset_item(code=code, text=text, now=now, save=False, device_id=device_id)

        if op == "block_context":
            prev_text = str(ev.get("prev_text", "") or ev.get("previous", "") or "").strip()
            if not prev_text or not text:
                return False
            return self.block_context(prev_text=prev_text, text=text, now=now, save=False, device_id=device_id)

        if op in ("block", "delete"):
            if not text:
                return False
            return self.block_item(code=code, text=text, now=now, save=False, device_id=device_id)

        return False

    def pin_item(
        self, code: str, text: str, now: Optional[float] = None, save: bool = True,
        device_id: str = "explicit",
    ) -> bool:
        now_ts = now if now is not None else time.time()
        c = (code or "").strip().lower().replace(" ", "")
        t = (text or "").strip()
        if (not c or not _VALID_CODE_RE.fullmatch(c)
                or not t or len(t) > 24 or re.search(r"[\t\r\n]", t)
                or privacy_redactor.is_event_sensitive({"code": c, "text": t}, custom_terms=self.custom_sensitive_terms())[0]):
            return False
        with self._lock:
            if self._is_blocked_locked(c, t):
                return False
            ukey = f"{c}\t{t}"
            if self._state["reset_stamps"].get(f"pin\t{c}", 0) <= int(now_ts):
                self._state["reset_stamps"].pop(f"pin\t{c}", None)
            if self._state["reset_stamps"].get(ukey, 0) <= int(now_ts):
                self._state["reset_stamps"].pop(ukey, None)
            self._state["pinned"][c] = {
                "code": c,
                "text": t,
                "pinned_at": int(now_ts),
                "source": "pinned",
            }
            self._state["demoted"].pop(ukey, None)
            self._state["skips"].pop(ukey, None)
            self._state["unigrams"][ukey] = {
                "code": c,
                "text": t,
                "count": 10,
                "non_top1_count": 10,
                "score": 20.0,
                "last_ts": now_ts,
                "source": "pinned",
            }
            if self._on_lexicon_upsert:
                self._on_lexicon_upsert(
                    term=t,
                    pinyin=c,
                    weight=500,
                    source="pinned",
                    note="用户显式置顶",
                    device_id=device_id,
                )
            if save:
                self._bump_version_locked(now_ts)
                self._save_locked()
            return True

    def unpin_item(
        self, code: str, text: str = "", now: Optional[float] = None, save: bool = True,
        device_id: str = "explicit",
    ) -> bool:
        now_ts = now if now is not None else time.time()
        c = (code or "").strip().lower().replace(" ", "")
        t = (text or "").strip()
        if not c or not _VALID_CODE_RE.fullmatch(c) or re.search(r"[\t\r\n]", t):
            return False
        with self._lock:
            pin = self._state["pinned"].get(c)
            if not t and pin:
                t = str(pin.get("text", ""))
            changed = False
            if pin and (not t or pin.get("text") == t):
                self._state["pinned"].pop(c, None)
                changed = True
            for ukey, item in list(self._state["unigrams"].items()):
                if item.get("code") == c and (not t or item.get("text") == t):
                    if item.get("source") in ("pinned", "user"):
                        self._state["unigrams"].pop(ukey, None)
                        changed = True
            self._state["reset_stamps"][f"pin\t{c}"] = max(int(now_ts), int(self._state["reset_stamps"].get(f"pin\t{c}", 0)))
            if t:
                ukey = f"{c}\t{t}"
                self._state["reset_stamps"][ukey] = max(int(now_ts), int(self._state["reset_stamps"].get(ukey, 0)))
                if self._on_lexicon_reset:
                    self._on_lexicon_reset(term=t, code=c, device_id=device_id)
            if save:
                self._bump_version_locked(now_ts)
                self._save_locked()
            return True

    def demote_item(
        self, code: str, text: str, now: Optional[float] = None, save: bool = True,
        device_id: str = "explicit",
    ) -> bool:
        now_ts = now if now is not None else time.time()
        c = (code or "").strip().lower().replace(" ", "")
        t = (text or "").strip()
        if (not c or not _VALID_CODE_RE.fullmatch(c)
                or not t or len(t) > 120 or re.search(r"[\t\r\n]", t)
                or privacy_redactor.is_event_sensitive({"code": c, "text": t}, custom_terms=self.custom_sensitive_terms())[0]):
            return False
        with self._lock:
            ukey = f"{c}\t{t}"
            if self._is_pinned_locked(c, t):
                self._state["pinned"].pop(c, None)
                self._state["reset_stamps"][f"pin\t{c}"] = max(int(now_ts), int(self._state["reset_stamps"].get(f"pin\t{c}", 0)))
            item = self._state["unigrams"].get(ukey)
            if item is not None:
                if item.get("source") in ("pinned", "user"):
                    item["score"] = 0.0
                    item["source"] = "user_demote"
                else:
                    decayed = _decay(float(item.get("score", 0.0)), float(item.get("last_ts", now_ts)), now_ts)
                    item["score"] = round(max(0.0, decayed * 0.3), 4)
                item["last_ts"] = now_ts
            self._state["short_unigrams"].pop(ukey, None)
            existing = self._state["demoted"].get(ukey)
            prev_pen = (
                _decay(float(existing.get("penalty", 0.0)), float(existing.get("last_ts", now_ts)), now_ts, half_life=_DEMOTE_HALF_LIFE_SECONDS)
                if existing else 0.0
            )
            self._state["demoted"][ukey] = {
                "code": c,
                "text": t,
                "penalty": round(min(5.0, prev_pen + 3.0), 4),
                "count": int(existing.get("count", 0)) + 1 if existing else 1,
                "last_ts": now_ts,
                "source": "user_demote",
            }
            self._state["reset_stamps"][ukey] = max(int(now_ts), int(self._state["reset_stamps"].get(ukey, 0)))
            if save:
                self._bump_version_locked(now_ts)
                self._save_locked()
            return True

    def reset_item(
        self, code: str, text: str, now: Optional[float] = None, save: bool = True,
        device_id: str = "explicit",
    ) -> bool:
        now_ts = now if now is not None else time.time()
        c = (code or "").strip().lower().replace(" ", "")
        t = (text or "").strip()
        if not t or len(t) > 120 or re.search(r"[\t\r\n]", t) or (c and not _VALID_CODE_RE.fullmatch(c)):
            return False
        with self._lock:
            for store_name in ("unigrams", "short_unigrams", "demoted", "skips"):
                store = self._state[store_name]
                for k, v in list(store.items()):
                    if v.get("text") == t and (not c or v.get("code") == c):
                        store.pop(k, None)
            for pcode, pval in list(self._state["pinned"].items()):
                if pval.get("text") == t and (not c or pcode == c):
                    self._state["pinned"].pop(pcode, None)
                    self._state["reset_stamps"][f"pin\t{pcode}"] = max(
                        int(now_ts), int(self._state["reset_stamps"].get(f"pin\t{pcode}", 0))
                    )
            for cat_bucket in self._state["scene_unigrams"].values():
                for k, v in list(cat_bucket.items()):
                    if v.get("text") == t and (not c or v.get("code") == c):
                        cat_bucket.pop(k, None)
            for k, v in list(self._state["typos"].items()):
                if v.get("text") == t and (not c or c in (v.get("wrong_code"), v.get("right_code"))):
                    self._state["typos"].pop(k, None)
            if self._on_lexicon_reset:
                self._on_lexicon_reset(term=t, code=c, device_id=device_id)
            rkey = f"{c}\t{t}" if c else t
            self._state["reset_stamps"][rkey] = max(int(now_ts), int(self._state["reset_stamps"].get(rkey, 0)))
            if save:
                self._bump_version_locked(now_ts)
                self._save_locked()
            return True

    def block_context(
        self, prev_text: str, text: str, now: Optional[float] = None, save: bool = True,
        device_id: str = "learning-block",
    ) -> bool:
        now_ts = now if now is not None else time.time()
        p = (prev_text or "").strip()
        t = (text or "").strip()
        if (not p or not t or len(p) > 120 or len(t) > 120
                or re.search(r"[\t\r\n]", p) or re.search(r"[\t\r\n]", t)
                or privacy_redactor.is_event_sensitive({"prev_text": p, "text": t}, custom_terms=self.custom_sensitive_terms())[0]):
            return False
        with self._lock:
            ctx_key = f"ctx\t{p}\t{t}"
            previous = self._state["blocked"].get(ctx_key)
            if previous and previous["deleted_at"] >= int(now_ts):
                return False
            tombstone = {"id": ctx_key, "deleted_at": int(now_ts)}
            self._state["blocked"][ctx_key] = tombstone
            self._state["tombstones"] = [item for item in self._state["tombstones"] if item["id"] != ctx_key]
            self._state["tombstones"].append(tombstone)
            self._state["reset_stamps"][ctx_key] = max(int(now_ts), int(self._state["reset_stamps"].get(ctx_key, 0)))
            pair_key = f"{p}\t{t}"
            self._state["bigrams"].pop(pair_key, None)
            self._state["context_ngrams"].pop(pair_key, None)
            if save:
                self._bump_version_locked(now_ts)
                self._save_locked()
            return True

    def block_item(
        self, code: str, text: str, now: Optional[float] = None, save: bool = True,
        device_id: str = "learning-block",
    ) -> bool:
        now_ts = now if now is not None else time.time()
        c = (code or "").strip().lower().replace(" ", "")
        t = (text or "").strip()
        if (not t or len(t) > 120 or re.search(r"[\t\r\n]", t)
                or (c and not _VALID_CODE_RE.fullmatch(c))
                or privacy_redactor.is_event_sensitive(
                    {"code": c, "text": t}, custom_terms=self.custom_sensitive_terms(),
                )[0]):
            return False

        with self._lock:
            bkey = f"{c}\t{t}" if c else t
            previous = self._state["blocked"].get(bkey)
            if previous and previous["deleted_at"] >= int(now_ts):
                return False
            if self._on_lexicon_block:
                self._on_lexicon_block(term=t, code=c, device_id=device_id, deleted_at=int(now_ts))
            tombstone = {"id": bkey, "deleted_at": int(now_ts)}
            self._state["blocked"][bkey] = tombstone
            self._state["tombstones"] = [item for item in self._state["tombstones"] if item["id"] != bkey]
            self._state["tombstones"].append(tombstone)
            self._state["reset_stamps"][bkey] = max(int(now_ts), int(self._state["reset_stamps"].get(bkey, 0)))

            # Remove matching entries from unigrams, short_unigrams, demoted, pinned, scene_unigrams, typos, and bigrams
            for store_name in ("unigrams", "typos"):
                store = self._state[store_name]
                to_del = [
                    k for k, v in store.items()
                    if v.get("text") == t and v.get("source") not in ("user", "pinned")
                    and (not c or c in (v.get("code"), v.get("wrong_code"), v.get("right_code")))
                ]
                for k in to_del:
                    store.pop(k, None)
            for store_name in ("short_unigrams", "demoted", "skips"):
                store = self._state[store_name]
                for k, v in list(store.items()):
                    if v.get("text") == t and (not c or v.get("code") == c):
                        store.pop(k, None)
            for cat_bucket in self._state["scene_unigrams"].values():
                for k, v in list(cat_bucket.items()):
                    if v.get("text") == t and (not c or v.get("code") == c):
                        cat_bucket.pop(k, None)

            if not c:
                bigrams = self._state["bigrams"]
                for key, pair in list(bigrams.items()):
                    if t in (pair["prev"], pair["next"], pair["prev"] + pair["next"]):
                        del bigrams[key]
                ngrams = self._state["context_ngrams"]
                for key, pair in list(ngrams.items()):
                    if t in (pair["prev"], pair["next"]):
                        del ngrams[key]
                for key, pattern in list(self._state["typo_patterns"].items()):
                    if t in pattern.get("examples", []):
                        self._state["typo_patterns"].pop(key)

            if save:
                self._bump_version_locked(now_ts)
                self._save_locked()
            return True

    def _prune_locked(self, now: float) -> None:
        # Prune unigrams
        unigrams = self._state["unigrams"]
        if len(unigrams) > _MAX_UNIGRAMS:
            ordered = sorted(
                unigrams.items(),
                key=lambda kv: _decay(float(kv[1].get("score", 0.0)), float(kv[1].get("last_ts", now)), now),
                reverse=True,
            )
            self._state["unigrams"] = dict(ordered[:_MAX_UNIGRAMS])

        # Prune bigrams
        bigrams = self._state["bigrams"]
        if len(bigrams) > _MAX_BIGRAMS:
            ordered = sorted(
                bigrams.items(),
                key=lambda kv: _decay(float(kv[1].get("score", 0.0)), float(kv[1].get("last_ts", now)), now),
                reverse=True,
            )
            self._state["bigrams"] = dict(ordered[:_MAX_BIGRAMS])

        # Prune typos
        typos = self._state["typos"]
        if len(typos) > _MAX_TYPOS:
            ordered = sorted(
                typos.items(),
                key=lambda kv: _decay(float(kv[1].get("score", 0.0)), float(kv[1].get("last_ts", now)), now),
                reverse=True,
            )
            self._state["typos"] = dict(ordered[:_MAX_TYPOS])

        # Prune short_unigrams (24h half-life, drop < 0.15, cap 2000)
        short_unigrams = self._state["short_unigrams"]
        alive_short = [
            (k, v, _decay(float(v.get("score", 0.0)), float(v.get("last_ts", now)), now, half_life=_SHORT_HALF_LIFE_SECONDS))
            for k, v in short_unigrams.items()
        ]
        alive_short = [(k, v, sc) for k, v, sc in alive_short if sc >= 0.15]
        if len(alive_short) > _MAX_SHORT_UNIGRAMS:
            alive_short.sort(key=lambda row: -row[2])
            alive_short = alive_short[:_MAX_SHORT_UNIGRAMS]
        self._state["short_unigrams"] = {k: v for k, v, _ in alive_short}

        # Prune demoted (14d half-life, drop < 0.15, cap 3000)
        demoted = self._state["demoted"]
        alive_demoted = [
            (k, v, _decay(float(v.get("penalty", 0.0)), float(v.get("last_ts", now)), now, half_life=_DEMOTE_HALF_LIFE_SECONDS))
            for k, v in demoted.items()
        ]
        alive_demoted = [(k, v, pen) for k, v, pen in alive_demoted if pen >= 0.15]
        if len(alive_demoted) > _MAX_DEMOTED:
            alive_demoted.sort(key=lambda row: -row[2])
            alive_demoted = alive_demoted[:_MAX_DEMOTED]
        self._state["demoted"] = {k: v for k, v, _ in alive_demoted}

        # Prune skips
        skips = self._state["skips"]
        if len(skips) > _MAX_SKIPS:
            ordered = sorted(skips.items(), key=lambda kv: float(kv[1].get("last_ts", 0)), reverse=True)
            self._state["skips"] = dict(ordered[:_MAX_SKIPS])

        # Prune context_ngrams
        ngrams = self._state["context_ngrams"]
        if len(ngrams) > _MAX_CONTEXT_NGRAMS:
            ordered = sorted(
                ngrams.items(),
                key=lambda kv: _decay(float(kv[1].get("score", 0.0)), float(kv[1].get("last_ts", now)), now),
                reverse=True,
            )
            self._state["context_ngrams"] = dict(ordered[:_MAX_CONTEXT_NGRAMS])

        # Prune scene_unigrams (max 500 per category)
        for cat, bucket in list(self._state["scene_unigrams"].items()):
            if len(bucket) > _MAX_SCENE_PER_CATEGORY:
                ordered = sorted(
                    bucket.items(),
                    key=lambda kv: _decay(float(kv[1].get("score", 0.0)), float(kv[1].get("last_ts", now)), now),
                    reverse=True,
                )
                self._state["scene_unigrams"][cat] = dict(ordered[:_MAX_SCENE_PER_CATEGORY])

        # Prune reset_stamps (90d TTL, max 5000)
        cutoff = now - LEARNING_TOMBSTONE_TTL
        stamps = {k: v for k, v in self._state["reset_stamps"].items() if float(v) > cutoff}
        if len(stamps) > _MAX_RESET_STAMPS:
            ordered = sorted(stamps.items(), key=lambda kv: int(kv[1]), reverse=True)
            stamps = dict(ordered[:_MAX_RESET_STAMPS])
        self._state["reset_stamps"] = stamps

    def _remove_blocks_locked(self, keys: List[str]) -> bool:
        if not keys:
            return False
        blocked = self._state["blocked"]
        for key in keys:
            del blocked[key]
        self._state["tombstones"] = [item for item in self._state["tombstones"] if item["id"] in blocked]
        if self._on_lexicon_unblock:
            remaining = {key.rpartition("\t")[2]: {} for key in keys}
            for key, item in blocked.items():
                code, _, text = key.rpartition("\t")
                if text in remaining:
                    remaining[text][code] = item["deleted_at"] + LEARNING_TOMBSTONE_TTL
            for term, guards in remaining.items():
                self._on_lexicon_unblock(term, guards)
        return True

    def _expire_tombstones_locked(self, now: float) -> bool:
        cutoff = now - LEARNING_TOMBSTONE_TTL
        removed_blocks = self._remove_blocks_locked([
            key for key, item in self._state["blocked"].items() if item.get("deleted_at", 0) <= cutoff
        ])
        stamps = self._state.get("reset_stamps", {})
        expired_stamps = [k for k, ts in stamps.items() if float(ts) <= cutoff]
        for k in expired_stamps:
            stamps.pop(k, None)
        return removed_blocks or bool(expired_stamps)

    def unblock_item(self, code: str, text: str) -> bool:
        if not isinstance(code, str) or not isinstance(text, str) or re.search(r"[\t\r\n]", text):
            raise ValueError("无效的 code 或 text")
        code, text = code.strip().lower().replace(" ", ""), text.strip()
        if not 0 < len(text) <= 120 or (code and not _VALID_CODE_RE.fullmatch(code)):
            raise ValueError("无效的 code 或 text")
        key = f"{code}\t{text}" if code else text
        with self._lock:
            if key not in self._state["blocked"]:
                return False
            self._remove_blocks_locked([key])
            self._bump_version_locked(time.time())
            self._save_locked()
            return True

    def overview(self) -> Dict[str, Any]:
        now = time.time()
        with self._lock:
            if self._expire_tombstones_locked(now):
                self._bump_version_locked(now)
                self._save_locked()
            items = []
            for bucket, kind in (("unigrams", "word"), ("bigrams", "context"), ("typos", "typo")):
                for entry in self._state[bucket].values():
                    text = entry.get("text") or entry["next"]
                    code = entry.get("code") or entry.get("wrong_code", "")
                    if self._is_blocked_locked(code, text):
                        continue
                    row = {
                        "kind": kind, "code": code, "text": text, "count": entry["count"],
                        "score": round(_decay(entry["score"], entry["last_ts"], now), 4),
                        "last_ts": int(entry["last_ts"]), "source": entry.get("source", "commit_learned"),
                    }
                    if kind == "word":
                        row["pinned"] = self._is_pinned_locked(code, text)
                    if kind == "context":
                        row["previous"] = entry["prev"]
                    items.append(row)
            for entry in self._state.get("demoted", {}).values():
                code = entry.get("code", "")
                text = entry.get("text", "")
                if self._is_blocked_locked(code, text) or self._is_pinned_locked(code, text):
                    continue
                penalty = round(_decay(float(entry.get("penalty", 0.0)), float(entry.get("last_ts", now)), now, half_life=_DEMOTE_HALF_LIFE_SECONDS), 4)
                if penalty < 0.3:
                    continue
                items.append({
                    "kind": "demoted", "code": code, "text": text, "count": int(entry.get("count", 1)),
                    "score": penalty, "penalty": penalty,
                    "last_ts": int(entry.get("last_ts", now)), "source": entry.get("source", "user_demote"),
                })
            for key, block in self._state["blocked"].items():
                if key.startswith("ctx\t"):
                    _, prev_p, next_t = key.split("\t", 2)
                    items.append({"kind": "blocked", "code": "", "previous": prev_p, "text": next_t, "id": key,
                                  "last_ts": block["deleted_at"], "expires_at": block["deleted_at"] + LEARNING_TOMBSTONE_TTL})
                else:
                    code, _, text = key.rpartition("\t")
                    items.append({"kind": "blocked", "code": code, "text": text, "last_ts": block["deleted_at"],
                                  "expires_at": block["deleted_at"] + LEARNING_TOMBSTONE_TTL})
            devices = [{"id": key, "last_ts": ts} for key, ts in self._state["devices"].items()]
            items.sort(key=lambda row: -row["last_ts"])
            devices.sort(key=lambda row: -row["last_ts"])
            return {"items": items, "devices": devices}

    @staticmethod
    def _rime_pinyin_for_term(term: str, code: str) -> str:
        clean = compact_pinyin(code)
        if not clean:
            return ""
        if len(term) <= 1:
            return clean
        aligned = _aligned_syllables(clean, len(term))
        if aligned:
            return " ".join(aligned)
        segmented = segment_pinyin_syllables(clean)
        if segmented and len(segmented) == len(term):
            return " ".join(segmented)
        return clean

    def _build_rime_user_dict_yaml_locked(self, now: float, version: int, existing_yaml: str) -> str:
        # Start from lexicon_sync export if provided, then merge learned unigrams & typo shortcuts
        base_lines: Dict[Tuple[str, str], int] = {}
        for line in existing_yaml.partition("\n...\n")[2].splitlines():
            parts = line.split("\t")
            if len(parts) >= 2 and not line.startswith("#"):
                term, py = parts[0].strip(), parts[1].strip()
                wt = int(parts[2]) if len(parts) >= 3 and parts[2].isdigit() else 100
                if term and py:
                    base_lines[(term, py)] = max(base_lines.get((term, py), 0), wt)

        # Existing dictionary entries retain their explicitly chosen spelling.
        existing_readings = {term: compact_pinyin(py) for term, py in base_lines}

        # Export all non-blocked personal unigrams with gradient Rime weights and proper syllable spacing
        for item in self._state["unigrams"].values():
            score = _decay(float(item.get("score", 0.0)), float(item.get("last_ts", now)), now)
            is_explicit_pin = item.get("source") in ("user", "pinned")
            if score <= 0.1 and not is_explicit_pin:
                continue
            term = item["text"]
            code = item["code"]
            if self._is_blocked_locked(code, term):
                continue
            if not is_explicit_pin and existing_readings.get(term, code) != code:
                continue
            rime_code = (self._rime_pinyin_for_term(term, code) if is_explicit_pin
                         else learned_pinyin(term, code))
            if not rime_code:
                continue
            is_strong = (
                is_explicit_pin
                or int(item.get("non_top1_count", 0)) >= 1
                or score >= 1.5
            )
            if is_strong:
                wt = min(60000, max(5000, int(score * 3000)))
            else:
                wt = min(4000, max(800, int(score * 1500)))
            base_lines[(term, rime_code)] = max(base_lines.get((term, rime_code), 0), wt)

        # Export all non-blocked QWERTY-validated direct typo shortcuts (e.g. 主机地址 -> zhujidizhu)
        for item in self._state["typos"].values():
            score = _decay(float(item.get("score", 0.0)), float(item.get("last_ts", now)), now)
            if int(item.get("count", 0)) < 1 or score < 0.5:
                continue
            term = item["text"]
            wcode = item["wrong_code"]
            if self._is_blocked_locked(wcode, term):
                continue
            wt = min(30000, max(3000, int(score * 2500)))
            base_lines[(term, wcode)] = max(base_lines.get((term, wcode), 0), wt)

        header = [
            "# Rime dictionary — TypeFlow Continuous Learning + Cross-Device User Dict",
            "# encoding: utf-8",
            "---",
            "name: typeflow_user",
            f'version: "v{version}"',
            "sort: by_weight",
            "...",
        ]
        sorted_entries = sorted(base_lines.items(), key=lambda kv: (-kv[1], kv[0][0], kv[0][1]))
        body = [
            f"{term}\t{code}\t{wt}" for (term, code), wt in sorted_entries
            if not self._is_blocked_locked(compact_pinyin(code), term)
        ]
        return "\n".join(header + body) + "\n"

    def _build_rime_typo_custom_yaml_locked(self) -> str:
        """
        从高频手滑模式中自动生成受控的 Rime speller/algebra 容错补丁（最多 12 条）。
        """
        candidates = []
        for pitem in self._state.get("typo_patterns", {}).values():
            count = int(pitem.get("count", 0))
            examples = pitem.get("examples") or []
            # Require >= 4 occurrences across >= 2 distinct words to avoid overfitting
            if count >= 4 and len(examples) >= 2:
                candidates.append((count, str(pitem.get("pattern", ""))))

        candidates.sort(key=lambda x: -x[0])
        rules: List[str] = []
        for _, pat in candidates[:_MAX_TYPO_RULES]:
            if pat.startswith("seg:") and "->" in pat:
                src, dst = pat[4:].split("->", 1)
                if len(src) >= 2 and len(dst) >= 2 and src.isalpha() and dst.isalpha():
                    rules.append(f"    - derive/{src}$/{dst}/")
            elif pat.startswith("swap:") and "->" in pat:
                src, dst = pat[5:].split("->", 1)
                if len(src) == 2 and len(dst) == 2 and src.isalpha() and dst.isalpha():
                    rules.append(f"    - derive/{src}/{dst}/")

        lines = [
            "# TypeFlow Auto-Learned Personal Typo Patch (speller/algebra)",
            "# encoding: utf-8",
            "patch:",
        ]
        if rules:
            lines.append("  speller/algebra/+:")
            lines.extend(rules)
        else:
            lines.append("  # 暂无达到高置信度阈值的个人手滑抽象规则")
        return "\n".join(lines) + "\n"

    def _append_derived_locked(
        self, now: float, boosts: Dict[str, List[List[Any]]], custom_terms: List[str], existing_yaml: str,
    ) -> List[Tuple[str, str]]:
        # Only original selections can supply readings. Never feed an inferred phrase
        # back into this pass, the persistent lexicon, or Rime's dictionary.
        blocked = self._state["blocked"]
        pairs = []
        needed = set()
        for pair in self._state["bigrams"].values():
            left, right = pair["prev"], pair["next"]
            term = left + right
            last_ts = float(pair.get("last_ts", 0))
            if (pair.get("count", 0) < 3 or not 3 <= len(term) <= 6 or now - last_ts > _HALF_LIFE_SECONDS
                    or left in blocked or right in blocked or term in blocked):
                continue
            score = _decay(float(pair.get("score", 0)), last_ts, now)
            if score >= 2.4:
                pairs.append((score, left, right))
                needed.update((left, right))
        if not pairs:
            return []

        # A conflicting manual entry makes the component ambiguous. A dictionary
        # entry alone is never proof that a user selected this reading.
        dictionary = {}
        for line in existing_yaml.partition("\n...\n")[2].splitlines():
            parts = line.split("\t")
            if len(parts) >= 2:
                dictionary[parts[0]] = compact_pinyin(parts[1])
        selected = set(dictionary)
        targets = {left + right for _, left, right in pairs}
        readings = {}
        for item in self._state["unigrams"].values():
            text, code = item["text"], item["code"]
            if self._is_blocked_locked(code, text):
                continue
            if text in targets and (item.get("source") in ("user", "pinned") or learned_pinyin(text, code)):
                # Choosing the phrase by abbreviation still needs the full reading
                # on other devices. Only an actual full reading supersedes it.
                selected.add(text)
            if text not in needed or not learned_pinyin(text, code):
                continue
            if item.get("source") not in ("user", "pinned") and _decay(
                float(item.get("score", 0)), float(item.get("last_ts", 0)), now
            ) < 0.4:
                continue
            if dictionary.get(text, code) != code or readings.get(text, code) != code:
                readings[text] = None
            else:
                readings[text] = code

        candidates = {}
        for score, left, right in pairs:
            term = left + right
            if term in selected or not readings.get(left) or not readings.get(right):
                continue
            code = readings[left] + readings[right]
            if (self._is_blocked_locked(code, term) or not _VALID_CODE_RE.fullmatch(code) or not learned_pinyin(term, code)
                    or privacy_redactor.is_event_sensitive(
                        {"prev_text": left, "text": right, "code": code}, custom_terms=custom_terms,
                    )[0]):
                continue
            codes = candidates.setdefault(term, {})
            codes[code] = max(score, codes.get(code, 0))

        additions = []
        per_code = {}
        unique = [(score, code, term) for term, codes in candidates.items() if len(codes) == 1
                  for code, score in codes.items()]
        for _, code, term in sorted(unique, key=lambda row: (-row[0], row[1], row[2])):
            rows = boosts.setdefault(code, [])
            if len(rows) >= 8 or per_code.get(code, 0) >= 2:
                continue
            rows.append([term, 0.4])
            additions.append((code, term))
            per_code[code] = per_code.get(code, 0) + 1
            if len(additions) == _MAX_DERIVED_TERMS:
                break
        return additions

    def export_bundle(self, since: int = 0) -> Dict[str, Any]:
        """
        导出跨端增量同步 Bundle（含 Rime 词典、手滑补丁、上下文 Bigram 与 Unigram 偏置）。
        """
        now = time.time()
        with self._lock:
            if self._expire_tombstones_locked(now):
                self._bump_version_locked(now)
                self._save_locked()
            custom_terms = self.custom_sensitive_terms()
            check = (self._bundle_version_locked(), int(now // 60), tuple(custom_terms))
            if since > 0 and since == check[0] and self._last_export_check == check:
                return {
                    "not_modified": True,
                    "version": since,
                    "updated_at": int(self._state.get("updated_at", 0)),
                }

            lex_ver, existing_yaml = self._lexicon_exporter() if self._lexicon_exporter else (0, "")
            ver = self._bundle_version_locked(lex_ver)
            # Build context_bigrams: prev -> [[next, score], ...] (export all non-blocked with gradient score)
            grouped_bigrams: Dict[str, List[Tuple[str, float]]] = {}
            for bitem in self._state["bigrams"].values():
                if (self._is_blocked_locked("", bitem["prev"]) or self._is_blocked_locked("", bitem["next"])
                        or self._is_context_blocked_locked(bitem["prev"], bitem["next"])):
                    continue
                score = _decay(float(bitem.get("score", 0.0)), float(bitem.get("last_ts", now)), now)
                if score < 0.5:
                    continue
                grouped_bigrams.setdefault(bitem["prev"], []).append((bitem["next"], round(score, 3)))

            context_bigrams: Dict[str, List[List[Any]]] = {}
            for prev_w, pairs in grouped_bigrams.items():
                pairs.sort(key=lambda x: -x[1])
                context_bigrams[prev_w] = [[nxt, sc] for nxt, sc in pairs[:_MAX_BIGRAMS_PER_PREV]]

            # Build context_ngrams: multi-word ctx -> [[next, score], ...] (score >= 0.5, top 6)
            grouped_ngrams: Dict[str, List[Tuple[str, float]]] = {}
            for nitem in self._state.get("context_ngrams", {}).values():
                if (self._is_blocked_locked("", nitem["prev"]) or self._is_blocked_locked("", nitem["next"])
                        or self._is_context_blocked_locked(nitem["prev"], nitem["next"])):
                    continue
                score = _decay(float(nitem.get("score", 0.0)), float(nitem.get("last_ts", now)), now)
                if score < 0.5:
                    continue
                grouped_ngrams.setdefault(nitem["prev"], []).append((nitem["next"], round(score, 3)))

            context_ngrams: Dict[str, List[List[Any]]] = {}
            for ctx_w, pairs in grouped_ngrams.items():
                pairs.sort(key=lambda x: -x[1])
                context_ngrams[ctx_w] = [[nxt, sc] for nxt, sc in pairs[:6]]

            # Build unigram_boost: code -> [[text, score], ...] (export all non-blocked personal preferences)
            grouped_unigrams: Dict[str, List[Tuple[str, float]]] = {}
            grouped_mixed: Dict[str, List[Tuple[str, float]]] = {}
            for uitem in self._state["unigrams"].values():
                ucode, utext = uitem["code"], uitem["text"]
                if self._is_blocked_locked(ucode, utext):
                    continue
                is_pin = uitem.get("source") in ("user", "pinned") or self._is_pinned_locked(ucode, utext)
                score = _decay(float(uitem.get("score", 0.0)), float(uitem.get("last_ts", now)), now)
                if score > 0.1 or is_pin:
                    grouped_unigrams.setdefault(ucode, []).append((utext, round(score, 3)))
                    if not _is_pure_cjk(utext) and (is_pin or not _is_short_ascii_hijack(ucode, utext)):
                        grouped_mixed.setdefault(ucode, []).append((utext, round(score, 3)))

            unigram_boost: Dict[str, List[List[Any]]] = {}
            for code, pairs in grouped_unigrams.items():
                pairs.sort(key=lambda x: -x[1])
                unigram_boost[code] = [[txt, sc] for txt, sc in pairs[:8]]

            mixed_terms: Dict[str, List[List[Any]]] = {}
            for code, pairs in grouped_mixed.items():
                pairs.sort(key=lambda x: -x[1])
                mixed_terms[code] = [[txt, sc] for txt, sc in pairs[:6]]

            # Build short_term_unigrams: 24h half-life, score >= 0.5, top 6
            grouped_short: Dict[str, List[Tuple[str, float]]] = {}
            for sitem in self._state.get("short_unigrams", {}).values():
                scode, stext = sitem["code"], sitem["text"]
                if self._is_blocked_locked(scode, stext):
                    continue
                score = _decay(float(sitem.get("score", 0.0)), float(sitem.get("last_ts", now)), now, half_life=_SHORT_HALF_LIFE_SECONDS)
                if score >= 0.5:
                    grouped_short.setdefault(scode, []).append((stext, round(score, 3)))

            short_term_unigrams: Dict[str, List[List[Any]]] = {}
            for code, pairs in grouped_short.items():
                pairs.sort(key=lambda x: -x[1])
                short_term_unigrams[code] = [[txt, sc] for txt, sc in pairs[:6]]

            # Build scene_unigrams: category -> code -> [[text, score], ...] (score >= 0.8, top 4)
            scene_unigrams: Dict[str, Dict[str, List[List[Any]]]] = {}
            for cat, bucket in self._state.get("scene_unigrams", {}).items():
                if cat not in _ALLOWED_APP_CATEGORIES:
                    continue
                grouped_cat: Dict[str, List[Tuple[str, float]]] = {}
                for citem in bucket.values():
                    ccode, ctext = citem["code"], citem["text"]
                    if self._is_blocked_locked(ccode, ctext):
                        continue
                    score = _decay(float(citem.get("score", 0.0)), float(citem.get("last_ts", now)), now)
                    if score >= 0.8:
                        grouped_cat.setdefault(ccode, []).append((ctext, round(score, 3)))
                if grouped_cat:
                    cat_out: Dict[str, List[List[Any]]] = {}
                    for code, pairs in grouped_cat.items():
                        pairs.sort(key=lambda x: -x[1])
                        cat_out[code] = [[txt, sc] for txt, sc in pairs[:4]]
                    scene_unigrams[cat] = cat_out

            # Build pinned_unigrams: code -> text (excluding blocked or sensitive)
            pinned_unigrams: Dict[str, str] = {}
            for pcode, pitem in self._state.get("pinned", {}).items():
                ptext = str(pitem.get("text", ""))
                if not ptext or self._is_blocked_locked(pcode, ptext):
                    continue
                if privacy_redactor.is_event_sensitive({"code": pcode, "text": ptext}, custom_terms=custom_terms)[0]:
                    continue
                pinned_unigrams[pcode] = ptext

            # Build demoted_unigrams: code -> [[text, penalty], ...] (14d half-life, penalty >= 0.3, top 8)
            grouped_demoted: Dict[str, List[Tuple[str, float]]] = {}
            for ditem in self._state.get("demoted", {}).values():
                dcode, dtext = ditem["code"], ditem["text"]
                if self._is_blocked_locked(dcode, dtext) or self._is_pinned_locked(dcode, dtext):
                    continue
                pen = _decay(float(ditem.get("penalty", 0.0)), float(ditem.get("last_ts", now)), now, half_life=_DEMOTE_HALF_LIFE_SECONDS)
                if pen >= 0.3:
                    grouped_demoted.setdefault(dcode, []).append((dtext, round(pen, 3)))

            demoted_unigrams: Dict[str, List[List[Any]]] = {}
            for code, pairs in grouped_demoted.items():
                pairs.sort(key=lambda x: -x[1])
                demoted_unigrams[code] = [[txt, pen] for txt, pen in pairs[:8]]

            additions = self._append_derived_locked(now, unigram_boost, custom_terms, existing_yaml)
            speculative_unigrams: Dict[str, List[str]] = {}
            for scode, sterm in additions:
                if f"{scode}\t{sterm}" not in self._state["unigrams"]:
                    speculative_unigrams.setdefault(scode, []).append(sterm)
            # Expiry and changes to privacy settings can retract suggestions without
            # an incoming event. Persist only a fingerprint for incremental sync.
            digest = hashlib.sha256(json.dumps(additions).encode()).hexdigest()
            previous = self._state.get("derived_digest")
            if digest != previous and (previous or self._upgrade_derived or any(
                pair.get("count", 0) >= 3 for pair in self._state["bigrams"].values()
            )):
                # A normal ingest already advanced the revision. Advance it once for
                # legacy clients, or when only decay/privacy has changed the result.
                same_revision = self._last_export_check is None or self._last_export_check[0] == ver
                if self._upgrade_derived or (previous and same_revision):
                    self._bump_version_locked(now)
                    ver = self._bundle_version_locked(lex_ver)
                self._state["derived_digest"] = digest
                self._save_locked()
                self._upgrade_derived = False
            self._last_export_check = (ver, check[1], check[2])
            if since > 0 and since == ver:
                return {"not_modified": True, "version": since, "updated_at": int(self._state.get("updated_at", 0))}

            deleted_ids = [t["id"] for t in self._state.get("tombstones", [])]

            return {
                "not_modified": False,
                "version": ver,
                "updated_at": int(self._state.get("updated_at", 0)),
                "rime_user_dict_yaml": self._build_rime_user_dict_yaml_locked(now, ver, existing_yaml),
                "rime_typo_custom_yaml": self._build_rime_typo_custom_yaml_locked(),
                "context_bigrams": context_bigrams,
                "context_ngrams": context_ngrams,
                "unigram_boost": unigram_boost,
                "short_term_unigrams": short_term_unigrams,
                "scene_unigrams": scene_unigrams,
                "mixed_terms": mixed_terms,
                "pinned_unigrams": pinned_unigrams,
                "speculative_unigrams": speculative_unigrams,
                "demoted_unigrams": demoted_unigrams,
                "reset_stamps": dict(self._state.get("reset_stamps", {})),
                "deleted_ids": deleted_ids,
                "tombstones": self._state["tombstones"].copy(),
                "stats": {
                    "unigram_count": len(self._state["unigrams"]),
                    "bigram_count": len(self._state["bigrams"]),
                    "typo_count": len(self._state["typos"]),
                    "typo_pattern_count": len(self._state["typo_patterns"]),
                    "blocked_count": len(self._state["blocked"]),
                    "pinned_count": len(self._state.get("pinned", {})),
                    "demoted_count": len(self._state.get("demoted", {})),
                    "short_unigram_count": len(self._state.get("short_unigrams", {})),
                    "context_ngram_count": len(self._state.get("context_ngrams", {})),
                },
            }
