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

## 安全与提交边界

- 严禁提交包含 API Key 或访问令牌的本地配置文件（如 `server/config.json`）。
- 不要提交本地构建产物与临时文件（如 `windows/bin/`、`windows/obj/`、`windows/dist/`、`ios/dist/`、`.build/`）。

## 使用说明维护

每次提交新功能时，必须在同一提交中同步更新根目录的《使用说明.md》，说明适用平台、入口、操作步骤、配置、验证方法及已知限制。提交前逐项对照实际界面和代码；发布时核对版本号、安装包和升级路径。

## 正式版本发布

收到明确的「发布 vX.Y.Z」指令时，默认使用[标签自动发布流程](使用说明.md#tag-release)。仅修改说明、测试或准备版本时不要推送正式标签。

1. 先将待发布变更通过 PR 合入 `main`，执行 `git fetch origin`，核对 `origin/main` 的提交、版本号、升级路径及测试结果。检查远端是否已有同名标签、草稿或 Release。版本已在队列中时跟进现有任务，不覆盖、移动或重复创建。
2. 确认指定 Windows 构建机已安装 `TypeFlowReleaseTags`。在已核对的 `origin/main` 提交上创建附注标签，使用 `git push origin refs/tags/vX.Y.Z` 只推送目标版本。将占位符换为指定版本。此操作会授权自动构建与正式发布，无需手工创建 Release 或运行 GitHub Actions。
3. Windows 定时任务构建 EXE 和 TSF，并默认调用 GCP Cloud Build 测试 Rime 与服务端。通过后创建私有 Release 草稿。Mac 使用同一提交补齐 macOS 与 iOS 包，校验通过后自动发布。Mac 离线时保留草稿，汇报「等待 Mac 补编译」，不要把草稿当作发布成功。
4. 核对正式 Release 的版本、提交、8 个附件、`update-manifest.json` 与 `SHA256SUMS.txt`。需要保留草稿或使用 VPS 验证时，改用说明中的手动命令，**不要先推标签**。不得把云凭据、本地配置或构建产物加入提交。

## 常用验证命令

- 主机中转服务单元测试：`python3 -m unittest discover -s server -p "test_*.py" -v`
- Windows 端构建：`dotnet build windows/TypeFlow.csproj -c Release`
- 发布流程离线测试：`python -m unittest discover -s ci -p "test_*.py" -v`
