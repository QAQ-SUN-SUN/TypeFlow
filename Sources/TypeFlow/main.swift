import AppKit
import InputMethodKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    var server: IMKServer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let connectionName = Bundle.main.object(forInfoDictionaryKey: "InputMethodConnectionName") as? String
            ?? "TypeFlow_1_Connection"
        let bundleIdentifier = Bundle.main.bundleIdentifier ?? "com.local.inputmethod.TypeFlow"
        self.server = IMKServer(name: connectionName, bundleIdentifier: bundleIdentifier)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
