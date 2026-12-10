# TypeFlow 四端统一 Rime 本地内核配置包

本目录存放 TypeFlow 在 **Windows / macOS / iOS / Android** 四端共用的 `librime` 配置方案，用于实现 **< 10ms 离线日常打字 + 原生中英混输 + 常见错拼容错 + 跨设备个人词库同步**。

## 文件说明

- `default.custom.yaml`：全局方案列表（默认启用 `typeflow_pinyin`）、每页 5 个候选、Shift 键行为配置。
- `typeflow_pinyin.schema.yaml`：统一全拼核心方案：
  - **主词库**：挂载雾凇拼音（`rime_ice`）
  - **整句模型**：挂载本地 n-gram 模型（`wanxiang-lts-zh-hans.gram`）
  - **中英混输**：挂载 `melt_eng`，无需频繁切换中英文输入法即可直接打出常见英文词与技术术语
  - **盲打容错**：内置简拼、常见邻键/倒置拼写（如 `gn/ng`、`oa/ao`、`ign/ing`）及轻度模糊音容错
  - **一级简码**：输入单个小写字母时，优先显示 `typeflow_shortcodes` 中的对应单字，例如 `d → 的`。
  - **数字标点**：半角模式下，`.`、`:`、`,` 在数字后可作为分隔符，例如 `3.14`、`12:30`、`1,000`。连按两次同一分隔符可输入中文标点。该配置由 librime 1.13 及以上版本支持。
  - **个人同步词库**：以较高初始权重（`initial_quality: 2.0`）挂载 `typeflow_user`
- `typeflow_pinyin.custom.yaml`：用户个性化覆写模板。
- `typeflow_user.dict.yaml`：跨设备个人词库模板；各端同步时会用主机 `GET /v1/lexicon/sync?format=rime` 的最新导出覆盖此文件。
- `typeflow_shortcodes.dict.yaml`：26 键一级简码。当前全拼方案没有将 `i`、`u`、`v` 用作反查、混输或符号前缀，分别分配为「以」「有」「为」。
- `typeflow_shortcodes.schema.yaml`：随全拼部署编译简码词典的依赖方案。

在项目根目录运行 `python3 scripts/test_rime_config.py -v` 可检查配置及一级简码词典（需要 PyYAML）。

## 依赖的外部静态资源（各端打包或首次初始化时下载）

为保持 Git 仓库轻量，以下大型开源词库与语言模型不直接提交到本仓库，而是由各端构建脚本/初始化流程拉取至 Rime `shared_data_dir`：

1. **雾凇拼音 (`rime-ice`)**：词库文件（`rime_ice.dict.yaml` 及其 `cn_dicts/`、`en_dicts/melt_eng.*`）
2. **万象本地 n-gram 模型**：`wanxiang-lts-zh-hans.gram`

## 跨端个人词库同步闭环

1. **客户端上行（Push）**：用户在新设备新增词条或高频上屏个人词汇后，调用 `POST /v1/lexicon/sync` 上报变更。
2. **主机端后台自学习**：当用户在按需 AI 纠错/润色中多次采纳同一 2–8 字个人专有名词或中英混排词条时，主机自动写入同步词库（`source = "ai_learned"`），用户可在设置页随时查看或删除。
3. **客户端下行（Pull）**：
   - 增量 JSON 同步：`GET /v1/lexicon/sync?since=<version>`
   - 直接导出 Rime 词典：`GET /v1/lexicon/sync?format=rime`（写入 `typeflow_user.dict.yaml` 并重新编译/加载）
