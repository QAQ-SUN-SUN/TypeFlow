import Foundation

/// Tracks contiguous Han phrase commits locally to discover recurring 3-6 char phrases
/// without ever storing or uploading raw sentences.
public final class ConsecutivePhraseTracker {
    public static let shared = ConsecutivePhraseTracker()

    private struct ChainEntry: Codable {
        var count: Double
        var updatedAt: TimeInterval
    }

    private struct StoragePayload: Codable {
        var chains: [String: ChainEntry]
    }

    private struct Segment {
        let code: String
        let text: String
    }

    private static let halfLifeSeconds: TimeInterval = 14.0 * 86400.0
    private static let chainTimeoutSeconds: TimeInterval = 8.0
    private static let maxActiveSegments = 3
    private static let maxPersistedChains = 500
    private static let promotionThreshold = 2.85

    private let lock = NSLock()
    private var storageURL: URL
    private var chains: [String: ChainEntry] = [:]
    private var activeChain: [Segment] = []
    private var lastSegmentTime: TimeInterval = 0

    private init() {
        let dir = ConfigStore.shared.sharedDataDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.storageURL = dir.appendingPathComponent("phrases-\(ConfigStore.shared.config.learningScope).json")
        loadLocked()
    }

    public init(storageURL: URL) {
        self.storageURL = storageURL
        loadLocked()
    }

    public func selectScope(_ scope: String) {
        lock.lock()
        defer { lock.unlock() }
        let url = storageURL.deletingLastPathComponent().appendingPathComponent("phrases-\(scope).json")
        guard url != storageURL else { return }
        storageURL = url
        chains = [:]
        activeChain = []
        lastSegmentTime = 0
        loadLocked()
    }

    public func resetChain() {
        lock.lock()
        defer { lock.unlock() }
        activeChain = []
        lastSegmentTime = 0
    }

    @discardableResult
    public func recordCommit(
        code: String,
        text: String,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> [(code: String, phrase: String)] {
        let cleanCode = Self.compactLowercasePinyin(code)
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)

        lock.lock()
        defer { lock.unlock() }

        guard Self.isValidSegment(code: cleanCode, text: cleanText) else {
            activeChain = []
            lastSegmentTime = 0
            return []
        }

        if lastSegmentTime > 0 && (now - lastSegmentTime) > Self.chainTimeoutSeconds {
            activeChain = []
        }

        activeChain.append(Segment(code: cleanCode, text: cleanText))
        if activeChain.count > Self.maxActiveSegments {
            activeChain.removeFirst(activeChain.count - Self.maxActiveSegments)
        }
        lastSegmentTime = now

        guard activeChain.count >= 2 else { return [] }

        var promoted: [(code: String, phrase: String)] = []
        var modified = false

        for suffixLen in 2...activeChain.count {
            let slice = activeChain.suffix(suffixLen)
            let combinedCode = slice.map(\.code).joined()
            let combinedPhrase = slice.map(\.text).joined()
            let charCount = combinedPhrase.unicodeScalars.count

            guard (3...6).contains(charCount),
                  PersonalPinyinIndex.initials(code: combinedCode, text: combinedPhrase) != nil else {
                continue
            }

            let key = "\(combinedCode)\t\(combinedPhrase)"
            let decayed: Double
            if let existing = chains[key] {
                let elapsed = max(0, now - existing.updatedAt)
                decayed = existing.count * pow(0.5, elapsed / Self.halfLifeSeconds)
            } else {
                decayed = 0
            }

            let updatedCount = decayed + 1.0
            chains[key] = ChainEntry(count: updatedCount, updatedAt: now)
            modified = true

            if updatedCount >= Self.promotionThreshold {
                promoted.append((code: combinedCode, phrase: combinedPhrase))
            }
        }

        if modified {
            pruneChainsLocked(now: now)
            saveLocked()
        }

        return promoted
    }

    private func pruneChainsLocked(now: TimeInterval) {
        guard chains.count > Self.maxPersistedChains else { return }
        let sorted = chains.sorted { lhs, rhs in
            let lScore = lhs.value.count * pow(0.5, max(0, now - lhs.value.updatedAt) / Self.halfLifeSeconds)
            let rScore = rhs.value.count * pow(0.5, max(0, now - rhs.value.updatedAt) / Self.halfLifeSeconds)
            if lScore != rScore { return lScore > rScore }
            return lhs.value.updatedAt > rhs.value.updatedAt
        }
        chains = Dictionary(uniqueKeysWithValues: sorted.prefix(Self.maxPersistedChains).map { ($0.key, $0.value) })
    }

    private func loadLocked() {
        guard let data = try? Data(contentsOf: storageURL),
              let payload = try? JSONDecoder().decode(StoragePayload.self, from: data) else {
            return
        }
        chains = payload.chains
    }

    private func saveLocked() {
        let dir = storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload = StoragePayload(chains: chains)
        guard let data = try? JSONEncoder().encode(payload) else { return }
        try? data.write(to: storageURL, options: .atomic)
    }

    private static func compactLowercasePinyin(_ raw: String) -> String {
        raw.lowercased().filter { $0 != " " && $0 != "'" }
    }

    private static func isValidSegment(code: String, text: String) -> Bool {
        let charCount = text.unicodeScalars.count
        guard (1...4).contains(charCount) else { return false }
        guard text.unicodeScalars.allSatisfy({ (0x4E00...0x9FFF).contains($0.value) }) else { return false }
        guard !code.isEmpty,
              code.unicodeScalars.allSatisfy({ (0x61...0x7A).contains($0.value) }),
              (charCount...(charCount * 6)).contains(code.count) else {
            return false
        }
        if charCount >= 2 {
            return PersonalPinyinIndex.initials(code: code, text: text) != nil
        }
        return true
    }
}

/// Signal emitted when a user immediately deletes a committed candidate and re-selects
/// a different candidate for the same compact pinyin code.
public struct MisselectionSignal: Equatable {
    public let code: String
    public let wrongText: String
    public let rightText: String
    public let wrongRank: Int
    public let prevText: String

    public init(code: String, wrongText: String, rightText: String, wrongRank: Int, prevText: String) {
        self.code = code
        self.wrongText = wrongText
        self.rightText = rightText
        self.wrongRank = wrongRank
        self.prevText = prevText
    }
}

/// Detects quick-delete-and-retype misselection corrections for the immediately preceding commit.
public final class MisselectionTracker {
    private struct TrackedCommit {
        let code: String
        let text: String
        let rank: Int
        let prevText: String
        let timestamp: TimeInterval
        let charCount: Int
        var deletedCount: Int
        var lastDeleteTime: TimeInterval
        var fullyDeletedAt: TimeInterval?
    }

    private static let deleteWindowSeconds: TimeInterval = 6.0
    private static let correctionWindowSeconds: TimeInterval = 10.0

    private let lock = NSLock()
    private var tracked: TrackedCommit?

    public init() {}

    public func recordCommit(
        code: String,
        text: String,
        rank: Int,
        prevText: String,
        now: TimeInterval = Date().timeIntervalSince1970
    ) {
        let cleanCode = Self.compactCode(code)
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)

        lock.lock()
        defer { lock.unlock() }

        guard !cleanCode.isEmpty, !cleanText.isEmpty else {
            tracked = nil
            return
        }

        tracked = TrackedCommit(
            code: cleanCode,
            text: cleanText,
            rank: rank,
            prevText: prevText,
            timestamp: now,
            charCount: cleanText.count,
            deletedCount: 0,
            lastDeleteTime: now,
            fullyDeletedAt: nil
        )
    }

    public func recordBackspace(deletedCount: Int = 1, now: TimeInterval = Date().timeIntervalSince1970) {
        lock.lock()
        defer { lock.unlock() }

        guard var current = tracked else { return }
        let referenceTime = current.deletedCount == 0 ? current.timestamp : current.lastDeleteTime
        guard (now - referenceTime) <= Self.deleteWindowSeconds else {
            tracked = nil
            return
        }

        current.deletedCount += max(1, deletedCount)
        current.lastDeleteTime = now
        if current.deletedCount >= current.charCount {
            if current.fullyDeletedAt == nil {
                current.fullyDeletedAt = now
            }
        }
        tracked = current
    }

    public func consumeCorrectionIfMatched(
        code: String,
        rightText: String,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> MisselectionSignal? {
        let cleanCode = Self.compactCode(code)
        let cleanRight = rightText.trimmingCharacters(in: .whitespacesAndNewlines)

        lock.lock()
        defer { lock.unlock() }

        guard let current = tracked,
              let fullyDeletedAt = current.fullyDeletedAt else {
            return nil
        }

        guard (now - fullyDeletedAt) <= Self.correctionWindowSeconds else {
            tracked = nil
            return nil
        }

        guard !cleanRight.isEmpty,
              cleanCode == current.code,
              cleanRight != current.text else {
            return nil
        }

        let signal = MisselectionSignal(
            code: current.code,
            wrongText: current.text,
            rightText: cleanRight,
            wrongRank: current.rank,
            prevText: current.prevText
        )
        tracked = nil
        return signal
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        tracked = nil
    }

    private static func compactCode(_ raw: String) -> String {
        raw.lowercased().filter { $0 != " " && $0 != "'" }
    }
}

/// Utilities for handling mixed Chinese/ASCII input, short-code guards, and brand terms.
public enum MixedInputHelper {
    public static func isPureASCII(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        return text.unicodeScalars.allSatisfy(\.isASCII)
    }

    public static func isShortASCIIGuarded(code: String, text: String) -> Bool {
        guard isPureASCII(text) else { return false }
        let compact = code.lowercased().filter { $0 != " " && $0 != "'" }
        return !compact.isEmpty && compact.count <= 3
    }

    public static func isValidPersonalTerm(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard (1...24).contains(trimmed.count) else { return false }
        guard !trimmed.unicodeScalars.contains(where: { $0 == "\t" || $0 == "\n" || $0 == "\r" }) else {
            return false
        }
        var hasContent = false
        for scalar in trimmed.unicodeScalars {
            if (0x4E00...0x9FFF).contains(scalar.value) {
                hasContent = true
            } else if scalar.isASCII {
                if (0x41...0x5A).contains(scalar.value)
                    || (0x61...0x7A).contains(scalar.value)
                    || (0x30...0x39).contains(scalar.value) {
                    hasContent = true
                }
            }
        }
        return hasContent
    }

    public static func hasDeliberateMixedCase(_ raw: String) -> Bool {
        var hasUpper = false
        var hasLower = false
        for scalar in raw.unicodeScalars {
            if (0x41...0x5A).contains(scalar.value) {
                hasUpper = true
            } else if (0x61...0x7A).contains(scalar.value) {
                hasLower = true
            }
            if hasUpper && hasLower {
                return true
            }
        }
        return false
    }

    public static func splitMixedSegments(_ raw: String) -> [(text: String, isUppercaseRun: Bool)] {
        guard !raw.isEmpty else { return [] }
        var segments: [(text: String, isUppercaseRun: Bool)] = []
        var currentText = ""
        var currentIsUpper: Bool? = nil

        for ch in raw {
            let isUpper = ch.isASCII && ch.isUppercase
            if let existing = currentIsUpper, existing == isUpper {
                currentText.append(ch)
            } else {
                if !currentText.isEmpty, let existing = currentIsUpper {
                    segments.append((text: currentText, isUppercaseRun: existing))
                }
                currentText = String(ch)
                currentIsUpper = isUpper
            }
        }

        if !currentText.isEmpty, let existing = currentIsUpper {
            segments.append((text: currentText, isUppercaseRun: existing))
        }

        return segments
    }
}
