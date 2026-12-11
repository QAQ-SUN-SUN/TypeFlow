import AppKit
import InputMethodKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    var server: IMKServer?

    func applicationDidFinishLaunching(_ notification: Notification) {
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
