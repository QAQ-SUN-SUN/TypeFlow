import AppKit
import CRimeShim
import Combine
import Foundation

public struct RimeCandidateItem: Equatable, Identifiable {
    public let id: Int
    public let text: String
    public let comment: String
}

public struct RimeSnapshot: Equatable {
    public let isComposing: Bool
    public let isAsciiMode: Bool
    public let isAsciiPunct: Bool
    public let isFullShape: Bool
    public let preedit: String
    public let cursorPos: Int
    public let selStart: Int
    public let selEnd: Int
    public let pageSize: Int
    public let pageNo: Int
    public let isLastPage: Bool
    public let highlightedIndex: Int
    public let candidates: [RimeCandidateItem]
    public let commitTextPreview: String
    public let schemaID: String
    public let schemaName: String

    public static let empty = RimeSnapshot(
        isComposing: false,
        isAsciiMode: false,
        isAsciiPunct: false,
        isFullShape: false,
        preedit: "",
        cursorPos: 0,
        selStart: 0,
        selEnd: 0,
        pageSize: 5,
        pageNo: 0,
        isLastPage: true,
        highlightedIndex: 0,
        candidates: [],
        commitTextPreview: "",
        schemaID: "",
        schemaName: ""
    )
}

public struct RimeKeyResult {
    var hasVisibleOutput: Bool {
        committedText?.isEmpty == false ||
            (snapshot.isComposing && (!snapshot.preedit.isEmpty || !snapshot.commitTextPreview.isEmpty))
    }

    public let handled: Bool
    public let committedText: String?
    public let snapshot: RimeSnapshot
}

public final class RimeEngine {
    public static let shared = RimeEngine()

    private let lock = NSRecursiveLock()
    private var composingSessions: Set<TFRimeSessionId> = []

    // Hold across a complete input event so maintenance cannot start between API calls.
    func beginTyping(waitForKey: Bool = false) -> Bool {
        // Brief dictionary writes must not split the first key from the rest of a syllable.
        // Keep a hard limit for long redeploys, and keep updater probes nonblocking.
        lock.try() || (waitForKey && lock.lock(before: Date(timeIntervalSinceNow: 0.020)))
    }
    func endTyping() { lock.unlock() }

    private var initialized = false
    private(set) public var isAvailable = false
    private(set) public var loadedLibraryPath: String?
    @Published private(set) public var statusMessage: String = "尚未初始化"

    public private(set) var userDataDir: URL
    private let baseRimeDir: URL
    private let originalScope: String
    public let sharedDataDir: URL
    public let logDir: URL

    private init() {
        let fm = FileManager.default
        let baseRimeDir = AppEnvironment.dataDirectory.appendingPathComponent("rime", isDirectory: true)
        self.baseRimeDir = baseRimeDir
        let scope = ConfigStore.shared.config.learningScope
        let key = "typeflow.rime.originalScope"
        let first = AppEnvironment.defaults.string(forKey: key) ?? scope
        self.originalScope = first
        AppEnvironment.defaults.set(first, forKey: key)
        self.userDataDir = baseRimeDir.appendingPathComponent(first == scope ? "user" : "hosts/\(scope)/user", isDirectory: true)

        if let resPath = Bundle.main.resourcePath {
            let bundledRime = URL(fileURLWithPath: resPath).appendingPathComponent("rime", isDirectory: true)
            if fm.fileExists(atPath: bundledRime.path) {
                self.sharedDataDir = bundledRime
            } else {
                self.sharedDataDir = baseRimeDir.appendingPathComponent("shared", isDirectory: true)
            }
        } else {
            self.sharedDataDir = baseRimeDir.appendingPathComponent("shared", isDirectory: true)
        }

        let logsRoot = fm.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library")
        self.logDir = logsRoot.appendingPathComponent("Logs/TypeFlow", isDirectory: true)
    }

    func selectLearningScope(_ scope: String) {
        lock.lock()
        defer { lock.unlock() }
        userDataDir = baseRimeDir.appendingPathComponent(originalScope == scope ? "user" : "hosts/\(scope)/user", isDirectory: true)
    }

    public func ensureStarted() {
        lock.lock()
        defer { lock.unlock() }
        if initialized {
            return
        }
        initialized = true
        statusMessage = "正在初始化本地词库…"
        let usePersonal = prepareDirectoriesAndConfigs()

        guard let dylibPath = locateLibrime() else {
            isAvailable = false
            statusMessage = "未找到 librime.1.dylib（可运行 brew install librime 或使用带内置依赖的安装包）"
            return
        }

        var errBuf = [CChar](repeating: 0, count: 512)
        let loaded = dylibPath.withCString { cPath in
            tf_rime_load(cPath, &errBuf, errBuf.count)
        }
        guard loaded else {
            let errText = String(cString: errBuf)
            isAvailable = false
            statusMessage = "加载 librime 失败：\(errText)"
            return
        }

        let version = UpdateClient.currentAppVersion
        let ok = sharedDataDir.path.withCString { sharedC in
            userDataDir.path.withCString { userC in
                logDir.path.withCString { logC in
                    version.withCString { verC in
                        tf_rime_initialize(sharedC, userC, logC, verC, usePersonal)
                    }
                }
            }
        }

        if ok {
            isAvailable = true
            loadedLibraryPath = dylibPath
            statusMessage = "已就绪（\(URL(fileURLWithPath: dylibPath).lastPathComponent)）"
        } else {
            isAvailable = false
            statusMessage = "librime 初始化失败"
        }
    }

    public func redeploy(whenIdle: Bool = false) -> Bool {
        ensureStarted()
        lock.lock()
        defer { lock.unlock() }
        guard tf_rime_is_loaded() else { return false }

        let version = UpdateClient.currentAppVersion
        if whenIdle && !composingSessions.isEmpty { return false }
        composingSessions.removeAll()
        statusMessage = "正在重新部署词库…"
        let usePersonal = prepareDirectoriesAndConfigs()
        let ok = sharedDataDir.path.withCString { sharedC in
            userDataDir.path.withCString { userC in
                logDir.path.withCString { logC in
                    version.withCString { verC in
                        tf_rime_redeploy(sharedC, userC, logC, verC, usePersonal)
                    }
                }
            }
        }
        isAvailable = ok
        statusMessage = ok ? "词库与方案已重新部署" : "重新部署失败"
        return ok
    }

    public func updateUserDictionary(yamlContent: String) throws -> Bool {
        try writeUserFile(named: "typeflow_user.dict.yaml", content: yamlContent)
        return redeploy()
    }

    public func writeUserLearningFiles(userDictYAML: String?, typoPatchYAML: String?, scope: String? = nil) throws {
        ensureStarted()
        lock.lock()
        defer { lock.unlock() }
        if let scope {
            let expected = baseRimeDir.appendingPathComponent(originalScope == scope ? "user" : "hosts/\(scope)/user", isDirectory: true)
            guard expected == userDataDir else { throw CancellationError() }
        }
        if let dict = userDictYAML, !dict.isEmpty {
            try writeUserFile(named: "typeflow_user.dict.yaml", content: Self.filterDeletedDictionaryEntries(dict))
        }
        if let typo = typoPatchYAML, !typo.isEmpty {
            try writeUserFile(named: "typeflow_typo.custom.yaml", content: typo)
        }
    }

    func removeDeletedUserDictionaryEntries() throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let name = "typeflow_user.dict.yaml"
        let url = userDataDir.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        let original = try String(contentsOf: url, encoding: .utf8)
        let filtered = Self.filterDeletedDictionaryEntries(original)
        guard original != filtered else { return false }
        try writeUserFile(named: name, content: filtered)
        return true
    }

    private static func filterDeletedDictionaryEntries(_ yaml: String) -> String {
        var inBody = false
        return yaml.components(separatedBy: "\n").filter { line in
            if line.trimmingCharacters(in: .whitespacesAndNewlines) == "..." {
                inBody = true
            }
            guard inBody, !line.hasPrefix("#") else { return true }
            let fields = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            return fields.count < 2 || !LocalCandidateReranker.shared.isBlocked(
                code: String(fields[1]), text: String(fields[0])
            )
        }.joined(separator: "\n")
    }

    private func writeUserFile(named fileName: String, content: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: userDataDir, withIntermediateDirectories: true)
        let target = userDataDir.appendingPathComponent(fileName)
        let tmp = userDataDir.appendingPathComponent(".\(fileName).tmp")
        try content.write(to: tmp, atomically: true, encoding: .utf8)
        if fm.fileExists(atPath: target.path) {
            _ = try fm.replaceItemAt(target, withItemAt: tmp)
        } else {
            try fm.moveItem(at: tmp, to: target)
        }
    }

    public func createSession() -> TFRimeSessionId {
        ensureStarted()
        lock.lock()
        defer { lock.unlock() }
        guard isAvailable else { return 0 }
        return tf_rime_create_session()
    }

    public func ensureSession(_ sessionID: TFRimeSessionId) -> TFRimeSessionId {
        ensureStarted()
        lock.lock()
        defer { lock.unlock() }
        guard isAvailable else { return 0 }
        if sessionID != 0 && tf_rime_find_session(sessionID) {
            return sessionID
        }
        return tf_rime_create_session()
    }

    public func destroySession(_ sessionID: TFRimeSessionId) {
        lock.lock()
        defer { lock.unlock() }
        guard isAvailable, sessionID != 0 else { return }
        composingSessions.remove(sessionID)
        tf_rime_destroy_session(sessionID)
    }

    public func setAsciiMode(_ enabled: Bool, sessionID: TFRimeSessionId) {
        lock.lock()
        defer { lock.unlock() }
        guard isAvailable, sessionID != 0 else { return }
        "ascii_mode".withCString { opt in
            tf_rime_set_option(sessionID, opt, enabled)
        }
    }

    public func isAsciiMode(sessionID: TFRimeSessionId) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard isAvailable, sessionID != 0 else { return false }
        return "ascii_mode".withCString { opt in
            tf_rime_get_option(sessionID, opt)
        }
    }

    public func clearComposition(sessionID: TFRimeSessionId) {
        lock.lock()
        defer { lock.unlock() }
        guard isAvailable, sessionID != 0 else { return }
        composingSessions.remove(sessionID)
        tf_rime_clear_composition(sessionID)
    }

    func rawInput(sessionID: TFRimeSessionId) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard isAvailable, let raw = tf_rime_copy_input(sessionID) else { return nil }
        defer { tf_rime_free_string(raw) }
        return String(cString: raw)
    }

    func setPrivateMode(_ enabled: Bool, sessionID: TFRimeSessionId) {
        lock.lock()
        defer { lock.unlock() }
        guard isAvailable, sessionID != 0 else { return }
        "private_mode".withCString { option in
            if tf_rime_get_option(sessionID, option) != enabled {
                tf_rime_set_option(sessionID, option, enabled)
            }
        }
    }

    func setFullShape(_ enabled: Bool, sessionID: TFRimeSessionId) {
        lock.lock()
        defer { lock.unlock() }
        guard isAvailable, sessionID != 0 else { return }
        "full_shape".withCString { option in
            if tf_rime_get_option(sessionID, option) != enabled {
                tf_rime_set_option(sessionID, option, enabled)
            }
        }
    }

    public func commitComposition(sessionID: TFRimeSessionId) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard isAvailable, sessionID != 0 else { return nil }
        composingSessions.remove(sessionID)
        _ = tf_rime_commit_composition(sessionID)
        return takeCommitLocked(sessionID: sessionID)
    }

    // Called under the event lock, before handling the next key. Never replay a
    // commit or an incomplete prefix into the document.
    func restorePrefix(_ prefix: String, sessionID: TFRimeSessionId) -> RimeKeyResult? {
        guard !getSnapshotLocked(sessionID: sessionID).isComposing else { return nil }
        for byte in prefix.utf8 {
            let handled = tf_rime_process_key(sessionID, Int32(byte), 0)
            guard takeCommitLocked(sessionID: sessionID) == nil, handled else {
                clearComposition(sessionID: sessionID)
                return nil
            }
        }
        let snapshot = getSnapshotLocked(sessionID: sessionID)
        guard snapshot.isComposing, !snapshot.preedit.isEmpty,
              TypingKeyPolicy.rawASCII(input: rawInput(sessionID: sessionID), preedit: snapshot.preedit) == prefix else {
            clearComposition(sessionID: sessionID)
            return nil
        }
        return RimeKeyResult(handled: true, committedText: nil, snapshot: snapshot)
    }

    public func processEvent(_ event: NSEvent, sessionID: TFRimeSessionId, unshiftSpace: Bool = false) -> RimeKeyResult {
        lock.lock()
        defer { lock.unlock() }
        guard isAvailable, sessionID != 0, let mapped = mapNSEventToRimeKey(event) else {
            return RimeKeyResult(handled: false, committedText: nil, snapshot: .empty)
        }

        let mask = unshiftSpace ? mapped.mask & ~1 : mapped.mask
        let handled = tf_rime_process_key(sessionID, mapped.keycode, mask)
        let committed = takeCommitLocked(sessionID: sessionID)
        let snapshot = getSnapshotLocked(sessionID: sessionID)
        return RimeKeyResult(handled: handled, committedText: committed, snapshot: snapshot)
    }

    public func selectCandidate(index: Int, sessionID: TFRimeSessionId) -> RimeKeyResult {
        lock.lock()
        defer { lock.unlock() }
        guard isAvailable, sessionID != 0 else {
            return RimeKeyResult(handled: false, committedText: nil, snapshot: .empty)
        }
        let handled = tf_rime_select_candidate_on_page(sessionID, Int32(index))
        let committed = takeCommitLocked(sessionID: sessionID)
        let snapshot = getSnapshotLocked(sessionID: sessionID)
        return RimeKeyResult(handled: handled, committedText: committed, snapshot: snapshot)
    }

    public func turnPage(next: Bool, sessionID: TFRimeSessionId) -> RimeKeyResult {
        lock.lock()
        defer { lock.unlock() }
        guard isAvailable, sessionID != 0 else {
            return RimeKeyResult(handled: false, committedText: nil, snapshot: .empty)
        }
        let keycode: Int32 = next ? 0xff56 : 0xff55 // Page_Down / Page_Up
        let handled = tf_rime_process_key(sessionID, keycode, 0)
        let committed = takeCommitLocked(sessionID: sessionID)
        let snapshot = getSnapshotLocked(sessionID: sessionID)
        return RimeKeyResult(handled: handled, committedText: committed, snapshot: snapshot)
    }

    public func snapshot(sessionID: TFRimeSessionId) -> RimeSnapshot {
        lock.lock()
        defer { lock.unlock() }
        guard isAvailable, sessionID != 0 else { return .empty }
        return getSnapshotLocked(sessionID: sessionID)
    }

    // MARK: - Private Helpers

    private func takeCommitLocked(sessionID: TFRimeSessionId) -> String? {
        guard let cStr = tf_rime_take_commit(sessionID) else { return nil }
        defer { tf_rime_free_string(cStr) }
        let text = String(cString: cStr)
        return text.isEmpty ? nil : text
    }

    private func getSnapshotLocked(sessionID: TFRimeSessionId) -> RimeSnapshot {
        var raw = TFRimeState()
        guard tf_rime_get_state(sessionID, &raw) else { return .empty }
        defer { tf_rime_free_state(&raw) }
        if raw.is_composing { composingSessions.insert(sessionID) } else { composingSessions.remove(sessionID) }

        var items: [RimeCandidateItem] = []
        if raw.num_candidates > 0, let ptr = raw.candidates {
            items.reserveCapacity(Int(raw.num_candidates))
            for i in 0..<Int(raw.num_candidates) {
                let c = ptr[i]
                let text = c.text.map { String(cString: $0) } ?? ""
                let comment = c.comment.map { String(cString: $0) } ?? ""
                items.append(RimeCandidateItem(id: i, text: text, comment: comment))
            }
        }

        return RimeSnapshot(
            isComposing: raw.is_composing,
            isAsciiMode: raw.is_ascii_mode,
            isAsciiPunct: raw.is_ascii_punct,
            isFullShape: raw.is_full_shape,
            preedit: raw.preedit.map { String(cString: $0) } ?? "",
            cursorPos: Int(raw.cursor_pos),
            selStart: Int(raw.sel_start),
            selEnd: Int(raw.sel_end),
            pageSize: max(1, Int(raw.page_size)),
            pageNo: Int(raw.page_no),
            isLastPage: raw.is_last_page,
            highlightedIndex: Int(raw.highlighted_index),
            candidates: items,
            commitTextPreview: raw.commit_text_preview.map { String(cString: $0) } ?? "",
            schemaID: raw.schema_id.map { String(cString: $0) } ?? "",
            schemaName: raw.schema_name.map { String(cString: $0) } ?? ""
        )
    }

    private func locateLibrime() -> String? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let fw = Bundle.main.privateFrameworksPath {
            candidates.append("\(fw)/librime.1.dylib")
            candidates.append("\(fw)/librime.dylib")
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/opt/librime/lib/librime.1.dylib",
            "/opt/homebrew/lib/librime.1.dylib",
            "/usr/local/opt/librime/lib/librime.1.dylib",
            "/usr/local/lib/librime.1.dylib",
            "/Library/Input Methods/Squirrel.app/Contents/Frameworks/librime.1.dylib",
            "\(NSHomeDirectory())/Library/Input Methods/Squirrel.app/Contents/Frameworks/librime.1.dylib"
        ])
        return candidates.first(where: { fm.fileExists(atPath: $0) })
    }

    static func hasUserEntries(_ dictionary: String) -> Bool {
        var body = false
        for raw in dictionary.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if body || line.hasPrefix("import_tables:") { return true }
            if line == "..." { body = true }
        }
        return false
    }

    static func preparePersonalSchema(_ schema: String, usePersonal: Bool) -> String {
        if usePersonal {
            return schema.replacingOccurrences(
                of: "table_translator@typeflow_user",
                with: "script_translator@typeflow_user"
            )
        }
        return schema.components(separatedBy: "\n").filter {
            !["- typeflow_user", "- table_translator@typeflow_user", "- script_translator@typeflow_user"]
                .contains($0.trimmingCharacters(in: .whitespacesAndNewlines))
        }.joined(separator: "\n")
    }

    static func spellerAlphabet(for scheme: PinyinScheme) -> String {
        switch scheme {
        case .quanpin, .flypy, .ziranma:
            return "zyxwvutsrqponmlkjihgfedcbaZYXWVUTSRQPONMLKJIHGFEDCBA"
        case .mspy, .sogou:
            return "zyxwvutsrqponmlkjihgfedcbaZYXWVUTSRQPONMLKJIHGFEDCBA;"
        }
    }

    static func spellerAlgebra(
        scheme: PinyinScheme,
        strictPinyin: Bool,
        fuzzy: FuzzyPinyinOptions = .default,
        typoPatch: String? = nil
    ) -> [String] {
        switch scheme {
        case .quanpin:
            var rules = [
                // 兼容 v/u 互换（如 lv -> lu）
                "derive/^([nl])ve$/$1ue/",
                "derive/^([jqxy])u/$1v/",
                // 简拼（声母缩写）
                "abbrev/^([a-z]).+$/$1/",
                "abbrev/^([zcs]h).+$/$1/"
            ]
            if !strictPinyin {
                // 常见盲打顺手错拼纠错
                rules.append(contentsOf: [
                    "derive/([aeiou])ng$/$1gn/",
                    "derive/([dtngkhrzcs])o(u|ng)$/$1o/",
                    "derive/ao$/oa/",
                    "derive/([iu])a(o|ng?)$/a$1$2/",
                    "derive/([a-z])ing$/$1ign/",
                    "derive/([a-z])ian$/$1ain/",
                    "derive/([a-z])uan$/$1aun/",
                    "derive/([a-z])ang$/$1agn/"
                ])
                // 细分模糊音容错
                if fuzzy.zhChSh {
                    rules.append(contentsOf: [
                        "derive/^([zcs])h/$1/",
                        "derive/^([zcs])([^h])/$1h$2/"
                    ])
                }
                if fuzzy.nasal {
                    rules.append(contentsOf: [
                        "derive/([aei])n$/$1ng/",
                        "derive/([aei])ng$/$1n/",
                        "derive/ong$/on/"
                    ])
                }
                if fuzzy.ln {
                    rules.append(contentsOf: [
                        "derive/^l/n/",
                        "derive/^n/l/"
                    ])
                }
                if fuzzy.fh {
                    rules.append(contentsOf: [
                        "derive/^f/h/",
                        "derive/^h/f/"
                    ])
                }
                if fuzzy.rl {
                    rules.append(contentsOf: [
                        "derive/^r/l/",
                        "derive/^l/r/"
                    ])
                }
                if fuzzy.iangUang {
                    rules.append(contentsOf: [
                        "derive/([iu])an$/$1ang/",
                        "derive/([iu])ang$/$1an/"
                    ])
                }
                if let patch = typoPatch {
                    let learned = patch.components(separatedBy: .newlines).compactMap { line -> String? in
                        guard line.range(of: #"^    - derive/[a-z]+\$?/[a-z]+/$"#, options: .regularExpression) != nil else {
                            return nil
                        }
                        return String(line.dropFirst(6))
                    }
                    rules.append(contentsOf: learned)
                }
            }
            return rules

        case .flypy:
            // 小鹤双拼（基于 rime-ice double_pinyin_flypy 标准代数规则）
            return [
                "erase/^xx$/",
                "derive/^([jqxy])u$/$1v/",
                "xform/^([aoe])(ng)?$/$1$1$2/",
                "xform/^sh/U/",
                "xform/^ch/I/",
                "xform/^zh/V/",
                "xform/iu$/Q/",
                "xform/(.)ei$/$1W/",
                "xform/uan$/R/",
                "xform/[uv]e$/T/",
                "xform/un$/Y/",
                "xform/uo$/O/",
                "xform/ie$/P/",
                "xform/(.)i?ong$/$1S/",
                "xform/ing$|uai$/K/",
                "xform/(.)ai$/$1D/",
                "xform/(.)en$/$1F/",
                "xform/(.)eng$/$1G/",
                "xform/[iu]ang$/L/",
                "xform/(.)ang$/$1H/",
                "xform/ian$/M/",
                "xform/(.)an$/$1J/",
                "xform/(.)ou$/$1Z/",
                "xform/[iu]a$/X/",
                "xform/iao$/N/",
                "xform/(.)ao$/$1C/",
                "xform/ui$/V/",
                "xform/in$/B/",
                "xlit/QWRTYUIOPSDFGHJKLZXCVBNM/qwrtyuiopsdfghjklzxcvbnm/"
            ]

        case .ziranma:
            // 自然码双拼（基于 rime-ice double_pinyin 标准代数规则）
            return [
                "erase/^xx$/",
                "derive/^([jqxy])u$/$1v/",
                "xform/^([aoe])(ng)?$/$1$1$2/",
                "xform/^sh/U/",
                "xform/^ch/I/",
                "xform/^zh/V/",
                "xform/iu$/Q/",
                "xform/[iu]a$/W/",
                "xform/uan$/R/",
                "xform/[uv]e$/T/",
                "xform/ing$|uai$/Y/",
                "xform/uo$/O/",
                "xform/un$/P/",
                "xform/(.)i?ong$/$1S/",
                "xform/[iu]ang$/D/",
                "xform/(.)en$/$1F/",
                "xform/(.)eng$/$1G/",
                "xform/(.)ang$/$1H/",
                "xform/ian$/M/",
                "xform/(.)an$/$1J/",
                "xform/iao$/C/",
                "xform/(.)ao$/$1K/",
                "xform/(.)ai$/$1L/",
                "xform/(.)ei$/$1Z/",
                "xform/ie$/X/",
                "xform/ui$/V/",
                "xform/(.)ou$/$1B/",
                "xform/in$/N/",
                "xlit/QWRTYUIOPSDFGHJKLZXCVBNM/qwrtyuiopsdfghjklzxcvbnm/"
            ]

        case .mspy:
            // 微软双拼（基于 rime-ice double_pinyin_mspy 标准代数规则）
            return [
                "erase/^xx$/",
                "derive/^([nl])ve$/$1ue/",
                "xform/^([aoe].*)$/O$1/",
                "xform/^sh/U/",
                "xform/^ch/I/",
                "xform/^zh/V/",
                "xform/iu$/Q/",
                "xform/[iu]a$/W/",
                "xform/er$|uan$/R/",
                "xform/ue$/T/",
                "xform/uai$|v$/Y/",
                "xform/uo$/O/",
                "xform/un$/P/",
                "xform/i?ong$/S/",
                "xform/[iu]ang$/D/",
                "xform/en$/F/",
                "xform/eng$/G/",
                "xform/ang$/H/",
                "xform/ian$/M/",
                "xform/an$/J/",
                "xform/iao$/C/",
                "xform/ao$/K/",
                "xform/ai$/L/",
                "xform/ei$/Z/",
                "xform/ie$/X/",
                "xform/ui$|ve$/V/",
                "xform/ou$/B/",
                "xform/in$/N/",
                "xform/ing$/;/",
                "xlit/QWRTYUIOPSDFGHJKLZXCVBNM/qwrtyuiopsdfghjklzxcvbnm/"
            ]

        case .sogou:
            // 搜狗双拼（基于标准搜狗双拼代数规则）
            return [
                "erase/^xx$/",
                "derive/^([nl])v$/$1Y/",
                "xform/^([aoe].*)$/O$1/",
                "xform/^sh/U/",
                "xform/^ch/I/",
                "xform/^zh/V/",
                "xform/iu$/Q/",
                "xform/[iu]a$/W/",
                "xform/er$|uan$/R/",
                "xform/[uv]e$/T/",
                "xform/uai$/Y/",
                "xform/uo$/O/",
                "xform/un$/P/",
                "xform/i?ong$/S/",
                "xform/[iu]ang$/D/",
                "xform/en$/F/",
                "xform/eng$/G/",
                "xform/ang$/H/",
                "xform/ian$/M/",
                "xform/an$/J/",
                "xform/iao$/C/",
                "xform/ao$/K/",
                "xform/ai$/L/",
                "xform/ei$/Z/",
                "xform/ie$/X/",
                "xform/ui$/V/",
                "xform/ou$/B/",
                "xform/in$/N/",
                "xform/ing$/;/",
                "xlit/QWRTYUIOPSDFGHJKLZXCVBNM/qwrtyuiopsdfghjklzxcvbnm/"
            ]
        }
    }

    static func prepareSchema(
        _ baseSchema: String,
        scheme: PinyinScheme,
        strictPinyin: Bool,
        fuzzy: FuzzyPinyinOptions = .default,
        typoPatch: String? = nil,
        usePersonal: Bool = true
    ) -> String {
        var schema = baseSchema
        if let nameRange = schema.range(of: "  name: TypeFlow 全拼") {
            schema.replaceSubrange(nameRange, with: "  name: TypeFlow \(scheme.displayName)")
        }
        if let spellerStart = schema.range(of: "speller:\n"),
           let translatorStart = schema.range(of: "# 主翻译器") {
            let alphabet = spellerAlphabet(for: scheme)
            let algebraLines = spellerAlgebra(
                scheme: scheme,
                strictPinyin: strictPinyin,
                fuzzy: fuzzy,
                typoPatch: typoPatch
            ).map { "    - \($0)" }.joined(separator: "\n")
            let spellerSection = """
            speller:
              alphabet: \(alphabet)
              initials: zyxwvutsrqponmlkjihgfedcbaZYXWVUTSRQPONMLKJIHGFEDCBA
              delimiter: " '"
              algebra:
            \(algebraLines)


            """
            schema.replaceSubrange(spellerStart.lowerBound..<translatorStart.lowerBound, with: spellerSection)
        }
        return preparePersonalSchema(schema, usePersonal: usePersonal)
    }

    private func prepareDirectoriesAndConfigs() -> Bool {
        let fm = FileManager.default
        try? fm.createDirectory(at: userDataDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: sharedDataDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: logDir, withIntermediateDirectories: true)

        // Seed bundled Stage 1 Rime configs into userDataDir without overwriting user customizations
        guard let resPath = Bundle.main.resourcePath else { return false }
        let bundledRime = URL(fileURLWithPath: resPath).appendingPathComponent("rime", isDirectory: true)
        let seedFiles = [
            ("default.custom.yaml", false),
            ("typeflow_user.schema.yaml", true),
            ("typeflow_shortcodes.schema.yaml", true),
            ("typeflow_pinyin.custom.yaml", false),
            ("typeflow_shortcodes.dict.yaml", false),
            ("typeflow_user.dict.yaml", false),
            ("typeflow_pinyin.schema.yaml", true)
        ]
        var usePersonal = false
        for (name, overwrite) in seedFiles {
            let src = bundledRime.appendingPathComponent(name)
            let dst = userDataDir.appendingPathComponent(name)
            guard fm.fileExists(atPath: src.path) else { continue }
            if name == "typeflow_pinyin.schema.yaml", let baseSchema = try? String(contentsOf: src, encoding: .utf8) {
                let config = ConfigStore.shared.config
                let strict = AppEnvironment.defaults.bool(forKey: "typeflow.strictPinyin")
                let typoPatch = try? String(contentsOf: userDataDir.appendingPathComponent("typeflow_typo.custom.yaml"), encoding: .utf8)
                let dictionary = userDataDir.appendingPathComponent("typeflow_user.dict.yaml")
                usePersonal = (try? String(contentsOf: dictionary, encoding: .utf8)).map(Self.hasUserEntries) ?? false
                let schema = Self.prepareSchema(
                    baseSchema,
                    scheme: config.pinyinScheme,
                    strictPinyin: strict,
                    fuzzy: config.fuzzyPinyinOptions,
                    typoPatch: typoPatch,
                    usePersonal: usePersonal
                )
                if (try? String(contentsOf: dst, encoding: .utf8)) != schema {
                    // Rime compares seconds. A rapid delete and re-add must invalidate the last generated schema & prism.
                    try? fm.removeItem(at: userDataDir.appendingPathComponent("build/" + name))
                    try? fm.removeItem(at: userDataDir.appendingPathComponent("build/typeflow_pinyin.prism.bin"))
                    try? schema.write(to: dst, atomically: true, encoding: .utf8)
                }
                continue
            }
            if overwrite && fm.fileExists(atPath: dst.path) {
                try? fm.removeItem(at: dst)
            }
            if !fm.fileExists(atPath: dst.path) {
                try? fm.copyItem(at: src, to: dst)
            }
        }
        return usePersonal
    }

    private func mapNSEventToRimeKey(_ event: NSEvent) -> (keycode: Int32, mask: Int32)? {
        let flags = event.modifierFlags
        // Let Command shortcuts pass straight through to macOS apps
        if flags.contains(.command) {
            return nil
        }

        var mask: Int32 = 0
        if flags.contains(.shift) { mask |= (1 << 0) }
        if flags.contains(.capsLock) { mask |= (1 << 1) }
        if flags.contains(.control) { mask |= (1 << 2) }
        if flags.contains(.option) { mask |= (1 << 3) }

        switch event.keyCode {
        case 51: return (0xff08, mask) // BackSpace
        case 48: return (0xff09, mask) // Tab
        case 36, 76: return (0xff0d, mask) // Return / Enter
        case 53: return (0xff1b, mask) // Escape
        case 115: return (0xff50, mask) // Home
        case 123: return (0xff51, mask) // Left
        case 126: return (0xff52, mask) // Up
        case 124: return (0xff53, mask) // Right
        case 125: return (0xff54, mask) // Down
        case 116: return (0xff55, mask) // Page_Up
        case 121: return (0xff56, mask) // Page_Down
        case 119: return (0xff57, mask) // End
        case 117: return (0xffff, mask) // Forward Delete
        case 49: return (0x0020, mask) // Space
        default: break
        }

        guard let chars = event.characters, let scalar = chars.unicodeScalars.first else {
            return nil
        }
        let val = scalar.value
        if val >= 0x20 && val <= 0x7e {
            return (Int32(val), mask)
        }
        return nil
    }
}
