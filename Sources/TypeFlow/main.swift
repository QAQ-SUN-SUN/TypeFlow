import AppKit
import InputMethodKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    var server: IMKServer?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        AppEnvironment.preview
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if AppEnvironment.preview {
            PreferencesWindowController.shared.show()
            return false
        }
        return true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if AppEnvironment.preview {
            NSApp.setActivationPolicy(.regular)
            PreferencesWindowController.shared.show()
            return
        }

        let connectionName = Bundle.main.object(forInfoDictionaryKey: "InputMethodConnectionName") as? String
            ?? "TypeFlow_1_Connection"
        let bundleIdentifier = Bundle.main.bundleIdentifier ?? "com.local.inputmethod.TypeFlow"
        self.server = IMKServer(name: connectionName, bundleIdentifier: bundleIdentifier)
        if ConfigStore.shared.config.enableLocalRime {
            DispatchQueue.global(qos: .userInitiated).async {
                RimeEngine.shared.ensureStarted()
            }
        }
        Task { @MainActor in
            HostSyncClient.shared.startBackgroundSyncLoop()
            DesktopUpdater.shared.configure()
        }
    }
}

MacUpdateFiles.activateOnLaunch()
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
