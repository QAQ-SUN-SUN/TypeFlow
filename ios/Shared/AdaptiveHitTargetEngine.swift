import CoreGraphics
import Darwin
import Foundation

// MARK: - Public Data Structures

public enum AdaptiveClusterID: String, CaseIterable, Codable, Identifiable {
    case leftEdge
    case leftTop
    case leftLower
    case rightTop
    case rightLower
    case rightEdge

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .leftEdge: return "左边缘 (Q/A/Z)"
        case .leftTop: return "左上区 (W/E/R/T)"
        case .leftLower: return "左中下 (S/D/F/G/X/C/V)"
        case .rightTop: return "右上区 (Y/U/I/O)"
        case .rightLower: return "右中下 (H/J/K/B/N/M)"
        case .rightEdge: return "右边缘 (P/L)"
        }
    }

    public var keys: [Character] {
        switch self {
        case .leftEdge: return ["q", "a", "z"]
        case .leftTop: return ["w", "e", "r", "t"]
        case .leftLower: return ["s", "d", "f", "g", "x", "c", "v"]
        case .rightTop: return ["y", "u", "i", "o"]
        case .rightLower: return ["h", "j", "k", "b", "n", "m"]
        case .rightEdge: return ["p", "l"]
        }
    }

    public static func cluster(for char: Character) -> AdaptiveClusterID {
        switch char.lowercased().first ?? char {
        case "q", "a", "z": return .leftEdge
        case "w", "e", "r", "t": return .leftTop
        case "s", "d", "f", "g", "x", "c", "v": return .leftLower
        case "y", "u", "i", "o": return .rightTop
        case "h", "j", "k", "b", "n", "m": return .rightLower
        case "p", "l": return .rightEdge
        default: return .leftLower
        }
    }
}

public struct AdaptiveLetterKeyGeometry {
    public let index: Int
    public let char: Character
    public let frame: CGRect

    public init(index: Int, char: Character, frame: CGRect) {
        self.index = index
        self.char = char.lowercased().first ?? char
        self.frame = frame
    }
}

public struct AdaptiveHitResolution {
    public let keyIndex: Int
    public let char: Character
    public let geometricChar: Character
    public let wasDynamicOverride: Bool
    public let touchPoint: CGPoint
    public let keyFrame: CGRect
    public let geometricProb: Float
    public let chosenProb: Float
    public let timestamp: TimeInterval
    public let wasInsideAnchor: Bool

    public init(
        keyIndex: Int,
        char: Character,
        geometricChar: Character,
        wasDynamicOverride: Bool,
        touchPoint: CGPoint,
        keyFrame: CGRect,
        geometricProb: Float,
        chosenProb: Float,
        timestamp: TimeInterval,
        wasInsideAnchor: Bool = false
    ) {
        self.keyIndex = keyIndex
        self.char = char
        self.geometricChar = geometricChar
        self.wasDynamicOverride = wasDynamicOverride
        self.touchPoint = touchPoint
        self.keyFrame = keyFrame
        self.geometricProb = geometricProb
        self.chosenProb = chosenProb
        self.timestamp = timestamp
        self.wasInsideAnchor = wasInsideAnchor
    }
}

public enum AdaptiveBoundaryEvent: String, Codable {
    case confirmedRescue
    case overrideUndo
    case missedRescue
}

public struct AdaptiveClusterSnapshot: Identifiable, Equatable {
    public let id: AdaptiveClusterID
    public let sampleCount: Int
    public let meanX: Double
    public let meanY: Double
    public let stdX: Double
    public let stdY: Double
}

public struct AdaptiveKeySnapshot: Identifiable, Equatable {
    public var id: String { String(char) }
    public let char: Character
    public let cluster: AdaptiveClusterID
    public let sampleCount: Int
    public let meanX: Double
    public let meanY: Double
    public let stdX: Double
    public let stdY: Double
}

public struct AdaptiveTouchSnapshot: Equatable {
    public let canvasWidthBucket: Int
    public let lambdaBase: Double
    public let anchorRatio: Double
    public let maxShiftRatio: Double
    public let cleanSampleCount: Int
    public let windowEventCount: Int
    public let confirmedRescueCount: Int
    public let overrideUndoCount: Int
    public let missedRescueCount: Int
    public let undoRate: Double
    public let missRate: Double
    public let clusters: [AdaptiveClusterSnapshot]
    public let keys: [AdaptiveKeySnapshot]
}

// MARK: - Anchored Bayesian Touch + Hierarchical MAP Calibration Engine

/// Pure on-device, microsecond-level adaptive hit-target engine for 26-key QWERTY layout.
/// Combines:
/// 1. Anchored Dynamic Key-Targets (ACM IUI 2010): immutable center anchor zone prevents hijacking.
/// 2. Bayesian Touch (UIST 2013): anisotropic 2D Gaussian spatial cost + log language prior.
/// 3. 6-Cluster Hierarchical MAP Personalization (Gboard MobileHCI 2022 / CHI 2013 SBM).
/// 4. Asymmetric Closed-Loop Auto-Tuning (fast backoff on undo > 5%, slow ramp on miss > 6%).
public final class AdaptiveHitTargetEngine {
    public static let shared = AdaptiveHitTargetEngine()

    // Default initial hyperparameters
    public static let defaultLambdaBase: Double = 0.42
    public static let defaultMaxShiftRatio: Double = 0.28
    public static let defaultAnchorRatio: Double = 0.52

    // Hyperparameter safety bounds
    private static let minLambdaBase: Double = 0.08
    private static let maxLambdaBase: Double = 0.85
    private static let minMaxShiftRatio: Double = 0.16
    private static let maxMaxShiftRatio: Double = 0.36
    private static let minAnchorRatio: Double = 0.46
    private static let maxAnchorRatio: Double = 0.62

    // Hierarchical MAP priors & caps
    private static let clusterPriorN: Double = 16.0
    private static let keyPriorN: Double = 24.0
    private static let maxEffectiveSamples: Double = 200.0
    private static let sessionAlpha: Double = 0.08
    private static let sessionMaxOffset: Double = 2.0
    private static let maxBoundaryWindow: Int = 100
    public static let minWindowForTuning: Int = 12
    private static let retypeAttributionWindow: TimeInterval = 1.5

    // Reference key geometry used when rendering snapshots without live layout
    private static let referenceKeyWidth: Double = 32.0
    private static let referenceKeyHeight: Double = 43.0

    private static let qwertyNeighbors: [Character: Set<Character>] = [
        "q": ["w", "a"], "w": ["q", "e", "a", "s"], "e": ["w", "r", "s", "d"],
        "r": ["e", "t", "d", "f"], "t": ["r", "y", "f", "g"], "y": ["t", "u", "g", "h"],
        "u": ["y", "i", "h", "j"], "i": ["u", "o", "j", "k"], "o": ["i", "p", "k", "l"],
        "p": ["o", "l"],
        "a": ["q", "w", "s", "z"], "s": ["a", "w", "e", "d", "z", "x"], "d": ["s", "e", "r", "f", "x", "c"],
        "f": ["d", "r", "t", "g", "c", "v"], "g": ["f", "t", "y", "h", "v", "b"], "h": ["g", "y", "u", "j", "b", "n"],
        "j": ["h", "u", "i", "k", "n", "m"], "k": ["j", "i", "o", "l", "m"], "l": ["k", "o", "p"],
        "z": ["a", "s", "x"], "x": ["z", "s", "d", "c"], "c": ["x", "d", "f", "v"],
        "v": ["c", "f", "g", "b"], "b": ["v", "g", "h", "n"], "n": ["b", "h", "j", "m"], "m": ["n", "j", "k"]
    ]

    // MARK: - Persistence Models

    private struct SpatialStats: Codable {
        var n: Double = 0
        var meanX: Double = 0
        var meanY: Double = 0
        var varX: Double = 0
        var varY: Double = 0

        mutating func update(dx: Double, dy: Double, defaultVarX: Double, defaultVarY: Double) {
            if n <= 0 {
                n = 1
                meanX = dx
                meanY = dy
                varX = defaultVarX
                varY = defaultVarY
            } else if n < AdaptiveHitTargetEngine.maxEffectiveSamples {
                let nextN = n + 1
                let deltaX = dx - meanX
                let deltaY = dy - meanY
                meanX += deltaX / nextN
                meanY += deltaY / nextN
                let delta2X = dx - meanX
                let delta2Y = dy - meanY
                varX = ((varX * n) + deltaX * delta2X) / nextN
                varY = ((varY * n) + deltaY * delta2Y) / nextN
                n = nextN
            } else {
                let alpha = 1.0 / AdaptiveHitTargetEngine.maxEffectiveSamples
                let deltaX = dx - meanX
                let deltaY = dy - meanY
                meanX += alpha * deltaX
                meanY += alpha * deltaY
                varX = (1.0 - alpha) * varX + alpha * deltaX * deltaX
                varY = (1.0 - alpha) * varY + alpha * deltaY * deltaY
            }
        }
    }

    private struct WidthBucketModel: Codable {
        var lambdaBase: Double = AdaptiveHitTargetEngine.defaultLambdaBase
        var maxShiftRatio: Double = AdaptiveHitTargetEngine.defaultMaxShiftRatio
        var anchorRatio: Double = AdaptiveHitTargetEngine.defaultAnchorRatio
        var cleanSampleCount: Int = 0
        var totalConfirmedRescues: Int = 0
        var totalOverrideUndos: Int = 0
        var totalMissedRescues: Int = 0
        var recentEvents: [AdaptiveBoundaryEvent] = []
        var clusters: [String: SpatialStats] = [:]
        var keys: [String: SpatialStats] = [:]
    }

    private struct PersistedProfile: Codable {
        var version: Int = 1
        var resetID: UUID? // Legacy profiles have no reset marker.
        var lastActiveBucket: Int?
        var buckets: [String: WidthBucketModel] = [:]
    }

    private struct PendingTouchRecord {
        let resolution: AdaptiveHitResolution
        let contextSignature: String
        let probs: [Float]
    }

    // MARK: - State

    private let lock = NSLock()
    private let storageURL: URL
    private var profile = PersistedProfile()
    private var isDirty = false
    private var saveScheduled = false
    private var lastLoadedMTime: Date?

    // Ephemeral session state (never persisted)
    private var sessionShiftX: Double = 0
    private var sessionShiftY: Double = 0
    private var lastKeystrokeTimestamp: TimeInterval = 0
    private var pendingTouches: [PendingTouchRecord] = []
    private var currentBufferHasEdits = false
    private var lastDeletedRecord: PendingTouchRecord?
    private var lastDeletedTimestamp: TimeInterval = 0
    private var suppressedContextSignature: String = ""
    private var suppressedOverrideChars: Set<Character> = []

    // MARK: - Init

    public init(storageURL: URL? = nil) {
        if let custom = storageURL {
            self.storageURL = custom
        } else {
            self.storageURL = ConfigStore.shared.sharedDataDirectory
                .appendingPathComponent("adaptive_touch_v1.json")
        }
        loadFromDiskLocked()
    }

    // MARK: - Width Bucketing

    public static func widthBucket(for canvasWidth: CGFloat) -> Int {
        guard canvasWidth.isFinite, canvasWidth > 100 else { return 380 }
        return max(200, Int((Double(canvasWidth) / 20.0).rounded()) * 20)
    }

    private static func letterIndex(_ ch: Character) -> Int? {
        guard let scalar = ch.lowercased().unicodeScalars.first else { return nil }
        let v = Int(scalar.value)
        guard v >= 97 && v <= 122 else { return nil }
        return v - 97
    }

    private static func probability(for ch: Character, in probs: [Float]) -> Float {
        guard probs.count >= 26, let idx = letterIndex(ch) else { return 1.0 / 26.0 }
        return max(0.008, probs[idx])
    }

    // MARK: - Hierarchical MAP Estimation

    private func mapEstimateLocked(
        for char: Character,
        keyWidth: Double,
        keyHeight: Double,
        bucket: WidthBucketModel
    ) -> (meanX: Double, meanY: Double, stdX: Double, stdY: Double) {
        let clusterID = AdaptiveClusterID.cluster(for: char)
        let priorStdX = 0.34 * keyWidth
        let priorStdY = 0.34 * keyHeight
        let priorVarX = priorStdX * priorStdX
        let priorVarY = priorStdY * priorStdY

        // Level 1: Cluster posterior (shrinks toward 0 with N_{0,c} = 16)
        let cStats = bucket.clusters[clusterID.rawValue] ?? SpatialStats()
        let cDenom = Self.clusterPriorN + cStats.n
        let cMeanX = (cStats.n * cStats.meanX) / cDenom
        let cMeanY = (cStats.n * cStats.meanY) / cDenom
        let cVarX: Double
        let cVarY: Double
        if cStats.n > 0 {
            let dxC = cStats.meanX - cMeanX
            let dyC = cStats.meanY - cMeanY
            cVarX = (Self.clusterPriorN * priorVarX + cStats.n * (cStats.varX + dxC * dxC)) / cDenom
            cVarY = (Self.clusterPriorN * priorVarY + cStats.n * (cStats.varY + dyC * dyC)) / cDenom
        } else {
            cVarX = priorVarX
            cVarY = priorVarY
        }

        // Level 2: Key posterior (backs off toward cluster posterior with N_{0,k} = 24)
        let kStats = bucket.keys[String(char)] ?? SpatialStats()
        let kDenom = Self.keyPriorN + kStats.n
        let kLongMeanX = (Self.keyPriorN * cMeanX + kStats.n * kStats.meanX) / kDenom
        let kLongMeanY = (Self.keyPriorN * cMeanY + kStats.n * kStats.meanY) / kDenom
        let kVarX: Double
        let kVarY: Double
        if kStats.n > 0 {
            let dxK = kStats.meanX - kLongMeanX
            let dyK = kStats.meanY - kLongMeanY
            kVarX = (Self.keyPriorN * cVarX + kStats.n * (kStats.varX + dxK * dxK)) / kDenom
            kVarY = (Self.keyPriorN * cVarY + kStats.n * (kStats.varY + dyK * dyK)) / kDenom
        } else {
            kVarX = cVarX
            kVarY = cVarY
        }

        // Add bounded short-term session drift, then apply hard safety clamps
        let maxMeanX = min(4.5, 0.14 * keyWidth)
        let maxMeanY = min(4.5, 0.12 * keyHeight)
        let clampedMeanX = min(max(kLongMeanX + sessionShiftX, -maxMeanX), maxMeanX)
        let clampedMeanY = min(max(kLongMeanY + sessionShiftY, -maxMeanY), maxMeanY)

        let minStdX = 0.18 * keyWidth
        let maxStdX = 0.42 * keyWidth
        let minStdY = 0.18 * keyHeight
        let maxStdY = 0.42 * keyHeight
        let clampedStdX = min(max(sqrt(max(1e-6, kVarX)), minStdX), maxStdX)
        let clampedStdY = min(max(sqrt(max(1e-6, kVarY)), minStdY), maxStdY)

        return (clampedMeanX, clampedMeanY, clampedStdX, clampedStdY)
    }

    // MARK: - Anchored Bayesian Hit Resolution

    public func resolveLetterHit(
        point: CGPoint,
        keys: [AdaptiveLetterKeyGeometry],
        canvasWidth: CGFloat,
        nextLetterProbs: [Float],
        confidence: Float,
        timestamp: TimeInterval,
        contextSignature: String = ""
    ) -> AdaptiveHitResolution? {
        guard !keys.isEmpty else { return nil }

        lock.lock()
        defer { lock.unlock() }

        let bucketKey = String(Self.widthBucket(for: canvasWidth))
        let bucket = profile.buckets[bucketKey] ?? WidthBucketModel()
        let anchorRatio = CGFloat(bucket.anchorRatio)

        // 1. Anchored Dynamic Key-Targets: center safe core is strictly immutable
        for key in keys {
            let insetX = key.frame.width * (1.0 - anchorRatio) * 0.5
            let insetY = key.frame.height * (1.0 - anchorRatio) * 0.5
            let anchorRect = key.frame.insetBy(dx: insetX, dy: insetY)
            if anchorRect.contains(point) {
                let p = Self.probability(for: key.char, in: nextLetterProbs)
                return AdaptiveHitResolution(
                    keyIndex: key.index,
                    char: key.char,
                    geometricChar: key.char,
                    wasDynamicOverride: false,
                    touchPoint: point,
                    keyFrame: key.frame,
                    geometricProb: p,
                    chosenProb: p,
                    timestamp: timestamp,
                    wasInsideAnchor: true
                )
            }
        }

        // 2. Determine geometric baseline key (preserving visual +2pt downward bias)
        let adjPoint = CGPoint(x: point.x, y: point.y + 2.0)
        var geoKey = keys[0]
        var bestGeoDist = CGFloat.greatestFiniteMagnitude
        for key in keys {
            if key.frame.contains(adjPoint) {
                geoKey = key
                bestGeoDist = 0
                break
            }
            let clampedX = min(max(adjPoint.x, key.frame.minX), key.frame.maxX)
            let clampedY = min(max(adjPoint.y, key.frame.minY), key.frame.maxY)
            let d = hypot(adjPoint.x - clampedX, adjPoint.y - clampedY)
            if d < bestGeoDist {
                bestGeoDist = d
                geoKey = key
            }
        }

        let geoProb = Self.probability(for: geoKey.char, in: nextLetterProbs)

        // 3. Speed scaling & confidence scaling for effective language weight
        let speedScale: Double
        if lastKeystrokeTimestamp <= 0 {
            speedScale = 1.0
        } else {
            let dt = timestamp - lastKeystrokeTimestamp
            if dt < 0.18 {
                speedScale = 1.0
            } else if dt <= 0.45 {
                let t = (dt - 0.18) / (0.45 - 0.18)
                speedScale = 1.0 - t * (1.0 - 0.45)
            } else {
                speedScale = 0.25
            }
        }
        let confScale = Double(min(max(confidence, 0), 1))
        let hasProbs = nextLetterProbs.count >= 26
        let lambdaEff = hasProbs ? (bucket.lambdaBase * speedScale * confScale) : 0.0

        // Estimate horizontal pitch from neighboring keys on the same row
        let pitch: CGFloat = {
            var minDx = CGFloat.greatestFiniteMagnitude
            for k in keys where k.index != geoKey.index && abs(k.frame.midY - geoKey.frame.midY) < 4 {
                let dx = abs(k.frame.midX - geoKey.frame.midX)
                if dx > 1 && dx < minDx { minDx = dx }
            }
            if minDx < CGFloat.greatestFiniteMagnitude { return minDx }
            return geoKey.frame.width + 6.7
        }()
        let maxCenterDist = 1.55 * pitch
        let maxShiftRatio = CGFloat(bucket.maxShiftRatio)

        let suppressedActive = !suppressedOverrideChars.isEmpty && suppressedContextSignature == contextSignature

        // 4. Bayesian Touch evaluation over local neighborhood
        var bestKey = geoKey
        var bestProb = geoProb
        var bestCost = Double.greatestFiniteMagnitude

        for cand in keys {
            let isGeo = (cand.index == geoKey.index)
            if !isGeo {
                // Temporary backspace-undo suppression: forbid overriding into recently-undone letter
                if suppressedActive && suppressedOverrideChars.contains(cand.char) {
                    continue
                }
                let centerDist = hypot(cand.frame.midX - geoKey.frame.midX, cand.frame.midY - geoKey.frame.midY)
                if centerDist > maxCenterDist { continue }

                let edgeDx: CGFloat
                if point.x < cand.frame.minX {
                    edgeDx = cand.frame.minX - point.x
                } else if point.x > cand.frame.maxX {
                    edgeDx = point.x - cand.frame.maxX
                } else {
                    edgeDx = 0
                }
                let edgeDy: CGFloat
                if point.y < cand.frame.minY {
                    edgeDy = cand.frame.minY - point.y
                } else if point.y > cand.frame.maxY {
                    edgeDy = point.y - cand.frame.maxY
                } else {
                    edgeDy = 0
                }
                if edgeDx > cand.frame.width * maxShiftRatio { continue }
                if edgeDy > cand.frame.height * maxShiftRatio * 0.85 { continue }
            }

            let est = mapEstimateLocked(
                for: cand.char,
                keyWidth: Double(cand.frame.width),
                keyHeight: Double(cand.frame.height),
                bucket: bucket
            )
            let dx = Double(point.x - cand.frame.midX) - est.meanX
            let dy = Double(point.y - cand.frame.midY) - est.meanY
            let spatialCost = (dx * dx) / (2.0 * est.stdX * est.stdX)
                + (dy * dy) / (2.0 * est.stdY * est.stdY)

            let prob = Self.probability(for: cand.char, in: nextLetterProbs)
            let langCost = (lambdaEff > 0) ? (-lambdaEff * log(Double(prob))) : 0.0
            let totalCost = spatialCost + langCost

            if totalCost < bestCost {
                bestCost = totalCost
                bestKey = cand
                bestProb = prob
            }
        }

        return AdaptiveHitResolution(
            keyIndex: bestKey.index,
            char: bestKey.char,
            geometricChar: geoKey.char,
            wasDynamicOverride: bestKey.char != geoKey.char,
            touchPoint: point,
            keyFrame: bestKey.frame,
            geometricProb: geoProb,
            chosenProb: bestProb,
            timestamp: timestamp,
            wasInsideAnchor: false
        )
    }

    // MARK: - Closed-Loop Event Recording & Attribution

    public func recordPendingKeystroke(
        _ resolution: AdaptiveHitResolution,
        nextLetterProbs: [Float],
        contextSignature: String,
        canvasWidth: CGFloat
    ) {
        lock.lock()
        defer { lock.unlock() }

        let bucketInt = Self.widthBucket(for: canvasWidth)
        let bucketKey = String(bucketInt)
        profile.lastActiveBucket = bucketInt

        // Check high-precision attribution for backspace -> immediate neighbor retype (< 1.5s)
        if let deleted = lastDeletedRecord {
            let elapsed = resolution.timestamp - lastDeletedTimestamp
            lastDeletedRecord = nil
            lastDeletedTimestamp = 0

            if elapsed >= 0 && elapsed < Self.retypeAttributionWindow {
                let delRes = deleted.resolution
                if delRes.wasDynamicOverride
                    && resolution.char != delRes.char
                    && (resolution.geometricChar == delRes.geometricChar || resolution.char == delRes.geometricChar)
                {
                    appendBoundaryEventLocked(.overrideUndo, bucketKey: bucketKey, immediateBackoff: true)
                    // Keep suppression active for this context so repeated attempts aren't hijacked
                    if suppressedContextSignature != contextSignature {
                        suppressedContextSignature = contextSignature
                        suppressedOverrideChars = [delRes.char]
                    } else {
                        suppressedOverrideChars.insert(delRes.char)
                    }
                } else if !delRes.wasDynamicOverride
                    && !delRes.wasInsideAnchor
                    && resolution.char != delRes.char
                    && (Self.qwertyNeighbors[delRes.char]?.contains(resolution.char) == true)
                {
                    let prevProbOfNew = Self.probability(for: resolution.char, in: deleted.probs)
                    let prevProbOfOld = Self.probability(for: delRes.char, in: deleted.probs)
                    if prevProbOfNew > prevProbOfOld * 1.8 {
                        appendBoundaryEventLocked(.missedRescue, bucketKey: bucketKey, immediateBackoff: false)
                    }
                }
            }
        }

        lastKeystrokeTimestamp = resolution.timestamp
        pendingTouches.append(PendingTouchRecord(
            resolution: resolution,
            contextSignature: contextSignature,
            probs: nextLetterProbs
        ))
        if pendingTouches.count > 48 {
            pendingTouches.removeFirst(pendingTouches.count - 48)
        }
    }

    public func recordBackspace(
        contextSignatureAfterDelete: String,
        timestamp: TimeInterval,
        canvasWidth: CGFloat
    ) {
        lock.lock()
        defer { lock.unlock() }

        currentBufferHasEdits = true
        guard let popped = pendingTouches.popLast() else { return }

        lastDeletedRecord = popped
        lastDeletedTimestamp = timestamp

        // Immediately suppress the overridden character at this context position so retyping lands cleanly
        if popped.resolution.wasDynamicOverride {
            if suppressedContextSignature != contextSignatureAfterDelete {
                suppressedContextSignature = contextSignatureAfterDelete
                suppressedOverrideChars = [popped.resolution.char]
            } else {
                suppressedOverrideChars.insert(popped.resolution.char)
            }
        }

        let bucketInt = Self.widthBucket(for: canvasWidth)
        profile.lastActiveBucket = bucketInt
    }

    /// Commits clean (unedited) touches to the two-level MAP spatial model and closed-loop rescue window.
    public func recordConfirmedCommit(consumedLetterCount: Int? = nil, canvasWidth: CGFloat) {
        lock.lock()
        defer { lock.unlock() }

        guard !pendingTouches.isEmpty else {
            currentBufferHasEdits = false
            clearSuppressionLocked()
            return
        }

        let consumeCount = min(pendingTouches.count, max(0, consumedLetterCount ?? pendingTouches.count))
        let consumed = Array(pendingTouches.prefix(consumeCount))
        pendingTouches.removeFirst(consumeCount)

        let fullyConsumed = pendingTouches.isEmpty
        let wasClean = !currentBufferHasEdits
        if fullyConsumed {
            currentBufferHasEdits = false
            clearSuppressionLocked()
            lastDeletedRecord = nil
        }

        guard wasClean, !consumed.isEmpty else { return }

        let bucketInt = Self.widthBucket(for: canvasWidth)
        let bucketKey = String(bucketInt)
        profile.lastActiveBucket = bucketInt
        var bucket = profile.buckets[bucketKey] ?? WidthBucketModel()

        let previousRescues = bucket.totalConfirmedRescues
        var anySampleAdded = false
        for record in consumed {
            let res = record.resolution
            let keyW = Double(res.keyFrame.width)
            let keyH = Double(res.keyFrame.height)
            guard keyW > 10, keyH > 10 else { continue }

            let dx = Double(res.touchPoint.x - res.keyFrame.midX)
            let dy = Double(res.touchPoint.y - res.keyFrame.midY)

            // Reject outliers (> 0.65 * keyW or > 0.65 * keyH)
            if abs(dx) > 0.65 * keyW || abs(dy) > 0.65 * keyH {
                continue
            }

            let defVarX = (0.34 * keyW) * (0.34 * keyW)
            let defVarY = (0.34 * keyH) * (0.34 * keyH)

            let clusterKey = AdaptiveClusterID.cluster(for: res.char).rawValue
            var cStats = bucket.clusters[clusterKey] ?? SpatialStats()
            cStats.update(dx: dx, dy: dy, defaultVarX: defVarX, defaultVarY: defVarY)
            bucket.clusters[clusterKey] = cStats

            let charKey = String(res.char)
            var kStats = bucket.keys[charKey] ?? SpatialStats()
            kStats.update(dx: dx, dy: dy, defaultVarX: defVarX, defaultVarY: defVarY)
            bucket.keys[charKey] = kStats

            bucket.cleanSampleCount += 1
            anySampleAdded = true

            // Update bounded short-term session drift (EMA alpha = 0.08, clamped ±2.0pt)
            sessionShiftX = min(max(sessionShiftX * (1.0 - Self.sessionAlpha) + dx * Self.sessionAlpha, -Self.sessionMaxOffset), Self.sessionMaxOffset)
            sessionShiftY = min(max(sessionShiftY * (1.0 - Self.sessionAlpha) + dy * Self.sessionAlpha, -Self.sessionMaxOffset), Self.sessionMaxOffset)

            if res.wasDynamicOverride {
                bucket.totalConfirmedRescues += 1
                bucket.recentEvents.append(.confirmedRescue)
                if bucket.recentEvents.count > Self.maxBoundaryWindow {
                    bucket.recentEvents.removeFirst(bucket.recentEvents.count - Self.maxBoundaryWindow)
                }
            }
        }

        if anySampleAdded {
            if bucket.totalConfirmedRescues != previousRescues {
                autoTuneLocked(&bucket, triggerFastBackoff: false)
            }
            profile.buckets[bucketKey] = bucket
            scheduleSaveLocked()
        }
    }

    public func discardPendingBuffer() {
        lock.lock()
        defer { lock.unlock() }
        pendingTouches.removeAll(keepingCapacity: true)
        currentBufferHasEdits = false
        lastDeletedRecord = nil
        lastDeletedTimestamp = 0
        clearSuppressionLocked()
    }

    private func clearSessionLocked() {
        sessionShiftX = 0
        sessionShiftY = 0
        lastKeystrokeTimestamp = 0
        pendingTouches.removeAll(keepingCapacity: false)
        currentBufferHasEdits = false
        lastDeletedRecord = nil
        lastDeletedTimestamp = 0
        clearSuppressionLocked()
    }

    public func endSession() {
        lock.lock()
        clearSessionLocked()
        saveToDiskIfDirtyLocked()
        lock.unlock()
    }

    public func flushPersistence() {
        lock.lock()
        saveToDiskIfDirtyLocked()
        reloadFromDiskIfChangedLocked()
        lock.unlock()
    }

    @discardableResult
    public func resetCalibration() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        // Leave a marker even if no samples have reached disk yet.
        return withWriteLock {
            let empty = PersistedProfile(resetID: UUID())
            guard writeProfileLocked(empty) else { return false }
            profile = empty
            clearSessionLocked()
            isDirty = false
            return true
        }
    }

    // MARK: - Asymmetric Closed-Loop Auto-Tuning

    private func appendBoundaryEventLocked(_ event: AdaptiveBoundaryEvent, bucketKey: String, immediateBackoff: Bool) {
        var bucket = profile.buckets[bucketKey] ?? WidthBucketModel()
        switch event {
        case .confirmedRescue: bucket.totalConfirmedRescues += 1
        case .overrideUndo: bucket.totalOverrideUndos += 1
        case .missedRescue: bucket.totalMissedRescues += 1
        }
        bucket.recentEvents.append(event)
        if bucket.recentEvents.count > Self.maxBoundaryWindow {
            bucket.recentEvents.removeFirst(bucket.recentEvents.count - Self.maxBoundaryWindow)
        }
        autoTuneLocked(&bucket, triggerFastBackoff: immediateBackoff)
        profile.buckets[bucketKey] = bucket
        scheduleSaveLocked()
    }

    private func autoTuneLocked(_ bucket: inout WidthBucketModel, triggerFastBackoff: Bool) {
        let count = bucket.recentEvents.count
        guard count >= Self.minWindowForTuning else { return }

        var undoCount = 0
        var missCount = 0
        for ev in bucket.recentEvents {
            if ev == .overrideUndo { undoCount += 1 }
            else if ev == .missedRescue { missCount += 1 }
        }
        let undoRate = Double(undoCount) / Double(count)
        let missRate = Double(missCount) / Double(count)

        if undoRate > 0.05 && (triggerFastBackoff || bucket.recentEvents.last == .overrideUndo) {
            // Fast backoff: cut language influence, tighten shift cap, enlarge safe anchor core
            bucket.lambdaBase = max(Self.minLambdaBase, bucket.lambdaBase * 0.82)
            bucket.maxShiftRatio = max(Self.minMaxShiftRatio, bucket.maxShiftRatio - 0.02)
            bucket.anchorRatio = min(Self.maxAnchorRatio, bucket.anchorRatio + 0.015)
        } else if undoRate < 0.02 && missRate > 0.06 && bucket.recentEvents.last == .missedRescue {
            // Slow ramp: cautiously expand assistance when undo rate is safely below 2%
            bucket.lambdaBase = min(Self.maxLambdaBase, bucket.lambdaBase + 0.03)
            bucket.maxShiftRatio = min(Self.maxMaxShiftRatio, bucket.maxShiftRatio + 0.01)
            bucket.anchorRatio = max(Self.minAnchorRatio, bucket.anchorRatio - 0.008)
        }
    }

    private func clearSuppressionLocked() {
        suppressedContextSignature = ""
        suppressedOverrideChars.removeAll(keepingCapacity: true)
    }

    // MARK: - Observability & Debug Overlay Helpers

    public func currentParameters(canvasWidth: CGFloat) -> (lambdaBase: Double, anchorRatio: Double, maxShiftRatio: Double) {
        lock.lock()
        defer { lock.unlock() }
        let bucket = profile.buckets[String(Self.widthBucket(for: canvasWidth))] ?? WidthBucketModel()
        return (bucket.lambdaBase, bucket.anchorRatio, bucket.maxShiftRatio)
    }

    public func effectiveCenterOffset(for char: Character, keySize: CGSize, canvasWidth: CGFloat) -> CGPoint {
        lock.lock()
        defer { lock.unlock() }
        let bucket = profile.buckets[String(Self.widthBucket(for: canvasWidth))] ?? WidthBucketModel()
        let est = mapEstimateLocked(
            for: char,
            keyWidth: Double(max(12, keySize.width)),
            keyHeight: Double(max(12, keySize.height)),
            bucket: bucket
        )
        return CGPoint(x: est.meanX, y: est.meanY)
    }

    public func snapshot(canvasWidth: CGFloat? = nil) -> AdaptiveTouchSnapshot {
        lock.lock()
        defer { lock.unlock() }

        reloadFromDiskIfChangedLocked()

        let bucketInt: Int
        if let w = canvasWidth {
            bucketInt = Self.widthBucket(for: w)
        } else if let last = profile.lastActiveBucket {
            bucketInt = last
        } else if let firstKey = profile.buckets.keys.compactMap(Int.init).sorted().last {
            bucketInt = firstKey
        } else {
            bucketInt = 380
        }

        let bucket = profile.buckets[String(bucketInt)] ?? WidthBucketModel()
        let windowCount = bucket.recentEvents.count
        var winUndos = 0
        var winMisses = 0
        for ev in bucket.recentEvents {
            if ev == .overrideUndo { winUndos += 1 }
            else if ev == .missedRescue { winMisses += 1 }
        }
        let undoRate = windowCount > 0 ? Double(winUndos) / Double(windowCount) : 0
        let missRate = windowCount > 0 ? Double(winMisses) / Double(windowCount) : 0

        let refW = Self.referenceKeyWidth
        let refH = Self.referenceKeyHeight
        let priorVarX = (0.34 * refW) * (0.34 * refW)
        let priorVarY = (0.34 * refH) * (0.34 * refH)

        let clusterSnapshots: [AdaptiveClusterSnapshot] = AdaptiveClusterID.allCases.map { cid in
            let stats = bucket.clusters[cid.rawValue] ?? SpatialStats()
            let denom = Self.clusterPriorN + stats.n
            let meanX = (stats.n * stats.meanX) / denom
            let meanY = (stats.n * stats.meanY) / denom
            let varX: Double
            let varY: Double
            if stats.n > 0 {
                let dx = stats.meanX - meanX
                let dy = stats.meanY - meanY
                varX = (Self.clusterPriorN * priorVarX + stats.n * (stats.varX + dx * dx)) / denom
                varY = (Self.clusterPriorN * priorVarY + stats.n * (stats.varY + dy * dy)) / denom
            } else {
                varX = priorVarX
                varY = priorVarY
            }
            return AdaptiveClusterSnapshot(
                id: cid,
                sampleCount: Int(stats.n.rounded()),
                meanX: meanX,
                meanY: meanY,
                stdX: sqrt(max(1e-6, varX)),
                stdY: sqrt(max(1e-6, varY))
            )
        }

        let alphabet: [Character] = Array("qwertyuiopasdfghjklzxcvbnm")
        let keySnapshots: [AdaptiveKeySnapshot] = alphabet.map { ch in
            let est = mapEstimateLocked(for: ch, keyWidth: refW, keyHeight: refH, bucket: bucket)
            let sampleN = Int((bucket.keys[String(ch)]?.n ?? 0).rounded())
            return AdaptiveKeySnapshot(
                char: ch,
                cluster: AdaptiveClusterID.cluster(for: ch),
                sampleCount: sampleN,
                meanX: est.meanX,
                meanY: est.meanY,
                stdX: est.stdX,
                stdY: est.stdY
            )
        }

        return AdaptiveTouchSnapshot(
            canvasWidthBucket: bucketInt,
            lambdaBase: bucket.lambdaBase,
            anchorRatio: bucket.anchorRatio,
            maxShiftRatio: bucket.maxShiftRatio,
            cleanSampleCount: bucket.cleanSampleCount,
            windowEventCount: windowCount,
            confirmedRescueCount: bucket.totalConfirmedRescues,
            overrideUndoCount: bucket.totalOverrideUndos,
            missedRescueCount: bucket.totalMissedRescues,
            undoRate: undoRate,
            missRate: missRate,
            clusters: clusterSnapshots,
            keys: keySnapshots
        )
    }

    // MARK: - Persistence (Local Device Only)

    private func loadFromDiskLocked() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: storageURL.path),
              let mtime = attrs[.modificationDate] as? Date,
              let data = try? Data(contentsOf: storageURL),
              let decoded = try? JSONDecoder().decode(PersistedProfile.self, from: data) else {
            return
        }
        self.profile = decoded
        self.lastLoadedMTime = mtime
    }

    private func reloadFromDiskIfChangedLocked() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: storageURL.path),
              let mtime = attrs[.modificationDate] as? Date,
              lastLoadedMTime != mtime,
              let data = try? Data(contentsOf: storageURL),
              let decoded = try? JSONDecoder().decode(PersistedProfile.self, from: data) else { return }
        if decoded.resetID != profile.resetID {
            clearSessionLocked()
            isDirty = false
        }
        guard !isDirty else { return }
        profile = decoded
        lastLoadedMTime = mtime
    }

    // Coalesce commits without postponing persistence during continuous typing.
    private func scheduleSaveLocked(retries: Int = 3) {
        isDirty = true
        guard !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            self.saveScheduled = false
            self.saveToDiskIfDirtyLocked(retries: retries)
        }
    }

    // Atomic replacement changes the profile inode. Lock a stable sibling so a reset
    // cannot race the keyboard between checking the reset marker and replacing the file.
    private func withWriteLock(_ action: () -> Bool) -> Bool {
        let dir = storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fd = open(storageURL.appendingPathExtension("lock").path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return false }
        defer { flock(fd, LOCK_UN) }
        return action()
    }

    private func saveToDiskIfDirtyLocked(retries: Int = 3) {
        guard isDirty else { return }
        let saved = withWriteLock {
            reloadFromDiskIfChangedLocked()
            guard isDirty else { return true }
            guard writeProfileLocked(profile) else { return false }
            isDirty = false
            return true
        }
        if !saved && retries > 0 { scheduleSaveLocked(retries: retries - 1) }
    }

    private func writeProfileLocked(_ value: PersistedProfile) -> Bool {
        do {
            try JSONEncoder().encode(value).write(to: storageURL, options: .atomic)
            lastLoadedMTime = try? FileManager.default.attributesOfItem(atPath: storageURL.path)[.modificationDate] as? Date
            return true
        } catch {
            return false
        }
    }
}
