import SwiftUI

@MainActor
final class LearningCenterWindowController {
    static let shared = LearningCenterWindowController()
    private(set) var isVisible = false

    func setVisible(_ visible: Bool) {
        isVisible = visible
        if !visible {
            DesktopUpdater.shared.evaluateSilentApplyIfNeeded()
            DesktopUpdater.shared.scheduleDelayedEvaluate()
        }
    }
}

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
    @State private var metricsSnapshot: TypingMetricsSnapshot = TypingMetricsStore.shared.snapshot()
    @State private var session = URLSession(configuration: .ephemeral, delegate: HostRedirectPolicy(), delegateQueue: nil)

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
                    Text("个人学习中心").font(.system(size: 22, weight: .semibold))
                    Text(section == .metrics ? "仅保留本机聚合统计数字" : "仅显示主机已收到的记录").foregroundStyle(.secondary)
                }
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Button(section == .metrics ? "刷新统计" : "刷新记录") { Task { await load() } }
                    .buttonStyle(DesktopButton(primary: true)).disabled(loading)
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack {
                Picker("记录类型", selection: $section) {
                    ForEach(LearningSection.allCases, id: \.self) { item in
                        Text(item.rawValue).tag(item)
                    }
                }.labelsHidden().frame(width: 140).disabled(loading)
                if section != .metrics {
                    TextField("搜索词语、拼音、上文或来源", text: $query)
                    Text("\(matches.count) / \(rows.count) 条").foregroundStyle(.secondary)
                } else {
                    Spacer()
                    Button("清空本机统计") {
                        TypingMetricsStore.shared.reset()
                        metricsSnapshot = TypingMetricsStore.shared.snapshot()
                        status = "已清空本机统计。"
                    }.buttonStyle(DesktopButton())
                }
            }
            if section == .metrics {
                metricsDashboard
            } else {
                Table(matches, selection: $selected) {
                    TableColumn("内容") { row in
                        HStack(spacing: 6) {
                            Text(row.text)
                                .foregroundStyle(row.isDemoted ? .secondary : .primary)
                            if row.pinned {
                                Text("置顶")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(DesktopStyle.accent)
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(DesktopStyle.tint, in: RoundedRectangle(cornerRadius: 4))
                            }
                            if row.isDemoted {
                                Text("已降权")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.orange)
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                            }
                        }
                    }.width(min: 110)
                    TableColumn("拼音 / 搭配", value: \.detail).width(min: 100)
                    TableColumn("次数") { row in Text(row.count.map(String.init) ?? "–") }.width(52)
                    TableColumn("权重") { row in Text(row.score.map { String(format: "%.2f", $0) } ?? "–") }.width(60)
                    TableColumn("来源", value: \.source).width(80)
                    TableColumn(section == .blocked ? "到期时间" : "最近记录") { row in
                        Text(row.time?.formatted(date: .numeric, time: .shortened) ?? "–")
                    }.width(145)
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(DesktopStyle.line))
                .overlay {
                    if !loading && matches.isEmpty {
                        Text(query.isEmpty ? "暂无记录" : "没有匹配的记录").foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                Text(status).font(.callout).foregroundStyle(.secondary).lineLimit(3)
                Spacer()
                if section != .metrics, let row = current {
                    if row.section == .word && !row.code.isEmpty {
                        Button(row.pinned ? "取消置顶" : "置顶") {
                            Task { await applyControl(op: row.pinned ? "unpin" : "pin", row: row) }
                        }
                        Button("降权") {
                            Task { await applyControl(op: "demote", row: row) }
                        }
                        Button("恢复默认") {
                            Task { await applyControl(op: "reset", row: row) }
                        }
                    } else if row.canPin {
                        Button("置顶记忆") { pin = true; confirming = true }
                    }
                    if row.section == .context && !row.previous.isEmpty {
                        Button("屏蔽搭配") {
                            Task { await applyControl(op: "block_context", row: row) }
                        }
                    }
                    if let title = row.action {
                        Button(title) { pin = false; confirming = true }
                    }
                }
            }.disabled(loading)
        }
        .padding(20).background(DesktopStyle.background).tint(DesktopStyle.accent)
        .frame(minWidth: 630, idealWidth: 880, minHeight: 420, idealHeight: 600)
        .task(id: section) { query = ""; await load() }
        .onAppear { LearningCenterWindowController.shared.setVisible(true) }
        .onDisappear {
            session.invalidateAndCancel()
            LearningCenterWindowController.shared.setVisible(false)
        }
        .alert("修改主机学习记录", isPresented: $confirming, presenting: current) { row in
            Button("取消", role: .cancel) {}
            Button(pin ? "置顶记忆" : (row.action ?? "确认")) { Task { await change(row, shouldPin: pin) } }
        } message: { row in
            Text(warning(row))
        }
    }

    private var metricsDashboard: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                let columns = [
                    GridItem(.flexible(), spacing: 10),
                    GridItem(.flexible(), spacing: 10),
                    GridItem(.flexible(), spacing: 10)
                ]
                LazyVGrid(columns: columns, spacing: 10) {
                    metricCard(title: "首选命中率", value: formatPercent(metricsSnapshot.top1HitRate),
                               subtitle: "总上屏 \(metricsSnapshot.totalCommits) 次")
                    metricCard(title: "首屏命中率", value: formatPercent(metricsSnapshot.page1HitRate),
                               subtitle: "前 5 候选命中")
                    metricCard(title: "手动改选率", value: formatPercent(metricsSnapshot.manualReselectionRate),
                               subtitle: "非首选翻选比例")
                    metricCard(title: "回删重打率", value: formatPercent(metricsSnapshot.quickDeleteRetypeRate),
                               subtitle: String(format: "每千词 %.1f 次", metricsSnapshot.quickDeletePerThousand))
                    metricCard(title: "简拼召回率", value: formatPercent(metricsSnapshot.initialsRecallRate),
                               subtitle: "声母首字母召回")
                    metricCard(title: "首选稳定度", value: formatPercent(metricsSnapshot.top1StabilityRate),
                               subtitle: "同编码首选一致性")
                    metricCard(title: "误学习率", value: formatPercent(metricsSnapshot.mislearningRate),
                               subtitle: "学习词被改选或屏蔽")
                    metricCard(title: "候选耗时 P50 / P95",
                               value: String(format: "%.1f / %.1f ms", metricsSnapshot.latencyP50Ms, metricsSnapshot.latencyP95Ms),
                               subtitle: "本机重排响应耗时")
                    metricCard(title: "节省按键数", value: "\(metricsSnapshot.savedKeystrokes)",
                               subtitle: "简拼与联想累计节省")
                }

                SettingsCard("分模式表现（全拼 / 简拼 / 混拼）") {
                    VStack(spacing: 8) {
                        HStack {
                            Text("输入模式").frame(width: 80, alignment: .leading)
                            Text("上屏次数").frame(maxWidth: .infinity, alignment: .trailing)
                            Text("首选命中").frame(maxWidth: .infinity, alignment: .trailing)
                            Text("首屏命中").frame(maxWidth: .infinity, alignment: .trailing)
                            Text("手动改选").frame(maxWidth: .infinity, alignment: .trailing)
                            Text("节省按键").frame(maxWidth: .infinity, alignment: .trailing)
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DesktopStyle.muted)
                        Divider()
                        ForEach(InputModeBucket.allCases, id: \.self) { bucket in
                            let stats = metricsSnapshot.byMode[bucket] ?? ModeMetrics()
                            let top1Pct = stats.commits > 0 ? Double(stats.top1Hits) / Double(stats.commits) : 0
                            let page1Pct = stats.commits > 0 ? Double(stats.page1Hits) / Double(stats.commits) : 0
                            HStack {
                                Text(modeTitle(bucket)).frame(width: 80, alignment: .leading)
                                Text("\(stats.commits)").monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
                                Text("\(stats.top1Hits) (\(formatPercent(top1Pct)))").monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
                                Text("\(stats.page1Hits) (\(formatPercent(page1Pct)))").monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
                                Text("\(stats.manualReselections)").monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
                                Text("\(stats.savedKeystrokes)").monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
                            }
                            .font(.callout)
                        }
                    }
                }

                HStack(spacing: 8) {
                    Image(systemName: "lock.shield").foregroundStyle(DesktopStyle.accent)
                    Text("统计仅保留本机聚合数字，不保存原文、完整拼音或应用名称")
                        .font(.callout)
                        .foregroundStyle(DesktopStyle.muted)
                }
                .padding(.horizontal, 4)
            }
            .padding(.vertical, 2)
        }
    }

    private func metricCard(title: String, value: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(DesktopStyle.muted)
            Text(value).font(.system(size: 18, weight: .semibold)).monospacedDigit().foregroundStyle(DesktopStyle.ink)
            Text(subtitle).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.white, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(DesktopStyle.line))
    }

    private func modeTitle(_ bucket: InputModeBucket) -> String {
        switch bucket {
        case .full: return "全拼"
        case .initials: return "简拼"
        case .mixed: return "混拼"
        }
    }

    private func formatPercent(_ value: Double) -> String {
        String(format: "%.1f%%", value * 100.0)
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
        if section == .metrics {
            metricsSnapshot = TypingMetricsStore.shared.snapshot()
            status = notice.isEmpty ? "统计仅保留本机聚合数字，不保存原文、完整拼音或应用名称" : notice
            return
        }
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
                "可返回「词库与学习」立即同步词库。")
        } catch { status = notice + error.localizedDescription }
    }

    @MainActor private func applyControl(op: String, row: LearningCenterRow) async {
        loading = true
        do {
            try await api.control(
                op: op,
                code: op == "block_context" ? "" : row.code,
                text: row.text,
                prevText: op == "block_context" ? row.previous : ""
            )
            await load(notice: "主机已处理。")
        } catch {
            status = error.localizedDescription
            loading = false
        }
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
