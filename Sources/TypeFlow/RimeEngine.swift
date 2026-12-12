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
    public let handled: Bool
    public let committedText: String?
    public let snapshot: RimeSnapshot
}

public final class RimeEngine {
    public static let shared = RimeEngine()

    private let lock = NSRecursiveLock()
    private var composingSessions: Set<TFRimeSessionId> = []

    // Hold across a complete input event so maintenance cannot start between API calls.
    func beginTyping() -> Bool { lock.try() }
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
        guard !usePersonal else { return schema }
        return schema.components(separatedBy: "\n").filter {
            !["- typeflow_user", "- table_translator@typeflow_user", "- script_translator@typeflow_user"]
                .contains($0.trimmingCharacters(in: .whitespacesAndNewlines))
        }.joined(separator: "\n")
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
            if name == "typeflow_pinyin.schema.yaml", var schema = try? String(contentsOf: src, encoding: .utf8),
               let start = schema.range(of: "    # 常见盲打"), let end = schema.range(of: "# 主翻译器") {
                if AppEnvironment.defaults.bool(forKey: "typeflow.strictPinyin") {
                    schema.removeSubrange(start.lowerBound..<end.lowerBound)
                } else if let patch = try? String(contentsOf: userDataDir.appendingPathComponent("typeflow_typo.custom.yaml"), encoding: .utf8) {
                    let rules = patch.components(separatedBy: .newlines).filter {
                        $0.range(of: #"^    - derive/[a-z]+\$?/[a-z]+/$"#, options: .regularExpression) != nil
                    }
                    schema.insert(contentsOf: rules.joined(separator: "\n") + "\n", at: end.lowerBound)
                }
                let dictionary = userDataDir.appendingPathComponent("typeflow_user.dict.yaml")
                usePersonal = (try? String(contentsOf: dictionary, encoding: .utf8)).map(Self.hasUserEntries) ?? false
                schema = Self.preparePersonalSchema(schema, usePersonal: usePersonal)
                if (try? String(contentsOf: dst, encoding: .utf8)) != schema {
                    // Rime compares seconds. A rapid delete and re-add must invalidate the last generated schema.
                    try? fm.removeItem(at: userDataDir.appendingPathComponent("build/" + name))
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
