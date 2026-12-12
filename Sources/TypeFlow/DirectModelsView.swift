import SwiftUI

struct DirectModelsView: View {
    @ObservedObject var store: ConfigStore
    @State private var editingID: UUID?
    @State private var showAPIKey = false
    @State private var testStatus: String = ""
    @State private var isTesting = false

    private var selectedIndex: Int? {
        let target = editingID ?? store.config.activeProfileID
        return store.config.profiles.firstIndex(where: { $0.id == target })
    }

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                List(selection: Binding(
                    get: { editingID ?? store.config.activeProfileID },
                    set: { editingID = $0 }
                )) {
                    ForEach(store.config.profiles) { profile in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(profile.name)
                                    .font(.system(size: 13, weight: .medium))
                                    .lineLimit(1)
                                Text(profile.model)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if profile.id == store.config.activeProfileID {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(DesktopStyle.accent)
                            }
                        }
                        .tag(profile.id)
                        .padding(.vertical, 2)
                    }
                }
                .listStyle(.bordered).frame(minHeight: 205)

                HStack {
                    Button {
                        let newProfile = ModelProfile(
                            name: "自定义模型",
                            provider: .openAICompatible,
                            baseURL: "https://api.openai.com/v1",
                            apiKey: "",
                            model: "gpt-4o-mini",
                            temperature: 0.1
                        )
                        store.config.profiles.append(newProfile)
                        editingID = newProfile.id
                    } label: {
                        Image(systemName: "plus")
                    }

                    Button {
                        guard store.config.profiles.count > 1, let idx = selectedIndex else { return }
                        let removedID = store.config.profiles[idx].id
                        store.config.profiles.remove(at: idx)
                        if store.config.activeProfileID == removedID {
                            store.config.activeProfileID = store.config.profiles[0].id
                        }
                        editingID = store.config.activeProfileID
                    } label: {
                        Image(systemName: "minus")
                    }
                    .disabled(store.config.profiles.count <= 1)

                    Spacer()
                }
            }
            .frame(width: 166)

            if let idx = selectedIndex {
                let profileBinding = $store.config.profiles[idx]
                VStack(alignment: .leading, spacing: 12) {
                    Form {
                        TextField("配置名称", text: profileBinding.name)
                        Picker("接口协议", selection: profileBinding.provider) {
                            ForEach(LLMProviderKind.allCases) { kind in
                                Text(kind == .openAICompatible ? "OpenAI 兼容" : "Gemini 原生 API").tag(kind)
                            }
                        }
                        TextField("Base URL", text: profileBinding.baseURL)
                            .font(.system(size: 12, design: .monospaced))
                        TextField("Model ID", text: profileBinding.model)
                            .font(.system(size: 12, design: .monospaced))

                        HStack {
                            if showAPIKey {
                                TextField("API Key", text: profileBinding.apiKey)
                                    .font(.system(size: 12, design: .monospaced))
                            } else {
                                SecureField("API Key", text: profileBinding.apiKey)
                                    .font(.system(size: 12, design: .monospaced))
                            }
                            Button(showAPIKey ? "隐藏" : "显示") {
                                showAPIKey.toggle()
                            }
                            .controlSize(.small)
                        }

                        HStack {
                            Text("Temperature: \(String(format: "%.2f", store.config.profiles[idx].temperature))")
                            Slider(value: profileBinding.temperature, in: 0...1, step: 0.05)
                        }
                    }
                    .formStyle(.columns)
                    .onChange(of: editingID) { showAPIKey = false; testStatus = "" }

                    HStack(spacing: 10) {
                        Button("设为当前激活模型") {
                            store.selectProfile(id: store.config.profiles[idx].id)
                        }
                        .buttonStyle(DesktopButton(primary: true))
                        .disabled(store.config.profiles[idx].id == store.config.activeProfileID)

                        Button(isTesting ? "测试中…" : "测试连通性") {
                            runQuickTest(profileID: store.config.profiles[idx].id)
                        }
                        .disabled(isTesting)

                        Spacer()
                    }

                    if !testStatus.isEmpty {
                        Text(testStatus)
                            .font(.system(size: 12))
                            .foregroundStyle(testStatus.hasPrefix("成功") ? .green : .orange)
                            .textSelection(.enabled)
                    }

                    Spacer()
                }
            }
        }
    }

    private func runQuickTest(profileID: UUID) {
        isTesting = true
        testStatus = ""
        var testConfig = store.config
        testConfig.useHostServer = false
        testConfig.activeProfileID = profileID

        Task {
            do {
                let res = try await LLMClient.shared.streamTransform(
                    input: "nihao, ceshi yixia TypeFlow",
                    action: .convert,
                    config: testConfig
                ) { _ in }
                await MainActor.run {
                    isTesting = false
                    testStatus = "成功 (\(res.totalMs)ms, 首字 \(res.ttftMs)ms)：\(res.candidates.first ?? "")"
                }
            } catch {
                await MainActor.run {
                    isTesting = false
                    testStatus = "失败：\(error.localizedDescription)"
                }
            }
        }
    }
}
