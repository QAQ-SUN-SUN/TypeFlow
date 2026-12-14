import CryptoKit
import Foundation

public enum InputModeBucket: String, Codable, CaseIterable {
    case full
    case initials
    case mixed
}

public struct ModeMetrics: Codable, Equatable {
    public var commits: Int
    public var top1Hits: Int
    public var page1Hits: Int
    public var manualReselections: Int
    public var savedKeystrokes: Int

    public init(
        commits: Int = 0,
        top1Hits: Int = 0,
        page1Hits: Int = 0,
        manualReselections: Int = 0,
        savedKeystrokes: Int = 0
    ) {
        self.commits = commits
        self.top1Hits = top1Hits
        self.page1Hits = page1Hits
        self.manualReselections = manualReselections
        self.savedKeystrokes = savedKeystrokes
    }
}

public struct TypingMetricsSnapshot: Equatable {
    public let totalCommits: Int
    public let top1HitRate: Double
    public let page1HitRate: Double
    public let manualReselectionRate: Double
    public let quickDeleteRetypes: Int
    public let quickDeleteRetypeRate: Double
    public let quickDeletePerThousand: Double
    public let initialsRecallRate: Double
    public let top1StabilityRate: Double
    public let mislearningRate: Double
    public let latencyP50Ms: Double
    public let latencyP95Ms: Double
    public let savedKeystrokes: Int
    public let byMode: [InputModeBucket: ModeMetrics]

    public init(
        totalCommits: Int,
        top1HitRate: Double,
        page1HitRate: Double,
        manualReselectionRate: Double,
        quickDeleteRetypes: Int,
        quickDeleteRetypeRate: Double,
        quickDeletePerThousand: Double,
        initialsRecallRate: Double,
        top1StabilityRate: Double,
        mislearningRate: Double,
        latencyP50Ms: Double,
        latencyP95Ms: Double,
        savedKeystrokes: Int,
        byMode: [InputModeBucket: ModeMetrics]
    ) {
        self.totalCommits = totalCommits
        self.top1HitRate = top1HitRate
        self.page1HitRate = page1HitRate
        self.manualReselectionRate = manualReselectionRate
        self.quickDeleteRetypes = quickDeleteRetypes
        self.quickDeleteRetypeRate = quickDeleteRetypeRate
        self.quickDeletePerThousand = quickDeletePerThousand
        self.initialsRecallRate = initialsRecallRate
        self.top1StabilityRate = top1StabilityRate
        self.mislearningRate = mislearningRate
        self.latencyP50Ms = latencyP50Ms
        self.latencyP95Ms = latencyP95Ms
        self.savedKeystrokes = savedKeystrokes
        self.byMode = byMode
    }
}

/// Strictly local-only aggregate numeric metrics store (App Group shared).
/// Never persists raw text, pinyin codes, sentences, or app names.
public final class TypingMetricsStore {
    public static let shared = TypingMetricsStore()

    private struct PersistedCounters: Codable {
        var totalCommits: Int = 0
        var top1Hits: Int = 0
        var page1Hits: Int = 0
        var manualReselections: Int = 0
        var quickDeleteRetypes: Int = 0
        var learnedCommits: Int = 0
        var learnedCorrectionsOrBlocks: Int = 0
        var initialsQueries: Int = 0
        var initialsRecalls: Int = 0
        var stabilityChecks: Int = 0
        var stabilityChanges: Int = 0
        var savedKeystrokes: Int = 0
        var byMode: [String: ModeMetrics] = [:]
    }

    private static let latencyRingCapacity = 200
    private static let stabilityCacheCapacity = 512

    private let lock = NSLock()
    private var storageURL: URL
    private var lastLoadedModDate: Date?
    private var counters = PersistedCounters()

    // In-memory-only structures (never persisted to disk).
    private var latencySamples: [Double] = []
    private var latencyWriteIndex = 0
    private var stabilityMap: [String: String] = [:]
    private var stabilityOrder: [String] = []

    private init() {
        let dir = ConfigStore.shared.sharedDataDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.storageURL = dir.appendingPathComponent("metrics-\(ConfigStore.shared.config.learningScope).json")
        loadLocked()
    }

    public init(storageURL: URL) {
        self.storageURL = storageURL
        loadLocked()
    }

    public func selectScope(_ scope: String) {
        lock.lock()
        defer { lock.unlock() }
        let url = storageURL.deletingLastPathComponent().appendingPathComponent("metrics-\(scope).json")
        if url == storageURL {
            reloadIfChangedLocked()
            return
        }
        storageURL = url
        lastLoadedModDate = nil
        counters = PersistedCounters()
        latencySamples = []
        latencyWriteIndex = 0
        stabilityMap = [:]
        stabilityOrder = []
        loadLocked()
    }

    public func reloadIfChanged() {
        lock.lock()
        defer { lock.unlock() }
        reloadIfChangedLocked()
    }

    public static func classifyMode(code: String, text: String) -> InputModeBucket {
        if MixedInputHelper.hasDeliberateMixedCase(code) {
            return .mixed
        }
        let hasASCII = text.unicodeScalars.contains { $0.isASCII && (($0.value >= 0x41 && $0.value <= 0x5A) || ($0.value >= 0x61 && $0.value <= 0x7A)) }
        if hasASCII {
            return .mixed
        }
        let compact = code.lowercased().filter { $0 != " " && $0 != "'" }
        let hanCount = text.unicodeScalars.filter { (0x4E00...0x9FFF).contains($0.value) }.count
        if hanCount >= 2 && hanCount == text.unicodeScalars.count && compact.count == hanCount {
            return .initials
        }
        return .full
    }

    public func recordCommit(
        code: String,
        text: String,
        rank: Int,
        wasRecalled: Bool = false,
        wasLearned: Bool = false,
        savedKeystrokes: Int = 0
    ) {
        let mode = Self.classifyMode(code: code, text: text)
        let saved = max(0, savedKeystrokes)

        lock.lock()
        defer { lock.unlock() }
        reloadIfChangedLocked()

        counters.totalCommits += 1
        if rank == 1 {
            counters.top1Hits += 1
        } else if rank > 1 {
            counters.manualReselections += 1
        }
        if rank >= 1 && rank <= 5 {
            counters.page1Hits += 1
        }
        if wasLearned {
            counters.learnedCommits += 1
        }
        if wasRecalled && mode == .initials {
            counters.initialsRecalls += 1
            counters.initialsQueries = max(counters.initialsQueries, counters.initialsRecalls)
        }
        counters.savedKeystrokes += saved

        var modeStats = counters.byMode[mode.rawValue] ?? ModeMetrics()
        modeStats.commits += 1
        if rank == 1 {
            modeStats.top1Hits += 1
        } else if rank > 1 {
            modeStats.manualReselections += 1
        }
        if rank >= 1 && rank <= 5 {
            modeStats.page1Hits += 1
        }
        modeStats.savedKeystrokes += saved
        counters.byMode[mode.rawValue] = modeStats

        saveLocked()
    }

    public func recordCandidateGeneration(
        code: String,
        prevText: String,
        top1: String,
        latencyMs: Double,
        hadInitialsRecall: Bool = false
    ) {
        let cleanCode = code.lowercased().filter { $0 != " " && $0 != "'" }
        let looksLikeInitials = Self.looksLikeInitialsCode(cleanCode)
        let keyHash = Self.sha256Hex("\(cleanCode)\0\(prevText)")
        let top1Hash = Self.sha256Hex(top1)

        lock.lock()
        defer { lock.unlock() }

        if latencyMs.isFinite && latencyMs >= 0 {
            if latencySamples.count < Self.latencyRingCapacity {
                latencySamples.append(latencyMs)
            } else {
                latencySamples[latencyWriteIndex] = latencyMs
                latencyWriteIndex = (latencyWriteIndex + 1) % Self.latencyRingCapacity
            }
        }

        var modified = false

        if !cleanCode.isEmpty && !top1.isEmpty {
            if let previousHash = stabilityMap[keyHash] {
                counters.stabilityChecks += 1
                if previousHash != top1Hash {
                    counters.stabilityChanges += 1
                    stabilityMap[keyHash] = top1Hash
                }
                modified = true
            } else {
                if stabilityOrder.count >= Self.stabilityCacheCapacity {
                    let evicted = stabilityOrder.removeFirst()
                    stabilityMap.removeValue(forKey: evicted)
                }
                stabilityMap[keyHash] = top1Hash
                stabilityOrder.append(keyHash)
            }
        }

        if looksLikeInitials {
            counters.initialsQueries += 1
            if hadInitialsRecall {
                counters.initialsRecalls += 1
            }
            modified = true
        }

        if modified {
            saveLocked()
        }
    }

    public func recordQuickDeleteRetype(wasLearned: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        reloadIfChangedLocked()
        counters.quickDeleteRetypes += 1
        if wasLearned {
            counters.learnedCorrectionsOrBlocks += 1
        }
        saveLocked()
    }

    public func recordLearnedCorrectionOrBlock() {
        lock.lock()
        defer { lock.unlock() }
        reloadIfChangedLocked()
        counters.learnedCorrectionsOrBlocks += 1
        saveLocked()
    }

    public func snapshot() -> TypingMetricsSnapshot {
        lock.lock()
        defer { lock.unlock() }
        reloadIfChangedLocked()

        let total = counters.totalCommits
        let top1Rate = total > 0 ? Double(counters.top1Hits) / Double(total) : 0
        let page1Rate = total > 0 ? Double(counters.page1Hits) / Double(total) : 0
        let reselectionRate = total > 0 ? Double(counters.manualReselections) / Double(total) : 0
        let qdrRate = total > 0 ? Double(counters.quickDeleteRetypes) / Double(total) : 0
        let qdrPerThousand = qdrRate * 1000.0
        let initialsRate = counters.initialsQueries > 0
            ? min(1.0, Double(counters.initialsRecalls) / Double(counters.initialsQueries))
            : 0
        let stabilityRate = counters.stabilityChecks > 0
            ? Double(counters.stabilityChecks - counters.stabilityChanges) / Double(counters.stabilityChecks)
            : 1.0
        let mislearningDenominator = max(counters.learnedCommits, counters.learnedCorrectionsOrBlocks)
        let mislearningRate = mislearningDenominator > 0
            ? Double(counters.learnedCorrectionsOrBlocks) / Double(mislearningDenominator)
            : 0

        let sortedLatencies = latencySamples.sorted()
        let p50 = Self.percentile(sortedLatencies, p: 0.50)
        let p95 = Self.percentile(sortedLatencies, p: 0.95)

        var modeMap: [InputModeBucket: ModeMetrics] = [:]
        for bucket in InputModeBucket.allCases {
            modeMap[bucket] = counters.byMode[bucket.rawValue] ?? ModeMetrics()
        }

        return TypingMetricsSnapshot(
            totalCommits: total,
            top1HitRate: top1Rate,
            page1HitRate: page1Rate,
            manualReselectionRate: reselectionRate,
            quickDeleteRetypes: counters.quickDeleteRetypes,
            quickDeleteRetypeRate: qdrRate,
            quickDeletePerThousand: qdrPerThousand,
            initialsRecallRate: initialsRate,
            top1StabilityRate: stabilityRate,
            mislearningRate: mislearningRate,
            latencyP50Ms: p50,
            latencyP95Ms: p95,
            savedKeystrokes: counters.savedKeystrokes,
            byMode: modeMap
        )
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        counters = PersistedCounters()
        latencySamples = []
        latencyWriteIndex = 0
        stabilityMap = [:]
        stabilityOrder = []
        saveLocked()
    }

    private func reloadIfChangedLocked() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: storageURL.path),
              let modDate = attrs[.modificationDate] as? Date else { return }
        if lastLoadedModDate == nil || modDate > lastLoadedModDate! {
            loadLocked()
        }
    }

    private func loadLocked() {
        guard let data = try? Data(contentsOf: storageURL),
              let decoded = try? JSONDecoder().decode(PersistedCounters.self, from: data) else {
            return
        }
        counters = decoded
        if let attrs = try? FileManager.default.attributesOfItem(atPath: storageURL.path),
           let modDate = attrs[.modificationDate] as? Date {
            lastLoadedModDate = modDate
        }
    }

    private func saveLocked() {
        let dir = storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(counters) else { return }
        try? data.write(to: storageURL, options: .atomic)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: storageURL.path),
           let modDate = attrs[.modificationDate] as? Date {
            lastLoadedModDate = modDate
        }
    }

    private static func sha256Hex(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func percentile(_ sorted: [Double], p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = Int(ceil(p * Double(sorted.count))) - 1
        return sorted[max(0, min(sorted.count - 1, idx))]
    }

    private static func looksLikeInitialsCode(_ compact: String) -> Bool {
        guard (2...6).contains(compact.count),
              compact.unicodeScalars.allSatisfy({ (0x61...0x7A).contains($0.value) }) else {
            return false
        }
        let vowels: Set<Character> = ["a", "e", "i", "o", "u", "v"]
        return !compact.contains(where: { vowels.contains($0) })
    }
}
