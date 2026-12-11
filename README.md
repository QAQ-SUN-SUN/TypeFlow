# TypeFlow — 跨平台免切换 AI 输入法（统一主机中转架构）

安装、使用、升级与故障排查请参见[《TypeFlow 各端使用说明》](使用说明.md)。

平时完全保持纯英文 QWERTY 直通输入，不打断快捷键、终端、Vim 或代码编辑；需要中文/混排时盲打拼音，一键极速流式原地转换。

**统一主机中转架构**：所有模型调用、Prompt 组装与 API Key 管理统一由主机端 [`server/typeflow_server.py`](server/typeflow_server.py) 负责，Windows / iOS 客户端本身**不直接调用外部模型，也不保存任何 API Key**，只需填主机地址即可一键拉取主机预留的多个模型接口并随时切换。

---

## 仓库结构

| 目录 | 说明 |
| --- | --- |
| `server/` | **统一主机中转服务**（纯 Python 3 标准库，零依赖），预留多模型多协议接口（OpenAI 兼容 / Gemini 原生 / Anthropic 原生），对外提供 `/v1/profiles` 与 `/v1/transform` SSE 流式接口 |
| `windows/` | **Windows 端客户端**（.NET 8 WPF + Win32 低级键盘钩子），绿色单文件 `.exe`，支持全局免切换盲打、双击右 Shift、`Alt+Enter`、`Alt+Shift+Enter`、`Ctrl+Alt+Enter`、无焦点悬浮候选窗与实时测试台 |
| `ios/` | **iOS 端主 App + 自定义键盘扩展**（SwiftUI + `UIInputViewController`，iOS 16+），自签友好（支持 App Group 同步 + 自签剥离 App Group 时剪贴板 JSON 一键导入），可打包未签名 `.ipa` |
| `Sources/TypeFlow/` | **macOS 原生 InputMethodKit 端**（初始版本） |
| `.github/workflows/build.yml` | GitHub Actions 自动测试主机服务，并自动产出 Windows `TypeFlow.exe` 与 iOS 未签名 `TypeFlow-iOS-unsigned.ipa` |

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
- **GitHub Actions**：在仓库的 Actions 页面下载 `TypeFlow-Windows-x64` 产物，得到绿色单文件 `TypeFlow.exe` 双击即用。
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

### 独立系统输入法（TSF，`windows/tsf/`）
除了绿色单文件 `TypeFlow.exe` 之外，TypeFlow 还提供基于 Windows Text Services Framework (TSF) 的原生 C++20 COM DLL（`TypeFlowTSF.dll`）：
- 支持注册到 Windows 系统语言栏，通过 **`Win + Space`** 随时切入/切出 TypeFlow，并在文档上下文中通过 `ITfEditSession` 原生原地替换拼音（兼容 UWP / Edge / 新版记事本）。
- 共享 `%APPDATA%\TypeFlow\config.json` 配置；支持单按 **`Caps Lock`**（`Shift + Caps Lock` 保留大小写切换）与 **`Alt + Enter`** 转换、**`Esc`** 还原。
- 可从 GitHub Actions 下载 `TypeFlow-Windows-TSF-x64` 产物，或参考 [windows/tsf/README.md](windows/tsf/README.md) 本地编译与管理员安装。

---

## 第三步：iOS 端自签与使用 (`ios/`)

### 获取未签名 IPA
- **GitHub Actions**：在仓库的 Actions 页面下载 `TypeFlow-iOS-Unsigned-IPA` 产物（`TypeFlow-iOS-unsigned.ipa`）。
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
