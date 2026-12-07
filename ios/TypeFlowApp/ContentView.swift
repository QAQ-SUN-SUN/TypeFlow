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

            TermsSettingsView(store: store)
                .tabItem {
                    Label("保护词表", systemImage: "shield.lefthalf.filled")
                }

            PlaygroundView(store: store)
                .tabItem {
                    Label("实时测试", systemImage: "bolt.horizontal.circle")
                }
        }
    }
}

private struct HostSettingsView: View {
    @ObservedObject var store: ConfigStore
    @State private var syncStatus = ""
    @State private var isSyncing = false
    @State private var copiedTip = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("主机地址（如 http://192.168.1.10:8765）", text: $store.config.hostURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))

                    SecureField("访问令牌（主机未设置可留空）", text: $store.config.accessToken)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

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
                    Text("所有模型调用均由主机处理，iOS 端不存储任何模型 API Key。")
                }

                Section("主机预留模型接口") {
                    if store.config.cachedProfiles.isEmpty {
                        Text("尚未同步，请先点击上方拉取列表")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(store.config.cachedProfiles) { profile in
                            Button {
                                store.config.selectedProfileID = profile.id
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(profile.name)
                                            .foregroundStyle(.primary)
                                        Text("\(profile.provider) · \(profile.model)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if store.config.selectedProfileID == profile.id {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(.blue)
                                    }
                                }
                            }
                        }
                    }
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
        }
    }

    private func syncProfiles() {
        isSyncing = true
        syncStatus = ""
        let url = store.config.hostURL
        let token = store.config.accessToken

        Task {
            do {
                let resp = try await HostClient.shared.fetchProfiles(hostURL: url, accessToken: token)
                await MainActor.run {
                    store.config.cachedProfiles = resp.profiles
                    if store.config.selectedProfileID.isEmpty ||
                        !resp.profiles.contains(where: { $0.id == store.config.selectedProfileID }) {
                        store.config.selectedProfileID = resp.active_profile_id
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
}

private struct BehaviorSettingsView: View {
    @ObservedObject var store: ConfigStore

    var body: some View {
        NavigationStack {
            Form {
                Section("输出与标点规则") {
                    Toggle("禁止句尾自动加句号（。 / .）", isOn: $store.config.suppressTrailingPeriod)
                    Toggle("中英文与数字间自动加空格", isOn: $store.config.addCJKSpacing)
                    Toggle("存在歧义时显示多候选切换条", isOn: $store.config.enableMultiCandidates)
                    Toggle("按键触感反馈 (Haptics)", isOn: $store.config.enableHaptics)
                }

                Section("启用键盘步骤") {
                    Text("1. 打开系统「设置」→「通用」→「键盘」→「键盘」→「添加新键盘…」→ 选择 TypeFlow")
                    Text("2. 点进「TypeFlow」开启「允许完全访问」（键盘连接主机必需）")
                    Text("3. 打字时切到 TypeFlow，直接盲打英文拼音，点顶部「转」即可流式原地变中文")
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
                        let parsed = newValue
                            .components(separatedBy: CharacterSet(charactersIn: ",，\n"))
                            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
                        store.config.protectedTerms = parsed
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
    @State private var sample = "jintian zai iOS shang ceshi TypeFlow, zou zhuji zhongzhuan zhen kuai"
    @State private var action: TransformAction = .convert
    @State private var candidates: [String] = []
    @State private var metrics = ""
    @State private var errorMsg = ""
    @State private var isRunning = false

    var body: some View {
        NavigationStack {
            Form {
                Section("模式与输入") {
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
            .navigationTitle("实时测试台")
        }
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
                    config: cfg
                ) { partials in
                    Task { @MainActor in
                        candidates = partials
                    }
                }
                await MainActor.run {
                    candidates = res.candidates
                    metrics = "模型：\(res.profileID) · 首字 \(res.ttftMs)ms · 总耗时 \(res.totalMs)ms"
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
