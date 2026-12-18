import SwiftUI
import UIKit

struct ContentView: View {
    @ObservedObject private var store = ConfigStore.shared

    var body: some View {
        TabView {
            HostSettingsView(store: store)
                .tabItem {
                    Label("主机与模型", systemImage: "server.rack")
                }

            BehaviorSettingsView(store: store)
                .tabItem {
                    Label("键盘与行为", systemImage: "keyboard")
                }

            LearningSettingsView(store: store)
                .tabItem {
                    Label("词库与学习", systemImage: "brain.head.profile")
                }

            TermsSettingsView(store: store)
                .tabItem {
                    Label("保护词表", systemImage: "shield.lefthalf.filled")
                }

            PlaygroundView(store: store)
                .tabItem {
                    Label("测试与诊断", systemImage: "bolt.horizontal.circle")
                }
        }
    }
}

private struct HostSettingsView: View {
    @ObservedObject var store: ConfigStore
    @ObservedObject private var clipboardSync = ClipboardSyncManager.shared
    @State private var syncStatus = ""
    @State private var isSyncing = false
    @State private var copiedTip = false
    @State private var clipboardToast = ""
    @State private var clipboardBusy = false

    @State private var checkingUpdate = false
    @State private var updateResult: TypeFlowUpdateCheckResult?
    @State private var updateMessage = ""
    @State private var copiedAltStoreTip = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("主机地址（默认 https://，如 ime.example.com）", text: $store.config.hostURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))

                    SecureField("访问令牌（主机未设置可留空）", text: $store.config.accessToken)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Toggle("主机转换时保留口语表达", isOn: $store.config.preserveColloquial)

                    Button {
                        syncProfiles()
                    } label: {
                        HStack {
                            Text(isSyncing ? "正在拉取主机模型…" : "保存并拉取主机模型列表")
                            Spacer()
                            if isSyncing { ProgressView() }
                        }
                    }
                    .disabled(isSyncing)

                    if !syncStatus.isEmpty {
                        Text(syncStatus)
                            .font(.footnote)
                            .foregroundStyle(syncStatus.hasPrefix("已连接") ? .green : .orange)
                    }
                } header: {
                    Text("TypeFlow 统一主机服务")
                } footer: {
                    Text("所有模型调用均由主机处理，iOS 端不存储任何模型 API Key。裸域名默认走 HTTPS 且禁止自动重定向泄露令牌。")
                }

                Section("可用模型（\(store.config.cachedProfiles.count)）") {
                    modelSelectionRow(id: "", name: "跟随主机默认", subtitle: "使用主机当前默认模型")

                    if store.config.cachedProfiles.isEmpty {
                        Text("尚未同步，请先点击上方拉取列表")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(store.config.cachedProfiles) { profile in
                            modelSelectionRow(
                                id: profile.id,
                                name: profile.name,
                                subtitle: "\(profile.provider) · \(profile.model)"
                            )
                        }
                    }
                }

                Section {
                    Toggle("跨端剪贴板同步", isOn: $store.config.enableClipboardSync)

                    HStack(spacing: 10) {
                        Button {
                            pushLocalClipboard()
                        } label: {
                            Label("推送本机剪贴板", systemImage: "square.and.arrow.up")
                                .font(.footnote.weight(.medium))
                        }
                        .buttonStyle(.borderless)
                        .disabled(clipboardBusy || clipboardSync.isSyncing)

                        Spacer()

                        Button {
                            refreshClipboard()
                        } label: {
                            Label("刷新", systemImage: "arrow.clockwise")
                                .font(.footnote.weight(.medium))
                        }
                        .buttonStyle(.borderless)
                        .disabled(clipboardBusy || clipboardSync.isSyncing)

                        Button(role: .destructive) {
                            clearCloudClipboard()
                        } label: {
                            Label("清空云端", systemImage: "trash")
                                .font(.footnote.weight(.medium))
                        }
                        .buttonStyle(.borderless)
                        .disabled(clipboardBusy || clipboardSync.isSyncing)
                    }

                    HStack {
                        Text(clipboardSync.lastStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if clipboardBusy || clipboardSync.isSyncing {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }

                    if clipboardSync.items.isEmpty {
                        Text("暂无跨端剪贴板内容，可推送本机剪贴板或点「刷新」拉取。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(clipboardSync.items) { item in
                            HStack(alignment: .top, spacing: 8) {
                                Button {
                                    UIPasteboard.general.string = item.text
                                    showClipboardToast("已复制到本机剪贴板")
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            Text(item.displayDeviceName)
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.blue.opacity(0.14))
                                                .foregroundStyle(.blue)
                                                .clipShape(Capsule())
                                            if !item.relativeTimeText.isEmpty {
                                                Text(item.relativeTimeText)
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                        }
                                        Text(item.displayPreview)
                                            .font(.subheadline)
                                            .foregroundStyle(.primary)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                Button(role: .destructive) {
                                    deleteClipboardItem(item.id)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.footnote)
                                }
                                .buttonStyle(.borderless)
                                .padding(.top, 2)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    deleteClipboardItem(item.id)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    }
                } header: {
                    Text("跨端剪贴板")
                } footer: {
                    Text("轻点条目可复制到本机剪贴板；采用 AES-256-GCM 端到端加密同步，主机仅存密文，验证码/密码/密钥均可安全跨端粘贴。")
                }

                Section {
                    HStack {
                        Text("当前版本")
                        Spacer()
                        Text("v\(UpdateClient.currentAppVersion)")
                            .font(.footnote.monospaced())
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        checkUpdates()
                    } label: {
                        HStack {
                            Text(checkingUpdate ? "正在检查更新…" : "检查新版本 IPA")
                            Spacer()
                            if checkingUpdate { ProgressView() }
                        }
                    }
                    .disabled(checkingUpdate)

                    if !updateMessage.isEmpty {
                        Text(updateMessage)
                            .font(.footnote)
                            .foregroundStyle(updateResult?.hasUpdate == true ? .blue : .secondary)
                    }

                    if let res = updateResult, res.hasUpdate {
                        if let notes = res.releaseNotes, !notes.isEmpty {
                            Text(notes)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(5)
                        }
                        if let dl = res.downloadURL ?? res.releaseURL, let url = URL(string: dl) {
                            Link("打开下载 / Release 页面", destination: url)
                        }
                        if let alt = res.altstoreSourceURL, !alt.isEmpty {
                            Button {
                                UIPasteboard.general.string = alt
                                copiedAltStoreTip = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                                    copiedAltStoreTip = false
                                }
                            } label: {
                                Label(
                                    copiedAltStoreTip ? "已复制 AltStore / SideStore 源地址" : "复制 AltStore / SideStore 更新源",
                                    systemImage: copiedAltStoreTip ? "checkmark" : "link"
                                )
                            }
                        }
                    }
                } header: {
                    Text("软件更新")
                }

                Section {
                    HStack {
                        Text("配置共享状态")
                        Spacer()
                        Text(store.isUsingAppGroup ? "App Group 实时同步" : "自签独立模式")
                            .font(.footnote)
                            .foregroundStyle(store.isUsingAppGroup ? .green : .orange)
                    }

                    Button {
                        UIPasteboard.general.string = store.exportJSON()
                        copiedTip = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                            copiedTip = false
                        }
                    } label: {
                        Label(
                            copiedTip ? "已复制配置 JSON（切到键盘点「导入」）" : "复制配置 JSON 到剪贴板（自签同步用）",
                            systemImage: copiedTip ? "checkmark" : "doc.on.doc"
                        )
                    }
                } header: {
                    Text("自签安装兼容")
                } footer: {
                    Text("若自签工具剥离了 App Group 权限，点上方复制配置后，在 TypeFlow 键盘顶部点「导入」即可把主机地址与模型列表一键同步给键盘。")
                }
            }
            .navigationTitle("TypeFlow")
            .onAppear {
                clipboardSync.refreshScopeIfNeeded(config: store.config)
                if store.config.enableClipboardSync,
                   !store.config.hostURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let cfg = store.config
                    Task {
                        await clipboardSync.syncNow(config: cfg, silent: true, client: "ios-app")
                    }
                }
            }
            .onChange(of: store.config.learningScope) { _ in
                clipboardSync.refreshScopeIfNeeded(config: store.config)
            }
            .overlay(alignment: .bottom) {
                if !clipboardToast.isEmpty {
                    Text(clipboardToast)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.black.opacity(0.78))
                        .clipShape(Capsule())
                        .padding(.bottom, 14)
                        .transition(.opacity)
                }
            }
        }
    }

    private func modelSelectionRow(id: String, name: String, subtitle: String) -> some View {
        Button {
            store.config.selectedProfileID = id
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if store.config.selectedProfileID == id {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.blue)
                }
            }
        }
    }

    private func syncProfiles() {
        guard let normalized = HostEndpoint.base(store.config.hostURL) else {
            syncStatus = "失败：\(HostClientError.invalidHostURL.localizedDescription)"
            return
        }
        store.config.hostURL = normalized.absoluteString
        isSyncing = true
        syncStatus = ""
        let url = store.config.hostURL
        let token = store.config.accessToken

        Task {
            do {
                let resp = try await HostClient.shared.fetchProfiles(hostURL: url, accessToken: token)
                await MainActor.run {
                    store.config.cachedProfiles = resp.profiles
                    if !store.config.selectedProfileID.isEmpty,
                       !resp.profiles.contains(where: { $0.id == store.config.selectedProfileID }) {
                        store.config.selectedProfileID = ""
                    }
                    syncStatus = "已连接，同步到 \(resp.profiles.count) 个预留模型接口"
                    isSyncing = false
                }
            } catch {
                await MainActor.run {
                    syncStatus = "失败：\(error.localizedDescription)"
                    isSyncing = false
                }
            }
        }
    }

    private func checkUpdates() {
        checkingUpdate = true
        updateMessage = ""
        let url = store.config.hostURL
        let token = store.config.accessToken

        Task {
            do {
                let res = try await UpdateClient.shared.checkForUpdates(hostURL: url, accessToken: token, force: true)
                await MainActor.run {
                    updateResult = res
                    if !res.enabled {
                        updateMessage = "主机未启用更新检查服务。"
                    } else if res.hasUpdate {
                        updateMessage = "发现新版本 v\(res.latestVersion)（当前 v\(res.currentVersion)）"
                    } else {
                        updateMessage = "已是最新版本（v\(res.currentVersion)）。"
                    }
                    checkingUpdate = false
                }
            } catch {
                await MainActor.run {
                    updateMessage = "检查更新失败：\(error.localizedDescription)"
                    checkingUpdate = false
                }
            }
        }
    }

    private func showClipboardToast(_ message: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            clipboardToast = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            if clipboardToast == message {
                withAnimation(.easeInOut(duration: 0.2)) {
                    clipboardToast = ""
                }
            }
        }
    }

    private func pushLocalClipboard() {
        guard let raw = UIPasteboard.general.string,
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            showClipboardToast("本机剪贴板为空")
            return
        }
        clipboardBusy = true
        let cfg = store.config
        Task {
            let res = await clipboardSync.pushText(raw, config: cfg, client: "ios-app")
            await MainActor.run {
                clipboardBusy = false
                showClipboardToast(res.message)
            }
        }
    }

    private func refreshClipboard() {
        clipboardBusy = true
        let cfg = store.config
        Task {
            await clipboardSync.syncNow(config: cfg, force: true, silent: false, client: "ios-app")
            await MainActor.run {
                clipboardBusy = false
            }
        }
    }

    private func deleteClipboardItem(_ id: String) {
        let cfg = store.config
        Task {
            await clipboardSync.deleteItem(id: id, config: cfg, client: "ios-app")
        }
    }

    private func clearCloudClipboard() {
        clipboardBusy = true
        let cfg = store.config
        Task {
            await clipboardSync.clearAll(config: cfg, client: "ios-app")
            await MainActor.run {
                clipboardBusy = false
                showClipboardToast("已清空云端剪贴板")
            }
        }
    }
}

private struct BehaviorSettingsView: View {
    @ObservedObject var store: ConfigStore

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("启用本地离线中文拼音引擎", isOn: $store.config.enableLocalPinyin)
                    Toggle("候选栏 Emoji 表情联想", isOn: $store.config.enableEmojiSuggestions)

                    Picker("默认键盘布局", selection: $store.config.keyboardLayout) {
                        ForEach(KeyboardLayoutMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }

                    Picker("拼音方案", selection: $store.config.pinyinScheme) {
                        ForEach(PinyinScheme.allCases) { scheme in
                            Text(scheme.title).tag(scheme)
                        }
                    }

                    if store.config.pinyinScheme == .quanpin {
                        Toggle("模糊音与盲打纠错（如 tin→ting）", isOn: $store.config.enableFuzzyPinyin)
                        if store.config.enableFuzzyPinyin {
                            Toggle("平翘舌 z/c/s ↔ zh/ch/sh", isOn: $store.config.fuzzyZhChSh)
                            Toggle("前后鼻音 in/en/an/on ↔ ing/eng/ang/ong", isOn: $store.config.fuzzyNasal)
                            Toggle("边鼻音 l ↔ n", isOn: $store.config.fuzzyLN)
                            Toggle("唇齿音 f ↔ h", isOn: $store.config.fuzzyFH)
                            Toggle("边卷舌 r ↔ l", isOn: $store.config.fuzzyRL)
                            Toggle("韵母 ian↔iang / uan↔uang", isOn: $store.config.fuzzyIangUang)
                        }
                    }

                    Toggle("程序员半角标点", isOn: $store.config.enableProgrammerPunctuation)
                    Toggle("智能动态热区（26 键防误触）", isOn: $store.config.enableAdaptiveHitTarget)
                    NavigationLink {
                        AdaptiveTouchSettingsView(store: store)
                    } label: {
                        Label("动态热区与触控自适应校准", systemImage: "hand.tap")
                    }
                    Toggle("按键音效（原生键盘声）", isOn: $store.config.enableKeyClicks)
                    Toggle("按键触感反馈 (Haptics)", isOn: $store.config.enableHaptics)
                } header: {
                    Text("本地离线输入与键盘")
                } footer: {
                    Text("开启本地拼音后，断网也能毫秒级打出中文并融合个人词库；键盘顶部可随时切换 26 键 / 九宫格，或点「AI 整句」交由大模型长句纠偏。")
                }

                Section {
                    Toggle("默认开启 600ms 主机长拼音预计算", isOn: $store.config.enablePausePreview)
                    Toggle("输入停顿自动触发 AI 拼音转换", isOn: $store.config.enableAutoPauseTrigger)
                    if store.config.enableAutoPauseTrigger {
                        VStack(alignment: .leading) {
                            Text("停顿延迟：\(Int(store.config.autoPauseDelayMs)) ms")
                                .font(.footnote)
                            Slider(value: $store.config.autoPauseDelayMs, in: 250...1500, step: 50)
                        }
                    }
                } header: {
                    Text("自动触发与预计算")
                }

                Section("输出与标点规则") {
                    Toggle("禁止句尾自动加句号（。 / .）", isOn: $store.config.suppressTrailingPeriod)
                    Toggle("英文选词后自动加空格", isOn: $store.config.englishAutoSpace)
                    Toggle("英文句首自动大写", isOn: $store.config.englishAutoCapitalize)
                    Toggle("AI 输出时中英文与数字间自动加空格", isOn: $store.config.addCJKSpacing)
                    Toggle("成对中文标点自动闭合（光标居中）", isOn: $store.config.enableAutoPairPunctuation)
                    Toggle("存在歧义时显示多候选切换条", isOn: $store.config.enableMultiCandidates)
                }

                Section("手势与快捷操作") {
                    LabeledContent("长按空格左右滑", value: "精准移动光标")
                    LabeledContent("长按退格键", value: "连续快速删除")
                    LabeledContent("左滑退格键", value: "清空拼音 / 删整词")
                    LabeledContent("双击 Shift", value: "大写锁定")
                    LabeledContent("组字时按空格 / 回车", value: "选首词 / 上屏英文")
                }
                .font(.footnote)

                Section("启用键盘步骤") {
                    Text("1. 打开系统「设置」→「通用」→「键盘」→「键盘」→「添加新键盘…」→ 选择 TypeFlow")
                    Text("2. 点进「TypeFlow」开启「允许完全访问」（AI 转换与跨端词库同步必需；离线拼音无需完全访问）")
                    Text("3. 打字时切到 TypeFlow，可离线直接打中文，或点「AI 转 / 润 / 译」调用主机大模型")
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            .navigationTitle("键盘与行为")
        }
    }
}

private struct TermsSettingsView: View {
    @ObservedObject var store: ConfigStore
    @State private var rawText = ""

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                Text("以下词汇在拼音转换时将优先原样保留（逗号或换行分隔）：")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                TextEditor(text: $rawText)
                    .font(.system(size: 14, design: .monospaced))
                    .padding(8)
                    .background(Color(.secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .onAppear {
                        rawText = store.config.protectedTerms.joined(separator: ", ")
                    }
                    .onChange(of: rawText) { newValue in
                        store.config.protectedTerms = TypeFlowConfig.parseList(newValue)
                    }

                HStack {
                    Text("共 \(store.config.protectedTerms.count) 个词汇")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("恢复默认") {
                        let def = TypeFlowConfig.defaultProtectedTerms
                        store.config.protectedTerms = def
                        rawText = def.joined(separator: ", ")
                    }
                }
            }
            .padding()
            .navigationTitle("保护词表")
        }
    }
}

private struct PlaygroundView: View {
    @ObservedObject var store: ConfigStore
    @State private var localProbe = "jintian tianqi zhenhao"
    @State private var localResult: PinyinQueryResult?

    @State private var sample = "jintian zai iOS shang ceshi TypeFlow, zou zhuji zhongzhuan zhen kuai"
    @State private var action: TransformAction = .convert
    @State private var candidates: [String] = []
    @State private var metrics = ""
    @State private var errorMsg = ""
    @State private var isRunning = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NavigationLink {
                        LatencyDiagnosticsView(store: store)
                    } label: {
                        Label("一键延迟诊断（直连 / 系统默认双路径）", systemImage: "waveform.path.ecg")
                    }
                } header: {
                    Text("连接诊断")
                }

                Section {
                    TextField("输入拼音验证本地离线词库", text: $localProbe)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))
                        .onChange(of: localProbe) { val in
                            refreshLocalProbe(val)
                        }
                        .onAppear {
                            refreshLocalProbe(localProbe)
                        }

                    if let res = localResult, !res.candidates.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("切分：\(res.segmentedDisplay)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.blue)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(Array(res.candidates.prefix(10).enumerated()), id: \.offset) { idx, item in
                                        Text("\(idx + 1). \(item.text)")
                                            .font(.subheadline)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 4)
                                            .background(idx == 0 ? Color.blue.opacity(0.15) : Color(.secondarySystemBackground))
                                            .clipShape(RoundedRectangle(cornerRadius: 6))
                                    }
                                }
                            }
                        }
                    }
                } header: {
                    Text("离线拼音引擎即时验证")
                } footer: {
                    Text("无需联网，直接验证内置雾凇精简词库与跨端个人词库重排效果。")
                }

                Section("主机 AI 转换测试") {
                    Picker("模式", selection: $action) {
                        ForEach(TransformAction.allCases) { act in
                            Text(act.title).tag(act)
                        }
                    }
                    .pickerStyle(.segmented)

                    TextEditor(text: $sample)
                        .font(.system(size: 14, design: .monospaced))
                        .frame(minHeight: 80)

                    Button {
                        runTest()
                    } label: {
                        HStack {
                            Text(isRunning ? "转换中…" : "运行主机测试")
                            Spacer()
                            if isRunning { ProgressView() }
                        }
                    }
                    .disabled(isRunning || sample.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if !metrics.isEmpty {
                    Section("延迟指标") {
                        Text(metrics)
                            .font(.system(.footnote, design: .monospaced))
                    }
                }

                if !errorMsg.isEmpty {
                    Section("错误") {
                        Text(errorMsg).foregroundStyle(.red)
                    }
                }

                if !candidates.isEmpty {
                    Section("输出结果") {
                        ForEach(Array(candidates.enumerated()), id: \.offset) { idx, text in
                            HStack(alignment: .top) {
                                Text("\(idx + 1).")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                Text(text)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
            }
            .navigationTitle("测试与诊断")
        }
    }

    private func refreshLocalProbe(_ input: String) {
        let compact = input.lowercased().filter { ($0 >= "a" && $0 <= "z") || $0 == "'" }
        guard !compact.isEmpty else {
            localResult = nil
            return
        }
        localResult = LocalPinyinEngine.shared.query(
            rawInput: compact,
            scheme: store.config.pinyinScheme,
            fuzzyOptions: store.config.fuzzyPinyinOptions
        )
    }

    private func runTest() {
        isRunning = true
        candidates = []
        errorMsg = ""
        metrics = ""

        let cfg = store.config
        let txt = sample
        let act = action

        Task {
            do {
                let res = try await HostClient.shared.streamTransform(
                    input: txt,
                    action: act,
                    config: cfg,
                    client: "ios-app"
                ) { partials in
                    Task { @MainActor in
                        candidates = partials
                    }
                }
                await MainActor.run {
                    candidates = res.candidates
                    metrics = "模型：\(res.profileID.isEmpty ? "主机默认" : res.profileID) · 首字 \(res.ttftMs)ms · 总耗时 \(res.totalMs)ms"
                    isRunning = false
                }
            } catch {
                await MainActor.run {
                    errorMsg = error.localizedDescription
                    isRunning = false
                }
            }
        }
    }
}
