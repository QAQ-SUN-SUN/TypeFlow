import Foundation

/// A copy opened from the build folder must not register a second IMK server
/// or read and write the running input source's learning queue and Rime files.
enum AppEnvironment {
    static func isInputSource(at bundle: URL) -> Bool {
        let parent = bundle.standardizedFileURL.deletingLastPathComponent().path
        return parent == NSHomeDirectory() + "/Library/Input Methods"
            || parent == "/Library/Input Methods"
            || parent == "/Network/Library/Input Methods"
    }

    static let preview = !isInputSource(at: Bundle.main.bundleURL)
    static let defaults = preview ? UserDefaults(suiteName: "com.local.TypeFlow.SettingsPreview")! : .standard
    static let dataDirectory = URL.applicationSupportDirectory
        .appending(path: preview ? "TypeFlow/SettingsPreview" : "TypeFlow", directoryHint: .isDirectory)
}
