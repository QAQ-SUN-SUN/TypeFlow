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
返回聚合后的完整跨平台清单（同时包含 `windows` / `macos` / `ios` / `server` 四个平台字段），各端可处于不同版本。管理端和脚本读取 `platforms.<平台>.latest_version`、`release_tag` 和对应资产；缺少该端版本时不得沿用其他端的版本或下载地址。

---

## 二、各端落地与预留接口

| 平台 | 策略 (`install_strategy`) | 当前状态 | 接入方式 |
| --- | --- | --- | --- |
| **Host Server** | `server-systemd-script` | **已实现** | `server/scripts/auto_update_server.sh` + `install_auto_update_timer.sh`（SHA256 差异检测 + `py_compile`/`unittest` 预检 + `/health` 失败自动回滚，绝不覆盖 `config.json`） |
| **Windows** | `windows-self-replace` | **已实现** | `windows/Core/UpdateManager.cs`：优先走主机 `/v1/updates/check`，失败自动降级直连 GitHub Releases；自动校验 SHA256，支持 `TypeFlow.exe` 自替换重启 + `TypeFlowTSF.dll` 变更检测与 UAC 热替换 |
| **macOS** | `macos-next-launch` | **已实现** | `Sources/TypeFlow/DesktopUpdater.swift` 优先查可信主机，回退时按数字版本选取最高有效稳定 Mac ZIP，验证摘要、签名与包内版本后，可在空闲或切换输入法时静默生效，也可立即重启，冷启动时兜底 |
| **iOS** | `ios-sideload-ipa` | **已预留接口** | `ios/Shared/UpdateClient.swift` + 服务端返回 `download_url`（匹配 `.ipa`）与 `altstore_source_url` 字段 |

---

## 三、CI 自动构建与发布

默认使用[版本标签自动发布](../使用说明.md#tag-release)。GitHub Actions 仅提供手动入口。

1. 只推送一个 `vX.Y.Z`。Windows 与 Mac 各自轮询同一标签，按远端 main 可达的固定提交构建。每端独立校验、上传、发布和重试。Windows 本机打包 EXE、TSF 和组合包，Server 单独通过 Cloud Build 验证 Linux 测试。Mac 分开构建通用 ZIP 和未签名 IPA。
2. Windows 使用源标签并维护 GitHub Latest。macOS、iOS、Server 依次使用 `macos-vX.Y.Z`、`ios-vX.Y.Z`、`server-vX.Y.Z`。每个 Release 包含该端产物、说明、`update-manifest.json` 和 `SHA256SUMS.txt`。清单的 `platform` 和 `commit_sha` 标明平台和源提交，`release_tag` 为实际下载标签，`latest_version` 为三段数字，`platforms` 仅含该端。Server 无额外二进制附件，部署仍由原定时器跟踪 main。
3. 主机按请求平台选择可用版本，兼容历史整包。旧无标签手动队列仍由 Mac 补齐，未指定 `--publish` 时保留草稿。验收和重试命令见维护者说明。
