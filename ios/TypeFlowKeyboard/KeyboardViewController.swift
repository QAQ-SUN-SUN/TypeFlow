import SwiftUI
import UIKit

final class KeyboardViewController: UIInputViewController {
    private let viewModel = KeyboardViewModel()
    private var previewDocument: UUID?
    private var preview: (text: String, config: TypeFlowConfig, task: Task<HostStreamResult, Error>)?
    private var hostingController: UIHostingController<KeyboardView>?

    private var privateField: Bool {
        let trait = textDocumentProxy.textContentType
        return textDocumentProxy.isSecureTextEntry == true || trait == .password || trait == .newPassword ||
            trait == .oneTimeCode || trait == .creditCardNumber
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        viewModel.controller = self

        let host = UIHostingController(rootView: KeyboardView(vm: viewModel))
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.backgroundColor = .clear

        addChild(host)
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        host.didMove(toParent: self)
        self.hostingController = host
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        viewModel.refreshConfig()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopPreview()
        viewModel.cancel()
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        if let previewDocument, previewDocument != textDocumentProxy.documentIdentifier { stopPreview() }
    }

    private func stopPreview() {
        preview?.task.cancel()
        preview = nil
        previewDocument = nil
        viewModel.previewEnabled = false
    }

    func togglePreview() {
        if viewModel.previewEnabled {
            stopPreview()
        } else if hasFullAccess && !privateField {
            previewDocument = textDocumentProxy.documentIdentifier
            viewModel.previewEnabled = true
            didEditText()
        }
    }

    func didEditText() {
        if viewModel.activeTask != nil { viewModel.cancel() }
        preview?.task.cancel()
        preview = nil
        let document = textDocumentProxy.documentIdentifier
        guard previewDocument == document, viewModel.previewEnabled else { stopPreview(); return }
        guard hasFullAccess, !privateField, textDocumentProxy.selectedText == nil,
              let segment = grabSegment(for: .convert), (6...128).contains(segment.text.count),
              segment.text.utf8.allSatisfy({ (97...122).contains($0) }) else { return }
        let config = ConfigStore.shared.config
        let task = Task { @MainActor [weak self] in
            try await Task.sleep(nanoseconds: 600_000_000)
            guard let self, self.hasFullAccess, self.textDocumentProxy.documentIdentifier == document,
                  !self.privateField, self.grabSegment(for: .convert)?.text == segment.text,
                  !LocalPrivacyRedactor.isSensitive(text: segment.text, contextHint: self.textDocumentProxy.documentContextBeforeInput ?? "")
            else { throw CancellationError() }
            return try await HostClient.shared.streamTransform(input: segment.text, action: .convert, config: config) { _ in }
        }
        preview = (segment.text, config, task)
    }

    @MainActor
    func triggerTransform(action: TransformAction) {
        guard !privateField else { return }
        guard hasFullAccess else {
            viewModel.barState = .error(message: "请在系统设置中为 TypeFlow 开启「允许完全访问」")
            return
        }

        viewModel.activeTask?.cancel()
        viewModel.refreshConfig()

        guard let grabbed = grabSegment(for: action) else {
            viewModel.barState = .error(message: "未检测到可转换文本，请先输入拼音或选中文字")
            return
        }

        if LocalPrivacyRedactor.isSensitive(text: grabbed.text, contextHint: textDocumentProxy.documentContextBeforeInput ?? "") {
            viewModel.barState = .error(message: "内容受本地隐私保护")
            return
        }
        let config = ConfigStore.shared.config
        let document = textDocumentProxy.documentIdentifier
        let reusable = action == .convert && previewDocument == document && preview?.text == grabbed.text && preview?.config == config ? preview?.task : nil
        if reusable == nil { preview?.task.cancel() }
        preview = nil
        viewModel.barState = .loading(action: action, preview: "")

        viewModel.activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result: HostStreamResult
                if let reusable {
                    result = try await reusable.value
                } else {
                    result = try await HostClient.shared.streamTransform(
                        input: grabbed.text,
                        action: action,
                        config: config
                    ) { partials in
                        let first = partials.first ?? ""
                        Task { @MainActor in
                            guard !Task.isCancelled else { return }
                            self.viewModel.barState = .loading(action: action, preview: first)
                        }
                    }

                }
                guard !Task.isCancelled, self.textDocumentProxy.documentIdentifier == document,
                      self.grabSegment(for: action)?.text == grabbed.text, let primary = result.candidates.first else { return }
                await MainActor.run {
                    self.replaceInDocument(deleteCount: grabbed.deleteCount, newText: primary)
                    self.viewModel.originalText = grabbed.text
                    self.viewModel.currentInsertedLength = primary.count
                    self.viewModel.barState = .ready(
                        candidates: result.candidates,
                        selectedIndex: 0,
                        latencyMs: result.totalMs
                    )
                    self.viewModel.activeTask = nil
                }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run {
                    guard !Task.isCancelled else { return }
                    self.viewModel.activeTask = nil
                    self.viewModel.barState = .error(message: error.localizedDescription)
                }
            }
        }
    }

    @MainActor
    func switchCandidate(to index: Int) {
        guard case .ready(let candidates, let currentIdx, let ms) = viewModel.barState,
              index >= 0 && index < candidates.count,
              index != currentIdx else {
            return
        }

        let chosen = candidates[index]
        replaceInDocument(deleteCount: viewModel.currentInsertedLength, newText: chosen)
        viewModel.currentInsertedLength = chosen.count
        viewModel.barState = .ready(candidates: candidates, selectedIndex: index, latencyMs: ms)
    }

    @MainActor
    func revertActiveReplacement() {
        guard !viewModel.originalText.isEmpty else { return }
        replaceInDocument(deleteCount: viewModel.currentInsertedLength, newText: viewModel.originalText)
        viewModel.originalText = ""
        viewModel.currentInsertedLength = 0
        viewModel.barState = .idle
    }

    private func replaceInDocument(deleteCount: Int, newText: String) {
        for _ in 0..<deleteCount {
            textDocumentProxy.deleteBackward()
        }
        textDocumentProxy.insertText(newText)
    }

    private struct GrabbedSegment {
        let text: String
        let deleteCount: Int
    }

    private func grabSegment(for action: TransformAction) -> GrabbedSegment? {
        // 1. Selected text takes priority (iOS 16+)
        if let selected = textDocumentProxy.selectedText,
           !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // insertText automatically replaces active selection
            return GrabbedSegment(text: selected, deleteCount: 0)
        }

        // 2. Context before cursor
        guard let before = textDocumentProxy.documentContextBeforeInput, !before.isEmpty else {
            return nil
        }

        let lineTail: String
        if let nl = before.lastIndex(where: { $0 == "\n" || $0 == "\r" }) {
            lineTail = String(before[before.index(after: nl)...])
        } else {
            lineTail = before
        }

        if action == .convert {
            if let lastCJK = lineTail.lastIndex(where: { isCJKOrChinesePunct($0) }) {
                let tail = String(lineTail[lineTail.index(after: lastCJK)...])
                if !tail.trimmingCharacters(in: .whitespaces).isEmpty {
                    return GrabbedSegment(text: tail, deleteCount: tail.count)
                }
            }
        }

        guard !lineTail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return GrabbedSegment(text: lineTail, deleteCount: lineTail.count)
    }

    private func isCJKOrChinesePunct(_ ch: Character) -> Bool {
        for scalar in ch.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v) || (0x3000...0x303F).contains(v) || (0xFF00...0xFFEF).contains(v) {
                return true
            }
        }
        return false
    }
}
