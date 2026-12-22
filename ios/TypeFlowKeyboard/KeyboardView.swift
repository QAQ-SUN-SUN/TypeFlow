import CoreText
import UIKit

/// Computes a cached optical centering offset for full-width CJK punctuation glyphs
/// (e.g. "。", "，", "、", "：", "（", "）", "“", "”", "【", "】") whose PingFang SC em-boxes
/// push ink strongly off-center compared to native iOS keycap rendering.
private enum OpticalGlyphCenterer {
    private static var cache: [String: CGPoint] = [:]
    private static let baselinePuncts: Set<String> = ["。", "，", "、"]
    private static let topPuncts: Set<String> = ["“", "”", "‘", "’"]

    static func offset(for text: String, font: UIFont) -> CGPoint {
        guard text.count == 1, let scalar = text.unicodeScalars.first, scalar.value > 0x7F else {
            return .zero
        }
        let key = "\(text)|\(Int(round(font.pointSize * 10)))"
        if let cached = cache[key] { return cached }

        let attr = NSAttributedString(string: text, attributes: [.font: font])
        let line = CTLineCreateWithAttributedString(attr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let advance = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        guard advance > 0, ink.width > 0.5, ink.height > 0.5 else {
            cache[key] = .zero
            return .zero
        }

        // Horizontal: shift glyph ink midpoint to the typographic midpoint
        let dx = (advance * 0.5) - ink.midX

        // Vertical (CoreText y points up from baseline; UIKit y points down):
        // Typographic box center in CT coords is (ascent - descent) / 2.
        let typoMidY = (ascent - descent) * 0.5
        let fullDy = ink.midY - typoMidY
        let dy: CGFloat
        if baselinePuncts.contains(text) {
            // Keep "。 , 、" slightly below dead-center like native Apple iOS keycaps, not slammed to bottom edge
            dy = fullDy * 0.45
        } else if topPuncts.contains(text) {
            dy = fullDy * 0.45
        } else {
            dy = fullDy * 0.85
        }

        let result = CGPoint(x: dx, y: dy)
        cache[key] = result
        return result
    }
}

// MARK: - Keyboard UI State

enum KeyboardPage: Equatable {
    case letters
    case numbers
    case symbols
}

enum KeyboardBarState {
    case idle
    case localComposing(display: String, candidates: [LocalCandidate])
    case loading(action: TransformAction, preview: String)
    case ready(candidates: [String], selectedIndex: Int, latencyMs: Int)
    case error(message: String)
}

enum CandidateControlAction: Equatable {
    case pin
    case unpin
    case demote
    case resetDefault
    case blockContext
    case blockCode
    case blockWord
}

// MARK: - Shared Palette (Zero Offscreen Shadows, 1:1 Native iOS Colors)

private struct NativePalette {
    let isDark: Bool

    var letterFill: UIColor {
        isDark ? UIColor.white.withAlphaComponent(0.30) : .white
    }

    var letterPressed: UIColor {
        isDark ? UIColor.white.withAlphaComponent(0.46) : UIColor(white: 0.87, alpha: 1)
    }

    var modifierFill: UIColor {
        isDark
            ? UIColor.white.withAlphaComponent(0.13)
            : UIColor(red: 0.675, green: 0.702, blue: 0.745, alpha: 1)
    }

    var modifierPressed: UIColor {
        isDark ? UIColor.white.withAlphaComponent(0.28) : .white
    }

    var keyBottomRim: UIColor {
        isDark ? UIColor.black.withAlphaComponent(0.45) : UIColor.black.withAlphaComponent(0.28)
    }

    var labelColor: UIColor {
        isDark ? .white : .black
    }

    var secondaryLabel: UIColor {
        isDark ? UIColor.white.withAlphaComponent(0.65) : UIColor.black.withAlphaComponent(0.55)
    }

    var separator: UIColor {
        isDark ? UIColor.white.withAlphaComponent(0.18) : UIColor.black.withAlphaComponent(0.14)
    }

    var pillFill: UIColor {
        isDark ? UIColor.white.withAlphaComponent(0.12) : UIColor.black.withAlphaComponent(0.06)
    }

    var calloutFill: UIColor {
        isDark ? UIColor(red: 0.34, green: 0.34, blue: 0.36, alpha: 1) : .white
    }
}

private func disableScrollEdgeEffects(_ scrollView: UIScrollView) {
    #if compiler(>=6.2)
    if #available(iOS 26.0, *) {
        scrollView.topEdgeEffect.isHidden = true
        scrollView.bottomEdgeEffect.isHidden = true
        scrollView.leftEdgeEffect.isHidden = true
        scrollView.rightEdgeEffect.isHidden = true
    }
    #endif
}

/// Lightweight 2-layer key cap: a 1pt bottom rim view + main cap view.
/// Looks identical to Apple's 1pt drop shadow while completely avoiding GPU offscreen rendering!
private final class FastKeyCapView: UIView {
    private let rimView = UIView()
    private let capView = UIView()

    private static var nativeCornerRadius: CGFloat {
        if #available(iOS 26.0, *) { return 8.5 }
        return 5.0
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear

        let r = Self.nativeCornerRadius
        rimView.layer.cornerRadius = r
        rimView.layer.cornerCurve = .continuous
        capView.layer.cornerRadius = r
        capView.layer.cornerCurve = .continuous

        addSubview(rimView)
        addSubview(capView)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let b = bounds
        rimView.frame = CGRect(x: 0, y: 1, width: b.width, height: b.height)
        capView.frame = b
    }

    func setColors(fill: UIColor, rim: UIColor) {
        capView.backgroundColor = fill
        rimView.backgroundColor = rim
    }
}

// MARK: - Candidate Collection View Cell (120Hz Reused Cells)

private final class CandidateChipCell: UICollectionViewCell {
    static let reuseID = "CandidateChipCell"

    private let titleLabel = UILabel()
    private let divider = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        titleLabel.textAlignment = .center
        titleLabel.lineBreakMode = .byTruncatingTail
        contentView.addSubview(titleLabel)
        contentView.addSubview(divider)
    }

    required init?(coder: NSCoder) { fatalError() }

    private var currentText: String = ""
    private var currentIsPunctuation: Bool = false

    override func layoutSubviews() {
        super.layoutSubviews()
        var frame = contentView.bounds
        if currentIsPunctuation, let font = titleLabel.font {
            let off = OpticalGlyphCenterer.offset(for: currentText, font: font)
            frame.origin.x += off.x
            frame.origin.y += off.y
        }
        titleLabel.frame = frame
        divider.frame = CGRect(x: 0, y: (contentView.bounds.height - 16) / 2, width: 0.5, height: 16)
    }

    func configure(text: String, highlighted: Bool, showLeftDivider: Bool, isPunctuation: Bool, palette: NativePalette) {
        currentText = text
        currentIsPunctuation = isPunctuation
        titleLabel.text = text
        if isPunctuation {
            titleLabel.font = .systemFont(ofSize: 17, weight: .regular)
            titleLabel.textColor = palette.labelColor.withAlphaComponent(0.90)
        } else {
            titleLabel.font = .systemFont(ofSize: 17.5, weight: highlighted ? .medium : .regular)
            titleLabel.textColor = highlighted ? .systemBlue : palette.labelColor
        }
        divider.backgroundColor = palette.separator
        divider.isHidden = !showLeftDivider
        setNeedsLayout()
    }
}

private final class ExpandedCandidateCell: UICollectionViewCell {
    static let reuseID = "ExpandedCandidateCell"

    private let titleLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.layer.cornerRadius = 7
        contentView.layer.cornerCurve = .continuous
        titleLabel.textAlignment = .center
        titleLabel.lineBreakMode = .byTruncatingTail
        contentView.addSubview(titleLabel)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        titleLabel.frame = contentView.bounds.insetBy(dx: 4, dy: 0)
    }

    func configure(text: String, highlighted: Bool, palette: NativePalette) {
        titleLabel.text = text
        titleLabel.font = .systemFont(ofSize: 18, weight: highlighted ? .medium : .regular)
        titleLabel.textColor = highlighted ? .systemBlue : palette.labelColor
        contentView.backgroundColor = highlighted
            ? UIColor.systemBlue.withAlphaComponent(palette.isDark ? 0.22 : 0.12)
            : palette.letterFill
    }
}

// MARK: - Optional Lightweight Debug Overlay for Adaptive Hit Targets (Zero Overhead When Hidden)

private final class AdaptiveVoronoiOverlayView: UIView {
    private var keyGeometries: [AdaptiveLetterKeyGeometry] = []
    private var nextLetterProbs: [Float] = []
    private var anchorRatio: CGFloat = CGFloat(AdaptiveHitTargetEngine.defaultAnchorRatio)
    private var canvasWidth: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        isOpaque = false
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(
        geometries: [AdaptiveLetterKeyGeometry],
        probs: [Float],
        anchorRatio: CGFloat,
        canvasWidth: CGFloat
    ) {
        self.keyGeometries = geometries
        self.nextLetterProbs = probs
        self.anchorRatio = anchorRatio
        self.canvasWidth = canvasWidth
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard !isHidden, !keyGeometries.isEmpty, let ctx = UIGraphicsGetCurrentContext() else { return }

        let engine = AdaptiveHitTargetEngine.shared
        for key in keyGeometries {
            let f = key.frame
            guard f.width > 4, f.height > 4 else { continue }

            // 1. Highlight high-probability next-letter keys
            let prob: Float = {
                guard nextLetterProbs.count >= 26,
                      let scalar = key.char.unicodeScalars.first,
                      scalar.value >= 97 && scalar.value <= 122 else { return 0 }
                return nextLetterProbs[Int(scalar.value - 97)]
            }()
            if prob >= 0.06 {
                let alpha = min(0.32, CGFloat(prob) * 0.9)
                let highlightPath = UIBezierPath(roundedRect: f, cornerRadius: 6)
                UIColor.systemBlue.withAlphaComponent(alpha).setFill()
                highlightPath.fill()
            }

            // 2. Draw center Anchor safe-core rectangle
            let insetX = f.width * (1.0 - anchorRatio) * 0.5
            let insetY = f.height * (1.0 - anchorRatio) * 0.5
            let anchorRect = f.insetBy(dx: insetX, dy: insetY)
            ctx.setStrokeColor(UIColor.systemGreen.withAlphaComponent(0.55).cgColor)
            ctx.setLineWidth(0.8)
            ctx.stroke(anchorRect)

            // 3. Draw effective MAP center offset vector & dot
            let offset = engine.effectiveCenterOffset(for: key.char, keySize: f.size, canvasWidth: canvasWidth)
            let geoCenter = CGPoint(x: f.midX, y: f.midY)
            let effCenter = CGPoint(x: geoCenter.x + offset.x, y: geoCenter.y + offset.y)
            if hypot(offset.x, offset.y) > 0.25 {
                ctx.setStrokeColor(UIColor.systemOrange.withAlphaComponent(0.85).cgColor)
                ctx.setLineWidth(1.2)
                ctx.move(to: geoCenter)
                ctx.addLine(to: effCenter)
                ctx.strokePath()
            }
            ctx.setFillColor(UIColor.systemBlue.withAlphaComponent(0.85).cgColor)
            ctx.fillEllipse(in: CGRect(x: effCenter.x - 2, y: effCenter.y - 2, width: 4, height: 4))
        }
    }
}

// MARK: - Unified 4-Row Multi-Touch Keyboard Canvas (Zero Dead Zones, Instant Touch-Down Commit)

private final class NativeKeyboardCanvasView: UIView {
    private enum KeyKind {
        case character(String)
        case shift
        case backspace
        case toggleSymbols
        case toggleLang
        case globe
        case space
        case returnKey
    }

    private struct KeyCell {
        var kind: KeyKind
        let row: Int
        var frame: CGRect
        let cap: FastKeyCapView
        let label: UILabel?
        let imageView: UIImageView?
    }

    private final class TrackedTouch {
        var keyIndex: Int
        let startPoint: CGPoint
        let startTime: TimeInterval
        var committed: Bool
        var swipedClear: Bool = false
        var activeVariants: [String]?
        var selectedVariantIndex: Int = 0
        var isDraggingCursor: Bool = false
        var lastDragX: CGFloat = 0

        init(keyIndex: Int, startPoint: CGPoint, startTime: TimeInterval, committed: Bool) {
            self.keyIndex = keyIndex
            self.startPoint = startPoint
            self.startTime = startTime
            self.committed = committed
            self.lastDragX = startPoint.x
        }
    }

    private static let longPressVariants: [String: [String]] = [
        "0": ["0", "°", "º"],
        "-": ["-", "—", "–", "•"],
        "—": ["—", "-", "–", "•"],
        "/": ["/", "\\"],
        "￥": ["￥", "$", "€", "£", "¥", "₩", "¢"],
        "$": ["$", "￥", "€", "£", "¥", "₩", "¢"],
        "€": ["€", "$", "￥", "£", "¥"],
        "“": ["“", "”", "「", "」", "『", "』", "\""],
        "”": ["”", "“", "」", "「", "』", "『", "\""],
        "\"": ["\"", "“", "”", "「", "」", "«", "»"],
        "'": ["'", "’", "‘", "`"],
        "。": ["。", "……", "…", ".", "·"],
        ".": [".", "…", "。", "·"],
        "，": ["，", ",", "、"],
        "？": ["？", "?", "¿"],
        "?": ["?", "？", "¿"],
        "！": ["！", "!", "¡"],
        "!": ["!", "！", "¡"],
        "（": ["（", "(", "【", "《", "「", "[", "{"],
        "）": ["）", ")", "】", "》", "」", "]", "}"],
        "(": ["(", "（", "[", "{", "<"],
        ")": [")", "）", "]", "}", ">"],
        "【": ["【", "[", "「", "『", "《"],
        "】": ["】", "]", "」", "』", "》"],
        "《": ["《", "〈", "<", "«"],
        "》": ["》", "〉", ">", "»"],
        "～": ["～", "~", "≈", "〜"],
        "~": ["~", "～", "≈"],
        "%": ["%", "‰"],
        "=": ["=", "≠", "≈", "±"],
        "+": ["+", "±"],
        "*": ["*", "×", "★", "☆"],
        "·": ["·", "•", "°"],
        "•": ["•", "·", "°"],
        "&": ["&", "§"]
    ]

    var onKeyTouch: (() -> Void)?
    var onKeyDownFeedback: (() -> Void)?
    var onCommitKey: ((String) -> Void)?
    var onAdaptiveLetterCommitted: ((AdaptiveHitResolution, [Float], String, CGFloat) -> (probs: [Float], confidence: Float, contextSignature: String)?)?
    var onLeftModifierTap: (() -> Void)?
    var onDeleteOne: (() -> Void)?
    var onDeleteWordSwipe: (() -> Void)?
    var onToggleSymbols: (() -> Void)?
    var onToggleLang: (() -> Void)?
    var onNextKeyboard: (() -> Void)?
    var onSpaceTap: (() -> Void)?
    var onSpaceMoveCursor: ((Int) -> Void)?
    var onSpaceStartTrackpad: (() -> Void)?
    var onReturnTap: (() -> Void)?

    private var row1: [String] = []
    private var row2: [String] = []
    private var row3: [String] = []
    private var page: KeyboardPage = .letters
    private var isShifted: Bool = false
    private var isCapsLocked: Bool = false
    private var showUpperRows: Bool = true
    private var needsGlobeKey: Bool = false
    private var symTitle: String = "123"
    private var langTitle: String = "中"
    private var spaceTitle: String = "空格"
    private var returnTitle: String = "换行"
    private var returnProminent: Bool = false
    private var palette = NativePalette(isDark: false)

    private var cells: [KeyCell] = []
    private var activeTouches: [UITouch: TrackedTouch] = [:]
    private var backspaceTimer: Timer?
    private var backspaceDelayWorkItem: DispatchWorkItem?
    private var longPressWorkItem: DispatchWorkItem?
    private var spaceTrackpadWorkItem: DispatchWorkItem?

    private var lastStructureSignature: String = ""
    private var lastVisualSignature: String = ""
    private var lastLayoutSize: CGSize = .zero

    // Adaptive hit-target state (updated synchronously between multi-touch letters)
    private var adaptiveEnabled: Bool = false
    private var adaptiveDebugOverlayEnabled: Bool = false
    private var adaptiveNextLetterProbs: [Float] = []
    private var adaptiveConfidence: Float = 0
    private var adaptiveContextSignature: String = ""
    private var cachedLetterGeometries: [AdaptiveLetterKeyGeometry] = []
    private let adaptiveDebugOverlay = AdaptiveVoronoiOverlayView()

    // Measured 1:1 against native iOS 26/27 keyboard (43pt key height, 11pt row gap, bottom-aligned)
    private let keyH: CGFloat = 43.0
    private let rowSpacing: CGFloat = 11.0
    private let bottomRimPad: CGFloat = 1.0
    private var totalKeyRowsHeight: CGFloat { keyH * 4 + rowSpacing * 3 } // 205pt

    private func rowOriginY(_ row: Int) -> CGFloat {
        let baseTop = max(4, bounds.height - bottomRimPad - totalKeyRowsHeight)
        return baseTop + CGFloat(row) * (keyH + rowSpacing)
    }

    private let calloutContainer: UIView = {
        let v = UIView()
        v.isUserInteractionEnabled = false
        v.isHidden = true
        v.layer.cornerRadius = 10
        v.layer.cornerCurve = .continuous
        v.layer.borderWidth = 0.5
        return v
    }()

    private let calloutLabel: UILabel = {
        let l = UILabel()
        l.textAlignment = .center
        l.font = .systemFont(ofSize: 30, weight: .regular)
        return l
    }()

    private let variantBar: UIView = {
        let v = UIView()
        v.isUserInteractionEnabled = false
        v.isHidden = true
        v.layer.cornerRadius = 10
        v.layer.cornerCurve = .continuous
        v.layer.borderWidth = 0.5
        return v
    }()
    private var variantLabels: [UILabel] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isMultipleTouchEnabled = true
        isExclusiveTouch = false
        clipsToBounds = false

        calloutContainer.addSubview(calloutLabel)
        addSubview(adaptiveDebugOverlay)
        addSubview(calloutContainer)
        addSubview(variantBar)
    }

    func updateAdaptiveState(
        enabled: Bool,
        debugOverlay: Bool,
        probs: [Float],
        confidence: Float,
        contextSignature: String
    ) {
        self.adaptiveEnabled = enabled
        self.adaptiveDebugOverlayEnabled = debugOverlay
        self.adaptiveNextLetterProbs = probs
        self.adaptiveConfidence = confidence
        self.adaptiveContextSignature = contextSignature
        refreshAdaptiveDebugOverlay()
    }

    private func rebuildCachedLetterGeometries() {
        guard showUpperRows, page == .letters else {
            cachedLetterGeometries.removeAll(keepingCapacity: true)
            return
        }
        var list: [AdaptiveLetterKeyGeometry] = []
        list.reserveCapacity(26)
        for (i, cell) in cells.enumerated() where cell.row < 3 {
            if case .character(let ch) = cell.kind,
               ch.count == 1,
               let c = ch.lowercased().first,
               c >= "a" && c <= "z" {
                list.append(AdaptiveLetterKeyGeometry(index: i, char: c, frame: cell.frame))
            }
        }
        cachedLetterGeometries = list
    }

    private func refreshAdaptiveDebugOverlay() {
        let shouldShow = adaptiveDebugOverlayEnabled && adaptiveEnabled && page == .letters && showUpperRows && !cachedLetterGeometries.isEmpty
        if adaptiveDebugOverlay.isHidden == shouldShow {
            adaptiveDebugOverlay.isHidden = !shouldShow
        }
        guard shouldShow else { return }
        adaptiveDebugOverlay.frame = bounds
        let params = AdaptiveHitTargetEngine.shared.currentParameters(canvasWidth: bounds.width)
        adaptiveDebugOverlay.update(
            geometries: cachedLetterGeometries,
            probs: adaptiveNextLetterProbs,
            anchorRatio: CGFloat(params.anchorRatio),
            canvasWidth: bounds.width
        )
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        stopBackspaceRepeat()
        cancelLongPress()
        cancelSpaceTrackpad()
    }

    func configure(
        row1: [String],
        row2: [String],
        row3: [String],
        page: KeyboardPage,
        isShifted: Bool,
        isCapsLocked: Bool,
        showUpperRows: Bool,
        needsGlobeKey: Bool,
        symTitle: String,
        langTitle: String,
        spaceTitle: String,
        returnTitle: String,
        returnProminent: Bool,
        palette: NativePalette
    ) {
        let structSig = "\(showUpperRows)|\(page)|\(row1.count)|\(row2.count)|\(row3.count)|\(needsGlobeKey)"
        let visSig = "\(structSig)|\(row1.joined())|\(row2.joined())|\(row3.joined())|\(isShifted)|\(isCapsLocked)|\(symTitle)|\(langTitle)|\(spaceTitle)|\(returnTitle)|\(returnProminent)|\(palette.isDark)"
        guard visSig != lastVisualSignature else { return }

        self.row1 = row1
        self.row2 = row2
        self.row3 = row3
        self.page = page
        self.isShifted = isShifted
        self.isCapsLocked = isCapsLocked
        self.showUpperRows = showUpperRows
        self.needsGlobeKey = needsGlobeKey
        self.symTitle = symTitle
        self.langTitle = langTitle
        self.spaceTitle = spaceTitle
        self.returnTitle = returnTitle
        self.returnProminent = returnProminent
        self.palette = palette
        self.lastVisualSignature = visSig

        if structSig != lastStructureSignature {
            lastStructureSignature = structSig
            rebuildCells()
            if bounds.width > 10 {
                updateCellFrames()
            } else {
                setNeedsLayout()
            }
        } else {
            // In-place update: ZERO view rebuilds, ZERO dropped touches, ZERO .zero frame windows!
            updateVisualsInPlace()
        }
    }

    private func rebuildCells() {
        lastLayoutSize = .zero
        activeTouches.removeAll()
        stopBackspaceRepeat()
        cancelLongPress()
        cancelSpaceTrackpad()
        calloutContainer.isHidden = true
        hideVariantBar()

        for cell in cells {
            cell.cap.removeFromSuperview()
        }
        cells.removeAll(keepingCapacity: true)

        func addTextCell(_ kind: KeyKind, row: Int, text: String, font: UIFont, fill: UIColor, textColor: UIColor) {
            let cap = FastKeyCapView()
            cap.setColors(fill: fill, rim: palette.keyBottomRim)
            let lbl = UILabel()
            lbl.text = text
            lbl.textAlignment = .center
            lbl.font = font
            lbl.textColor = textColor
            cap.addSubview(lbl)
            insertSubview(cap, belowSubview: calloutContainer)
            cells.append(KeyCell(kind: kind, row: row, frame: .zero, cap: cap, label: lbl, imageView: nil))
        }

        func addIconCell(_ kind: KeyKind, row: Int, symbolName: String, pointSize: CGFloat, fill: UIColor, tint: UIColor) {
            let cap = FastKeyCapView()
            cap.setColors(fill: fill, rim: palette.keyBottomRim)
            let iv = UIImageView(image: UIImage(systemName: symbolName, withConfiguration: UIImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)))
            iv.contentMode = .center
            iv.tintColor = tint
            cap.addSubview(iv)
            insertSubview(cap, belowSubview: calloutContainer)
            cells.append(KeyCell(kind: kind, row: row, frame: .zero, cap: cap, label: nil, imageView: iv))
        }

        let isSymbolPage = page != .letters

        if showUpperRows {
            let charFont: UIFont = .systemFont(ofSize: isSymbolPage ? 22.0 : ((isShifted || isCapsLocked) ? 22.0 : 23.0), weight: .regular)
            for ch in row1 { addTextCell(.character(ch), row: 0, text: ch, font: charFont, fill: palette.letterFill, textColor: palette.labelColor) }
            for ch in row2 { addTextCell(.character(ch), row: 1, text: ch, font: charFont, fill: palette.letterFill, textColor: palette.labelColor) }

            let shiftActive = (isShifted || isCapsLocked) && !isSymbolPage
            if page == .numbers {
                addTextCell(.shift, row: 2, text: "#+=", font: .systemFont(ofSize: 15.0, weight: .regular), fill: palette.modifierFill, textColor: palette.labelColor)
            } else if page == .symbols {
                addTextCell(.shift, row: 2, text: "123", font: .systemFont(ofSize: 15.0, weight: .regular), fill: palette.modifierFill, textColor: palette.labelColor)
            } else {
                let symName = isCapsLocked ? "capslock.fill" : (isShifted ? "shift.fill" : "shift")
                addIconCell(.shift, row: 2, symbolName: symName, pointSize: 18, fill: shiftActive ? .white : palette.modifierFill, tint: shiftActive ? .black : palette.labelColor)
            }

            let row3Font: UIFont = .systemFont(ofSize: isSymbolPage ? 22.0 : ((isShifted || isCapsLocked) ? 22.0 : 23.0), weight: .regular)
            for ch in row3 { addTextCell(.character(ch), row: 2, text: ch, font: row3Font, fill: palette.letterFill, textColor: palette.labelColor) }

            addIconCell(.backspace, row: 2, symbolName: "delete.left", pointSize: 18, fill: palette.modifierFill, tint: palette.labelColor)
        }

        // Row 3 (Bottom Row) — unified inside the same multi-touch canvas!
        addTextCell(.toggleSymbols, row: 3, text: symTitle, font: .systemFont(ofSize: 15.5), fill: palette.modifierFill, textColor: palette.labelColor)
        addTextCell(.toggleLang, row: 3, text: langTitle, font: .systemFont(ofSize: 15.5), fill: palette.modifierFill, textColor: palette.labelColor)
        if needsGlobeKey {
            addIconCell(.globe, row: 3, symbolName: "globe", pointSize: 16, fill: palette.modifierFill, tint: palette.labelColor)
        }
        addTextCell(.space, row: 3, text: spaceTitle, font: .systemFont(ofSize: 15.5), fill: palette.letterFill, textColor: palette.labelColor)
        addTextCell(
            .returnKey,
            row: 3,
            text: returnTitle,
            font: .systemFont(ofSize: 15.5, weight: returnProminent ? .medium : .regular),
            fill: returnProminent ? .systemBlue : palette.modifierFill,
            textColor: returnProminent ? .white : palette.labelColor
        )

        calloutContainer.backgroundColor = palette.calloutFill
        calloutContainer.layer.borderColor = palette.separator.cgColor
        calloutLabel.textColor = palette.labelColor
        variantBar.backgroundColor = palette.calloutFill
        variantBar.layer.borderColor = palette.separator.cgColor
    }

    private func updateVisualsInPlace() {
        let isSymbolPage = page != .letters
        let charFont: UIFont = .systemFont(ofSize: isSymbolPage ? 22.0 : ((isShifted || isCapsLocked) ? 22.0 : 23.0), weight: .regular)
        let row3Font: UIFont = .systemFont(ofSize: isSymbolPage ? 22.0 : ((isShifted || isCapsLocked) ? 22.0 : 23.0), weight: .regular)

        var r0 = 0
        var r1 = 0
        var r2 = 0

        for i in cells.indices {
            let isPressed = activeTouches.values.contains { $0.keyIndex == i }
            switch cells[i].kind {
            case .character:
                let ch: String
                if cells[i].row == 0 && r0 < row1.count {
                    ch = row1[r0]; r0 += 1
                } else if cells[i].row == 1 && r1 < row2.count {
                    ch = row2[r1]; r1 += 1
                } else if cells[i].row == 2 && r2 < row3.count {
                    ch = row3[r2]; r2 += 1
                } else {
                    continue
                }
                let activeFont = (cells[i].row == 2) ? row3Font : charFont
                cells[i].kind = .character(ch)
                cells[i].label?.text = ch
                cells[i].label?.font = activeFont
                cells[i].label?.textColor = palette.labelColor
                if let lbl = cells[i].label {
                    lbl.frame = labelFrame(for: cells[i].frame.size, text: ch, font: activeFont)
                }
                cells[i].cap.setColors(fill: isPressed ? palette.letterPressed : palette.letterFill, rim: palette.keyBottomRim)

            case .shift:
                if page == .letters {
                    let active = isShifted || isCapsLocked
                    let symName = isCapsLocked ? "capslock.fill" : (isShifted ? "shift.fill" : "shift")
                    cells[i].imageView?.image = UIImage(systemName: symName, withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .regular))
                    cells[i].imageView?.tintColor = active ? .black : palette.labelColor
                    let rest = active ? UIColor.white : palette.modifierFill
                    cells[i].cap.setColors(fill: isPressed ? palette.modifierPressed : rest, rim: palette.keyBottomRim)
                } else {
                    cells[i].label?.text = (page == .numbers) ? "#+=" : "123"
                    cells[i].label?.textColor = palette.labelColor
                    cells[i].cap.setColors(fill: isPressed ? palette.modifierPressed : palette.modifierFill, rim: palette.keyBottomRim)
                }

            case .backspace:
                if !isPressed {
                    cells[i].imageView?.tintColor = palette.labelColor
                    cells[i].cap.setColors(fill: palette.modifierFill, rim: palette.keyBottomRim)
                }

            case .toggleSymbols:
                cells[i].label?.text = symTitle
                cells[i].label?.textColor = palette.labelColor
                cells[i].cap.setColors(fill: isPressed ? palette.modifierPressed : palette.modifierFill, rim: palette.keyBottomRim)

            case .toggleLang:
                cells[i].label?.text = langTitle
                cells[i].label?.textColor = palette.labelColor
                cells[i].cap.setColors(fill: isPressed ? palette.modifierPressed : palette.modifierFill, rim: palette.keyBottomRim)

            case .globe:
                cells[i].imageView?.tintColor = palette.labelColor
                cells[i].cap.setColors(fill: isPressed ? palette.modifierPressed : palette.modifierFill, rim: palette.keyBottomRim)

            case .space:
                let dragging = activeTouches.values.contains { $0.keyIndex == i && $0.isDraggingCursor }
                if !dragging {
                    cells[i].label?.text = spaceTitle
                    cells[i].label?.textColor = palette.labelColor
                    cells[i].cap.setColors(fill: isPressed ? palette.letterPressed : palette.letterFill, rim: palette.keyBottomRim)
                }

            case .returnKey:
                cells[i].label?.text = returnTitle
                cells[i].label?.font = .systemFont(ofSize: 15.5, weight: returnProminent ? .medium : .regular)
                cells[i].label?.textColor = returnProminent ? .white : palette.labelColor
                let rest = returnProminent ? UIColor.systemBlue : palette.modifierFill
                cells[i].cap.setColors(fill: isPressed ? palette.modifierPressed : rest, rim: palette.keyBottomRim)
            }
        }

        calloutContainer.backgroundColor = palette.calloutFill
        calloutContainer.layer.borderColor = palette.separator.cgColor
        calloutLabel.textColor = palette.labelColor
        variantBar.backgroundColor = palette.calloutFill
        variantBar.layer.borderColor = palette.separator.cgColor
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != lastLayoutSize else { return }
        lastLayoutSize = bounds.size
        updateCellFrames()
    }

    private func updateCellFrames() {
        let w = bounds.width
        guard w > 10, !cells.isEmpty else { return }

        // Exact native iOS 26/27 horizontal grid: 7.0pt outer margins, 6.7pt key gap
        let sidePad: CGFloat = 7.0
        let hGap: CGFloat = 6.7
        let isSymbolPage = page != .letters
        let unitW = (w - sidePad * 2 - hGap * 9) / 10.0

        var idx = 0

        if showUpperRows {
            // Row 0 (10 keys: q..p / 1..0)
            let r0Y = rowOriginY(0)
            let r0Count = row1.count
            if r0Count > 0 {
                let keyW = r0Count == 10 ? unitW : (w - sidePad * 2 - hGap * CGFloat(r0Count - 1)) / CGFloat(r0Count)
                for i in 0..<r0Count {
                    applyFrame(CGRect(x: sidePad + CGFloat(i) * (keyW + hGap), y: r0Y, width: keyW, height: keyH), at: idx)
                    idx += 1
                }
            }

            // Row 1 (9 centered keys a..l on letters, 10 keys on 123/#+=)
            let r1Y = rowOriginY(1)
            let r1Count = row2.count
            if r1Count > 0 {
                if !isSymbolPage && r1Count == 9 {
                    let inset = sidePad + (unitW + hGap) * 0.5
                    for i in 0..<r1Count {
                        applyFrame(CGRect(x: inset + CGFloat(i) * (unitW + hGap), y: r1Y, width: unitW, height: keyH), at: idx)
                        idx += 1
                    }
                } else {
                    let keyW = r1Count == 10 ? unitW : (w - sidePad * 2 - hGap * CGFloat(r1Count - 1)) / CGFloat(r1Count)
                    for i in 0..<r1Count {
                        applyFrame(CGRect(x: sidePad + CGFloat(i) * (keyW + hGap), y: r1Y, width: keyW, height: keyH), at: idx)
                        idx += 1
                    }
                }
            }

            // Row 2 (Shift/#+= and Backspace share identical 44.5pt native width across all pages)
            let r2Y = rowOriginY(2)
            let sevenSpan = unitW * 7 + hGap * 6
            let qwertyModGap: CGFloat = 14.7
            let modW = max(40, (w - sidePad * 2 - sevenSpan - qwertyModGap * 2) * 0.5)

            applyFrame(CGRect(x: sidePad, y: r2Y, width: modW, height: keyH), at: idx)
            idx += 1

            let r2CharCount = row3.count
            // Native 123/#+= uses slightly tighter 10.7pt gap around the 6/5 punctuation keys
            let activeModGap: CGFloat = isSymbolPage ? 10.7 : qwertyModGap
            let charsStartX = sidePad + modW + activeModGap
            let charsTotalW = w - charsStartX * 2
            if r2CharCount > 0 {
                let keyW = (!isSymbolPage && r2CharCount == 7)
                    ? unitW
                    : (charsTotalW - hGap * CGFloat(r2CharCount - 1)) / CGFloat(r2CharCount)
                for i in 0..<r2CharCount {
                    applyFrame(CGRect(x: charsStartX + CGFloat(i) * (keyW + hGap), y: r2Y, width: keyW, height: keyH), at: idx)
                    idx += 1
                }
            }

            applyFrame(CGRect(x: w - sidePad - modW, y: r2Y, width: modW, height: keyH), at: idx)
            idx += 1
        }

        // Row 3 (Bottom Row — column-locked to native QWERTY vertical grid lines!)
        // Left pair [123][中] ends at s/z right edge; Space spans d/x..j/n; Return spans k/m..p right edge.
        let r3Y = rowOriginY(3)
        let bGap: CGFloat = hGap
        let col1Right = sidePad + (unitW + hGap) * 1.5 + unitW
        let spaceStartX = col1Right + bGap
        let spaceEndX = w - spaceStartX
        let retStartX = spaceEndX + bGap
        let retW = max(68, w - sidePad - retStartX)

        var x: CGFloat = sidePad
        if needsGlobeKey {
            let symW = round(w * 0.125)
            let langW = round(w * 0.092)
            let globeW = round(w * 0.092)
            applyFrame(CGRect(x: x, y: r3Y, width: symW, height: keyH), at: idx); idx += 1
            x += symW + bGap
            applyFrame(CGRect(x: x, y: r3Y, width: langW, height: keyH), at: idx); idx += 1
            x += langW + bGap
            applyFrame(CGRect(x: x, y: r3Y, width: globeW, height: keyH), at: idx); idx += 1
            x += globeW + bGap
            let spaceW = max(60, retStartX - bGap - x)
            applyFrame(CGRect(x: x, y: r3Y, width: spaceW, height: keyH), at: idx); idx += 1
            x += spaceW + bGap
        } else {
            let leftSpan = col1Right - sidePad
            let symW = (leftSpan - bGap) * 0.5
            let langW = leftSpan - bGap - symW
            applyFrame(CGRect(x: x, y: r3Y, width: symW, height: keyH), at: idx); idx += 1
            x += symW + bGap
            applyFrame(CGRect(x: x, y: r3Y, width: langW, height: keyH), at: idx); idx += 1
            x += langW + bGap
            let spaceW = max(60, spaceEndX - x)
            applyFrame(CGRect(x: x, y: r3Y, width: spaceW, height: keyH), at: idx); idx += 1
            x += spaceW + bGap
        }

        applyFrame(CGRect(x: x, y: r3Y, width: retW, height: keyH), at: idx)
        rebuildCachedLetterGeometries()
        refreshAdaptiveDebugOverlay()
    }

    private func labelFrame(for size: CGSize, text: String, font: UIFont?) -> CGRect {
        var f = CGRect(origin: .zero, size: size)
        if page == .letters, text.count == 1, text >= "a" && text <= "z" {
            f.origin.y = -1.5
        } else if let font {
            let off = OpticalGlyphCenterer.offset(for: text, font: font)
            f.origin.x += off.x
            f.origin.y += off.y
        }
        return f
    }

    private func applyFrame(_ rect: CGRect, at index: Int) {
        guard cells.indices.contains(index) else { return }
        cells[index].frame = rect
        cells[index].cap.frame = rect
        if let lbl = cells[index].label {
            if case .character(let ch) = cells[index].kind {
                lbl.frame = labelFrame(for: rect.size, text: ch, font: lbl.font)
            } else {
                lbl.frame = CGRect(origin: .zero, size: rect.size)
            }
        }
        if let iv = cells[index].imageView {
            iv.frame = CGRect(origin: .zero, size: rect.size)
        }
    }

    /// Zero-dead-zone Voronoi hit test across all 4 rows.
    /// Every single pixel in the keyboard canvas maps deterministically to a key.
    private func hitTestKeyIndex(at point: CGPoint, preferCharactersOnly: Bool = false) -> Int? {
        guard !cells.isEmpty else { return nil }

        // Row midpoints derived dynamically from bottom-anchored row origins
        let r0Max = rowOriginY(0) + keyH + rowSpacing * 0.5
        let r1Max = rowOriginY(1) + keyH + rowSpacing * 0.5
        let r2Max = rowOriginY(2) + keyH + rowSpacing * 0.5

        let targetRow: Int
        if !showUpperRows {
            targetRow = 3
        } else if preferCharactersOnly {
            let adjY = point.y + 2
            targetRow = adjY < r0Max ? 0 : (adjY < r1Max ? 1 : 2)
        } else {
            let adjY = point.y + 2
            if adjY < r0Max { targetRow = 0 }
            else if adjY < r1Max { targetRow = 1 }
            else if adjY < r2Max { targetRow = 2 }
            else { targetRow = 3 }
        }

        var bestIdx: Int?
        var bestDist: CGFloat = .greatestFiniteMagnitude

        for (i, cell) in cells.enumerated() where cell.row == targetRow {
            if preferCharactersOnly {
                if case .character = cell.kind {} else { continue }
            }
            let dx: CGFloat
            if point.x < cell.frame.minX {
                dx = cell.frame.minX - point.x
            } else if point.x > cell.frame.maxX {
                dx = point.x - cell.frame.maxX
            } else {
                return i
            }
            let penalty: CGFloat = {
                if case .character = cell.kind { return 0 }
                if case .space = cell.kind { return 0 }
                return 4
            }()
            if dx + penalty < bestDist {
                bestDist = dx + penalty
                bestIdx = i
            }
        }
        return bestIdx
    }

    /// Commits any pending delayed touch (Spacebar or long-press variant symbol) before external actions.
    func flushPendingTouches() {
        cancelLongPress()
        cancelSpaceTrackpad()
        hideVariantBar()
        var flushed = false
        for (_, prev) in activeTouches where !prev.committed {
            guard cells.indices.contains(prev.keyIndex) else { continue }
            switch cells[prev.keyIndex].kind {
            case .character(let ch):
                let text = prev.activeVariants.flatMap { $0.indices.contains(prev.selectedVariantIndex) ? $0[prev.selectedVariantIndex] : nil } ?? ch
                prev.committed = true
                setHighlight(false, at: prev.keyIndex)
                onCommitKey?(text)
                flushed = true
            case .space:
                if !prev.isDraggingCursor {
                    prev.committed = true
                    setHighlight(false, at: prev.keyIndex)
                    onSpaceTap?()
                    flushed = true
                }
            default:
                break
            }
        }
        if flushed {
            refreshCalloutVisibility()
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        onKeyTouch?()
        let now = ProcessInfo.processInfo.systemUptime
        cancelLongPress()
        hideVariantBar()

        // N-Key Rollover: settle any earlier uncommitted touch (Spacebar or variant symbol) BEFORE new keys
        for (_, prev) in activeTouches where !prev.committed {
            guard cells.indices.contains(prev.keyIndex) else { continue }
            switch cells[prev.keyIndex].kind {
            case .character(let ch):
                let text = prev.activeVariants.flatMap { $0.indices.contains(prev.selectedVariantIndex) ? $0[prev.selectedVariantIndex] : nil } ?? ch
                prev.committed = true
                setHighlight(false, at: prev.keyIndex)
                onCommitKey?(text)
            case .space:
                if !prev.isDraggingCursor {
                    cancelSpaceTrackpad()
                    prev.committed = true
                    setHighlight(false, at: prev.keyIndex)
                    onSpaceTap?()
                }
            default:
                break
            }
        }

        // Process incoming touches deterministically (even if 2 thumbs land in the exact same 120Hz frame!)
        let ordered = touches.sorted { $0.timestamp < $1.timestamp }
        for touch in ordered {
            let pt = touch.location(in: self)
            guard let geoKeyIdx = hitTestKeyIndex(at: pt), cells.indices.contains(geoKeyIdx) else { continue }

            var resolvedKeyIdx = geoKeyIdx
            var adaptiveResolution: AdaptiveHitResolution?
            let usedProbs = adaptiveNextLetterProbs
            let usedContext = adaptiveContextSignature

            // Strictly guard modifier/bottom keys: only invoke adaptive engine when geometric hit is a letter key
            if adaptiveEnabled,
               page == .letters,
               showUpperRows,
               !cachedLetterGeometries.isEmpty,
               cells[geoKeyIdx].row < 3,
               case .character(let geoCh) = cells[geoKeyIdx].kind,
               geoCh.count == 1,
               let lowerScalar = geoCh.lowercased().unicodeScalars.first,
               (97...122).contains(lowerScalar.value),
               let res = AdaptiveHitTargetEngine.shared.resolveLetterHit(
                   point: pt,
                   keys: cachedLetterGeometries,
                   canvasWidth: bounds.width,
                   nextLetterProbs: usedProbs,
                   confidence: adaptiveConfidence,
                   timestamp: now,
                   contextSignature: usedContext
               ),
               cells.indices.contains(res.keyIndex) {
                resolvedKeyIdx = res.keyIndex
                adaptiveResolution = res
            }

            let keyIdx = resolvedKeyIdx

            switch cells[keyIdx].kind {
            case .character(let ch):
                let hasVariants = (Self.longPressVariants[ch]?.count ?? 0) > 1
                // Instant touch-down commit for ALL regular letters/digits (0ms latency, immune to touchesCancelled!)
                let tracked = TrackedTouch(keyIndex: keyIdx, startPoint: pt, startTime: now, committed: !hasVariants)
                activeTouches[touch] = tracked
                setHighlight(true, at: keyIdx)
                showCallout(for: keyIdx, text: ch)
                onKeyDownFeedback?()
                if hasVariants {
                    scheduleLongPressIfAvailable(for: touch, tracked: tracked, keyIndex: keyIdx, keyText: ch)
                } else {
                    onCommitKey?(ch)
                    // Synchronously refresh next-letter weights immediately so a second thumb in the same 120Hz frame sees updated priors
                    if let res = adaptiveResolution,
                       let updated = onAdaptiveLetterCommitted?(res, usedProbs, usedContext, bounds.width) {
                        adaptiveNextLetterProbs = updated.probs
                        adaptiveConfidence = updated.confidence
                        adaptiveContextSignature = updated.contextSignature
                        refreshAdaptiveDebugOverlay()
                    }
                }

            case .shift:
                activeTouches[touch] = TrackedTouch(keyIndex: keyIdx, startPoint: pt, startTime: now, committed: true)
                setHighlight(true, at: keyIdx)
                onLeftModifierTap?()

            case .backspace:
                activeTouches[touch] = TrackedTouch(keyIndex: keyIdx, startPoint: pt, startTime: now, committed: true)
                setHighlight(true, at: keyIdx)
                cells[keyIdx].imageView?.image = UIImage(systemName: "delete.left.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .regular))
                onDeleteOne?()
                startBackspaceRepeat()

            case .toggleSymbols:
                activeTouches[touch] = TrackedTouch(keyIndex: keyIdx, startPoint: pt, startTime: now, committed: true)
                setHighlight(true, at: keyIdx)
                onToggleSymbols?()

            case .toggleLang:
                activeTouches[touch] = TrackedTouch(keyIndex: keyIdx, startPoint: pt, startTime: now, committed: true)
                setHighlight(true, at: keyIdx)
                onToggleLang?()

            case .globe:
                activeTouches[touch] = TrackedTouch(keyIndex: keyIdx, startPoint: pt, startTime: now, committed: true)
                setHighlight(true, at: keyIdx)
                onNextKeyboard?()

            case .returnKey:
                activeTouches[touch] = TrackedTouch(keyIndex: keyIdx, startPoint: pt, startTime: now, committed: true)
                setHighlight(true, at: keyIdx)
                onReturnTap?()

            case .space:
                let tracked = TrackedTouch(keyIndex: keyIdx, startPoint: pt, startTime: now, committed: false)
                activeTouches[touch] = tracked
                setHighlight(true, at: keyIdx)
                scheduleSpaceTrackpad(for: touch, keyIndex: keyIdx)
            }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            guard let tracked = activeTouches[touch], cells.indices.contains(tracked.keyIndex) else { continue }
            let pt = touch.location(in: self)

            switch cells[tracked.keyIndex].kind {
            case .backspace:
                if pt.x - tracked.startPoint.x < -36 && !tracked.swipedClear {
                    tracked.swipedClear = true
                    stopBackspaceRepeat()
                    cells[tracked.keyIndex].imageView?.image = UIImage(systemName: "trash", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .regular))
                    cells[tracked.keyIndex].imageView?.tintColor = .systemRed
                    onDeleteWordSwipe?()
                }

            case .space:
                if tracked.isDraggingCursor {
                    let steps = Int((pt.x - tracked.lastDragX) / 12)
                    if steps != 0 {
                        onSpaceMoveCursor?(steps)
                        tracked.lastDragX += CGFloat(steps) * 12
                    }
                }

            case .character:
                guard !tracked.committed else { continue }
                if let variants = tracked.activeVariants, !variants.isEmpty {
                    let itemW: CGFloat = 38
                    let relX = pt.x - variantBar.frame.minX - 6
                    let rawIdx = Int(floor(relX / itemW))
                    let clamped = min(max(rawIdx, 0), variants.count - 1)
                    if clamped != tracked.selectedVariantIndex {
                        tracked.selectedVariantIndex = clamped
                        updateVariantHighlight(selectedIndex: clamped)
                    }
                    continue
                }
                let slopFrame = cells[tracked.keyIndex].frame.insetBy(dx: -12, dy: -12)
                if !slopFrame.contains(pt),
                   let newIdx = hitTestKeyIndex(at: pt, preferCharactersOnly: true),
                   newIdx != tracked.keyIndex,
                   case .character(let newCh) = cells[newIdx].kind {
                    cancelLongPress()
                    setHighlight(false, at: tracked.keyIndex)
                    tracked.keyIndex = newIdx
                    setHighlight(true, at: newIdx)
                    showCallout(for: newIdx, text: newCh)
                }

            default:
                break
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        cancelLongPress()
        for touch in touches {
            guard let tracked = activeTouches.removeValue(forKey: touch) else { continue }
            if tracked.activeVariants != nil {
                hideVariantBar()
            }
            if cells.indices.contains(tracked.keyIndex) {
                switch cells[tracked.keyIndex].kind {
                case .character(let ch):
                    setHighlight(false, at: tracked.keyIndex)
                    if !tracked.committed {
                        if let vars = tracked.activeVariants, vars.indices.contains(tracked.selectedVariantIndex) {
                            onCommitKey?(vars[tracked.selectedVariantIndex])
                        } else {
                            onCommitKey?(ch)
                        }
                    }
                case .space:
                    cancelSpaceTrackpad()
                    resetSpaceVisual(at: tracked.keyIndex)
                    if !tracked.committed && !tracked.isDraggingCursor {
                        onSpaceTap?()
                    }
                case .backspace:
                    setHighlight(false, at: tracked.keyIndex)
                    stopBackspaceRepeat()
                    resetBackspaceIcon(at: tracked.keyIndex)
                default:
                    setHighlight(false, at: tracked.keyIndex)
                }
            }
        }
        refreshCalloutVisibility()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        let now = ProcessInfo.processInfo.systemUptime
        cancelLongPress()
        hideVariantBar()
        for touch in touches {
            guard let tracked = activeTouches.removeValue(forKey: touch) else { continue }
            let pt = touch.location(in: self)
            let movedDist = hypot(pt.x - tracked.startPoint.x, pt.y - tracked.startPoint.y)
            let isBriefTap = (now - tracked.startTime) < 0.28 && movedDist < 20

            if cells.indices.contains(tracked.keyIndex) {
                switch cells[tracked.keyIndex].kind {
                case .character(let ch):
                    setHighlight(false, at: tracked.keyIndex)
                    // Protect variant symbols near screen edges (e.g. 0, “, ”, ！) from iOS edge-gesture cancellation
                    if !tracked.committed && isBriefTap && tracked.activeVariants == nil {
                        onCommitKey?(ch)
                    }
                case .space:
                    cancelSpaceTrackpad()
                    resetSpaceVisual(at: tracked.keyIndex)
                    // Protect Spacebar right above Home Indicator from bottom-edge gesture cancellation
                    if !tracked.committed && !tracked.isDraggingCursor && isBriefTap {
                        onSpaceTap?()
                    }
                case .backspace:
                    setHighlight(false, at: tracked.keyIndex)
                    stopBackspaceRepeat()
                    resetBackspaceIcon(at: tracked.keyIndex)
                default:
                    setHighlight(false, at: tracked.keyIndex)
                }
            }
        }
        refreshCalloutVisibility()
    }

    private func setHighlight(_ highlighted: Bool, at index: Int) {
        guard cells.indices.contains(index) else { return }
        switch cells[index].kind {
        case .character, .space:
            cells[index].cap.setColors(fill: highlighted ? palette.letterPressed : palette.letterFill, rim: palette.keyBottomRim)
        case .shift:
            let active = (isShifted || isCapsLocked) && page == .letters
            let rest = active ? UIColor.white : palette.modifierFill
            cells[index].cap.setColors(fill: highlighted ? palette.modifierPressed : rest, rim: palette.keyBottomRim)
        case .returnKey:
            let rest = returnProminent ? UIColor.systemBlue : palette.modifierFill
            cells[index].cap.setColors(fill: highlighted ? palette.modifierPressed : rest, rim: palette.keyBottomRim)
        case .backspace, .toggleSymbols, .toggleLang, .globe:
            cells[index].cap.setColors(fill: highlighted ? palette.modifierPressed : palette.modifierFill, rim: palette.keyBottomRim)
        }
    }

    private func resetSpaceVisual(at index: Int) {
        guard cells.indices.contains(index) else { return }
        cells[index].label?.text = spaceTitle
        cells[index].label?.textColor = palette.labelColor
        cells[index].cap.setColors(fill: palette.letterFill, rim: palette.keyBottomRim)
    }

    private func resetBackspaceIcon(at index: Int) {
        guard cells.indices.contains(index) else { return }
        cells[index].imageView?.image = UIImage(systemName: "delete.left", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .regular))
        cells[index].imageView?.tintColor = palette.labelColor
    }

    private func scheduleSpaceTrackpad(for touch: UITouch, keyIndex: Int) {
        cancelSpaceTrackpad()
        let item = DispatchWorkItem { [weak self] in
            guard let self,
                  let live = self.activeTouches[touch],
                  !live.committed,
                  live.keyIndex == keyIndex,
                  self.cells.indices.contains(keyIndex) else { return }
            live.isDraggingCursor = true
            self.cells[keyIndex].label?.text = "◀ 移动光标 ▶"
            self.cells[keyIndex].label?.textColor = .systemBlue
            self.cells[keyIndex].cap.setColors(fill: UIColor.systemBlue.withAlphaComponent(0.18), rim: self.palette.keyBottomRim)
            self.onSpaceStartTrackpad?()
        }
        spaceTrackpadWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32, execute: item)
    }

    private func cancelSpaceTrackpad() {
        spaceTrackpadWorkItem?.cancel()
        spaceTrackpadWorkItem = nil
    }

    private func scheduleLongPressIfAvailable(for touch: UITouch, tracked: TrackedTouch, keyIndex: Int, keyText: String) {
        guard let variants = Self.longPressVariants[keyText], variants.count > 1 else { return }
        cancelLongPress()
        let item = DispatchWorkItem { [weak self] in
            guard let self,
                  let live = self.activeTouches[touch],
                  !live.committed,
                  live.keyIndex == keyIndex,
                  self.cells.indices.contains(keyIndex) else { return }
            live.activeVariants = variants
            live.selectedVariantIndex = 0
            self.calloutContainer.isHidden = true
            self.showVariantBar(for: keyIndex, variants: variants)
        }
        longPressWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.34, execute: item)
    }

    private func cancelLongPress() {
        longPressWorkItem?.cancel()
        longPressWorkItem = nil
    }

    private func showVariantBar(for index: Int, variants: [String]) {
        guard cells.indices.contains(index) else { return }
        variantLabels.forEach { $0.removeFromSuperview() }
        variantLabels.removeAll(keepingCapacity: true)

        let rect = cells[index].frame
        let itemW: CGFloat = 38
        let barH: CGFloat = 46
        let padX: CGFloat = 6
        let barW = CGFloat(variants.count) * itemW + padX * 2
        let bx = min(max(rect.midX - barW / 2, 4), max(4, bounds.width - barW - 4))
        let by = rect.minY - barH - 6
        variantBar.frame = CGRect(x: bx, y: by, width: barW, height: barH)

        for (i, v) in variants.enumerated() {
            let lbl = UILabel(frame: CGRect(x: padX + CGFloat(i) * itemW, y: 4, width: itemW, height: barH - 8))
            lbl.text = v
            lbl.textAlignment = .center
            lbl.font = .systemFont(ofSize: 20, weight: .regular)
            lbl.layer.cornerRadius = 6
            lbl.layer.masksToBounds = true
            variantBar.addSubview(lbl)
            variantLabels.append(lbl)
        }
        updateVariantHighlight(selectedIndex: 0)
        variantBar.isHidden = false
        bringSubviewToFront(variantBar)
    }

    private func updateVariantHighlight(selectedIndex: Int) {
        for (i, lbl) in variantLabels.enumerated() {
            if i == selectedIndex {
                lbl.backgroundColor = .systemBlue
                lbl.textColor = .white
            } else {
                lbl.backgroundColor = .clear
                lbl.textColor = palette.labelColor
            }
        }
    }

    private func hideVariantBar() {
        variantBar.isHidden = true
        variantLabels.forEach { $0.removeFromSuperview() }
        variantLabels.removeAll(keepingCapacity: true)
    }

    private func showCallout(for index: Int, text: String) {
        guard cells.indices.contains(index) else { return }
        let rect = cells[index].frame
        let cw: CGFloat = max(48, rect.width + 14)
        let ch: CGFloat = 54
        let cx = min(max(rect.midX - cw / 2, 2), bounds.width - cw - 2)
        let cy = rect.minY - ch - 4
        calloutContainer.frame = CGRect(x: cx, y: cy, width: cw, height: ch)
        var cf = calloutContainer.bounds
        let off = OpticalGlyphCenterer.offset(for: text, font: calloutLabel.font)
        cf.origin.x += off.x
        cf.origin.y += off.y
        calloutLabel.frame = cf
        calloutLabel.text = text
        calloutContainer.isHidden = false
        bringSubviewToFront(calloutContainer)
    }

    private func refreshCalloutVisibility() {
        let newest = activeTouches.values
            .filter { tracked in
                guard cells.indices.contains(tracked.keyIndex), tracked.activeVariants == nil else { return false }
                if case .character = cells[tracked.keyIndex].kind { return true }
                return false
            }
            .max { $0.startTime < $1.startTime }
        if let tracked = newest, case .character(let ch) = cells[tracked.keyIndex].kind {
            showCallout(for: tracked.keyIndex, text: ch)
            return
        }
        calloutContainer.isHidden = true
    }

    private func startBackspaceRepeat() {
        stopBackspaceRepeat()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.backspaceTimer = Timer.scheduledTimer(withTimeInterval: 0.07, repeats: true) { [weak self] _ in
                self?.onDeleteOne?()
            }
        }
        backspaceDelayWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.38, execute: item)
    }

    private func stopBackspaceRepeat() {
        backspaceDelayWorkItem?.cancel()
        backspaceDelayWorkItem = nil
        backspaceTimer?.invalidate()
        backspaceTimer = nil
    }
}

// MARK: - Native UIKit 9-Key (T9) View

private final class NativeT9GridView: UIView, UITableViewDataSource, UITableViewDelegate {
    var onDigit: ((String) -> Void)?
    var onSymbol: ((String) -> Void)?
    var onSelectSyllable: ((String) -> Void)?
    var onDeleteOne: (() -> Void)?
    var onDeleteWordSwipe: (() -> Void)?
    var onClearOrPeriod: (() -> Void)?
    var onAIConvert: (() -> Void)?

    private let railTable = UITableView(frame: .zero, style: .plain)
    private var digitButtons: [(UIButton, FastKeyCapView, UILabel, UILabel)] = []
    private let deleteCap = FastKeyCapView()
    private let deleteIcon = UIImageView()
    private let clearBtn = UIButton(type: .system)
    private let clearCap = FastKeyCapView()
    private let aiBtn = UIButton(type: .system)
    private let aiCap = FastKeyCapView()

    private let railPuncts = ["，", "。", "？", "！", "、", "：", "；", "“", "”"]
    private var syllables: [String] = []
    private var selectedSyllable: String?
    private var isComposing = false
    private var useChinesePunct = true
    private var palette = NativePalette(isDark: false)

    private var deleteStartX: CGFloat = 0
    private var deleteSwiped = false
    private var deleteDelay: DispatchWorkItem?
    private var deleteTimer: Timer?

    private let t9Specs: [(String, String)] = [
        ("1", "，。？！"), ("2", "ABC"), ("3", "DEF"),
        ("4", "GHI"), ("5", "JKL"), ("6", "MNO"),
        ("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ")
    ]

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isMultipleTouchEnabled = true

        railTable.dataSource = self
        railTable.delegate = self
        railTable.backgroundColor = .clear
        railTable.separatorStyle = .none
        railTable.showsVerticalScrollIndicator = false
        railTable.delaysContentTouches = false
        railTable.rowHeight = 35
        railTable.register(UITableViewCell.self, forCellReuseIdentifier: "rail")
        disableScrollEdgeEffects(railTable)
        addSubview(railTable)

        for (idx, spec) in t9Specs.enumerated() {
            let cap = FastKeyCapView()
            let btn = UIButton(type: .custom)
            btn.tag = idx
            btn.addTarget(self, action: #selector(t9Down(_:)), for: .touchDown)
            btn.addTarget(self, action: #selector(t9Up(_:)), for: [.touchUpInside, .touchUpOutside, .touchCancel])
            let top = UILabel()
            top.text = spec.1
            top.textAlignment = .center
            top.font = .systemFont(ofSize: 15, weight: .regular)
            top.isUserInteractionEnabled = false
            let sub = UILabel()
            sub.text = spec.0
            sub.textAlignment = .center
            sub.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
            sub.isUserInteractionEnabled = false
            addSubview(cap)
            addSubview(btn)
            btn.addSubview(top)
            btn.addSubview(sub)
            digitButtons.append((btn, cap, top, sub))
        }

        deleteCap.isUserInteractionEnabled = true
        deleteIcon.image = UIImage(systemName: "delete.left", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .regular))
        deleteIcon.contentMode = .center
        deleteCap.addSubview(deleteIcon)
        addSubview(deleteCap)

        addSubview(clearCap)
        clearBtn.titleLabel?.font = .systemFont(ofSize: 15)
        clearBtn.addTarget(self, action: #selector(tapClearOrPeriod), for: .touchDown)
        addSubview(clearBtn)

        addSubview(aiCap)
        aiBtn.setTitle("AI 转", for: .normal)
        aiBtn.titleLabel?.font = .systemFont(ofSize: 14, weight: .medium)
        aiBtn.setTitleColor(.white, for: .normal)
        aiBtn.addTarget(self, action: #selector(tapAI), for: .touchUpInside)
        addSubview(aiBtn)
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { stopDeleteRepeat() }

    func update(syllables: [String], selected: String?, isComposing: Bool, useChinesePunct: Bool, palette: NativePalette) {
        self.syllables = syllables
        self.selectedSyllable = selected
        self.isComposing = isComposing
        self.useChinesePunct = useChinesePunct
        self.palette = palette

        for (_, cap, top, sub) in digitButtons {
            cap.setColors(fill: palette.letterFill, rim: palette.keyBottomRim)
            top.textColor = palette.labelColor
            sub.textColor = palette.secondaryLabel
        }
        deleteCap.setColors(fill: palette.modifierFill, rim: palette.keyBottomRim)
        deleteIcon.tintColor = palette.labelColor
        clearCap.setColors(fill: palette.modifierFill, rim: palette.keyBottomRim)
        clearBtn.setTitleColor(palette.labelColor, for: .normal)
        clearBtn.setTitle(isComposing ? "重输" : (useChinesePunct ? "。" : "."), for: .normal)
        aiCap.setColors(fill: .systemBlue, rim: palette.keyBottomRim)
        railTable.reloadData()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        guard w > 40 else { return }
        let side: CGFloat = 7.0
        let gap: CGFloat = 6.7
        let railW: CGFloat = 54
        let rightW: CGFloat = 60
        let keyH: CGFloat = 43
        let rowGap: CGFloat = 11

        railTable.frame = CGRect(x: side, y: 0, width: railW, height: 151)

        let gridX = side + railW + gap
        let gridW = w - gridX - gap - rightW - side
        let cellW = (gridW - gap * 2) / 3
        for (i, tuple) in digitButtons.enumerated() {
            let r = i / 3
            let c = i % 3
            let rect = CGRect(x: gridX + CGFloat(c) * (cellW + gap), y: CGFloat(r) * (keyH + rowGap), width: cellW, height: keyH)
            tuple.1.frame = rect
            tuple.0.frame = rect
            tuple.2.frame = CGRect(x: 2, y: 5, width: rect.width - 4, height: 20)
            tuple.3.frame = CGRect(x: 2, y: 26, width: rect.width - 4, height: 13)
        }

        let rightX = w - side - rightW
        deleteCap.frame = CGRect(x: rightX, y: 0, width: rightW, height: keyH)
        deleteIcon.frame = deleteCap.bounds
        let r1 = CGRect(x: rightX, y: keyH + rowGap, width: rightW, height: keyH)
        clearCap.frame = r1; clearBtn.frame = r1
        let r2 = CGRect(x: rightX, y: (keyH + rowGap) * 2, width: rightW, height: keyH)
        aiCap.frame = r2; aiBtn.frame = r2
    }

    @objc private func t9Down(_ sender: UIButton) {
        let idx = sender.tag
        digitButtons[idx].1.setColors(fill: palette.letterPressed, rim: palette.keyBottomRim)
        let digit = t9Specs[idx].0
        if digit == "1" {
            onSymbol?(useChinesePunct ? "，" : ",")
        } else {
            onDigit?(digit)
        }
    }

    @objc private func t9Up(_ sender: UIButton) {
        let idx = sender.tag
        digitButtons[idx].1.setColors(fill: palette.letterFill, rim: palette.keyBottomRim)
    }

    @objc private func tapClearOrPeriod() { onClearOrPeriod?() }
    @objc private func tapAI() { onAIConvert?() }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = touches.first, deleteCap.frame.contains(t.location(in: self)) else { return }
        deleteStartX = t.location(in: self).x
        deleteSwiped = false
        deleteCap.setColors(fill: palette.modifierPressed, rim: palette.keyBottomRim)
        onDeleteOne?()
        startDeleteRepeat()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = touches.first, !deleteSwiped else { return }
        if t.location(in: self).x - deleteStartX < -36 {
            deleteSwiped = true
            stopDeleteRepeat()
            onDeleteWordSwipe?()
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        stopDeleteRepeat()
        deleteCap.setColors(fill: palette.modifierFill, rim: palette.keyBottomRim)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        stopDeleteRepeat()
        deleteCap.setColors(fill: palette.modifierFill, rim: palette.keyBottomRim)
    }

    private func startDeleteRepeat() {
        stopDeleteRepeat()
        let item = DispatchWorkItem { [weak self] in
            self?.deleteTimer = Timer.scheduledTimer(withTimeInterval: 0.07, repeats: true) { [weak self] _ in
                self?.onDeleteOne?()
            }
        }
        deleteDelay = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.38, execute: item)
    }

    private func stopDeleteRepeat() {
        deleteDelay?.cancel(); deleteDelay = nil
        deleteTimer?.invalidate(); deleteTimer = nil
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        syllables.isEmpty ? railPuncts.count : syllables.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "rail", for: indexPath)
        cell.backgroundColor = .clear
        cell.selectionStyle = .none
        let text = syllables.isEmpty ? railPuncts[indexPath.row] : syllables[indexPath.row]
        let selected = !syllables.isEmpty && text == selectedSyllable
        var cfg = cell.defaultContentConfiguration()
        cfg.text = text
        cfg.textProperties.alignment = .center
        cfg.textProperties.font = .systemFont(ofSize: syllables.isEmpty ? 16 : 14, weight: selected ? .semibold : .regular)
        cfg.textProperties.color = selected ? .systemBlue : palette.labelColor
        cell.contentConfiguration = cfg
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        if syllables.isEmpty {
            onSymbol?(railPuncts[indexPath.row])
        } else {
            onSelectSyllable?(syllables[indexPath.row])
        }
    }
}

// MARK: - Pure-UIKit Cross-Device Clipboard Panel

private final class ClipboardItemCell: UITableViewCell {
    static let reuseID = "ClipboardItemCell"

    private let cardView = UIView()
    private let deviceBadge = UILabel()
    private let timeLabel = UILabel()
    private let previewLabel = UILabel()
    private var palette = NativePalette(isDark: false)

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        selectionStyle = .none

        cardView.layer.cornerRadius = 8
        cardView.layer.cornerCurve = .continuous
        contentView.addSubview(cardView)

        deviceBadge.font = .systemFont(ofSize: 10.5, weight: .semibold)
        deviceBadge.textAlignment = .center
        deviceBadge.layer.cornerRadius = 5
        deviceBadge.layer.masksToBounds = true
        cardView.addSubview(deviceBadge)

        timeLabel.font = .systemFont(ofSize: 10.5, weight: .regular)
        timeLabel.textAlignment = .right
        cardView.addSubview(timeLabel)

        previewLabel.font = .systemFont(ofSize: 13.5, weight: .regular)
        previewLabel.numberOfLines = 2
        previewLabel.lineBreakMode = .byTruncatingTail
        cardView.addSubview(previewLabel)
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(item: SyncedClipboardItem, palette: NativePalette) {
        self.palette = palette
        cardView.backgroundColor = palette.letterFill
        deviceBadge.text = item.displayDeviceName
        deviceBadge.textColor = .systemBlue
        deviceBadge.backgroundColor = UIColor.systemBlue.withAlphaComponent(palette.isDark ? 0.22 : 0.12)
        timeLabel.text = item.relativeTimeText
        timeLabel.textColor = palette.secondaryLabel
        previewLabel.text = item.displayPreview
        previewLabel.textColor = palette.labelColor
        setNeedsLayout()
    }

    override func setHighlighted(_ highlighted: Bool, animated: Bool) {
        super.setHighlighted(highlighted, animated: animated)
        cardView.backgroundColor = highlighted ? palette.letterPressed : palette.letterFill
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        cardView.frame = contentView.bounds.insetBy(dx: 8, dy: 3)
        let cw = cardView.bounds.width
        let ch = cardView.bounds.height
        let padX: CGFloat = 8

        let timeW: CGFloat = 64
        timeLabel.frame = CGRect(x: cw - padX - timeW, y: 5, width: timeW, height: 15)

        let badgeText = deviceBadge.text ?? ""
        let badgeMeasured = ceil((badgeText as NSString).size(withAttributes: [.font: deviceBadge.font!]).width) + 10
        let maxBadgeW = max(40, cw - padX * 2 - timeW - 6)
        deviceBadge.frame = CGRect(x: padX, y: 5, width: min(badgeMeasured, maxBadgeW), height: 15)

        previewLabel.frame = CGRect(x: padX, y: 22, width: max(20, cw - padX * 2), height: max(18, ch - 26))
    }
}

private final class ClipboardPanelView: UIView, UITableViewDataSource, UITableViewDelegate {
    var onSelectItem: ((SyncedClipboardItem) -> Void)?
    var onPushLocal: (() -> Void)?
    var onRefresh: (() -> Void)?
    var onClose: (() -> Void)?

    private let topBar = UIView()
    private let titleLabel = UILabel()
    private let pushBtn = UIButton(type: .system)
    private let refreshBtn = UIButton(type: .system)
    private let closeBtn = UIButton(type: .system)
    private let divider = UIView()
    private let statusLabel = UILabel()
    private let tableView = UITableView(frame: .zero, style: .plain)

    private var items: [SyncedClipboardItem] = []
    private var statusText: String = ""
    private var palette = NativePalette(isDark: false)

    override init(frame: CGRect) {
        super.init(frame: frame)

        titleLabel.text = "跨端剪贴板 · E2EE"
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        topBar.addSubview(titleLabel)

        pushBtn.setTitle("推送本机", for: .normal)
        pushBtn.titleLabel?.font = .systemFont(ofSize: 11.5, weight: .semibold)
        pushBtn.setTitleColor(.systemBlue, for: .normal)
        pushBtn.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.16)
        pushBtn.layer.cornerRadius = 11
        pushBtn.addTarget(self, action: #selector(tapPush), for: .touchUpInside)
        topBar.addSubview(pushBtn)

        refreshBtn.setImage(
            UIImage(systemName: "arrow.clockwise", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .medium)),
            for: .normal
        )
        refreshBtn.layer.cornerRadius = 11
        refreshBtn.addTarget(self, action: #selector(tapRefresh), for: .touchUpInside)
        topBar.addSubview(refreshBtn)

        closeBtn.setTitle("关闭", for: .normal)
        closeBtn.titleLabel?.font = .systemFont(ofSize: 12, weight: .medium)
        closeBtn.layer.cornerRadius = 11
        closeBtn.addTarget(self, action: #selector(tapClose), for: .touchUpInside)
        topBar.addSubview(closeBtn)

        addSubview(topBar)
        addSubview(divider)

        statusLabel.font = .systemFont(ofSize: 11, weight: .regular)
        statusLabel.numberOfLines = 3
        statusLabel.textAlignment = .center
        statusLabel.adjustsFontSizeToFitWidth = true
        statusLabel.minimumScaleFactor = 0.85
        addSubview(statusLabel)

        tableView.backgroundColor = .clear
        tableView.separatorStyle = .none
        tableView.rowHeight = 64
        tableView.delaysContentTouches = false
        tableView.showsVerticalScrollIndicator = true
        tableView.dataSource = self
        tableView.delegate = self
        tableView.register(ClipboardItemCell.self, forCellReuseIdentifier: ClipboardItemCell.reuseID)
        disableScrollEdgeEffects(tableView)
        addSubview(tableView)
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(items: [SyncedClipboardItem], statusText: String, palette: NativePalette) {
        self.items = items
        self.statusText = statusText
        self.palette = palette

        backgroundColor = palette.isDark
            ? UIColor(white: 0.14, alpha: 0.96)
            : UIColor(red: 0.82, green: 0.84, blue: 0.86, alpha: 0.96)
        titleLabel.textColor = palette.labelColor
        refreshBtn.tintColor = palette.secondaryLabel
        refreshBtn.backgroundColor = palette.pillFill
        closeBtn.setTitleColor(palette.secondaryLabel, for: .normal)
        closeBtn.backgroundColor = palette.pillFill
        divider.backgroundColor = palette.separator

        let trimmedStatus = statusText.trimmingCharacters(in: .whitespacesAndNewlines)
        let e2eeHint = "AES-256-GCM 端到端加密同步，主机仅存密文，验证码/密码/密钥均可安全跨端粘贴"
        if items.isEmpty {
            statusLabel.numberOfLines = 0
            statusLabel.text = trimmedStatus.isEmpty
                ? "暂无跨端剪贴板内容\n\(e2eeHint)"
                : "\(trimmedStatus)\n\(e2eeHint)"
            statusLabel.isHidden = false
            statusLabel.textColor = trimmedStatus.contains("需要") || trimmedStatus.contains("失败") || trimmedStatus.contains("超过")
                ? .systemOrange
                : palette.secondaryLabel
        } else if !trimmedStatus.isEmpty {
            statusLabel.numberOfLines = 1
            statusLabel.text = trimmedStatus
            statusLabel.isHidden = false
            if trimmedStatus.contains("已推送") || trimmedStatus.contains("已同步") {
                statusLabel.textColor = .systemBlue
            } else if trimmedStatus.contains("需要") || trimmedStatus.contains("失败") || trimmedStatus.contains("为空") || trimmedStatus.contains("超过") {
                statusLabel.textColor = .systemOrange
            } else {
                statusLabel.textColor = palette.secondaryLabel
            }
        } else {
            statusLabel.numberOfLines = 1
            statusLabel.text = e2eeHint
            statusLabel.isHidden = false
            statusLabel.textColor = palette.secondaryLabel
        }

        tableView.isHidden = items.isEmpty
        tableView.reloadData()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        let h = bounds.height
        guard w > 40 else { return }

        let topH: CGFloat = 34
        topBar.frame = CGRect(x: 0, y: 0, width: w, height: topH)
        let btnH: CGFloat = 22
        let btnY: CGFloat = (topH - btnH) / 2
        let closeW: CGFloat = 42
        let refreshW: CGFloat = 28
        let pushW: CGFloat = 64

        closeBtn.frame = CGRect(x: w - 8 - closeW, y: btnY, width: closeW, height: btnH)
        refreshBtn.frame = CGRect(x: closeBtn.frame.minX - 6 - refreshW, y: btnY, width: refreshW, height: btnH)
        pushBtn.frame = CGRect(x: refreshBtn.frame.minX - 6 - pushW, y: btnY, width: pushW, height: btnH)
        titleLabel.frame = CGRect(x: 10, y: 0, width: max(40, pushBtn.frame.minX - 16), height: topH)

        divider.frame = CGRect(x: 0, y: topH, width: w, height: 0.5)

        let bodyY = topH + 1
        let bodyH = max(0, h - bodyY)
        if items.isEmpty {
            statusLabel.frame = CGRect(x: 16, y: bodyY, width: w - 32, height: bodyH)
            tableView.frame = CGRect(x: 0, y: bodyY, width: w, height: bodyH)
        } else if !statusLabel.isHidden {
            let statusH: CGFloat = 20
            statusLabel.frame = CGRect(x: 10, y: bodyY + 2, width: w - 20, height: statusH)
            tableView.frame = CGRect(x: 0, y: bodyY + statusH + 2, width: w, height: max(0, bodyH - statusH - 2))
        } else {
            tableView.frame = CGRect(x: 0, y: bodyY + 2, width: w, height: max(0, bodyH - 2))
        }
    }

    @objc private func tapPush() { onPushLocal?() }
    @objc private func tapRefresh() { onRefresh?() }
    @objc private func tapClose() { onClose?() }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        items.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: ClipboardItemCell.reuseID, for: indexPath) as! ClipboardItemCell
        cell.configure(item: items[indexPath.row], palette: palette)
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard items.indices.contains(indexPath.row) else { return }
        onSelectItem?(items[indexPath.row])
    }
}

// MARK: - Complete Pure-UIKit 120Hz Keyboard Root View

final class KeyboardRootView: UIView, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout {
    // Callbacks wired to KeyboardViewController
    var onKeyTouch: (() -> Void)?
    var onLetterDownFeedback: (() -> Void)?
    var onCommitLetter: ((String) -> Void)?
    var onCommitSymbol: ((String, Bool) -> Void)?
    var onT9Digit: ((String) -> Void)?
    var onSelectT9Syllable: ((String) -> Void)?
    var onShiftOrPunctToggle: (() -> Void)?
    var onDeleteOne: (() -> Void)?
    var onDeleteWordSwipe: (() -> Void)?
    var onClearOrPeriod: (() -> Void)?
    var onToggleSymbols: (() -> Void)?
    var onToggleChineseEnglish: (() -> Void)?
    var onNextKeyboard: (() -> Void)?
    var onSpaceTap: (() -> Void)?
    var onSpaceMoveCursor: ((Int) -> Void)?
    var onSpaceStartTrackpad: (() -> Void)?
    var onReturnTap: (() -> Void)?
    var onTriggerAction: ((TransformAction) -> Void)?
    var onToggleClipboard: (() -> Void)?
    var onSelectClipboardItem: ((SyncedClipboardItem) -> Void)?
    var onPushLocalClipboard: (() -> Void)?
    var onRefreshClipboard: (() -> Void)?
    var onCloseClipboard: (() -> Void)?
    var onTogglePreview: (() -> Void)?
    var onToggleLayout: (() -> Void)?
    var onCycleScheme: (() -> Void)?
    var onCycleModel: (() -> Void)?
    var onImportConfig: (() -> Void)?
    var onSelectPrediction: ((String) -> Void)?
    var onSelectLocalCandidate: ((Int) -> Void)?
    var onSelectAICandidate: ((Int) -> Void)?
    var onClearComposing: (() -> Void)?
    var onRevertAI: (() -> Void)?
    var onCancelAI: (() -> Void)?
    var onDismissError: (() -> Void)?
    var onControlCandidate: ((Int, CandidateControlAction) -> Void)?
    var isCandidatePinned: ((Int) -> Bool)?
    var privateSpaceTitle: String?
    var hasContextForControl: Bool = false
    var onAdaptiveLetterCommitted: ((AdaptiveHitResolution, [Float], String, CGFloat) -> (probs: [Float], confidence: Float, contextSignature: String)?)?

    var canvasWidth: CGFloat { keyboardCanvas.bounds.width }

    private let row1 = ["q","w","e","r","t","y","u","i","o","p"]
    private let row2 = ["a","s","d","f","g","h","j","k","l"]
    private let row3 = ["z","x","c","v","b","n","m"]

    // 100% Native iOS 123 (Page 1) & #+= (Page 2) symbol tables (Simplified Chinese & US English)
    private let numRow1 = ["1","2","3","4","5","6","7","8","9","0"]
    private let numCnRow2 = ["-","/","：","；","（","）","￥","@","“","”"]
    private let numCnRow3 = ["。","，","、","？","！","."]
    private let symCnRow1 = ["【","】","｛","｝","#","%","^","*","+","="]
    private let symCnRow2 = ["_","—","\\","｜","～","《","》","€","&","·"]
    private let symCnRow3 = ["。","，","、","？","！","."]

    private let numEnRow2 = ["-","/",":",";","(",")","$","&","@","\""]
    private let numEnRow3 = [".",",","?","!","'"]
    private let symEnRow1 = ["[","]","{","}","#","%","^","*","+","="]
    private let symEnRow2 = ["_","\\","|","~","<",">","€","£","¥","•"]
    private let symEnRow3 = [".",",","?","!","'"]

    private let quickCnPuncts = ["，", "。", "？", "！", "、", "：", "；", "“", "”"]
    private let quickEnPuncts = [",", ".", "?", "!", ":", ";", "-", "/", "'"]

    private var palette: NativePalette {
        NativePalette(isDark: traitCollection.userInterfaceStyle == .dark)
    }

    // Current rendered state
    private var barState: KeyboardBarState = .idle
    private var keyboardPage: KeyboardPage = .letters
    private var isShifted = false
    private var isCapsLocked = false
    private var isChineseMode = true
    private var useChinesePunct = true
    private var layoutMode: KeyboardLayoutMode = .qwerty26
    private var pinyinScheme: PinyinScheme = .quanpin
    private var previewEnabled = false
    private var activeModelName = "跟随主机默认"
    private var isUsingAppGroup = false
    private var hasActiveComposing = false
    private var needsGlobeKey = false
    private var returnKeyTitle = "换行"
    private var returnKeyProminent = false
    private var t9Syllables: [String] = []
    private var selectedT9Syllable: String?
    private var nextWordPredictions: [String] = []
    private var adaptiveEnabled = false
    private var adaptiveDebugOverlay = false
    private var adaptiveProbs: [Float] = []
    private var adaptiveConfidence: Float = 0
    private var adaptiveContextSignature = ""

    // Header subviews (54pt total: 22pt top meta row + 32pt horizontal UICollectionView)
    private let headerContainer = UIView()
    private let idleToolsRow = UIStackView()
    private let convertBtn = UIButton(type: .system)
    private let polishBtn = UIButton(type: .system)
    private let translateBtn = UIButton(type: .system)
    private let clipboardBtn = UIButton(type: .system)
    private let previewBtn = UIButton(type: .system)
    private let layoutBtn = UIButton(type: .system)
    private let schemeBtn = UIButton(type: .system)
    private let modelBtn = UIButton(type: .system)
    private let importBtn = UIButton(type: .system)

    private let composingMetaRow = UIView()
    private let pinyinLabel = UILabel()
    private let aiWholeBtn = UIButton(type: .system)
    private let clearPinyinBtn = UIButton(type: .system)

    private let aiReadyMetaRow = UIView()
    private let aiTitleLabel = UILabel()
    private let aiLatencyLabel = UILabel()
    private let revertBtn = UIButton(type: .system)

    private let candidateCollection: UICollectionView
    private let expandBtn = UIButton(type: .system)
    private let expandDivider = UIView()

    // Full scrollable multi-row candidate drawer (native iOS ⌄ expand panel)
    private let expandedPanel = UIView()
    private let expandedGridCollection: UICollectionView
    private var isCandidatesExpanded = false

    // Pure-UIKit cross-device clipboard overlay (same frame as expandedPanel)
    private let clipboardPanel = ClipboardPanelView()
    private var isClipboardVisible = false
    private var clipboardItems: [SyncedClipboardItem] = []
    private var clipboardStatus = ""

    private let statusBanner = UIView()
    private let statusSpinner = UIActivityIndicatorView(style: .medium)
    private let statusLabel = UILabel()
    private let statusActionBtn = UIButton(type: .system)

    // Inline long-press candidate control overlay (pure UIKit inside header, no UIAlertController)
    private struct CandidateControlSession {
        let index: Int
        let title: String
        let isPredictionMode: Bool
    }
    private let candidateControlOverlay = UIView()
    private let controlTitleLabel = UILabel()
    private let controlScrollView = UIScrollView()
    private let controlButtonsStack = UIStackView()
    private var activeControlSession: CandidateControlSession?
    private var controlActionBindings: [Int: CandidateControlAction] = [:]
    private let controlHaptic = UIImpactFeedbackGenerator(style: .light)

    // Unified 4-row keyboard canvas + T9 overlay
    private let keyboardCanvas = NativeKeyboardCanvasView()
    private let t9Grid = NativeT9GridView()

    // Data backing the reused candidate UICollectionView
    private enum StripMode {
        case idleStrip(predictions: [String], puncts: [String])
        case localCandidates([LocalCandidate])
        case aiCandidates([String], selectedIndex: Int)
    }
    private var stripMode: StripMode = .idleStrip(predictions: [], puncts: [])
    private var lastStripSignature: String = ""

    override init(frame: CGRect) {
        let flow = UICollectionViewFlowLayout()
        flow.scrollDirection = .horizontal
        flow.minimumInteritemSpacing = 0
        flow.minimumLineSpacing = 0
        self.candidateCollection = UICollectionView(frame: .zero, collectionViewLayout: flow)

        let gridFlow = UICollectionViewFlowLayout()
        gridFlow.scrollDirection = .vertical
        gridFlow.minimumInteritemSpacing = 6
        gridFlow.minimumLineSpacing = 8
        gridFlow.sectionInset = UIEdgeInsets(top: 8, left: 8, bottom: 14, right: 8)
        self.expandedGridCollection = UICollectionView(frame: .zero, collectionViewLayout: gridFlow)

        super.init(frame: frame)
        backgroundColor = .clear
        isMultipleTouchEnabled = true
        clipsToBounds = false
        setupHierarchy()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func setupHierarchy() {
        // 1. Header
        headerContainer.backgroundColor = .clear
        addSubview(headerContainer)

        // Idle toolbar
        idleToolsRow.axis = .horizontal
        idleToolsRow.alignment = .center
        idleToolsRow.spacing = 4
        configurePillButton(convertBtn, title: "AI 转", tint: .systemBlue, action: #selector(tapConvert))
        configurePillButton(polishBtn, title: "润色", tint: .systemPurple, action: #selector(tapPolish))
        configurePillButton(translateBtn, title: "翻译", tint: .systemTeal, action: #selector(tapTranslate))

        let spacer = UIView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        clipboardBtn.addTarget(self, action: #selector(tapClipboard), for: .touchUpInside)
        clipboardBtn.layer.cornerRadius = 11
        clipboardBtn.translatesAutoresizingMaskIntoConstraints = false
        clipboardBtn.widthAnchor.constraint(equalToConstant: 24).isActive = true

        previewBtn.addTarget(self, action: #selector(tapPreview), for: .touchUpInside)
        previewBtn.layer.cornerRadius = 11
        previewBtn.translatesAutoresizingMaskIntoConstraints = false
        previewBtn.widthAnchor.constraint(equalToConstant: 24).isActive = true

        layoutBtn.titleLabel?.font = .systemFont(ofSize: 11.5, weight: .medium)
        layoutBtn.addTarget(self, action: #selector(tapLayout), for: .touchUpInside)
        layoutBtn.layer.cornerRadius = 11
        layoutBtn.contentEdgeInsets = UIEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
        layoutBtn.setContentCompressionResistancePriority(.required, for: .horizontal)

        schemeBtn.titleLabel?.font = .systemFont(ofSize: 11.5, weight: .medium)
        schemeBtn.addTarget(self, action: #selector(tapScheme), for: .touchUpInside)
        schemeBtn.layer.cornerRadius = 11
        schemeBtn.contentEdgeInsets = UIEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
        schemeBtn.setContentCompressionResistancePriority(.required, for: .horizontal)

        modelBtn.titleLabel?.font = .systemFont(ofSize: 11, weight: .medium)
        modelBtn.titleLabel?.lineBreakMode = .byTruncatingTail
        modelBtn.addTarget(self, action: #selector(tapModel), for: .touchUpInside)
        modelBtn.layer.cornerRadius = 11
        modelBtn.contentEdgeInsets = UIEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
        modelBtn.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        importBtn.setTitle("导入", for: .normal)
        importBtn.titleLabel?.font = .systemFont(ofSize: 11, weight: .medium)
        importBtn.setTitleColor(.systemOrange, for: .normal)
        importBtn.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.16)
        importBtn.layer.cornerRadius = 11
        importBtn.contentEdgeInsets = UIEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
        importBtn.setContentCompressionResistancePriority(.required, for: .horizontal)
        importBtn.addTarget(self, action: #selector(tapImport), for: .touchUpInside)
        importBtn.accessibilityHint = "轻点导入配置，长按查看键盘本地热区统计"
        let statsPress = UILongPressGestureRecognizer(target: self, action: #selector(showTouchStats(_:)))
        statsPress.cancelsTouchesInView = true
        importBtn.addGestureRecognizer(statsPress)

        for v in [convertBtn, polishBtn, translateBtn, spacer, clipboardBtn, previewBtn, layoutBtn, schemeBtn, modelBtn, importBtn] {
            idleToolsRow.addArrangedSubview(v)
        }
        headerContainer.addSubview(idleToolsRow)

        // Composing meta row
        pinyinLabel.font = .systemFont(ofSize: 13.5, weight: .medium)
        pinyinLabel.lineBreakMode = .byTruncatingHead
        aiWholeBtn.setTitle("AI 整句", for: .normal)
        aiWholeBtn.titleLabel?.font = .systemFont(ofSize: 11, weight: .semibold)
        aiWholeBtn.setTitleColor(.white, for: .normal)
        aiWholeBtn.backgroundColor = .systemBlue
        aiWholeBtn.layer.cornerRadius = 10
        aiWholeBtn.addTarget(self, action: #selector(tapConvert), for: .touchUpInside)
        clearPinyinBtn.setImage(UIImage(systemName: "xmark.circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14)), for: .normal)
        clearPinyinBtn.addTarget(self, action: #selector(tapClearComposing), for: .touchUpInside)
        composingMetaRow.addSubview(pinyinLabel)
        composingMetaRow.addSubview(aiWholeBtn)
        composingMetaRow.addSubview(clearPinyinBtn)
        headerContainer.addSubview(composingMetaRow)

        // AI Ready meta row
        aiTitleLabel.text = "AI 候选"
        aiTitleLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        aiLatencyLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        revertBtn.setTitle("还原", for: .normal)
        revertBtn.titleLabel?.font = .systemFont(ofSize: 11.5, weight: .medium)
        revertBtn.layer.cornerRadius = 10
        revertBtn.addTarget(self, action: #selector(tapRevert), for: .touchUpInside)
        aiReadyMetaRow.addSubview(aiTitleLabel)
        aiReadyMetaRow.addSubview(aiLatencyLabel)
        aiReadyMetaRow.addSubview(revertBtn)
        headerContainer.addSubview(aiReadyMetaRow)

        // Shared horizontal candidate collection view
        candidateCollection.backgroundColor = .clear
        candidateCollection.showsHorizontalScrollIndicator = false
        candidateCollection.delaysContentTouches = false
        candidateCollection.canCancelContentTouches = true
        candidateCollection.dataSource = self
        candidateCollection.delegate = self
        candidateCollection.register(CandidateChipCell.self, forCellWithReuseIdentifier: CandidateChipCell.reuseID)
        disableScrollEdgeEffects(candidateCollection)
        let stripLongPress = UILongPressGestureRecognizer(target: self, action: #selector(handleCandidateLongPress(_:)))
        stripLongPress.minimumPressDuration = 0.45
        candidateCollection.addGestureRecognizer(stripLongPress)
        headerContainer.addSubview(candidateCollection)

        expandDivider.isHidden = true
        headerContainer.addSubview(expandDivider)

        expandBtn.isHidden = true
        expandBtn.addTarget(self, action: #selector(tapToggleExpandCandidates), for: .touchUpInside)
        headerContainer.addSubview(expandBtn)

        // Status / loading / error banner
        statusBanner.layer.cornerRadius = 8
        statusBanner.isHidden = true
        statusSpinner.hidesWhenStopped = true
        statusLabel.font = .systemFont(ofSize: 13.5)
        statusLabel.numberOfLines = 2
        statusActionBtn.titleLabel?.font = .systemFont(ofSize: 12.5, weight: .medium)
        statusActionBtn.addTarget(self, action: #selector(tapStatusAction), for: .touchUpInside)
        statusBanner.addSubview(statusSpinner)
        statusBanner.addSubview(statusLabel)
        statusBanner.addSubview(statusActionBtn)
        headerContainer.addSubview(statusBanner)

        // Inline candidate control overlay (sits over headerContainer when long-pressing a candidate)
        candidateControlOverlay.isHidden = true
        candidateControlOverlay.layer.cornerRadius = 8
        candidateControlOverlay.layer.cornerCurve = .continuous
        candidateControlOverlay.layer.borderWidth = 0.5
        controlTitleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        controlTitleLabel.lineBreakMode = .byTruncatingTail
        candidateControlOverlay.addSubview(controlTitleLabel)

        controlScrollView.showsHorizontalScrollIndicator = false
        controlScrollView.delaysContentTouches = false
        disableScrollEdgeEffects(controlScrollView)
        controlButtonsStack.axis = .horizontal
        controlButtonsStack.alignment = .center
        controlButtonsStack.spacing = 6
        controlScrollView.addSubview(controlButtonsStack)
        candidateControlOverlay.addSubview(controlScrollView)
        headerContainer.addSubview(candidateControlOverlay)

        // 2. Unified 4-row keyboard canvas (covers ALL 4 rows with zero dead pixels!)
        keyboardCanvas.onKeyTouch = { [weak self] in self?.onKeyTouch?() }
        keyboardCanvas.onKeyDownFeedback = { [weak self] in self?.onLetterDownFeedback?() }
        keyboardCanvas.onCommitKey = { [weak self] key in
            guard let self else { return }
            self.dismissCandidateControlBar()
            if self.keyboardPage != .letters { self.onCommitSymbol?(key, false) } else { self.onCommitLetter?(key) }
        }
        keyboardCanvas.onAdaptiveLetterCommitted = { [weak self] res, probs, ctx, width in
            self?.onAdaptiveLetterCommitted?(res, probs, ctx, width)
        }
        keyboardCanvas.onLeftModifierTap = { [weak self] in self?.onShiftOrPunctToggle?() }
        keyboardCanvas.onDeleteOne = { [weak self] in
            self?.dismissCandidateControlBar()
            self?.onDeleteOne?()
        }
        keyboardCanvas.onDeleteWordSwipe = { [weak self] in
            self?.dismissCandidateControlBar()
            self?.onDeleteWordSwipe?()
        }
        keyboardCanvas.onToggleSymbols = { [weak self] in
            self?.dismissCandidateControlBar()
            self?.onToggleSymbols?()
        }
        keyboardCanvas.onToggleLang = { [weak self] in
            self?.dismissCandidateControlBar()
            self?.onToggleChineseEnglish?()
        }
        keyboardCanvas.onNextKeyboard = { [weak self] in
            self?.dismissCandidateControlBar()
            self?.onNextKeyboard?()
        }
        keyboardCanvas.onSpaceTap = { [weak self] in
            self?.dismissCandidateControlBar()
            self?.onSpaceTap?()
        }
        keyboardCanvas.onSpaceMoveCursor = { [weak self] delta in self?.onSpaceMoveCursor?(delta) }
        keyboardCanvas.onSpaceStartTrackpad = { [weak self] in self?.onSpaceStartTrackpad?() }
        keyboardCanvas.onReturnTap = { [weak self] in
            self?.dismissCandidateControlBar()
            self?.onReturnTap?()
        }
        addSubview(keyboardCanvas)

        // T9 grid sits above upper 3 rows of keyboardCanvas when active (bottom row stays unified)
        t9Grid.onDigit = { [weak self] d in
            self?.dismissCandidateControlBar()
            self?.onT9Digit?(d)
        }
        t9Grid.onSymbol = { [weak self] s in
            self?.dismissCandidateControlBar()
            self?.onCommitSymbol?(s, true)
        }
        t9Grid.onSelectSyllable = { [weak self] s in
            self?.dismissCandidateControlBar()
            self?.onSelectT9Syllable?(s)
        }
        t9Grid.onDeleteOne = { [weak self] in
            self?.dismissCandidateControlBar()
            self?.onDeleteOne?()
        }
        t9Grid.onDeleteWordSwipe = { [weak self] in
            self?.dismissCandidateControlBar()
            self?.onDeleteWordSwipe?()
        }
        t9Grid.onClearOrPeriod = { [weak self] in
            self?.dismissCandidateControlBar()
            self?.onClearOrPeriod?()
        }
        t9Grid.onAIConvert = { [weak self] in
            self?.dismissCandidateControlBar()
            self?.onTriggerAction?(.convert)
        }
        t9Grid.isHidden = true
        addSubview(t9Grid)

        // Expanded all-candidates scrollable panel (covers keyboard when ⌄ is tapped)
        expandedPanel.isHidden = true
        expandedGridCollection.backgroundColor = .clear
        expandedGridCollection.delaysContentTouches = false
        expandedGridCollection.canCancelContentTouches = true
        expandedGridCollection.showsVerticalScrollIndicator = true
        expandedGridCollection.dataSource = self
        expandedGridCollection.delegate = self
        expandedGridCollection.register(ExpandedCandidateCell.self, forCellWithReuseIdentifier: ExpandedCandidateCell.reuseID)
        disableScrollEdgeEffects(expandedGridCollection)
        let gridLongPress = UILongPressGestureRecognizer(target: self, action: #selector(handleCandidateLongPress(_:)))
        gridLongPress.minimumPressDuration = 0.45
        expandedGridCollection.addGestureRecognizer(gridLongPress)
        expandedPanel.addSubview(expandedGridCollection)
        addSubview(expandedPanel)

        // Cross-device clipboard panel overlay (covers keyboard when toggled open)
        clipboardPanel.isHidden = true
        clipboardPanel.onSelectItem = { [weak self] item in self?.onSelectClipboardItem?(item) }
        clipboardPanel.onPushLocal = { [weak self] in self?.onPushLocalClipboard?() }
        clipboardPanel.onRefresh = { [weak self] in self?.onRefreshClipboard?() }
        clipboardPanel.onClose = { [weak self] in self?.onCloseClipboard?() }
        addSubview(clipboardPanel)
    }

    private func configurePillButton(_ btn: UIButton, title: String, tint: UIColor, action: Selector) {
        btn.setTitle(title, for: .normal)
        btn.titleLabel?.font = .systemFont(ofSize: 11.5, weight: .semibold)
        btn.setTitleColor(tint, for: .normal)
        btn.backgroundColor = tint.withAlphaComponent(0.16)
        btn.layer.cornerRadius = 11
        btn.contentEdgeInsets = UIEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        btn.addTarget(self, action: action, for: .touchUpInside)
    }

    // Fast path for live pinyin text updates (0.01ms, zero view rebuilds, zero flicker)
    func updateComposingDisplayImmediately(_ displayText: String) {
        dismissCandidateControlBar()
        let wasComposing = hasActiveComposing
        hasActiveComposing = !displayText.isEmpty
        if !displayText.isEmpty {
            UIView.performWithoutAnimation {
                isClipboardVisible = false
                if !clipboardPanel.isHidden { clipboardPanel.isHidden = true }
                if !idleToolsRow.isHidden { idleToolsRow.isHidden = true }
                if !aiReadyMetaRow.isHidden { aiReadyMetaRow.isHidden = true }
                if !statusBanner.isHidden { statusBanner.isHidden = true }
                if composingMetaRow.isHidden { composingMetaRow.isHidden = false }
                if candidateCollection.isHidden { candidateCollection.isHidden = false }
                if pinyinLabel.text != displayText {
                    pinyinLabel.text = displayText
                }
            }
            if !wasComposing {
                updateBottomLabels()
            }
        }
    }

    func updateAdaptivePrediction(
        enabled: Bool,
        debugOverlay: Bool,
        probs: [Float],
        confidence: Float,
        contextSignature: String
    ) {
        self.adaptiveEnabled = enabled
        self.adaptiveDebugOverlay = debugOverlay
        self.adaptiveProbs = probs
        self.adaptiveConfidence = confidence
        self.adaptiveContextSignature = contextSignature
        keyboardCanvas.updateAdaptiveState(
            enabled: enabled,
            debugOverlay: debugOverlay,
            probs: probs,
            confidence: confidence,
            contextSignature: contextSignature
        )
    }

    func applyState(
        barState: KeyboardBarState,
        keyboardPage: KeyboardPage,
        isShifted: Bool,
        isCapsLocked: Bool,
        isChineseMode: Bool,
        useChinesePunct: Bool,
        layoutMode: KeyboardLayoutMode,
        pinyinScheme: PinyinScheme,
        previewEnabled: Bool,
        activeModelName: String,
        isUsingAppGroup: Bool,
        hasActiveComposing: Bool,
        needsGlobeKey: Bool,
        returnKeyTitle: String,
        returnKeyProminent: Bool,
        t9Syllables: [String],
        selectedT9Syllable: String?,
        nextWordPredictions: [String],
        clipboardPanelVisible: Bool = false,
        clipboardItems: [SyncedClipboardItem] = [],
        clipboardStatus: String = "",
        adaptiveEnabled: Bool = false,
        adaptiveDebugOverlay: Bool = false,
        adaptiveProbs: [Float] = [],
        adaptiveConfidence: Float = 0,
        adaptiveContextSignature: String = ""
    ) {
        self.barState = barState
        self.keyboardPage = keyboardPage
        self.isShifted = isShifted
        self.isCapsLocked = isCapsLocked
        self.isChineseMode = isChineseMode
        self.useChinesePunct = useChinesePunct
        self.layoutMode = layoutMode
        self.pinyinScheme = pinyinScheme
        self.previewEnabled = previewEnabled
        self.activeModelName = activeModelName
        self.isUsingAppGroup = isUsingAppGroup
        self.hasActiveComposing = hasActiveComposing
        self.needsGlobeKey = needsGlobeKey
        self.returnKeyTitle = returnKeyTitle
        self.returnKeyProminent = returnKeyProminent
        self.t9Syllables = t9Syllables
        self.selectedT9Syllable = selectedT9Syllable
        self.nextWordPredictions = nextWordPredictions
        self.isClipboardVisible = clipboardPanelVisible
        self.clipboardItems = clipboardItems
        self.clipboardStatus = clipboardStatus
        self.adaptiveEnabled = adaptiveEnabled
        self.adaptiveDebugOverlay = adaptiveDebugOverlay
        self.adaptiveProbs = adaptiveProbs
        self.adaptiveConfidence = adaptiveConfidence
        self.adaptiveContextSignature = adaptiveContextSignature

        refreshAppearanceAndData()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.userInterfaceStyle != traitCollection.userInterfaceStyle {
            refreshAppearanceAndData()
        }
    }

    private func refreshAppearanceAndData() {
        let p = palette
        let wasExpandHidden = expandBtn.isHidden

        UIView.performWithoutAnimation {
            // Header toolbar styling (guarded against redundant system-button cross-fades)
            let clipName = isClipboardVisible ? "doc.on.clipboard.fill" : "doc.on.clipboard"
            if clipboardBtn.accessibilityIdentifier != clipName {
                clipboardBtn.accessibilityIdentifier = clipName
                clipboardBtn.setImage(UIImage(systemName: clipName, withConfiguration: UIImage.SymbolConfiguration(pointSize: 11)), for: .normal)
            }
            clipboardBtn.tintColor = isClipboardVisible ? .systemBlue : p.secondaryLabel
            clipboardBtn.backgroundColor = isClipboardVisible ? UIColor.systemBlue.withAlphaComponent(0.16) : p.pillFill

            let boltName = previewEnabled ? "bolt.fill" : "bolt"
            if previewBtn.accessibilityIdentifier != boltName {
                previewBtn.accessibilityIdentifier = boltName
                previewBtn.setImage(UIImage(systemName: boltName, withConfiguration: UIImage.SymbolConfiguration(pointSize: 11)), for: .normal)
            }
            previewBtn.tintColor = previewEnabled ? .systemBlue : p.secondaryLabel
            previewBtn.backgroundColor = p.pillFill

            let layoutTitle = layoutMode.shortTitle
            if layoutBtn.title(for: .normal) != layoutTitle {
                layoutBtn.setTitle(layoutTitle, for: .normal)
            }
            layoutBtn.setTitleColor(p.secondaryLabel, for: .normal)
            layoutBtn.backgroundColor = p.pillFill

            let schemeTitle = pinyinScheme.shortTitle
            if schemeBtn.title(for: .normal) != schemeTitle {
                schemeBtn.setTitle(schemeTitle, for: .normal)
            }
            schemeBtn.setTitleColor(pinyinScheme == .quanpin ? p.secondaryLabel : .systemBlue, for: .normal)
            schemeBtn.backgroundColor = pinyinScheme == .quanpin ? p.pillFill : UIColor.systemBlue.withAlphaComponent(0.14)

            if modelBtn.title(for: .normal) != activeModelName {
                modelBtn.setTitle(activeModelName, for: .normal)
            }
            modelBtn.setTitleColor(p.secondaryLabel, for: .normal)
            modelBtn.backgroundColor = p.pillFill

            importBtn.isHidden = isUsingAppGroup

            pinyinLabel.textColor = p.labelColor
            clearPinyinBtn.tintColor = p.secondaryLabel

            aiTitleLabel.textColor = p.secondaryLabel
            aiLatencyLabel.textColor = p.secondaryLabel
            revertBtn.setTitleColor(p.secondaryLabel, for: .normal)
            revertBtn.backgroundColor = p.pillFill

            statusBanner.backgroundColor = p.pillFill
            statusActionBtn.setTitleColor(p.secondaryLabel, for: .normal)
            styleCandidateControlOverlay(palette: p)

            // Update header mode & collection view (diff-guarded to eliminate rapid-typing reload flicker)
            let canExpand: Bool
            switch barState {
            case .idle:
                canExpand = false
                isCandidatesExpanded = false
                idleToolsRow.isHidden = false
                composingMetaRow.isHidden = true
                aiReadyMetaRow.isHidden = true
                statusBanner.isHidden = true
                candidateCollection.isHidden = false
                let preds = Array(nextWordPredictions.prefix(8))
                let puncts = useChinesePunct ? quickCnPuncts : quickEnPuncts
                let prevPreds: [String] = {
                    if case .idleStrip(let old, _) = stripMode { return old }
                    return []
                }()
                let sig = "idle|\(p.isDark)|\(preds.joined(separator: ","))|\(puncts.joined())"
                stripMode = .idleStrip(predictions: preds, puncts: puncts)
                if sig != lastStripSignature {
                    lastStripSignature = sig
                    candidateCollection.reloadData()
                }
                if preds != prevPreds {
                    candidateCollection.setContentOffset(.zero, animated: false)
                }

            case .localComposing(let display, let candidates):
                canExpand = !candidates.isEmpty
                if !canExpand { isCandidatesExpanded = false }
                idleToolsRow.isHidden = true
                composingMetaRow.isHidden = false
                aiReadyMetaRow.isHidden = true
                statusBanner.isHidden = true
                candidateCollection.isHidden = false
                if pinyinLabel.text != display {
                    pinyinLabel.text = display
                }
                let sig = "local|\(p.isDark)|\(candidates.count)|\(candidates.prefix(12).map { $0.text }.joined(separator: ","))"
                stripMode = .localCandidates(candidates)
                if sig != lastStripSignature {
                    lastStripSignature = sig
                    candidateCollection.reloadData()
                    candidateCollection.setContentOffset(.zero, animated: false)
                }
                if isCandidatesExpanded {
                    expandedGridCollection.reloadData()
                    expandedGridCollection.setContentOffset(.zero, animated: false)
                }

            case .loading(let action, let preview):
                canExpand = false
                isCandidatesExpanded = false
                dismissCandidateControlBar()
                idleToolsRow.isHidden = true
                composingMetaRow.isHidden = true
                aiReadyMetaRow.isHidden = true
                candidateCollection.isHidden = true
                statusBanner.isHidden = false
                statusSpinner.startAnimating()
                statusLabel.textColor = p.labelColor
                statusLabel.text = preview.isEmpty ? "\(action.title)中…" : preview
                if statusActionBtn.title(for: .normal) != "取消" {
                    statusActionBtn.setTitle("取消", for: .normal)
                }

            case .ready(let candidates, let selectedIndex, let latencyMs):
                canExpand = candidates.count > 1
                if !canExpand { isCandidatesExpanded = false }
                dismissCandidateControlBar()
                idleToolsRow.isHidden = true
                composingMetaRow.isHidden = true
                aiReadyMetaRow.isHidden = false
                statusBanner.isHidden = true
                candidateCollection.isHidden = false
                aiLatencyLabel.text = "\(latencyMs)ms"
                let sig = "ai|\(p.isDark)|\(selectedIndex)|\(candidates.joined(separator: ","))"
                stripMode = .aiCandidates(candidates, selectedIndex: selectedIndex)
                if sig != lastStripSignature {
                    lastStripSignature = sig
                    candidateCollection.reloadData()
                }
                if isCandidatesExpanded {
                    expandedGridCollection.reloadData()
                }

            case .error(let message):
                canExpand = false
                isCandidatesExpanded = false
                dismissCandidateControlBar()
                idleToolsRow.isHidden = true
                composingMetaRow.isHidden = true
                aiReadyMetaRow.isHidden = true
                candidateCollection.isHidden = true
                statusBanner.isHidden = false
                statusSpinner.stopAnimating()
                statusLabel.textColor = .systemOrange
                statusLabel.text = message
                if statusActionBtn.title(for: .normal) != "关闭" {
                    statusActionBtn.setTitle("关闭", for: .normal)
                }
            }

            expandBtn.isHidden = !canExpand
            expandDivider.isHidden = !canExpand
            expandDivider.backgroundColor = p.separator
            let chevronName = isCandidatesExpanded ? "chevron.up" : "chevron.down"
            if expandBtn.accessibilityIdentifier != chevronName {
                expandBtn.accessibilityIdentifier = chevronName
                expandBtn.setImage(UIImage(systemName: chevronName, withConfiguration: UIImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)), for: .normal)
            }
            expandBtn.tintColor = p.labelColor

            expandedPanel.isHidden = !isCandidatesExpanded
            expandedPanel.backgroundColor = p.isDark
                ? UIColor(white: 0.14, alpha: 0.96)
                : UIColor(red: 0.82, green: 0.84, blue: 0.86, alpha: 0.96)

            let showClipboard = isClipboardVisible && !isCandidatesExpanded
            clipboardPanel.isHidden = !showClipboard
            if showClipboard {
                clipboardPanel.update(items: clipboardItems, statusText: clipboardStatus, palette: p)
            }

            // Update unified 4-row keyboard canvas & T9 overlay
            let showT9 = layoutMode == .t9 && isChineseMode && keyboardPage == .letters
            t9Grid.isHidden = !showT9 || isCandidatesExpanded || showClipboard
            keyboardCanvas.isHidden = isCandidatesExpanded || showClipboard

            if showT9 {
                t9Grid.update(
                    syllables: t9Syllables,
                    selected: selectedT9Syllable,
                    isComposing: hasActiveComposing,
                    useChinesePunct: useChinesePunct,
                    palette: p
                )
            }
            updateCanvas(showT9: showT9)
        }
        if expandBtn.isHidden != wasExpandHidden {
            setNeedsLayout()
        }
    }

    private func updateBottomLabels() {
        let showT9 = layoutMode == .t9 && isChineseMode && keyboardPage == .letters
        updateCanvas(showT9: showT9)
    }

    private func updateCanvas(showT9: Bool) {
        let p = palette
        let uppercase = isShifted || isCapsLocked
        let r1: [String]
        let r2: [String]
        let r3: [String]
        switch keyboardPage {
        case .letters:
            r1 = row1.map { uppercase ? $0.uppercased() : $0 }
            r2 = row2.map { uppercase ? $0.uppercased() : $0 }
            r3 = row3.map { uppercase ? $0.uppercased() : $0 }
        case .numbers:
            r1 = numRow1
            r2 = useChinesePunct ? numCnRow2 : numEnRow2
            r3 = useChinesePunct ? numCnRow3 : numEnRow3
        case .symbols:
            r1 = useChinesePunct ? symCnRow1 : symEnRow1
            r2 = useChinesePunct ? symCnRow2 : symEnRow2
            r3 = useChinesePunct ? symCnRow3 : symEnRow3
        }

        let symTitle = keyboardPage == .letters ? "123" : (isChineseMode ? "拼音" : "ABC")
        let langTitle = isChineseMode ? "中" : "英"
        let spaceTitle = privateSpaceTitle ?? (isChineseMode ? "空格" : "space")
        let prominent = returnKeyProminent && !hasActiveComposing
        let retTitle = hasActiveComposing ? "确认" : returnKeyTitle

        keyboardCanvas.configure(
            row1: r1,
            row2: r2,
            row3: r3,
            page: keyboardPage,
            isShifted: isShifted,
            isCapsLocked: isCapsLocked,
            showUpperRows: !showT9,
            needsGlobeKey: needsGlobeKey,
            symTitle: symTitle,
            langTitle: langTitle,
            spaceTitle: spaceTitle,
            returnTitle: retTitle,
            returnProminent: prominent,
            palette: p
        )
        keyboardCanvas.updateAdaptiveState(
            enabled: adaptiveEnabled,
            debugOverlay: adaptiveDebugOverlay,
            probs: adaptiveProbs,
            confidence: adaptiveConfidence,
            contextSignature: adaptiveContextSignature
        )
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        guard w > 40 else { return }

        let topPad: CGFloat = 0
        let headerH: CGFloat = 50
        let gridH: CGFloat = 151

        headerContainer.frame = CGRect(x: 7, y: topPad, width: w - 14, height: headerH)
        let hw = headerContainer.bounds.width

        idleToolsRow.frame = CGRect(x: 0, y: 0, width: hw, height: 20)

        composingMetaRow.frame = CGRect(x: 0, y: 0, width: hw, height: 20)
        clearPinyinBtn.frame = CGRect(x: hw - 22, y: 0, width: 22, height: 20)
        aiWholeBtn.frame = CGRect(x: hw - 22 - 58, y: 0, width: 52, height: 20)
        pinyinLabel.frame = CGRect(x: 4, y: 0, width: hw - 88, height: 20)

        aiReadyMetaRow.frame = CGRect(x: 0, y: 0, width: hw, height: 20)
        revertBtn.frame = CGRect(x: hw - 44, y: 0, width: 44, height: 20)
        aiLatencyLabel.frame = CGRect(x: hw - 44 - 58, y: 0, width: 52, height: 20)
        aiLatencyLabel.textAlignment = .right
        aiTitleLabel.frame = CGRect(x: 4, y: 0, width: 100, height: 20)

        let expandW: CGFloat = expandBtn.isHidden ? 0 : 34
        let newCandW = hw - expandW
        let candWidthChanged = abs(candidateCollection.frame.width - newCandW) > 0.5
        candidateCollection.frame = CGRect(x: 0, y: 20, width: newCandW, height: 30)
        if candWidthChanged {
            candidateCollection.collectionViewLayout.invalidateLayout()
        }
        expandDivider.frame = CGRect(x: hw - expandW, y: 25, width: 0.5, height: 20)
        expandBtn.frame = CGRect(x: hw - expandW, y: 20, width: expandW, height: 30)

        statusBanner.frame = CGRect(x: 0, y: 2, width: hw, height: headerH - 4)
        let bw = statusBanner.bounds.width
        let bh = statusBanner.bounds.height
        statusActionBtn.frame = CGRect(x: bw - 48, y: 0, width: 44, height: bh)
        let spinnerX: CGFloat = statusSpinner.isAnimating ? 34 : 10
        statusSpinner.center = CGPoint(x: 18, y: bh / 2)
        statusLabel.frame = CGRect(x: spinnerX, y: 2, width: bw - spinnerX - 52, height: bh - 4)

        candidateControlOverlay.frame = CGRect(x: 0, y: 1, width: hw, height: headerH - 2)
        layoutCandidateControlOverlay()

        // Unified canvas fills 100% of the lower keyboard area (y = 50 .. bounds.height) — ZERO dead pixels!
        let canvasTop = topPad + headerH
        let lowerFrame = CGRect(x: 0, y: canvasTop, width: w, height: max(210, bounds.height - canvasTop))
        keyboardCanvas.frame = lowerFrame
        let t9Top = max(4, lowerFrame.height - 1 - 205)
        t9Grid.frame = CGRect(x: 0, y: canvasTop + t9Top, width: w, height: gridH)
        expandedPanel.frame = lowerFrame
        expandedGridCollection.frame = expandedPanel.bounds
        clipboardPanel.frame = lowerFrame
    }

    // MARK: - Actions

    @objc private func tapToggleExpandCandidates() {
        dismissCandidateControlBar()
        keyboardCanvas.flushPendingTouches()
        isCandidatesExpanded.toggle()
        refreshAppearanceAndData()
        if isCandidatesExpanded {
            expandedGridCollection.reloadData()
            expandedGridCollection.setContentOffset(.zero, animated: false)
        }
    }

    @objc private func tapConvert() { dismissCandidateControlBar(); keyboardCanvas.flushPendingTouches(); onTriggerAction?(.convert) }
    @objc private func tapPolish() { dismissCandidateControlBar(); keyboardCanvas.flushPendingTouches(); onTriggerAction?(.polish) }
    @objc private func tapTranslate() { dismissCandidateControlBar(); keyboardCanvas.flushPendingTouches(); onTriggerAction?(.translate) }
    @objc private func tapClipboard() { dismissCandidateControlBar(); keyboardCanvas.flushPendingTouches(); onToggleClipboard?() }
    @objc private func tapPreview() { dismissCandidateControlBar(); onTogglePreview?() }
    @objc private func tapLayout() { dismissCandidateControlBar(); onToggleLayout?() }
    @objc private func tapScheme() { dismissCandidateControlBar(); onCycleScheme?() }
    @objc private func tapModel() { dismissCandidateControlBar(); onCycleModel?() }
    @objc private func tapImport() { dismissCandidateControlBar(); onImportConfig?() }
    @objc private func tapClearComposing() { dismissCandidateControlBar(); onClearComposing?() }
    @objc private func tapRevert() { dismissCandidateControlBar(); onRevertAI?() }

    // MARK: - Inline Long-Press Candidate Control Bar

    func dismissCandidateControlBar() {
        guard activeControlSession != nil || !candidateControlOverlay.isHidden else { return }
        activeControlSession = nil
        controlActionBindings.removeAll()
        candidateControlOverlay.isHidden = true
    }

    private func styleCandidateControlOverlay(palette p: NativePalette) {
        candidateControlOverlay.backgroundColor = p.isDark
            ? UIColor(white: 0.16, alpha: 0.97)
            : UIColor(white: 0.98, alpha: 0.98)
        candidateControlOverlay.layer.borderColor = p.separator.cgColor
        controlTitleLabel.textColor = p.labelColor
    }

    private func layoutCandidateControlOverlay() {
        let ow = candidateControlOverlay.bounds.width
        let oh = candidateControlOverlay.bounds.height
        guard ow > 20, oh > 10 else { return }
        let titleH: CGFloat = 17
        controlTitleLabel.frame = CGRect(x: 8, y: 2, width: max(20, ow - 16), height: titleH)
        let scrollY = titleH + 3
        let scrollH = max(24, oh - scrollY - 2)
        controlScrollView.frame = CGRect(x: 6, y: scrollY, width: max(20, ow - 12), height: scrollH)
        let fitted = controlButtonsStack.systemLayoutSizeFitting(
            CGSize(width: UIView.layoutFittingCompressedSize.width, height: scrollH),
            withHorizontalFittingPriority: .fittingSizeLevel,
            verticalFittingPriority: .required
        )
        controlButtonsStack.frame = CGRect(x: 0, y: 0, width: max(fitted.width, 10), height: scrollH)
        controlScrollView.contentSize = CGSize(width: max(fitted.width + 6, controlScrollView.bounds.width), height: scrollH)
    }

    @objc private func handleCandidateLongPress(_ recognizer: UILongPressGestureRecognizer) {
        guard privateSpaceTitle == nil else { return }
        guard recognizer.state == .began,
              let cv = recognizer.view as? UICollectionView else { return }
        let pt = recognizer.location(in: cv)
        guard let indexPath = cv.indexPathForItem(at: pt) else { return }

        let idx = indexPath.item
        switch stripMode {
        case .localCandidates(let list):
            guard list.indices.contains(idx) else { return }
            showCandidateControlBar(index: idx, title: list[idx].text, isPredictionMode: false)
        case .idleStrip(let preds, _):
            guard isChineseMode, idx < preds.count else { return }
            showCandidateControlBar(index: idx, title: preds[idx], isPredictionMode: true)
        case .aiCandidates:
            return
        }
    }

    private func showCandidateControlBar(index: Int, title: String, isPredictionMode: Bool) {
        if ConfigStore.shared.config.enableHaptics {
            controlHaptic.prepare()
            controlHaptic.impactOccurred()
        }

        activeControlSession = CandidateControlSession(index: index, title: title, isPredictionMode: isPredictionMode)
        controlActionBindings.removeAll()
        for view in controlButtonsStack.arrangedSubviews {
            controlButtonsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        let p = palette
        styleCandidateControlOverlay(palette: p)
        controlTitleLabel.text = isPredictionMode ? "联想词「\(title)」" : "候选「\(title)」"

        var items: [(title: String, action: CandidateControlAction?, tint: UIColor, fill: UIColor)] = []
        if isPredictionMode {
            items.append(("不推此搭配", .blockContext, .systemOrange, UIColor.systemOrange.withAlphaComponent(0.16)))
            items.append(("屏蔽整词", .blockWord, .systemRed, UIColor.systemRed.withAlphaComponent(0.16)))
            items.append(("取消", nil, p.secondaryLabel, p.pillFill))
        } else {
            let pinned = isCandidatePinned?(index) ?? false
            if pinned {
                items.append(("取消置顶", .unpin, .systemOrange, UIColor.systemOrange.withAlphaComponent(0.16)))
            } else {
                items.append(("固定首位", .pin, .systemBlue, UIColor.systemBlue.withAlphaComponent(0.16)))
            }
            items.append(("降权", .demote, .systemOrange, UIColor.systemOrange.withAlphaComponent(0.16)))
            items.append(("恢复默认", .resetDefault, p.labelColor, p.pillFill))
            if hasContextForControl {
                items.append(("不推此搭配", .blockContext, .systemOrange, UIColor.systemOrange.withAlphaComponent(0.16)))
            }
            items.append(("屏蔽", .blockCode, .systemRed, UIColor.systemRed.withAlphaComponent(0.16)))
            items.append(("取消", nil, p.secondaryLabel, p.pillFill))
        }

        for (tagIdx, item) in items.enumerated() {
            let btn = UIButton(type: .system)
            btn.tag = tagIdx + 1
            btn.setTitle(item.title, for: .normal)
            btn.titleLabel?.font = .systemFont(ofSize: 11.5, weight: .semibold)
            btn.setTitleColor(item.tint, for: .normal)
            btn.backgroundColor = item.fill
            btn.layer.cornerRadius = 11
            btn.layer.cornerCurve = .continuous
            btn.contentEdgeInsets = UIEdgeInsets(top: 3, left: 9, bottom: 3, right: 9)
            btn.setContentCompressionResistancePriority(.required, for: .horizontal)
            if let act = item.action {
                controlActionBindings[btn.tag] = act
                btn.addTarget(self, action: #selector(tapControlAction(_:)), for: .touchUpInside)
            } else {
                btn.addTarget(self, action: #selector(tapCancelControlBar), for: .touchUpInside)
            }
            controlButtonsStack.addArrangedSubview(btn)
        }

        candidateControlOverlay.isHidden = false
        headerContainer.bringSubviewToFront(candidateControlOverlay)
        layoutCandidateControlOverlay()
        controlScrollView.setContentOffset(.zero, animated: false)
    }

    @objc private func tapControlAction(_ sender: UIButton) {
        guard let session = activeControlSession,
              let action = controlActionBindings[sender.tag] else {
            dismissCandidateControlBar()
            return
        }
        if ConfigStore.shared.config.enableHaptics {
            controlHaptic.impactOccurred()
        }
        dismissCandidateControlBar()
        onControlCandidate?(session.index, action)
    }

    @objc private func tapCancelControlBar() {
        dismissCandidateControlBar()
    }

    // Keep diagnostics inside the keyboard's own bounds, even in hosts that clip extension UI.
    @objc private func showTouchStats(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        let stats = AdaptiveHitTargetEngine.shared.snapshot(canvasWidth: keyboardCanvas.bounds.width)
        let state = ConfigStore.shared.config.enableAdaptiveHitTarget
            ? (adaptiveEnabled ? "已开启" : "已开启，当前暂停") : "已关闭"
        let panel = UIStackView(frame: bounds)
        panel.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        panel.backgroundColor = .secondarySystemBackground
        panel.axis = .vertical
        panel.isLayoutMarginsRelativeArrangement = true
        panel.layoutMargins = UIEdgeInsets(top: 10, left: 12, bottom: 8, right: 12)
        panel.accessibilityViewIsModal = true

        let title = UILabel()
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.textAlignment = .center
        title.text = "键盘本地热区 · \(state) · \(stats.canvasWidthBucket) pt"
        let detail = UILabel()
        detail.font = .monospacedDigitSystemFont(ofSize: 14, weight: .regular)
        detail.numberOfLines = 0
        detail.textAlignment = .center
        detail.text = """
        干净样本 \(stats.cleanSampleCount) · 近期边界事件 \(stats.windowEventCount)
        累计救援 \(stats.confirmedRescueCount) · 反悔 \(stats.overrideUndoCount) · 漏救 \(stats.missedRescueCount)
        \(String(format: "近期反悔率 %.1f%% · 漏救率 %.1f%%", stats.undoRate * 100, stats.missRate * 100))
        \(String(format: "语言权重 %.3f · 安全核 %.3f · 位移上限 %.3f", stats.lambdaBase, stats.anchorRatio, stats.maxShiftRatio))
        至少 \(AdaptiveHitTargetEngine.minWindowForTuning) 次边界事件后才可能调参
        """
        let close = UIButton(type: .system)
        close.setTitle("关闭", for: .normal)
        close.addAction(UIAction { [weak panel] _ in panel?.removeFromSuperview() }, for: .touchUpInside)
        let reset = UIButton(type: .system)
        reset.tintColor = .systemRed
        reset.setTitle("重置校准…", for: .normal)
        reset.addAction(UIAction { [weak self, weak reset, weak panel] _ in
            guard let self, let reset else { return }
            if !reset.isSelected {
                reset.isSelected = true
                reset.setTitle("确认重置", for: .selected)
                detail.text = "将清除所有键盘宽度下的触控样本和统计，\n并恢复默认参数。此操作无法撤销。"
                close.setTitle("取消", for: .normal)
                return
            }
            guard AdaptiveHitTargetEngine.shared.resetCalibration() else {
                detail.text = "重置未完成，请稍后重试"
                reset.isSelected = false
                close.setTitle("关闭", for: .normal)
                return
            }
            self.updateBottomLabels()
            panel?.removeFromSuperview()
        }, for: .touchUpInside)
        let actions = UIStackView(arrangedSubviews: [close, reset])
        actions.distribution = .fillEqually
        actions.heightAnchor.constraint(equalToConstant: 44).isActive = true
        panel.addArrangedSubview(title)
        panel.addArrangedSubview(detail)
        panel.addArrangedSubview(actions)
        addSubview(panel)
    }

    @objc private func tapStatusAction() {
        if case .loading = barState {
            onCancelAI?()
        } else {
            onDismissError?()
        }
    }

    // MARK: - UICollectionView DataSource & Delegate

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        switch stripMode {
        case .idleStrip(let preds, let puncts): return preds.count + puncts.count
        case .localCandidates(let list): return list.count
        case .aiCandidates(let list, _): return list.count
        }
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let p = palette
        if collectionView === expandedGridCollection {
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: ExpandedCandidateCell.reuseID, for: indexPath) as! ExpandedCandidateCell
            switch stripMode {
            case .idleStrip(let preds, let puncts):
                let text = indexPath.item < preds.count ? preds[indexPath.item] : puncts[indexPath.item - preds.count]
                cell.configure(text: text, highlighted: false, palette: p)
            case .localCandidates(let list):
                cell.configure(text: list[indexPath.item].text, highlighted: indexPath.item == 0, palette: p)
            case .aiCandidates(let list, let sel):
                cell.configure(text: list[indexPath.item], highlighted: indexPath.item == sel, palette: p)
            }
            return cell
        }

        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: CandidateChipCell.reuseID, for: indexPath) as! CandidateChipCell
        switch stripMode {
        case .idleStrip(let preds, let puncts):
            if indexPath.item < preds.count {
                cell.configure(text: preds[indexPath.item], highlighted: false, showLeftDivider: indexPath.item > 0, isPunctuation: false, palette: p)
            } else {
                cell.configure(text: puncts[indexPath.item - preds.count], highlighted: false, showLeftDivider: indexPath.item > 0, isPunctuation: true, palette: p)
            }
        case .localCandidates(let list):
            cell.configure(text: list[indexPath.item].text, highlighted: indexPath.item == 0, showLeftDivider: indexPath.item > 0, isPunctuation: false, palette: p)
        case .aiCandidates(let list, let sel):
            cell.configure(text: list[indexPath.item], highlighted: indexPath.item == sel, showLeftDivider: indexPath.item > 0, isPunctuation: false, palette: p)
        }
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout, sizeForItemAt indexPath: IndexPath) -> CGSize {
        if collectionView === expandedGridCollection {
            let text: String
            switch stripMode {
            case .idleStrip(let preds, let puncts):
                text = indexPath.item < preds.count ? preds[indexPath.item] : puncts[indexPath.item - preds.count]
            case .localCandidates(let list): text = list[indexPath.item].text
            case .aiCandidates(let list, _): text = list[indexPath.item]
            }
            let availW = max(200, collectionView.bounds.width - 16)
            let baseColW = floor((availW - 6 * 4) / 5.0)
            let measured = ceil((text as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: 18)]).width) + 22
            if measured <= baseColW {
                return CGSize(width: baseColW, height: 40)
            } else if measured <= baseColW * 2 + 6 {
                return CGSize(width: baseColW * 2 + 6, height: 40)
            } else {
                return CGSize(width: min(availW, measured), height: 40)
            }
        }

        let text: String
        let minW: CGFloat
        let pad: CGFloat
        let font: UIFont
        switch stripMode {
        case .idleStrip(let preds, let puncts):
            if indexPath.item < preds.count {
                text = preds[indexPath.item]
                minW = 42; pad = 22; font = .systemFont(ofSize: 17.5, weight: .regular)
            } else {
                if preds.isEmpty && !puncts.isEmpty && collectionView.bounds.width > 120 {
                    let equalW = floor(collectionView.bounds.width / CGFloat(puncts.count))
                    return CGSize(width: max(36, equalW), height: 30)
                }
                text = puncts[indexPath.item - preds.count]
                minW = 40; pad = 16; font = .systemFont(ofSize: 17)
            }
        case .localCandidates(let list):
            text = list[indexPath.item].text
            minW = 42; pad = 24; font = .systemFont(ofSize: 17.5, weight: indexPath.item == 0 ? .medium : .regular)
        case .aiCandidates(let list, let sel):
            text = list[indexPath.item]
            minW = 48; pad = 24; font = .systemFont(ofSize: 16.5, weight: indexPath.item == sel ? .semibold : .regular)
        }
        let measured = (text as NSString).size(withAttributes: [.font: font]).width
        return CGSize(width: max(minW, ceil(measured) + pad), height: 30)
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        dismissCandidateControlBar()
        keyboardCanvas.flushPendingTouches()
        if isCandidatesExpanded {
            isCandidatesExpanded = false
            expandedPanel.isHidden = true
            keyboardCanvas.isHidden = false
        }
        switch stripMode {
        case .idleStrip(let preds, let puncts):
            if indexPath.item < preds.count {
                onSelectPrediction?(preds[indexPath.item])
            } else {
                onCommitSymbol?(puncts[indexPath.item - preds.count], true)
            }
        case .localCandidates:
            onSelectLocalCandidate?(indexPath.item)
        case .aiCandidates:
            onSelectAICandidate?(indexPath.item)
        }
    }
}
