import SwiftUI

struct LearningSettings: View {
    @ObservedObject var store: ConfigStore
    @ObservedObject private var sync = HostSyncClient.shared
    @AppStorage("typeflow.strictPinyin") private var strict = false
    @State private var center = false
    @State private var term = ""
    @State private var pinyin = ""
    @State private var memories: [LearningCenterRow] = []
    @State private var status = ""
    @State private var working = false
    @State private var deploying = false
    @State private var rime = RimeEngine.shared.statusMessage
    @State private var deletion: Deletion?

    private enum Deletion: Identifiable {
        case entry(SyncedLexiconEntry), memory(LearningCenterRow)
        var id: String {
            switch self {
            case .entry(let entry): return entry.term
            case .memory(let row): return row.text
            }
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(working || sync.isSyncing ? "同步中…" : "立即同步") {
                perform { config, _ in await sync.syncNow(config: config) }
            }.buttonStyle(DesktopButton(primary: true)).disabled(working || sync.isSyncing)
            Button("学习中心") { center = true }
                .sheet(isPresented: $center, onDismiss: { perform { _, _ in } }) {
                    LearningCenterView(config: store.config)
                }
            Text(status.isEmpty ? sync.lastSyncStatus : status)
                .font(.caption).foregroundStyle(DesktopStyle.muted).lineLimit(3).textSelection(.enabled)
        }
        .onChange(of: store.config.learningScope) {
            memories = []
            status = ""
            deletion = nil
            term = ""
            pinyin = ""
        }
        local
        privacy
        vocabulary.disabled(working || sync.isSyncing)
            .alert(item: $deletion) { item in
                Alert(title: Text("删除「\(item.id)」？"),
                      message: Text("删除词条将同时屏蔽该读音，删除记忆也会尝试删除对应词条。此操作会影响同一主机上的其他设备。"),
                      primaryButton: .destructive(Text("删除")) { remove(item) }, secondaryButton: .cancel(Text("取消")))
            }
    }

    private var local: some View {
        SettingsCard("本地输入") {
            Toggle("启用本地 Rime 拼音引擎", isOn: $store.config.enableLocalRime)
                .onChange(of: store.config.enableLocalRime) {
                    if store.config.enableLocalRime { prepareEngine(redeploy: false) }
                }
            HStack {
                Text("拼音方案")
                Spacer()
                Picker("拼音方案", selection: $store.config.pinyinScheme) {
                    ForEach(PinyinScheme.allCases) { Text($0.displayName).tag($0) }
                }.labelsHidden().frame(width: 190)
            }
            .onChange(of: store.config.pinyinScheme) { sync.scheduleIdleRedeploy() }
            Toggle("严格拼音（关闭模糊音与错拼容错）", isOn: $strict)
                .onChange(of: strict) { sync.scheduleIdleRedeploy() }
            if store.config.pinyinScheme == .quanpin {
                VStack(alignment: .leading, spacing: 6) {
                    Text("模糊音设置").font(.caption).foregroundStyle(DesktopStyle.muted)
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                        GridRow {
                            Toggle("平翘舌（z↔zh / c↔ch / s↔sh）", isOn: $store.config.fuzzyZhChSh)
                            Toggle("前后鼻音（in/en/an/on）", isOn: $store.config.fuzzyNasal)
                        }
                        GridRow {
                            Toggle("边鼻音（l ↔ n）", isOn: $store.config.fuzzyLN)
                            Toggle("唇齿音（f ↔ h）", isOn: $store.config.fuzzyFH)
                        }
                        GridRow {
                            Toggle("r ↔ l 模糊", isOn: $store.config.fuzzyRL)
                            Toggle("ian↔iang / uan↔uang", isOn: $store.config.fuzzyIangUang)
                        }
                    }
                }
                .disabled(strict)
                .onChange(of: store.config.fuzzyPinyinOptions) { sync.scheduleIdleRedeploy() }
            } else {
                Text("当前使用 \(store.config.pinyinScheme.displayName)，切换方案后将自动重新部署 Rime 词库。")
                    .font(.caption).foregroundStyle(DesktopStyle.muted)
            }
            Toggle("候选栏显示 Emoji 表情联想", isOn: $store.config.enableEmojiSuggestions)
            Toggle("打字后自动显示下一词联想", isOn: $store.config.enableNextWordPrediction)
            Text("关闭后，选词上屏时不再弹出联想条。拼音候选、学习排序和 Emoji 联想不受影响。")
                .font(.caption).foregroundStyle(DesktopStyle.muted)
            Toggle("程序员半角标点", isOn: $store.config.enableProgrammerPunctuation)
            Toggle("允许 Shift + 空格切换全角", isOn: $store.config.enableShiftSpaceFullShape)
            HStack {
                Button(deploying ? "部署中…" : "重新部署词库") { prepareEngine(redeploy: true) }.disabled(deploying)
                Text(rime).font(.caption).foregroundStyle(DesktopStyle.muted)
                    .onReceive(RimeEngine.shared.$statusMessage.receive(on: RunLoop.main)) { rime = $0 }
            }
        }
    }

    private var privacy: some View {
        SettingsCard("同步与学习") {
            Toggle("自动下载跨端个人词库与学习包（每 5 分钟）", isOn: $store.config.enableAutoLexiconSync)
            Toggle("本机选词与纠错学习", isOn: $store.config.enableLocalLearning)
            Toggle("上传短词学习事件（含拼音、短词和纠错片段）", isOn: $store.config.enableLearningUpload)
            Toggle("发送 AI 候选反馈（含原文、候选、选择结果和耗时）", isOn: $store.config.enableAIFeedback)
            Text("关闭上传即丢弃待发事件。AI 改选学习还需同时开启 AI 反馈和学习上传。")
                .font(.caption).foregroundStyle(DesktopStyle.muted)
            Text("禁止学习的 App（Bundle ID）")
            TextField("如 com.apple.TextEdit", text: $store.config.excludedLearningApps).accessibilityLabel("禁止学习的 App")
            Text("禁止学习的词语（包含即跳过）")
            TextField("用逗号分隔", text: $store.config.excludedLearningTerms).accessibilityLabel("禁止学习的词语")
            Text("排除项同时限制本机学习、事件上传和 AI 反馈。AI 转换和预计算另行设置。")
                .font(.caption).foregroundStyle(DesktopStyle.muted)
        }
    }

    @ViewBuilder private var vocabulary: some View {
        SettingsCard("添加词条") {
            HStack {
                TextField("词条", text: $term)
                TextField("全拼", text: $pinyin)
            }
            HStack {
                Button("添加并同步") { add(pin: false) }.buttonStyle(DesktopButton(primary: true))
                Button("添加置顶记忆") { add(pin: true) }
            }.disabled(term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        SettingsCard("跨端个人词库") {
            if sync.entries.isEmpty { empty }
            else {
                ScrollView {
                    LazyVStack {
                        ForEach(sync.entries) { entry in
                            row(entry.term, entry.pinyin, sourceName(entry.source), .entry(entry))
                        }
                    }
                }.frame(height: 140)
            }
        }
        SettingsCard("AI 个人记忆") {
            if memories.isEmpty { empty }
            else {
                ScrollView {
                    LazyVStack {
                        ForEach(memories) { memory in
                            row(memory.text, memory.code, memory.source, .memory(memory))
                        }
                    }
                }.frame(height: 140)
            }
        }
    }

    private var empty: some View {
        Text("暂无记录，点击「立即同步」从主机读取。").foregroundStyle(DesktopStyle.muted)
    }

    private func sourceName(_ raw: String) -> String {
        switch raw {
        case "pinned": return "置顶"
        case "client_sync", "user": return "手动添加"
        case "user_commit": return "常用"
        default: return raw.contains("learned") ? "自动学习" : "同步"
        }
    }

    private func row(_ text: String, _ code: String, _ source: String, _ item: Deletion) -> some View {
        HStack(spacing: 12) {
            Text(text).fontWeight(.semibold).help(text)
            Text(code).foregroundStyle(DesktopStyle.muted)
            Spacer()
            Text(source).font(.caption).foregroundStyle(DesktopStyle.muted)
            Button { deletion = item } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless).accessibilityLabel("删除" + text)
        }.lineLimit(1).padding(6)
    }

    private func prepareEngine(redeploy: Bool) {
        deploying = true
        Task {
            await Task.detached(priority: .utility) {
                if redeploy { _ = RimeEngine.shared.redeploy() }
                else { RimeEngine.shared.ensureStarted() }
            }.value
            deploying = false
        }
    }

    private func add(pin: Bool) {
        let word = term.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = pinyin.trimmingCharacters(in: .whitespacesAndNewlines)
        perform { config, api in
            guard !LocalPrivacyRedactor.shouldDropEvent(fields: [word, code]) else { throw LLMError.sensitiveInput }
            if pin {
                _ = try await api.request("v1/memory", method: "POST", fields: ["term": word, "pinyin": code])
                await sync.syncNow(config: config)
            } else {
                try await sync.pushTerm(term: word, pinyin: code, source: "client_sync", config: config)
            }
            if config.learningScope == store.config.learningScope {
                term = ""
                pinyin = ""
            }
        }
    }

    private func remove(_ item: Deletion) {
        perform { config, api in
            switch item {
            case .entry(let entry):
                try await api.deleteAndBlock(entry)
                await sync.syncNow(config: config)
            case .memory(let row):
                try await api.change(row, pin: false)
                await sync.syncNow(config: config)
            }
        }
    }

    private func perform(_ operation: @escaping @MainActor (TypeFlowConfig, LearningCenterAPI) async throws -> Void) {
        guard !working else { return }
        let config = store.config
        working = true
        status = ""
        Task { @MainActor in
            let session = URLSession(configuration: .ephemeral, delegate: HostRedirectPolicy(), delegateQueue: nil)
            defer { working = false; session.invalidateAndCancel() }
            let api = LearningCenterAPI(config: config, session: session)
            do {
                try await operation(config, api)
                guard config.learningScope == store.config.learningScope else { return }
                memories = []
                let data = try await api.request(LearningSection.memory.endpoint)
                guard config.learningScope == store.config.learningScope else { return }
                memories = try LearningCenterRow.decode(data, section: .memory)
            } catch {
                if config.learningScope == store.config.learningScope { status = error.localizedDescription }
            }
        }
    }
}
