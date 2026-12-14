# TypeFlow 项目现状与功能路线图

> 文档更新日期：2026-12-14  
> 当前版本：`v1.0.1`（macOS & Windows 空闲静默自动更新、Windows TSF UAC 解耦，以及 1.0 Beta 全端 P0+P1 持续学习升级、候选栏交互操控、中英混输、本地输入体验指标与 AES-256-GCM 端到端加密跨端剪贴板）  
> 适用范围：`server/`、`rime/`、macOS（`Sources/`）、Windows（`windows/`）、iOS（`ios/`）及 CI/CD

---

## 1. 项目定位与整体架构

TypeFlow 是一个跨平台**「本地极速内核 + 按需 AI 增强 + 统一主机同步」**双模式输入法项目，目标是在保持开发场景零干扰（终端 / IDE 自动英文直通）的同时，兼顾日常 **<10 ms 离线高速中文打字**与 **AI 长句盲打纠错、润色、翻译及跨端个人词库自学习**。

![TypeFlow 项目架构与模块树状图](assets/typeflow-architecture.svg)

---

## 2. 项目目录与模块树状图

```text
TypeFlow/
├── server/                                # 统一主机中转服务（纯 Python 3 零依赖）
│   ├── typeflow_server.py                 # HTTP/SSE 主服务、多协议 LLM 转发与连接池
│   ├── lexicon_sync.py                    # 跨端个人词库版本化同步 & Rime 词典导出
│   ├── user_memory.py                     # 个人记忆库（pinned + learned）与 Top-K 注入
│   ├── transform_log.py                   # 异步转换留痕日志与 TTFT/P50/P90/P99 统计
│   ├── update_manager.py                  # 客户端/服务端版本清单与热更新管理
│   ├── config.example.json                # 多模型接口配置模板
│   ├── test_server.py                     # 服务端单元测试套件
│   └── scripts/                           # 主机自动更新脚本与 systemd 定时器安装
│
├── rime/                                  # 四端统一 Rime 本地内核配置包
│   ├── default.custom.yaml                # 默认方案列表、候选页数与 Shift 行为
│   ├── typeflow_pinyin.schema.yaml        # 统一全拼（rime_ice + melt_eng + n-gram + 容错）
│   ├── typeflow_pinyin.custom.yaml        # 用户个性化覆写模板
│   ├── typeflow_shortcodes.schema.yaml    # 一级简码方案与词典
│   └── typeflow_user.dict.yaml            # 跨端个人同步词库模板与 schema
│
├── Sources/                               # macOS 原生 InputMethodKit 端（Swift + C）
│   ├── CRimeShim/                         # librime 动态加载与 C API 桥接层
│   │   ├── include/rime_shim.h
│   │   └── rime_shim.c
│   └── TypeFlow/
│       ├── TypeFlowInputController.swift  # IMK 控制器（本地 Rime + 开发应用自动英文 + AI 热键）
│       ├── RimeEngine.swift               # 本地 Rime 会话管理与部署封装
│       ├── FloatingCandidatePanel.swift   # 横排下置候选窗 & 切换气泡
│       ├── InputModeStatusBar.swift       # 菜单栏实时 [中]/[En] 徽标与快捷菜单
│       ├── PreferencesWindow.swift        # 多标签页原生设置、模型同步、延迟诊断与测试台窗口
│       ├── HostSyncClient.swift           # 跨端个人词库、持续学习与主机模型同步客户端
│       ├── HostLatencyDiagnostics.swift   # 主机路由与分段延迟诊断
│       ├── LLMClient.swift                # 流式 AI 转换客户端与反馈埋点
│       ├── ConfigStore.swift              # 本地配置持久化
│       └── UpdateClient.swift             # 自动更新检查与分阶段安装客户端
├── Resources/                             # macOS 应用资源（Info.plist、矢量模板图标）
├── scripts/                               # macOS 本地编译安装与通用包打包脚本
│
├── windows/                               # Windows 端（.NET 8 WPF + 原生 TSF COM DLL）
│   ├── Core/
│   │   ├── TsfIpcServer.cs / .Local.cs    # Named Pipe IPC 服务与 TSF 本地组字/焦点隔离控制
│   │   ├── RimeEngine.cs                  # Windows 动态加载 librime 与热部署封装
│   │   ├── LocalCandidateReranker.cs      # 本地候选重排与上下文偏好
│   │   ├── OfflineTools.cs                # 离线日期/时间/星期、计算器、程序员标点与以词定字
│   │   ├── LearningSyncManager.cs         # 跨端个人词库、学习事件队列与后台同步
│   │   ├── HostClient.cs / .Learning.cs   # 主机 SSE 流式、词库与记忆管理客户端
│   │   ├── PausePreview.cs                # 停顿预计算与结果复用
│   │   ├── LocalPrivacyGate.cs            # 密码框/隐私场景门控
│   │   ├── HostLatencyDiagnostics.cs      # 主机路由与延迟诊断
│   │   ├── ClientTransformTiming.cs       # 客户端分段耗时埋点
│   │   ├── ConfigStore.cs                 # 配置管理
│   │   └── UpdateManager.cs / QuietAppUpdate.cs # 应用内更新与退出时静默更新
│   ├── Native/                            # 低级输入引擎、文本注入、Win32 置顶与应用分类
│   ├── UI/                                # 无焦点置顶悬浮候选窗与偏好设置窗口
│   └── tsf/                               # C++ 原生 TSF 系统级输入法（COM DLL）
│       ├── TextService.cpp / EditSession.cpp / PipeBridge.cpp
│       └── scripts/                       # TSF 注册与卸载脚本
│
├── ios/                                   # iOS 端（SwiftUI，iOS 16+）
│   ├── Shared/                            # HostClient / TypeFlowConfig / UpdateClient
│   ├── TypeFlowApp/                       # 宿主配置 App
│   ├── TypeFlowKeyboard/                  # 自定义键盘扩展（KeyboardViewController）
│   └── scripts/                           # 未签名 IPA 构建脚本
│
├── docs/                                  # 架构与演进文档
│   ├── project-status-and-roadmap.md      # 项目现状与路线图（本文档）
│   ├── design-continuous-learning-and-privacy.md # 持续学习、隐私门控与跨端屏蔽设计
│   ├── master-ime-algorithms-and-pain-points.md  # 主力输入法算法与痛点分析
│   ├── roadmap-preview-typo-learning.md   # 预览浮窗、盲打纠错、口语学习与评估规划
│   └── auto-update-protocol.md            # 自动更新协议说明
│
└── .github/workflows/
    └── build-and-release.yml              # CI：服务端测试、主机热更、Windows/macOS/iOS 自动构建发布
```

---

## 3. 核心功能与当前情况

- **服务端（统一主机中转服务 `server/`）**：基于纯 Python 3 标准库零依赖实现，已完整上线多协议 LLM 流式转发（OpenAI 兼容 / Gemini / Anthropic）、Keep-Alive 连接池、`TCP_NODELAY`、盲打容错与口语保留 Prompt、个人记忆库（`pinned` / `learned`）、跨端词库同步（`lexicon_sync`）与 90 天删词屏蔽（Tombstone）、延迟统计（TTFT / P50 / P90 / P99，排除 `win-diagnostics` / `macos-diagnostics` 探针）、单元测试与主机自动热更新；待完善项：可视化准确率/模型对比看板。
- **原生系统级输入法框架**：macOS（IMK）、Windows（TSF COM DLL + WPF）、iOS（Keyboard Extension）均已跑通；Android 尚未开始。
- **本地离线打字（<10 ms）**：macOS 与 Windows（TSF 模式，支持动态加载 `rime.dll`、缺失优雅降级与离线工具）已接入 `librime`，并统一支持 **5 套拼音方案（全拼 / 小鹤双拼 / 自然码 / 微软双拼 / 搜狗双拼）**、**6 组细分模糊音开关**与 **Emoji 候选联想**；iOS 已全面重构为纯 UIKit 120Hz 零死区键盘，内置扩充版雾凇核心词典（6.3 万中文词条 + 6,000 英文混输词条 + 26 键一级简码）、同等 5 套拼音方案与 6 组模糊音、九宫格 T9、原生双层符号页与长按变体、展开全部候选网格（`⌄`）、上下文下一词联想以及 `rq`/`sj`/`xq` 离线快捷工具。
- **中英混输与盲打错拼容错**：macOS、Windows 与 iOS 均已具备本地离线中英混输 + 细分模糊音/盲打容错 + 主机 AI（含三端统一 `preserve_colloquial` 口语保留）双层能力。
- **开发工具自动切换英文直通**：macOS 与 Windows 均已实现（支持自定义开发工具列表、左 Shift 按应用记忆中英模式及光标旁 `中`/`En` 切换气泡）。
- **按需 AI 转换 / 润色 / 翻译与停顿预计算**：主机服务（多协议 SSE）与 macOS、Windows、iOS 均已接入，支持长拼音停顿预计算与结果复用。
- **候选浮窗与光标精准定位**：macOS 已实现横排下置候选窗；Windows 已实现无焦点显式置顶悬浮窗（`WS_EX_TOPMOST` + `SetWindowPos(HWND_TOPMOST)`），同时支持本地横排组字候选与 AI 候选鼠标/数字选词及还原。
- **显性中/英文状态显示**：macOS 支持顶部菜单栏 `[中]` / `[En]` 模板徽标与光标切换气泡；Windows 支持托盘状态与切换时悬浮模式气泡。
- **跨端个人词库同步、持续学习与 E2EE 剪贴板**：主机端、macOS、Windows 与 iOS 均已打通（`/v1/lexicon/*`、`/v1/learning/*`、`/v1/memory`、`/v1/feedback`、`/v1/clipboard` AES-256-GCM 端到端加密跨端剪贴板，全量梯度提权同步与 Rime 空格音节自动补齐）。
- **延迟统计与诊断（TTFT / P50 / P90 / P99）**：主机端、Windows、macOS 与 iOS 均已实现直连/系统代理路由诊断与客户端三段耗时埋点。
- **自动更新机制**：主机热更新、Windows 退出时静默更新、macOS 分阶段更新与 iOS `UpdateClient` 均已就绪。
- **CI 自动构建与发布**：已支持主机单元测试/热更、Windows EXE + TSF DLL（含 `rime/` 模板）、macOS 通用安装包（内置 `librime` 与雾凇词库）及 iOS 未签名 IPA，打 Tag 自动生成 `SHA256SUMS` 与 `update-manifest.json` 发布 GitHub Release。

---

## 4. 已实现功能清单

### 4.1 统一主机中转服务（`server/`）
基于纯 Python 3 标准库实现，零第三方依赖，包含完整单元测试（`server/test_server.py`）。

- **多协议多模型转发**（`server/typeflow_server.py`、`server/config.example.json`）
  - 支持 OpenAI 兼容协议、Gemini 原生协议、Anthropic 原生协议；统一托管 API Key 与 `access_token`。
  - SSE 流式输出、Upstream HTTP Keep-Alive 连接池、`TCP_NODELAY` 低延迟优化。
  - 内置盲打五类错拼容错 Prompt 与口语/网络梗保留开关（`preserve_colloquial`）。
- **跨端个人记忆库**（`server/user_memory.py`）
  - 区分显式固定词条（`pinned`）与候选 diff 自动学习词条（`learned`），支持毫秒级 Top-K 动态注入。
  - 提供 `/v1/memory` 管理接口与 `/v1/feedback` 反馈采集接口。
- **跨端个人词库同步**（`server/lexicon_sync.py`）
  - 提供 `GET/POST /v1/lexicon/sync`，支持版本化增量 JSON 同步以及直接导出 Rime 词典格式（`?format=rime`）。
- **转换留痕与性能观测**（`server/transform_log.py`）
  - 后台异步写入 JSONL 留痕日志（不阻塞实时流），支持统计 TTFT、P50/P90/P99 及客户端分段耗时。
- **自动更新与主机热更新**（`server/update_manager.py`、`server/scripts/auto_update_server.sh`）
  - 管理各端发布清单（`update-manifest.json`）及服务端自动拉取更新定时器。

### 4.2 四端统一 Rime 内核配置包（`rime/`）
- `default.custom.yaml`：默认启用 `typeflow_pinyin`，每页 5 个候选，配置 Shift 键行为。
- `typeflow_pinyin.schema.yaml`：整合雾凇拼音（`rime_ice`）、中英混输（`melt_eng`）、万象本地 n-gram 整句模型（`wanxiang-lts-zh-hans.gram`）、简拼与盲打错拼容错规则，以及高权重跨端个人词库（`typeflow_user`）。
- `typeflow_pinyin.custom.yaml` 与 `typeflow_user.dict.yaml`：用户个性化覆写与跨端同步词库模板。

### 4.3 macOS 端（`Sources/TypeFlow/`、`Sources/CRimeShim/`、`Resources/`）
- **本地 Rime 极速输入内核**（`CRimeShim/rime_shim.c`、`RimeEngine.swift`）
  - 动态加载 `librime.1.dylib`，离线毫秒级出字，支持热重新部署词库。
- **开发应用自动英文直通**（`ConfigStore.swift`、`TypeFlowInputController.swift`）
  - 自动识别 Terminal、iTerm2、Warp、Kitty、Ghostty、VS Code、Cursor、Xcode、JetBrains 等开发工具，切入时自动英文直通；左 `Shift` 单击随时切换中/英。
- **候选窗、图标与状态显性化**（`FloatingCandidatePanel.swift`、`InputModeStatusBar.swift`、`Resources/TypeFlowTemplate.pdf`，含 PR #23）
  - 标准 IMK 光标定位（优先 `attributes(forCharacterIndex:lineHeightRectangle:)` + 无效矩形兜底），紧凑横排候选栏优先置于光标下方。
  - 16×16pt 矢量模板图标，自适应浅色/深色菜单栏。
  - 激活 TypeFlow 时顶部菜单栏实时显示 `[中]` / `[En]` 模板徽标（切走自动隐藏），点击可切模式或一键打开设置窗口；切换中/英文时光标下方弹出短暂提示气泡。
- **按需 AI 转换、延迟诊断与原生设置窗口**（`LLMClient.swift`、`PreferencesWindow.swift`、`HostSyncClient.swift`、`HostLatencyDiagnostics.swift`）
  - 支持热键 / 双击右 `Shift` 转换、`⌥⇧↵` 润色、`⌃⌥↵` 翻译、多候选微调与 `Esc` 还原，并上报 `app_category` 与三段耗时反馈。
  - 支持主机模型列表同步与切换（`GET /v1/profiles`）、直连/系统代理延迟诊断、三组删词快捷键 + 90 天跨端屏蔽同步、程序员标点与 `Shift+Space` 全角开关、一级简码及后台每 5 分钟自动同步跨端词库。

### 4.4 Windows 端（`windows/`、`windows/tsf/`）
- **原生 TSF 系统输入法 + WPF 守护进程**：C++ COM DLL（`windows/tsf/`）通过 Named Pipe IPC（`TsfIpcServer.cs` / `TsfIpcServer.Local.cs`）与后台 `TypeFlow.exe` 通信，支持跨窗口焦点隔离保护。
- **本地 Rime 离线引擎与离线工具**（`RimeEngine.cs`、`LocalCandidateReranker.cs`、`OfflineTools.cs`）：动态加载 x64 `rime.dll` 与雾凇词库（缺失时平滑降级云端模式），支持严格拼音、空闲热部署、本地重排、`rq`/`sj`/`xq`、`=计算器`、程序员半角标点及 `[`/`]` 以词定字。
- **跨端词库、持续学习与交互诊断**：接入 `/v1/lexicon/*`、`/v1/learning/*`、`/v1/memory`、`/v1/feedback` 与隐私门控（`LearningSyncManager.cs`、`LocalPrivacyGate.cs`），提供偏好设置「词库与学习」管理页、开发工具自动英文与模式气泡、显式置顶无焦点悬浮候选窗（支持点击选词与还原）、停顿预计算复用、延迟诊断及退出时静默更新。

### 4.5 iOS 端（`ios/`）
- 包含宿主 App（`TypeFlowApp`）与自定义键盘扩展（`TypeFlowKeyboard`）工程（对齐 `0.8.1`）、轻量级雾凇离线拼音引擎（26 键与九宫格 T9）、长按连删/左滑清词/长按空格滑移光标/按键气泡/双击 Shift 大写锁定、App Group 与自签剪贴板同步、停顿预计算与自动转换、`/v1/feedback` 上报、跨端个人词库与 7 分区「个人学习中心」、一键延迟诊断及软件更新检查 UI。

### 4.6 CI / CD（`ci/`）
- [版本标签自动发布](../使用说明.md#tag-release)由 Windows 计划任务与 Mac LaunchAgent 协作执行。GCP Cloud Build 运行服务端和 Rime 测试，Windows 和 Mac 分别完成原生打包。
- Mac 可离线后补编译，生成 `SHA256SUMS.txt` 与 `update-manifest.json` 后发布 GitHub Release。GitHub Actions 仅手动运行，主机更新定时器独立运行。

---

## 5. 尚未完成 / 待推进的功能（Roadmap）

### P0 — 近期高优先级
1. **Windows CI 开箱即用离线词库打包**
   - 在 `.github/workflows/build-and-release.yml` 的 Windows 打包阶段自动拉取官方 x64 `rime.dll` 与雾凇词库（与 macOS 通用包对齐），让 Windows 组合包下载解压即可离线打字，无需手动下载词库。
2. **服务端热更新脚本清单核对**
   - 核对 `server/scripts/auto_update_server.sh` 的 `DEPLOY_FILES` 与最新服务端模块（如 `lexicon_sync.py`、持续学习模块），确保远端主机热更新零遗漏。
3. **历史规划与文档 PR 清理**
   - 整理并收口早期遗留的文档/分支 PR（如 PR #18 等）。

### P1 — 体验与智能化深化
4. **准确率与模型对比观测面板**
   - 基于 `server/logs/transforms.jsonl` 与反馈记录，提供首候选命中率、不同模型（如 Flash-Lite / Flash / Groq）耗时与准确率对比视图。
5. **iOS 反馈与跨端词库同步闭环**
   - 在 iOS 端补齐 `/v1/feedback` 改选上报与个人词库同步管理，与桌面双端对齐。
6. **Windows 多场景实机体验打磨**
   - 持续验证不同编辑器（Chrome、微信、UWP/新版记事本、高权限窗口）下的候选窗定位、置顶层级与大词库响应延迟。

### P2 — 移动端与生态扩展
7. **iOS 端本地离线 Rime 内核与主力键盘打磨**
   - 集成 `librime` 静态库 / XCFramework，实现 iOS 端离线全拼、中英混输、跨端个人词库同步及完整键盘交互体验。
8. **Android 端立项与实现**
   - 基于 `InputMethodService` + `librime` JNI + 复用 `rime/` 配置包与主机 `/v1/*` 协议。
9. **macOS 独立设置启动器（可选）**
   - 如希望在 `/Applications` 与 Spotlight 中直接搜索打开 TypeFlow 设置，可补充一个轻量伴生启动器或引导脚本。
