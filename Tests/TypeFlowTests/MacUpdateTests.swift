import Foundation
import XCTest
@testable import TypeFlow

final class MacUpdateTests: XCTestCase {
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
