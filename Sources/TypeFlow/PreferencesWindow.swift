import AppKit
import SwiftUI

@MainActor
public final class PreferencesWindowController {
    public static let shared = PreferencesWindowController()

    private var window: NSWindow?

    private init() {}

    public func show() {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let rootView = PreferencesRootView(store: ConfigStore.shared)
        let hosting = NSHostingController(rootView: rootView)

        let win = NSWindow(contentViewController: hosting)
        win.title = "TypeFlow 偏好设置"
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.setContentSize(NSSize(width: 680, height: 480))
        win.minSize = NSSize(width: 620, height: 440)
        win.center()
        win.isReleasedWhenClosed = false
        win.level = .floating

        self.window = win
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

private struct PreferencesRootView: View {
    @ObservedObject var store: ConfigStore

    var body: some View {
        TabView {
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
        }
        .padding(14)
        .frame(minWidth: 640, minHeight: 440)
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
