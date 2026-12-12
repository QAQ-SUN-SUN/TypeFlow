import AppKit
import SwiftUI

@MainActor
public final class PreferencesWindowController {
    public static let shared = PreferencesWindowController()

    private var window: NSWindow?

    private init() {}

    public func show() {
        ensureStandardEditMenu()
        if NSApp.activationPolicy() == .prohibited {
            NSApp.setActivationPolicy(.accessory)
        }

        if let existing = window {
            existing.collectionBehavior.insert(.moveToActiveSpace)
            existing.orderFrontRegardless()
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let rootView = PreferencesRootView(store: ConfigStore.shared)
        let hosting = NSHostingController(rootView: rootView)

        let win = NSWindow(contentViewController: hosting)
        win.title = "TypeFlow 设置"
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.setContentSize(NSSize(width: 720, height: 520))
        win.minSize = NSSize(width: 640, height: 460)
        win.center()
        win.isReleasedWhenClosed = false
        win.collectionBehavior = [.moveToActiveSpace]

        self.window = win
        win.orderFrontRegardless()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func ensureStandardEditMenu() {
        if NSApp.mainMenu?.item(withTitle: "Edit") != nil {
            return
        }
        let mainMenu = NSApp.mainMenu ?? NSMenu()
        let editMenuItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)
        NSApp.mainMenu = mainMenu
    }
}

private struct PreferencesRootView: View {
    @ObservedObject var store: ConfigStore

    var body: some View {
        TabView {
            LocalSyncTabView(store: store)
                .tabItem {
                    Label("本地引擎与同步", systemImage: "arrow.triangle.2.circlepath.circle")
                }

            HostLatencyDiagnosticsView(store: store)
                .tabItem { Label("延迟诊断", systemImage: "waveform.path.ecg") }

            ModelsTabView(store: store)
                .tabItem {
                    Label("模型与接口", systemImage: "cpu")
                }

            BehaviorTabView(store: store)
                .tabItem {
                    Label("热键与行为", systemImage: "keyboard")
                }

            TermsTabView(store: store)
                .tabItem {
                    Label("保护词表", systemImage: "shield.lefthalf.filled")
                }

            PlaygroundTabView(store: store)
                .tabItem {
                    Label("实时测试台", systemImage: "bolt.horizontal.circle")
                }
            SoftwareUpdatesView()
                .tabItem { Label("软件更新", systemImage: "arrow.down.circle") }
        }
        .padding(14)
        .frame(minWidth: 640, minHeight: 440)
    }
}

private struct SoftwareUpdatesView: View {
    @ObservedObject private var updater = DesktopUpdater.shared
    @AppStorage(DesktopUpdater.preference) private var enabled = false

    var body: some View {
        Form {
            Text("当前版本 v\(UpdateClient.currentAppVersion)")
            Toggle("后台下载更新", isOn: $enabled)
                .onChange(of: enabled) { _ in updater.configure() }
            Text("下载时可继续输入，校验通过后在下次启动输入法进程时安装。")
            Button("立即检查") { Task { await updater.check() } }
                .disabled(!enabled || updater.checking)
            Text(updater.status).textSelection(.enabled)
        }.padding()
    }
}

private struct ModelsTabView: View {
    @ObservedObject var store: ConfigStore
    @State private var editingID: UUID?
    @State private var showAPIKey = false
    @State private var testStatus: String = ""
    @State private var isTesting = false

    private var selectedIndex: Int? {
        let target = editingID ?? store.config.activeProfileID
        return store.config.profiles.firstIndex(where: { $0.id == target })
    }

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                List(selection: Binding(
                    get: { editingID ?? store.config.activeProfileID },
                    set: { editingID = $0 }
                )) {
                    ForEach(store.config.profiles) { profile in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(profile.name)
                                    .font(.system(size: 13, weight: .medium))
                                    .lineLimit(1)
                                Text(profile.model)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if profile.id == store.config.activeProfileID {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .tag(profile.id)
                        .padding(.vertical, 2)
                    }
                }
                .listStyle(.bordered)

                HStack {
                    Button {
                        let newProfile = ModelProfile(
                            name: "自定义模型",
                            provider: .openAICompatible,
                            baseURL: "https://api.openai.com/v1",
                            apiKey: "",
                            model: "gpt-4o-mini",
                            temperature: 0.1
                        )
                        store.config.profiles.append(newProfile)
                        editingID = newProfile.id
                    } label: {
                        Image(systemName: "plus")
                    }

                    Button {
                        guard store.config.profiles.count > 1, let idx = selectedIndex else { return }
                        let removedID = store.config.profiles[idx].id
                        store.config.profiles.remove(at: idx)
                        if store.config.activeProfileID == removedID {
                            store.config.activeProfileID = store.config.profiles[0].id
                        }
                        editingID = store.config.activeProfileID
                    } label: {
                        Image(systemName: "minus")
                    }
                    .disabled(store.config.profiles.count <= 1)

                    Spacer()
                }
            }
            .frame(width: 210)

            if let idx = selectedIndex {
                let profileBinding = $store.config.profiles[idx]
                VStack(alignment: .leading, spacing: 12) {
                    Form {
                        TextField("配置名称", text: profileBinding.name)
                        Picker("接口协议", selection: profileBinding.provider) {
                            ForEach(LLMProviderKind.allCases) { kind in
                                Text(kind.displayName).tag(kind)
                            }
                        }
                        TextField("Base URL", text: profileBinding.baseURL)
                            .font(.system(size: 12, design: .monospaced))
                        TextField("Model ID", text: profileBinding.model)
                            .font(.system(size: 12, design: .monospaced))

                        HStack {
                            if showAPIKey {
                                TextField("API Key", text: profileBinding.apiKey)
                                    .font(.system(size: 12, design: .monospaced))
                            } else {
                                SecureField("API Key", text: profileBinding.apiKey)
                                    .font(.system(size: 12, design: .monospaced))
                            }
                            Button(showAPIKey ? "隐藏" : "显示") {
                                showAPIKey.toggle()
                            }
                            .controlSize(.small)
                        }

                        HStack {
                            Text("Temperature: \(String(format: "%.2f", store.config.profiles[idx].temperature))")
                            Slider(value: profileBinding.temperature, in: 0...1, step: 0.05)
                        }
                    }
                    .formStyle(.grouped)

                    HStack(spacing: 10) {
                        Button("设为当前激活模型") {
                            store.selectProfile(id: store.config.profiles[idx].id)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(store.config.profiles[idx].id == store.config.activeProfileID)

                        Button(isTesting ? "测试中…" : "测试连通性") {
                            runQuickTest(profileID: store.config.profiles[idx].id)
                        }
                        .disabled(isTesting)

                        Spacer()
                    }

                    if !testStatus.isEmpty {
                        Text(testStatus)
                            .font(.system(size: 12))
                            .foregroundStyle(testStatus.hasPrefix("成功") ? .green : .orange)
                            .textSelection(.enabled)
                    }

                    Spacer()
                }
            }
        }
    }

    private func runQuickTest(profileID: UUID) {
        isTesting = true
        testStatus = ""
        var testConfig = store.config
        testConfig.activeProfileID = profileID

        Task {
            do {
                let res = try await LLMClient.shared.streamTransform(
                    input: "nihao, ceshi yixia TypeFlow",
                    action: .convert,
                    config: testConfig
                ) { _ in }
                await MainActor.run {
                    isTesting = false
                    testStatus = "成功 (\(res.totalMs)ms, 首字 \(res.ttftMs)ms)：\(res.candidates.first ?? "")"
                }
            } catch {
                await MainActor.run {
                    isTesting = false
                    testStatus = "失败：\(error.localizedDescription)"
                }
            }
        }
    }
}

private struct BehaviorTabView: View {
    @ObservedObject var store: ConfigStore

    var body: some View {
        Form {
            Section("触发快捷键") {
                Picker("主转换热键 (Convert)", selection: $store.config.convertHotkey) {
                    ForEach(HotkeyOption.allCases) { opt in
                        Text(opt.displayName).tag(opt)
                    }
                }
                Toggle("双击右侧 Shift 快速触发转换", isOn: $store.config.enableDoubleTapRightShift)
            }

            Section("输出与标点规则") {
                Toggle("禁止在句尾自动添加句号（。 / .）", isOn: $store.config.suppressTrailingPeriod)
                Toggle("中英文与数字之间自动添加空格", isOn: $store.config.addCJKSpacing)
                Toggle("存在歧义时显示多候选微调浮窗", isOn: $store.config.enableMultiCandidates)

                HStack {
                    Text("候选浮窗自动隐藏：\(String(format: "%.1f", store.config.candidateAutoHideSeconds)) 秒")
                    Slider(value: $store.config.candidateAutoHideSeconds, in: 1.5...10.0, step: 0.5)
                }
            }

            Section("内置操作速查") {
                LabeledContent("智能润色 (Polish)", value: "⌥ Option + ⇧ Shift + Return")
                LabeledContent("中英互译 (Translate)", value: "⌃ Control + ⌥ Option + Return")
                LabeledContent("切换备选候选", value: "数字键 1-4 或 ↑ / ↓")
                LabeledContent("一键还原原始拼音", value: "Esc")
            }
        }
        .formStyle(.grouped)
    }
}

private struct TermsTabView: View {
    @ObservedObject var store: ConfigStore
    @State private var rawText: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("保护词表（免汉化词汇）")
                .font(.headline)
            Text("以下英文单词、技术缩写或自定义名称在拼音转换时会优先原样保留（用逗号或换行分隔）：")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            TextEditor(text: $rawText)
                .font(.system(size: 13, design: .monospaced))
                .padding(6)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                )
                .onAppear {
                    rawText = store.config.protectedTerms.joined(separator: ", ")
                }
                .onChange(of: rawText) { _, newValue in
                    let parsed = newValue
                        .components(separatedBy: CharacterSet(charactersIn: ",，\n"))
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    store.config.protectedTerms = parsed
                }

            HStack {
                Text("当前已保护 \(store.config.protectedTerms.count) 个词汇")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("恢复默认词表") {
                    let defaults = TypeFlowConfig.default.protectedTerms
                    store.config.protectedTerms = defaults
                    rawText = defaults.joined(separator: ", ")
                }
            }
        }
        .padding(4)
    }
}

private struct PlaygroundTabView: View {
    @ObservedObject var store: ConfigStore
    @State private var sampleInput = "jintian xie le yige macOS InputMethodKit shurufa, yong Swift xie de, gan jue bi unimetype shuang duo le"
    @State private var selectedAction: TransformAction = .convert
    @State private var candidates: [String] = []
    @State private var metricsText = ""
    @State private var errorText = ""
    @State private var isRunning = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker("模式", selection: $selectedAction) {
                    ForEach(TransformAction.allCases, id: \.self) { act in
                        Text(act.title).tag(act)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 260)

                Spacer()

                Text("当前模型：\(store.config.activeProfile.name)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            TextEditor(text: $sampleInput)
                .font(.system(size: 13.5, design: .monospaced))
                .frame(height: 84)
                .padding(6)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                )

            HStack {
                Button(isRunning ? "转换中…" : "运行测试") {
                    runTest()
                }
                .buttonStyle(.borderedProminent)
                .disabled(isRunning || sampleInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if !metricsText.isEmpty {
                    Text(metricsText)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            if !errorText.isEmpty {
                Text(errorText)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
            }

            if !candidates.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("输出结果：")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(Array(candidates.enumerated()), id: \.offset) { idx, item in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("\(idx + 1)")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(idx == 0 ? 0.2 : 0.08))
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                            Text(item)
                                .font(.system(size: 14))
                                .textSelection(.enabled)
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.04))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            Spacer()
        }
    }

    private func runTest() {
        isRunning = true
        candidates = []
        errorText = ""
        metricsText = ""

        let text = sampleInput
        let action = selectedAction
        let cfg = store.config

        Task {
            do {
                let result = try await LLMClient.shared.streamTransform(
                    input: text,
                    action: action,
                    config: cfg
                ) { partials in
                    Task { @MainActor in
                        candidates = partials
                    }
                }
                await MainActor.run {
                    isRunning = false
                    candidates = result.candidates
                    metricsText = "首字 \(result.ttftMs)ms · 总耗时 \(result.totalMs)ms"
                }
            } catch {
                await MainActor.run {
                    isRunning = false
                    errorText = error.localizedDescription
                }
            }
        }
    }
}

private struct LocalSyncTabView: View {
    @State private var showingLearningCenter = false
    @State private var profileStatus = ""
    @AppStorage("typeflow.strictPinyin") private var strictPinyin = false
    @AppStorage("typeflow.aiPreview") private var aiPreview = false
    @ObservedObject var store: ConfigStore
    @ObservedObject private var syncClient = HostSyncClient.shared
    @State private var newTerm: String = ""
    @State private var newPinyin: String = ""
    @State private var rimeStatus: String = RimeEngine.shared.statusMessage
    @State private var isDeploying = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                GroupBox("本地 Rime 极速内核（<10ms 离线全拼 · 中英混输）") {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("启用本地 Rime 全拼引擎（雾凇词库 + 错拼容错）", isOn: $store.config.enableLocalRime)
                        Toggle("程序员标点模式", isOn: $store.config.enableProgrammerPunctuation)
                        Toggle("允许 Shift + 空格切换全角", isOn: $store.config.enableShiftSpaceFullShape)
                        Toggle("严格拼音（关闭模糊音与倒置容错）", isOn: $strictPinyin)
                            .onChange(of: strictPinyin) { _ in Task { @MainActor in HostSyncClient.shared.scheduleIdleRedeploy() } }
                        Toggle("停打后预先发送长拼音到 AI 主机", isOn: $aiPreview)
                        Toggle("终端与 IDE 自动切换英文直通（免频繁切换输入法）", isOn: $store.config.enableAutoAsciiForDevApps)
                        Text("自动英文直通覆盖：Terminal、iTerm2、Warp、Kitty、Ghostty、VS Code、Cursor、Xcode、JetBrains 等。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)

                        HStack(spacing: 10) {
                            Text("引擎状态：\(rimeStatus)")
                                .font(.system(size: 12))
                                .foregroundStyle(RimeEngine.shared.isAvailable ? .green : .orange)
                            Spacer()
                            Button(isDeploying ? "部署中…" : "重新部署词库") {
                                isDeploying = true
                                Task.detached(priority: .utility) {
                                    _ = RimeEngine.shared.redeploy()
                                    let msg = RimeEngine.shared.statusMessage
                                    await MainActor.run {
                                        rimeStatus = msg
                                        isDeploying = false
                                    }
                                }
                            }
                            .disabled(isDeploying)
                        }
                    }
                    .padding(6)
                }

                GroupBox("主机中转服务与跨端词库同步") {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("按需 AI 纠错 / 润色 / 翻译走自建主机中转服务", isOn: $store.config.useHostServer)
                        Group {
                            Toggle("本机选词与纠错学习", isOn: $store.config.enableLocalLearning)
                            Toggle("上传短词学习事件（关闭会清空待发队列）", isOn: $store.config.enableLearningUpload)
                            Toggle("发送 AI 候选反馈", isOn: $store.config.enableAIFeedback)
                            Toggle("自动下载跨端个人词库（每 5 分钟）", isOn: $store.config.enableAutoLexiconSync)
                            TextField("禁止学习的 App（Bundle ID，逗号分隔）", text: $store.config.excludedLearningApps)
                            TextField("禁止学习的词语（逗号分隔）", text: $store.config.excludedLearningTerms)
                            Text("排除项同时限制本机学习、事件上传和 AI 反馈。AI 转换和预计算另行设置。")
                                .font(.caption).foregroundStyle(.secondary)
                        }

                        HStack {
                            Text("主机地址").frame(width: 68, alignment: .leading)
                            TextField("http://127.0.0.1:8765", text: $store.config.hostServerURL)
                                .textFieldStyle(.roundedBorder)
                        }
                        HStack {
                            Text("访问令牌").frame(width: 68, alignment: .leading)
                            SecureField("可选：与主机 access_token 一致", text: $store.config.hostAccessToken)
                                .textFieldStyle(.roundedBorder)
                        }

                        Picker("当前主机模型", selection: $store.config.hostProfileID) {
                            Text("跟随主机默认").tag("")
                            ForEach(store.config.cachedHostProfiles) { profile in
                                Text(profile.name).tag(profile.id)
                            }
                        }
                        HStack {
                            Button("同步主机模型") {
                                Task {
                                    do {
                                        try await syncClient.fetchHostProfiles(config: store.config)
                                        profileStatus = "已同步 \(store.config.cachedHostProfiles.count) 个可用模型"
                                    } catch { profileStatus = error.localizedDescription }
                                }
                            }
                            Text(profileStatus).font(.caption)
                        }
                        Toggle("主机转换时保留口语表达", isOn: $store.config.preserveColloquial)

                        HStack {
                            Button(syncClient.isSyncing ? "同步中…" : "立即同步词库") {
                                Task {
                                    await syncClient.syncNow(config: store.config)
                                    rimeStatus = RimeEngine.shared.statusMessage
                                }
                            }
                            .disabled(syncClient.isSyncing)

                            Button("学习中心") { showingLearningCenter = true }
                                .sheet(isPresented: $showingLearningCenter) {
                                    LearningCenterView(config: store.config)
                                }

                            Text(syncClient.lastSyncStatus)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)

                            Spacer()
                        }
                    }
                    .padding(6)
                }

                GroupBox("跨端个人词库与自动学习词条（共 \(syncClient.entries.count) 条 · 可随时删除）") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            TextField("新增词条（如 哈基米）", text: $newTerm)
                                .textFieldStyle(.roundedBorder)
                            TextField("全拼（如 hajimi）", text: $newPinyin)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 150)
                            Button("添加并同步") {
                                let term = newTerm.trimmingCharacters(in: .whitespacesAndNewlines)
                                let py = newPinyin.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !term.isEmpty else { return }
                                newTerm = ""
                                newPinyin = ""
                                Task {
                                    try? await syncClient.pushTerm(term: term, pinyin: py, config: store.config)
                                }
                            }
                            .disabled(newTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }

                        if syncClient.entries.isEmpty {
                            Text("暂无已同步词条，点击「立即同步词库」从主机拉取。")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 6)
                        } else {
                            VStack(spacing: 4) {
                                ForEach(syncClient.entries) { entry in
                                    HStack(spacing: 8) {
                                        Text(entry.term)
                                            .font(.system(size: 13, weight: .medium))
                                        Text(entry.pinyin)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                        Text(sourceBadge(entry.source))
                                            .font(.system(size: 10))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Capsule().fill(Color.primary.opacity(0.08)))
                                        Spacer()
                                        Button(role: .destructive) {
                                            Task {
                                                try? await syncClient.deleteEntry(id: entry.id, config: store.config)
                                            }
                                        } label: {
                                            Image(systemName: "trash")
                                                .font(.system(size: 11))
                                        }
                                        .buttonStyle(.borderless)
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }
                    }
                    .padding(6)
                }
            }
            .padding(.bottom, 10)
        }
        .onAppear {
            rimeStatus = RimeEngine.shared.statusMessage
        }
    }

    private func sourceBadge(_ source: String) -> String {
        switch source {
        case "ai_learned": return "自动学习"
        case "pinned": return "置顶"
        case "user_commit": return "常用"
        default: return "同步"
        }
    }
}
