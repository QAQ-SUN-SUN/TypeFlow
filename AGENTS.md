# TypeFlow 协作与开发规范

本仓库包含跨平台多端代码（`server/`、`windows/`、`ios/`、`Sources/`），会在多台设备（Windows / macOS）上并行开发。所有在此仓库中工作的 AI Agent 与开发者请遵守以下流程。

## Git 分支与 Pull Request 流程

1. **禁止直接向 `main` 提交或推送**
   - 开始任何代码或文档修改前，先拉取最新的远端默认分支（`git fetch origin`），并基于 `origin/main` 创建独立功能/修复分支（如 `feat/win-...`、`feat/macos-...`、`fix/server-...`）。
2. **通过 Pull Request 合并**
   - 改动完成后，在本地运行对应端的构建或测试验证，确认通过后提交并推送分支，创建 Pull Request 合并回 `main`（优先使用 T3 Code 的 `pull_request_create` 等 PR 工具）。
   - 如果需要同步其他设备刚刚合并进 `main` 的改动，使用 `git fetch origin` 与 `git rebase origin/main`（或 `git merge origin/main`）更新当前分支。
3. **减少跨设备冲突**
   - 按端分工修改：`windows/`、`ios/`、`Sources/` 尽量独立于各自 PR。
   - 修改公共协议或服务端（`server/`）时，尽量小步提交并尽快合并到 `main`，方便其他设备拉取同步。

## 代码构建与子代理协作规范

1. **主模型仅负责规划，代码编写交由子代理执行**
   - 在代码构建时，当前主模型只负责需求分析、方案规划、任务拆解与最终验收，具体代码编写统一交由子代理执行。
2. **子代理模型挡位规范**
   - 代码编写子代理统一使用**当前主模型的 `low` 或 `med` 挡位**，由当前主模型根据任务难度自行选择：
     - `low`：适用于逻辑简单、改动范围小、目标明确的代码编写任务。
     - `med`：适用于中等复杂度、涉及多文件协作、重构或需要更多上下文推理的代码编写任务。

## 安全与提交边界

- 严禁提交包含 API Key 或访问令牌的本地配置文件（如 `server/config.json`）。
- 不要提交本地构建产物与临时文件（如 `windows/bin/`、`windows/obj/`、`windows/dist/`、`ios/dist/`、`.build/`）。

## 使用说明维护

每次提交新功能时，必须在同一提交中同步更新根目录的《使用说明.md》，说明适用平台、入口、操作步骤、配置、验证方法及已知限制。提交前逐项对照实际界面和代码；发布时核对版本号、安装包和升级路径。

## 构建与正式发布

处理云端测试、标签发布、草稿、构建排障和验收时，使用仓库技能 [`$typeflow-gcp-release`](.agents/skills/typeflow-gcp-release/SKILL.md)。未自动加载时直接读取该文件。环境安装和维护见[使用说明](使用说明.md#tag-release)。

- **GitHub 托管代码、PR、标签和 Release。**指定 Windows 构建机通过 `TypeFlowReleaseTags` 轮询标签，仅在本地打包 EXE 和 TSF。Mac 轮询相同源标签，并行构建 macOS 和 iOS，另由 Mac 提交 GCP Cloud Build 验证 Rime 与服务端并发布 Server。四端独立校验和发布。GitHub Actions 仅保留手动入口，未经明确要求不消耗其额度，也不恢复推送或 PR 自动触发。
- **查询进度、准备版本和本地测试不触发云端构建或发布。**仅在获准云端测试或发布时用 `ci/cloud_check.py` 提交指定 Git 快照中允许的文件。保留私有桶、最小权限构建账号、超时与过期清理规则。不要上传整个工作区或将赠金视为费用上限。
- 收到明确的 **「发布 vX.Y.Z」** 后，先通过 PR 合入待发布变更，执行 `git fetch origin`，核对 `origin/main` 的完整 SHA、版本、升级路径、测试和构建机状态。检查本地与远端标签、草稿和 Release。仅为新版本在已确认的提交上创建附注标签，执行 `git push origin refs/tags/vX.Y.Z`，只推目标标签。此操作会触发自动构建与正式发布。
- **同名版本已有记录时跟进原任务**，不移动标签、不覆盖附件、不重复排队。仅需草稿或明确选用 VPS 验证时使用无标签手动队列。VPS 仅可用同一 SHA 的 `typeflow/vps-linux` 成功结果替代云端测试，不能替代原生编译。
- **各端使用同一提交，逐端验收。**Windows 使用原标签并维护 Latest，其他端使用 `macos-`、`ios-`、`server-` 前缀。按平台核对标签、附件、清单与 SHA-256，分别报告已上线与待处理项。仅旧手动整包沿用 8 个附件。变更构建流程时同步维护技能、使用说明和离线测试，并注明哪些已安装副本需要更新。

## 常用验证命令

- 主机中转服务单元测试：`python3 -m unittest discover -s server -p "test_*.py" -v`
- Windows 端构建：`dotnet build windows/TypeFlow.csproj -c Release`
- 发布流程离线测试：`python -m unittest discover -s ci -p "test_*.py" -v`
