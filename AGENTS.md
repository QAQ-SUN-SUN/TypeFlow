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

## 常用验证命令

- 主机中转服务单元测试：`python3 -m unittest discover -s server -p "test_*.py" -v`
- Windows 端构建：`dotnet build windows/TypeFlow.csproj -c Release`
