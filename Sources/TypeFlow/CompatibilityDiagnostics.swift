import SwiftUI

// IMK only exposes the current input source. Retain flags, never client text or keys.
@MainActor
final class CompatibilityDiagnostics: ObservableObject {
    static let shared = CompatibilityDiagnostics()
    @Published private(set) var remaining: Int?
    @Published private(set) var active = false
    @Published private(set) var composing = false
    @Published private(set) var located = false
    @Published private(set) var committed = false
    private var timer: Task<Void, Never>?

    func start() {
        clear()
        remaining = 60
        let deadline = ProcessInfo.processInfo.systemUptime + 60
        timer = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                let left = max(0, Int(ceil(deadline - ProcessInfo.processInfo.systemUptime)))
                remaining = left
                if left == 0 { break }
            }
        }
    }

    func observe(panel: Bool = false, caret: Bool = false, commit: Bool = false) {
        guard let remaining, remaining > 0 else { return }
        if !active { active = true }
        if panel && !composing { composing = true }
        if caret && !located { located = true }
        if commit && !committed { committed = true }
    }

    func clear() {
        timer?.cancel()
        timer = nil
        remaining = nil
        active = false
        composing = false
        located = false
        committed = false
    }
}

struct CompatibilityView: View {
    @ObservedObject private var probe = CompatibilityDiagnostics.shared
    let model: String

    var body: some View {
        HStack {
            Text(model).foregroundStyle(DesktopStyle.muted).lineLimit(1)
            Spacer()
            Button(probe.remaining == nil ? "启动兼容诊断（60 秒）" : "关闭并清除") {
                if probe.remaining == nil { probe.start() } else { probe.clear() }
            }.disabled(AppEnvironment.preview).help(AppEnvironment.preview ? "从已安装的输入源打开设置后可用" : "观察当前输入法的兼容状态")
        }
        if let remaining = probe.remaining {
            SettingsCard(remaining == 0 ? "诊断结束" : "兼容诊断 · 剩余 \(remaining) 秒") {
                Text("切到目标应用试用 TypeFlow，再回来查看。仅在内存中记录状态，不采集文字、按键或窗口标题。")
                    .foregroundStyle(DesktopStyle.muted)
                LabeledContent("输入法会话", value: probe.active ? "已观测" : "未观测")
                LabeledContent("本地候选窗", value: probe.composing ? "已请求显示" : "未观测")
                LabeledContent("光标定位", value: probe.located ? "已获取" : "未观测")
                LabeledContent("本地上屏", value: probe.committed ? "已请求上屏" : "未观测")
                Text("实际显示和上屏结果请在目标应用内确认。").font(.caption).foregroundStyle(DesktopStyle.muted)
            }
        }
    }
}
