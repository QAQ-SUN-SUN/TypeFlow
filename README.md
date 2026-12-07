# TypeFlow — 自用 macOS 免切换 AI 输入法

基于 macOS 原生 `InputMethodKit` + `SwiftUI` 构建的零依赖、自用版免切换 AI 输入法。平时完全保持纯英文 QWERTY 直通输入，不打断快捷键、终端、Vim 或代码编辑；需要中文/混排时盲打拼音，一键极速流式原地转换。

## 核心特性

- **真正免切换（直通 + ShadowBuffer）**：日常按键全部原样直通，零候选框干扰，不劫持任何单键快捷键。
- **精准抓词与无剪贴板原地替换**：
  1. 选中文本优先；
  2. 否则自动读取光标前刚输入的拼音片段（支持已有中文后接拼音）；
  3. 对不完整支持 `attributedSubstring` 的 App（如部分终端/Electron）自动回退到 ShadowBuffer。
- **默认禁止句尾自动加句号**：在 Prompt 与代码后处理双层兜底，绝不自作聪明在句尾加 `。`（可在设置中随时切换）。
- **中英混输 & 技术词汇保护**：内置常见开发/技术词表，保护英文单词、代码标识符、URL、路径不被强行汉化，支持自定义维护。
- **极速流式 + 多候选微调 + 一键撤销**：
  - 实时流式预览转换进度；
  - 存在同音/断句歧义时弹出轻量磨砂玻璃浮窗，`1-4` 或 `↑`/`↓` 瞬间切换候选；
  - 按 `Esc` 一键还原为原始拼音。
- **模型完全自由（BYOK / 本地模型）**：支持 OpenAI 兼容接口（Gemini 2.5 Flash、DeepSeek、Groq、OpenRouter、硅基流动、本地 Ollama / LM Studio / MLX）以及 Gemini 原生 API，菜单栏一键切换。

## 快捷键速查

| 操作 | 快捷键 |
| --- | --- |
| 拼音/混输转中文 (Convert) | `⌥ Option + Return`（可自定义）或 **双击右侧 `Shift`** |
| 智能润色 (Polish) | `⌥ Option + ⇧ Shift + Return` |
| 中英互译 (Translate) | `⌃ Control + ⌥ Option + Return` |
| 切换候选词（浮窗激活时） | `1`~`4` 或 `↑` / `↓` |
| 确认候选并关闭浮窗 | `Return` 或直接继续打字 |
| 一键还原原始拼音 / 取消请求 | `Esc` |

## 编译与安装

```bash
chmod +x scripts/build_and_install.sh
./scripts/build_and_install.sh
```

首次安装后：
1. 打开 **系统设置 → 键盘 → 文字输入 → 输入法「编辑…」→ 点击左下角 `+` → 简体中文 → 选择 `TypeFlow` → 添加**。
2. 切换到 `TypeFlow` 后，点击右上角输入法菜单栏图标 → **偏好设置与测试台…**，填入你的 API Key（或切换本地 Ollama）即可直接用测试台验证延迟与效果。
3. 如需在少数终端/Electron App 中使用回退删除替换，建议在 **系统设置 → 隐私与安全性 → 辅助功能** 中允许 `TypeFlow`。
