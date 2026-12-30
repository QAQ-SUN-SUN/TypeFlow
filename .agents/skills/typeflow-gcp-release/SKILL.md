---
name: typeflow-gcp-release
description: 处理 TypeFlow 的 GCP Cloud Build Linux 测试、Windows 标签构建、Mac 离线补编译、VPS 备用验证与 GitHub Release 验收。用于检查构建状态、排查发布失败、准备草稿或按明确指令发布 vX.Y.Z。
---

# TypeFlow 构建与发布

从仓库根目录执行命令。先核对 [AGENTS.md](../../../AGENTS.md) 和[维护者说明](../../../使用说明.md#tag-release)。GitHub 保存代码、标签、排队草稿和发布附件。两台构建机各自轮询同一源标签。Windows 只负责 Windows 本地打包。Mac 构建 macOS 和 iOS，并独立发起 Server 云端验证和发布。以仓库 `ci/` 中的实现为准。

## 按用户意图选一个入口

| 请求 | 操作 | 外部影响 |
| --- | --- | --- |
| 查进度、诊断、确认能否发布 | 先按下节只读检查 | 不启动构建 |
| 本地验证发布流程 | `python -m unittest discover -s ci -p "test_*.py" -v` | 临时 Git 仓库与模拟发布 |
| 仅打 Windows 包 | `python ci/windows_queue.py vX.Y.Z` | 打包本地 HEAD，不入队 |
| 仅云端验证 | `python ci/cloud_check.py <已核对的提交>` | 上传测试源码并运行可能计费的 Linux 测试 |
| 明确要求创建草稿 | `python ci/windows_queue.py vX.Y.Z --queue` | 使用远端 main，GCP 通过后创建草稿，Mac 补齐后仍为草稿 |
| 明确要求发布指定正式版 | 按下文推送一个附注标签 | 四端独立构建、校验及发布 |

把版本占位符替换为用户明确指定的版本。仅提出准备、测试、排障、修改规范或调用本技能时，不推标签、不补发、不重试付费任务。版本或对外操作意图不清时，先做只读检查。仅在用户选择无标签手动发布时给 `--queue` 追加 `--publish`。若指定 VPS 验证，给手动队列追加 `--vps`，它只认同一 SHA 的 `typeflow/vps-linux` 成功状态。不要将这些入口叠加到已推送的标签上。

## 先确认现场

桌面开发版本以 `Resources/Info.plist` 和 `windows/TypeFlow.csproj` 为准，修改时同步两端更新客户端的备用版本号。运行 `ci/test_offline_build.py` 中的版本一致性测试。手动调用 `scripts/package_macos.sh` 省略参数时读取 Mac 工程版本，正式任务仍明确传入已核对的标签。此默认值调整不涉及后台任务副本。

1. 核对 `git remote get-url origin` 指向 [QAQ-SUN-SUN/TypeFlow](https://github.com/QAQ-SUN-SUN/TypeFlow)，避免在分叉仓库误操作。检查本地标签与工作区。用有草稿读取权限的 GitHub 账号执行下列命令。没有指定版本时先用 `gh release list --repo QAQ-SUN-SUN/TypeFlow` 和 `git ls-remote --tags origin` 确定范围。

   ```sh
   python .agents/skills/typeflow-gcp-release/scripts/check_release.py vX.Y.Z
   ```

2. `not_visible` 仅表示未查到，先确认权限。检查新流程时对每端追加 `--platform windows`、`--platform macos`、`--platform ios` 或 `--platform server`，始终传入原始 `vX.Y.Z`。单端 `platform_draft` 表示正在准备或等待续传。`tag_only` 需查 Windows 任务。`queued` 表示草稿协议与三个 Windows 附件通过核对，查看 `queued_sha`、`auto_publish` 和请求来源。仅无标签手动整包由 Mac 继续处理。`draft` 可能是手动保留或其他草稿，不改正文。`published` 仍需验收。旧版或预发布版不一定符合当前协议。
3. 有同名本地标签、远端标签、草稿或 Release 时先核实其提交和来源。发现重复、标签改指、缺件、摘要不符或权限不足，停止写操作并报告证据。不要强推、覆盖附件、删除记录或改用 GitHub Actions 兜底。

## 正式发布

1. 确认用户要求正式发布该版本。执行 `git fetch origin` 和 `git rev-parse origin/main`，记录完整 SHA。核对待发布 PR 已合入、版本和升级说明匹配、相应测试通过。检查下方 Windows 任务和 GCP 配置，确认 Windows 和 Mac 均已重新安装新版后台副本，并更新中转主机。首次安装按当时的标签建立基线，重装保留历史。某端离线仅影响该机负责的任务。
2. 仓库约定新标签为小写 `v` 加三段数字。按已核对的完整 SHA 创建附注标签，例如 `git tag -a vX.Y.Z <SHA> -m "TypeFlow vX.Y.Z"`。复核 `git rev-parse "vX.Y.Z^{commit}"` 一致后，只执行 `git push origin refs/tags/vX.Y.Z`。若推送响应中断，先查远端实际状态。不要同时创建草稿。
3. 沿同一 SHA 跟进。Windows 本地回归并打包 EXE 和双架构 TSF，使用原始标签并维护 Latest。Mac 单独提交 Server 到 Cloud Build 验证 Rime 与服务端，使用 `server-vX.Y.Z`，不改变 main 部署定时器。Mac 独立执行 Swift 测试和通用包构建、未签名 IPA 构建与校验，分别使用 `macos-vX.Y.Z`、`ios-vX.Y.Z`。派生标签由构建程序创建。逐端报告已发布、失败或等待状态。

## 定位阻塞点

- **Windows** 在指定构建机执行 `Get-ScheduledTaskInfo -TaskName TypeFlowReleaseTags`。查看 `%LOCALAPPDATA%\TypeFlowRelease\build\` 下的 `tag-state.json`、`tag-worker.log`。用 `python "$env:LOCALAPPDATA\TypeFlowRelease\ci\watch_tags.py" --dry-run` 预览。每五分钟检查，首次安装跳过历史标签。任务返回 0 也可能没有待办。首次基线和旧状态不会自动重排。按端查看 `published`、`existing`、`failed`。失败间隔一小时，最多三次。修复后确认任务空闲、草稿可安全续传、标签未变，获准才用 `--retry vX.Y.Z --platform windows` 替代 `--dry-run`。云端提交结果不明时先查 Cloud Build，避免重复计费。旧版标签自动草稿须先核对原提交、三个 Windows 附件与发布意图，仅在获明确发布授权后用 `python ci/windows_queue.py vX.Y.Z --resume-windows` 发布 Windows。
- **GCP** 缺少 Google Cloud CLI 或有效配置时，Server 保留待办，Windows 仍可正常打包发布。核对 Mac 的 `~/Library/Application Support/TypeFlowBuild/build/ci-settings.json`、当前用户的 gcloud 登录和启动环境。迁移时重装两端任务，旧 Windows 任务仍可提交同一云构建，推下个标签前必须停用或更新它。由 [cloud_check.py](../../../ci/cloud_check.py) 仅归档提交中允许的文件，专用账号运行 [cloudbuild.yaml](../../../ci/cloudbuild.yaml)。从 Mac 的 `worker.log` 取构建 ID，执行 `gcloud builds describe <ID> --project=<项目> --region=us-central1` 和 `gcloud builds log <ID> --project=<项目> --region=us-central1`。确认 `linux-tests` 和整体状态，不能仅凭最近一条成功记录推断。上传到私有桶的 `source/`，核对两天清理规则。600 秒超时不能保证免费。不要输出令牌、上传工作区或自动升级计费。
- **Mac** 用 `launchctl print "gui/$(id -u)/local.typeflow.build"` 检查用户任务，查看 `~/Library/Application Support/TypeFlowBuild/worker.log`。同目录的 `apple-tags.json` 逐端记录进度。登录或唤醒后可补处理，失败约一小时后自动重试。仅在获准补发历史基线或重试失败、中断记录且标签未变时执行 `python3 "$HOME/Library/Application Support/TypeFlowBuild/mac_worker.py" --retry macos vX.Y.Z`，iOS 或服务端分别换成 `ios` 或 `server`。迁移时历史服务端版本不自动回补。若 `server-<标签>-<提交>/linux-gate` 表示已提交但结果不明，先查原构建，禁止盲目重试。开发包 `dev-<SHA>` 仅在本机。安装或更新两端后台任务会改变机器配置，按维护者说明和已获授权执行，仓库更新不会自动替换已安装副本。

## 验收并汇报

Mac 包签名前须包含 `Info.plist` 声明的常规图标 `TypeFlowInputTemplate.tiff`、选中图标 `TypeFlowSelected.tiff`、应用图标 `TypeFlow.icns` 和兼容旧路径的 `TypeFlowTemplate.pdf`。核对 `TISIconIsTemplate` 已启用。安装后按使用说明运行 `build/SettingsInput --icons-only`，再目视检查菜单栏和光标旁 Fn 列表的未选中、蓝底选中两种状态。旧版应用需替换，Mac 构建任务从提交读取打包脚本，无需更新已安装的后台任务。

用发布前记录的 SHA 执行 `python .agents/skills/typeflow-gcp-release/scripts/check_release.py vX.Y.Z --platform macos --verify-sha <SHA>`，依次替换为 `windows`、`ios`、`server`。仅 `verified` 表示所选端正式版、远端提交、附件及两份元数据相互一致。Windows 6 件，macOS 与 iOS 各 4 件，Server 3 件。旧整包验收去掉 `--platform macos`，检查 8 件。脚本使用 GitHub 提供的文件摘要，只下载更新清单和校验文件。若要求验证二进制内容，另行下载附件计算 SHA-256，核对 TSF 包内两种架构与更新清单，按目标平台测试安装或升级。

报告版本、提交、已验证的阶段、构建或 Release 链接、未完成项及原因。没有实际运行的测试不得记为通过。
