import SwiftUI

struct LearningCenterView: View {
    let config: TypeFlowConfig
    @Environment(\.dismiss) private var dismiss
    @State private var section: LearningSection = .word
    @State private var query = ""
    @State private var rows: [LearningCenterRow] = []
    @State private var selected: UUID?
    @State private var status = ""
    @State private var loading = false
    @State private var confirming = false
    @State private var pin = false
    @State private var session = URLSession(configuration: .ephemeral)

    private var matches: [LearningCenterRow] {
        let term = query.trimmingCharacters(in: .whitespaces)
        if term.isEmpty { return rows }
        return rows.filter { row in
            [row.text, row.code, row.previous, row.source].contains { $0.localizedCaseInsensitiveContains(term) }
        }
    }

    private var current: LearningCenterRow? { matches.first { $0.id == selected } }
    private var api: LearningCenterAPI { LearningCenterAPI(config: config, session: session) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading) {
                    Text("个人学习中心").font(.title2.bold())
                    Text("仅显示主机已收到的记录").foregroundStyle(.secondary)
                }
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Button("刷新记录") { Task { await load() } }.disabled(loading)
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack {
                Picker("记录类型", selection: $section) {
                    ForEach(LearningSection.allCases, id: \.self) { item in
                        Text(item.rawValue).tag(item)
                    }
                }.labelsHidden().frame(width: 130).disabled(loading)
                TextField("搜索词语、拼音、上文或来源", text: $query)
                Text("\(matches.count) / \(rows.count) 条").foregroundStyle(.secondary)
            }
            List(matches, selection: $selected) { row in
                rowView(row).tag(row.id)
            }
            .overlay {
                if !loading && matches.isEmpty {
                    Text(query.isEmpty ? "暂无记录" : "没有匹配的记录").foregroundStyle(.secondary)
                }
            }
            HStack {
                Text(status).font(.callout).foregroundStyle(.secondary).lineLimit(3)
                Spacer()
                if let row = current {
                    if row.canPin {
                        Button("置顶记忆") { pin = true; confirming = true }
                    }
                    if let title = row.action {
                        Button(title) { pin = false; confirming = true }
                    }
                }
            }.disabled(loading)
        }
        .padding(20)
        .frame(minWidth: 630, idealWidth: 740, minHeight: 420, idealHeight: 490)
        .task(id: section) { query = ""; await load() }
        .onDisappear { session.invalidateAndCancel() }
        .alert("修改主机学习记录", isPresented: $confirming, presenting: current) { row in
            Button("取消", role: .cancel) {}
            Button(pin ? "置顶记忆" : (row.action ?? "确认")) { Task { await change(row, shouldPin: pin) } }
        } message: { row in
            Text(warning(row))
        }
    }

    private func rowView(_ row: LearningCenterRow) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(row.text).font(.headline).lineLimit(1)
                if !row.detail.isEmpty { Text(row.detail).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer()
            if let count = row.count { Text("\(count) 次").monospacedDigit() }
            if let score = row.score { Text(String(format: "权重 %.2f", score)).monospacedDigit() }
            VStack(alignment: .trailing, spacing: 3) {
                Text(row.source)
                if let time = row.time {
                    Text((row.section == .blocked ? "到期 " : "") + time.formatted(date: .numeric, time: .shortened))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }.padding(.vertical, 4)
    }

    private func warning(_ row: LearningCenterRow) -> String {
        let scope = "操作会影响使用同一主机的设备。"
        if pin { return "置顶「\(row.text)」并尝试同步到个人词库。\(scope)" }
        if row.section == .blocked { return "允许重新学习「\(row.text)」，不会恢复已删除的权重。\(scope)" }
        if row.section == .memory { return "删除「\(row.text)」的 AI 记忆及对应的同步词条。\(scope)" }
        if row.code.isEmpty { return "将屏蔽「\(row.text)」的全部读音和相关搭配。\(scope)" }
        return "将屏蔽「\(row.code) → \(row.text)」这个组合。\(scope)"
    }

    @MainActor private func load(notice: String = "") async {
        loading = true
        rows = []
        selected = nil
        status = notice
        defer { loading = false }
        do {
            let data = try await api.request(section.endpoint)
            try Task.checkCancellation()
            rows = try LearningCenterRow.decode(data, section: section)
            status = notice + (section == .device ? "显示最后上报时间，不能据此判断是否在线。" :
                "可返回「本地引擎与同步」立即同步词库。")
        } catch { status = notice + error.localizedDescription }
    }

    @MainActor private func change(_ row: LearningCenterRow, shouldPin: Bool) async {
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
