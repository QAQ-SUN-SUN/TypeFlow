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
    case english([String])
    case predictions(anchor: String, candidates: [String])
    case loading(action: TransformAction, preview: String)
    case ready(action: TransformAction, candidates: [String], selectedIndex: Int, latencyMs: Int?)
    case error(message: String)
    case modeIndicator(isAsciiMode: Bool)
}

public enum CandidateControlAction: Equatable {
    case pin, unpin, demote, resetDefault, blockContext, blockCode, blockWord
}

@MainActor
public final class CandidateHUDModel: ObservableObject {
    @Published public var state: CandidateHUDState = .hidden
    public var onSelectCandidate: ((Int) -> Void)?
    public var onRevert: (() -> Void)?
    public var onControlCandidate: ((Int, CandidateControlAction) -> Void)?
    public var isCandidatePinned: ((Int) -> Bool)?
    public var hasContextForControl: Bool = false
}

// Wrap complete choices, preserving display indices and the rerank mapping.
struct CandidateRows: Layout {
    static func positions(_ sizes: [CGSize], limit: CGFloat) -> ([CGPoint], CGSize) {
        var origins = [CGPoint]()
        var x: CGFloat = 0, y: CGFloat = 0, height: CGFloat = 0, width: CGFloat = 0
        for size in sizes {
            let itemWidth = min(limit, ceil(size.width))
            if x > 0 && x + itemWidth > limit {
                y += height + 2
                x = 0
                height = 0
            }
            origins.append(.init(x: x, y: y))
            x += itemWidth
            height = max(height, ceil(size.height))
            width = max(width, x)
        }
        return (origins, CGSize(width: width, height: y + height))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        Self.positions(subviews.map { $0.sizeThatFits(.unspecified) }, limit: min(440, proposal.width ?? 440)).1
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let origins = Self.positions(sizes, limit: min(440, bounds.width)).0
        for i in subviews.indices {
            subviews[i].place(at: CGPoint(x: bounds.minX + origins[i].x, y: bounds.minY + origins[i].y),
                              proposal: .init(width: min(ceil(sizes[i].width), bounds.width), height: ceil(sizes[i].height)))
        }
    }
}

private struct CandidateChoice: View {
    let index: Int
    let text: String
    let comment: String
    let selected: Bool
    let wide: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(index + 1)").monospacedDigit().font(.system(size: 12))
                    .foregroundStyle(selected ? .white : Color(rgb: 0xC2C6DE))
                Text(text).fontWeight(selected ? .semibold : .regular).lineLimit(wide ? 2 : 1)
                    .multilineTextAlignment(.leading).layoutPriority(1)
                if !comment.isEmpty { Text(comment).font(.caption).opacity(0.78).lineLimit(1) }
                if wide { Spacer(minLength: 0) }
            }
            .padding(.horizontal, 7).padding(.vertical, 5)
            .contentShape(Rectangle())
            .background(selected ? Color(rgb: 0x6154D9) : hovered ? Color(rgb: 0x393C55) : .clear,
                        in: RoundedRectangle(cornerRadius: 7))
        }.buttonStyle(.plain).onHover { hovered = $0 }.accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct CandidateHUDView: View {
    @ObservedObject var model: CandidateHUDModel
    private let meta = Color(rgb: 0xC2C6DE)

    var body: some View {
        content
            .font(.system(size: 14)).foregroundStyle(Color(rgb: 0xF8F9FF))
            .background(Color(rgb: 0x202238).opacity(0.98))
            .clipShape(RoundedRectangle(cornerRadius: 13))
            .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(Color(rgb: 0x424761)))
            .fixedSize()
    }

    @ViewBuilder private var content: some View {
        switch model.state {
        case .hidden: EmptyView()
        case .composing(let preedit, let candidates, let selected, let page, let last, let ascii):
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 9) {
                    Text(preedit).font(.system(size: 15, weight: .semibold)).foregroundStyle(Color(rgb: 0xD0C9FF))
                        .lineLimit(1).truncationMode(.head)
                    Spacer(minLength: 4)
                    if page > 0 || !last { Text("第 \(page + 1) 页").font(.caption).foregroundStyle(meta).fixedSize() }
                    Text(ascii ? "En" : "中").font(.caption).padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color(rgb: 0x424565), in: RoundedRectangle(cornerRadius: 5)).fixedSize()
                }.padding(.horizontal, 4).padding(.vertical, 2)
                if !candidates.isEmpty {
                    Rectangle().fill(.white.opacity(0.15)).frame(height: 1)
                    CandidateRows {
                        ForEach(Array(candidates.enumerated()), id: \.offset) { i, item in
                            CandidateChoice(index: i, text: item.text, comment: item.comment,
                                            selected: i == selected, wide: false) { model.onSelectCandidate?(i) }
                                .contextMenu {
                                    if model.isCandidatePinned?(i) == true {
                                        Button("取消此编码置顶") { model.onControlCandidate?(i, .unpin) }
                                    } else {
                                        Button("固定此编码首位") { model.onControlCandidate?(i, .pin) }
                                    }
                                    Button("降低优先级") { model.onControlCandidate?(i, .demote) }
                                    Button("恢复默认词频") { model.onControlCandidate?(i, .resetDefault) }
                                    if model.hasContextForControl {
                                        Button("不再推荐此搭配") { model.onControlCandidate?(i, .blockContext) }
                                    }
                                    Divider()
                                    Button("屏蔽此编码") { model.onControlCandidate?(i, .blockCode) }
                                    Button("屏蔽整词") { model.onControlCandidate?(i, .blockWord) }
                                }
                        }
                    }
                }
            }.frame(minWidth: 214, maxWidth: 440, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 8)
        case .english(let words):
            CandidateRows {
                ForEach(Array(words.enumerated()), id: \.offset) { index, word in
                    Button(index == 0 ? "⇥ " + word : word) { model.onSelectCandidate?(index) }
                        .buttonStyle(.plain).padding(6)
                }
            }.frame(maxWidth: 440, alignment: .leading).padding(5)
        case .predictions(let anchor, let candidates):
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text("联想 · \(anchor)").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color(rgb: 0xD0C9FF))
                        .lineLimit(1).truncationMode(.head)
                    Spacer(minLength: 4)
                }.padding(.horizontal, 4).padding(.vertical, 1)
                if !candidates.isEmpty {
                    Rectangle().fill(.white.opacity(0.15)).frame(height: 1)
                    CandidateRows {
                        ForEach(Array(candidates.enumerated()), id: \.offset) { i, word in
                            CandidateChoice(index: i, text: word, comment: "",
                                            selected: false, wide: false) { model.onSelectCandidate?(i) }
                                .contextMenu {
                                    Button("不再推荐此搭配") { model.onControlCandidate?(i, .blockContext) }
                                    Button("屏蔽整词") { model.onControlCandidate?(i, .blockWord) }
                                }
                        }
                    }
                    Rectangle().fill(.white.opacity(0.14)).frame(height: 1)
                    Text("1–\(candidates.count) 选词 · Esc 关闭")
                        .font(.system(size: 11)).foregroundStyle(meta).padding(.horizontal, 4)
                }
            }.frame(minWidth: 214, maxWidth: 440, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 8)
        case .loading(let action, let preview):
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Circle().fill(Color(rgb: 0xB3A8FF)).frame(width: 7, height: 7)
                    Text(action.title + "中…").font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Text("Esc 取消").font(.caption).foregroundStyle(meta)
                }
                if !preview.isEmpty { Text(preview).lineLimit(3).fixedSize(horizontal: false, vertical: true) }
            }.frame(minWidth: 210, maxWidth: 436).padding(12)
        case .ready(_, let candidates, let selected, let latency):
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(candidates.enumerated()), id: \.offset) { i, candidate in
                    CandidateChoice(index: i, text: candidate, comment: "", selected: i == selected,
                                    wide: true) { model.onSelectCandidate?(i) }
                }
                Rectangle().fill(.white.opacity(0.14)).frame(height: 1)
                HStack(spacing: 10) {
                    if candidates.count > 1 { Text("1–\(candidates.count) 切换") }
                    Button("Esc 还原原文") { model.onRevert?() }.buttonStyle(.plain)
                    Spacer(minLength: 8)
                    if let latency { Text("\(latency) ms").monospacedDigit() }
                }.font(.system(size: 12)).foregroundStyle(meta).padding(.horizontal, 2)
            }.frame(minWidth: 214, maxWidth: 440).padding(.horizontal, 10).padding(.vertical, 8)
        case .error(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill").font(.system(size: 12))
                .lineLimit(3).frame(minWidth: 210, maxWidth: 380, alignment: .leading).padding(12)
        case .modeIndicator(let ascii):
            HStack(spacing: 6) {
                Circle().fill(ascii ? .orange : Color(rgb: 0xB3A8FF)).frame(width: 7, height: 7)
                Text(ascii ? "En" : "中").fontWeight(.semibold)
            }.padding(.horizontal, 12).padding(.vertical, 6)
        }
    }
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
        autoHideAfter seconds: Double? = nil,
        onAutoHide: (() -> Void)? = nil
    ) {
        autoHideTask?.cancel()
        model.state = state

        if state == .hidden {
            panel.orderOut(nil)
            return
        }

        hostingView.layoutSubtreeIfNeeded()
        let fittingSize = hostingView.fittingSize
        let width: CGFloat
        let height: CGFloat
        switch state {
        case .modeIndicator:
            width = max(56, min(fittingSize.width, 140))
            height = max(28, min(fittingSize.height, 44))
        case .composing:
            width = max(140, min(ceil(fittingSize.width), 460))
            height = max(36, ceil(fittingSize.height))
        default:
            width = max(210, min(ceil(fittingSize.width), 460))
            height = max(38, ceil(fittingSize.height))
        }

        let origin = calculateOrigin(cursorRect: cursorRect, panelSize: NSSize(width: width, height: height))
        panel.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)), display: true)
        panel.orderFrontRegardless()

        if let seconds, seconds > 0 {
            autoHideTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.hide()
                onAutoHide?()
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
        let isInvalidOrigin = !cursorRect.origin.x.isFinite
            || !cursorRect.origin.y.isFinite
            || (abs(cursorRect.origin.x) < 1 && abs(cursorRect.origin.y) < 1)
        if isInvalidOrigin {
            let mouse = NSEvent.mouseLocation
            anchor = NSRect(x: mouse.x, y: mouse.y, width: 1, height: 18)
        } else {
            let safeHeight = cursorRect.height > 1 ? cursorRect.height : 18
            anchor = NSRect(x: cursorRect.minX, y: cursorRect.minY, width: max(1, cursorRect.width), height: safeHeight)
        }

        let screen = NSScreen.screens.first(where: { $0.frame.contains(anchor.origin) }) ?? NSScreen.main
        let fullFrame = screen?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let visible = screen?.visibleFrame ?? fullFrame

        var x = anchor.minX
        if x + panelSize.width > visible.maxX - 8 {
            x = visible.maxX - panelSize.width - 8
        }
        if x < visible.minX + 8 {
            x = visible.minX + 8
        }

        // Strongly prefer placing the panel directly below the caret;
        // only flip above if it would clip past the bottom edge of the screen.
        let belowY = anchor.minY - panelSize.height - 6
        let aboveY = anchor.maxY + 6
        let y: CGFloat
        if belowY >= visible.minY + 4 {
            y = belowY
        } else if aboveY + panelSize.height <= visible.maxY - 8 {
            y = aboveY
        } else {
            y = max(visible.minY + 4, min(belowY, visible.maxY - panelSize.height - 8))
        }

        return NSPoint(x: x, y: y)
    }
}
