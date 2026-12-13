#!/usr/bin/env python3
"""
TypeFlow 跨平台统一更新检查与清单分发模块（零第三方依赖，Python 3.9+）

同时为以下端提供统一的更新检查契约：
- windows : TypeFlow.exe + TypeFlow-Windows-TSF-x64.zip（自动校验 SHA256 与 TSF 热替换）
- macos   : 预留 TypeFlow-macOS (.dmg / .zip / .pkg) 与 Sparkle/原生更新器字段
- ios     : 预留 TypeFlow-iOS-unsigned.ipa 与 AltStore/SideStore 源字段
- server  : 主机中转服务版本与 GitHub main 自动同步状态
"""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import threading
import time
import urllib.error
import urllib.request
from typing import Any, Callable, Dict, List, Optional, Tuple

SERVER_VERSION = "0.9.2"
DEFAULT_REPO = "QAQ-SUN-SUN/TypeFlow"
DEFAULT_CHANNEL = "stable"
DEFAULT_CACHE_TTL_SECONDS = 600
SUPPORTED_PLATFORMS = ("windows", "macos", "ios", "server")

_SEMVER_RE = re.compile(r"^v?(\d+)(?:\.(\d+))?(?:\.(\d+))?(?:-([0-9A-Za-z\.-]+))?")

INSTALL_STRATEGIES = {
    "windows": "windows-self-replace",
    "macos": "macos-dmg-or-sparkle",
    "ios": "ios-sideload-ipa",
    "server": "server-systemd-script",
}


def normalize_version(version: str) -> str:
    raw = str(version or "").strip()
    if raw.startswith(("v", "V")):
        raw = raw[1:]
    return raw


def parse_semver(version: str) -> Tuple[int, int, int, int, str]:
    """
    将版本号解析为可比较元组: (major, minor, patch, is_release, prerelease_str)
    正式版 is_release=1 > 预发布版 is_release=0。
    """
    raw = normalize_version(version)
    m = _SEMVER_RE.match(raw)
    if not m:
        return (0, 0, 0, 0, raw)
    major = int(m.group(1) or 0)
    minor = int(m.group(2) or 0)
    patch = int(m.group(3) or 0)
    pre = m.group(4) or ""
    is_release = 0 if pre else 1
    return (major, minor, patch, is_release, pre)


def compare_versions(a: str, b: str) -> int:
    """比较版本号 a 与 b：a > b 返回 1，a < b 返回 -1，相等返回 0。"""
    pa = parse_semver(a)
    pb = parse_semver(b)
    if pa > pb:
        return 1
    if pa < pb:
        return -1
    return 0


def _default_http_get_json(url: str, headers: Dict[str, str], timeout: float = 10.0) -> Any:
    req = urllib.request.Request(url, headers=headers, method="GET")
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def _pick_asset(assets: List[Dict[str, Any]], predicates: List[Callable[[str], bool]]) -> Optional[Dict[str, Any]]:
    for pred in predicates:
        for asset in assets:
            name = str(asset.get("name", "")).strip()
            if name and pred(name.lower()):
                return asset
    return None


def _asset_info(asset: Optional[Dict[str, Any]], manifest_entry: Optional[Dict[str, Any]] = None) -> Optional[Dict[str, Any]]:
    if not asset and not manifest_entry:
        return None
    out: Dict[str, Any] = {}
    if asset:
        out["name"] = str(asset.get("name", ""))
        out["url"] = str(asset.get("browser_download_url", ""))
        if asset.get("id") is not None:
            out["asset_id"] = int(asset["id"])
        if asset.get("url"):
            out["api_url"] = str(asset["url"])
        if asset.get("size") is not None:
            out["size"] = int(asset["size"])
    if isinstance(manifest_entry, dict):
        for k in ("name", "url", "sha256", "size", "tsf_dll_sha256", "tsf_x86_dll_sha256",
                  "arch", "bundle_id", "min_os", "asset_id"):
            if manifest_entry.get(k) not in (None, ""):
                out[k] = manifest_entry[k]
    return out or None


class UpdateManager:
    """跨平台更新检查器：聚合 GitHub Releases 与自定义 update-manifest.json。"""

    def __init__(
        self,
        config: Optional[Dict[str, Any]] = None,
        http_get_json: Optional[Callable[[str, Dict[str, str], float], Any]] = None,
        update_runner: Optional[Callable[[List[str]], None]] = None,
    ) -> None:
        self._lock = threading.Lock()
        self._http_get_json = http_get_json or _default_http_get_json
        self._update_runner = update_runner
        self._last_trigger_ts: float = 0.0
        self._cache: Dict[str, Tuple[float, Dict[str, Any]]] = {}
        self._config: Dict[str, Any] = {}
        self.update_config(config or {})

    def update_config(self, config: Dict[str, Any]) -> None:
        updates_cfg = config.get("updates") if isinstance(config.get("updates"), dict) else {}
        with self._lock:
            self._config = {
                "enabled": bool(updates_cfg.get("enabled", True)),
                "repo": str(updates_cfg.get("repo", DEFAULT_REPO)).strip() or DEFAULT_REPO,
                "channel": str(updates_cfg.get("channel", DEFAULT_CHANNEL)).strip().lower() or DEFAULT_CHANNEL,
                "cache_ttl_seconds": max(30, int(updates_cfg.get("cache_ttl_seconds", DEFAULT_CACHE_TTL_SECONDS))),
                "manifest_url": str(updates_cfg.get("manifest_url", "")).strip(),
                "github_token": str(updates_cfg.get("github_token", "")).strip(),
                "ios_altstore_source": str(updates_cfg.get("ios_altstore_source", "")).strip(),
                "allow_remote_trigger": bool(updates_cfg.get("allow_remote_trigger", True)),
                "systemd_unit": str(updates_cfg.get("systemd_unit", "typeflow-auto-update.service")).strip()
                or "typeflow-auto-update.service",
            }
            self._cache.clear()

    def _build_headers(self) -> Dict[str, str]:
        headers = {
            "Accept": "application/vnd.github+json",
            "User-Agent": f"TypeFlow-Host/{SERVER_VERSION}",
        }
        token = self._config.get("github_token", "")
        if token:
            headers["Authorization"] = f"Bearer {token}"
        return headers

    def _fetch_latest_manifest_raw(self, channel: str) -> Dict[str, Any]:
        with self._lock:
            cfg = dict(self._config)
        headers = self._build_headers()

        # 1. 若配置了自定义 manifest_url，优先拉取统一清单
        if cfg["manifest_url"]:
            data = self._http_get_json(cfg["manifest_url"], headers, 10.0)
            if isinstance(data, dict):
                data.setdefault("source", "custom_manifest")
                return data

        # 2. 否则查询 GitHub Releases
        repo = cfg["repo"]
        if channel == "beta":
            releases = self._http_get_json(f"https://api.github.com/repos/{repo}/releases?per_page=10", headers, 10.0)
            release = next(
                (r for r in (releases or []) if isinstance(r, dict) and not r.get("draft")),
                None,
            )
            if not release:
                raise RuntimeError("未找到可用的 Release 版本")
        else:
            release = self._http_get_json(f"https://api.github.com/repos/{repo}/releases/latest", headers, 10.0)
            if not isinstance(release, dict):
                raise RuntimeError("GitHub Releases 响应格式异常")

        tag_name = str(release.get("tag_name", "")).strip()
        version = normalize_version(tag_name)
        assets = release.get("assets") if isinstance(release.get("assets"), list) else []

        # 尝试拉取随 Release 发布的 update-manifest.json（包含精确 SHA256 与跨平台元数据）
        # 私有仓库必须使用 GitHub API asset URL + Accept: application/octet-stream 才能携带 Bearer Token 下载
        embedded_manifest: Dict[str, Any] = {}
        manifest_asset = _pick_asset(assets, [lambda n: n == "update-manifest.json"])
        if manifest_asset:
            manifest_api_url = str(manifest_asset.get("url", "")).strip()
            manifest_dl_url = str(manifest_asset.get("browser_download_url", "")).strip()
            try:
                if cfg.get("github_token") and manifest_api_url:
                    octet_headers = dict(headers)
                    octet_headers["Accept"] = "application/octet-stream"
                    loaded = self._http_get_json(manifest_api_url, octet_headers, 10.0)
                elif manifest_dl_url:
                    loaded = self._http_get_json(manifest_dl_url, headers, 10.0)
                else:
                    loaded = None
                if isinstance(loaded, dict):
                    embedded_manifest = loaded
            except Exception:
                embedded_manifest = {}

        embedded_platforms = embedded_manifest.get("platforms") if isinstance(embedded_manifest.get("platforms"), dict) else {}

        # Windows 资产
        win_exe_asset = _pick_asset(assets, [lambda n: n == "typeflow.exe", lambda n: n.endswith(".exe") and "typeflow" in n])
        win_zip_asset = _pick_asset(assets, [lambda n: "windows" in n and "tsf" not in n and n.endswith(".zip")])
        win_tsf_asset = _pick_asset(assets, [lambda n: "tsf" in n and n.endswith(".zip"), lambda n: n == "typeflowtsf.dll"])
        win_embedded = embedded_platforms.get("windows") if isinstance(embedded_platforms.get("windows"), dict) else {}
        win_assets_emb = win_embedded.get("assets") if isinstance(win_embedded.get("assets"), dict) else {}

        # macOS 资产（预留）
        mac_dmg_asset = _pick_asset(assets, [lambda n: "macos" in n and n.endswith(".dmg"), lambda n: n.endswith(".dmg")])
        mac_zip_asset = _pick_asset(assets, [lambda n: "macos" in n and n.endswith(".zip")])
        mac_pkg_asset = _pick_asset(assets, [lambda n: "macos" in n and n.endswith(".pkg")])
        mac_embedded = embedded_platforms.get("macos") if isinstance(embedded_platforms.get("macos"), dict) else {}
        mac_assets_emb = mac_embedded.get("assets") if isinstance(mac_embedded.get("assets"), dict) else {}

        # iOS 资产（预留）
        ios_ipa_asset = _pick_asset(assets, [lambda n: n.endswith(".ipa")])
        ios_embedded = embedded_platforms.get("ios") if isinstance(embedded_platforms.get("ios"), dict) else {}
        ios_assets_emb = ios_embedded.get("assets") if isinstance(ios_embedded.get("assets"), dict) else {}

        # Server 资产
        srv_embedded = embedded_platforms.get("server") if isinstance(embedded_platforms.get("server"), dict) else {}

        win_app = _asset_info(win_exe_asset or win_zip_asset, win_assets_emb.get("app_exe"))
        win_tsf = _asset_info(win_tsf_asset, win_assets_emb.get("tsf_package"))
        mac_pkg = _asset_info(mac_dmg_asset or mac_pkg_asset or mac_zip_asset, mac_assets_emb.get("app_package"))
        ios_ipa = _asset_info(ios_ipa_asset, ios_assets_emb.get("ipa"))

        altstore_source = (
            ios_embedded.get("altstore_source_url")
            or cfg.get("ios_altstore_source")
            or None
        )

        return {
            "schema_version": 1,
            "repo": repo,
            "channel": channel,
            "latest_version": version or str(embedded_manifest.get("latest_version", "")),
            "release_tag": tag_name,
            "release_url": str(release.get("html_url", "")),
            "release_notes": str(release.get("body", "") or "").strip(),
            "published_at": str(release.get("published_at", "")),
            "prerelease": bool(release.get("prerelease", False)),
            "min_supported_version": str(embedded_manifest.get("min_supported_version", "0.1.0")),
            "mandatory": bool(embedded_manifest.get("mandatory", False)),
            "source": "github_releases",
            "platforms": {
                "windows": {
                    "install_strategy": INSTALL_STRATEGIES["windows"],
                    "download_url": (win_app or {}).get("url", ""),
                    "sha256": (win_app or {}).get("sha256", ""),
                    "assets": {
                        "app_exe": win_app,
                        "tsf_package": win_tsf,
                    },
                },
                "macos": {
                    "install_strategy": mac_embedded.get("install_strategy") or INSTALL_STRATEGIES["macos"],
                    "download_url": (mac_pkg or {}).get("url", ""),
                    "sha256": (mac_pkg or {}).get("sha256", ""),
                    "sparkle_appcast_url": mac_embedded.get("sparkle_appcast_url") or None,
                    "assets": {
                        "app_package": mac_pkg,
                    },
                },
                "ios": {
                    "install_strategy": INSTALL_STRATEGIES["ios"],
                    "download_url": (ios_ipa or {}).get("url", ""),
                    "sha256": (ios_ipa or {}).get("sha256", ""),
                    "altstore_source_url": altstore_source,
                    "assets": {
                        "ipa": ios_ipa,
                    },
                },
                "server": {
                    "install_strategy": INSTALL_STRATEGIES["server"],
                    "running_version": SERVER_VERSION,
                    "branch": str(srv_embedded.get("branch", "main")),
                    "download_url": str(release.get("tarball_url", "")),
                    "assets": srv_embedded.get("assets") if isinstance(srv_embedded.get("assets"), dict) else {},
                },
            },
        }

    def get_manifest(self, channel: Optional[str] = None, force: bool = False) -> Dict[str, Any]:
        with self._lock:
            enabled = self._config["enabled"]
            effective_channel = (channel or self._config["channel"] or DEFAULT_CHANNEL).strip().lower()
            ttl = self._config["cache_ttl_seconds"]
            cached = self._cache.get(effective_channel)
            if not enabled:
                return {
                    "enabled": False,
                    "channel": effective_channel,
                    "server_version": SERVER_VERSION,
                    "error": "主机已关闭更新检查",
                }
            if not force and cached and (time.time() - cached[0]) < ttl:
                return dict(cached[1])

        manifest = self._fetch_latest_manifest_raw(effective_channel)
        manifest["enabled"] = True
        manifest["server_version"] = SERVER_VERSION
        with self._lock:
            self._cache[effective_channel] = (time.time(), dict(manifest))
        return manifest

    def open_asset_download(self, asset_id: int) -> Tuple[Any, int, str]:
        """打开 GitHub Release 资产二进制流（支持私有仓库鉴权中转，不向客户端暴露 GitHub Token）。"""
        with self._lock:
            repo = self._config["repo"]
            token = self._config.get("github_token", "")
        url = f"https://api.github.com/repos/{repo}/releases/assets/{int(asset_id)}"
        headers = {
            "Accept": "application/octet-stream",
            "User-Agent": f"TypeFlow-Host/{SERVER_VERSION}",
        }
        if token:
            headers["Authorization"] = f"Bearer {token}"
        req = urllib.request.Request(url, headers=headers, method="GET")
        resp = urllib.request.urlopen(req, timeout=60.0)
        content_len = int(resp.headers.get("Content-Length") or 0)
        content_type = resp.headers.get("Content-Type") or "application/octet-stream"
        return resp, content_len, content_type

    def trigger_self_update(self, reason: str = "") -> Dict[str, Any]:
        """异步触发主机自身的 systemd 自动更新单元（不阻塞当前 HTTP 请求，带 10 秒防抖）。"""
        now = time.time()
        with self._lock:
            if not self._config.get("allow_remote_trigger", True):
                raise PermissionError("主机已禁用远程触发自动更新 (updates.allow_remote_trigger=false)")
            if now - self._last_trigger_ts < 10.0:
                return {
                    "ok": True,
                    "triggered": False,
                    "throttled": True,
                    "message": "更新任务刚刚已触发，请稍候",
                    "server_version": SERVER_VERSION,
                }
            unit = self._config.get("systemd_unit", "typeflow-auto-update.service")
            self._last_trigger_ts = now
            self._cache.clear()

        if self._update_runner is not None:
            cmd = ["systemctl", "start", "--no-block", unit]
            self._update_runner(cmd)
        else:
            systemctl_bin = shutil.which("systemctl")
            if not systemctl_bin:
                raise RuntimeError("当前系统未检测到 systemctl，无法异步触发 systemd 更新单元")
            cmd = [systemctl_bin, "start", "--no-block", unit]
            subprocess.Popen(
                cmd,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )

        return {
            "ok": True,
            "triggered": True,
            "throttled": False,
            "unit": unit,
            "reason": str(reason or "").strip()[:120],
            "server_version": SERVER_VERSION,
        }

    def _has_github_token(self) -> bool:
        with self._lock:
            return bool(self._config.get("github_token", "").strip())

    def check_update(
        self,
        platform: str,
        current_version: str = "",
        arch: str = "",
        channel: Optional[str] = None,
        force: bool = False,
        proxy_base_url: str = "",
    ) -> Dict[str, Any]:
        norm_platform = str(platform or "").strip().lower()
        if norm_platform not in SUPPORTED_PLATFORMS:
            raise ValueError(f"不支持的平台: {platform}（支持: {', '.join(SUPPORTED_PLATFORMS)}）")

        effective_current = normalize_version(current_version)
        if not effective_current and norm_platform == "server":
            effective_current = SERVER_VERSION

        manifest = self.get_manifest(channel=channel, force=force)
        if not manifest.get("enabled", True):
            return {
                "enabled": False,
                "platform": norm_platform,
                "arch": arch,
                "current_version": effective_current,
                "has_update": False,
                "error": manifest.get("error", "更新检查已禁用"),
            }

        latest_version = normalize_version(str(manifest.get("latest_version", "")))
        min_supported = normalize_version(str(manifest.get("min_supported_version", "0.1.0")))
        has_update = bool(latest_version and effective_current and compare_versions(latest_version, effective_current) > 0)
        mandatory = bool(manifest.get("mandatory", False))
        if effective_current and min_supported and compare_versions(effective_current, min_supported) < 0:
            mandatory = True

        platforms_map = manifest.get("platforms") if isinstance(manifest.get("platforms"), dict) else {}
        platform_info = platforms_map.get(norm_platform) if isinstance(platforms_map.get(norm_platform), dict) else {}
        # A release can ship on only a subset of platforms. A TSF-only asset
        # cannot replace the Windows app. Server updates track the source tree.
        if norm_platform != "server" and not platform_info.get("download_url"):
            has_update = mandatory = False

        # 若主机配置了 github_token（私有仓库），将客户端下载地址改写为主机代理接口 /v1/updates/download/{asset_id}
        raw_assets = platform_info.get("assets", {})
        assets_out: Dict[str, Any] = {}
        download_url = str(platform_info.get("download_url", ""))
        use_proxy_dl = self._has_github_token() and bool(proxy_base_url)
        base_clean = proxy_base_url.rstrip("/")

        if isinstance(raw_assets, dict):
            for key, item in raw_assets.items():
                if isinstance(item, dict):
                    copied = dict(item)
                    copied.pop("api_url", None)
                    if use_proxy_dl and copied.get("asset_id"):
                        proxied = f"{base_clean}/v1/updates/download/{copied['asset_id']}"
                        if copied.get("url") == download_url or not download_url:
                            download_url = proxied
                        copied["url"] = proxied
                    assets_out[key] = copied
                else:
                    assets_out[key] = item

        result: Dict[str, Any] = {
            "enabled": True,
            "platform": norm_platform,
            "arch": arch or ("x64" if norm_platform == "windows" else ""),
            "channel": manifest.get("channel", DEFAULT_CHANNEL),
            "current_version": effective_current,
            "latest_version": latest_version,
            "has_update": has_update,
            "mandatory": mandatory,
            "min_supported_version": min_supported,
            "release_tag": manifest.get("release_tag", ""),
            "release_url": manifest.get("release_url", ""),
            "release_notes": manifest.get("release_notes", ""),
            "published_at": manifest.get("published_at", ""),
            "install_strategy": platform_info.get("install_strategy", INSTALL_STRATEGIES[norm_platform]),
            "download_url": download_url,
            "sha256": platform_info.get("sha256", ""),
            "assets": assets_out,
            "source": manifest.get("source", "github_releases"),
            "server_version": SERVER_VERSION,
        }
        if norm_platform == "macos":
            result["sparkle_appcast_url"] = platform_info.get("sparkle_appcast_url")
        elif norm_platform == "ios":
            result["altstore_source_url"] = platform_info.get("altstore_source_url")
        elif norm_platform == "server":
            result["running_version"] = SERVER_VERSION
            result["branch"] = platform_info.get("branch", "main")
        return result
