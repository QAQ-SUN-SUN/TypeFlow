# TypeFlow iOS 构建流程

构建产物是 `TypeFlow-iOS-unsigned.ipa`，包含主 App 和自定义键盘扩展，支持 iOS 16.0 及以上。安装到真机前需要自行签名。

| 目标 | 操作 |
| --- | --- |
| 在 Mac 上构建当前源码 | 在仓库根目录执行 `bash ios/scripts/build_unsigned_ipa.sh` |
| 没有 Mac，想构建最新主分支 | 打开 [GitHub Actions](https://github.com/QAQ-SUN-SUN/TypeFlow/actions/workflows/build-and-release.yml)，选择 `main`、`target=ios`，留空 `release_tag` |
| 只想安装现成的包 | 在 [Releases](https://github.com/QAQ-SUN-SUN/TypeFlow/releases) 中选择 `ios-vX.Y.Z`，下载 `TypeFlow-iOS-unsigned.ipa`。历史整包也可能包含 IPA，Latest 仅跟随 Windows |

**版本核对（2026-12-12 UTC）**　[主分支 `b9c98bd`](https://github.com/QAQ-SUN-SUN/TypeFlow/tree/b9c98bdc38ba52fc696e0301991c03ab72fc1bb0) 的 iOS 工程默认版本为 `0.7.0`。[v0.7.0 发布说明](https://github.com/QAQ-SUN-SUN/TypeFlow/releases/tag/v0.7.0) 记录了 Apple 端构建未能启动，最近提供 IPA 的版本是 [v0.6.0](https://github.com/QAQ-SUN-SUN/TypeFlow/releases/tag/v0.6.0)。后续请以实际附件为准。

## 在 Mac 上构建

准备完整 Xcode（含 iOS SDK）、Git、Homebrew、Python 3.9+ 和 zip。先打开一次 Xcode 完成组件安装。首次构建时执行以下命令。已有仓库时可跳过克隆，进入要构建的工作区根目录。

```bash
git clone --branch main https://github.com/QAQ-SUN-SUN/TypeFlow.git
cd TypeFlow
brew install xcodegen
xcodebuild -version
xcrun --sdk iphoneos --show-sdk-version
command -v xcodegen
python3 --version
```

请保留完整仓库。主 App 和键盘都引用 [LocalPrivacyRedactor.swift](../Sources/TypeFlow/LocalPrivacyRedactor.swift)，单独复制 `ios/` 会缺少源码。

**先备份旧包。** [构建脚本](../ios/scripts/build_unsigned_ipa.sh) 会重新生成 Xcode 工程，并清空 `ios/build/` 和 `ios/dist/`。每次构建前记录提交，便于追溯。

```bash
git rev-parse HEAD
git status --short
unset TYPEFLOW_RELEASE_TAG
bash ios/scripts/build_unsigned_ipa.sh
```

脚本按 [project.yml](../ios/project.yml) 生成 `ios/TypeFlow.xcodeproj`，用 `TypeFlowApp` scheme、`Release` 配置和 `iphoneos` SDK 编译，关闭代码签名。看到 `Done! Unsigned IPA ready at:` 后，在 `ios/dist/TypeFlow-iOS-unsigned.ipa` 取包。

默认版本取自 `MARKETING_VERSION`。需要构建指定版本的源码时，先检出对应提交。环境变量 `TYPEFLOW_RELEASE_TAG` 只覆盖包内版本号，格式为小写 `v` 加三段数字。它不会切换源码、创建标签或发布版本。

## 在 GitHub Actions 上只构建 iOS

仓库的 [统一工作流](../.github/workflows/build-and-release.yml) 已支持单独构建 iOS。手动运行会消耗 GitHub Actions 额度，推送代码和创建 PR 均不会触发该工作流。

若要在自己的 TypeFlow 分叉仓库中只保留 iOS 构建入口，可将[独立工作流示例](examples/build-ios.yml) 保存到默认分支的 `.github/workflows/build-ios.yml`。它只有手动触发的 iOS 任务，直接运行 **Build TypeFlow iOS IPA** 即可，无需选择参数。以下步骤适用于本仓库的统一工作流。

1. 使用有仓库写入权限的账号打开 [Build and Release TypeFlow](https://github.com/QAQ-SUN-SUN/TypeFlow/actions/workflows/build-and-release.yml)，点击 **Run workflow**。
2. 选择目标分支（通常为 `main`），把默认的 `host` 改为 **`ios`**，留空 **`release_tag`**，确认运行。
3. 打开本次运行，确认提交 SHA 和任务 **Build iOS Unsigned IPA (Sideload Ready)**。任务使用 `macos-15`，安装 XcodeGen 后运行同一个打包脚本。
4. 成功后从运行摘要的 **Artifacts** 下载 **`TypeFlow-iOS-Unsigned-IPA`**，解压外层 ZIP 即可取得 IPA。其他平台任务显示跳过是正常现象。

`ios` 任务使用工程默认版本，只上传构建产物。`full` 配合非空 `release_tag` 会发布或更新 Release，可能覆盖同名附件。单独取 IPA 请保持 `ios`。可参考 GitHub 的[手动运行说明](https://docs.github.com/zh/actions/how-tos/manage-workflow-runs/manually-run-a-workflow)和[产物下载说明](https://docs.github.com/zh/actions/how-tos/manage-workflow-runs/download-workflow-artifacts)。

## 验收 IPA 和键盘

在仓库根目录检查本地构建结果。若下载的是现成 IPA，在文件所在目录把第一行改为 `ipa=TypeFlow-iOS-unsigned.ipa`。

```bash
ipa=ios/dist/TypeFlow-iOS-unsigned.ipa
unzip -tq "$ipa"
unzip -Z1 "$ipa" | grep -Fx 'Payload/TypeFlow.app/TypeFlowApp'
unzip -Z1 "$ipa" | grep -Fx 'Payload/TypeFlow.app/PlugIns/TypeFlowKeyboard.appex/TypeFlowKeyboard'
shasum -a 256 "$ipa"
```

应看到压缩包通过检查，并输出主程序和键盘两个路径。脚本还会核对两端版本、App Group 标识、键盘扩展点、入口类和完全访问声明。对 Release 下载包，在重签前将摘要与**同一版本**的 `SHA256SUMS.txt` 对照。本地重新编译的包可能有不同摘要。

1. 用支持保留键盘扩展的侧载工具重签并安装，保留 `TypeFlowKeyboard.appex`。若安装后找不到键盘，先检查重签时是否移除了扩展。
2. 在「设置 → 通用 → 键盘 → 键盘 → 添加新键盘」添加 TypeFlow。需要键盘连接主机时，在 TypeFlow 键盘设置里开启「允许完全访问」。
3. 打开主 App，填写主机地址和所需的访问令牌，点「保存并拉取主机模型列表」。在备忘录切到 TypeFlow，输入一段拼音，点「AI 转」，确认能转换并「还原」。
4. 若重签移除了 App Group 权限，在主 App 点「复制配置 JSON 到剪贴板（自签同步用）」，再点键盘顶部「导入」。配置可能包含访问令牌，请勿分享，导入后清除剪贴板内容。

## 维护者排查

| 现象 | 检查方法 |
| --- | --- |
| 找不到 `iphoneos` SDK | 用 `xcode-select -p` 确认开发者目录指向完整 Xcode，在 Xcode 设置中检查命令行工具和 iOS 组件。 |
| 生成工程失败 | 确认 `command -v xcodegen` 可用，检查仓库根目录下的共享 Swift 源码是否齐全。 |
| 同一提交的包版本不同 | 查 `TYPEFLOW_RELEASE_TAG`。单独打包默认读取 iOS 工程版本。Mac 后台开发构建读取 `Resources/Info.plist`（上述提交为 `0.8.1`），独立正式构建使用源标签 `vX.Y.Z`，发布到同一提交的 `ios-vX.Y.Z`。 |
| 找不到 iOS 正式包 | [Mac 构建任务](../ci/mac_worker.py) 直接轮询源标签，独立编译 iOS，无需等待 Windows 草稿或 macOS 完成。检查 Mac 是否在线、`apple-tags.json` 中的 iOS 状态和 `~/Library/Application Support/TypeFlowBuild/worker.log` 中最早的失败步骤。 |

完整发布流程见[维护者说明](../使用说明.md#tag-release)。普通 iOS 打包无需推送标签、创建草稿或安装后台任务。
