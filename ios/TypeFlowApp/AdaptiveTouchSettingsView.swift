import SwiftUI

struct AdaptiveTouchSettingsView: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var store: ConfigStore
    @State private var snapshot: AdaptiveTouchSnapshot = AdaptiveHitTargetEngine.shared.snapshot()
    @State private var showResetConfirm = false
    @State private var resetFailed = false

    private let qwertyRows: [[Character]] = [
        Array("qwertyuiop"),
        Array("asdfghjkl"),
        Array("zxcvbnm")
    ]

    var body: some View {
        Form {
            Section {
                Toggle("智能动态热区（26 键盲打容错）", isOn: $store.config.enableAdaptiveHitTarget)
                Toggle("热区调试可视化叠层", isOn: $store.config.enableAdaptiveHitTargetDebugOverlay)
                    .disabled(!store.config.enableAdaptiveHitTarget)
            } header: {
                Text("开关")
            } footer: {
                Text("仅在 26 键字母页的普通输入态生效；密码框、验证码框、Shift/CapsLock 大写及九宫格自动禁用。校准数据仅保存在本机，不会跨端同步。")
            }

            if store.isUsingAppGroup {
                calibrationSections
            } else {
                Section("自签独立模式") {
                    Text("主 App 无法读取键盘的校准数据。请在 TypeFlow 键盘顶部长按「导入」查看统计或重置校准。")
                    Text("修改开关后，请返回主页面，在「自签安装兼容」中复制配置 JSON，再到键盘顶部轻点「导入」使设置生效。")
                    Text(tuningHint)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("动态热区与触控校准")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { refreshSnapshot() }
        .onChange(of: scenePhase) { phase in
            if phase == .active { refreshSnapshot() }
        }
        .alert("确认重置触控校准？", isPresented: $showResetConfirm) {
            Button("取消", role: .cancel) {}
            Button("重置", role: .destructive) {
                resetFailed = !AdaptiveHitTargetEngine.shared.resetCalibration()
                refreshSnapshot()
            }
        } message: {
            Text("将清空本机所有宽度的触控偏移统计与自动调节参数，恢复至默认出厂配置。")
        }
        .alert("重置未完成，请稍后重试", isPresented: $resetFailed) {
            Button("好", role: .cancel) {}
        }
    }

    private var tuningHint: String {
        "未修改直接上屏的字母可用于学习落点。每个键盘宽度分桶至少累计 \(AdaptiveHitTargetEngine.minWindowForTuning) 个边界事件（救援、反悔或漏救）后才会评估调参，普通样本增加时参数可能仍为默认值。"
    }

    @ViewBuilder private var calibrationSections: some View {
        Section {
            LabeledContent("当前宽度分桶", value: "\(snapshot.canvasWidthBucket) pt")
            LabeledContent("语言权重系数 (λ)", value: String(format: "%.2f", snapshot.lambdaBase))
            LabeledContent("中心安全核 (Anchor)", value: String(format: "%.0f%%", snapshot.anchorRatio * 100))
            LabeledContent("边缘最大扩张", value: String(format: "%.0f%%", snapshot.maxShiftRatio * 100))
        } header: {
            Text("自动调节参数（快退慢进闭环）")
        } footer: {
            Text(tuningHint + "反悔率超过 5% 时可降低干预，低于 2% 且漏救率超过 6% 时可提高干预。")
        }

        Section("闭环统计") {
            LabeledContent("干净确认样本数", value: "\(snapshot.cleanSampleCount)")
            LabeledContent("有效边缘救援", value: "\(snapshot.confirmedRescueCount)")
            LabeledContent("抢键反悔次数", value: "\(snapshot.overrideUndoCount)")
            LabeledContent("边缘漏救归因", value: "\(snapshot.missedRescueCount)")
            LabeledContent("近期窗口反悔率") {
                Text(snapshot.windowEventCount > 0
                     ? String(format: "%.1f%% (%d 事件)", snapshot.undoRate * 100, snapshot.windowEventCount)
                     : "暂无窗口样本")
                    .foregroundStyle(snapshot.undoRate > 0.05 ? .orange : .secondary)
            }
        }

        Section {
            AdaptiveKeyOffsetCanvas(rows: qwertyRows, keys: snapshot.keys)
                .frame(height: 156)
                .padding(.vertical, 4)
        } header: {
            Text("26 键偏移矢量预览")
        } footer: {
            Text("圆点表示几何键中心，蓝线箭头指向本机 MAP 学习后的实际高频落点偏移方向（放大 3 倍显示以便观察）。")
        }

        Section("6 区域聚类偏移均值与标准差") {
            ForEach(snapshot.clusters) { cluster in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(cluster.id.title)
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Text("\(cluster.sampleCount) 样本")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text(String(
                        format: "偏移 μ=(%+.2f, %+.2f) pt · 离散 σ=(%.2f, %.2f) pt",
                        cluster.meanX, cluster.meanY, cluster.stdX, cluster.stdY
                    ))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }
        }

        Section {
            Button {
                refreshSnapshot()
            } label: {
                Label("刷新本机校准统计", systemImage: "arrow.clockwise")
            }

            Button(role: .destructive) {
                showResetConfirm = true
            } label: {
                Label("一键重置本机触控校准", systemImage: "trash")
            }
        }
    }

    private func refreshSnapshot() {
        guard store.isUsingAppGroup else { return }
        snapshot = AdaptiveHitTargetEngine.shared.snapshot()
    }
}

private struct AdaptiveKeyOffsetCanvas: View {
    let rows: [[Character]]
    let keys: [AdaptiveKeySnapshot]

    var body: some View {
        let lookup = Dictionary(uniqueKeysWithValues: keys.map { ($0.char, $0) })
        Canvas { context, size in
            let rowCount = rows.count
            guard rowCount == 3, size.width > 40, size.height > 40 else { return }

            let hGap: CGFloat = 4
            let vGap: CGFloat = 6
            let keyW = (size.width - hGap * 9) / 10.0
            let keyH = (size.height - vGap * 2) / 3.0

            for (rIdx, row) in rows.enumerated() {
                let rowWidth = CGFloat(row.count) * keyW + CGFloat(max(0, row.count - 1)) * hGap
                let startX = (size.width - rowWidth) * 0.5
                let y = CGFloat(rIdx) * (keyH + vGap)

                for (cIdx, ch) in row.enumerated() {
                    let x = startX + CGFloat(cIdx) * (keyW + hGap)
                    let rect = CGRect(x: x, y: y, width: keyW, height: keyH)
                    let bgPath = Path(roundedRect: rect, cornerRadius: 5)
                    context.fill(bgPath, with: .color(Color(.secondarySystemBackground)))
                    context.stroke(bgPath, with: .color(Color.secondary.opacity(0.28)), lineWidth: 0.7)

                    let center = CGPoint(x: rect.midX, y: rect.midY)
                    let label = Text(String(ch).uppercased())
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundColor(.secondary)
                    context.draw(label, at: CGPoint(x: rect.minX + 7, y: rect.minY + 8))

                    // Geometric center dot
                    let dotRect = CGRect(x: center.x - 1.5, y: center.y - 1.5, width: 3, height: 3)
                    context.fill(Path(ellipseIn: dotRect), with: .color(.secondary.opacity(0.6)))

                    if let stat = lookup[ch] {
                        let scale: CGFloat = 3.0
                        let maxDx = keyW * 0.42
                        let maxDy = keyH * 0.42
                        let vx = min(max(CGFloat(stat.meanX) * scale, -maxDx), maxDx)
                        let vy = min(max(CGFloat(stat.meanY) * scale, -maxDy), maxDy)
                        if hypot(vx, vy) > 0.3 {
                            let target = CGPoint(x: center.x + vx, y: center.y + vy)
                            var line = Path()
                            line.move(to: center)
                            line.addLine(to: target)
                            context.stroke(line, with: .color(.blue), lineWidth: 1.6)

                            let tipRect = CGRect(x: target.x - 2.3, y: target.y - 2.3, width: 4.6, height: 4.6)
                            context.fill(Path(ellipseIn: tipRect), with: .color(.blue))
                        }
                    }
                }
            }
        }
    }
}
