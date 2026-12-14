#!/usr/bin/env python3
"""
TypeFlow Privacy Redactor — 敏感信息检测与脱敏模块（纯 Python 3 标准库，零依赖）

用作客户端本地脱敏规范的参考实现，同时作为 VPS 服务端的二次兜底防线，
确保验证码、银行卡号、身份证号、手机号、邮箱、各类密码、API Key / Token
以及中文家庭门牌地址不会进入学习引擎、个人词库或磁盘日志。
"""

from __future__ import annotations

import math
import re
from typing import Any, Dict, Iterable, Optional, Tuple

# 1. API Key / Token / Secret patterns
_API_KEY_PATTERNS = [
    re.compile(r"\bsk-[A-Za-z0-9_\-]{16,}\b"),
    re.compile(r"\bAQ\.[A-Za-z0-9_\-]{16,}\b"),
    re.compile(r"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}\b"),
    re.compile(r"\bAIza[0-9A-Za-z_\-]{20,}\b"),
    re.compile(r"\bAKIA[0-9A-Z]{16}\b"),
    re.compile(r"\btf_[0-9a-fA-F]{16,}\b"),
    re.compile(r"\bxox[baprs]-[0-9A-Za-z\-]{16,}\b"),
    re.compile(r"\beyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\b"),
    re.compile(r"Bearer\s+[A-Za-z0-9_\-\.=]{16,}", re.IGNORECASE),
    re.compile(r"-----BEGIN\s+[A-Z ]*PRIVATE KEY-----"),
]

# 2. Financial / Identity / Contact patterns
_CARD_RE = re.compile(r"(?<!\d)(?:\d[ \-]?){16,19}(?!\d)")
_CN_ID_RE = re.compile(
    r"(?<!\d)[1-9]\d{5}(?:19|20)\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])\d{3}[\dXx](?!\d)"
)
_CN_PHONE_RE = re.compile(r"(?<!\d)1[3-9]\d{9}(?!\d)")
_EMAIL_RE = re.compile(r"\b[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}\b")

# 3. Verification code / OTP
_PURE_OTP_RE = re.compile(r"^\d{4,8}$")
_OTP_CONTEXT_RE = re.compile(
    r"(?:验证码|校验码|动态码|安全码|口令|otp|verify|verification|code)",
    re.IGNORECASE,
)
_OTP_TOKEN_RE = re.compile(r"^[A-Za-z0-9]{4,8}$")

# 4. Password context cues
_PASSWORD_CONTEXT_RE = re.compile(
    r"(?:密码|口令|passcode|password|passwd|pwd|secret|token|apikey|api_key)",
    re.IGNORECASE,
)

# 5. Chinese home / street address patterns
_CN_ADDR_REGION_RE = re.compile(r"(?:省|市|区|县|镇|乡|街道|路|街|巷|弄|胡同|大道|小区|花园|公寓|大厦|广场|苑|村|里)")
_CN_ADDR_UNIT_RE = re.compile(r"(?:\d+|[一二三四五六七八九十百]+)\s*(?:号楼|号院|号|栋|幢|座|单元|室|楼|层)")

# 6. High-entropy token candidate
_TOKEN_CANDIDATE_RE = re.compile(r"[A-Za-z0-9!@#$%^&*()_+\-=\[\]{};:,.<>?/~`|\\]{12,}")

# 7. Sensitive application categories that must never enter learning
SENSITIVE_APP_CATEGORIES = frozenset({
    "password",
    "password_manager",
    "keychain",
    "vault",
    "bank",
    "banking",
    "finance",
    "payment",
    "wallet",
    "incognito",
    "private",
    "auth",
    "otp",
    "secret",
    "medical",
    "health",
})


def _luhn_valid(digits: str) -> bool:
    if not digits.isdigit() or not (16 <= len(digits) <= 19):
        return False
    total = 0
    reverse = digits[::-1]
    for idx, ch in enumerate(reverse):
        n = int(ch)
        if idx % 2 == 1:
            n *= 2
            if n > 9:
                n -= 9
        total += n
    return total % 10 == 0


def _cn_id_valid(id_str: str) -> bool:
    if len(id_str) != 18:
        return False
    weights = [7, 9, 10, 5, 8, 4, 2, 1, 6, 3, 7, 9, 10, 5, 8, 4, 2]
    check_map = "10X98765432"
    try:
        s = sum(int(id_str[i]) * weights[i] for i in range(17))
    except ValueError:
        return False
    return check_map[s % 11] == id_str[17].upper()


def _shannon_entropy(s: str) -> float:
    if not s:
        return 0.0
    freq: Dict[str, int] = {}
    for ch in s:
        freq[ch] = freq.get(ch, 0) + 1
    n = len(s)
    return -sum((c / n) * math.log2(c / n) for c in freq.values())


def _is_high_entropy_secret(token: str) -> bool:
    if len(token) < 12:
        return False
    # Avoid false positives on normal URLs or file paths with slashes
    if token.startswith(("http://", "https://", "/")):
        return False
    classes = 0
    if any("a" <= c <= "z" for c in token):
        classes += 1
    if any("A" <= c <= "Z" for c in token):
        classes += 1
    if any("0" <= c <= "9" for c in token):
        classes += 1
    if any(not c.isalnum() for c in token):
        classes += 1
    if classes < 3:
        return False
    return _shannon_entropy(token) >= 3.5


def is_sensitive(
    text: str,
    context_hint: str = "",
    custom_terms: Optional[Iterable[str]] = None,
) -> Tuple[bool, Optional[str]]:
    """
    判定单个文本片段是否包含敏感信息。
    返回 (True, category) 或 (False, None)。
    """
    s = (text or "").strip()
    if not s:
        return False, None
    ctx = (context_hint or "").strip()

    # Custom blocked terms
    if custom_terms:
        s_low = s.lower()
        for term in custom_terms:
            t = str(term or "").strip()
            if t and t.lower() in s_low:
                return True, "custom_sensitive"

    # API Keys / Tokens
    for pat in _API_KEY_PATTERNS:
        if pat.search(s):
            return True, "api_key"

    # Chinese ID card
    for m in _CN_ID_RE.finditer(s):
        if _cn_id_valid(m.group(0)):
            return True, "cn_id_card"

    # Bank card (16-19 digits, Luhn valid or common card BIN prefix)
    for m in _CARD_RE.finditer(s):
        digits = re.sub(r"[\s\-]", "", m.group(0))
        if _luhn_valid(digits) or (16 <= len(digits) <= 19 and digits.startswith(("4", "5", "62", "34", "37"))):
            return True, "bank_card"

    # Phone number / Email
    if _CN_PHONE_RE.search(s):
        return True, "phone"
    if _EMAIL_RE.search(s):
        return True, "email"

    # OTP / Verification code
    if re.search(r"(?:验证码|动态码|校验码|verification code|otp)\s*[:：]?\s*[a-z0-9]{4,8}", s, re.I):
        return True, "otp"
    if _PURE_OTP_RE.match(s):
        return True, "otp"
    if ctx and _OTP_CONTEXT_RE.search(ctx) and _OTP_TOKEN_RE.match(s) and any(c.isdigit() for c in s):
        return True, "otp"

    # Password context cue
    if re.search(r"(?:密码|口令|password|passwd|pwd|secret|token|api[_ ]?key)\s*(?:[:=：]|是)\s*\S+", s, re.I):
        return True, "password"
    if ctx and ctx != s and _PASSWORD_CONTEXT_RE.search(ctx) and len(s) >= 4:
        return True, "password"

    # High-entropy password / secret string
    for m in _TOKEN_CANDIDATE_RE.finditer(s):
        if _is_high_entropy_secret(m.group(0)):
            return True, "secret"

    # Chinese home / street address
    if _CN_ADDR_REGION_RE.search(s) and _CN_ADDR_UNIT_RE.search(s):
        return True, "address"
    if ctx and _CN_ADDR_REGION_RE.search(ctx) and _CN_ADDR_UNIT_RE.search(s):
        return True, "address"

    return False, None


def is_event_sensitive(
    event: Dict[str, Any],
    custom_terms: Optional[Iterable[str]] = None,
) -> Tuple[bool, Optional[str]]:
    """
    检查一条打字学习事件是否包含任何敏感字段。
    只要任一字段触发敏感判定，整条事件应直接静默丢弃。
    """
    app_category = str(event.get("app_category", "") or "").strip().lower()
    if app_category and app_category in SENSITIVE_APP_CATEGORIES:
        return True, "sensitive_app_category"

    prev_text = str(event.get("prev_text", "") or "")
    prev_context = str(event.get("prev_context", "") or "")
    previous = str(event.get("previous", "") or "")
    hint_ctx = prev_text or prev_context or previous
    fields_to_check = [
        (str(event.get("text", "") or ""), hint_ctx),
        (str(event.get("code", "") or ""), hint_ctx),
        (str(event.get("top1", "") or ""), hint_ctx),
        (prev_text, ""),
        (prev_context, ""),
        (previous, ""),
        (str(event.get("wrong_text", "") or ""), hint_ctx),
        (str(event.get("right_text", "") or ""), hint_ctx),
        (str(event.get("abandoned_code", "") or ""), hint_ctx),
        (str(event.get("final_code", "") or ""), hint_ctx),
        (str(event.get("final_text", "") or ""), hint_ctx),
        (str(event.get("raw_code", "") or ""), hint_ctx),
        (str(event.get("rejected", "") or ""), hint_ctx),
        (str(event.get("accepted", "") or ""), hint_ctx),
        (str(event.get("original_code", "") or ""), hint_ctx),
        (str(event.get("original_text", "") or ""), hint_ctx),
        (str(event.get("kept_text", "") or ""), hint_ctx),
    ]
    prev_words = event.get("prev_words")
    joined_prev_words = ""
    if isinstance(prev_words, list):
        word_parts = [w for w in prev_words if isinstance(w, str) and w.strip()]
        fields_to_check.extend((w, "") for w in word_parts)
        if word_parts:
            joined_prev_words = "".join(word_parts)
            fields_to_check.append((joined_prev_words, ""))
    drafts = event.get("drafts")
    if isinstance(drafts, list):
        fields_to_check.extend((draft, hint_ctx) for draft in drafts if isinstance(draft, str))
        for draft in drafts:
            if isinstance(draft, dict):
                fields_to_check.extend((str(draft.get(key) or ""), hint_ctx) for key in ("text", "code"))
    for value, hint in fields_to_check:
        if not value:
            continue
        flagged, reason = is_sensitive(value, context_hint=hint, custom_terms=custom_terms)
        if flagged:
            return True, reason

    # Also check combined previous context + text for split Chinese home addresses
    text = str(event.get("text", "") or event.get("final_text", "") or "")
    right_text = str(event.get("right_text", "") or "")
    wrong_text = str(event.get("wrong_text", "") or "")
    for prefix in (prev_text, prev_context, previous, joined_prev_words):
        if not prefix:
            continue
        for suffix in (text, right_text, wrong_text):
            if not suffix:
                continue
            flagged, reason = is_sensitive(prefix + suffix, custom_terms=custom_terms)
            if flagged:
                return True, reason

    return False, None


def redact_text(
    text: str,
    custom_terms: Optional[Iterable[str]] = None,
) -> str:
    """
    对自由文本进行就地打码（用于日志留痕等需要保留结构但屏蔽明文的场景）。
    """
    out = str(text or "")
    if not out:
        return out

    for pat in _API_KEY_PATTERNS:
        out = pat.sub("[REDACTED_KEY]", out)

    def _mask_cn_id(m: re.Match[str]) -> str:
        return "[REDACTED_ID]" if _cn_id_valid(m.group(0)) else m.group(0)

    def _mask_card(m: re.Match[str]) -> str:
        digits = re.sub(r"[\s\-]", "", m.group(0))
        return "[REDACTED_CARD]" if _luhn_valid(digits) else m.group(0)

    out = _CN_ID_RE.sub(_mask_cn_id, out)
    out = _CARD_RE.sub(_mask_card, out)
    out = _CN_PHONE_RE.sub("[REDACTED_PHONE]", out)
    out = _EMAIL_RE.sub("[REDACTED_EMAIL]", out)

    def _mask_secret(m: re.Match[str]) -> str:
        tok = m.group(0)
        return "[REDACTED_SECRET]" if _is_high_entropy_secret(tok) else tok

    out = _TOKEN_CANDIDATE_RE.sub(_mask_secret, out)

    if _CN_ADDR_REGION_RE.search(out) and _CN_ADDR_UNIT_RE.search(out):
        return "[REDACTED_ADDR]"

    if custom_terms:
        for term in custom_terms:
            t = str(term or "").strip()
            if t:
                out = re.sub(re.escape(t), "[REDACTED]", out, flags=re.IGNORECASE)

    return out
