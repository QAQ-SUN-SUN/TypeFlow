#!/usr/bin/env python3
"""Build compact offline Chinese & English dictionaries for the TypeFlow iOS keyboard extension.

Reads rime-ice `8105.dict.yaml` (all standard Chinese characters) and `base.dict.yaml`
(top frequent multi-character words) to emit `ios/Shared/Resources/pinyin_core.tsv`,
and reads `en_dicts/en.dict.yaml` + `en_dicts/en_ext.dict.yaml` to emit
`ios/Shared/Resources/en_core.tsv` for mixed Chinese-English input.

Output format (UTF-8, LF):
    pinyin_core.tsv: <space-separated-pinyin>\t<word1>,<word2>,...
    en_core.tsv:     <lowercase_key>\t<Display1>,<Display2>,...
"""

from __future__ import annotations

import argparse
from collections import defaultdict
from pathlib import Path
import re
import sys

VALID_PINYIN_RE = re.compile(r"^[a-z]+( [a-z]+)*$")
VALID_EN_KEY_RE = re.compile(r"^[a-z]{2,20}$")

# Curated high-frequency developer, brand, and daily words with canonical casing.
# Each entry maps lowercase lookup key -> ordered display variants.
CURATED_EN_WORDS: dict[str, list[str]] = {
    # Brands, platforms & AI
    "typeflow": ["TypeFlow"],
    "iphone": ["iPhone"],
    "ipad": ["iPad"],
    "ipados": ["iPadOS"],
    "ios": ["iOS"],
    "macos": ["macOS"],
    "macbook": ["MacBook"],
    "imac": ["iMac"],
    "airpods": ["AirPods"],
    "watchos": ["watchOS"],
    "visionos": ["visionOS"],
    "apple": ["Apple", "apple"],
    "xcode": ["Xcode"],
    "swift": ["Swift", "swift"],
    "swiftui": ["SwiftUI"],
    "uikit": ["UIKit"],
    "altstore": ["AltStore"],
    "sidestore": ["SideStore"],
    "testflight": ["TestFlight"],
    "github": ["GitHub"],
    "gitlab": ["GitLab"],
    "google": ["Google"],
    "gemini": ["Gemini"],
    "claude": ["Claude"],
    "openai": ["OpenAI"],
    "chatgpt": ["ChatGPT"],
    "deepseek": ["DeepSeek"],
    "anthropic": ["Anthropic"],
    "cursor": ["Cursor", "cursor"],
    "copilot": ["Copilot"],
    "android": ["Android"],
    "windows": ["Windows", "windows"],
    "linux": ["Linux"],
    "ubuntu": ["Ubuntu"],
    "debian": ["Debian"],
    "microsoft": ["Microsoft"],
    "vscode": ["VS Code"],
    "docker": ["Docker", "docker"],
    "kubernetes": ["Kubernetes"],
    "k8s": ["K8s"],
    "cloudflare": ["Cloudflare"],
    "tailscale": ["Tailscale"],
    "homebrew": ["Homebrew"],
    "rime": ["Rime"],
    "wechat": ["WeChat"],
    "alipay": ["Alipay"],
    "bilibili": ["Bilibili"],
    "taobao": ["Taobao"],
    "tiktok": ["TikTok"],
    "youtube": ["YouTube"],
    "twitter": ["Twitter"],
    "instagram": ["Instagram"],
    "telegram": ["Telegram"],
    "discord": ["Discord"],
    "slack": ["Slack"],
    "notion": ["Notion"],
    "figma": ["Figma"],
    "spotify": ["Spotify"],
    "netflix": ["Netflix"],
    "amazon": ["Amazon"],
    "nvidia": ["NVIDIA"],
    "intel": ["Intel"],
    "amd": ["AMD"],
    "arm": ["ARM", "arm"],
    # Languages, frameworks & infra
    "python": ["Python", "python"],
    "typescript": ["TypeScript"],
    "javascript": ["JavaScript"],
    "react": ["React", "react"],
    "nextjs": ["Next.js"],
    "nodejs": ["Node.js"],
    "vue": ["Vue"],
    "angular": ["Angular"],
    "svelte": ["Svelte"],
    "rust": ["Rust", "rust"],
    "golang": ["Golang"],
    "java": ["Java"],
    "kotlin": ["Kotlin"],
    "dart": ["Dart"],
    "flutter": ["Flutter"],
    "ruby": ["Ruby", "ruby"],
    "php": ["PHP"],
    "nginx": ["Nginx"],
    "redis": ["Redis"],
    "mysql": ["MySQL"],
    "postgres": ["Postgres"],
    "postgresql": ["PostgreSQL"],
    "sqlite": ["SQLite"],
    "mongodb": ["MongoDB"],
    "graphql": ["GraphQL"],
    "webpack": ["Webpack"],
    "vite": ["Vite"],
    "eslint": ["ESLint"],
    "prettier": ["Prettier"],
    "markdown": ["Markdown"],
    "latex": ["LaTeX"],
    # Common developer acronyms & terms
    "api": ["API"],
    "sdk": ["SDK"],
    "cli": ["CLI"],
    "gui": ["GUI"],
    "ssh": ["SSH"],
    "ssl": ["SSL"],
    "tls": ["TLS"],
    "http": ["HTTP"],
    "https": ["HTTPS"],
    "url": ["URL"],
    "uri": ["URI"],
    "dns": ["DNS"],
    "vpn": ["VPN"],
    "cdn": ["CDN"],
    "tcp": ["TCP"],
    "udp": ["UDP"],
    "ip": ["IP"],
    "id": ["ID"],
    "os": ["OS"],
    "ui": ["UI"],
    "ux": ["UX"],
    "qa": ["QA"],
    "ci": ["CI"],
    "cd": ["CD"],
    "pr": ["PR"],
    "mr": ["MR"],
    "db": ["DB"],
    "sql": ["SQL"],
    "json": ["JSON"],
    "yaml": ["YAML"],
    "toml": ["TOML"],
    "xml": ["XML"],
    "html": ["HTML"],
    "css": ["CSS"],
    "svg": ["SVG"],
    "png": ["PNG"],
    "jpg": ["JPG"],
    "jpeg": ["JPEG"],
    "webp": ["WebP"],
    "gif": ["GIF"],
    "mp3": ["MP3"],
    "mp4": ["MP4"],
    "pdf": ["PDF"],
    "csv": ["CSV"],
    "tsv": ["TSV"],
    "zip": ["ZIP", "zip"],
    "ipa": ["IPA"],
    "dmg": ["DMG"],
    "exe": ["EXE"],
    "apk": ["APK"],
    "llm": ["LLM"],
    "mcp": ["MCP"],
    "rag": ["RAG"],
    "gpu": ["GPU"],
    "cpu": ["CPU"],
    "ram": ["RAM"],
    "ssd": ["SSD"],
    "usb": ["USB"],
    "wifi": ["WiFi"],
    "ai": ["AI"],
    "ml": ["ML"],
    "ar": ["AR"],
    "vr": ["VR"],
    "iot": ["IoT"],
    "jwt": ["JWT"],
    "oauth": ["OAuth"],
    "regex": ["Regex", "regex"],
    "cron": ["Cron", "cron"],
    "git": ["Git", "git"],
    "npm": ["npm"],
    "pnpm": ["pnpm"],
    "yarn": ["yarn"],
    "pip": ["pip"],
    "brew": ["brew"],
    "sudo": ["sudo"],
    "curl": ["curl"],
    "grep": ["grep"],
    "tmux": ["tmux"],
    "vim": ["Vim", "vim"],
    "neovim": ["Neovim"],
    "ok": ["OK", "ok"],
    "app": ["App", "app"],
    "apps": ["Apps", "apps"],
    "bug": ["Bug", "bug"],
    "bugs": ["Bugs", "bugs"],
    "issue": ["Issue", "issue"],
    "commit": ["Commit", "commit"],
    "branch": ["Branch", "branch"],
    "merge": ["Merge", "merge"],
    "rebase": ["rebase"],
    "cherry": ["cherry"],
    "deploy": ["deploy"],
    "build": ["build"],
    "debug": ["debug"],
    "release": ["release"],
    "version": ["version"],
    "update": ["update"],
    "upgrade": ["upgrade"],
    "install": ["install"],
    "download": ["download"],
    "upload": ["upload"],
    "config": ["config"],
    "server": ["server"],
    "client": ["client"],
    "backend": ["backend"],
    "frontend": ["frontend"],
    "database": ["database"],
    "endpoint": ["endpoint"],
    "protocol": ["protocol"],
    "callback": ["callback"],
    "delegate": ["delegate"],
    "async": ["async"],
    "await": ["await"],
    "struct": ["struct"],
    "default": ["default"],
    "profile": ["profile"],
    "settings": ["settings"],
    "feature": ["feature"],
    "support": ["support"],
    "project": ["project"],
    "package": ["package"],
    "library": ["library"],
    "manager": ["manager"],
    "terminal": ["terminal"],
    "console": ["console"],
    "keyboard": ["keyboard"],
    "network": ["network"],
    "service": ["service"],
    "request": ["request"],
    "response": ["response"],
    "message": ["message"],
    "account": ["account"],
    "password": ["password"],
    "security": ["security"],
    "privacy": ["privacy"],
    "session": ["session"],
    "sandbox": ["sandbox"],
    "latency": ["latency"],
    "timeout": ["timeout"],
    "payload": ["payload"],
    "fallback": ["fallback"],
    "workflow": ["workflow"],
    "pipeline": ["pipeline"],
    "snapshot": ["snapshot"],
    "artifact": ["artifact"],
    "metadata": ["metadata"],
    "checksum": ["checksum"],
    "manifest": ["manifest"],
    "software": ["software"],
    "hardware": ["hardware"],
    "platform": ["platform"],
    "framework": ["framework"],
    "template": ["template"],
    "component": ["component"],
    "function": ["function"],
    "variable": ["variable"],
    "constant": ["constant"],
    "property": ["property"],
    "schedule": ["schedule"],
    "calendar": ["calendar"],
    "feedback": ["feedback"],
    "progress": ["progress"],
    "priority": ["priority"],
    "document": ["document"],
    "summary": ["summary"],
    "comment": ["comment"],
    "history": ["history"],
    "browser": ["browser"],
    "website": ["website"],
    "desktop": ["desktop"],
    "display": ["display"],
    "battery": ["battery"],
    "storage": ["storage"],
    "connect": ["connect"],
    "preview": ["preview"],
    "refresh": ["refresh"],
    "restart": ["restart"],
    "restore": ["restore"],
    "confirm": ["confirm"],
    "publish": ["publish"],
    "compile": ["compile"],
    "execute": ["execute"],
    "monitor": ["monitor"],
    "optimize": ["optimize"],
    "refactor": ["refactor"],
    "benchmark": ["benchmark"],
    "localhost": ["localhost"],
    "workspace": ["workspace"],
    "developer": ["developer"],
    "engineer": ["engineer"],
    "algorithm": ["algorithm"],
    "container": ["container"],
    "dashboard": ["dashboard"],
    "directory": ["directory"],
    "extension": ["extension"],
    "interface": ["interface"],
    "middleware": ["middleware"],
    "parameter": ["parameter"],
    "processor": ["processor"],
    "prototype": ["prototype"],
    "reference": ["reference"],
    "rendering": ["rendering"],
    "simulator": ["simulator"],
    "streaming": ["streaming"],
    "structure": ["structure"],
    "timestamp": ["timestamp"],
    "translate": ["translate"],
    "clipboard": ["clipboard"],
    "assistant": ["assistant"],
    "available": ["available"],
    "different": ["different"],
    "important": ["important"],
    "knowledge": ["knowledge"],
    "something": ["something"],
    "sometimes": ["sometimes"],
    "therefore": ["therefore"],
    "wonderful": ["wonderful"],
    "yesterday": ["yesterday"],
    "tomorrow": ["tomorrow"],
    "afternoon": ["afternoon"],
    "breakfast": ["breakfast"],
    "everybody": ["everybody"],
    "excellent": ["excellent"],
    "beautiful": ["beautiful"],
    "community": ["community"],
    "education": ["education"],
    "financial": ["financial"],
    "marketing": ["marketing"],
    "necessary": ["necessary"],
    "operation": ["operation"],
    "otherwise": ["otherwise"],
    "potential": ["potential"],
    "practical": ["practical"],
    "precision": ["precision"],
    "questions": ["questions"],
    "recommend": ["recommend"],
    "situation": ["situation"],
    "statement": ["statement"],
    "technical": ["technical"],
    "temporary": ["temporary"],
    "universal": ["universal"],
    "unlimited": ["unlimited"],
    "hello": ["hello"],
    "world": ["world"],
    "thanks": ["thanks"],
    "please": ["please"],
    "morning": ["morning"],
    "evening": ["evening"],
    "tonight": ["tonight"],
    "weekend": ["weekend"],
    "meeting": ["meeting"],
    "welcome": ["welcome"],
    "awesome": ["awesome"],
    "perfect": ["perfect"],
    "amazing": ["amazing"],
    "weather": ["weather"],
    "picture": ["picture"],
    "channel": ["channel"],
    "company": ["company"],
    "country": ["country"],
    "english": ["English", "english"],
    "chinese": ["Chinese", "chinese"],
    "language": ["language"],
    "science": ["science"],
    "student": ["student"],
    "teacher": ["teacher"],
    "college": ["college"],
    "airport": ["airport"],
    "station": ["station"],
    "kitchen": ["kitchen"],
    "bedroom": ["bedroom"],
    "holiday": ["holiday"],
    "birthday": ["birthday"],
    "payment": ["payment"],
    "receipt": ["receipt"],
    "invoice": ["invoice"],
    "delivery": ["delivery"],
    "tracking": ["tracking"],
    "shipping": ["shipping"],
    "discount": ["discount"],
    "premium": ["premium"],
    "regular": ["regular"],
    "special": ["special"],
    "general": ["general"],
    "private": ["private"],
    "personal": ["personal"],
    "business": ["business"],
    "official": ["official"],
    "original": ["original"],
    "complete": ["complete"],
    "continue": ["continue"],
    "address": ["address"],
    "problem": ["problem"],
    "question": ["question"],
    "remember": ["remember"],
    "research": ["research"],
    "solution": ["solution"],
    "standard": ["standard"],
    "strategy": ["strategy"],
    "strength": ["strength"],
    "thinking": ["thinking"],
    "thousand": ["thousand"],
    "together": ["together"],
    "training": ["training"],
    "transfer": ["transfer"],
    "universe": ["universe"],
    "username": ["username"],
    "wireless": ["wireless"],
    "workshop": ["workshop"],
    "yourself": ["yourself"],
    "everyone": ["everyone"],
    "computer": ["computer"],
    "customer": ["customer"],
    "hospital": ["hospital"],
    "industry": ["industry"],
    "internet": ["internet"],
    "medicine": ["medicine"],
    "midnight": ["midnight"],
    "mountain": ["mountain"],
    "national": ["national"],
    "notebook": ["notebook"],
    "possible": ["possible"],
    "practice": ["practice"],
    "previous": ["previous"],
    "separate": ["separate"],
    "sentence": ["sentence"],
}

INFLECTION_SUFFIXES = (
    "ies", "ied", "ing", "ers", "est", "ity", "ion", "ous", "ive",
    "ful", "less", "ment", "ness", "able", "ible", "ly", "ed", "es", "er", "s",
)


def parse_rime_dict(path: Path) -> list[tuple[str, str, int]]:
    entries: list[tuple[str, str, int]] = []
    in_body = False
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not in_body:
            if line == "...":
                in_body = True
            continue
        if not line or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) < 2:
            continue
        term = parts[0].strip()
        pinyin = " ".join(parts[1].strip().lower().split())
        if not term or not VALID_PINYIN_RE.match(pinyin):
            continue
        weight = 1
        if len(parts) >= 3:
            try:
                weight = max(0, int(parts[2].strip()))
            except ValueError:
                weight = 1
        entries.append((term, pinyin, weight))
    return entries


# High-frequency everyday spoken Chinese phrases boosted above news/encyclopedia outliers
# so abbreviated initials (e.g. nh->你好, zd->知道, ws->我是, wzmzd->我怎么知道) rank #1.
CONVERSATIONAL_BOOST: list[tuple[str, str, int]] = [
    ("你好", "ni hao", 960000),
    ("知道", "zhi dao", 960000),
    ("真的", "zhen de", 950000),
    ("怎么", "zen me", 960000),
    ("这么", "zhe me", 940000),
    ("什么", "shen me", 960000),
    ("我是", "wo shi", 960000),
    ("晚上", "wan shang", 950000),
    ("网上", "wang shang", 930000),
    ("我们", "wo men", 960000),
    ("你们", "ni men", 950000),
    ("他们", "ta men", 950000),
    ("中国", "zhong guo", 960000),
    ("这个", "zhe ge", 955000),
    ("那个", "na ge", 950000),
    ("今天", "jin tian", 960000),
    ("明天", "ming tian", 960000),
    ("昨天", "zuo tian", 955000),
    ("现在", "xian zai", 960000),
    ("已经", "yi jing", 960000),
    ("可以", "ke yi", 960000),
    ("没有", "mei you", 960000),
    ("不是", "bu shi", 960000),
    ("不要", "bu yao", 955000),
    ("好的", "hao de", 960000),
    ("谢谢", "xie xie", 960000),
    ("再见", "zai jian", 950000),
    ("拜拜", "bai bai", 950000),
    ("哈哈", "ha ha", 955000),
    ("喜欢", "xi huan", 960000),
    ("觉得", "jue de", 960000),
    ("应该", "ying gai", 955000),
    ("可能", "ke neng", 955000),
    ("一定", "yi ding", 950000),
    ("就是", "jiu shi", 960000),
    ("其实", "qi shi", 955000),
    ("但是", "dan shi", 955000),
    ("因为", "yin wei", 955000),
    ("所以", "suo yi", 955000),
    ("如果", "ru guo", 955000),
    ("还是", "hai shi", 955000),
    ("然后", "ran hou", 955000),
    ("一起", "yi qi", 955000),
    ("一下", "yi xia", 955000),
    ("非常", "fei chang", 955000),
    ("特别", "te bie", 950000),
    ("有点", "you dian", 950000),
    ("马上", "ma shang", 950000),
    ("刚才", "gang cai", 950000),
    ("吃饭", "chi fan", 950000),
    ("睡觉", "shui jiao", 950000),
    ("回家", "hui jia", 950000),
    ("开心", "kai xin", 950000),
    ("无语", "wu yu", 945000),
    ("厉害", "li hai", 950000),
    ("不错", "bu cuo", 950000),
    ("早安", "zao an", 945000),
    ("晚安", "wan an", 950000),
    ("加油", "jia you", 950000),
    ("听见", "ting jian", 940000),
    ("为什么", "wei shen me", 960000),
    ("不知道", "bu zhi dao", 960000),
    ("我怎么", "wo zen me", 955000),
    ("我知道", "wo zhi dao", 955000),
    ("怎么办", "zen me ban", 955000),
    ("怎么样", "zen me yang", 955000),
    ("没问题", "mei wen ti", 955000),
    ("没关系", "mei guan xi", 955000),
    ("对不起", "dui bu qi", 955000),
    ("等一下", "deng yi xia", 950000),
    ("在干嘛", "zai gan ma", 945000),
    ("干嘛呢", "gan ma ne", 945000),
    ("太好了", "tai hao le", 945000),
    ("差不多", "cha bu duo", 945000),
    ("不好意思", "bu hao yi si", 960000),
    ("我不知道", "wo bu zhi dao", 960000),
    ("什么时候", "shen me shi hou", 960000),
    ("没有问题", "mei you wen ti", 945000),
    ("我怎么知道", "wo zen me zhi dao", 960000),
    ("你什么时候", "ni shen me shi hou", 950000),
    ("不好意思啊", "bu hao yi si a", 945000),
]


def build_core_dict(
    char_dict: Path,
    base_dict: Path,
    ext_dict: Path | None,
    output: Path,
    max_words: int = 75000,
    max_per_pinyin: int = 30,
) -> tuple[int, int]:
    # 1. Keep all standard single characters from 8105 (grouped by syllable)
    grouped: dict[str, dict[str, int]] = defaultdict(dict)
    char_entries = parse_rime_dict(char_dict)
    for term, pinyin, weight in char_entries:
        if len(term) != 1:
            continue
        prev = grouped[pinyin].get(term, -1)
        if weight > prev:
            grouped[pinyin][term] = weight

    # 2. Pick top frequent 2..5-char words from base.dict.yaml + ext.dict.yaml
    multi: list[tuple[str, str, int]] = []
    source_dicts = [base_dict]
    if ext_dict is not None and ext_dict.exists():
        source_dicts.append(ext_dict)

    for src in source_dicts:
        for term, pinyin, weight in parse_rime_dict(src):
            if 2 <= len(term) <= 5 and weight > 0 and len(pinyin.split(" ")) == len(term):
                multi.append((term, pinyin, weight))

    multi.sort(key=lambda item: (-item[2], len(item[0]), item[1], item[0]))

    added_words = 0
    seen_pairs: set[tuple[str, str]] = set()
    for term, pinyin, weight in multi:
        if added_words >= max_words:
            break
        pair = (pinyin, term)
        if pair in seen_pairs:
            continue
        bucket = grouped[pinyin]
        if len(bucket) >= max_per_pinyin:
            continue
        seen_pairs.add(pair)
        bucket[term] = max(bucket.get(term, 0), weight)
        added_words += 1

    # 2.5 Apply everyday spoken Chinese boost so daily chat phrases outrank legacy news outliers
    for term, pinyin, boost_weight in CONVERSATIONAL_BOOST:
        bucket = grouped[pinyin]
        bucket[term] = max(bucket.get(term, 0), boost_weight + 25_000_000)

    # 3. Emit single syllables first (by highest char weight), then multi-syllable words
    #    sorted by highest word frequency descending so iOS initials/T9/continuation indexes
    #    always prioritize the most common conversational phrases (e.g. 怎么/知道/你好/我怎么).
    output.parent.mkdir(parents=True, exist_ok=True)
    lines: list[str] = []
    total_terms = 0
    single_keys = [p for p in grouped.keys() if " " not in p]
    multi_keys = [p for p in grouped.keys() if " " in p]
    single_keys.sort(key=lambda p: (-max(grouped[p].values(), default=0), p))
    multi_keys.sort(key=lambda p: (-max(grouped[p].values(), default=0), p.count(" "), p))

    for pinyin in single_keys + multi_keys:
        items = sorted(grouped[pinyin].items(), key=lambda kv: (-kv[1], kv[0]))
        limit = 120 if " " not in pinyin else max_per_pinyin
        words = [term for term, _ in items[:limit]]
        if not words:
            continue
        lines.append(f"{pinyin}\t{','.join(words)}")
        total_terms += len(words)

    output.write_text("\n".join(lines) + "\n", encoding="utf-8")
    return len(lines), total_terms


def parse_en_rime_dict(path: Path) -> list[tuple[str, str]]:
    """Parse a rime-ice English dictionary YAML returning (display, lowercase_key) pairs."""
    entries: list[tuple[str, str]] = []
    in_body = False
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not in_body:
            if line == "...":
                in_body = True
            continue
        if not line or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) < 2:
            continue
        display = parts[0].strip()
        code = parts[1].strip().lower()
        if not display or "," in display or "\t" in display:
            continue
        if not VALID_EN_KEY_RE.match(code):
            continue
        entries.append((display, code))
    return entries


def _is_inflection(word: str, known_stems: set[str]) -> bool:
    if len(word) <= 4:
        return False
    for suf in INFLECTION_SUFFIXES:
        if word.endswith(suf):
            base = word[: -len(suf)]
            if len(base) >= 3 and (
                base in known_stems
                or (base + "e") in known_stems
                or (suf in ("ies", "ied") and (base + "y") in known_stems)
            ):
                return True
    return False


def build_en_core_dict(
    en_dict: Path,
    en_ext_dict: Path | None,
    output: Path,
    max_keys: int = 6000,
) -> tuple[int, int]:
    """Build compact mixed Chinese-English dictionary preserving canonical casing."""
    buckets: dict[str, list[str]] = {}
    priority: dict[str, int] = {}

    def add_display(key: str, display: str, prio: int, max_variants: int = 2) -> None:
        if not VALID_EN_KEY_RE.match(key):
            return
        if not display or "," in display or "\t" in display or len(display) > 24:
            return
        lst = buckets.setdefault(key, [])
        if display not in lst and len(lst) < max_variants:
            lst.append(display)
        prev_prio = priority.get(key, 999)
        if prio < prev_prio:
            priority[key] = prio

    # 1. Curated core developer / tech / daily words (highest priority)
    for key, displays in CURATED_EN_WORDS.items():
        if not VALID_EN_KEY_RE.match(key):
            continue
        for disp in displays[:2]:
            add_display(key, disp, prio=0)

    # 2. Parse en_ext.dict.yaml (tech, brands, abbreviations, months, keys)
    if en_ext_dict is not None and en_ext_dict.exists():
        ext_grouped: dict[str, list[str]] = defaultdict(list)
        for display, code in parse_en_rime_dict(en_ext_dict):
            # Skip verbose multi-word expansions (e.g. "iPhone 18 Pro Max", "Hypertext Transfer Protocol")
            if display.count(" ") > 1 or len(display) > 20:
                continue
            if display not in ext_grouped[code]:
                ext_grouped[code].append(display)
        for code, displays in ext_grouped.items():
            # Prefer display matching the key case-insensitively first (e.g. "iPhone", "macOS", "GitHub")
            displays.sort(key=lambda d: (0 if d.lower() == code else 1, len(d), d))
            for disp in displays[:2]:
                is_exact_match = disp.lower() == code
                # Do not pollute curated canonical terms with multi-word en_ext variants like "macOS Tahoe"
                if priority.get(code, 999) == 0 and not is_exact_match:
                    continue
                add_display(code, disp, prio=1 if is_exact_match else 2)

    # 3. Parse en.dict.yaml and rank across the entire alphabet to fill up to max_keys
    en_entries = parse_en_rime_dict(en_dict)
    en_grouped: dict[str, list[str]] = defaultdict(list)
    for display, code in en_entries:
        if display.count(" ") > 0:
            continue
        if display not in en_grouped[code]:
            en_grouped[code].append(display)

    all_en_stems = set(en_grouped.keys())

    # Merge canonical variants for keys already seeded by curated / en_ext
    for code, displays in en_grouped.items():
        if code in buckets:
            for disp in displays:
                # Only add lowercase fallback if curated/ext had capitalized/acronym and word is a regular English word
                if disp.islower() and len(buckets[code]) < 2 and len(code) >= 3:
                    add_display(code, disp, prio=priority[code])

    # Score remaining en.dict.yaml words evenly across a..z (no alphabetical bias!)
    scored_remaining: list[tuple[tuple[int, int, int, str], str, list[str]]] = []
    for code, displays in en_grouped.items():
        if code in buckets:
            continue
        primary = displays[0]
        is_mixed_case = any(c.isupper() for c in primary[1:])  # e.g. iOS, macOS, WiFi
        is_all_upper = primary.isupper() and 2 <= len(primary) <= 5
        is_title_only = primary[0].isupper() and primary[1:].islower()
        is_lower = primary.islower()
        inflected = _is_inflection(code, all_en_stems)

        # Tier ordering:
        # 10: mixed-case / short acronyms (WiFi, NASA, DNA, FAQ...)
        # 20: lowercase root words of len 3..5 (the, and, hello, world, time, work, code...)
        # 25: lowercase 2-letter words (ok, go, hi, no, up, in, on, to, we, me...)
        # 30: lowercase root words of len 6 (system, server, friend, family, people...)
        # 35: lowercase inflected words of len 4..5 (apps, days, done, goes, made...)
        # 40: lowercase root words of len 7 (example, weather, morning, project...)
        # 50: lowercase inflected words of len 6
        # 60: title-case proper nouns of len 3..6 (China, Japan, April, Monday...)
        # 70: longer words
        if is_mixed_case:
            tier = 10
        elif is_all_upper:
            tier = 12
        elif is_lower and not inflected and 3 <= len(code) <= 5:
            tier = 20
        elif is_lower and len(code) == 2:
            tier = 25
        elif is_lower and not inflected and len(code) == 6:
            tier = 30
        elif is_lower and inflected and len(code) <= 5:
            tier = 35
        elif is_lower and not inflected and len(code) == 7:
            tier = 40
        elif is_lower and inflected and len(code) == 6:
            tier = 50
        elif is_title_only and not inflected and 3 <= len(code) <= 6:
            tier = 60
        else:
            tier = 70

        scored_remaining.append(((tier, len(code), 1 if inflected else 0, code), code, displays[:2]))

    scored_remaining.sort(key=lambda item: item[0])

    # Keep all priority 0/1/2 keys first, then fill remaining slots up to max_keys
    selected_keys = sorted(buckets.keys(), key=lambda k: (priority.get(k, 99), k))
    if len(selected_keys) > max_keys:
        selected_keys = selected_keys[:max_keys]
    selected_set = set(selected_keys)

    for _, code, displays in scored_remaining:
        if len(selected_set) >= max_keys:
            break
        buckets[code] = displays
        selected_set.add(code)

    output.parent.mkdir(parents=True, exist_ok=True)
    lines: list[str] = []
    total_terms = 0
    for key in sorted(selected_set):
        words = buckets[key][:2]
        if not words:
            continue
        lines.append(f"{key}\t{','.join(words)}")
        total_terms += len(words)

    output.write_text("\n".join(lines) + "\n", encoding="utf-8")
    return len(lines), total_terms


def main() -> int:
    repo = Path(__file__).resolve().parents[2]
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--format",
        choices=("binary", "tsv"),
        default="binary",
        help="Output format: 'binary' (mmap typeflow_dict.bin + typeflow_bigram.bin) or legacy 'tsv'",
    )
    parser.add_argument(
        "--rime-assets-dir",
        type=Path,
        default=repo / "build/rime-assets",
        help="Root directory of rime-assets (used by --format binary)",
    )
    parser.add_argument(
        "--output-dir",
        type=Path,
        default=repo / "ios/Shared/Resources",
        help="Output directory for binary dictionaries (used by --format binary)",
    )
    parser.add_argument(
        "--char-dict",
        type=Path,
        default=repo / "build/rime-assets/cn_dicts/8105.dict.yaml",
    )
    parser.add_argument(
        "--base-dict",
        type=Path,
        default=repo / "build/rime-assets/cn_dicts/base.dict.yaml",
    )
    parser.add_argument(
        "--ext-dict",
        type=Path,
        default=repo / "build/rime-assets/cn_dicts/ext.dict.yaml",
    )
    parser.add_argument(
        "--output",
        type=Path,
        default=repo / "ios/Shared/Resources/pinyin_core.tsv",
    )
    parser.add_argument("--max-words", type=int, default=75000)
    parser.add_argument(
        "--en-dict",
        type=Path,
        default=repo / "build/rime-assets/en_dicts/en.dict.yaml",
    )
    parser.add_argument(
        "--en-ext-dict",
        type=Path,
        default=repo / "build/rime-assets/en_dicts/en_ext.dict.yaml",
    )
    parser.add_argument(
        "--en-output",
        type=Path,
        default=repo / "ios/Shared/Resources/en_core.tsv",
    )
    parser.add_argument("--max-en-words", type=int, default=6000)
    args = parser.parse_args()

    if args.format == "binary":
        from build_ios_binary_dicts import main as build_binary_main

        return build_binary_main(
            [
                "--rime-assets-dir",
                str(args.rime_assets_dir),
                "--output-dir",
                str(args.output_dir),
            ]
        )

    if not args.char_dict.exists() or not args.base_dict.exists():
        print(
            f"Missing rime-ice source dicts: {args.char_dict} / {args.base_dict}",
            file=sys.stderr,
        )
        return 1

    line_count, term_count = build_core_dict(
        args.char_dict, args.base_dict, args.ext_dict, args.output, max_words=args.max_words
    )
    size_kb = args.output.stat().st_size / 1024
    print(f"Wrote {args.output}: {line_count} pinyin keys, {term_count} terms ({size_kb:.1f} KiB)")

    if args.en_dict.exists():
        en_lines, en_terms = build_en_core_dict(
            args.en_dict, args.en_ext_dict, args.en_output, max_keys=args.max_en_words
        )
        en_kb = args.en_output.stat().st_size / 1024
        print(f"Wrote {args.en_output}: {en_lines} English keys, {en_terms} terms ({en_kb:.1f} KiB)")
    else:
        print(f"Warning: English dict not found at {args.en_dict}; skipping en_core.tsv", file=sys.stderr)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
