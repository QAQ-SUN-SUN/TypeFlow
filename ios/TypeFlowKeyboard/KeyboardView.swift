import SwiftUI
import UIKit

@MainActor
final class KeyboardViewModel: ObservableObject {
    enum BarState: Equatable {
        case idle
        case loading(action: TransformAction, preview: String)
        case ready(candidates: [String], selectedIndex: Int, latencyMs: Int)
        case error(message: String)
    }

    @Published var barState: BarState = .idle
    @Published var previewEnabled = false
    @Published var isShifted: Bool = false
    @Published var isSymbolsPage: Bool = false
    @Published var activeModelName: String = ConfigStore.shared.config.activeProfileDisplayName
    @Published var isUsingAppGroup: Bool = ConfigStore.shared.isUsingAppGroup

    var originalText: String = ""
    var currentInsertedLength: Int = 0
    var activeTask: Task<Void, Never>?

    weak var controller: KeyboardViewController?

    func refreshConfig() {
        ConfigStore.shared.reload()
        activeModelName = ConfigStore.shared.config.activeProfileDisplayName
        isUsingAppGroup = ConfigStore.shared.isUsingAppGroup
    }

    func cycleModel() {
        let profiles = ConfigStore.shared.config.cachedProfiles
        guard !profiles.isEmpty else {
            barState = .error(message: "请先在 TypeFlow 主 App 拉取主机模型")
            return
        }
        let currentID = ConfigStore.shared.config.selectedProfileID
        let nextIndex: Int
        if let idx = profiles.firstIndex(where: { $0.id == currentID }) {
            nextIndex = (idx + 1) % profiles.count
        } else {
            nextIndex = 0
        }
        ConfigStore.shared.config.selectedProfileID = profiles[nextIndex].id
        activeModelName = profiles[nextIndex].name
        haptic(.light)
    }

    func importConfigFromPasteboard() {
        guard let str = UIPasteboard.general.string, !str.isEmpty else {
            barState = .error(message: "剪贴板为空，请先在主 App 复制配置 JSON")
            return
        }
        if ConfigStore.shared.importJSON(str) {
            refreshConfig()
            barState = .error(message: "已导入主机配置（\(activeModelName)）")
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                if case .error(let msg) = self?.barState, msg.hasPrefix("已导入") {
                    self?.barState = .idle
                }
            }
        } else {
            barState = .error(message: "剪贴板不是有效的 TypeFlow 配置 JSON")
        }
    }

    func trigger(_ action: TransformAction) {
        haptic(.medium)
        controller?.triggerTransform(action: action)
    }

    func selectCandidate(_ index: Int) {
        haptic(.light)
        controller?.switchCandidate(to: index)
    }

    func revert() {
        haptic(.light)
        controller?.revertActiveReplacement()
    }

    func cancel() {
        activeTask?.cancel()
        activeTask = nil
        barState = .idle
    }

    func insertCharacter(_ text: String) {
        haptic(.light)
        if case .ready = barState {
            barState = .idle
        }
        controller?.textDocumentProxy.insertText(text)
        controller?.didEditText()
        if isShifted && !isSymbolsPage {
            isShifted = false
        }
    }

    func deleteBackward() {
        haptic(.light)
        if case .ready = barState {
            barState = .idle
        }
        controller?.textDocumentProxy.deleteBackward()
        controller?.didEditText()
    }

    func nextKeyboard() {
        controller?.advanceToNextInputMode()
    }

    func haptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        guard ConfigStore.shared.config.enableHaptics else { return }
        let gen = UIImpactFeedbackGenerator(style: style)
        gen.impactOccurred()
    }
}

struct KeyboardView: View {
    @ObservedObject var vm: KeyboardViewModel

    private let row1 = ["q","w","e","r","t","y","u","i","o","p"]
    private let row2 = ["a","s","d","f","g","h","j","k","l"]
    private let row3 = ["z","x","c","v","b","n","m"]

    private let sym1 = ["1","2","3","4","5","6","7","8","9","0"]
    private let sym2 = ["-","/",":",";","(",")","$","&","@","\""]
    private let sym3 = [".",",","?","!","'","_","#"]

    var body: some View {
        VStack(spacing: 6) {
            topBar
                .frame(height: 38)
                .padding(.horizontal, 6)

            if vm.isSymbolsPage {
                keyRow(sym1)
                keyRow(sym2)
                thirdRow(keys: sym3, isSymbols: true)
            } else {
                keyRow(row1.map { vm.isShifted ? $0.uppercased() : $0 })
                keyRow(row2.map { vm.isShifted ? $0.uppercased() : $0 })
                    .padding(.horizontal, 14)
                thirdRow(keys: row3.map { vm.isShifted ? $0.uppercased() : $0 }, isSymbols: false)
            }

            bottomRow
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 4)
        .background(Color(.systemGray5))
    }

    @ViewBuilder
    private var topBar: some View {
        switch vm.barState {
        case .idle:
            HStack(spacing: 6) {
                actionPill("转", tint: .blue) { vm.trigger(.convert) }
                actionPill("润", tint: .purple) { vm.trigger(.polish) }
                actionPill("译", tint: .teal) { vm.trigger(.translate) }

                Button("预计算") { vm.controller?.togglePreview() }
                    .font(.system(size: 11))
                    .foregroundStyle(vm.previewEnabled ? Color.blue : Color.secondary)
                    .accessibilityLabel(vm.previewEnabled ? "关闭本文档的主机预计算" : "开启本文档的主机预计算")

                Spacer(minLength: 4)

                Button {
                    vm.cycleModel()
                } label: {
                    Text(vm.activeModelName)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color(.secondarySystemBackground))
                        .clipShape(Capsule())
                }
                .foregroundStyle(.secondary)

                if !vm.isUsingAppGroup {
                    Button {
                        vm.importConfigFromPasteboard()
                    } label: {
                        Text("导入")
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 5)
                            .background(Color.orange.opacity(0.18))
                            .foregroundStyle(.orange)
                            .clipShape(Capsule())
                    }
                }
            }

        case .loading(let action, let preview):
            HStack(spacing: 8) {
                ProgressView()
                    .scaleEffect(0.8)
                Text(preview.isEmpty ? "\(action.title)中…" : preview)
                    .font(.system(size: 13))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("取消") { vm.cancel() }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 8))

        case .ready(let candidates, let selectedIndex, let latencyMs):
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(candidates.enumerated()), id: \.offset) { idx, text in
                            Button {
                                vm.selectCandidate(idx)
                            } label: {
                                HStack(spacing: 4) {
                                    Text("\(idx + 1)")
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .foregroundStyle(idx == selectedIndex ? .white : .secondary)
                                        .frame(width: 15, height: 15)
                                        .background(idx == selectedIndex ? Color.blue : Color.primary.opacity(0.1))
                                        .clipShape(RoundedRectangle(cornerRadius: 4))
                                    Text(text)
                                        .font(.system(size: 13, weight: idx == selectedIndex ? .semibold : .regular))
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(idx == selectedIndex ? Color.blue.opacity(0.16) : Color(.secondarySystemBackground))
                                .clipShape(RoundedRectangle(cornerRadius: 7))
                            }
                            .foregroundStyle(.primary)
                        }
                    }
                }

                Button("还原") { vm.revert() }
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 5)
                    .background(Color(.secondarySystemBackground))
                    .clipShape(Capsule())
                    .foregroundStyle(.secondary)

                Text("\(latencyMs)ms")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }

        case .error(let message):
            HStack(spacing: 6) {
                Text(message)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("关闭") { vm.barState = .idle }
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }

    private func actionPill(_ title: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(tint)
                .clipShape(Capsule())
        }
    }

    private func keyRow(_ keys: [String]) -> some View {
        HStack(spacing: 5) {
            ForEach(keys, id: \.self) { key in
                Button {
                    vm.insertCharacter(key)
                } label: {
                    Text(key)
                        .font(.system(size: 19))
                        .frame(maxWidth: .infinity)
                        .frame(height: 42)
                        .background(Color(.systemBackground))
                        .foregroundStyle(.primary)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .shadow(color: .black.opacity(0.12), radius: 0.5, y: 1)
                }
            }
        }
    }

    private func thirdRow(keys: [String], isSymbols: Bool) -> some View {
        HStack(spacing: 5) {
            Button {
                if !isSymbols {
                    vm.isShifted.toggle()
                    vm.haptic(.light)
                }
            } label: {
                Image(systemName: isSymbols ? "number" : (vm.isShifted ? "shift.fill" : "shift"))
                    .font(.system(size: 16, weight: .medium))
                    .frame(width: 42, height: 42)
                    .background(vm.isShifted && !isSymbols ? Color(.systemBackground) : Color(.systemGray3))
                    .foregroundStyle(.primary)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }

            ForEach(keys, id: \.self) { key in
                Button {
                    vm.insertCharacter(key)
                } label: {
                    Text(key)
                        .font(.system(size: 19))
                        .frame(maxWidth: .infinity)
                        .frame(height: 42)
                        .background(Color(.systemBackground))
                        .foregroundStyle(.primary)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .shadow(color: .black.opacity(0.12), radius: 0.5, y: 1)
                }
            }

            Button {
                vm.deleteBackward()
            } label: {
                Image(systemName: "delete.left")
                    .font(.system(size: 16, weight: .medium))
                    .frame(width: 42, height: 42)
                    .background(Color(.systemGray3))
                    .foregroundStyle(.primary)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
        }
    }

    private var bottomRow: some View {
        HStack(spacing: 6) {
            Button {
                vm.isSymbolsPage.toggle()
                vm.haptic(.light)
            } label: {
                Text(vm.isSymbolsPage ? "ABC" : "123")
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 46, height: 42)
                    .background(Color(.systemGray3))
                    .foregroundStyle(.primary)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }

            Button {
                vm.nextKeyboard()
            } label: {
                Image(systemName: "globe")
                    .font(.system(size: 17))
                    .frame(width: 40, height: 42)
                    .background(Color(.systemGray3))
                    .foregroundStyle(.primary)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }

            Button {
                vm.insertCharacter(" ")
            } label: {
                Text("空格")
                    .font(.system(size: 14))
                    .frame(maxWidth: .infinity)
                    .frame(height: 42)
                    .background(Color(.systemBackground))
                    .foregroundStyle(.secondary)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .shadow(color: .black.opacity(0.12), radius: 0.5, y: 1)
            }

            Button {
                vm.trigger(.convert)
            } label: {
                Text("AI 转")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 58, height: 42)
                    .background(Color.blue)
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }

            Button {
                vm.insertCharacter("\n")
            } label: {
                Text("换行")
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 54, height: 42)
                    .background(Color(.systemGray3))
                    .foregroundStyle(.primary)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
        }
    }
}
