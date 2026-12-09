# TypeFlow 项目现状与功能路线图

> 文档更新日期：2026-12-10  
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
│   └── typeflow_user.dict.yaml            # 跨端个人同步词库模板
│
├── Sources/                               # macOS 原生 InputMethodKit 端（Swift + C）
│   ├── CRimeShim/                         # librime 动态加载与 C API 桥接层
│   │   ├── include/rime_shim.h
│   │   └── rime_shim.c
│   └── TypeFlow/
│       ├── TypeFlowInputController.swift  # IMK 控制器（本地 Rime + 开发应用自动英文 + AI 热键）
│       ├── RimeEngine.swift               # 本地 Rime 会话管理与部署封装
│       ├── FloatingCandidatePanel.swift   # 横排下置候选窗 & 切换气泡
│       ├── InputModeStatusBar.swift       # 菜单栏实时 [中]/[En] 徽标与快捷菜单（PR #23）
│       ├── PreferencesWindow.swift        # 5 标签页原生设置与测试台窗口
│       ├── HostSyncClient.swift           # 跨端个人词库同步客户端
│       ├── LLMClient.swift                # 流式 AI 转换客户端
│       ├── ConfigStore.swift              # 本地配置持久化
│       └── UpdateClient.swift             # 自动更新检查客户端
├── Resources/                             # macOS 应用资源（Info.plist、矢量模板图标）
├── scripts/build_and_install.sh           # macOS 编译、打包、签名与本地安装脚本
│
├── windows/                               # Windows 端（.NET 8 WPF + 原生 TSF COM DLL）
│   ├── Core/
│   │   ├── TsfIpcServer.cs                # 与 TSF DLL 通信的 Named Pipe IPC 服务
│   │   ├── HostClient.cs                  # 主机 SSE 流式客户端（绕过系统代理）
│   │   ├── HostLatencyDiagnostics.cs      # 主机路由与延迟诊断
│   │   ├── ClientTransformTiming.cs       # 客户端分段耗时埋点
│   │   ├── ConfigStore.cs                 # 配置管理
│   │   └── UpdateManager.cs               # 应用内自动更新管理器
│   ├── Native/                            # 低级输入引擎、文本注入与应用分类
│   ├── UI/                                # 无焦点悬浮候选窗与偏好设置窗口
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
│   ├── roadmap-preview-typo-learning.md   # 预览浮窗、盲打纠错、口语学习与评估规划
│   └── auto-update-protocol.md            # 自动更新协议说明
│
└── .github/workflows/
    └── build-and-release.yml              # CI：服务端测试、主机热更、Windows/iOS 自动构建发布
```

---

## 3. 核心功能与当前情况

- **服务端（统一主机中转服务 `server/`）**：基于纯 Python 3 标准库零依赖实现，已完整上线多协议 LLM 流式转发（OpenAI 兼容 / Gemini / Anthropic）、Keep-Alive 连接池、`TCP_NODELAY`、盲打容错与口语保留 Prompt、个人记忆库（`pinned` / `learned`）、跨端词库同步（`lexicon_sync`）、延迟统计（TTFT / P50 / P90 / P99）、单元测试与 TW/SG 主机自动热更新（带 `/health` 自检与失败自动回滚）；待完善项：`auto_update_server.sh` 的 `DEPLOY_FILES` 尚未包含新合入的 `lexicon_sync.py`，且尚缺可视化准确率/模型对比看板。
- **原生系统级输入法框架**：macOS（IMK）、Windows（TSF COM DLL + WPF）、iOS（Keyboard Extension）均已跑通；Android 尚未开始。
- **本地 `librime` 离线打字（<10 ms）**：macOS 已完整接入（雾凇拼音 `rime_ice` + 万象 n-gram）；Windows、iOS、Android 尚未接入。
- **中英混输与盲打错拼容错**：macOS 已具备本地 Rime + AI 双层能力；Windows、iOS 与主机端已具备 AI 层能力。
- **开发工具自动切换英文直通**：macOS 已实现（覆盖 Terminal / iTerm2 / VS Code / Cursor / Xcode / JetBrains 等）；Windows 已有应用分类模块，待与本地 Rime 联动。
- **按需 AI 转换 / 润色 / 翻译**：主机服务（多协议 SSE）与 macOS、Windows 均已完整可用；iOS 已完成基础接入。
- **候选浮窗与光标精准定位**：macOS 已优化为横排下置并修复定位（PR #23）；Windows 已实现无焦点悬浮窗与 TSF 联动。
- **显性中/英文状态显示**：macOS 已实现顶部菜单栏 `[中]` / `[En]` 模板徽标与光标切换气泡（PR #23）；Windows 目前仅托盘状态。
- **跨端个人词库同步（`lexicon_sync`）**：主机端与 macOS 已打通（支持手动与每 5 分钟自动同步 + 热部署）；Windows、iOS 尚未接入。
- **个人记忆库与自学习（`pinned` / `learned`）**：主机端已完成核心存储与 Top-K 毫秒级注入；客户端侧的候选改选反馈（`/v1/feedback`）与高频新词自动上报尚未全端闭环。
- **延迟统计与诊断（TTFT / P50 / P90 / P99）**：主机端与 Windows 端已完整实现（含路由与分段耗时诊断）；macOS 目前仅显示基础耗时。
- **自动更新机制**：主机热更新、Windows `UpdateManager`、iOS `UpdateClient` 已就绪；macOS 已有 `UpdateClient`，待接入设置窗口 UI。
- **CI 自动构建与发布**：已支持主机单元测试/热更、Windows EXE + TSF DLL、iOS 未签名 IPA；缺少 macOS 自动打包（内置 `librime` 与词库的开箱即用安装包）。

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
- **按需 AI 转换与原生设置窗口**（`LLMClient.swift`、`PreferencesWindow.swift`、`HostSyncClient.swift`）
  - 支持热键 / 双击右 `Shift` 转换、`⌥⇧↵` 润色、`⌃⌥↵` 翻译、多候选微调与 `Esc` 还原。
  - 5 标签页原生设置窗（本地引擎与同步、模型与接口、热键与行为、保护词表、实时测试台），支持后台每 5 分钟自动同步跨端词库及标准 `Cmd+C/V/X/A` 编辑快捷键。

### 4.4 Windows 端（`windows/`、`windows/tsf/`）
- **原生 TSF 系统输入法 + WPF 守护进程**：C++ COM DLL（`windows/tsf/`）通过 Named Pipe IPC（`TsfIpcServer.cs`）与后台 `TypeFlow.exe` 通信。
- **交互与诊断**：支持无焦点悬浮候选窗、按需 AI 转换/润色/翻译、主机直连（绕过系统代理）、路由与分段延迟诊断（`HostLatencyDiagnostics.cs`、`ClientTransformTiming.cs`）及应用内自动更新（`UpdateManager.cs`）。

### 4.5 iOS 端（`ios/`）
- 包含宿主 App（`TypeFlowApp`）与自定义键盘扩展（`TypeFlowKeyboard`）基础工程、App Group / 剪贴板配置同步及 `UpdateClient.swift`。

### 4.6 CI / CD（`.github/workflows/build-and-release.yml`）
- 自动运行 `server/` 单元测试；合入 `main` 后可自动触发远端主机热更新。
- 自动构建并产出 Windows 单文件 EXE、Windows TSF x64 COM DLL 压缩包、iOS 未签名 IPA，并支持打 Tag 自动生成 `SHA256SUMS` 与 `update-manifest.json` 发布 GitHub Release。

---

## 5. 尚未完成 / 待推进的功能（Roadmap）

### P0 — 近期高优先级
1. **macOS 开箱即用打包与 CI 自动化**
   - 在 `.github/workflows/build-and-release.yml` 中新增 macOS 构建 Job：自动拉取 `librime.1.dylib`（及其运行时依赖重定位）、`rime-ice` 词库与 `wanxiang-lts-zh-hans.gram` 模型，产出开箱即用的 `.dmg` / `.pkg` 安装包，无需用户手动 `brew install librime` 和下载词库。
   - 在 macOS 设置窗口接入 `UpdateClient.swift` 检查更新 UI。
2. **Windows 端接入本地 `librime` 内核与跨端词库同步**
   - 复用 `rime/` 四端统一方案，在 Windows 端实现 `<10 ms` 离线日常打字 + 开发应用自动英文 + 后台同步 `typeflow_user.dict.yaml`，与 macOS 体验对齐。
3. **服务端热更新脚本补齐 `lexicon_sync.py`**
   - 将 `lexicon_sync.py` 加入 `server/scripts/auto_update_server.sh` 的 `DEPLOY_FILES`，确保 TW/SG 主机自动热更新时一并同步跨端词库模块。
4. **合并当前待合入的 PR**
   - [PR #18](https://github.com/QAQ-SUN-SUN/TypeFlow/pull/18)：`docs: 主力输入法演进规划（双模式架构 + M0–M5 里程碑）`
   - [PR #23](https://github.com/QAQ-SUN-SUN/TypeFlow/pull/23)：`fix(macos): fix candidate panel positioning, menu bar template icon, CN/EN indicator, and settings entry`

### P1 — 体验与智能化深化
4. **全端反馈与自学习闭环**
   - 在 macOS / Windows / iOS 全面接入 `POST /v1/feedback`，当用户改选第 2/3 候选或 `Esc` 还原时自动上报，驱动主机 `user_memory.py` 的词级 diff 学习与准确率统计。
   - 补齐本地 Rime 高频上屏个人新词的自动采集与上行推送（Push）闭环。
5. **长句停顿「无感预览不上屏」预计算**（详见 `docs/roadmap-preview-typo-learning.md` 阶段 B）
   - 连续长句盲打停顿 550–650 ms 且未转换拼音 ≥ 6 字母时后台预计算并展示轻量预览条，按下触发键时直接复用 in-flight 请求，进一步压低体感延迟。
6. **准确率与模型对比观测面板**
   - 基于 `server/logs/transforms.jsonl` 与反馈记录，提供首候选命中率、不同模型（如 Flash-Lite / Flash / Groq）耗时与准确率对比视图。

### P2 — 移动端与生态扩展
7. **iOS 端本地离线 Rime 内核与主力键盘打磨**
   - 集成 `librime` 静态库 / XCFramework，实现 iOS 端离线全拼、中英混输、跨端个人词库同步及完整键盘交互体验。
8. **Android 端立项与实现**
   - 基于 `InputMethodService` + `librime` JNI + 复用 `rime/` 配置包与主机 `/v1/*` 协议。
9. **macOS 独立设置启动器（可选）**
   - 如希望在 `/Applications` 与 Spotlight 中直接搜索打开 TypeFlow 设置，可补充一个轻量伴生启动器或引导脚本。
