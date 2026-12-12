import Foundation

enum AppEnvironment {
    private static let installDirectories = [
        NSHomeDirectory() + "/Library/Input Methods",
        "/Library/Input Methods",
        "/Network/Library/Input Methods"
    ]

    static func isInputSource(at bundle: URL) -> Bool {
        installDirectories.contains(bundle.standardizedFileURL.deletingLastPathComponent().path)
    }

    static func settingsTarget(version: (URL) -> String? = MacUpdateFiles.version) -> URL? {
        for directory in installDirectories {
            let app = URL(fileURLWithPath: directory).appendingPathComponent("TypeFlow.app")
            guard let installed = version(app) else { continue }
            // An older user installation takes priority over a system-wide copy.
            return MacUpdateFiles.newer("0.8.1", than: installed) ? nil : app
        }
        return nil
    }

    static let defaults = UserDefaults.standard
    static let dataDirectory = URL.applicationSupportDirectory.appending(path: "TypeFlow", directoryHint: .isDirectory)
}
