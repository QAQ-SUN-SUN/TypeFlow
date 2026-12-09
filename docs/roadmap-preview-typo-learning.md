# TypeFlow 交互增强与智能化规划：预览浮窗、盲打纠错、口语学习与准确率评估

本文档整理 TypeFlow 下一阶段的四大核心体验与可观测性增强方案，基于当前 **薄壳 TSF + `TypeFlow.exe` 守护进程 + `server/` 统一主机中转（纯 Python 3 标准库零依赖）** 架构设计。

### 核心目标与使用前提
- **核心场景**：纯中文长句高速盲打（连续输入长串无空格拼音后统一转换），同时兼顾中英混输与全端（Windows / macOS / iOS）共享能力。
- **模型策略**：主机主力采用极速低价/轻量模型（如 Gemini Flash-Lite / Flash / Groq），允许适度增加预计算请求以换取更低体感延迟，但严格避免阻塞打字流或引入视觉闪烁。
- **稳定性红线**：不引入第三方 Python 依赖；不破坏 TSF 薄壳稳定性；所有个人数据与转换日志仅留存主机本地。

---

## 一、快速查看转换内容（实时预览与多候选浮窗）

### 现状与痛点
- WPF 守护进程已具备无焦点悬浮候选窗（`windows/UI/FloatingCandidateWindow.xaml.cs`），但当前 TSF 模式（`windows/Core/TsfIpcServer.cs`）调用 `StreamTransformAsync` 时未接入 `onPartial` 回调，且仅在整条流结束后才把主结果写回宿主文档。
- 长句盲打开启多候选时，等待全部 1~3 条长句候选生成完毕才上屏，会使实际等待时间放大 1.5~2.5 倍。
- 当前 TSF IPC 请求未携带光标屏幕坐标，守护进程从外部获取 UWP / Electron 光标位置容易偏移。

### 阶段 A（P0）：TSF 联动现有悬浮预览与多候选浮窗（+0 ms 延迟）
1. **实时流式预览**：
   - 在 `TsfIpcServer` 中接入 `HostClient.StreamTransformAsync` 的 `onPartial` 回调，触发转换时由 `TypeFlow.exe` 立刻在光标旁弹出无焦点浮窗，实时展示「原始拼音 → 流式输出预览」。
2. **首行主候选先行（降低长句等待）**：
   - 监听流式输出的首个换行符（第 1 条主候选完成即刻回写或推送就绪态），后续备选在后台继续流完并刷新到浮窗；对超长句（如 > 20 字母）可在 Prompt 中限制最多仅输出 1 条备选。
3. **精准光标定位**：
   - TSF 侧通过 `ITfContextView::GetTextExt` 获取光标屏幕坐标，随 Named Pipe `transform` 请求一并传给守护进程（`caretRect: { x, y, w, h }`），由 `FloatingCandidateWindow` 贴近光标定位。
4. **TSF 本地持有候选列表（规避跨进程隔离风险）**：
   - 响应中已包含完整 `candidates[]` 数组与 `request_id`，由 TSF 侧本地缓存本次转换的 `originalText` 与 `candidates[]`。
   - 用户按 `1`–`3` / `↑` / `↓` 切换候选或按 `Esc` 还原时，直接在 TSF 内部按索引原地替换，避免跨进程向 AppContainer（Edge / 新版记事本）发送带文本指针的自定义消息被 UIPI 拦截。
   - 确认上屏、切换候选或 `Esc` 还原后，异步上报结果至 `POST /v1/feedback`（用于准确率统计与自我学习）。

### 阶段 B（P1.5，可选开关）：长句停顿「预览不上屏」（预计算藏延迟）
1. **长句友好触发门槛**：
   - 避免 350 ms 过于激进导致长句思考间隙频繁闪窗：默认停顿防抖阈值设为 **550–650 ms**（可在设置页调整），且要求**未转换拼音长度 ≥ 6 个字母**才触发预计算。
2. **无感交互形态**：
   - 预计算阶段仅在光标旁展示极轻量单行半透明预览条，**不改动宿主输入框原文**；用户继续按键时立刻静默隐藏，避免闪烁打断心流。
3. **In-flight 请求复用（关键）**：
   - 若预计算已就绪，用户按 `Caps Lock` / `Tab` 直接零等待上屏；
   - 若预计算正在传输中用户就按了触发键，**直接复用当前 in-flight 请求**而非取消重发，避免重复计费与额外延迟。

---

## 二、盲打自我纠错机制

### 典型错误类型
纯中文长句高速盲打的常见错拼包括：
1. **连击重键**：如 `shurrufa`（`rr`）、`gongnneng`（`nn`）。
2. **漏键 / 邻键误触**：如 `renxu`（漏 `g`）、`putongr`（多碰邻键 `r`）。
3. **相邻字母颠倒**：如 `tiqnqi`、`jain`。
4. **模糊音**：前后鼻音（`in/ing`、`en/eng`、`an/ang`）、平翘舌（`z/zh`、`c/ch`、`s/sh`）、`n/l`。
5. **全拼与简拼混打**：长句连打时高频词顺手简拼，如 `womxianzai`、`zheyangd`。

### 实施方案：纯模型层强化（P0，主机 `server/typeflow_server.py`）
- **升级 System Prompt 显式容错规则**：覆盖上述五类错误，并附带 2~3 条极短错拼→正确示例（总增量控制在 **~120 tokens** 内，对延迟影响约 **0–15 ms**）。
- **红线约束**：明确要求「只纠正拼音拼写错误与补全简拼，绝不擅自改写用户语气、绝不扩写或删减原意」。
- **明确不做本地层正则预处理**：纯中文长句上下文极其充分，模型结合语境纠偏的准确度远高于本地规则；放弃本地预处理可彻底避免误伤正常英文单词或把模糊音改偏。

---

## 三、口语保留与个人用语自我学习

借助 `server/` 统一主机中转架构，口语风格配置与个人记忆全部保存在主机本地，**一次配置/学习即可跨 Windows / macOS / iOS 全端共享**。

### 1. 口语与网络梗保留开关（P0）
- 在 `server/config.json` 与 `/v1/transform` 的 `options` 中新增 `preserve_colloquial`（默认 `true`）。
- 在 `build_system_prompt` 中追加硬约束：保留用户的日常口语、语气词（如“嘛/呗/哈/绝了/绷不住”）与常见网络表达，只做拼音转写与错拼纠正，**绝不强行改写成书面语**。

### 2. 主机本地个人记忆库（P1，`server/user_memory.json`）
区分「显式固定词库」与「候选自动学习」两类数据：

```json
{
  "pinned": [
    { "id": "pin_001", "term": "哈基米", "pinyin": "hajimi", "note": "常用梗" }
  ],
  "learned": [
    {
      "id": "lrn_001",
      "term": "哈基米",
      "wrong": "哈吉米",
      "pinyin": "hajimi",
      "hits": 3,
      "last_used": 1765208412
    }
  ]
}
```

- **`pinned`（显式个人词库，最高优先级）**：
  - 用于固定专有名词、人名、口头禅与网络梗；支持在设置页手动增删，或在候选浮窗一键「记住」。
  - 用户录入时若未手填 `pinyin`，服务端可在保存时异步调用一次主机默认模型补全并缓存拼音，保持 `server/` **零第三方依赖**（无需 `pypinyin`）。
- **`learned`（候选自动学习）**：
  - 记录用户偏好的纠错词条、命中次数 `hits` 与最近使用时间 `last_used`；支持在设置页随时查看、一键删除或转正到 `pinned`。

### 3. 选第 2/3 候选的「词级 Diff」无感学习（防学歪设计）
- 客户端在用户选择第 2/3 候选并确认上屏时，异步发送 `POST /v1/feedback`（携带 `request_id`、`selected_index`、原始拼音、被拒首候选 `rejected` 与最终采纳结果 `accepted`）。
- **词级差异提取**：服务端使用 Python 标准库 `difflib.SequenceMatcher` 对比 `rejected` 与 `accepted`，**只抽取出真正不同的局部词段（2–8 字，绝不将整条长句入库）**，并粗定位对应拼音片段后写入 `learned`（`hits += 1`）。
- **防毒记忆策略**：
  - 明确**不做**「追踪 `Esc` 后手动改字自动学习」，避免偶发换词、改写思路产生脏数据与高工程复杂度。
  - 可配置 `min_hits_to_inject`（如默认 `1` 或 `2`），并支持随时删除误学词条。

### 4. 毫秒级 Top-K 动态注入（< 2 ms）
- 严禁全量塞入 System Prompt。服务端处理 `/v1/transform` 时，在内存中对 `pinned` + `learned` 做小写拼音子串/声母简拼匹配（耗时 < 1–2 ms）。
- 仅挑选与当前输入最相关的 **Top 5–8 条**动态追加到 System Prompt 末尾；未命中任何词条时 **+0 token 零注入**。

### 5. 跨端记忆管理接口
- `GET /v1/memory`：获取 `pinned` 与 `learned` 列表。
- `POST /v1/memory`：新增词条，或将指定 `learned` 词条转正为 `pinned`。
- `DELETE /v1/memory/{id}`：删除指定词条。

---

## 四、后台转换留痕日志与自动准确率评估

为量化验证 Prompt 调优、模型切换（如 Flash-Lite vs Groq）与个人词库注入的真实效果，在主机端构建**零实时延迟**的留痕与准确率闭环。

### 1. 后台转换留痕（`server/logs/transforms.jsonl`）
- 每次 `/v1/transform` 请求生成全局唯一 `request_id`，随 SSE `done` 事件（或响应体）返回给客户端。
- 转换完成后由后台线程异步追加 JSONL 记录（不阻塞响应流），支持按天数或文件大小自动滚动清理：

```json
{
  "request_id": "tf_20261208_234012_a1b2",
  "ts": 1765208412,
  "client": "win-tsf",
  "profile_id": "gemini-flash-lite",
  "action": "convert",
  "input": "jintianhajimiyouzaimoyu",
  "candidates": ["今天哈吉米又在摸鱼", "今天哈基米又在摸鱼"],
  "first_token_ms": 180,
  "total_ms": 340,
  "injected_memory": ["哈基米"],
  "quality_flags": [],
  "outcome": "accepted_other",
  "selected_index": 1
}
```

### 2. 双轨自动准确率判定
1. **轨道 A：基于用户行为闭环（主指标，最真实）**
   - 与自我学习共用 `POST /v1/feedback`，客户端在一次转换结束后异步上报 `request_id` 与结局：
     - `accepted_first`：直接采纳第 1 候选（继续打字 / 回车确认 / 浮窗超时自然关闭）→ **首选命中**
     - `accepted_other`：切换并采纳第 2/3 候选 → **次选命中**（同时触发词级 Diff 学习）
     - `reverted`：按 `Esc` 还原原文 → **转换失败 / 误触发**
     - `cancelled`：请求中途取消 → 不计入准确率分母
   - 自动聚合核心 KPI（支持按 **模型 `profile_id` / 输入长度分段 / 日期** 对比）：
     - **首选准确率（Top-1 Accuracy）** = `accepted_first / (accepted_first + accepted_other + reverted)`
     - **整体可用率（Top-K Accuracy）** = `(accepted_first + accepted_other) / total_decided`
     - **还原率（Revert Rate）** = `reverted / total_decided`

2. **轨道 B：本地规则自动质检（零延迟兜底）**
   - 弥补“结果有小错但用户懒得按 `Esc`”的盲区，转换结束时在后台运行毫秒级规则检测，异常写入 `quality_flags`：
     - `unconverted_pinyin`：纯拼音输入中残留未转换的长段拉丁字母
     - `length_anomaly`：输出长度相对输入音节数异常膨胀（扩写/幻觉）或异常截断
     - `format_violation`：违规输出序号、引号、Markdown 标记或未抑制的句末句号
   - *（可选扩展）* 提供离线抽检脚本，定期抽样最近 N 条日志交由强模型做盲打纠错复核打分。

### 3. 统计与日志查询接口
- `GET /v1/stats?days=7`：返回指定周期内的总转换次数、Top-1 / Top-K 准确率、还原率、质检异常率，以及各模型的平均首字延迟与总延迟对比。
- `GET /v1/logs?limit=50&only_failed=false`：拉取最近转换记录，支持仅筛选次选、还原或带 `quality_flags` 的低质量样本，便于快速定位坏案例。

---

## 五、主机本地兼容性与健壮性设计

考虑到主机端（`server/`）可能运行在 Windows / macOS / Linux 不同系统、不同 Python 3.9+ 环境以及旧版配置/旧版客户端共存的场景，所有新增能力必须满足以下兼容要求：

1. **跨操作系统编码、路径与并发安全**
   - **显式 UTF-8**：所有 `user_memory.json`、`transforms.jsonl` 读写必须显式指定 `encoding="utf-8"` 与 `newline="\n"`，避免 Windows 默认 GBK/CP936 导致中文乱码或解析失败。
   - **路径基准与中文路径兼容**：默认数据文件统一基于 `Path(args.config).resolve().parent` 定位（不依赖 `os.getcwd()`），支持中文/空格目录，并允许在 `config.json` 中通过可选 `data_dir` 重定向存储位置。
   - **跨平台并发锁与原子落盘**：`ThreadingHTTPServer` 为多线程模型，不使用 Unix 专属的 `fcntl`；统一采用 `threading.Lock` 保护读写，更新 `user_memory.json` 时通过同目录临时文件 + `os.replace()` 原子替换（Windows 下对短暂 `PermissionError` 做轻量重试），防止并发写坏文件。
2. **旧版 `server/config.json` 零迁移升级**
   - 所有新增配置项（`preserve_colloquial`、`memory.*`、`logging.*`）均提供内置默认值，老配置无需修改即可直接启动。
   - 缺少 `user_memory.json` 或 `logs/` 目录时按需自动创建；若记忆文件损坏，自动备份为 `.bak` 并回退为空状态，不阻断服务启动。
3. **旧版多端客户端向后兼容**
   - `/v1/transform` 的 SSE `done` 事件仅做**增量追加**（新增 `request_id`），保持现有 `type`、`candidates`、`ttft_ms`、`total_ms`、`profile_id` 字段不变，未升级的 Windows / iOS / macOS 客户端可无缝继续使用。
   - 新增的 `/v1/memory`、`/v1/feedback`、`/v1/stats`、`/v1/logs` 接口统一复用现有 `access_token` 鉴权策略。
4. **运行环境与故障隔离**
   - 坚持 **Python 3.9+ 纯标准库零第三方依赖**（`difflib`、`pathlib`、`threading`、`json` 等），不引入需要编译的扩展包。
   - **核心转换链路绝对优先**：日志写入、规则质检或记忆落盘若遇到权限不足、磁盘满等 I/O 异常，仅记录警告并降级，绝不导致 `/v1/transform` 报错或中断。
   - **常驻内存可控**：`GET /v1/stats` 与 `GET /v1/logs` 采用按行流式扫描与滚动清理，避免长期运行后内存持续增长。

---

## 六、本地隐私与 Git 提交边界

- 以下文件包含用户真实输入记录与个人习惯词库，**仅保存于主机本地，严禁提交到仓库**，必须纳入 `.gitignore`：
  - `server/user_memory.json`
  - `server/logs/`
- 客户端设置页需提供「清空日志」与「关闭留痕」开关，确保数据完全可控。

---

## 七、分阶段落地顺序与 PR 规划

| 阶段 | 功能模块 | 主要改动范围 | 预计额外实时延迟 | 建议分支 / PR |
| --- | --- | --- | --- | --- |
| **P0-1** | 盲打纠错 Prompt（含简拼混打）+ `preserve_colloquial` 口语保留开关 | `server/typeflow_server.py`, `server/config.example.json`, `server/test_server.py` | **~0–15 ms**（< 120 tokens） | `feat/server-typo-colloquial-prompt` |
| **P0-2** | 后台转换留痕（JSONL）+ `request_id` + `/v1/feedback` + `/v1/stats` / `/v1/logs` 自动准确率统计 | `server/`, `.gitignore` | **+0 ms**（异步写入与后台规则质检） | `feat/server-transform-logging-stats` |
| **P0-3** | TSF 联动悬浮预览与多候选（`caretRect`、首行先行、TSF 本地候选切换与反馈上报） | `windows/Core/TsfIpcServer.cs`, `windows/UI/FloatingCandidateWindow.xaml.cs`, `windows/tsf/` | **+0 ms**（长句首行先行反而更低） | `feat/win-tsf-floating-hud` |
| **P1** | 主机个人词库（`pinned` + 候选词级 Diff `learned` + Top-K 动态注入）与设置页管理 | `server/`, 客户端设置页 | **< 2 ms**（内存 Top-K 匹配，未命中 +0） | `feat/server-user-memory` |
| **P1.5** | 长句停顿「预览不上屏」预计算（550–650 ms 防抖 + in-flight 复用） | `windows/` | **体感更低**（等待藏于停顿中） | `feat/win-pause-preview` |
