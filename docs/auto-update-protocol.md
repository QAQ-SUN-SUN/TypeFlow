# TypeFlow 跨平台自动更新协议与架构

本文档定义 TypeFlow 全端（**Host Server / Windows / macOS / iOS**）统一的自动更新检查协议、Release 产物清单与服务端自更新机制。

---

## 一、统一服务端更新接口

所有客户端统一通过主机中转服务检查更新（复用现有 `Authorization: Bearer <access_token>` 鉴权，并支持服务端 TTL 内存缓存以降低 GitHub API 限流风险）：

### 1. 检查更新：`GET /v1/updates/check`

查询参数：
- `platform`：`windows` | `macos` | `ios` | `server`（默认 `server`）
- `current_version`：客户端当前语义化版本号（如 `0.4.0`）
- `arch`：可选架构标识（`x64` / `arm64` / `universal`）
- `channel`：可选通道（`stable` | `beta`，默认取主机 `updates.channel`）
- `force`：`true` | `false`，为 `true` 时忽略缓存强制查询最新 Release

返回示例：
```json
{
  "enabled": true,
  "platform": "windows",
  "arch": "x64",
  "channel": "stable",
  "current_version": "0.4.0",
  "latest_version": "0.5.0",
  "has_update": true,
  "mandatory": false,
  "min_supported_version": "0.1.0",
  "release_tag": "v0.5.0",
  "release_url": "https://github.com/QAQ-SUN-SUN/TypeFlow/releases/tag/v0.5.0",
  "release_notes": "...",
  "published_at": "2026-12-09T10:00:00Z",
  "install_strategy": "windows-self-replace",
  "download_url": "https://github.com/QAQ-SUN-SUN/TypeFlow/releases/download/v0.5.0/TypeFlow.exe",
  "sha256": "...",
  "assets": {
    "app_exe": { "name": "TypeFlow.exe", "url": "...", "sha256": "...", "size": 123456 },
    "tsf_package": { "name": "TypeFlow-Windows-TSF-x64.zip", "url": "...", "sha256": "...", "tsf_dll_sha256": "..." }
  },
  "source": "github_releases",
  "server_version": "0.4.0"
}
```

### 2. 全平台清单：`GET /v1/updates/manifest`
返回聚合后的完整跨平台清单（同时包含 `windows` / `macos` / `ios` / `server` 四个平台字段），方便管理端或外部脚本消费。

---

## 二、各端落地与预留接口

| 平台 | 策略 (`install_strategy`) | 当前状态 | 接入方式 |
| --- | --- | --- | --- |
| **Host Server** | `server-systemd-script` | **已实现** | `server/scripts/auto_update_server.sh` + `install_auto_update_timer.sh`（SHA256 差异检测 + `py_compile`/`unittest` 预检 + `/health` 失败自动回滚，绝不覆盖 `config.json`） |
| **Windows** | `windows-self-replace` | **已实现** | `windows/Core/UpdateManager.cs`：优先走主机 `/v1/updates/check`，失败自动降级直连 GitHub Releases；自动校验 SHA256，支持 `TypeFlow.exe` 自替换重启 + `TypeFlowTSF.dll` 变更检测与 UAC 热替换 |
| **macOS** | `macos-dmg-or-sparkle` | **已预留接口** | `Sources/TypeFlow/UpdateClient.swift` + 服务端返回 `download_url`（匹配 `.dmg`/`.pkg`/`.zip`）与 `sparkle_appcast_url` 字段 |
| **iOS** | `ios-sideload-ipa` | **已预留接口** | `ios/Shared/UpdateClient.swift` + 服务端返回 `download_url`（匹配 `.ipa`）与 `altstore_source_url` 字段 |

---

## 三、CI 自动构建与发布

默认使用[版本标签自动发布](../使用说明.md#tag-release)。GitHub Actions 仅提供手动入口。

1. Windows 任务每五分钟检查新推送的 `vX.Y.Z` 标签，解析到具体提交并核对它在远端 main 历史中。打包 Windows 主程序和 TSF 后在 Cloud Build 运行 Rime 与服务端测试。
2. 测试通过后，Windows 建立 Release 草稿，记录版本、提交、附件哈希及发布意图。Mac 读取草稿，验证原标签仍指向同一提交，然后构建通用 macOS 安装包和 iOS 未签名 IPA。
3. Mac 生成 `update-manifest.json` 和 `SHA256SUMS.txt`，上传剩余附件，核对完整的 8 个附件和标签后发布。手动队列若未指定 `--publish` 则保留草稿。
