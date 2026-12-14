import SwiftUI

struct LearningCenterView: View {
    let config: TypeFlowConfig
    @Environment(\.dismiss) private var dismiss

    private enum RowOperation {
        case pin
        case unpin
        case demote
        case resetDefault
        case blockContext
        case blockOrDefault
        case legacyPin

        var buttonTitle: String {
            switch self {
            case .pin: return "固定首位"
            case .unpin: return "取消置顶"
            case .demote: return "降低优先级"
            case .resetDefault: return "恢复默认词频"
            case .blockContext: return "不推此搭配"
            case .blockOrDefault: return "确认"
            case .legacyPin: return "置顶记忆"
            }
        }

        var isDestructive: Bool {
            switch self {
            case .demote, .resetDefault, .blockContext, .blockOrDefault: return true
            case .pin, .unpin, .legacyPin: return false
            }
        }
    }

    @State private var section: LearningSection = .word
    @State private var query = ""
    @State private var rows: [LearningCenterRow] = []
    @State private var metricsSnapshot: TypingMetricsSnapshot?
    @State private var status = ""
    @State private var loading = false
    @State private var pendingAction: (row: LearningCenterRow, op: RowOperation)?
    @State private var showResetMetricsAlert = false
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

                if section == .metrics {
                    metricsDashboardView
                } else {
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
                                    .contextMenu {
                                        rowMenuItems(for: row)
                                    }
                                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                        if let actionTitle = row.action {
                                            Button(role: row.section == .blocked ? nil : .destructive) {
                                                pendingAction = (row, .blockOrDefault)
                                            } label: {
                                                Text(actionTitle)
                                            }
                                            .tint(row.section == .blocked ? .blue : .red)
                                        }
                                        if supportsFineControls(row) {
                                            Button {
                                                pendingAction = (row, .demote)
                                            } label: {
                                                Text("降权")
                                            }
                                            .tint(.orange)
                                        }
                                        if row.canPin {
                                            Button {
                                                pendingAction = (row, pinOperation(for: row))
                                            } label: {
                                                Text(row.pinned ? "取消置顶" : "固定首位")
                                            }
                                            .tint(row.pinned ? .gray : .blue)
                                        }
                                    }
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .refreshable {
                        await load()
                    }
                }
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
            .onAppear {
                reloadLocalMetrics()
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
                    confirmButtonTitle(for: pending.row, op: pending.op),
                    role: confirmButtonRole(for: pending.row, op: pending.op)
                ) {
                    Task { await execute(pending.row, op: pending.op) }
                }
            } message: { pending in
                Text(warning(for: pending.row, op: pending.op))
            }
            .alert("清空本机统计", isPresented: $showResetMetricsAlert) {
                Button("取消", role: .cancel) {}
                Button("清空", role: .destructive) {
                    TypingMetricsStore.shared.selectScope(config.learningScope)
                    TypingMetricsStore.shared.reset()
                    reloadLocalMetrics()
                    status = "已清空本机统计数据。"
                }
            } message: {
                Text("将清零当前配置下的所有本机输入体验统计数字，不影响已学习的词库与权重。")
            }
        }
    }

    private func supportsFineControls(_ row: LearningCenterRow) -> Bool {
        row.section == .word && !row.code.isEmpty
    }

    private func pinOperation(for row: LearningCenterRow) -> RowOperation {
        if row.section == .word && !row.code.isEmpty {
            return row.pinned ? .unpin : .pin
        }
        return .legacyPin
    }

    private func confirmButtonTitle(for row: LearningCenterRow, op: RowOperation) -> String {
        if op == .blockOrDefault {
            return row.action ?? "确认"
        }
        return op.buttonTitle
    }

    private func confirmButtonRole(for row: LearningCenterRow, op: RowOperation) -> ButtonRole? {
        if op == .blockOrDefault && row.section == .blocked {
            return nil
        }
        return op.isDestructive ? .destructive : nil
    }

    @ViewBuilder
    private func rowMenuItems(for row: LearningCenterRow) -> some View {
        if row.canPin {
            Button {
                pendingAction = (row, pinOperation(for: row))
            } label: {
                Label(row.pinned ? "取消置顶" : (row.section == .word ? "固定首位" : "置顶记忆"),
                      systemImage: row.pinned ? "pin.slash" : "pin")
            }
        }
        if supportsFineControls(row) {
            Button {
                pendingAction = (row, .demote)
            } label: {
                Label("降低优先级", systemImage: "arrow.down.circle")
            }
            Button {
                pendingAction = (row, .resetDefault)
            } label: {
                Label("恢复默认词频", systemImage: "arrow.counterclockwise")
            }
        }
        if row.section == .context && !row.previous.isEmpty {
            Button(role: .destructive) {
                pendingAction = (row, .blockContext)
            } label: {
                Label("不推此搭配", systemImage: "hand.raised")
            }
        }
        if let actionTitle = row.action {
            Button(role: row.section == .blocked ? nil : .destructive) {
                pendingAction = (row, .blockOrDefault)
            } label: {
                Label(actionTitle, systemImage: row.section == .blocked ? "checkmark.circle" : "nosign")
            }
        }
    }

    private var metricsDashboardView: some View {
        let snap = metricsSnapshot ?? TypingMetricsStore.shared.snapshot()
        return List {
            Section {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    metricCard(title: "首选命中率", value: formatPercent(snap.top1HitRate), subtitle: "总上屏 \(snap.totalCommits) 次", tint: .blue)
                    metricCard(title: "首屏命中率", value: formatPercent(snap.page1HitRate), subtitle: "前 5 候选命中", tint: .teal)
                    metricCard(title: "手动改选率", value: formatPercent(snap.manualReselectionRate), subtitle: "非首位候选上屏", tint: .indigo)
                    metricCard(
                        title: "回删重打率",
                        value: formatPercent(snap.quickDeleteRetypeRate),
                        subtitle: String(format: "%.1f / 千词（%d 次）", snap.quickDeletePerThousand, snap.quickDeleteRetypes),
                        tint: .orange
                    )
                    metricCard(title: "简拼召回率", value: formatPercent(snap.initialsRecallRate), subtitle: "首字母缩写命中", tint: .purple)
                    metricCard(title: "首选稳定度", value: formatPercent(snap.top1StabilityRate), subtitle: "同上下文首位一致", tint: .green)
                    metricCard(title: "误学习率", value: formatPercent(snap.mislearningRate), subtitle: "纠错 / 屏蔽占比", tint: .red)
                    metricCard(
                        title: "候选耗时 P50 / P95",
                        value: String(format: "%.1f / %.1f ms", snap.latencyP50Ms, snap.latencyP95Ms),
                        subtitle: "本机实时查询",
                        tint: .cyan
                    )
                    metricCard(title: "节省按键数", value: "\(snap.savedKeystrokes)", subtitle: "简拼与联想节省", tint: .mint)
                }
                .padding(.vertical, 4)
            } header: {
                Text("核心指标")
            }

            Section {
                modeBreakdownRow(title: "全拼", metrics: snap.byMode[.full] ?? ModeMetrics())
                modeBreakdownRow(title: "简拼", metrics: snap.byMode[.initials] ?? ModeMetrics())
                modeBreakdownRow(title: "混拼", metrics: snap.byMode[.mixed] ?? ModeMetrics())
            } header: {
                Text("分模式明细")
            }

            Section {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "lock.shield")
                        .foregroundStyle(.secondary)
                    Text("统计仅保留本机聚合数字，不保存原文、完整拼音或应用名称")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button(role: .destructive) {
                    showResetMetricsAlert = true
                } label: {
                    HStack {
                        Spacer()
                        Label("清空本机统计", systemImage: "trash")
                        Spacer()
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .refreshable {
            reloadLocalMetrics()
        }
    }

    private func metricCard(title: String, value: String, subtitle: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.title3.weight(.bold).monospacedDigit())
                .foregroundStyle(tint)
                .minimumScaleFactor(0.75)
                .lineLimit(1)
            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func modeBreakdownRow(title: String, metrics: ModeMetrics) -> some View {
        let top1Rate = metrics.commits > 0 ? Double(metrics.top1Hits) / Double(metrics.commits) : 0
        let page1Rate = metrics.commits > 0 ? Double(metrics.page1Hits) / Double(metrics.commits) : 0
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("上屏 \(metrics.commits) 次")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                Text("首选 \(formatPercent(top1Rate))")
                Text("首屏 \(formatPercent(page1Rate))")
                Text("改选 \(metrics.manualReselections)")
                Spacer()
                Text("省键 \(metrics.savedKeystrokes)")
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private func formatPercent(_ value: Double) -> String {
        String(format: "%.1f%%", value * 100.0)
    }

    private func reloadLocalMetrics() {
        TypingMetricsStore.shared.selectScope(config.learningScope)
        TypingMetricsStore.shared.reloadIfChanged()
        metricsSnapshot = TypingMetricsStore.shared.snapshot()
        if section == .metrics {
            status = "已刷新本机统计。"
        }
    }

    private func rowView(_ row: LearningCenterRow) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(row.text)
                    .font(.body.weight(.semibold))
                if row.pinned {
                    Text("置顶")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.blue.opacity(0.16))
                        .foregroundStyle(.blue)
                        .clipShape(Capsule())
                }
                if row.isDemoted {
                    Text("已降权")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.18))
                        .foregroundStyle(.orange)
                        .clipShape(Capsule())
                }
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

            if row.canPin || supportsFineControls(row) || row.action != nil {
                HStack(spacing: 12) {
                    if row.canPin {
                        Button(row.pinned ? "取消置顶" : (row.section == .word ? "固定首位" : "置顶记忆")) {
                            pendingAction = (row, pinOperation(for: row))
                        }
                        .font(.caption)
                        .buttonStyle(.borderless)
                    }
                    if supportsFineControls(row) {
                        Button("降权") {
                            pendingAction = (row, .demote)
                        }
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .buttonStyle(.borderless)
                    }
                    if let actionTitle = row.action {
                        Button(actionTitle, role: row.section == .blocked ? nil : .destructive) {
                            pendingAction = (row, .blockOrDefault)
                        }
                        .font(.caption)
                        .buttonStyle(.borderless)
                    }
                    Spacer()
                    if supportsFineControls(row) || (row.section == .context && !row.previous.isEmpty) {
                        Menu {
                            rowMenuItems(for: row)
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 2)
    }

    private func warning(for row: LearningCenterRow, op: RowOperation) -> String {
        let scope = "操作会影响使用同一主机的设备。"
        switch op {
        case .pin:
            return "将「\(row.code) → \(row.text)」固定到首选首位。\(scope)"
        case .unpin:
            return "取消「\(row.code) → \(row.text)」的首位固定。\(scope)"
        case .demote:
            return "降低「\(row.code) → \(row.text)」的候选优先级。\(scope)"
        case .resetDefault:
            return "清除「\(row.text)」的学习权重与置顶/降权状态，恢复默认词频。\(scope)"
        case .blockContext:
            return "不再在「\(row.previous)」后推荐「\(row.text)」，但不影响该词在其他场景正常输入。\(scope)"
        case .legacyPin:
            return "置顶「\(row.text)」并尝试同步到个人词库。\(scope)"
        case .blockOrDefault:
            if row.section == .blocked { return "允许重新学习「\(row.text)」，不会恢复已删除的权重。\(scope)" }
            if row.section == .memory { return "删除「\(row.text)」的 AI 记忆及对应的同步词条。\(scope)" }
            if row.code.isEmpty { return "将屏蔽「\(row.text)」的全部读音和相关搭配。\(scope)" }
            return "将屏蔽「\(row.code) → \(row.text)」这个组合。\(scope)"
        }
    }

    @MainActor
    private func load(notice: String = "") async {
        if section == .metrics {
            reloadLocalMetrics()
            if !notice.isEmpty { status = notice }
            return
        }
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
                : "共 \(rows.count) 条记录，长按、左滑或点击按钮即可管理。"
            status = notice + suffix
        } catch {
            status = notice + error.localizedDescription
        }
    }

    @MainActor
    private func execute(_ row: LearningCenterRow, op: RowOperation) async {
        loading = true
        do {
            LocalLearningStore.shared.selectScope(config.learningScope)
            switch op {
            case .pin:
                try await api.control(op: "pin", code: row.code, text: row.text)
                LocalLearningStore.shared.pinLocal(code: row.code, text: row.text)
            case .unpin:
                try await api.control(op: "unpin", code: row.code, text: row.text)
                LocalLearningStore.shared.unpinLocal(code: row.code)
            case .demote:
                try await api.control(op: "demote", code: row.code, text: row.text)
                LocalLearningStore.shared.demoteLocal(code: row.code, text: row.text)
            case .resetDefault:
                try await api.control(op: "reset", code: row.code, text: row.text)
                LocalLearningStore.shared.resetLocal(code: row.code, text: row.text)
            case .blockContext:
                try await api.control(op: "block_context", text: row.text, prevText: row.previous)
                LocalLearningStore.shared.blockLocalContext(prevText: row.previous, text: row.text)
            case .legacyPin:
                try await api.change(row, pin: true)
            case .blockOrDefault:
                try await api.change(row, pin: false)
                if row.section != .blocked && row.section != .memory {
                    let compact = LocalLearningStore.compactCode(row.code)
                    if compact.isEmpty {
                        LocalLearningStore.shared.blockLocalTerm(row.text)
                    } else {
                        LocalLearningStore.shared.blockLocalTerm("\(compact)\t\(row.text)")
                    }
                }
            }
            await LearningSyncManager.shared.syncNow(config: config, silent: true)
            await load(notice: "主机已处理。")
        } catch {
            status = error.localizedDescription
            loading = false
        }
    }
}
