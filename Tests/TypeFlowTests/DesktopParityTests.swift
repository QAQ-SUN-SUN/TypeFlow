import Foundation
import CryptoKit
import Security
import Testing
@testable import TypeFlow

struct DesktopParityTests {
    @Test func inaccessibleQueueKeyDoesNotPromptOrDiscardPendingData() throws {
        func interactionAllowed() -> Bool {
            var flag = DarwinBoolean(false)
            #expect(SecKeychainGetUserInteractionAllowed(&flag) == errSecSuccess)
            return flag.boolValue
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let previous = LearningQueueStorage(file: file, key: SymmetricKey(size: .bits256))
        try previous.save([["text": "你好"]], scope: "local")
        let original = try Data(contentsOf: file)
        let before = interactionAllowed()
        var requests = 0
        let queue = LearningQueueStorage(file: file) {
            requests += 1
            #expect(!interactionAllowed())
            throw CocoaError(.fileReadNoPermission)
        }
        #expect(throws: CocoaError.self) { try queue.load(scope: "local") }
        #expect(interactionAllowed() == before)
        #expect(throws: CocoaError.self) { try queue.save([["text": "再见"]], scope: "local") }
        #expect(throws: CocoaError.self) { try queue.save([], scope: "local") }
        #expect(requests == 1)
        #expect(try Data(contentsOf: file) == original)
        try queue.save([], scope: "local", discardPrevious: true)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func settingsOpenOnlyInCompatibleInputSource() {
        let personal = NSHomeDirectory() + "/Library/Input Methods/TypeFlow.app"
        let system = "/Library/Input Methods/TypeFlow.app"
        #expect(AppEnvironment.settingsTarget(version: { _ in nil }) == nil)
        #expect(AppEnvironment.settingsTarget(version: { _ in "0.9.0" })?.path == personal)
        #expect(AppEnvironment.settingsTarget(version: { $0.path == system ? "0.9.1" : nil })?.path == system)
        #expect(AppEnvironment.settingsTarget(version: { $0.path == personal ? "0.8.1" : "0.9.0" }) == nil)
    }

    @Test func inputSourceRequiresInstallation() {
        for path in [NSHomeDirectory() + "/Library/Input Methods", "/Library/Input Methods", "/Network/Library/Input Methods"] {
            #expect(AppEnvironment.isInputSource(at: URL(fileURLWithPath: path + "/TypeFlow.app")))
        }
        for path in ["/tmp/build", "/tmp/Library/Input Methods", "/Applications"] {
            #expect(!AppEnvironment.isInputSource(at: URL(fileURLWithPath: path + "/TypeFlow.app")))
        }
    }

    @Test func emptyPersonalDictionaryDoesNotBlockPinyin() {
        let header = "---\r\nname: typeflow_user\r\n...\r\n  # no entries\r\n"
        #expect(!RimeEngine.hasUserEntries(header))
        #expect(RimeEngine.hasUserEntries(header + "你好\tni hao\t10\r\n"))
        #expect(RimeEngine.hasUserEntries("---\nimport_tables:\n  - personal\n...\n"))
        let schema = "  - typeflow_user\n  - table_translator@typeflow_user\n  - script_translator\n"
        #expect(RimeEngine.preparePersonalSchema(schema, usePersonal: false) == "  - script_translator\n")
        #expect(RimeEngine.preparePersonalSchema(schema, usePersonal: true) == "  - typeflow_user\n  - script_translator@typeflow_user\n  - script_translator\n")
    }

    @Test func desktopNavigation() {
        #expect(SettingsPage.allCases.map(\.rawValue) == ["主机与模型", "热键与行为", "词库与学习", "保护词表", "实时测试台", "延迟诊断"])
    }

    @Test func upgradeDoesNotOptInToAutomaticRequests() throws {
        var config = try JSONDecoder().decode(TypeFlowConfig.self, from: Data("{}".utf8))
        #expect(!config.enableAutoPauseTrigger)
        #expect(!config.enableAutoBoundaryTrigger)
        #expect(!config.enableCapsLockTrigger)
        #expect(!config.enableCapsLockDoubleTap)
        #expect(config.autoPauseDelayMs == 500)
        #expect(!config.allowsAutomaticInput(in: "com.apple.Terminal"))
        #expect(!config.allowsAutomaticInput(in: "com.jetbrains.Idea"))
        #expect(!config.allowsAutomaticInput(in: nil))
        config.enableAutoPauseTrigger = true
        config.enableAutoBoundaryTrigger = true
        config.enableCapsLockDoubleTap = true
        config.disableAutoForDevApps = false
        config.enableAutoAsciiForDevApps = false
        #expect(config.allowsAutomaticInput(in: "com.apple.Terminal"))
        #expect(try JSONDecoder().decode(TypeFlowConfig.self, from: JSONEncoder().encode(config)) == config)
        let high = try JSONDecoder().decode(TypeFlowConfig.self, from: Data(#"{"autoPauseDelayMs":9999}"#.utf8))
        #expect(high.autoPauseDelayMs == 1500)
        #expect(TypeFlowConfig.parseList("one，two, three\nfour, ") == ["one", "two", "three", "four"])
    }

    @Test func pinyinConfidence() {
        for text in ["nihao", "jin tian", "xi'an", "women qu chifan", "jintian API"] {
            #expect(AutomaticConversion.recognizes(text, protectedTerms: ["API"]))
        }
        for text in ["data", "demo", "menu", "women", "man can run", "niHao", "nihao.com", "nihao123",
                     "ni", "你好", "api", "ni''hao", "nihao@test", "nihao", "nihao TypeFlow"] {
            #expect(!AutomaticConversion.recognizes(text, protectedTerms: ["nihao", "TypeFlow"]))
        }
    }

    @Test func verifiedPassThroughRanges() {
        let caret = NSRange(location: 7, length: 0)
        #expect(AutomaticConversion.replacementRange(selection: caret, prior: "nihao", original: "nihao\n") == NSRange(location: 2, length: 6))
        #expect(AutomaticConversion.replacementRange(selection: caret, prior: "niha", original: "nihao") == NSRange(location: 3, length: 5))
        for selection in [NSRange(location: NSNotFound, length: 0), NSRange(location: 1, length: 0), NSRange(location: 9, length: 2)] {
            #expect(AutomaticConversion.replacementRange(selection: selection, prior: "nihao", original: "nihao,") == nil)
        }
        #expect(AutomaticConversion.replacementRange(selection: caret, prior: "other", original: "nihao,") == nil)
    }

    @Test func hostAddressAndModel() {
        #expect(HostEndpoint.base(" example.org:8443/ime/ ")?.absoluteString == "https://example.org:8443/ime")
        #expect(HostEndpoint.base("http://127.0.0.1:8765")?.scheme == "http")
        for invalid in ["", "//host", "https:/host", "file:///a", "https://host?q=a", "https://user@host", "host#x", "host\\path"] {
            #expect(HostEndpoint.base(invalid) == nil)
        }
        var config = TypeFlowConfig.default
        #expect(config.modelLabel.contains(config.activeProfile.name))
        config.useHostServer = true
        #expect(config.modelLabel.contains("跟随主机默认"))
        config.cachedHostProfiles = [HostProfile(id: "p", name: "测试模型", model: "m", configured: true)]
        config.hostProfileID = "p"
        #expect(config.modelLabel == "主机 · 测试模型")
    }

    @Test func wrappingKeepsChoicesInDisplayOrder() {
        let sizes = [110, 110, 225, 600, 22].map { CGSize(width: $0, height: 26) }
        let (points, size) = CandidateRows.positions(sizes, limit: 440)
        #expect(points.map(\.x) == [0, 110, 0, 0, 0])
        #expect(points.map(\.y) == [0, 0, 28, 56, 84])
        #expect(size == CGSize(width: 440, height: 110))
    }

    @MainActor @Test func diagnosticsRequireOptInAndClear() {
        let probe = CompatibilityDiagnostics()
        probe.observe(panel: true, caret: true, commit: true)
        #expect(!probe.active)
        probe.start()
        probe.observe(panel: true, caret: true, commit: true)
        #expect(probe.active && probe.composing && probe.located && probe.committed)
        probe.clear()
        #expect(probe.remaining == nil)
        #expect(!probe.active && !probe.composing && !probe.located && !probe.committed)
    }
}
