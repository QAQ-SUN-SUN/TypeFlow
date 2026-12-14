import AppKit
import CRimeShim
import CryptoKit
import Darwin
import Foundation

struct SilentUpdateReadiness: Equatable {
    static let deactivateGraceSeconds: TimeInterval = 3.0
    static let idleThresholdSeconds: TimeInterval = 120.0

    var isBackgroundDownloadEnabled: Bool
    var hasReadyUpdate: Bool
    var isApplying: Bool
    var isComposing: Bool
    var hasOpenUIWindow: Bool
    var isActiveInputSource: Bool
    var deactivatedAt: TimeInterval?
    var lastActivityAt: TimeInterval

    func shouldApplySilently(now: TimeInterval) -> Bool {
        guard isBackgroundDownloadEnabled,
              hasReadyUpdate,
              !isApplying,
              !isComposing,
              !hasOpenUIWindow else {
            return false
        }
        if !isActiveInputSource {
            guard let deactivatedAt else { return false }
            return now - deactivatedAt >= Self.deactivateGraceSeconds
        }
        return now - lastActivityAt >= Self.idleThresholdSeconds
    }
}

@MainActor
final class DesktopUpdater: ObservableObject {
    static let shared = DesktopUpdater()
    nonisolated static let preference = "TypeFlowBackgroundUpdates"
    nonisolated static let automaticPreference = "TypeFlowAutomaticChecks"
    @Published private(set) var status = "就绪"
    @Published private(set) var checking = false
    @Published private(set) var readyVersion: String?
    @Published private(set) var applying = false
    private var loop: Task<Void, Never>?
    private var idleMonitorTask: Task<Void, Never>?
    private var delayedEvaluateTask: Task<Void, Never>?
    private var isActiveInputSource = false
    private var isComposing = false
    private var deactivatedAt: TimeInterval?
    private var lastActivityAt: TimeInterval = Date().timeIntervalSinceReferenceDate

    func configure() {
        loop?.cancel()
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.automaticPreference) == nil {
            defaults.set(defaults.bool(forKey: Self.preference), forKey: Self.automaticPreference)
        }
        refreshReadyVersion()
        if let ver = readyVersion, status == "就绪" {
            status = readyStatusMessage(for: ver)
        }
        guard defaults.bool(forKey: Self.automaticPreference) else {
            loop = nil
            return
        }
        loop = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            while !Task.isCancelled {
                await check()
                try? await Task.sleep(nanoseconds: 21_600_000_000_000)
            }
        }
    }

    func refreshReadyVersion() {
        if let pending = MacUpdateFiles.version(MacUpdateFiles.ready),
           MacUpdateFiles.newer(pending, than: UpdateClient.currentAppVersion) {
            readyVersion = pending
        } else {
            readyVersion = nil
        }
        updateIdleMonitor()
    }

    func noteInputSourceActive(_ active: Bool) {
        let now = Date().timeIntervalSinceReferenceDate
        isActiveInputSource = active
        lastActivityAt = now
        if active {
            deactivatedAt = nil
            delayedEvaluateTask?.cancel()
            delayedEvaluateTask = nil
        } else {
            isComposing = false
            deactivatedAt = now
            scheduleDelayedEvaluate(afterSeconds: 3.5)
        }
    }

    func noteTypingActivity(isComposing: Bool) {
        self.isComposing = isComposing
        self.lastActivityAt = Date().timeIntervalSinceReferenceDate
    }

    func noteComposingChanged(_ composing: Bool) {
        self.isComposing = composing
        self.lastActivityAt = Date().timeIntervalSinceReferenceDate
    }

    func scheduleDelayedEvaluate(afterSeconds: TimeInterval = 3.5) {
        guard readyVersion != nil,
              UserDefaults.standard.bool(forKey: Self.preference),
              !applying else {
            return
        }
        delayedEvaluateTask?.cancel()
        delayedEvaluateTask = Task { @MainActor [weak self] in
            let nanos = UInt64(max(0, afterSeconds) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled else { return }
            self?.evaluateSilentApplyIfNeeded()
        }
    }

    func evaluateSilentApplyIfNeeded() {
        guard MacUpdateFiles.isInstalled else { return }
        let readiness = SilentUpdateReadiness(
            isBackgroundDownloadEnabled: UserDefaults.standard.bool(forKey: Self.preference),
            hasReadyUpdate: readyVersion != nil,
            isApplying: applying,
            isComposing: isComposing,
            hasOpenUIWindow: PreferencesWindowController.shared.isVisible || LearningCenterWindowController.shared.isVisible,
            isActiveInputSource: isActiveInputSource,
            deactivatedAt: deactivatedAt,
            lastActivityAt: lastActivityAt
        )
        guard readiness.shouldApplySilently(now: Date().timeIntervalSinceReferenceDate) else { return }
        performApply(reopenSettings: false, relaunchInBackground: true)
    }

    func applyNow(reopenSettings: Bool) {
        performApply(reopenSettings: reopenSettings, relaunchInBackground: !reopenSettings)
    }

    private func performApply(reopenSettings: Bool, relaunchInBackground: Bool) {
        guard !applying else { return }
        guard MacUpdateFiles.isInstalled else {
            status = "请先将 TypeFlow.app 安装到当前用户的「资源库/Input Methods」目录。"
            return
        }
        refreshReadyVersion()
        guard let ver = readyVersion else {
            status = "当前没有可应用的更新"
            return
        }
        applying = true
        loop?.cancel()
        loop = nil
        idleMonitorTask?.cancel()
        idleMonitorTask = nil
        delayedEvaluateTask?.cancel()
        delayedEvaluateTask = nil
        status = "正在应用 v\(ver) 并重启输入法…"

        Task { @MainActor in
            do {
                try await Task.detached(priority: .userInitiated) {
                    try MacUpdateFiles.swapInstalledBundle(verifySignature: true) {
                        if reopenSettings || relaunchInBackground {
                            try MacUpdateFiles.spawnDetachedRelaunch(reopenSettings: reopenSettings)
                        }
                    }
                }.value
                if RimeEngine.shared.isAvailable && RimeEngine.shared.beginTyping() {
                    tf_rime_finalize()
                    RimeEngine.shared.endTyping()
                }
                UserDefaults.standard.synchronize()
                NSApp.terminate(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    exit(0)
                }
            } catch {
                self.applying = false
                self.status = "应用更新失败：\(error.localizedDescription)"
                self.updateIdleMonitor()
            }
        }
    }

    private func updateIdleMonitor() {
        let shouldMonitor = readyVersion != nil
            && UserDefaults.standard.bool(forKey: Self.preference)
            && !applying
        if shouldMonitor {
            guard idleMonitorTask == nil else { return }
            idleMonitorTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 15_000_000_000)
                    guard !Task.isCancelled else { return }
                    self?.evaluateSilentApplyIfNeeded()
                }
            }
        } else {
            idleMonitorTask?.cancel()
            idleMonitorTask = nil
        }
    }

    private func readyStatusMessage(for version: String) -> String {
        "v\(version) 已就绪，将在空闲或切换输入法时自动生效，也可立即重启"
    }

    func check() async {
        guard !checking, !applying else { return }
        checking = true
        defer { checking = false }
        do {
            guard MacUpdateFiles.isInstalled else { throw UpdateFailure("请先将 TypeFlow.app 安装到当前用户的「资源库/Input Methods」目录。") }
            let config = ConfigStore.shared.config
            let host = HostEndpoint.base(config.hostServerURL)
            status = "正在检查版本…"
            let asset = try await MacRelease.latest(host: host, token: config.hostAccessToken)
            try Task.checkCancellation()
            guard MacUpdateFiles.newer(asset.version, than: UpdateClient.currentAppVersion) else {
                refreshReadyVersion()
                status = "当前已是最新版本"
                return
            }
            guard UserDefaults.standard.bool(forKey: Self.preference) else {
                refreshReadyVersion()
                status = "发现 v\(asset.version)，开启后台下载更新后可准备安装"
                return
            }
            if MacUpdateFiles.version(MacUpdateFiles.ready) == asset.version {
                refreshReadyVersion()
                status = readyStatusMessage(for: asset.version)
                evaluateSilentApplyIfNeeded()
                return
            }
            status = "正在下载 v\(asset.version)…"
            let staged = try await MacUpdateFiles.download(asset, host: host, token: config.hostAccessToken)
            defer { try? FileManager.default.removeItem(at: staged.deletingLastPathComponent()) }
            try Task.checkCancellation()
            guard UserDefaults.standard.bool(forKey: Self.preference) else { return }
            try MacUpdateFiles.publish(staged)
            refreshReadyVersion()
            status = readyStatusMessage(for: asset.version)
            evaluateSilentApplyIfNeeded()
        } catch {
            status = Task.isCancelled ? "已停止后台更新" : error.localizedDescription
        }
    }
}

private struct UpdateFailure: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

struct MacRelease {
    let version: String
    let url: URL
    let sha256: String

    static func trusted(_ url: URL) -> Bool {
        url.scheme == "https" || (url.scheme == "http" && ["localhost", "127.0.0.1", "[::1]"].contains(url.host ?? ""))
    }

    static func latest(host: URL?, token: String) async throws -> Self {
        if let host, trusted(host),
           let result = try? await UpdateClient.shared.checkForUpdates(hostURL: host.absoluteString, accessToken: token) {
            guard result.enabled else { throw UpdateFailure("主机已关闭版本更新") }
            if !result.hasUpdate { return Self(version: UpdateClient.currentAppVersion, url: host, sha256: "") }
            if let asset = result.assets?["app_package"] ?? nil,
               let url = asset.url.flatMap(URL.init(string:)), let hash = asset.sha256 {
                return try validated(result.latestVersion, url, hash)
            }
        }
        return try await githubLatest { page in
            let endpoint = URL(string: "https://api.github.com/repos/QAQ-SUN-SUN/TypeFlow/releases?per_page=100&page=\(page)")!
            let (data, response) = try await URLSession.shared.data(from: endpoint)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                throw UpdateFailure("无法获取发布信息，请检查主机地址、访问令牌与网络。")
            }
            return (data, http.value(forHTTPHeaderField: "Link")?.contains(#"rel="next""#) == true)
        }
    }

    static func githubLatest(fetch: (Int) async throws -> (Data, Bool)) async throws -> Self {
        struct Release: Decodable {
            struct Asset: Decodable { let name: String; let browser_download_url: String; let digest: String? }
            let tag_name: String
            let draft, prerelease: Bool
            let assets: [Asset]
        }
        var best: Self?
        var page = 1
        while true {
            let (data, more) = try await fetch(page)
            for release in try JSONDecoder().decode([Release].self, from: data) {
                let tag = release.tag_name
                guard !release.draft, !release.prerelease,
                      tag.range(of: #"^(macos-)?v[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil,
                      let asset = release.assets.first(where: { $0.name == "TypeFlow-macOS-universal.zip" }),
                      let digest = asset.digest, digest.hasPrefix("sha256:"),
                      let url = URL(string: asset.browser_download_url),
                      let item = try? validated(String(tag.dropFirst(tag.hasPrefix("macos-") ? 7 : 1)),
                                                url, String(digest.dropFirst(7))) else { continue }
                if best.map({ MacUpdateFiles.newer(item.version, than: $0.version) }) ?? true {
                    best = item
                }
            }
            if !more { break }
            page += 1
        }
        guard let best else { throw UpdateFailure("未找到含有效 SHA-256 的 macOS 稳定版安装包") }
        return best
    }

    private static func validated(_ version: String, _ url: URL, _ hash: String) throws -> Self {
        guard trusted(url), hash.count == 64, hash.allSatisfy({ $0.isHexDigit }),
              version.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) != nil else { throw UpdateFailure("发布地址、稳定版本号或 SHA-256 无效") }
        return Self(version: version, url: url, sha256: hash.lowercased())
    }
}

enum MacUpdateFiles {
    static let installed = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Input Methods/TypeFlow.app")
    private static let cache = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/TypeFlow/Updates")
    static var ready: URL { cache.appendingPathComponent("pending.app") }
    static var isInstalled: Bool { Bundle.main.bundleURL.standardizedFileURL.path == installed.standardizedFileURL.path }

    static func version(_ app: URL) -> String? {
        guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              plist["CFBundleIdentifier"] as? String == "com.local.inputmethod.TypeFlow",
              plist["CFBundleExecutable"] as? String == "TypeFlow" else { return nil }
        return plist["CFBundleShortVersionString"] as? String
    }

    static func newer(_ version: String, than current: String) -> Bool {
        version.compare(current, options: .numeric) == .orderedDescending
    }

    private static func run(_ path: String, _ args: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UpdateFailure("更新包解压或签名验证失败") }
    }

    fileprivate static func download(_ release: MacRelease, host: URL?, token: String) async throws -> URL {
        var req = URLRequest(url: release.url)
        if let host, host.scheme == release.url.scheme, host.host == release.url.host, host.port == release.url.port,
           release.url.path.hasPrefix("/v1/updates/download/"), !token.isEmpty {
            req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        }
        let (zip, response) = try await URLSession.shared.download(for: req)
        defer { try? FileManager.default.removeItem(at: zip) }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let final = response.url, MacRelease.trusted(final) else { throw UpdateFailure("下载更新失败") }
        let digest = SHA256.hash(data: try Data(contentsOf: zip, options: .mappedIfSafe)).map { String(format: "%02x", $0) }.joined()
        guard digest == release.sha256 else { throw UpdateFailure("更新包 SHA-256 与发布清单不一致") }
        let dir = cache.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            try run("/usr/bin/ditto", ["-x", "-k", zip.path, dir.path])
            let app = dir.appendingPathComponent("TypeFlow.app")
            guard version(app) == release.version else { throw UpdateFailure("包内版本与发布清单不一致") }
            try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
            return app
        } catch {
            try? FileManager.default.removeItem(at: dir)
            throw error
        }
    }

    static func publish(_ app: URL, to destination: URL = ready) throws {
        let lock = try lockDirectory(destination.deletingLastPathComponent())
        defer { close(lock) }
        if let existing = version(destination), let incoming = version(app), newer(existing, than: incoming) { return }
        if FileManager.default.fileExists(atPath: destination.path) {
            guard renamex_np(app.path, destination.path, UInt32(RENAME_SWAP)) == 0 else { throw POSIXError(.EIO) }
        } else {
            try FileManager.default.moveItem(at: app, to: destination)
        }
    }

    private static func lockDirectory(_ directory: URL) throws -> Int32 {
        let fd = open(directory.appendingPathComponent(".lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(.EACCES) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw UpdateFailure("另一个输入法进程正在处理更新")
        }
        return fd
    }

    static func swapInstalledBundle(
        ready: URL = ready,
        installed: URL = installed,
        verifySignature: Bool = true,
        postSwap: (() throws -> Void)? = nil
    ) throws {
        let lock = try lockDirectory(ready.deletingLastPathComponent())
        defer { close(lock) }
        guard let next = version(ready), let current = version(installed) else {
            throw UpdateFailure("待应用更新包或当前输入法信息不完整")
        }
        guard newer(next, than: current) else {
            throw UpdateFailure("待应用版本 v\(next) 不高于当前版本 v\(current)")
        }
        if verifySignature {
            try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", ready.path])
        }
        guard renamex_np(ready.path, installed.path, UInt32(RENAME_SWAP)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        do {
            try postSwap?()
        } catch {
            _ = renamex_np(ready.path, installed.path, UInt32(RENAME_SWAP))
            throw error
        }
    }

    static func spawnDetachedRelaunch(
        installed: URL = installed,
        reopenSettings: Bool,
        parentPID: pid_t = getpid()
    ) throws {
        let script = """
        trap '' HUP
        i=0
        while [ "$i" -lt 150 ] && kill -0 "$1" 2>/dev/null; do
            sleep 0.1
            i=$((i + 1))
        done
        if [ "$3" = "1" ]; then
            /usr/bin/open -n "$2" --args --show-settings
        else
            /usr/bin/open -n -g "$2"
        fi
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "_", String(parentPID), installed.path, reopenSettings ? "1" : "0"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    // Called before constructing IMKServer. No composition session exists at this point.
    static func activateOnLaunch() {
        guard UserDefaults.standard.bool(forKey: DesktopUpdater.preference), isInstalled,
              let lock = try? lockDirectory(cache) else { return }
        defer { close(lock) }
        guard let next = version(ready), let current = version(installed), newer(next, than: current),
              (try? run("/usr/bin/codesign", ["--verify", "--deep", "--strict", ready.path])) != nil,
              renamex_np(ready.path, installed.path, UInt32(RENAME_SWAP)) == 0 else { return }
        execv(installed.appendingPathComponent("Contents/MacOS/TypeFlow").path, CommandLine.unsafeArgv)
        // execv returns only on failure. Restore the working bundle.
        _ = renamex_np(ready.path, installed.path, UInt32(RENAME_SWAP))
    }
}
