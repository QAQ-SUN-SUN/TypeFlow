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
}
