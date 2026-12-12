import SwiftUI

struct PlaygroundView: View {
    @ObservedObject var store: ConfigStore
    @State private var sampleInput = "jintian zai macOS shang ceshi yixia TypeFlow"
    @State private var selectedAction: TransformAction = .convert
    @State private var candidates: [String] = []
    @State private var metricsText = ""
    @State private var errorText = ""
    @State private var isRunning = false

    var body: some View {
        CompatibilityView(model: store.config.modelLabel)
        SettingsCard {
            HStack {
                Text("输入文本").font(.system(size: 15, weight: .semibold))
                Spacer()
                Picker("模式", selection: $selectedAction) {
                    ForEach(TransformAction.allCases, id: \.self) { Text($0.title).tag($0) }
                }.labelsHidden().frame(width: 145)
            }
            TextEditor(text: $sampleInput).accessibilityLabel("输入文本")
                .font(.system(size: 14)).frame(height: 125).padding(10)
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(DesktopStyle.line))
            HStack {
                Button(isRunning ? "转换中…" : "运行测试") { runTest() }
                    .buttonStyle(DesktopButton(primary: true))
                    .disabled(isRunning || sampleInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Text(metricsText).monospacedDigit().foregroundStyle(DesktopStyle.muted)
            }
        }
        SettingsCard("模型输出") {
            if !errorText.isEmpty { Text(errorText).foregroundStyle(.red).textSelection(.enabled) }
            if candidates.isEmpty && errorText.isEmpty {
                Text(isRunning ? "正在等待模型响应…" : "运行测试后，候选结果会显示在这里。")
                    .foregroundStyle(DesktopStyle.muted).frame(maxWidth: .infinity, minHeight: 120)
            }
            ForEach(Array(candidates.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("\(index + 1)").foregroundStyle(DesktopStyle.accent).monospacedDigit()
                    Text(item).font(.system(size: 14)).textSelection(.enabled)
                }
            }
        }
    }

    private func runTest() {
        isRunning = true
        candidates = []
        errorText = ""
        metricsText = ""

        let text = sampleInput
        let action = selectedAction
        let cfg = store.config

        Task {
            do {
                let result = try await LLMClient.shared.streamTransform(
                    input: text,
                    action: action,
                    config: cfg
                ) { partials in
                    Task { @MainActor in
                        candidates = partials
                    }
                }
                await MainActor.run {
                    isRunning = false
                    candidates = result.candidates
                    metricsText = "首字 \(result.ttftMs)ms · 总耗时 \(result.totalMs)ms"
                }
            } catch {
                await MainActor.run {
                    isRunning = false
                    errorText = error.localizedDescription
                }
            }
        }
    }
}
