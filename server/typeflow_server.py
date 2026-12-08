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
import http.client
import json
import os
import re
import shutil
import socket
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Callable, Dict, Generator, List, Optional, Tuple

LIST_PREFIX_RE = re.compile(r"^(?:[1-4][\.\)、]\s+|-\s+)")

DEFAULT_PROTECTED_TERMS = [
    "API", "SDK", "Git", "PR", "Docker", "Kubernetes", "Swift", "Python", "C#",
    "React", "TypeScript", "JavaScript", "JSON", "YAML", "SQL", "LLM",
    "Claude", "Gemini", "OpenAI", "macOS", "iOS", "Windows", "Xcode", "HTTP", "URL",
    "SSH", "CLI", "MCP", "Bug", "Issue", "Commit", "Branch", "Merge",
]


def build_system_prompt(action: str, options: Dict[str, Any]) -> str:
    suppress_period = bool(options.get("suppress_trailing_period", True))
    add_cjk_spacing = bool(options.get("add_cjk_spacing", True))
    enable_multi = bool(options.get("enable_multi_candidates", True))
    raw_terms = options.get("protected_terms")
    terms_list = raw_terms if isinstance(raw_terms, list) and raw_terms else DEFAULT_PROTECTED_TERMS
    terms = ", ".join(str(t).strip() for t in terms_list if str(t).strip())

    period_rule = (
        "句尾禁加句号（。/.），除非原文末尾自带。"
        if suppress_period
        else "自然使用标点。"
    )
    spacing_rule = (
        "中英/数字间加半角空格。"
        if add_cjk_spacing
        else "不额外插空格。"
    )

    if enable_multi and action == "convert":
        candidate_rule = (
            "第1行主结果；仅有同音/断句歧义时后续最多2行备选，无歧义只输出1行。禁序号、解释、引号、Markdown。"
        )
    else:
        candidate_rule = "只输出结果本身，禁解释、序号、引号、Markdown。"

    if action == "polish":
        return (
            f"文字润色（保持原语言与换行）。保留代码/URL/路径/技术词({terms})。{period_rule}{spacing_rule}{candidate_rule}"
        )

    if action == "translate":
        return (
            f"中英互译（中文/拼音译英文，英文译简体中文，保持换行）。保留代码/URL/路径/技术词({terms})。{period_rule}{spacing_rule}{candidate_rule}"
        )

    return (
        f"中英混输拼音转简体中文（支持全拼/简拼/连打/轻错拼）。严格保留英文/代码/命令/URL/路径/数字与保护词({terms})。{period_rule}{spacing_rule}{candidate_rule}"
    )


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


class UpstreamConnectionPool:
    """Thread-safe HTTP/HTTPS keep-alive pool to eliminate repeated TCP+TLS handshakes."""

    def __init__(self, max_idle_seconds: float = 55.0, max_per_host: int = 4):
        self._lock = threading.Lock()
        self._pools: Dict[Tuple[str, str, int], List[Tuple[http.client.HTTPConnection, float]]] = {}
        self._max_idle = max_idle_seconds
        self._max_per_host = max_per_host

    def acquire(self, scheme: str, host: str, port: int, timeout: int) -> Tuple[http.client.HTTPConnection, bool]:
        key = (scheme, host, port)
        now = time.monotonic()
        with self._lock:
            bucket = self._pools.get(key)
            while bucket:
                conn, last_used = bucket.pop()
                if now - last_used <= self._max_idle and conn.sock is not None:
                    conn.timeout = timeout
                    return conn, True
                try:
                    conn.close()
                except Exception:
                    pass
        return self._create(scheme, host, port, timeout), False

    def release(self, scheme: str, host: str, port: int, conn: http.client.HTTPConnection) -> None:
        if conn.sock is None:
            return
        key = (scheme, host, port)
        now = time.monotonic()
        with self._lock:
            bucket = self._pools.setdefault(key, [])
            if len(bucket) < self._max_per_host:
                bucket.append((conn, now))
                return
        try:
            conn.close()
        except Exception:
            pass

    @staticmethod
    def _create(scheme: str, host: str, port: int, timeout: int) -> http.client.HTTPConnection:
        if scheme == "https":
            return http.client.HTTPSConnection(host, port, timeout=timeout)
        return http.client.HTTPConnection(host, port, timeout=timeout)


_UPSTREAM_POOL = UpstreamConnectionPool()


def _enable_nodelay(conn: http.client.HTTPConnection) -> None:
    try:
        if conn.sock is not None:
            conn.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    except OSError:
        pass


def stream_upstream(
    profile: Dict[str, Any],
    system_prompt: str,
    user_text: str,
    timeout: int = 30,
) -> Generator[str, None, None]:
    provider = str(profile.get("provider", "openai")).lower()
    req = build_upstream_request(profile, system_prompt, user_text)
    parsed = urllib.parse.urlsplit(req.full_url)
    scheme = parsed.scheme.lower()
    host = parsed.hostname or ""
    port = parsed.port or (443 if scheme == "https" else 80)
    path = parsed.path or "/"
    if parsed.query:
        path = f"{path}?{parsed.query}"

    headers = {k: v for k, v in req.header_items()}
    headers["Connection"] = "keep-alive"
    body = req.data or b""

    # Retry once if a pooled keep-alive connection was closed by remote peer
    conn: Optional[http.client.HTTPConnection] = None
    resp: Optional[http.client.HTTPResponse] = None
    for attempt in range(2):
        conn, reused = _UPSTREAM_POOL.acquire(scheme, host, port, timeout)
        try:
            conn.request("POST", path, body=body, headers=headers)
            _enable_nodelay(conn)
            resp = conn.getresponse()
            break
        except (http.client.HTTPException, OSError) as e:
            try:
                conn.close()
            except Exception:
                pass
            conn = None
            if reused and attempt == 0:
                continue
            raise UpstreamError(502, f"无法连接上游模型: {e}") from e

    assert conn is not None and resp is not None
    reusable = False
    try:
        if not (200 <= resp.status < 300):
            err_body = resp.read().decode("utf-8", errors="ignore")[:240]
            reusable = not resp.will_close
            raise UpstreamError(resp.status, f"上游模型错误 (HTTP {resp.status}): {err_body}")

        for raw_line in resp:
            line = raw_line.decode("utf-8", errors="ignore").strip()
            if not line.startswith("data:"):
                continue
            payload = line[5:].strip()
            if not payload:
                continue
            if payload == "[DONE]":
                break
            delta = _extract_delta(payload, provider)
            if delta:
                yield delta

        # Drain any trailing bytes so the connection stays clean for keep-alive reuse
        if not resp.isclosed():
            resp.read()
        reusable = not resp.will_close
    except UpstreamError:
        raise
    except (http.client.HTTPException, OSError) as e:
        raise UpstreamError(502, f"上游流式连接中断: {e}") from e
    finally:
        if reusable:
            _UPSTREAM_POOL.release(scheme, host, port, conn)
        else:
            try:
                conn.close()
            except Exception:
                pass


class ServerState:
    def __init__(self, config_path: Path):
        self.config_path = config_path
        self.config: Dict[str, Any] = {}
        self.reload()

    def reload(self) -> None:
        if not self.config_path.exists():
            example = self.config_path.parent / "config.example.json"
            if example.exists():
                shutil.copyfile(example, self.config_path)
            else:
                raise FileNotFoundError(f"配置文件不存在: {self.config_path}")
        with self.config_path.open("r", encoding="utf-8") as f:
            self.config = json.load(f)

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
    class TypeFlowRequestHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        disable_nagle_algorithm = True

        def log_message(self, format: str, *args: Any) -> None:
            sys.stderr.write(f"[TypeFlowHost] {self.address_string()} - {format % args}\n")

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
            path = self.path.split("?", 1)[0]
            if path == "/health":
                self._send_json(200, {
                    "ok": True,
                    "service": "TypeFlow Host Server",
                    "version": "0.2.0",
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

            self._send_json(404, {"error": f"未知路径: {path}"})

        def do_POST(self) -> None:
            path = self.path.split("?", 1)[0]
            if not self._check_auth():
                return

            length = int(self.headers.get("Content-Length", "0") or "0")
            raw_body = self.rfile.read(length) if length > 0 else b"{}"
            try:
                req_json = json.loads(raw_body.decode("utf-8"))
            except json.JSONDecodeError:
                self._send_json(400, {"error": "请求体不是有效的 JSON"})
                return

            if path == "/v1/reload":
                try:
                    state.reload()
                    self._send_json(200, {"ok": True, "profile_count": len(state.config.get("profiles", []))})
                except Exception as e:
                    self._send_json(500, {"error": str(e)})
                return

            if path == "/v1/transform":
                self._handle_transform(req_json)
                return

            self._send_json(404, {"error": f"未知路径: {path}"})

        def _handle_transform(self, req_json: Dict[str, Any]) -> None:
            text = str(req_json.get("text", ""))
            action = str(req_json.get("action", "convert")).lower()
            if action not in ("convert", "polish", "translate"):
                self._send_json(400, {"error": f"不支持的 action: {action}"})
                return
            if not text.strip():
                self._send_json(400, {"error": "输入文本不能为空"})
                return

            options = req_json.get("options") if isinstance(req_json.get("options"), dict) else {}
            profile_id = req_json.get("profile_id")
            try:
                profile = state.resolve_profile(profile_id)
            except UpstreamError as e:
                self._send_json(e.status_code, {"error": str(e)})
                return

            system_prompt = build_system_prompt(action, options)

            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream; charset=utf-8")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Connection", "close")
            self.end_headers()

            start = time.perf_counter()
            ttft_ms: Optional[int] = None
            accumulated = ""

            try:
                for delta in upstream_streamer(profile, system_prompt, text):
                    if ttft_ms is None:
                        ttft_ms = int((time.perf_counter() - start) * 1000)
                    accumulated += delta
                    partials = parse_candidates(accumulated, text, action, options)
                    if partials:
                        self._send_sse_event({"type": "delta", "candidates": partials})

                total_ms = int((time.perf_counter() - start) * 1000)
                final_candidates = parse_candidates(accumulated, text, action, options)
                if not final_candidates:
                    self._send_sse_event({"type": "error", "message": "模型未返回有效文本"})
                else:
                    self._send_sse_event({
                        "type": "done",
                        "candidates": final_candidates,
                        "ttft_ms": ttft_ms if ttft_ms is not None else total_ms,
                        "total_ms": total_ms,
                        "profile_id": profile.get("id", ""),
                    })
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


if __name__ == "__main__":
    main()
