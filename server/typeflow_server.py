#!/usr/bin/env python3
"""
TypeFlow Host Server — 统一主机模型中转服务（零第三方依赖，Python 3.9+）

所有客户端（Windows / iOS / macOS）不直接调用外部 LLM，也不存储 API Key，
统一通过本服务的 HTTP + SSE 接口进行流式拼音转换、润色与翻译。

启动方式：
    python3 server/typeflow_server.py
    python3 server/typeflow_server.py --config server/config.json --port 8765
"""

from __future__ import annotations

import argparse
import collections
from concurrent.futures import Future
import hashlib
import http.client
import json
import os
import re
import shutil
import sqlite3
import ssl
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Callable, Deque, Dict, Generator, List, Optional, Tuple

_SERVER_DIR = str(Path(__file__).resolve().parent)
if _SERVER_DIR not in sys.path:
    sys.path.insert(0, _SERVER_DIR)

import learning_engine
import lexicon_sync
import privacy_redactor
import transform_log
import update_manager
import user_memory

LIST_PREFIX_RE = re.compile(r"^(?:[1-4][\.\)、]\s+|-\s+)")

DEFAULT_PROTECTED_TERMS = [
    "API", "SDK", "Git", "PR", "Docker", "Kubernetes", "Swift", "Python", "C#",
    "React", "TypeScript", "JavaScript", "JSON", "YAML", "SQL", "LLM",
    "Claude", "Gemini", "OpenAI", "macOS", "iOS", "Windows", "Xcode", "HTTP", "URL",
    "SSH", "CLI", "MCP", "Bug", "Issue", "Commit", "Branch", "Merge",
]


def build_system_prompt(
    action: str,
    options: Dict[str, Any],
    user_text: str = "",
    matched_memory: Optional[List[Dict[str, Any]]] = None,
) -> str:
    suppress_period = bool(options.get("suppress_trailing_period", True))
    add_cjk_spacing = bool(options.get("add_cjk_spacing", True))
    enable_multi = bool(options.get("enable_multi_candidates", True))
    preserve_colloquial = bool(options.get("preserve_colloquial", True))
    raw_terms = options.get("protected_terms")
    terms_list = raw_terms if isinstance(raw_terms, list) and raw_terms else DEFAULT_PROTECTED_TERMS
    terms = ", ".join(str(t).strip() for t in terms_list if str(t).strip())

    period_rule = (
        "绝对禁止在输出末尾添加句号（。或 .），除非原文本身末尾明确带有句号；句中按需使用逗号、顿号、问号或感叹号即可。"
        if suppress_period
        else "按自然语境合理使用标点符号。"
    )
    spacing_rule = (
        "中文与英文/数字之间加一个半角空格。"
        if add_cjk_spacing
        else "不要刻意在中英文之间插入额外空格。"
    )
    colloquial_rule = (
        "保留用户的日常口语、语气词（如嘛/呗/哈/绝了/绷不住）与常见网络表达，只做拼音转写与错拼纠正，绝不强行改写成书面语。"
        if preserve_colloquial
        else "允许适度润色为更规整的书面中文表达。"
    )

    if enable_multi and action == "convert":
        ascii_letter_count = sum(1 for ch in user_text if "a" <= ch.lower() <= "z")
        max_alt = 1 if ascii_letter_count > 20 else 2
        candidate_rule = (
            "输出格式：\n"
            "- 第 1 行直接输出最自然、最准确的主结果。\n"
            f"- 仅当输入存在真实的同音词或断句歧义时，才在后续最多 {max_alt} 行各输出 1 个备选结果；若无明显歧义，只输出 1 行。\n"
            "- 严禁输出序号、解释、引号或 Markdown 标记。"
        )
    else:
        candidate_rule = "只输出最终结果文本本身，严禁输出任何解释、序号、引号或 Markdown 标记。"

    if action == "polish":
        tone_rule = (
            "尽量保留用户原有的口语风格、语气词与网络表达，不强行改为生硬书面语。"
            if preserve_colloquial
            else "可按需润色为更正式的书面表达。"
        )
        return (
            "你是一个文字润色助手。在不改变原意和专业术语的前提下，将用户输入润色得更自然、清晰、地道（保持原语言与原有换行结构）。\n"
            "规则：\n"
            f"1. 严格保留代码、URL、路径、英文技术词与以下保护词：{terms}\n"
            f"2. {tone_rule}\n"
            f"3. {period_rule}\n"
            f"4. {spacing_rule}\n"
            f"5. {candidate_rule}"
        )

    if action == "translate":
        return (
            "你是一个精准的中英互译引擎：若输入主要是中文（或中文拼音），翻译为地道自然的英文；若输入主要是英文，翻译为地道自然的简体中文。\n"
            "规则：\n"
            f"1. 保留代码、URL、文件路径、原有换行结构与专有技术名词（如 {terms}）。\n"
            f"2. {period_rule}\n"
            f"3. {spacing_rule}\n"
            f"4. {candidate_rule}"
        )

    typo_rule = (
        "盲打容错与简拼补全：结合语境自动纠正连击重键（shurrufa→输入法）、漏键/邻键误触、相邻字母颠倒（tiqnqi→天气）、"
        "模糊音（in/ing、en/eng、an/ang、z/zh、c/ch、s/sh、n/l）及全拼简拼混打（womxianzai→我们现在）。"
        "红线：只纠正拼音拼写错误与补全简拼，绝不擅自改写用户语气、绝不扩写或删减原意。"
    )

    base_prompt = (
        "你是一个极速中英混输拼音转换引擎。将用户盲打的拉丁字母（含全拼、简拼、连打无空格、常见盲打错拼）转换为自然流畅的简体中文。\n"
        "核心规则：\n"
        "1. 严格保留英文单词、代码标识符（camelCase/snake_case/kebab-case）、CLI 命令、URL、文件路径、邮箱、数字与缩写，绝不强行汉化。\n"
        f"2. 优先保留以下保护词表的原样拼写：{terms}\n"
        f"3. {typo_rule}\n"
        f"4. {colloquial_rule}\n"
        f"5. {period_rule}\n"
        f"6. {spacing_rule}\n"
        f"7. {candidate_rule}"
    )
    if matched_memory:
        mem_section = user_memory.format_memory_prompt_section(matched_memory)
        if mem_section:
            return f"{base_prompt}\n\n{mem_section}"
    return base_prompt


def clean_candidate(
    text: str,
    original_input: str,
    suppress_trailing_period: bool,
    preserve_newlines: bool = False,
) -> str:
    s = text.strip()
    if s.startswith("```") and s.endswith("```"):
        s = s.strip("`").strip()

    if not preserve_newlines and not original_input.lstrip().startswith("1."):
        s = LIST_PREFIX_RE.sub("", s)

    if suppress_trailing_period:
        trimmed_orig = original_input.strip()
        orig_ended_with_period = trimmed_orig.endswith("。") or trimmed_orig.endswith(".")
        if not orig_ended_with_period:
            while s.endswith("。"):
                s = s[:-1]
            if s.endswith(".") and not s.endswith("..."):
                without_dot = s[:-1]
                if without_dot and not without_dot[-1].isdigit():
                    s = without_dot

    return s.strip("\r\n ") if preserve_newlines else s.strip()


def parse_candidates(
    raw_output: str,
    original_input: str,
    action: str,
    options: Dict[str, Any],
) -> List[str]:
    normalized = raw_output.replace("\r\n", "\n")
    suppress_period = bool(options.get("suppress_trailing_period", True))
    enable_multi = bool(options.get("enable_multi_candidates", True))

    if not enable_multi or action != "convert":
        single = clean_candidate(
            normalized,
            original_input,
            suppress_trailing_period=suppress_period,
            preserve_newlines=True,
        )
        return [single] if single else []

    seen = set()
    result: List[str] = []
    for raw_line in normalized.split("\n"):
        if not raw_line.strip():
            continue
        cleaned = clean_candidate(
            raw_line,
            original_input,
            suppress_trailing_period=suppress_period,
            preserve_newlines=False,
        )
        if cleaned and cleaned not in seen:
            seen.add(cleaned)
            result.append(cleaned)
            if len(result) >= 4:
                break
    return result


class UpstreamError(Exception):
    def __init__(self, status_code: int, message: str):
        super().__init__(message)
        self.status_code = status_code


def _extract_delta(payload: str, provider: str) -> Optional[str]:
    try:
        obj = json.loads(payload)
    except json.JSONDecodeError:
        return None

    if provider == "openai":
        choices = obj.get("choices")
        if isinstance(choices, list) and choices:
            delta = choices[0].get("delta", {})
            content = delta.get("content")
            if isinstance(content, str):
                return content
        return None

    if provider == "gemini":
        candidates = obj.get("candidates")
        if isinstance(candidates, list) and candidates:
            parts = candidates[0].get("content", {}).get("parts", [])
            chunks = []
            for part in parts:
                if part.get("thought") is True:
                    continue
                t = part.get("text")
                if isinstance(t, str):
                    chunks.append(t)
            return "".join(chunks) if chunks else None
        return None

    if provider == "anthropic":
        if obj.get("type") == "content_block_delta":
            text = obj.get("delta", {}).get("text")
            if isinstance(text, str):
                return text
        return None

    return None


def build_upstream_request(
    profile: Dict[str, Any],
    system_prompt: str,
    user_text: str,
) -> urllib.request.Request:
    provider = str(profile.get("provider", "openai")).lower()
    base_url = str(profile.get("base_url", "")).strip().rstrip("/")
    api_key = str(profile.get("api_key", "")).strip()
    model = str(profile.get("model", "")).strip()
    temperature = float(profile.get("temperature", 0.1))
    disable_thinking = bool(profile.get("disable_thinking", True))

    if not base_url:
        raise UpstreamError(400, f"模型配置 {profile.get('id')} 缺少 base_url")

    headers: Dict[str, str] = {
        "Content-Type": "application/json",
        "Accept": "text/event-stream",
    }

    if provider == "openai":
        endpoint = base_url if base_url.endswith("/chat/completions") else f"{base_url}/chat/completions"
        if api_key:
            headers["Authorization"] = f"Bearer {api_key}"
        body: Dict[str, Any] = {
            "model": model,
            "stream": True,
            "temperature": temperature,
            "messages": [
                {"role": "system", "content": system_prompt},
                {"role": "user", "content": user_text},
            ],
        }
        if disable_thinking and any(v in model.lower() for v in ("gemini-2.5", "gemini-3.")):
            body["reasoning_effort"] = "none"

    elif provider == "gemini":
        if base_url.endswith("/openai"):
            base_url = base_url[:-7]
        endpoint = f"{base_url}/models/{model}:streamGenerateContent?alt=sse"
        if api_key:
            headers["x-goog-api-key"] = api_key
        gen_cfg: Dict[str, Any] = {"temperature": temperature}
        if disable_thinking and any(v in model.lower() for v in ("2.5", "3.")):
            gen_cfg["thinkingConfig"] = {"thinkingBudget": 0}
        body = {
            "system_instruction": {"parts": [{"text": system_prompt}]},
            "contents": [{"role": "user", "parts": [{"text": user_text}]}],
            "generationConfig": gen_cfg,
        }

    elif provider == "anthropic":
        endpoint = base_url if base_url.endswith("/messages") else f"{base_url}/messages"
        if api_key:
            headers["x-api-key"] = api_key
        headers["anthropic-version"] = "2023-06-01"
        body = {
            "model": model,
            "max_tokens": 1024,
            "stream": True,
            "temperature": temperature,
            "system": system_prompt,
            "messages": [{"role": "user", "content": user_text}],
        }

    else:
        raise UpstreamError(400, f"不支持的协议类型: {provider}")

    extra_headers = profile.get("extra_headers")
    if isinstance(extra_headers, dict):
        for k, v in extra_headers.items():
            headers[str(k)] = str(v)

    data = json.dumps(body, ensure_ascii=False).encode("utf-8")
    return urllib.request.Request(endpoint, data=data, headers=headers, method="POST")


def normalize_proxy_mode(profile: Dict[str, Any]) -> str:
    raw = profile.get("proxy")
    if raw is False:
        return "direct"
    if isinstance(raw, dict):
        return "custom" if any(str(v).strip() for v in raw.values()) else "direct"
    if raw is None:
        return "system"
    val = str(raw).strip()
    if not val or val.lower() == "system":
        return "system"
    if val.lower() in ("direct", "none", "off"):
        return "direct"
    return "custom"


def build_upstream_opener(profile: Dict[str, Any]) -> urllib.request.OpenerDirector:
    """Build a per-profile URL opener supporting direct bypass, system proxy, or custom HTTP(S) proxy."""
    raw = profile.get("proxy")

    if raw is False:
        return urllib.request.build_opener(urllib.request.ProxyHandler({}))

    if isinstance(raw, dict):
        proxies: Dict[str, str] = {}
        for k, v in raw.items():
            scheme = str(k).strip().lower()
            target = str(v).strip()
            if not target:
                continue
            if not (target.startswith("http://") or target.startswith("https://")):
                raise UpstreamError(
                    400,
                    f"模型配置 {profile.get('id')} 的代理地址不受支持（仅支持 http:// 或 https://）",
                )
            proxies[scheme] = target
        return urllib.request.build_opener(urllib.request.ProxyHandler(proxies))

    if raw is None:
        return urllib.request.build_opener()

    val = str(raw).strip()
    lower = val.lower()
    if not val or lower == "system":
        return urllib.request.build_opener()
    if lower in ("direct", "none", "off"):
        return urllib.request.build_opener(urllib.request.ProxyHandler({}))
    if lower.startswith("http://") or lower.startswith("https://"):
        return urllib.request.build_opener(
            urllib.request.ProxyHandler({"http": val, "https": val})
        )

    raise UpstreamError(
        400,
        f"模型配置 {profile.get('id')} 的 proxy 配置无效: 仅支持 direct / system / http(s)://...",
    )


class UpstreamConnectionPool:
    """Thread-safe HTTP/HTTPS Keep-Alive connection pool for upstream LLM calls (stdlib only)."""

    def __init__(self, max_per_host: int = 4, idle_ttl: float = 55.0) -> None:
        self._max_per_host = max(1, int(max_per_host))
        self._idle_ttl = max(5.0, float(idle_ttl))
        self._lock = threading.Lock()
        self._pools: Dict[Tuple[str, str, int], Deque[Tuple[http.client.HTTPConnection, float]]] = {}
        self._ssl_ctx = ssl.create_default_context()
        self.created_count = 0
        self.reused_count = 0
        self.retry_count = 0

    def _create_conn(self, scheme: str, host: str, port: int, timeout: int) -> http.client.HTTPConnection:
        if scheme == "https":
            return http.client.HTTPSConnection(host, port, timeout=timeout, context=self._ssl_ctx)
        return http.client.HTTPConnection(host, port, timeout=timeout)

    def acquire(self, scheme: str, host: str, port: int, timeout: int) -> Tuple[http.client.HTTPConnection, bool]:
        key = (scheme, host, port)
        now = time.monotonic()
        with self._lock:
            dq = self._pools.get(key)
            while dq:
                conn, ts = dq.pop()
                if now - ts <= self._idle_ttl and conn.sock is not None:
                    self.reused_count += 1
                    try:
                        conn.timeout = timeout
                        conn.sock.settimeout(timeout)
                    except OSError:
                        pass
                    return conn, True
                try:
                    conn.close()
                except Exception:
                    pass
            self.created_count += 1
        return self._create_conn(scheme, host, port, timeout), False

    def release(self, scheme: str, host: str, port: int, conn: http.client.HTTPConnection) -> None:
        key = (scheme, host, port)
        now = time.monotonic()
        with self._lock:
            dq = self._pools.setdefault(key, collections.deque())
            if len(dq) >= self._max_per_host:
                old_conn, _ = dq.popleft()
                try:
                    old_conn.close()
                except Exception:
                    pass
            dq.append((conn, now))

    def close_all(self) -> None:
        with self._lock:
            for dq in self._pools.values():
                while dq:
                    conn, _ = dq.popleft()
                    try:
                        conn.close()
                    except Exception:
                        pass
            self._pools.clear()


_UPSTREAM_POOL = UpstreamConnectionPool()


def _should_use_pooled_direct(profile: Dict[str, Any], url: str) -> bool:
    mode = normalize_proxy_mode(profile)
    if mode == "custom":
        return False
    if mode == "direct":
        return True
    parsed = urllib.parse.urlsplit(url)
    scheme = parsed.scheme.lower()
    host = parsed.hostname or ""
    proxies = urllib.request.getproxies()
    if not proxies or scheme not in proxies:
        return True
    if host and urllib.request.proxy_bypass(host):
        return True
    return False


def _stream_upstream_via_pool(
    req: urllib.request.Request,
    provider: str,
    timeout: int,
    pool: UpstreamConnectionPool = _UPSTREAM_POOL,
) -> Generator[str, None, None]:
    parsed = urllib.parse.urlsplit(req.full_url)
    scheme = parsed.scheme.lower()
    host = parsed.hostname
    if not host or scheme not in ("http", "https"):
        raise UpstreamError(400, f"无效的上游地址: {req.full_url}")
    port = parsed.port or (443 if scheme == "https" else 80)
    target = parsed.path or "/"
    if parsed.query:
        target = f"{target}?{parsed.query}"

    headers = dict(req.header_items())
    headers["Connection"] = "keep-alive"
    body = req.data if isinstance(req.data, (bytes, bytearray)) else b""

    conn: Optional[http.client.HTTPConnection] = None
    resp: Optional[http.client.HTTPResponse] = None
    reused = False

    for attempt in range(2):
        conn, reused = pool.acquire(scheme, host, port, timeout)
        try:
            conn.request(req.get_method(), target, body=body, headers=headers)
            resp = conn.getresponse()
            break
        except (
            http.client.RemoteDisconnected,
            http.client.BadStatusLine,
            http.client.CannotSendRequest,
            BrokenPipeError,
            ConnectionResetError,
            OSError,
        ) as e:
            try:
                conn.close()
            except Exception:
                pass
            conn = None
            if reused and attempt == 0:
                pool.retry_count += 1
                continue
            raise UpstreamError(502, f"无法连接上游模型: {e}") from e

    assert conn is not None and resp is not None
    reusable = False
    try:
        if resp.status >= 400:
            err_raw = resp.read()
            err_body = err_raw.decode("utf-8", errors="ignore")[:240]
            reusable = not resp.will_close
            raise UpstreamError(resp.status, f"上游模型错误 (HTTP {resp.status}): {err_body}")

        hit_done = False
        for raw_line in resp:
            line = raw_line.decode("utf-8", errors="ignore").strip()
            if not line.startswith("data:"):
                continue
            payload = line[5:].strip()
            if not payload or payload == "[DONE]":
                if payload == "[DONE]":
                    hit_done = True
                    break
                continue
            delta = _extract_delta(payload, provider)
            if delta:
                yield delta

        if hit_done:
            # Drain any trailing chunked-encoding terminator so the connection stays clean for reuse
            try:
                resp.read()
            except Exception:
                pass
        reusable = not resp.will_close and getattr(resp, "isclosed", lambda: True)()
    finally:
        if reusable:
            pool.release(scheme, host, port, conn)
        else:
            try:
                conn.close()
            except Exception:
                pass


def stream_upstream(
    profile: Dict[str, Any],
    system_prompt: str,
    user_text: str,
    timeout: int = 30,
) -> Generator[str, None, None]:
    provider = str(profile.get("provider", "openai")).lower()
    req = build_upstream_request(profile, system_prompt, user_text)
    if _should_use_pooled_direct(profile, req.full_url):
        yield from _stream_upstream_via_pool(req, provider, timeout)
        return

    opener = build_upstream_opener(profile)
    try:
        with opener.open(req, timeout=timeout) as resp:
            for raw_line in resp:
                line = raw_line.decode("utf-8", errors="ignore").strip()
                if not line.startswith("data:"):
                    continue
                payload = line[5:].strip()
                if not payload or payload == "[DONE]":
                    if payload == "[DONE]":
                        break
                    continue
                delta = _extract_delta(payload, provider)
                if delta:
                    yield delta
    except urllib.error.HTTPError as e:
        err_body = e.read().decode("utf-8", errors="ignore")[:240]
        raise UpstreamError(e.code, f"上游模型错误 (HTTP {e.code}): {err_body}") from e
    except urllib.error.URLError as e:
        raise UpstreamError(502, f"无法连接上游模型: {e.reason}") from e


class ServerState:
    def __init__(
        self,
        config_path: Path,
        pinyin_completer: Optional[Callable[[str], str]] = None,
    ):
        self.config_path = Path(config_path).resolve()
        self.config: Dict[str, Any] = {}
        self.data_dir: Path = self.config_path.parent
        self.memory: Optional[user_memory.UserMemoryStore] = None
        self.lexicon: Optional[lexicon_sync.LexiconSyncStore] = None
        self.clipboard: Optional[lexicon_sync.ClipboardSyncStore] = None
        self.learning: Optional[learning_engine.ContinuousLearningStore] = None
        self.logger: Optional[transform_log.TransformLogger] = None
        self.reload()
        self.lexicon = lexicon_sync.LexiconSyncStore(data_dir=self.data_dir)
        self.clipboard = lexicon_sync.ClipboardSyncStore(
            data_dir=self.data_dir,
            config_getter=lambda: self.config,
        )
        self.learning = learning_engine.ContinuousLearningStore(
            data_dir=self.data_dir,
            config_getter=lambda: self.config,
            on_lexicon_upsert=self.lexicon.upsert_entry,
            lexicon_exporter=self.lexicon.export_rime_dict,
            on_lexicon_block=self.lexicon.block_learning_term,
            on_lexicon_unblock=self.lexicon.reconcile_learning_block,
            lexicon_revision=self.lexicon.revision,
            on_lexicon_reset=self.lexicon.reset_learning_term,
        )
        self.memory = user_memory.UserMemoryStore(
            data_dir=self.data_dir,
            config_getter=lambda: self.config,
            pinyin_completer=pinyin_completer or self._complete_pinyin_with_active_profile,
            on_auto_sync=self._on_memory_auto_sync,
            on_pinned_sync=self._on_memory_pinned_sync,
            blocked_terms=self.learning.blocked_terms,
        )
        self.logger = transform_log.TransformLogger(
            data_dir=self.data_dir,
            config_getter=lambda: self.config,
        )
        self.updater = update_manager.UpdateManager(config=self.config)

    def _on_memory_pinned_sync(self, pinned_item: Dict[str, Any]) -> None:
        if self.lexicon is None:
            return
        term = str(pinned_item.get("term", "") or "").strip()
        if not term:
            return
        self.lexicon.upsert_entry(
            term=term,
            pinyin=str(pinned_item.get("pinyin", "") or ""),
            weight=500,
            source="pinned",
            note=str(pinned_item.get("note", "") or ""),
            device_id="host-memory",
        )

    def _on_memory_auto_sync(self, learned_item: Dict[str, Any]) -> None:
        if self.lexicon is None:
            return
        term = str(learned_item.get("term", "") or "").strip()
        if not term:
            return
        pinyin = str(learned_item.get("pinyin", "") or "").strip()
        hits = max(1, int(learned_item.get("hits", 1)))
        wrong = str(learned_item.get("wrong", "") or "").strip()
        note = f"自动学习（曾误写为 {wrong}）" if wrong else "自动学习"
        weight = min(1000, 100 + hits * 50)
        self.lexicon.upsert_entry(
            term=term,
            pinyin=pinyin,
            weight=weight,
            source="ai_learned",
            note=note,
            device_id="host-auto-learn",
        )

    def _complete_pinyin_with_active_profile(self, term: str) -> str:
        try:
            profile = self.resolve_profile(None)
        except Exception:
            return ""
        has_key = bool(str(profile.get("api_key", "")).strip())
        is_local = any(h in str(profile.get("base_url", "")) for h in ("127.0.0.1", "localhost"))
        if not has_key and not is_local:
            return ""
        sys_prompt = "将用户输入的中文词条转换为无声调、无空格的小写全拼拼音。只输出纯小写英文字母，不要任何解释或标点。"
        chunks = []
        for delta in stream_upstream(profile, sys_prompt, term, timeout=10):
            chunks.append(delta)
        return user_memory.normalize_pinyin("".join(chunks))

    def _resolve_data_dir(self) -> Path:
        base_dir = self.config_path.parent
        raw = self.config.get("data_dir")
        if isinstance(raw, str) and raw.strip():
            p = Path(raw.strip())
            return p if p.is_absolute() else (base_dir / p).resolve()
        return base_dir

    def reload(self) -> None:
        if not self.config_path.exists():
            example = self.config_path.parent / "config.example.json"
            if example.exists():
                shutil.copyfile(example, self.config_path)
            else:
                raise FileNotFoundError(f"配置文件不存在: {self.config_path}")
        with self.config_path.open("r", encoding="utf-8") as f:
            self.config = json.load(f)
        self.data_dir = self._resolve_data_dir()
        if self.memory is not None:
            self.memory.update_data_dir(self.data_dir)
        if self.lexicon is not None:
            self.lexicon.update_data_dir(self.data_dir)
        if self.clipboard is not None:
            self.clipboard.update_data_dir(self.data_dir)
        if self.learning is not None:
            self.learning.update_data_dir(self.data_dir)
        if self.logger is not None:
            self.logger.update_data_dir(self.data_dir)
        if getattr(self, "updater", None) is not None:
            self.updater.update_config(self.config)

    def close(self) -> None:
        if self.logger is not None:
            self.logger.close()

    def public_profiles(self) -> List[Dict[str, Any]]:
        out = []
        for p in self.config.get("profiles", []):
            out.append({
                "id": p.get("id", ""),
                "name": p.get("name", p.get("id", "")),
                "provider": p.get("provider", "openai"),
                "model": p.get("model", ""),
                "configured": bool(str(p.get("api_key", "")).strip())
                or any(h in str(p.get("base_url", "")) for h in ("127.0.0.1", "localhost")),
                "proxy_mode": normalize_proxy_mode(p),
            })
        return out

    def resolve_profile(self, profile_id: Optional[str]) -> Dict[str, Any]:
        profiles = self.config.get("profiles", [])
        target_id = profile_id or self.config.get("active_profile_id")
        for p in profiles:
            if p.get("id") == target_id:
                return p
        if profiles:
            return profiles[0]
        raise UpstreamError(500, "主机未配置任何模型接口")


def make_handler(
    state: ServerState,
    upstream_streamer: Callable[[Dict[str, Any], str, str], Generator[str, None, None]] = stream_upstream,
):
    lock = threading.Lock()
    flights = {}
    cache = collections.OrderedDict()

    def shared_stream(profile, prompt, text):
        key = hashlib.sha256(json.dumps([profile, prompt, text], sort_keys=True).encode()).digest()
        with lock:
            now = time.monotonic()
            while cache and next(iter(cache.values()))[0] <= now:
                cache.popitem(last=False)
            cached = cache.get(key)
            future = flights.get(key)
            lead = future is None and cached is None
            if lead:
                future = flights[key] = Future()
        if cached is not None:
            yield cached[1]
            return
        if not lead:
            yield future.result(timeout=60)
            return
        chunks = []
        try:
            for chunk in upstream_streamer(profile, prompt, text):
                chunks.append(chunk)
                yield chunk
            result = "".join(chunks)
            with lock:
                if result and len(result) <= 8192:
                    cache[key] = (time.monotonic() + 5, result)
                    if len(cache) > 32:
                        cache.popitem(last=False)
            future.set_result(result)
        except BaseException as exc:
            future.set_exception(RuntimeError("预计算已取消") if isinstance(exc, GeneratorExit) else exc)
            raise
        finally:
            with lock:
                flights.pop(key, None)

    class TypeFlowRequestHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        disable_nagle_algorithm = True

        def log_message(self, format: str, *args: Any) -> None:
            sys.stderr.write(f"[TypeFlowHost] {self.address_string()} - {format % args}\n")

        def log_request(self, code: Any = "-", size: Any = "-") -> None:
            # Query strings can contain a user's deleted word and its pinyin.
            path = getattr(self, "path", "").partition("?")[0]
            self.log_message("%s %s %s %s", self.command, path, code, size)

        def _check_auth(self) -> bool:
            token = str(state.config.get("access_token", "")).strip()
            if not token:
                return True
            auth = self.headers.get("Authorization", "").strip()
            if auth == f"Bearer {token}":
                return True
            self._send_json(401, {"error": "未授权：访问令牌无效或缺失"})
            return False

        def _send_json(self, code: int, obj: Dict[str, Any]) -> None:
            raw = json.dumps(obj, ensure_ascii=False).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(raw)

        def _send_sse_event(self, obj: Dict[str, Any]) -> None:
            line = f"data: {json.dumps(obj, ensure_ascii=False)}\n\n".encode("utf-8")
            self.wfile.write(line)
            self.wfile.flush()

        def do_GET(self) -> None:
            parsed = urllib.parse.urlsplit(self.path)
            path = parsed.path
            query = urllib.parse.parse_qs(parsed.query)

            if path == "/health":
                self._send_json(200, {
                    "ok": True,
                    "service": "TypeFlow Host Server",
                    "version": update_manager.SERVER_VERSION,
                    "active_profile_id": state.config.get("active_profile_id", ""),
                    "profile_count": len(state.config.get("profiles", [])),
                })
                return

            if not self._check_auth():
                return

            if path == "/v1/profiles":
                self._send_json(200, {
                    "active_profile_id": state.config.get("active_profile_id", ""),
                    "profiles": state.public_profiles(),
                })
                return

            if path == "/v1/stats":
                raw_days = (query.get("days") or ["7"])[0]
                try:
                    days = int(raw_days)
                except ValueError:
                    self._send_json(400, {"error": "days 必须为整数"})
                    return
                stats = state.logger.get_stats(days=days) if state.logger else {}
                self._send_json(200, stats)
                return

            if path == "/v1/logs":
                raw_limit = (query.get("limit") or ["50"])[0]
                try:
                    limit = int(raw_limit)
                except ValueError:
                    self._send_json(400, {"error": "limit 必须为整数"})
                    return
                raw_only_failed = str((query.get("only_failed") or ["false"])[0]).strip().lower()
                only_failed = raw_only_failed in ("1", "true", "yes")
                logs = state.logger.get_logs(limit=limit, only_failed=only_failed) if state.logger else []
                self._send_json(200, {"logs": logs, "count": len(logs)})
                return

            if path == "/v1/memory":
                data = state.memory.get_all() if state.memory else {"pinned": [], "learned": []}
                self._send_json(200, data)
                return

            if path == "/v1/lexicon/sync":
                if state.lexicon is None:
                    self._send_json(500, {"error": "跨端词库同步未初始化"})
                    return
                fmt = str((query.get("format") or ["json"])[0]).strip().lower()
                if fmt == "rime":
                    ver, yaml_text = state.lexicon.export_rime_dict()
                    raw = yaml_text.encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "text/plain; charset=utf-8")
                    self.send_header("Content-Length", str(len(raw)))
                    self.send_header("X-TypeFlow-Lexicon-Version", str(ver))
                    self.send_header("Cache-Control", "no-store")
                    self.end_headers()
                    self.wfile.write(raw)
                    return
                if fmt != "json":
                    self._send_json(400, {"error": f"不支持的导出格式: {fmt}"})
                    return
                raw_since = (query.get("since") or ["0"])[0]
                try:
                    since = int(raw_since)
                except ValueError:
                    self._send_json(400, {"error": "since 必须为整数"})
                    return
                self._send_json(200, state.lexicon.pull(since=since))
                return

            if path == "/v1/lexicon/entries":
                if state.lexicon is None:
                    self._send_json(500, {"error": "跨端词库同步未初始化"})
                    return
                raw_inc = str((query.get("include_deleted") or ["false"])[0]).strip().lower()
                include_deleted = raw_inc in ("1", "true", "yes")
                self._send_json(200, state.lexicon.list_entries(include_deleted=include_deleted))
                return

            if path == "/v1/learning/overview":
                if state.learning is None:
                    self._send_json(500, {"error": "持续学习引擎未初始化"})
                    return
                self._send_json(200, state.learning.overview())
                return

            if path == "/v1/learning/bundle":
                if state.learning is None:
                    self._send_json(500, {"error": "持续学习引擎未初始化"})
                    return
                raw_since = (query.get("since") or ["0"])[0]
                try:
                    since = int(raw_since)
                except ValueError:
                    self._send_json(400, {"error": "since 必须为整数"})
                    return
                bundle = state.learning.export_bundle(since=since)
                if bundle.get("not_modified"):
                    self.send_response(304)
                    self.send_header("X-TypeFlow-Learning-Version", str(bundle.get("version", 0)))
                    self.send_header("Cache-Control", "no-store")
                    self.end_headers()
                    return
                self._send_json(200, bundle)
                return

            if path == "/v1/clipboard":
                if state.clipboard is None:
                    self._send_json(500, {"error": "跨端剪贴板同步未初始化"})
                    return
                raw_since = (query.get("since") or ["0"])[0]
                raw_limit = (query.get("limit") or ["20"])[0]
                try:
                    since = int(raw_since)
                    limit = int(raw_limit)
                except ValueError:
                    self._send_json(400, {"error": "since 与 limit 必须为整数"})
                    return
                self._send_json(200, state.clipboard.list_items(since=since, limit=limit))
                return

            if path == "/v1/updates/check":
                platform = (query.get("platform") or ["server"])[0]
                current_version = (query.get("current_version") or [""])[0]
                arch = (query.get("arch") or [""])[0]
                channel = (query.get("channel") or [""])[0] or None
                raw_force = str((query.get("force") or ["false"])[0]).strip().lower()
                force = raw_force in ("1", "true", "yes")
                host_hdr = self.headers.get("Host", "").strip()
                proto_hdr = self.headers.get("X-Forwarded-Proto", "http").strip() or "http"
                proxy_base = f"{proto_hdr}://{host_hdr}" if host_hdr else ""
                try:
                    result = state.updater.check_update(
                        platform=platform,
                        current_version=current_version,
                        arch=arch,
                        channel=channel,
                        force=force,
                        proxy_base_url=proxy_base,
                    )
                    self._send_json(200, result)
                except ValueError as e:
                    self._send_json(400, {"error": str(e)})
                except Exception as e:
                    self._send_json(502, {"error": f"检查更新失败: {e}"})
                return

            if path.startswith("/v1/updates/download/"):
                raw_asset_id = path[len("/v1/updates/download/"):].strip()
                if not raw_asset_id.isdigit():
                    self._send_json(400, {"error": "无效的 asset_id"})
                    return
                try:
                    upstream_resp, content_len, content_type = state.updater.open_asset_download(int(raw_asset_id))
                except Exception as e:
                    self._send_json(502, {"error": f"下载更新包失败: {e}"})
                    return
                try:
                    self.send_response(200)
                    self.send_header("Content-Type", content_type)
                    if content_len > 0:
                        self.send_header("Content-Length", str(content_len))
                    self.send_header("Cache-Control", "no-store")
                    self.end_headers()
                    while True:
                        chunk = upstream_resp.read(65536)
                        if not chunk:
                            break
                        self.wfile.write(chunk)
                    self.wfile.flush()
                finally:
                    upstream_resp.close()
                return

            if path == "/v1/updates/manifest":
                channel = (query.get("channel") or [""])[0] or None
                raw_force = str((query.get("force") or ["false"])[0]).strip().lower()
                force = raw_force in ("1", "true", "yes")
                try:
                    manifest = state.updater.get_manifest(channel=channel, force=force)
                    self._send_json(200, manifest)
                except Exception as e:
                    self._send_json(502, {"error": f"拉取更新清单失败: {e}"})
                return

            self._send_json(404, {"error": f"未知路径: {path}"})

        def do_DELETE(self) -> None:
            path = urllib.parse.urlsplit(self.path).path
            if not self._check_auth():
                return

            if path == "/v1/logs":
                if state.logger is not None:
                    state.logger.clear_logs()
                self._send_json(200, {"ok": True})
                return

            if path.startswith("/v1/memory/"):
                entry_id = urllib.parse.unquote(path[len("/v1/memory/"):]).strip()
                if not entry_id:
                    self._send_json(400, {"error": "缺少词条 id"})
                    return
                removed = state.memory.pop_entry(entry_id) if state.memory else None
                if removed is None:
                    self._send_json(404, {"error": f"未找到词条: {entry_id}"})
                    return
                if state.lexicon is not None and removed.get("term"):
                    state.lexicon.delete_entry(str(removed["term"]), device_id="host-memory")
                self._send_json(200, {"ok": True, "deleted_id": entry_id})
                return

            if path.startswith("/v1/lexicon/entries/"):
                if state.lexicon is None:
                    self._send_json(500, {"error": "跨端词库同步未初始化"})
                    return
                entry_id = urllib.parse.unquote(path[len("/v1/lexicon/entries/"):]).strip()
                if not entry_id:
                    self._send_json(400, {"error": "缺少词条 id"})
                    return
                deleted = state.lexicon.delete_entry(entry_id, device_id="host-settings")
                if deleted is None:
                    self._send_json(404, {"error": f"未找到同步词条: {entry_id}"})
                    return
                self._send_json(200, {"ok": True, "deleted": deleted})
                return

            if path == "/v1/learning/item":
                if state.learning is None:
                    self._send_json(500, {"error": "持续学习引擎未初始化"})
                    return
                query = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
                code = str((query.get("code") or [""])[0]).strip()
                text = str((query.get("text") or [""])[0]).strip()
                if not text:
                    self._send_json(400, {"error": "缺少 text 参数"})
                    return
                if not state.learning.block_item(code=code, text=text):
                    self._send_json(200, {"ok": True})
                    return
                self._send_json(200, {"ok": True, "blocked": text})
                return

            if path == "/v1/clipboard":
                if state.clipboard is None:
                    self._send_json(500, {"error": "跨端剪贴板同步未初始化"})
                    return
                self._send_json(200, state.clipboard.clear_all())
                return

            if path.startswith("/v1/clipboard/"):
                if state.clipboard is None:
                    self._send_json(500, {"error": "跨端剪贴板同步未初始化"})
                    return
                item_id = urllib.parse.unquote(path[len("/v1/clipboard/"):]).strip()
                if not item_id:
                    self._send_json(400, {"error": "缺少剪贴板记录 id"})
                    return
                res = state.clipboard.delete_item(item_id)
                if res is None:
                    self._send_json(404, {"error": f"未找到剪贴板记录: {item_id}"})
                    return
                self._send_json(200, res)
                return

            self._send_json(404, {"error": f"未知路径: {path}"})

        def do_POST(self) -> None:
            path = urllib.parse.urlsplit(self.path).path
            if not self._check_auth():
                return

            length = int(self.headers.get("Content-Length", "0") or "0")
            raw_body = self.rfile.read(length) if length > 0 else b"{}"
            try:
                req_json = json.loads(raw_body.decode("utf-8"))
            except json.JSONDecodeError:
                self._send_json(400, {"error": "请求体不是有效的 JSON"})
                return

            if not isinstance(req_json, dict):
                self._send_json(400, {"error": "请求体必须为 JSON 对象"})
                return

            if path == "/v1/reload":
                try:
                    state.reload()
                    self._send_json(200, {"ok": True, "profile_count": len(state.config.get("profiles", []))})
                except Exception as e:
                    self._send_json(500, {"error": str(e)})
                return

            if path == "/v1/updates/trigger-server-update":
                reason = str(req_json.get("reason") or req_json.get("commit") or "")
                try:
                    res = state.updater.trigger_self_update(reason=reason)
                    self._send_json(202, res)
                except PermissionError as e:
                    self._send_json(403, {"error": str(e)})
                except Exception as e:
                    self._send_json(500, {"error": f"触发服务端更新失败: {e}"})
                return

            if path == "/v1/transform":
                self._handle_transform(req_json)
                return

            if path == "/v1/feedback":
                self._handle_feedback(req_json)
                return

            if path == "/v1/memory":
                self._handle_memory_post(req_json)
                return

            if path == "/v1/lexicon/sync":
                self._handle_lexicon_sync_post(req_json)
                return

            if path == "/v1/learning/events":
                self._handle_learning_events_post(req_json)
                return

            if path == "/v1/learning/control":
                self._handle_learning_control_post(req_json)
                return

            if path == "/v1/clipboard":
                if state.clipboard is None:
                    self._send_json(500, {"error": "跨端剪贴板同步未初始化"})
                    return
                raw_device = req_json.get("device_id") or self.headers.get("X-TypeFlow-Client", "")
                raw_name = req_json.get("device_name") or raw_device
                try:
                    res = state.clipboard.push_encrypted(
                        enc_v=req_json.get("enc_v"),
                        ciphertext=req_json.get("ciphertext"),
                        item_hash=req_json.get("hash", ""),
                        device_id=str(raw_device or ""),
                        device_name=str(raw_name or ""),
                    )
                except ValueError as e:
                    self._send_json(400, {"error": str(e)})
                    return
                self._send_json(200, res)
                return

            if path == "/v1/learning/unblock":
                if state.learning is None:
                    self._send_json(500, {"error": "持续学习引擎未初始化"})
                    return
                try:
                    changed = state.learning.unblock_item(req_json.get("code", ""), req_json.get("text"))
                except ValueError as e:
                    self._send_json(400, {"error": str(e)})
                    return
                self._send_json(200, {"ok": True, "unblocked": changed})
                return

            self._send_json(404, {"error": f"未知路径: {path}"})

        def _handle_learning_control_post(self, req_json: Dict[str, Any]) -> None:
            if state.learning is None:
                self._send_json(500, {"error": "持续学习引擎未初始化"})
                return
            op = str(req_json.get("op", "") or req_json.get("action", "") or "").strip().lower()
            code = str(req_json.get("code", "") or "").strip()
            text = str(req_json.get("text", "") or "").strip()
            prev_text = str(req_json.get("prev_text", "") or req_json.get("previous", "") or "").strip()
            raw_device = req_json.get("device_id") or self.headers.get("X-TypeFlow-Client", "") or "control"
            device_id = raw_device.strip() if isinstance(raw_device, str) and raw_device.strip() else "control"

            if op == "pin":
                if not code or not text:
                    self._send_json(400, {"error": "pin 需要 code 与 text"})
                    return
                changed = state.learning.pin_item(code=code, text=text, device_id=device_id)
            elif op == "unpin":
                if not code:
                    self._send_json(400, {"error": "unpin 需要 code"})
                    return
                changed = state.learning.unpin_item(code=code, text=text, device_id=device_id)
            elif op == "demote":
                if not code or not text:
                    self._send_json(400, {"error": "demote 需要 code 与 text"})
                    return
                changed = state.learning.demote_item(code=code, text=text, device_id=device_id)
            elif op == "reset":
                if not text:
                    self._send_json(400, {"error": "reset 需要 text"})
                    return
                changed = state.learning.reset_item(code=code, text=text, device_id=device_id)
            elif op == "block_context":
                if not prev_text or not text:
                    self._send_json(400, {"error": "block_context 需要 prev_text 与 text"})
                    return
                changed = state.learning.block_context(prev_text=prev_text, text=text, device_id=device_id)
            elif op == "block":
                if not text:
                    self._send_json(400, {"error": "block 需要 text"})
                    return
                changed = state.learning.block_item(code=code, text=text, device_id=device_id)
            elif op == "unblock":
                try:
                    changed = state.learning.unblock_item(code, text)
                except ValueError as e:
                    self._send_json(400, {"error": str(e)})
                    return
            else:
                self._send_json(400, {"error": f"不支持的 learning control op: {op}"})
                return

            self._send_json(200, {
                "ok": True,
                "op": op,
                "changed": bool(changed),
                "bundle_version": state.learning.bundle_version(),
            })

        def _handle_learning_events_post(self, req_json: Dict[str, Any]) -> None:
            if state.learning is None:
                self._send_json(500, {"error": "持续学习引擎未初始化"})
                return
            events = req_json.get("events", [])
            raw_device = req_json.get("device_id") or self.headers.get("X-TypeFlow-Client", "")
            device_id = raw_device.strip() if isinstance(raw_device, str) else ""
            try:
                res = state.learning.ingest_events(events=events, device_id=device_id)
            except (OSError, sqlite3.Error):
                self._send_json(503, {"error": "学习记录暂时无法保存"})
                return
            except ValueError as e:
                self._send_json(400, {"error": str(e)})
                return
            self._send_json(200, res)

        def _handle_lexicon_sync_post(self, req_json: Dict[str, Any]) -> None:
            if state.lexicon is None:
                self._send_json(500, {"error": "跨端词库同步未初始化"})
                return
            device_id = str(req_json.get("device_id", "") or self.headers.get("X-TypeFlow-Client", "") or "unknown").strip()
            raw_base = req_json.get("base_version", 0)
            try:
                base_version = int(raw_base)
            except (TypeError, ValueError):
                self._send_json(400, {"error": "base_version 必须为整数"})
                return
            upserts = req_json.get("upserts", [])
            deletes = req_json.get("deletes", [])
            if not isinstance(upserts, list) or not isinstance(deletes, list):
                self._send_json(400, {"error": "upserts 与 deletes 必须为数组"})
                return
            try:
                result = state.lexicon.push(
                    device_id=device_id,
                    base_version=base_version,
                    upserts=upserts,
                    deletes=deletes,
                )
            except ValueError as e:
                self._send_json(400, {"error": str(e)})
                return
            self._send_json(200, result)

        def _handle_memory_post(self, req_json: Dict[str, Any]) -> None:
            if state.memory is None:
                self._send_json(500, {"error": "个人记忆库未初始化"})
                return

            promote_id = str(req_json.get("promote_id", "") or "").strip()
            if not promote_id and str(req_json.get("action", "")).lower() == "promote":
                promote_id = str(req_json.get("id", "") or "").strip()

            if promote_id:
                item = state.memory.promote_learned(
                    promote_id,
                    pinyin=str(req_json.get("pinyin", "") or ""),
                    note=str(req_json.get("note", "") or ""),
                )
                if item is None:
                    self._send_json(404, {"error": f"未找到可转正的自动学习词条: {promote_id}"})
                    return
                self._send_json(200, {"ok": True, "item": item})
                return

            term = str(req_json.get("term", "") or "").strip()
            if not term:
                self._send_json(400, {"error": "缺少 term 字段"})
                return
            try:
                item = state.memory.add_pinned(
                    term=term,
                    pinyin=str(req_json.get("pinyin", "") or ""),
                    note=str(req_json.get("note", "") or ""),
                )
            except ValueError as e:
                self._send_json(400, {"error": str(e)})
                return
            self._send_json(201, {"ok": True, "item": item})

        def _handle_feedback(self, req_json: Dict[str, Any]) -> None:
            raw_id = req_json.get("request_id")
            request_id = raw_id.strip() if isinstance(raw_id, str) else ""
            outcome = str(req_json["outcome"]).strip() if "outcome" in req_json else None
            if not request_id:
                self._send_json(400, {"error": "缺少 request_id"})
                return
            if outcome is not None and outcome not in transform_log.VALID_OUTCOMES:
                self._send_json(400, {"error": f"不支持的 outcome: {outcome}"})
                return
            timing = transform_log.parse_client_timing(req_json.get("timing"))
            if "timing" in req_json and timing is None:
                self._send_json(400, {"error": "timing 必须包含按时间排序的非负整数 request_sent_ms、first_token_ms 和 committed_ms"})
                return
            if outcome is None and timing is None:
                self._send_json(400, {"error": "缺少 outcome 或 timing"})
                return

            selected_index = req_json.get("selected_index")
            if selected_index is not None:
                try:
                    selected_index = int(selected_index)
                except (TypeError, ValueError):
                    self._send_json(400, {"error": "selected_index 必须为整数"})
                    return

            custom_terms = state.learning.custom_sensitive_terms() if state.learning else []
            if any(privacy_redactor.is_sensitive(str(req_json.get(key) or ""), custom_terms=custom_terms)[0]
                   for key in ("original", "accepted", "rejected")):
                self._send_json(422, {"error": "敏感内容已拦截"})
                return
            fb_payload = {
                "request_id": request_id,
                "ts": int(time.time()),
                "outcome": outcome,
                "selected_index": selected_index,
                "original": str(req_json.get("original", "") or ""),
                "rejected": str(req_json.get("rejected", "") or ""),
                "accepted": str(req_json.get("accepted", "") or ""),
                "timing": timing,
            }
            # Persist learning before acknowledging. Timing-only messages may
            # arrive independently and must not consume the feedback receipt.
            if state.memory is not None and outcome == "accepted_other":
                try:
                    state.memory.learn_from_feedback(fb_payload)
                except (OSError, sqlite3.Error):
                    self._send_json(503, {"error": "反馈记录暂时无法保存"})
                    return
            if state.logger is not None:
                state.logger.enqueue_feedback({key: fb_payload[key] for key in (
                    "request_id", "ts", "outcome", "selected_index", "timing",
                )})
            self._send_json(200, {"ok": True, "request_id": request_id})

        def _handle_transform(self, req_json: Dict[str, Any]) -> None:
            text = str(req_json.get("text", ""))
            action = str(req_json.get("action", "convert")).lower()
            if action not in ("convert", "polish", "translate"):
                self._send_json(400, {"error": f"不支持的 action: {action}"})
                return
            if not text.strip():
                self._send_json(400, {"error": "输入文本不能为空"})
                return

            raw_options = req_json.get("options") if isinstance(req_json.get("options"), dict) else {}
            terms = raw_options.get("protected_terms") or []
            if not isinstance(terms, list) or not all(isinstance(term, str) for term in terms):
                self._send_json(400, {"error": "protected_terms 必须为字符串数组"})
                return
            if any(privacy_redactor.is_sensitive(str(field))[0] for field in [text, *terms]):
                self._send_json(422, {"error": "敏感内容已拦截"})
                return
            options = dict(raw_options)
            if "preserve_colloquial" not in options:
                options["preserve_colloquial"] = bool(state.config.get("preserve_colloquial", True))
            profile_id = req_json.get("profile_id")
            try:
                profile = state.resolve_profile(profile_id)
            except UpstreamError as e:
                self._send_json(e.status_code, {"error": str(e)})
                return

            matched_memory: List[Dict[str, Any]] = []
            if action == "convert" and state.memory is not None:
                try:
                    matched_memory = state.memory.match_top_k(text)
                except Exception as mem_err:
                    sys.stderr.write(f"[TypeFlowHost] Warning: memory match failed: {mem_err}\n")
                    matched_memory = []

            injected_terms = [str(m.get("term", "")) for m in matched_memory if m.get("term")]
            system_prompt = build_system_prompt(action, options, user_text=text, matched_memory=matched_memory)
            request_id = transform_log.generate_request_id()
            client_name = str(req_json.get("client", "") or self.headers.get("X-TypeFlow-Client", "") or "unknown").strip()

            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream; charset=utf-8")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Connection", "close")
            self.close_connection = True
            self.end_headers()

            start = time.perf_counter()
            ttft_ms: Optional[int] = None
            accumulated = ""

            try:
                streamer = shared_stream if action == "convert" else upstream_streamer
                for delta in streamer(profile, system_prompt, text):
                    if ttft_ms is None:
                        ttft_ms = int((time.perf_counter() - start) * 1000)
                    accumulated += delta
                    partials = parse_candidates(accumulated, text, action, options)
                    if partials:
                        self._send_sse_event({"type": "delta", "candidates": partials})

                total_ms = int((time.perf_counter() - start) * 1000)
                first_ms = ttft_ms if ttft_ms is not None else total_ms
                final_candidates = parse_candidates(accumulated, text, action, options)
                if not final_candidates:
                    self._send_sse_event({"type": "error", "message": "模型未返回有效文本"})
                else:
                    self._send_sse_event({
                        "type": "done",
                        "request_id": request_id,
                        "candidates": final_candidates,
                        "ttft_ms": first_ms,
                        "total_ms": total_ms,
                        "profile_id": profile.get("id", ""),
                    })
                    if state.logger is not None and client_name not in {"win-diagnostics", "macos-diagnostics", "ios-diagnostics"}:
                        try:
                            state.logger.enqueue_transform(
                                request_id=request_id,
                                ts=int(time.time()),
                                client=client_name,
                                profile_id=str(profile.get("id", "")),
                                action=action,
                                original_input=text,
                                raw_output=accumulated,
                                candidates=final_candidates,
                                options=options,
                                first_token_ms=first_ms,
                                total_ms=total_ms,
                                injected_memory=injected_terms,
                                model=str(profile.get("model", "")).strip(),
                                app_category=transform_log.normalize_app_category(req_json.get("app_category")),
                            )
                        except Exception as log_err:
                            sys.stderr.write(f"[TypeFlowHost] Warning: failed to enqueue transform log: {log_err}\n")
            except UpstreamError as e:
                self._send_sse_event({"type": "error", "message": str(e)})
            except BrokenPipeError:
                pass
            except Exception as e:
                try:
                    self._send_sse_event({"type": "error", "message": f"主机处理异常: {e}"})
                except BrokenPipeError:
                    pass

    return TypeFlowRequestHandler


def main() -> None:
    parser = argparse.ArgumentParser(description="TypeFlow Host Server (统一主机模型中转服务)")
    default_cfg = Path(__file__).resolve().parent / "config.json"
    parser.add_argument("--config", type=Path, default=default_cfg, help="配置文件路径")
    parser.add_argument("--host", type=str, default=None, help="监听地址（覆盖配置文件）")
    parser.add_argument("--port", type=int, default=None, help="监听端口（覆盖配置文件）")
    args = parser.parse_args()

    state = ServerState(args.config)
    host = args.host or str(state.config.get("host", "0.0.0.0"))
    port = args.port or int(state.config.get("port", 8765))

    server = ThreadingHTTPServer((host, port), make_handler(state))
    print(f"TypeFlow Host Server listening on http://{host}:{port}")
    print(f"Config loaded from: {args.config} ({len(state.config.get('profiles', []))} profiles)")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nShutting down TypeFlow Host Server...")
        server.server_close()
        state.close()


if __name__ == "__main__":
    main()
