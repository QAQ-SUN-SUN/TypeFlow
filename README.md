# TypeFlow — 跨平台本地 + AI 双模式输入法（统一主机中转架构）

安装、使用、升级与故障排查请参见[《TypeFlow 各端使用说明》](使用说明.md)，完整架构与功能进展请参见[《项目现状与功能路线图》](docs/project-status-and-roadmap.md)。

平时在终端、IDE 等开发工具中自动保持纯英文 QWERTY 直通输入，不打断快捷键与代码编辑；日常写作支持基于 `librime` + 雾凇词库的 **<10 ms 本地离线中文输入**，遇到长句盲打、错拼纠错、润色或中英互译时一键极速流式调用 AI。

**统一主机中转架构**：所有模型调用、Prompt 组装、跨端词库同步与 API Key 管理统一由主机端 [`server/typeflow_server.py`](server/typeflow_server.py) 负责，Windows / iOS / macOS 客户端只需填主机地址即可一键拉取主机预留的多个模型接口并随时切换（macOS 亦支持本地直连模式）。

---

## 仓库结构

| 目录 | 说明 |
| --- | --- |
| `server/` | **统一主机中转服务**（纯 Python 3 标准库，零依赖），支持多模型多协议 SSE 流式转发（OpenAI 兼容 / Gemini 原生 / Anthropic 原生）、跨端个人词库同步（`/v1/lexicon/sync`）、持续学习与个人记忆库（`/v1/learning/*`、`/v1/memory`、`/v1/feedback`）及延迟统计 |
| `rime/` | **四端统一 Rime 本地内核配置包**（`typeflow_pinyin`、`rime_ice` 雾凇词库挂载、`melt_eng` 中英混输、一级简码与跨端个人同步词库模板） |
| `Sources/` | **macOS 原生 InputMethodKit 端**（Swift + `CRimeShim`），内置本地 Rime 离线打字、开发工具自动英文直通、菜单栏 `[中]/[En]` 徽标、主机模型同步与延迟诊断、跨端词库与 90 天删词屏蔽同步、分阶段自动更新 |
| `windows/` | **Windows 端客户端**（.NET 8 WPF 守护进程 + `windows/tsf/` 原生 C++20 TSF 系统输入法），支持本地 `librime` 离线组字与离线工具（`rq`/`sj`/`xq`、`=计算器`、程序员标点、`[`/`]` 定字）、开发工具自动英文与模式气泡、跨端词库与持续学习管理 UI、无焦点置顶悬浮候选窗、主机延迟诊断与退出时静默更新 |
| `ios/` | **iOS 端主 App + 自定义键盘扩展**（SwiftUI + `UIInputViewController`，iOS 16+），自签友好（支持 App Group 同步 + 自签剥离 App Group 时剪贴板 JSON 一键导入），可打包未签名 `.ipa` |
| `ci/` | [推送版本标签自动发布](使用说明.md#tag-release)。Windows 仅打包 Windows。Mac 负责 macOS、iOS，并触发 GCP Cloud Build 测试后发布服务端。 |
| `.github/workflows/build-and-release.yml` | GitHub Actions 仅手动运行，可单选主机测试、Windows、macOS 或 iOS，也可执行全平台构建与发布。见[按需构建说明](使用说明.md#manual-builds) |
| [`$typeflow-gcp-release`](.agents/skills/typeflow-gcp-release/SKILL.md) | 项目级构建与发布技能。按请求选择只读检查、云测、草稿或正式发布，核对标签与附件。 |

---

## 第一步：在主机启动统一中转服务 (`server/`)

1. 复制配置模板并填入你想启用的模型 API Key（预留了 Gemini 2.5 Flash、DeepSeek、Groq、OpenAI、Claude、硅基流动、OpenRouter、阿里百炼、自定义 OneAPI/NewAPI 网关等 9 个接口）：

```bash
cp server/config.example.json server/config.json
# 编辑 server/config.json 填入对应模型的 api_key（可选设置 access_token 保护主机）
```

2. 启动主机服务（无需 `pip install` 任何依赖）：

```bash
python3 server/typeflow_server.py
# 默认监听 http://0.0.0.0:8765
```

3. 运行单元测试验证：

```bash
python3 -m unittest discover -s server -p "test_*.py" -v
```

---

## 第二步：Windows 端使用与编译 (`windows/`)

### 直接下载或本地编译
- 从 [GitHub Releases](https://github.com/QAQ-SUN-SUN/TypeFlow/releases) 下载并完整解压 `TypeFlow-Windows-x64.zip`。只使用托盘快捷键时也可单独下载 `TypeFlow.exe`。
- **本地编译**（需安装 .NET 8 SDK）：
  ```powershell
  .\windows\scripts\build_windows.ps1
  # 产物位于 windows\dist\TypeFlow.exe
  ```

### 使用方式
1. 运行 `TypeFlow.exe`，右下角出现系统托盘图标，双击或右键打开 **偏好设置与测试台**。
2. 填入主机地址（如 `http://127.0.0.1:8765` 或局域网/Tailscale 主机地址 `http://192.168.1.10:8765`），点 **保存并拉取主机模型列表**。
3. 在任意软件（记事本、VS Code、微信、浏览器、终端等）中盲打拼音，按快捷键原地流式转换：

| 操作 | 快捷键 |
| --- | --- |
| 拼音/混输转中文 (Convert) | `Alt + Enter`（可自定义）或 **双击右侧 `Shift`** |
| 智能润色 (Polish) | `Alt + Shift + Enter`（优先处理选中文本） |
| 中英互译 (Translate) | `Ctrl + Alt + Enter`（优先处理选中文本） |
| 切换候选词（浮窗激活时） | `1`~`4` 或 `↑` / `↓` |
| 确认候选并关闭浮窗 | `Enter` 或直接继续打字 |
| 一键还原原始拼音 / 取消请求 | `Esc` |

### 独立系统输入法（TSF，`windows/tsf/`）与本地离线 Rime
除了绿色单文件 `TypeFlow.exe` 之外，TypeFlow 还提供基于 Windows Text Services Framework (TSF) 的原生 C++20 COM DLL（`TypeFlowTSF.dll`）：
- 支持注册到 Windows 系统语言栏，通过 **`Win + Space`** 随时切入/切出 TypeFlow，并在文档上下文中通过 `ITfEditSession` 原生原地替换拼音（兼容 UWP / Edge / 新版记事本）。
- **本地离线输入**：在「偏好设置 → 词库与学习」启用本地 Rime 并放入 x64 `rime.dll` 与雾凇词库后，可直接在光标处弹出横排置顶候选栏，支持 `rq`/`sj`/`xq`、`=计算器`、程序员半角标点、`[`/`]` 以词定字以及跨端个人词库自动同步；缺失运行时时自动平滑降级为纯云端模式。
- 共享 `%APPDATA%\TypeFlow\config.json` 配置；支持单按 **`Caps Lock`**（`Shift + Caps Lock` 保留大小写切换）、自定义主转换热键、双击右 `Shift`、润色/翻译热键、候选点击与 **`Esc`** 还原。
- 可从 GitHub Releases / Actions 下载 Windows 组合包，或参考 [windows/tsf/README.md](windows/tsf/README.md) 与 [使用说明.md](使用说明.md) 本地编译与管理员安装。

---

## 第三步：iOS 端自签与使用 (`ios/`)

### 获取未签名 IPA
- 需要从源码构建时，见 [iOS 构建流程](docs/ios-build.md)，包含 Mac 本地打包、GitHub Actions 单端构建和键盘扩展验收。
- 从 [GitHub Releases](https://github.com/QAQ-SUN-SUN/TypeFlow/releases) 选择提供 `TypeFlow-iOS-unsigned.ipa` 的版本，下载后自行签名侧载。
- **macOS 本地打包**：
  ```bash
  brew install xcodegen
  chmod +x ios/scripts/build_unsigned_ipa.sh
  ./ios/scripts/build_unsigned_ipa.sh
  # 产物位于 ios/dist/TypeFlow-iOS-unsigned.ipa
  ```

### 自签安装与启用
1. 使用 **AltStore / SideStore / Sideloadly / 巨魔 TrollStore** 自签安装 `TypeFlow-iOS-unsigned.ipa`。
2. 打开手机 **设置 → 通用 → 键盘 → 键盘 → 添加新键盘… → 选择 `TypeFlow`**，然后点进 `TypeFlow` 开启 **允许完全访问**（键盘访问主机服务必需）。
3. 打开 **TypeFlow 主 App**，填入主机地址并点 **保存并拉取主机模型列表**。
4. **自签 App Group 兜底**：如果所用自签工具剥离了 App Group 权限，主 App 页面会显示「自签独立模式」——点一下 **复制配置 JSON 到剪贴板**，再切到 TypeFlow 键盘点顶部橙色 **「导入」** 按钮即可完成同步。
5. 打字时直接盲打英文拼音，点键盘顶部的 **「转 / 润 / 译」** 或右下角 **「AI 转」** 即可流式原地转换，支持多候选切换与一键 **「还原」**。
