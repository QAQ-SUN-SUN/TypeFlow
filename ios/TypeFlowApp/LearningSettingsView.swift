import SwiftUI

struct LearningSettingsView: View {
    @ObservedObject var store: ConfigStore
    @ObservedObject private var sync = LearningSyncManager.shared

    @State private var showCenter = false
    @State private var term = ""
    @State private var pinyin = ""
    @State private var memories: [LearningCenterRow] = []
    @State private var status = ""
    @State private var working = false
    @State private var deletion: Deletion?

    private enum Deletion: Identifiable {
        case entry(SyncedLexiconEntry)
        case memory(LearningCenterRow)

        var id: String {
            switch self {
            case .entry(let e): return "entry-\(e.id)"
            case .memory(let r): return "memory-\(r.id)"
            }
        }

        var displayName: String {
            switch self {
            case .entry(let e): return e.term
            case .memory(let r): return r.text
            }
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Button {
                            perform { config, _ in
                                await sync.syncNow(config: config)
                            }
                        } label: {
                            Label(working || sync.isSyncing ? "同步中…" : "立即同步", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .disabled(working || sync.isSyncing)

                        Spacer()

                        Button {
                            showCenter = true
                        } label: {
                            Label("个人学习中心", systemImage: "books.vertical")
                        }
                    }

                    Text(status.isEmpty ? sync.lastSyncStatus : status)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("跨端同步")
                } footer: {
                    Text("与 macOS / Windows 共享同一主机上的个人词库、AI 记忆、选词习惯及 90 天屏蔽列表。")
                }

                Section {
                    Toggle("自动下载跨端个人词库与学习包", isOn: $store.config.enableAutoLexiconSync)
                    Toggle("本机选词与纠错学习", isOn: $store.config.enableLocalLearning)
                    Toggle("上传短词学习事件（含拼音、短词）", isOn: $store.config.enableLearningUpload)
                    Toggle("发送 AI 候选反馈（含改选与耗时）", isOn: $store.config.enableAIFeedback)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("禁止学习的词语（逗号分隔，包含即跳过）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("如 密码, 验证码, 内部代号", text: $store.config.excludedLearningTerms)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                } header: {
                    Text("学习与隐私门控")
                } footer: {
                    Text("关闭上传即立即丢弃待发事件。所有上传均经过本地敏感信息脱敏网关过滤，密码框与验证码输入框自动硬熔断。")
                }

                Section("添加词条 / 置顶记忆") {
                    TextField("词条（如 TypeFlow 或 常用专名）", text: $term)
                    TextField("全拼（如 typeflow 或 chang yong）", text: $pinyin)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))

                    HStack {
                        Button("添加并同步词条") { add(pin: false) }
                            .disabled(working || term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Spacer()
                        Button("添加置顶记忆") { add(pin: true) }
                            .disabled(working || term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                Section("跨端个人词库（\(sync.entries.count)）") {
                    if sync.entries.isEmpty {
                        Text("暂无记录，点击上方「立即同步」从主机读取。")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(sync.entries.prefix(50)) { entry in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.term).fontWeight(.semibold)
                                    if !entry.pinyin.isEmpty {
                                        Text(entry.pinyin)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Text(sourceName(entry.source))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Button(role: .destructive) {
                                    deletion = .entry(entry)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                }

                Section("AI 个人记忆（\(memories.count)）") {
                    if memories.isEmpty {
                        Text("暂无记录，点击「立即同步」读取主机 AI 记忆。")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(memories.prefix(50)) { mem in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(mem.text).fontWeight(.semibold)
                                    if !mem.detail.isEmpty {
                                        Text(mem.detail)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Text(mem.source)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                if !mem.remoteID.isEmpty {
                                    Button(role: .destructive) {
                                        deletion = .memory(mem)
                                    } label: {
                                        Image(systemName: "trash")
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("词库与学习")
            .onChange(of: store.config.learningScope) { _ in
                sync.refreshScopeIfNeeded(config: store.config)
                memories = []
                status = ""
            }
            .onChange(of: store.config.enableLearningUpload) { _ in
                sync.refreshScopeIfNeeded(config: store.config)
            }
            .sheet(isPresented: $showCenter, onDismiss: {
                perform { _, _ in }
            }) {
                LearningCenterView(config: store.config)
            }
            .alert(item: $deletion) { item in
                Alert(
                    title: Text("删除「\(item.displayName)」？"),
                    message: Text("删除词条将同时屏蔽该读音，删除记忆也会尝试删除对应词条。此操作会影响同一主机上的其他设备。"),
                    primaryButton: .destructive(Text("删除")) { remove(item) },
                    secondaryButton: .cancel(Text("取消"))
                )
            }
        }
    }

    private func sourceName(_ raw: String) -> String {
        switch raw {
        case "pinned": return "置顶"
        case "client_sync", "user": return "手动添加"
        case "user_commit": return "常用"
        default: return raw.contains("learned") ? "自动学习" : "同步"
        }
    }

    private func add(pin: Bool) {
        let word = term.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = pinyin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty else { return }
        perform { config, api in
            guard !LocalPrivacyRedactor.shouldDropEvent(fields: [word, code]) else {
                throw HostClientError.sensitiveInput
            }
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
            defer {
                working = false
                session.invalidateAndCancel()
            }
            let api = LearningCenterAPI(config: config, session: session)
            do {
                try await operation(config, api)
                guard config.learningScope == store.config.learningScope else { return }
                let data = try await api.request(LearningSection.memory.endpoint)
                guard config.learningScope == store.config.learningScope else { return }
                memories = try LearningCenterRow.decode(data, section: .memory)
            } catch {
                if config.learningScope == store.config.learningScope {
                    status = error.localizedDescription
                }
            }
        }
    }
}
