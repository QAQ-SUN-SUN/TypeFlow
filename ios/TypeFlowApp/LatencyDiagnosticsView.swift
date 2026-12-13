import SwiftUI

struct LatencyDiagnosticsView: View {
    @ObservedObject var store: ConfigStore
    @State private var lines: [String] = []
    @State private var task: Task<Void, Never>?

    var body: some View {
        Form {
            Section {
                Text("依次检查「直连」与「系统默认」两条路径的健康状态、模型列表及模型转换首字耗时。明文 HTTP 携带令牌时会自动跳过系统默认代理路径。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                Button {
                    lines = []
                    task = Task { @MainActor in
                        await HostLatencyDiagnostics.run(config: store.config) { lines.append($0) }
                        task = nil
                    }
                } label: {
                    HStack {
                        Text(task == nil ? "一键延迟诊断" : "正在诊断…")
                        Spacer()
                        if task != nil { ProgressView() }
                    }
                }
                .disabled(task != nil)
            } header: {
                Text("网络与转换耗时诊断")
            }

            Section("诊断报告") {
                if lines.isEmpty {
                    Text("点击上方「一键延迟诊断」开始检测。")
                        .foregroundStyle(.secondary)
                } else {
                    Text(lines.joined(separator: "\n"))
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
        }
        .navigationTitle("延迟诊断")
        .onDisappear {
            task?.cancel()
            task = nil
        }
    }
}
