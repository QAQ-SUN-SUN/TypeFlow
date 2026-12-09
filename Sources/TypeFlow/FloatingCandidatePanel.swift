import AppKit
import SwiftUI

public enum CandidateHUDState: Equatable {
    case hidden
    case composing(
        preedit: String,
        candidates: [RimeCandidateItem],
        highlightedIndex: Int,
        pageNo: Int,
        isLastPage: Bool,
        isAsciiMode: Bool
    )
    case loading(action: TransformAction, preview: String)
    case ready(action: TransformAction, candidates: [String], selectedIndex: Int, latencyMs: Int?)
    case error(message: String)
}

@MainActor
public final class CandidateHUDModel: ObservableObject {
    @Published public var state: CandidateHUDState = .hidden
    public var onSelectCandidate: ((Int) -> Void)?
    public var onRevert: (() -> Void)?
}

private struct CandidateHUDView: View {
    @ObservedObject var model: CandidateHUDModel

    var body: some View {
        Group {
            switch model.state {
            case .hidden:
                EmptyView()

            case .composing(let preedit, let candidates, let highlightedIndex, let pageNo, let isLastPage, let isAsciiMode):
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(preedit)
                            .font(.system(size: 13, weight: .medium, design: .monospaced))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Spacer(minLength: 8)

                        Text(isAsciiMode ? "En" : "中")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                Capsule().fill(Color.primary.opacity(0.08))
                            )
                    }
                    .padding(.horizontal, 6)

                    if !candidates.isEmpty {
                        Divider().opacity(0.35)
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(candidates.enumerated()), id: \.offset) { index, item in
                                Button {
                                    model.onSelectCandidate?(index)
                                } label: {
                                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                                        Text("\(index + 1)")
                                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                                            .foregroundStyle(index == highlightedIndex ? Color.white : Color.secondary)
                                            .frame(width: 16, height: 16)
                                            .background(
                                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                                    .fill(index == highlightedIndex ? Color.accentColor : Color.primary.opacity(0.08))
                                            )

                                        Text(item.text)
                                            .font(.system(size: 13.5, weight: index == highlightedIndex ? .medium : .regular))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)

                                        if !item.comment.isEmpty {
                                            Text(item.comment)
                                                .font(.system(size: 11))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }

                                        Spacer(minLength: 4)
                                    }
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 4)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .fill(index == highlightedIndex ? Color.accentColor.opacity(0.14) : Color.clear)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        if pageNo > 0 || !isLastPage {
                            HStack {
                                Text("第 \(pageNo + 1) 页")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.tertiary)
                                Spacer()
                                Text("- / = 翻页")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 6)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 7)
                .frame(minWidth: 200, maxWidth: 420, alignment: .leading)

            case .loading(let action, let preview):
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.75)
                        Text(action.title)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 12)
                        Text("Esc 取消")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }

                    if !preview.isEmpty {
                        Text(preview)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(minWidth: 200, maxWidth: 420, alignment: .leading)

            case .ready(_, let candidates, let selectedIndex, let latencyMs):
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(candidates.enumerated()), id: \.offset) { index, candidate in
                        Button {
                            model.onSelectCandidate?(index)
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text("\(index + 1)")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(index == selectedIndex ? Color.white : Color.secondary)
                                    .frame(width: 16, height: 16)
                                    .background(
                                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                                            .fill(index == selectedIndex ? Color.accentColor : Color.primary.opacity(0.08))
                                    )

                                Text(candidate)
                                    .font(.system(size: 13.5, weight: index == selectedIndex ? .medium : .regular))
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)

                                Spacer(minLength: 4)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(index == selectedIndex ? Color.accentColor.opacity(0.14) : Color.clear)
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    Divider()
                        .opacity(0.4)
                        .padding(.vertical, 2)

                    HStack(spacing: 8) {
                        if candidates.count > 1 {
                            Text("1-\(candidates.count) 切换")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                        Button {
                            model.onRevert?()
                        } label: {
                            Text("Esc 还原原文")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)

                        Spacer(minLength: 8)

                        if let ms = latencyMs {
                            Text("\(ms)ms")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.horizontal, 4)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 7)
                .frame(minWidth: 220, maxWidth: 440, alignment: .leading)

            case .error(let message):
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.system(size: 12))
                    Text(message)
                        .font(.system(size: 12))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(minWidth: 200, maxWidth: 380, alignment: .leading)
            }
        }
        .background(VisualEffectBackground())
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
        )
    }
}

private struct VisualEffectBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

@MainActor
public final class FloatingCandidatePanel {
    public static let shared = FloatingCandidatePanel()

    public let model = CandidateHUDModel()
    private let panel: NSPanel
    private let hostingView: NSHostingView<CandidateHUDView>
    private var autoHideTask: Task<Void, Never>?

    private init() {
        let contentView = CandidateHUDView(model: model)
        self.hostingView = NSHostingView(rootView: contentView)

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 260, height: 60),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.ignoresMouseEvents = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = hostingView
        self.panel = panel
    }

    public var isVisible: Bool {
        panel.isVisible && model.state != .hidden
    }

    public func show(
        state: CandidateHUDState,
        near cursorRect: NSRect,
        autoHideAfter seconds: Double? = nil
    ) {
        autoHideTask?.cancel()
        model.state = state

        if state == .hidden {
            panel.orderOut(nil)
            return
        }

        hostingView.layoutSubtreeIfNeeded()
        let fittingSize = hostingView.fittingSize
        let width = max(210, min(fittingSize.width, 450))
        let height = max(38, min(fittingSize.height, 260))

        let origin = calculateOrigin(cursorRect: cursorRect, panelSize: NSSize(width: width, height: height))
        panel.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)), display: true)
        panel.orderFrontRegardless()

        if let seconds, seconds > 0 {
            autoHideTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.hide()
            }
        }
    }

    public func hide() {
        autoHideTask?.cancel()
        model.state = .hidden
        panel.orderOut(nil)
    }

    private func calculateOrigin(cursorRect: NSRect, panelSize: NSSize) -> NSPoint {
        let anchor: NSRect
        if cursorRect.origin == .zero && cursorRect.size == .zero {
            let mouse = NSEvent.mouseLocation
            anchor = NSRect(x: mouse.x, y: mouse.y, width: 1, height: 18)
        } else {
            anchor = cursorRect
        }

        let screen = NSScreen.screens.first(where: { $0.frame.contains(anchor.origin) }) ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        var x = anchor.minX
        if x + panelSize.width > visible.maxX - 8 {
            x = visible.maxX - panelSize.width - 8
        }
        if x < visible.minX + 8 {
            x = visible.minX + 8
        }

        // Prefer below the caret; flip above if not enough room
        let belowY = anchor.minY - panelSize.height - 6
        let aboveY = anchor.maxY + 6
        let y: CGFloat
        if belowY >= visible.minY + 8 {
            y = belowY
        } else if aboveY + panelSize.height <= visible.maxY - 8 {
            y = aboveY
        } else {
            y = max(visible.minY + 8, min(belowY, visible.maxY - panelSize.height - 8))
        }

        return NSPoint(x: x, y: y)
    }
}
