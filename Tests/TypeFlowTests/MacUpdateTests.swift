import Foundation
import XCTest
@testable import TypeFlow

final class MacUpdateTests: XCTestCase {
    func testGitHubFallbackSelectsHighestValidMacVersionAcrossPages() async throws {
        let hash = String(repeating: "a", count: 64)
        func item(_ tag: String, draft: Bool = false, preview: Bool = false,
                  digest: String? = nil, scheme: String = "https") -> [String: Any] {
            ["tag_name": tag, "draft": draft, "prerelease": preview,
             "assets": [["name": "TypeFlow-macOS-universal.zip",
                         "browser_download_url": "\(scheme)://github.com/\(tag)/app.zip",
                         "digest": "sha256:" + (digest ?? hash)]]]
        }
        let pages = [[item("ios-v9.0.0"), item("windows-v9.0.0"), item("v1.2.9"),
                      item("macos-v4.0.0", preview: true), item("v4.0.1", draft: true)],
                     [item("macos-v1.2.10"), item("macos-v2.0.0", digest: "123"),
                      item("macos-v2.0.1", scheme: "http"), item("v2.0.2-beta")]]
        let result = try await MacRelease.githubLatest { page in
            (try JSONSerialization.data(withJSONObject: pages[page - 1]), page < pages.count)
        }
        XCTAssertEqual(result.version, "1.2.10")
        XCTAssertEqual(result.sha256, hash)
        let legacy = try await MacRelease.githubLatest { _ in
            (try JSONSerialization.data(withJSONObject: pages[0]), false)
        }
        XCTAssertEqual(legacy.version, "1.2.9")
    }

    func testPreparingSecondUpdateKeepsInstalledBundleAndReplacesPendingBundle() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        func make(_ version: String) throws -> URL {
            let app = root.appendingPathComponent(version + ".app")
            let contents = app.appendingPathComponent("Contents")
            try fm.createDirectory(at: contents, withIntermediateDirectories: true)
            let plist = ["CFBundleIdentifier": "com.local.inputmethod.TypeFlow", "CFBundleExecutable": "TypeFlow",
                         "CFBundleShortVersionString": version]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: contents.appendingPathComponent("Info.plist"))
            return app
        }
        let installed = try make("0.5.0")
        let pending = root.appendingPathComponent("pending.app")
        try MacUpdateFiles.publish(make("0.5.1"), to: pending)
        let newer = try make("0.5.10")
        try MacUpdateFiles.publish(newer, to: pending)
        XCTAssertEqual(MacUpdateFiles.version(installed), "0.5.0")
        XCTAssertEqual(MacUpdateFiles.version(pending), "0.5.10")
        XCTAssertEqual(MacUpdateFiles.version(newer), "0.5.1")
        XCTAssertTrue(MacUpdateFiles.newer("0.5.10", than: "0.5.9"))
        XCTAssertFalse(MacUpdateFiles.newer("0.5.0", than: "0.5.0"))
    }

    func testSilentUpdateReadinessRespectsComposingOpenWindowDebounceAndIdle() {
        let base = SilentUpdateReadiness(
            isBackgroundDownloadEnabled: true,
            hasReadyUpdate: true,
            isApplying: false,
            isComposing: false,
            hasOpenUIWindow: false,
            isActiveInputSource: false,
            deactivatedAt: 100.0,
            lastActivityAt: 100.0
        )

        // Deactivate grace window (3.0s)
        XCTAssertFalse(base.shouldApplySilently(now: 102.9))
        XCTAssertTrue(base.shouldApplySilently(now: 103.0))
        XCTAssertTrue(base.shouldApplySilently(now: 105.0))

        // Inactive without deactivatedAt timestamp must not trigger
        var missingDeactivate = base
        missingDeactivate.deactivatedAt = nil
        XCTAssertFalse(missingDeactivate.shouldApplySilently(now: 500.0))

        // Active input source requires >= 120s idle
        var active = base
        active.isActiveInputSource = true
        active.deactivatedAt = nil
        active.lastActivityAt = 100.0
        XCTAssertFalse(active.shouldApplySilently(now: 103.0))
        XCTAssertFalse(active.shouldApplySilently(now: 219.9))
        XCTAssertTrue(active.shouldApplySilently(now: 220.0))
        XCTAssertTrue(active.shouldApplySilently(now: 300.0))

        // Never while composing
        var composing = base
        composing.isComposing = true
        XCTAssertFalse(composing.shouldApplySilently(now: 500.0))

        // Never while settings or learning center window is open
        var openWindow = base
        openWindow.hasOpenUIWindow = true
        XCTAssertFalse(openWindow.shouldApplySilently(now: 500.0))

        // Never while already applying
        var applying = base
        applying.isApplying = true
        XCTAssertFalse(applying.shouldApplySilently(now: 500.0))

        // Never when background download is disabled
        var disabled = base
        disabled.isBackgroundDownloadEnabled = false
        XCTAssertFalse(disabled.shouldApplySilently(now: 500.0))

        // Never when no pending update exists
        var noUpdate = base
        noUpdate.hasReadyUpdate = false
        XCTAssertFalse(noUpdate.shouldApplySilently(now: 500.0))
    }

    func testSwapInstalledBundleSwapsAtomicallyAndRollsBackOnPostSwapFailure() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }

        func makeBundle(named name: String, version: String, marker: String) throws -> URL {
            let app = root.appendingPathComponent(name)
            let contents = app.appendingPathComponent("Contents")
            try fm.createDirectory(at: contents, withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "CFBundleIdentifier": "com.local.inputmethod.TypeFlow",
                "CFBundleExecutable": "TypeFlow",
                "CFBundleShortVersionString": version
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: contents.appendingPathComponent("Info.plist"))
            try marker.write(to: contents.appendingPathComponent("marker.txt"), atomically: true, encoding: .utf8)
            return app
        }

        let installed = try makeBundle(named: "TypeFlow.app", version: "1.0.0", marker: "old")
        let sameVersion = try makeBundle(named: "same.app", version: "1.0.0", marker: "same")
        let olderVersion = try makeBundle(named: "older.app", version: "0.9.9", marker: "older")
        let pending = try makeBundle(named: "pending.app", version: "1.0.1", marker: "new")

        // Reject same or older versions without modifying installed bundle
        XCTAssertThrowsError(try MacUpdateFiles.swapInstalledBundle(ready: sameVersion, installed: installed, verifySignature: false))
        XCTAssertEqual(MacUpdateFiles.version(installed), "1.0.0")
        XCTAssertThrowsError(try MacUpdateFiles.swapInstalledBundle(ready: olderVersion, installed: installed, verifySignature: false))
        XCTAssertEqual(MacUpdateFiles.version(installed), "1.0.0")

        // Roll back atomically if postSwap throws
        enum RelaunchError: Error { case spawnFailed }
        var postSwapObservedNewVersion = false
        XCTAssertThrowsError(
            try MacUpdateFiles.swapInstalledBundle(ready: pending, installed: installed, verifySignature: false) {
                postSwapObservedNewVersion = (MacUpdateFiles.version(installed) == "1.0.1")
                throw RelaunchError.spawnFailed
            }
        )
        XCTAssertTrue(postSwapObservedNewVersion)
        XCTAssertEqual(MacUpdateFiles.version(installed), "1.0.0")
        XCTAssertEqual(MacUpdateFiles.version(pending), "1.0.1")
        XCTAssertEqual(try String(contentsOf: installed.appendingPathComponent("Contents/marker.txt"), encoding: .utf8), "old")

        // Succeed atomically when postSwap succeeds
        var postSwapCalled = false
        try MacUpdateFiles.swapInstalledBundle(ready: pending, installed: installed, verifySignature: false) {
            postSwapCalled = true
        }
        XCTAssertTrue(postSwapCalled)
        XCTAssertEqual(MacUpdateFiles.version(installed), "1.0.1")
        XCTAssertEqual(MacUpdateFiles.version(pending), "1.0.0")
        XCTAssertEqual(try String(contentsOf: installed.appendingPathComponent("Contents/marker.txt"), encoding: .utf8), "new")
    }
}
