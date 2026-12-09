# TypeFlow 打字全过程自动学习、跨端同步与本地隐私脱敏设计文档

> 文档版本：v1.0  
> 更新日期：2026-12-10  
> 适用范围：macOS / Windows / iOS / Android 客户端与 `server/` 统一主机服务

---

## 1. 背景与核心目标

当前 TypeFlow 已具备本地 `librime` 离线打字（`<10 ms`）与按需 AI 转换能力，但此前的学习机制仅覆盖「AI 转换后改选第 2/3 候选」的少数场景，未能覆盖占日常输入 95% 以上的**本地打字全过程**。

本设计旨在构建一套**通用的、非穷举式的自进化学习闭环**，解决以下典型及所有同类长尾场景：

1. **个人选词习惯动态调权**：例如输入 `da` 时默认首候选为「大」，但用户实际高频选择「打」——输入法应自动提升「打」的权重，使后续输入更贴合个人习惯。
2. **个人上下文语感与联想调权**：根据用户历史打字数据自动学习个人常用搭配（如「主机 → 地址 / 中转 / 热更新」），在下一次输入时结合前文动态调整候选排序，并支持轻量下一步联想。
3. **个人高频手滑错拼自动识别**：例如输入 `zhujidizhi`（主机地址）时常误敲为 `zhujidizhu`——无需人工穷举所有错拼，输入法通过回删重打、物理邻键模型与 AI 纠错信号自动归纳个人手滑规律。
4. **全端自动同步**：在任意一台设备上学会的选词偏好、上下文搭配与错拼纠错，通过统一同步机制自动同步到 macOS / Windows / iOS / Android 所有客户端。
5. **不可妥协的本地隐私红线**：验证码、银行卡号、身份证号、各类密码、API Key / Token、家庭门牌地址等敏感信息，**必须在客户端本地直接拦截打码或丢弃，严禁传输至服务端**。

---

## 2. 整体架构闭环

![TypeFlow 打字全过程自动学习与本地隐私脱敏架构图](assets/typeflow-learning-privacy-flow.svg)

核心设计哲学：
- **事件驱动而非规则穷举**：客户端不写死具体词条规则，只采集 4 类极简结构化行为信号。
- **端侧零阻塞**：采集与脱敏仅在内存队列异步执行（`<0.1 ms`），不干扰打字主线程；本地候选重排耗时 `<1 ms`。
- **隐私前置**：任何数据离机前必经「本地隐私脱敏网关」，命中敏感规则即静默丢弃或打码。
- **服务端纯 Python 3 零依赖**：所有聚合、衰减与产物生成继续保持 `server/` 零第三方依赖。

---

## 3. 本地隐私脱敏红线（Local Privacy Redaction Gate）

隐私保护采用**四层纵深防御**，核心规则在所有客户端以同一规范实现，**离机前强制执行**。

### 3.1 防线一：敏感输入场景硬熔断（零采集）

当检测到以下任一条件时，学习采集器直接熔断，不记录、不缓存、不上报：

| 平台 | 密码框 / 安全输入检测 | 默认屏蔽 App（支持用户自定义增减） |
| --- | --- | --- |
| macOS | `IsSecureEventInputEnabled() == true` | 钥匙串访问、1Password、Bitwarden、KeePassXC、系统设置安全页、银行/支付客户端 |
| Windows | 焦点控件 `ES_PASSWORD` 或 UIA `IsPassword == true` | 密码管理器、网银控件、UAC / 凭据对话框 |
| iOS | `textDocumentProxy.isSecureTextEntry == true` | 自动关闭全部学习采集 |

### 3.2 防线二：本地实时规则与启发式拦截器

所有学习事件进入本地上报队列前，必须逐字段通过 `LocalPrivacyRedactor` 检查。**对学习事件，命中任一规则直接整条静默丢弃（不传废数据、不污染词库）；对按需 AI 转换日志，命中字段替换为 `[REDACTED_<TYPE>]`。**

| 敏感类别 | 本地识别规则（正则 + 上下文启发式） | 处理策略 |
| --- | --- | --- |
| **验证码 / OTP** | 4–8 位纯数字；或前文 12 字内含 `验证码 / 校验码 / 动态码 / 口令 / OTP / code` 后的 4–8 位数字字母串 | 本地丢弃，不学习、不上传 |
| **银行卡号** | 16–19 位连续数字（含空格或 `-` 分隔）且通过 Luhn 校验或匹配常见卡 Bin 前缀 | 本地丢弃 / `[REDACTED_CARD]` |
| **身份证号** | 18 位中国居民身份证正则（含校验位与出生年份合法性检查） | 本地丢弃 / `[REDACTED_ID]` |
| **手机号 / 邮箱** | 11 位大陆手机号（`1[3-9]\d{9}`）、常见国际号码格式、标准 Email 正则 | 本地丢弃 / `[REDACTED_CONTACT]` |
| **API Key / Token / 密钥** | 已知前缀（`sk-`、`AQ.`、`ghp_`、`gho_`、`AIza`、`AKIA`、`tf_`、`xoxb-`、`Bearer `）、PEM/SSH 私钥头、JWT（`eyJ...`） | 本地丢弃 / `[REDACTED_KEY]` |
| **密码 / 高熵随机串** | 长度 ≥ 12 且包含至少 3 类字符（大写/小写/数字/特殊符号）且香农熵 ≥ 3.6 的非自然语言串；或前文紧邻 `密码 / password / pwd / secret / token` 的输入 | 本地丢弃 / `[REDACTED_SECRET]` |
| **家庭地址 / 门牌号** | 同时命中中文地理层级词（`省/市/区/县/镇/乡`）或道路小区词（`路/街/巷/弄/小区/花园/公寓/大厦/广场/村`）与具体门牌号（`\d+号|\d+栋|\d+幢|\d+单元|\d+室|\d+楼`） | 本地丢弃 / `[REDACTED_ADDR]` |
| **用户自定义敏感词** | 设置页可配置「永不学习/永不上传词表」（如家人姓名、公司内部代号） | 本地丢弃 |

### 3.3 防线三：最小化上报原则

- 学习协议**不传输整段输入原文**，仅传输脱敏后的短词信号（单次编码、2–8 字词条、单个前文词）。
- 对于上下文词对 `(prev_word, word)`：只要 `prev_word` 或 `word` **任一侧**命中敏感规则，整条词对与上下文链立刻重置清空。

### 3.4 防线四：服务端二次兜底

- VPS 服务端在写入 `learning_events`、`user_memory.json`、`lexicon_sync.json` 与 `transforms.jsonl` 之前，复跑同一套 Python 脱敏规则，防止旧版本客户端漏网导致敏感数据落盘。

---

## 4. 客户端打字行为采集协议（4 类事件）

客户端在本地维护一个环形内存队列（上限 200 条），每 **2–5 分钟**或在队列满 30 条时，通过 `POST /v1/learning/events` 异步批量上报给 VPS（网络不可用时自动保留在本地加密/私有缓存，恢复后补传）。

### 4.1 四类结构化事件定义

#### 1) `commit` — 选词偏好与上下文搭配
捕获用户每次选词上屏（包含第 1 候选正常确认与改选第 2–9 候选）：
```json
{
  "type": "commit",
  "ts": 1765300001,
  "device": "macos-m3",
  "code": "da",
  "text": "打",
  "rank": 2,
  "top1": "大",
  "prev_text": "准备",
  "app_category": "chat"
}
```
- **用途**：
  - 当 `rank > 1`（例如打 `da` 放弃首候选「大」选了「打」），给予更高的个人选词提权信号；
  - 记录 `(prev_text, text)`（如 `准备 -> 打`、`主机 -> 地址`）累计个人上下文 Bigram 权重。

#### 2) `retype` — 回删重打（自动捕获个人高频手滑错拼）
当用户在短时间窗口（如 4 秒）内经历：`输入编码 A → 连续 Backspace 删除尾部或清空 → 改打编码 B → 选中词条 W` 时，客户端自动计算 `A` 与 `B` 的编辑距离（Levenshtein ≤ 2 且长度 ≥ 4），触发一条 `retype` 事件：
```json
{
  "type": "retype",
  "ts": 1765300025,
  "device": "macos-m3",
  "abandoned_code": "zhujidizhu",
  "final_code": "zhujidizhi",
  "final_text": "主机地址"
}
```
- **用途**：无需用户主动教，自动捕捉「`zhujidizhu` 本意是 `zhujidizhi`（主机地址）」以及末尾 `u ↔ i` 物理邻键误触规律。

#### 3) `ai_fix` — 按需 AI 纠错与改选候选
当用户盲打长句走 AI 转换或改选第 2/3 AI 候选时上报：
```json
{
  "type": "ai_fix",
  "ts": 1765300080,
  "device": "macos-m3",
  "raw_code": "zhujidizhu",
  "rejected": "主机低柱",
  "accepted": "主机地址"
}
```

#### 4) `explicit` — 用户显式管理
用户在设置页或候选菜单手动置顶、新增、删除或屏蔽某词条：
```json
{
  "type": "explicit",
  "ts": 1765300100,
  "device": "macos-m3",
  "op": "pin",
  "code": "hajimi",
  "text": "哈基米"
}
```

### 4.2 批量上报接口

- **Endpoint**：`POST /v1/learning/events`
- **Auth**：`Authorization: Bearer <access_token>`
- **Response**：返回 `{ "ok": true, "accepted": 12, "dropped_sensitive": 0, "bundle_version": 42 }`

---

## 5. VPS 后台自动学习引擎（`server/learning_engine.py`）

纯 Python 3 标准库实现，异步接收事件流并持续维护个人学习状态，输出跨端同步资产。

### 5.1 个人选词调权模型（解决 `da → 打`）

对每个 `(code, text)` 维护统计项 `{count, non_top1_count, last_ts, score}`：
- **时间衰减评分**：采用半衰期为 30 天的指数衰减，确保近期习惯优先、过时习惯自然淡出：
  $$\text{score}_{\text{new}} = \text{score}_{\text{old}} \cdot 0.5^{\Delta t / 30\text{d}} + w$$
  其中选第 1 候选权重 $w = 0.5$，主动翻选非首候选（`rank > 1`）权重 $w = 1.5$。
- **防单次误触**：只有当 `non_top1_count >= 2` 或 `score >= 2.5` 时，才写入 `typeflow_user.dict.yaml` 提权，避免偶发按错一次就把冷门字顶上首位。

### 5.2 个人上下文 Bigram 与联想模型（解决上下文权重调整）

对每个 `(prev_text, next_text)` 维护二元转移统计 `{count, last_ts, score}`：
- 仅保留 `prev_text` 与 `next_text` 均为 1–6 字有效词且 `count >= 2` 的高频个人搭配；
- 每个 `prev_text` 最多保留 Top 8 个最高分 `next_text`，总表上限控制为 **5,000 条**（导出 JSON 压缩后 < 150 KB），保证所有端毫秒级加载与查找。

### 5.3 个人错拼模式自学习（解决 `zhujidizhu → 主机地址` 及同类未知错拼）

采用**「具体错拼直出 + 抽象手滑规律归纳」双层机制**：

1. **物理邻键校验（QWERTY 键位距离矩阵）**
   - 内置 26 键坐标表：相邻键（如 `i↔u`、`n↔m`、`g↔h`、`e↔r`）距离为 1；相邻字母倒置（如 `ng↔gn`、`in↔ni`）距离为 1。
   - 凡 `abandoned_code` 与 `final_code` 满足「单字符邻键替换 / 单次相邻倒置 / 单字符漏键或连击重键」的 `retype` 事件，判定为**高置信度手滑错拼**。
2. **第一层：高频具体错拼直出**
   - 同一 `(abandoned_code, final_text)` 命中 ≥ 2 次（或经 `ai_fix` 确认 ≥ 1 次且符合邻键规律）→ 直接写入 `typeflow_user.dict.yaml`（如 `主机地址\tzhujidizhu\t50`），下次再手滑立刻出正确候选。
3. **第二层：个人抽象手滑规律归纳**
   - 统计所有 `retype` 事件中的局部音节/字母替换模式（例如用户在不同词中累计 ≥ 5 次出现韵尾 `zhi → zhu` 或 `ing → ign` 且误伤率低）；
   - 自动生成受控的 `speller/algebra` 补丁规则写入 `typeflow_typo.custom.yaml`（严格限制最多 12 条高置信度规则，防止候选爆炸）。

### 5.4 防学歪与用户掌控权

- **白名单/黑名单机制**：任何自动学到的词条、上下文搭配、错拼规则均带 `source` 标签（`user` / `commit_learned` / `retype_learned` / `ai_learned`）。
- **一键删除与屏蔽（Tombstone）**：用户在设置页删除某条自动学习结果后，服务端记录 `blocked` 状态并生成 tombstone，既同步删除其他客户端，也防止后续再次自动学回来。
- **容量与性能护栏**：个人词典上限 10,000 条、上下文表上限 5,000 条、动态错拼规则上限 12 条，超出时按最低衰减分 LRU 淘汰。

---

## 6. 三份跨端同步资产与同步协议

### 6.1 统一同步接口

- **Endpoint**：`GET /v1/learning/bundle?since=<version>`
- 当服务端 `version == since` 时返回 `304 Not Modified`（零带宽开销）；
- 有更新时返回：
  ```json
  {
    "version": 42,
    "updated_at": 1765300120,
    "rime_user_dict_yaml": "...(typeflow_user.dict.yaml 内容)...",
    "rime_typo_custom_yaml": "...(typeflow_typo.custom.yaml 内容)...",
    "context_bigrams": {
      "主机": [["地址", 8.4], ["中转", 4.1], ["热更新", 3.2]],
      "准备": [["打", 5.0]]
    },
    "unigram_boost": {
      "da": [["打", 6.2]]
    },
    "deleted_ids": ["lrn_009"]
  }
  ```
- 兼容现有 `/v1/lexicon/sync` 接口（底层共享同一份持久化数据源，不破坏已上线客户端）。

### 6.2 多端并发与冲突解决

- **版本单调递增 + 服务端权威合并**：客户端只上报增量事件与显式操作，由 VPS 统一合并计数、应用时间衰减并递增版本号，天然避免多端覆盖冲突。
- **软删除 Tombstone**：删除操作保留 90 天 tombstone，确保离线数天的设备上线后也能正确同步删除，不会把旧词条推回服务端。

---

## 7. 客户端本地实时重排与热更新

### 7.1 `<1 ms` 本地上下文重排（不依赖网络）

客户端在收到本地 `librime` 返回的当前页候选列表（通常 5–10 个候选）后，在展示候选窗前执行一次纯内存重排：

$$\text{FinalScore}(c) = \text{BaseRankScore}(c) + \alpha \cdot \text{UnigramBoost}(\text{code}, c) + \beta \cdot \text{ContextBigram}(\text{prev\_word}, c)$$

- **性能**：仅对最多 10 个候选查哈希表，耗时 `< 0.1 ms`，对打字手感零影响。
- **稳定性约束**：仅在 `UnigramBoost` 或 `ContextBigram` 达到显著阈值时调整顺序，避免候选词在打字过程中无规律跳动。

### 7.2 空闲期无感热部署

- 客户端拉取到新版本 `bundle` 后：
  - `context_bigrams` 与 `unigram_boost` **立即在内存中热切换生效**（0 ms 停顿）；
  - `typeflow_user.dict.yaml` 与 `typeflow_typo.custom.yaml` 写入本地 Rime 用户目录后，**等待用户停止打字超过 3 秒（空闲期）**再异步触发 `RimeEngine.redeploy()`，彻底避免打字中途卡顿。

---

## 8. 分阶段落地计划

### Phase 1（P0）：本地脱敏网关 + 服务端 `learning_engine.py`
1. 编写跨端统一的脱敏规则测试用例集（覆盖验证码、银行卡、身份证、手机号、API Key、高熵密码、中文门牌地址及正常文本无误伤）。
2. 在 `server/` 实现 `privacy_redactor.py` 与 `learning_engine.py`，提供 `POST /v1/learning/events` 与 `GET /v1/learning/bundle`，补齐 `server/test_server.py` 单元测试，并将新模块同步加入 `auto_update_server.sh` 的 `DEPLOY_FILES`。

### Phase 2（P0）：macOS 端闭环先行
1. 在 `Sources/TypeFlow/` 新增 `LocalPrivacyRedactor.swift`（含 `IsSecureEventInputEnabled()` 熔断、敏感 App 黑名单与全套正则/熵值拦截）。
2. 在 `TypeFlowInputController.swift` 接入 `commit`（含 `rank` 与 `prev_text`）与 `retype`（4 秒内 Backspace 改码窗口）事件采集。
3. 新增 `LocalCandidateReranker.swift`（`<1 ms` 内存重排）与 `HostSyncClient.swift` 升级为拉取 `/v1/learning/bundle` + 空闲期热部署。
4. 在设置窗口「本地引擎与同步」页增加「已学习的选词/错拼/上下文」查看与一键删除管理，以及「敏感 App 屏蔽列表」配置。

### Phase 3（P1）：Windows 与 iOS 端对齐
1. Windows 端接入本地 `librime` + 同套 C# `LocalPrivacyRedactor` + 事件上报与 `bundle` 同步重排。
2. iOS 端接入同套 Swift `LocalPrivacyRedactor` 与 `bundle` 同步，实现四端「一处学会，处处顺手」。
