# TypeFlow 演进规划：从 AI 转换工具到主力日常输入法

> 目标：让用户全天候只用 TypeFlow，不再切回搜狗 / 微软拼音 / 微信输入法。
>
> 关联文档：[roadmap-preview-typo-learning.md](./roadmap-preview-typo-learning.md)（预览浮窗、纠错、个人词库、留痕统计，P0–P1 已落地）。本文档承接其后续，其中「P1.5 停顿预计算」并入本文 M3 统一规划，以本文为准。

---

## 零、现状基线（规划起点）

| 能力 | 现状 | 代码位置 |
| --- | --- | --- |
| 输入模型 | **透传 + 事后替换**：字母直接进入宿主文本框，触发后由 TSF 回删缓冲区并写入转换结果 | `windows/tsf/TextService.cpp`、`EditSession.cpp` |
| 触发方式 | `Caps Lock`（默认）/ `Alt+Enter` / 双击右 `Shift` → 转换；`Alt+Shift+Enter` → 润色；`Ctrl+Alt+Enter` → 翻译；双击 `Caps Lock` → 润色（可选）；停顿自动触发 / 标点边界自动触发（默认关闭） | `windows/Native/InputEngine.cs`、`windows/Core/ConfigStore.cs` |
| 候选交互 | 替换上屏后：`1`–`3` / `↑` `↓` 就地换成其他候选，`Esc` 撤销还原 | `TextService.cpp` |
| 候选浮窗 | 跟随 `caretRect` 的卡片式浮窗，纵向排列候选 | `windows/UI/FloatingCandidateWindow.xaml(.cs)` |
| 上下文 | 无，每次 `/v1/transform` 只发送当前缓冲区 | `server/typeflow_server.py` |
| 学习与统计 | 个人词库 `/v1/memory`、反馈 `/v1/feedback`、`/v1/stats`（目前只有平均 TTFT / 总耗时） | `server/user_memory.py`、`server/transform_log.py` |
| 延迟 | 直连实测首字约 0.9–1.2 s（`vertex-3.5-flash-lite`）；走系统代理 / TUN 时 2–16 s（PR #17 已让客户端绕过代理） | — |
| macOS / iOS | 已能读取光标前文本（IMK `attributedSubstring` / `documentContextBeforeInput`），目前只用来截取缓冲区 | `Sources/TypeFlow/TypeFlowInputController.swift`、`ios/TypeFlowKeyboard/KeyboardViewController.swift` |

---

## 一、核心差距与可量化目标

| # | 差距 | 用户感知 | 衡量指标 | 现状 | 目标 |
| --- | --- | --- | --- | --- | --- |
| 1 | 无上下文 | 下一句接不住上一句；文档中间插字时同音词、专有名词出错 | 带上下文样本的 Top-1 采纳率（`/v1/stats`） | 未统计 | 比无上下文基线提升 ≥ 10 个百分点 |
| 2 | 候选栏形态割裂 | 像「AI 弹窗」，不像输入法 | 主观评估 + 误触率 | — | 横向紧凑栏，按键语义与主流输入法一致 |
| 3 | 短词延迟高 | 「好的」「收到」也要等 1 s | 按下按键到首个候选出现的端到端耗时 P50 / P95 | ≈ 1 s | 短词（本地）P95 < 30 ms；长句（云端）首字 P50 < 600 ms |
| 4 | 编辑风险 | 回删误伤周边文字；聊天里按 `Enter` 误发消息；字母触发网页快捷键 / `@` 弹窗 | 误伤 / 误发事件数（手工回归用例） | 透传模型下无法根除 | 主力模式下为 0 |
| 5 | 断网失语 | 主机不可达时打不出中文 | 离线时能否持续输入 | 熔断后纯英文透传 | 降级为本地词库，持续可用 |

> [!NOTE]
> 第 3 项必须先拿到真实分段耗时（M0）再定最终数值，表中目标属于初始假设。

---

## 二、关键架构决策：两种输入模型并存

原规划把「`Space` 上屏首选、`Enter` 上屏英文、`Backspace` 改拼音」放进了 Phase 1B（候选栏），但**这些按键语义在现行的「透传 + 事后替换」模型下做不到**：

- 透传模型里，`Space` / `Enter` / `Backspace` 必须交还给宿主，否则用户没法正常打英文、换行和删字；
- 只有当拼音停留在 **TSF Composition（带下划线的未上屏区）** 里、TSF 接管按键时，这些语义才成立；
- 而一旦进入 Composition，每敲一个键都要立刻出候选，等云端 1 s 不可接受，所以**本地词库引擎是 Composition 模式的前置条件**，不能拆到后面再做。

因此把产品拆成两种模式，渐进演进：

| | AI 增强模式（现行，继续保留） | 主力模式（新增） |
| --- | --- | --- |
| 输入模型 | 透传 + 事后替换 | TSF Composition 未上屏区 |
| 适合人群 | 搭配其他输入法使用、主要打英文、偶尔用 AI 转换的用户 | 想完全替代传统输入法的用户 |
| 候选来源 | 云端 LLM | 本地词库即时出候选 + 云端 LLM 异步增强 |
| 中英判断 | `PinyinDetector` 自动识别 | 显式 `中` / `En` 状态（`Shift` 切换） |
| 按键语义 | 触发键 + 替换后 `1`–`5` 换候选、`Esc` 撤销 | 完整传统输入法语义（见第四节） |
| 断网表现 | 熔断为纯透传 | 降级为本地词库 |

```mermaid
flowchart LR
    Key["按键"] --> ModeSel{"当前模式"}
    ModeSel -->|"AI 增强模式"| Pass["透传进入宿主"]
    Pass --> Trig["触发键 / 停顿 / 标点边界"]
    Trig --> Cloud["/v1/transform + 双向语境"]
    Cloud --> Replace["事后替换上屏"]
    ModeSel -->|"主力模式 · 中"| Comp["TSF Composition 未上屏区"]
    Comp --> LocalEng["本地引擎：音节切分 + 词库 + 用户词 + LRU"]
    Comp -->|"长句 / 停顿 / 错拼"| Cloud2["/v1/transform + 双向语境"]
    LocalEng --> Bar["横向候选栏"]
    Cloud2 -->|"AI 候选槽位"| Bar
    Bar --> Commit["Space / 数字 上屏"]
    ModeSel -->|"主力模式 · En"| Pass2["直接透传"]
    Commit --> Learn["/v1/feedback -> 个人词库与统计"]
    Replace --> Learn
```

---

## 三、核心能力设计

### 1. 双向语境（`context_before` / `context_after`）

同时覆盖两个场景：**连续聊天时打下一句**，以及**光标点进已有文档中间插字 / 改写**。

**采集来源（按优先级）**

| 平台 | 第一来源 | 降级来源 |
| --- | --- | --- |
| Windows | TSF 在触发时开一个只读 EditSession，用 `ITfRange` 读取光标前约 100 字、光标后约 60 字 | 守护进程按前景 `HWND` 缓存最近 2–3 句已上屏文本（≤ 120 字，切窗口或空闲 5 分钟清空） |
| macOS | IMK `client.attributedSubstring(from:)`（现有代码已能读前文，补上后文） | 同上的会话缓存 |
| iOS | `textDocumentProxy.documentContextBeforeInput` / `documentContextAfterInput`（系统原生 API） | — |

> [!TIP]
> macOS / iOS 已经在读前文，接入成本很低，不需要等到最后阶段，可以和 Windows 并行推进（见 M1）。

**协议扩展（`POST /v1/transform`，全部为可选字段，向后兼容）**

```json
{
  "text": "boke tsf",
  "action": "convert",
  "context": {
    "before": "系统架构采用",
    "after": "来确保低延迟和稳定性",
    "source": "tsf_range",
    "app": { "category": "document", "process": "WINWORD.EXE" }
  },
  "options": { "preserve_colloquial": true }
}
```

- 上下文统一收进 `context` 对象，便于以后扩展（例如 `selection`、`source`），不再往顶层平铺字段。
- 服务端兜底截断：`before` ≤ 200 字、`after` ≤ 100 字，超长时只保留离光标最近的部分。
- `GET /health` 返回 `capabilities: ["context_v1", ...]`，客户端据此判断是否发送新字段，避免旧主机报错。
- `app.category` 由客户端按进程名映射（`chat` / `document` / `code` / `browser` / `other`），映射表放在客户端配置中，服务端只认类别。

**Prompt 组装**

- **System Prompt 保持静态**，上下文放进 user 消息，例如 `<before>…</before><input>…</input><after>…</after>`，这样能命中上游模型的前缀缓存，避免每次请求都让缓存失效。
- 约束写法：前后文只用于同音词消歧、专有名词延续和边界标点衔接，**禁止在输出里重复前后文**；服务端额外做一次后处理，如果输出以 `before` 结尾片段开头、或以 `after` 开头片段结尾，就剥掉重复部分。
- 额外输入约 80–150 tokens。对首字延迟的影响先估计在 0–20 ms，以 M0 埋点实测为准。

**隐私边界**

- 密码框（`InputScope` 为 `IS_PASSWORD` 等）、系统安全桌面、用户自定义的敏感应用黑名单：**不读取上下文，也不触发转换**。
- `context` 只用于当次推理，默认不写入 `transforms.jsonl`。如需排查问题，用开关显式开启，并只记录长度和哈希。
- 设置页提供「发送上下文」总开关，以及按应用单独关闭。

---

### 2. 横向紧凑候选栏（Classic IME Bar）

```text
┌──────────────────────────────────────────────────────────┐
│ wo men xian zai qu chi fan ba                       ●    │  ← 拼音（带音节分隔）+ 状态点
├──────────────────────────────────────────────────────────┤
│ 1 我们现在去吃饭吧  2 我们现在去吃饭把  3 …   ✨ AI  ‹ › │  ← 横向候选 + AI 槽位 + 翻页
└──────────────────────────────────────────────────────────┘
状态点：蓝 = AI 计算中 / 绿 = AI 候选就绪 / 灰 = 离线（仅本地）
```

**分两步交付**

1. **视觉先行（M2，AI 增强模式下即可使用）**：把 [FloatingCandidateWindow.xaml](../windows/UI/FloatingCandidateWindow.xaml) 改为横向紧凑双行布局；按键沿用现行语义（替换后 `1`–`5` / `←` `→` / `↑` `↓` 换候选、`Esc` 撤销），把候选上限从 3 扩到 5。
2. **完整语义（M4，主力模式）**：`Space` / `Enter` / `Backspace` / 翻页等，详见第四节按键表。

**定位与渲染**

- 紧贴 `caretRect` 下方 4–6 px 显示；碰到屏幕底边就翻到光标上方，碰到右边就向左对齐；多显示器下按 Per-Monitor DPI 换算坐标。
- 全程 `WS_EX_NOACTIVATE`，不抢焦点；流式更新只原地刷新文本，不销毁重建窗口。
- 长句候选超宽时：首选单独占一行，其余候选截断并显示省略号。

**本地 / AI 候选融合规则（防止候选「跳位」）**

- 本地候选先出；AI 结果到达后**放进固定的 ✨ AI 槽位**，不打乱已经显示的本地候选顺序。
- 在主力模式下，如果 AI 结果在用户还没有任何操作时（例如 300 ms 内）就到达，且拼音 ≥ 6 个字母，AI 候选可以提升为首选；一旦用户移动过高亮或已经过了这个时限，就不再改动首选。
- 本地首选和 AI 结果相同时去重，只显示一次，并把状态点标为绿色。

---

### 3. 主力模式：TSF Composition + 本地引擎

二者强耦合，作为同一个里程碑交付（M4）。

**Composition 行为**

- `中` 状态下，字母键由 TSF 接管并写入 Composition 未上屏区；宿主看不到中间态字母，所以不会误触 `@` 弹窗、网页快捷键或回车发送。
- 上屏只替换 Composition 范围内的内容，**不碰周边任何已有文本**，从根本上消除文档中间插字时误伤周边文字的问题。
- `En` 状态下完全透传，和现行 AI 增强模式的熔断行为一致。

**本地引擎（运行在 `TypeFlow.exe`，TSF 只同步查询结果）**

- **音节切分**：复用 `PinyinDetector` 的音节表，支持全拼、简拼和混合输入（如 `wmxzqcfb`、`womxianzai`）。
- **词库层次**：系统词库（只读）+ 用户词（来自 `/v1/memory` 的 `pinned` / `learned`，本地缓存）+ 最近 1000 条采纳句 LRU。
- **IPC 与性能**：TSF ↔ 守护进程沿用现有命名管道；本地查询走同步快速通道，超时 20 ms 就只显示拼音、不阻塞按键。守护进程不可达时 TSF 自动退回透传（现有熔断机制）。
- **云端增强触发**：拼音 ≥ 6 个字母且停顿 ≥ 500 ms，或用户主动按增强键时，异步请求 `/v1/transform`（附带双向语境），结果进入 AI 槽位。
- **离线**：主机不可达时只用本地候选，状态点变灰；网络恢复后自动重新启用 AI。

> [!IMPORTANT]
> **词库来源需要先决策**：常见开源拼音词库的许可证各不相同（有的是 GPL，有的是 CC-BY-SA），会影响 TypeFlow 的分发方式。开工前必须先确认词库来源和许可证，再决定内置、首次运行时下载，还是自建高频词表。

---

### 4. 文档编辑：划词就地改写

- **复用现有热键**：`Alt+Shift+Enter` 润色、`Ctrl+Alt+Enter` 翻译、双击 `Caps Lock` 润色（可选）。不新增热键，只扩展行为：**有选区时作用于选区，没有选区时作用于缓冲区**。
- TSF 读取选区文本，以及选区前后的语境（`context.before` / `context.after`），再加上 `context.selection` 标记，保证改写后人称、术语、语气和整段一致。
- 结果就地替换选区，候选栏给出 1–3 个改写版本；`Esc` 一键还原原文（沿用现有撤销机制）。
- 对 Markdown、公式、代码块和 URL 做保护：服务端在 `app.category = document / code` 时加强「保持标记原样」的约束，客户端在替换前后比对标记符号数量，数量不一致时提示并保留原文。

---

### 5. 延迟治理

1. **先测量再优化（M0）**
   - 客户端埋点分段耗时：`按键 → 发出请求 → 首个 token → 上屏`，并随 `/v1/feedback` 上报；
   - `/v1/stats` 在平均值之外补充 **P50 / P95**，并按模型、按 `app.category` 分桶；
   - 设置页「一键延迟诊断」：对比直连和系统代理的 RTT、`/health` 和一次真实 transform 的耗时，直接指出是网络绕路还是模型慢。
2. **停顿预计算（M3，取代旧文档 P1.5）**
   - 统一使用现有配置 `AutoPauseDelayMs`（默认 500 ms，可调），不再出现 450 / 550 / 650 多套数字；
   - 行为从「停顿后自动上屏」改为**「停顿后预计算、只预览不上屏」**，用户按触发键时零等待上屏；
   - 触发键按下时，如果对同一缓冲区的请求还在进行中，直接复用，不取消重发；缓冲区变了才取消。
3. **按长度路由模型**：短句、中句路由到最快的模型（目标 TTFT < 300 ms），润色和翻译走强模型；路由规则放在主机配置里，客户端不需要感知。

---

### 6. 传统输入法细节

- **中英切换**：**左 `Shift` 单击**切换 `中` / `En`，光标旁闪现 0.6 s 的状态提示。右 `Shift` 保留现有「双击触发转换」，避免冲突。
- **智能标点**：`中` 状态下默认输出全角标点；数字中间的 `.`（如 `3.14`）、URL、路径（`C:\`、`a/b`）以及 `app.category = code` 时保持半角。
- **快捷短码**：`rq` 输出日期、`sj` 输出时间，支持用户自定义短码（邮箱、地址等），存在本地，跨端同步留作后续。
- **设置与诊断面板**：个人词库管理（`/v1/memory`）、准确率与延迟看板（`/v1/stats`）、一键延迟诊断、敏感应用黑名单、模式切换（AI 增强 / 主力）。

---

## 四、统一按键映射

| 按键 | 现状 | AI 增强模式（M2 后） | 主力模式 · 中（M4 后） |
| --- | --- | --- | --- |
| 字母 | 透传 | 透传 | 进入 Composition |
| `Space` | 透传 | 透传 | 上屏高亮候选（默认首选） |
| `Enter` | 透传（开启边界触发时，若识别为拼音则先转换） | 同现状 | 上屏原始字母 |
| `Backspace` | 透传 | 透传 | 删除 Composition 中的最后一个字母 |
| `1`–`5` | 替换后 `1`–`3` 换候选 | 替换后 `1`–`5` 换候选 | 直接上屏对应候选 |
| `←` `→` | 透传 | 替换后切换高亮 | 切换高亮 |
| `↑` `↓` | 替换后切换候选 | 同现状 | 切换高亮 |
| `-` `=` / `PgUp` `PgDn` | 透传 | 透传 | 候选翻页 |
| `Tab` | 透传 | 透传 | 透传（不占用，避免和表单、编辑器冲突） |
| `Esc` | 撤销替换 | 撤销替换 | 清空 Composition |
| `Caps Lock` | 触发转换 | 同现状 | 云端增强当前 Composition |
| 左 `Shift` 单击 | 透传 | 透传 | 切换 `中` / `En` |
| 右 `Shift` 双击 | 触发转换 | 同现状 | 同 `Caps Lock` |
| `Alt+Shift+Enter` / `Ctrl+Alt+Enter` | 润色 / 翻译缓冲区 | 有选区时作用于选区 | 同左 |

---

## 五、里程碑与 PR 规划

```mermaid
flowchart LR
    M0["M0 基线测量"] --> M1["M1 双向语境"]
    M0 --> M3["M3 停顿预计算"]
    M1 --> M2["M2 横向候选栏"]
    M1 --> M5["M5 划词改写与细节"]
    M2 --> M4["M4 主力模式"]
    M3 --> M4
    M4 --> M5
```

| 里程碑 | 交付内容 | 涉及端 | 建议分支 | 验收标准 |
| --- | --- | --- | --- | --- |
| **M0 基线测量** | 客户端分段耗时埋点；`/v1/stats` 增加 P50 / P95 和分桶；设置页一键延迟诊断 | `server/`、`windows/` | `feat/server-latency-percentiles`、`feat/win-latency-diagnostics` | 能看到 7 天内各模型的 P50 / P95；诊断能区分代理绕路和模型慢 |
| **M1 双向语境** | `context` 协议 + `/health` capabilities + Prompt 改造 + 服务端截断和去重；Windows TSF 读取前后文 + HWND 会话缓存；macOS / iOS 接入前后文；隐私开关和黑名单 | `server/` 先合，客户端各自独立 PR | `feat/server-bidirectional-context`、`feat/win-context-capture`、`feat/macos-context`、`feat/ios-context` | 旧客户端回归通过；带上下文样本的 Top-1 采纳率较基线明显提升；密码框不发送上下文；首字延迟增加 < 20 ms |
| **M2 横向候选栏** | 横向紧凑双行布局、候选扩到 5 个、`←` `→` 切换、定位翻转与 DPI 适配 | `windows/` | `feat/win-classic-ime-bar` | 在微信、Word、Chrome、VS Code 中显示位置正确、不抢焦点、刷新不闪烁 |
| **M3 停顿预计算** | 自动停顿从「直接上屏」改为「只预览」；in-flight 复用；按长度路由模型 | `windows/`、`server/` | `feat/win-pause-preview` | 停顿 ≥ 500 ms 后按触发键，上屏耗时 P50 < 50 ms |
| **M4 主力模式** | TSF Composition；本地引擎（音节切分、词库、用户词、LRU）；本地 / AI 融合；左 `Shift` 中英切换；离线降级；模式开关 | `windows/tsf/`、`windows/` | `feat/win-tsf-composition`、`feat/win-local-engine`（可拆成多个 PR） | 短词 P95 < 30 ms；误伤 / 误发回归用例为 0；断网可持续输入；守护进程退出时 TSF 退回透传 |
| **M5 划词改写与细节** | 选区润色 / 翻译；标记保护；智能标点；快捷短码；完整设置面板 | `windows/`、`windows/tsf/`、`server/` | `feat/win-selection-edit`、`feat/win-ime-polish` | 选中文本改写后 `Esc` 能完整还原；Markdown / 代码标记前后数量一致 |

> [!NOTE]
> 按照 [AGENTS.md](../AGENTS.md)，服务端协议改动（M0、M1 的 server 部分）要小步提交、尽快合入 `main`，方便其他设备的客户端同步开发；各端客户端改动分别提独立 PR。

---

## 六、兼容性与风险

| 风险 | 影响 | 对策 |
| --- | --- | --- |
| 部分宿主对 TSF 的文本读取支持不完整（部分 Electron / 自绘控件、终端、全屏游戏） | `context` 读不到，或 Composition 显示异常 | 读取失败时静默降级到会话缓存；维护兼容性清单；对问题应用自动切回 AI 增强模式 |
| 以管理员权限运行的窗口（UIPI） | 低权限守护进程的 IPC 或浮窗受限 | 检测到时提示；TSF 保持透传 |
| 和其他输入法共存、`Win+Space` 切换 | 状态混乱 | 失去焦点或被停用时 TSF 一律重置状态（现有 `ResetState` 已覆盖） |
| 本地 / AI 候选跳位 | 选错字 | 严格执行第三节第 2 点的融合规则 |
| 词库许可证 | 分发合规 | M4 开工前完成决策（见第七节） |
| 上下文隐私 | 文档内容上传到主机 | 密码框和黑名单不读取；默认不落盘；提供总开关 |
| 新增按键接管 | 破坏用户已有习惯 | 主力模式需显式开启；AI 增强模式的按键行为保持不变 |

---

## 七、待决策事项

1. **词库来源**：使用哪份开源词库（许可证是否允许 TypeFlow 的分发方式），还是自建高频词表起步？
2. **默认模式**：新安装默认 AI 增强模式，还是主力模式？（建议 M4 稳定前默认 AI 增强模式。）
3. **AI 候选提升为首选的时限**：300 ms 是初始值，需要 M0 数据和实际试用来校准。
4. **上下文默认开关**：默认开启（体验更好）还是默认关闭（更保守）？

---

## 八、稳定性与隐私约束（贯穿所有阶段）

1. **打字链路优先**：上下文读取、日志、词库 I/O 等任何环节出错都要静默降级，不能阻塞按键或卡住宿主。
2. **薄壳 TSF**：TSF DLL 只负责按键接管、Composition、坐标与上下文读取、本地候选同步查询；网络和复杂逻辑留在 `TypeFlow.exe` 和 `server/`。
3. **协议向后兼容**：新字段全部可选，通过 `/health` capabilities 协商；旧版 Windows / macOS / iOS 客户端不受影响。
4. **隐私**：`context` 只用于当次推理，默认不落盘；密码框和黑名单应用不读取、不上传。
