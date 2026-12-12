#!/usr/bin/env python3
"""Background transform logging, rule-based quality checks, and accuracy stats.

Zero third-party dependencies (Python 3.9+ stdlib only).
All file I/O uses explicit UTF-8 encoding, threading.Lock, and atomic os.replace
for cross-platform safety on Windows / macOS / Linux.
"""

from __future__ import annotations

import datetime
import json
import os
import queue
import re
import sqlite3
import sys
import threading
import time
import uuid
from collections import defaultdict, deque
from contextlib import closing
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Tuple

VALID_OUTCOMES = frozenset({"accepted_first", "accepted_other", "reverted", "cancelled"})
APP_CATEGORIES = frozenset({"chat", "document", "code", "browser", "other"})
_CLIENT_TIMING_FIELDS = ("request_sent_ms", "first_token_ms", "committed_ms")
_SERVER_LATENCY_FIELDS = ("first_token_ms", "total_ms")
_CLIENT_LATENCY_SEGMENTS = (
    "trigger_to_request",
    "request_to_first_token",
    "first_token_to_commit",
    "trigger_to_commit",
)

_LATIN_RUN_RE = re.compile(r"[A-Za-z]{5,}")
_FORMAT_LIST_RE = re.compile(r"^\s*(?:[1-4][\.\)、]\s+|-\s+)")
_PURE_LATIN_RE = re.compile(r"^[a-zA-Z\s',.?!-]+$")
_URL_OR_PATH_RE = re.compile(r"(?:https?://|www\.|[A-Za-z0-9_]+\.[A-Za-z]{2,}|[/\\])")
_CODE_IDENT_RE = re.compile(r"(?:[a-z][A-Z]|_[a-zA-Z0-9]|-[a-zA-Z0-9])")


def generate_request_id(now_ts: Optional[float] = None) -> str:
    ts = now_ts if now_ts is not None else time.time()
    stamp = time.strftime("%Y%m%d_%H%M%S", time.localtime(ts))
    return f"tf_{stamp}_{uuid.uuid4().hex[:8]}"


def atomic_replace(src: Path, dst: Path, retries: int = 5) -> None:
    """Atomically replace dst with src, retrying briefly for Windows PermissionError."""
    delay = 0.02
    for attempt in range(retries):
        try:
            os.replace(src, dst)
            return
        except PermissionError:
            if attempt == retries - 1:
                raise
            time.sleep(delay)
            delay *= 2


def atomic_write_text(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = path.parent / f".{path.name}.{os.getpid()}.{threading.get_ident()}.tmp"
    try:
        with tmp_path.open("w", encoding="utf-8", newline="\n") as f:
            f.write(content)
            f.flush()
            os.fsync(f.fileno())
        atomic_replace(tmp_path, path)
    finally:
        if tmp_path.exists():
            try:
                tmp_path.unlink()
            except OSError:
                pass


def known_receipts(data_dir: Path, pending: List[str], candidates: List[str]) -> set[str]:
    """Look up opaque receipt keys under the owning store's lock.

    The latest batch is saved atomically with its effects in the store's JSON.
    Archive it *before* replacing that batch, so a restart at either boundary
    cannot lose receipts or mark uncommitted work as done. Only the index grows.
    """
    if not candidates:
        return set()
    path = data_dir / "learning_receipts.sqlite3"
    if not pending and not path.exists():
        return set()
    with closing(sqlite3.connect(path)) as db, db:
        db.execute("CREATE TABLE IF NOT EXISTS receipts (id TEXT PRIMARY KEY) WITHOUT ROWID")
        db.executemany("INSERT OR IGNORE INTO receipts VALUES (?)", ((key,) for key in pending))
        return {key for key in candidates
                if db.execute("SELECT 1 FROM receipts WHERE id = ?", (key,)).fetchone()}


def evaluate_quality_flags(
    action: str,
    original_input: str,
    raw_output: str,
    candidates: List[str],
    options: Dict[str, Any],
) -> List[str]:
    """Run millisecond-level local rule checks on a completed transform."""
    flags: List[str] = []
    primary = candidates[0] if candidates else ""
    orig_stripped = original_input.strip()
    raw_stripped = raw_output.strip()

    # 1. format_violation
    format_bad = False
    if raw_stripped:
        first_line = raw_stripped.replace("\r\n", "\n").split("\n", 1)[0].strip()
        if first_line.startswith("```") or "**" in raw_stripped:
            format_bad = True
        elif (
            action == "convert"
            and not orig_stripped.startswith("1.")
            and _FORMAT_LIST_RE.match(first_line)
        ):
            format_bad = True
        elif (
            len(first_line) >= 2
            and (
                (first_line[0] == '"' and first_line[-1] == '"')
                or (first_line[0] == "“" and first_line[-1] == "”")
            )
            and not (orig_stripped.startswith('"') or orig_stripped.startswith("“"))
        ):
            format_bad = True
        else:
            suppress_period = bool(options.get("suppress_trailing_period", True))
            if suppress_period and not (orig_stripped.endswith("。") or orig_stripped.endswith(".")):
                if first_line.endswith("。"):
                    format_bad = True
    if format_bad:
        flags.append("format_violation")

    if action != "convert" or not primary:
        return flags

    protected_lower = {
        str(t).strip().lower()
        for t in (options.get("protected_terms") or [])
        if str(t).strip()
    }

    # 2. unconverted_pinyin: pure pinyin input leaving long lowercase Latin runs
    if (
        _PURE_LATIN_RE.match(orig_stripped)
        and not _URL_OR_PATH_RE.search(orig_stripped)
        and not _CODE_IDENT_RE.search(orig_stripped)
    ):
        for match in _LATIN_RUN_RE.finditer(primary):
            token = match.group(0)
            if token.islower() and token not in protected_lower:
                flags.append("unconverted_pinyin")
                break

    # 3. length_anomaly: output abnormally bloated or truncated vs pinyin length
    ascii_letters = sum(1 for ch in orig_stripped if "a" <= ch.lower() <= "z")
    if ascii_letters >= 6 and _PURE_LATIN_RE.match(orig_stripped):
        out_len = len(primary)
        if out_len > max(16, int(ascii_letters * 1.5)):
            flags.append("length_anomaly")
        elif ascii_letters >= 8 and out_len <= 1:
            flags.append("length_anomaly")

    return flags


def _length_bucket(text: str) -> str:
    n = len(text.strip())
    if n <= 8:
        return "short_1_8"
    if n <= 20:
        return "medium_9_20"
    return "long_21_plus"


def _compute_rate(num: int, den: int) -> Optional[float]:
    if den <= 0:
        return None
    return round(num / den, 4)


def normalize_app_category(value: Any) -> str:
    category = value.strip().lower() if isinstance(value, str) else ""
    return category if category in APP_CATEGORIES else "unknown"


def parse_client_timing(raw: Any) -> Optional[Dict[str, int]]:
    if not isinstance(raw, dict):
        return None
    values = [raw.get(field) for field in _CLIENT_TIMING_FIELDS]
    if any(type(value) is not int or value < 0 for value in values):
        return None
    if values != sorted(values):
        return None
    return dict(zip(_CLIENT_TIMING_FIELDS, values))


def _latency_percentiles(samples: List[int]) -> Tuple[Optional[int], Optional[int]]:
    """Use nearest-rank percentiles, including integer zero-duration samples."""
    if not samples:
        return None, None
    ordered = sorted(samples)
    count = len(ordered)
    return ordered[(count + 1) // 2 - 1], ordered[(count * 95 + 99) // 100 - 1]


class TransformLogger:
    """Thread-safe, non-blocking JSONL transform logger with retention & stats."""

    def __init__(
        self,
        data_dir: Path,
        config_getter: Callable[[], Dict[str, Any]],
        on_feedback: Optional[Callable[[Dict[str, Any]], None]] = None,
    ) -> None:
        self._data_dir = Path(data_dir)
        self._config_getter = config_getter
        self._on_feedback = on_feedback
        self._file_lock = threading.Lock()
        self._queue: "queue.Queue[Optional[Tuple[str, Dict[str, Any]]]]" = queue.Queue(maxsize=4096)
        self._writes_since_maintenance = 0
        self._closed = False
        self._worker = threading.Thread(
            target=self._worker_loop,
            name="typeflow-log-worker",
            daemon=True,
        )
        self._worker.start()

    @property
    def log_path(self) -> Path:
        return self._data_dir / "logs" / "transforms.jsonl"

    def update_data_dir(self, data_dir: Path) -> None:
        with self._file_lock:
            self._data_dir = Path(data_dir)

    def _logging_cfg(self) -> Dict[str, Any]:
        cfg = self._config_getter() or {}
        raw = cfg.get("logging")
        if not isinstance(raw, dict):
            raw = {}
        return {
            "enabled": bool(raw.get("enabled", True)),
            "retention_days": max(1, int(raw.get("retention_days", 30))),
            "max_file_mb": max(1.0, float(raw.get("max_file_mb", 20))),
        }

    def is_enabled(self) -> bool:
        try:
            return bool(self._logging_cfg().get("enabled", True))
        except Exception:
            return True

    def enqueue_transform(
        self,
        *,
        request_id: str,
        ts: int,
        client: str,
        profile_id: str,
        action: str,
        original_input: str,
        raw_output: str,
        candidates: List[str],
        options: Dict[str, Any],
        first_token_ms: int,
        total_ms: int,
        injected_memory: Optional[List[str]] = None,
        model: str = "",
        app_category: str = "unknown",
    ) -> None:
        if not self.is_enabled():
            return
        item = {
            "request_id": request_id,
            "ts": ts,
            "client": client,
            "profile_id": profile_id,
            "model": model,
            "app_category": app_category,
            "action": action,
            "input": original_input,
            "raw_output": raw_output,
            "candidates": candidates,
            "options": options,
            "first_token_ms": first_token_ms,
            "total_ms": total_ms,
            "injected_memory": list(injected_memory or []),
        }
        try:
            self._queue.put_nowait(("transform", item))
        except queue.Full:
            sys.stderr.write("[TypeFlowHost] Warning: transform log queue full, dropping record\n")

    def enqueue_feedback(self, feedback: Dict[str, Any]) -> None:
        if self._on_feedback is not None and feedback.get("outcome") is not None:
            try:
                self._queue.put_nowait(("feedback_hook", dict(feedback)))
            except queue.Full:
                pass
        if not self.is_enabled():
            return
        try:
            self._queue.put_nowait(("feedback", dict(feedback)))
        except queue.Full:
            sys.stderr.write("[TypeFlowHost] Warning: feedback log queue full, dropping record\n")

    def flush(self, timeout: float = 2.0) -> None:
        """Wait until queued background tasks have been processed (useful in tests)."""
        done_event = threading.Event()
        try:
            self._queue.put(("barrier", {"event": done_event}), timeout=timeout)
            done_event.wait(timeout=timeout)
        except queue.Full:
            pass

    def close(self) -> None:
        if self._closed:
            return
        self._closed = True
        try:
            self._queue.put_nowait(None)
        except queue.Full:
            pass
        self._worker.join(timeout=2.0)

    def _worker_loop(self) -> None:
        while True:
            item = self._queue.get()
            if item is None:
                self._queue.task_done()
                break
            kind, payload = item
            try:
                if kind == "barrier":
                    payload["event"].set()
                elif kind == "transform":
                    self._process_transform(payload)
                elif kind == "feedback":
                    self._process_feedback(payload)
                elif kind == "feedback_hook":
                    if self._on_feedback is not None:
                        self._on_feedback(payload)
            except Exception as e:
                sys.stderr.write(f"[TypeFlowHost] Warning: background log worker error: {e}\n")
            finally:
                self._queue.task_done()

    def _process_transform(self, payload: Dict[str, Any]) -> None:
        quality_flags = evaluate_quality_flags(
            action=str(payload.get("action", "convert")),
            original_input=str(payload.get("input", "")),
            raw_output=str(payload.get("raw_output", "")),
            candidates=list(payload.get("candidates") or []),
            options=dict(payload.get("options") or {}),
        )
        record = {
            "event": "transform",
            "request_id": payload["request_id"],
            "ts": payload["ts"],
            "client": payload.get("client", "unknown"),
            "profile_id": payload.get("profile_id", ""),
            "model": payload.get("model", ""),
            "app_category": payload["app_category"],
            "action": payload.get("action", "convert"),
            "input": payload.get("input", ""),
            "candidates": payload.get("candidates", []),
            "first_token_ms": payload.get("first_token_ms", 0),
            "total_ms": payload.get("total_ms", 0),
            "injected_memory": payload.get("injected_memory", []),
            "quality_flags": quality_flags,
            "outcome": None,
            "selected_index": None,
        }
        self._append_record(record)

    def _process_feedback(self, payload: Dict[str, Any]) -> None:
        record = {
            "event": "feedback",
            "request_id": payload["request_id"],
            "ts": int(payload.get("ts") or time.time()),
        }
        if payload.get("outcome") is not None:
            record["outcome"] = payload["outcome"]
            record["selected_index"] = payload.get("selected_index")
        if payload.get("timing") is not None:
            record["timing"] = payload["timing"]
        self._append_record(record)

    def _append_record(self, record: Dict[str, Any]) -> None:
        line = json.dumps(record, ensure_ascii=False) + "\n"
        cfg = self._logging_cfg()
        with self._file_lock:
            path = self.log_path
            try:
                path.parent.mkdir(parents=True, exist_ok=True)
                with path.open("a", encoding="utf-8", newline="\n") as f:
                    f.write(line)
                self._writes_since_maintenance += 1
                self._maybe_rotate_locked(path, cfg)
            except OSError as e:
                sys.stderr.write(f"[TypeFlowHost] Warning: failed to write transform log: {e}\n")

    def _maybe_rotate_locked(self, path: Path, cfg: Dict[str, Any]) -> None:
        max_bytes = int(cfg["max_file_mb"] * 1024 * 1024)
        try:
            size = path.stat().st_size
        except OSError:
            return
        if size <= max_bytes and self._writes_since_maintenance < 200:
            return
        self._writes_since_maintenance = 0

        cutoff_ts = int(time.time()) - cfg["retention_days"] * 86400
        kept_lines: List[str] = []
        total_bytes = 0
        try:
            with path.open("r", encoding="utf-8", errors="replace") as f:
                for raw in f:
                    raw_s = raw.strip()
                    if not raw_s:
                        continue
                    try:
                        obj = json.loads(raw_s)
                    except json.JSONDecodeError:
                        continue
                    ts = int(obj.get("ts") or 0)
                    if ts >= cutoff_ts:
                        line_out = raw_s + "\n"
                        kept_lines.append(line_out)
                        total_bytes += len(line_out.encode("utf-8"))
        except OSError:
            return

        # If still over max_bytes, trim oldest lines down to 80% of cap
        if total_bytes > max_bytes:
            target_bytes = int(max_bytes * 0.8)
            trimmed: deque[str] = deque()
            acc = 0
            for line_out in reversed(kept_lines):
                b = len(line_out.encode("utf-8"))
                if acc + b > target_bytes and trimmed:
                    break
                trimmed.appendleft(line_out)
                acc += b
            kept_lines = list(trimmed)

        try:
            atomic_write_text(path, "".join(kept_lines))
        except OSError as e:
            sys.stderr.write(f"[TypeFlowHost] Warning: failed to rotate transform log: {e}\n")

    def clear_logs(self) -> None:
        self.flush(timeout=1.0)
        with self._file_lock:
            path = self.log_path
            try:
                if path.exists():
                    atomic_write_text(path, "")
            except OSError as e:
                sys.stderr.write(f"[TypeFlowHost] Warning: failed to clear transform log: {e}\n")

    def _iter_merged_records(
        self,
        since_ts: Optional[int] = None,
    ) -> List[Dict[str, Any]]:
        """Stream JSONL line-by-line and merge feedback records onto transform records."""
        transforms: List[Dict[str, Any]] = []
        by_id: Dict[str, Dict[str, Any]] = {}
        feedback_by_id: Dict[str, Dict[str, Any]] = {}

        with self._file_lock:
            path = self.log_path
            if not path.exists():
                return transforms
            try:
                with path.open("r", encoding="utf-8", errors="replace") as f:
                    for raw in f:
                        line = raw.strip()
                        if not line:
                            continue
                        try:
                            obj = json.loads(line)
                        except json.JSONDecodeError:
                            continue
                        if not isinstance(obj, dict):
                            continue
                        event = obj.get("event")
                        req_id = obj.get("request_id")
                        if event == "feedback":
                            if isinstance(req_id, str) and req_id:
                                feedback = feedback_by_id.setdefault(req_id, {})
                                if obj.get("outcome") is not None:
                                    feedback["outcome"] = obj["outcome"]
                                    feedback["selected_index"] = obj.get("selected_index")
                                timing = parse_client_timing(obj.get("timing"))
                                if timing is not None:
                                    feedback["timing"] = timing
                        else:
                            ts = int(obj.get("ts") or 0)
                            if since_ts is not None and ts < since_ts:
                                continue
                            rec = dict(obj)
                            rec.pop("event", None)
                            transforms.append(rec)
                            if isinstance(req_id, str) and req_id:
                                by_id[req_id] = rec
            except OSError as e:
                sys.stderr.write(f"[TypeFlowHost] Warning: failed to read transform log: {e}\n")
                return []

        for req_id, fb in feedback_by_id.items():
            rec = by_id.get(req_id)
            if rec is not None:
                rec.update(fb)

        return transforms

    def get_logs(self, limit: int = 50, only_failed: bool = False) -> List[Dict[str, Any]]:
        limit = max(1, min(500, int(limit)))
        transforms = self._iter_merged_records(since_ts=None)
        out: List[Dict[str, Any]] = []
        for rec in reversed(transforms):
            if only_failed:
                outcome = rec.get("outcome")
                flags = rec.get("quality_flags") or []
                is_failed = outcome in ("accepted_other", "reverted") or len(flags) > 0
                if not is_failed:
                    continue
            out.append(rec)
            if len(out) >= limit:
                break
        return out

    def get_stats(self, days: int = 7) -> Dict[str, Any]:
        days = max(1, min(365, int(days)))
        since_ts = int(time.time()) - days * 86400
        transforms = self._iter_merged_records(since_ts=since_ts)

        def new_bucket() -> Dict[str, Any]:
            return {
                "total": 0,
                "accepted_first": 0,
                "accepted_other": 0,
                "reverted": 0,
                "cancelled": 0,
                "pending": 0,
                "quality_flagged": 0,
                "server_latency": {field: [] for field in _SERVER_LATENCY_FIELDS},
                "client_timing": {segment: [] for segment in _CLIENT_LATENCY_SEGMENTS},
            }

        def accumulate(
            b: Dict[str, Any],
            rec: Dict[str, Any],
            client_segments: Dict[str, int],
        ) -> None:
            b["total"] += 1
            outcome = rec.get("outcome")
            if outcome in VALID_OUTCOMES:
                b[outcome] += 1
            else:
                b["pending"] += 1
            if rec.get("quality_flags"):
                b["quality_flagged"] += 1
            for field, samples in b["server_latency"].items():
                value = rec.get(field)
                if type(value) is int and value >= 0:
                    samples.append(value)
            for segment, duration in client_segments.items():
                b["client_timing"][segment].append(duration)

        def finalize(b: Dict[str, Any]) -> Dict[str, Any]:
            total = b["total"]
            decided = b["accepted_first"] + b["accepted_other"] + b["reverted"]
            result = {
                "total_transforms": total,
                "accepted_first": b["accepted_first"],
                "accepted_other": b["accepted_other"],
                "reverted": b["reverted"],
                "cancelled": b["cancelled"],
                "pending": b["pending"],
                "total_decided": decided,
                "top1_accuracy": _compute_rate(b["accepted_first"], decided),
                "topk_accuracy": _compute_rate(b["accepted_first"] + b["accepted_other"], decided),
                "revert_rate": _compute_rate(b["reverted"], decided),
                "quality_flagged_count": b["quality_flagged"],
                "quality_flag_rate": _compute_rate(b["quality_flagged"], total),
            }
            for field, samples in b["server_latency"].items():
                result[f"avg_{field}"] = round(sum(samples) / total, 1) if total > 0 else None
                result[f"p50_{field}"], result[f"p95_{field}"] = _latency_percentiles(samples)
            client_timing: Dict[str, Any] = {"sample_count": len(b["client_timing"]["trigger_to_commit"])}
            for segment, samples in b["client_timing"].items():
                p50, p95 = _latency_percentiles(samples)
                client_timing[segment] = {"p50_ms": p50, "p95_ms": p95}
            result["client_timing"] = client_timing
            return result

        overall = new_bucket()
        by_profile = defaultdict(new_bucket)
        by_length = defaultdict(new_bucket)
        by_date = defaultdict(new_bucket)
        by_model = defaultdict(new_bucket)
        by_app_category = defaultdict(new_bucket)
        flag_counts: Dict[str, int] = {}

        for rec in transforms:
            prof = str(rec.get("profile_id") or "unknown")
            lb = _length_bucket(str(rec.get("input") or ""))
            ts = int(rec.get("ts") or 0)
            day_str = datetime.datetime.fromtimestamp(ts).strftime("%Y-%m-%d") if ts > 0 else "unknown"
            model = str(rec.get("model") or "unknown")
            app_category = normalize_app_category(rec.get("app_category"))
            client_segments = {}
            if timing := rec.get("timing"):
                sent = timing["request_sent_ms"]
                first = timing["first_token_ms"]
                committed = timing["committed_ms"]
                client_segments = {
                    "trigger_to_request": sent,
                    "request_to_first_token": first - sent,
                    "first_token_to_commit": committed - first,
                    "trigger_to_commit": committed,
                }
            buckets = (
                overall,
                by_profile[prof],
                by_length[lb],
                by_date[day_str],
                by_model[model],
                by_app_category[app_category],
            )
            for bucket in buckets:
                accumulate(bucket, rec, client_segments)

            for fl in rec.get("quality_flags") or []:
                flag_counts[fl] = flag_counts.get(fl, 0) + 1

        summary = finalize(overall)
        summary["days"] = days
        summary["quality_flags_breakdown"] = flag_counts
        summary["by_profile"] = {k: finalize(v) for k, v in sorted(by_profile.items())}
        summary["by_length_bucket"] = {k: finalize(v) for k, v in sorted(by_length.items())}
        summary["by_date"] = {k: finalize(v) for k, v in sorted(by_date.items())}
        summary["by_model"] = {k: finalize(v) for k, v in sorted(by_model.items())}
        summary["by_app_category"] = {k: finalize(v) for k, v in sorted(by_app_category.items())}
        return summary
