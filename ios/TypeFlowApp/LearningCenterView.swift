import SwiftUI

struct LearningCenterView: View {
    let config: TypeFlowConfig
    @Environment(\.dismiss) private var dismiss

    @State private var section: LearningSection = .word
    @State private var query = ""
    @State private var rows: [LearningCenterRow] = []
    @State private var status = ""
    @State private var loading = false
    @State private var pendingAction: (row: LearningCenterRow, pin: Bool)?
    @State private var session = URLSession(configuration: .ephemeral, delegate: HostRedirectPolicy(), delegateQueue: nil)

    private var matches: [LearningCenterRow] {
        let term = query.trimmingCharacters(in: .whitespaces)
        if term.isEmpty { return rows }
        return rows.filter { row in
            [row.text, row.code, row.previous, row.source].contains { $0.localizedCaseInsensitiveContains(term) }
        }
    }

    private var api: LearningCenterAPI {
        LearningCenterAPI(config: config, session: session)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(LearningSection.allCases) { item in
                            Button {
                                section = item
                            } label: {
                                Text(item.rawValue)
                                    .font(.subheadline.weight(section == item ? .semibold : .regular))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(section == item ? Color.blue : Color(.secondarySystemBackground))
                                    .foregroundStyle(section == item ? .white : .primary)
                                    .clipShape(Capsule())
                            }
                            .disabled(loading)
                        }
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                }

                if !status.isEmpty {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal)
                        .padding(.bottom, 6)
                }

                List {
                    if loading && rows.isEmpty {
                        HStack {
                            Spacer()
                            ProgressView("正在读取主机记录…")
                            Spacer()
                        }
                        .listRowBackground(Color.clear)
                    } else if matches.isEmpty {
                        Text(query.isEmpty ? "暂无记录" : "没有匹配的记录")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(matches) { row in
                            rowView(row)
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    if let actionTitle = row.action {
                                        Button(role: row.section == .blocked ? nil : .destructive) {
                                            pendingAction = (row, false)
                                        } label: {
                                            Text(actionTitle)
                                        }
                                        .tint(row.section == .blocked ? .blue : .red)
                                    }
                                    if row.canPin {
                                        Button {
                                            pendingAction = (row, true)
                                        } label: {
                                            Text("置顶")
                                        }
                                        .tint(.orange)
                                    }
                                }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
            .navigationTitle("个人学习中心")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "搜索词语、拼音、上文或来源")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await load() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(loading)
                }
            }
            .task(id: section) {
                query = ""
                await load()
            }
            .onDisappear {
                session.invalidateAndCancel()
            }
            .alert(
                "修改主机学习记录",
                isPresented: Binding(
                    get: { pendingAction != nil },
                    set: { if !$0 { pendingAction = nil } }
                ),
                presenting: pendingAction
            ) { pending in
                Button("取消", role: .cancel) {}
                Button(
                    pending.pin ? "置顶记忆" : (pending.row.action ?? "确认"),
                    role: pending.pin || pending.row.section == .blocked ? nil : .destructive
                ) {
                    Task { await execute(pending.row, shouldPin: pending.pin) }
                }
            } message: { pending in
                Text(warning(for: pending.row, pin: pending.pin))
            }
        }
    }

    private func rowView(_ row: LearningCenterRow) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(row.text)
                    .font(.body.weight(.semibold))
                if !row.detail.isEmpty {
                    Text(row.detail)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Text(row.source)
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color(.tertiarySystemFill))
                    .clipShape(Capsule())
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 12) {
                if let count = row.count {
                    Text("次数 \(count)")
                }
                if let score = row.score {
                    Text(String(format: "权重 %.2f", score))
                }
                Spacer()
                if let time = row.time {
                    Text(time.formatted(date: .numeric, time: .shortened))
                }
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)

            if row.canPin || row.action != nil {
                HStack(spacing: 12) {
                    if row.canPin {
                        Button("置顶记忆") {
                            pendingAction = (row, true)
                        }
                        .font(.caption)
                        .buttonStyle(.borderless)
                    }
                    if let actionTitle = row.action {
                        Button(actionTitle, role: row.section == .blocked ? nil : .destructive) {
                            pendingAction = (row, false)
                        }
                        .font(.caption)
                        .buttonStyle(.borderless)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 2)
    }

    private func warning(for row: LearningCenterRow, pin: Bool) -> String {
        let scope = "操作会影响使用同一主机的设备。"
        if pin { return "置顶「\(row.text)」并尝试同步到个人词库。\(scope)" }
        if row.section == .blocked { return "允许重新学习「\(row.text)」，不会恢复已删除的权重。\(scope)" }
        if row.section == .memory { return "删除「\(row.text)」的 AI 记忆及对应的同步词条。\(scope)" }
        if row.code.isEmpty { return "将屏蔽「\(row.text)」的全部读音和相关搭配。\(scope)" }
        return "将屏蔽「\(row.code) → \(row.text)」这个组合。\(scope)"
    }

    @MainActor
    private func load(notice: String = "") async {
        loading = true
        rows = []
        status = notice
        defer { loading = false }
        do {
            let data = try await api.request(section.endpoint)
            try Task.checkCancellation()
            rows = try LearningCenterRow.decode(data, section: section)
            let suffix = section == .device
                ? "显示最后上报时间，不能据此判断是否在线。"
                : "共 \(rows.count) 条记录，左滑或点击按钮即可管理。"
            status = notice + suffix
        } catch {
            status = notice + error.localizedDescription
        }
    }

    @MainActor
    private func execute(_ row: LearningCenterRow, shouldPin: Bool) async {
        loading = true
        do {
            try await api.change(row, pin: shouldPin)
            await load(notice: "主机已处理。")
        } catch {
            status = error.localizedDescription
            loading = false
        }
    }
}
