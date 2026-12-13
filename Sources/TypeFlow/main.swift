import AppKit
import InputMethodKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    var server: IMKServer?

    private static let settingsRequest = Notification.Name("com.local.inputmethod.TypeFlow.showSettings")
    private static let settingsArgument = "--show-settings"

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if server != nil { PreferencesWindowController.shared.show() }
        return false
    }

    @objc private func showSettings(_ notification: Notification) {
        Task { @MainActor in PreferencesWindowController.shared.show() }
    }

    // A copy in Downloads or build/ only opens the installed input source's window.
    // Never initialize a second IMK server, Rime engine or preferences store here.
    private func openInstalledSettings() {
        guard let target = AppEnvironment.settingsTarget() else {
            showInstallHelp()
            return
        }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: "com.local.inputmethod.TypeFlow")
        if let inputSource = running.first(where: { $0.bundleURL?.standardizedFileURL.path == target.path && !$0.isTerminated }) {
            DistributedNotificationCenter.default().postNotificationName(
                Self.settingsRequest, object: String(inputSource.processIdentifier), userInfo: nil,
                deliverImmediately: true)
            NSApp.terminate(nil)
            return
        }

        // Both copies have the same bundle ID. Without an explicit new instance
        // Launch Services can return the requesting build instead of the input source.
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.arguments = [Self.settingsArgument]
        configuration.activates = false
        NSWorkspace.shared.openApplication(at: target, configuration: configuration) { running, _ in
            DispatchQueue.main.async {
                guard running?.bundleURL?.standardizedFileURL.path == target.path else {
                    self.showInstallHelp()
                    return
                }
                NSApp.terminate(nil)
            }
        }
    }

    private func showInstallHelp() {
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "未能打开 TypeFlow 输入法设置"
        alert.informativeText = "请将 TypeFlow.app 安装或更新到 ~/Library/Input Methods/，再切换到 TypeFlow 输入法。已有旧版时，请先切换到其他输入源并备份原应用。"
        alert.addButton(withTitle: "打开输入法目录")
        alert.addButton(withTitle: "关闭")
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory() + "/Library/Input Methods"))
        }
        NSApp.terminate(nil)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard AppEnvironment.isInputSource(at: Bundle.main.bundleURL) else {
            openInstalledSettings()
            return
        }

        let connectionName = Bundle.main.object(forInfoDictionaryKey: "InputMethodConnectionName") as? String
            ?? "TypeFlow_1_Connection"
        let bundleIdentifier = Bundle.main.bundleIdentifier ?? "com.local.inputmethod.TypeFlow"
        self.server = IMKServer(name: connectionName, bundleIdentifier: bundleIdentifier)
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(showSettings(_:)), name: Self.settingsRequest,
            object: String(ProcessInfo.processInfo.processIdentifier), suspensionBehavior: .deliverImmediately)
        if CommandLine.arguments.contains(Self.settingsArgument) {
            PreferencesWindowController.shared.show()
        }
        if ConfigStore.shared.config.enableLocalRime {
            DispatchQueue.global(qos: .userInitiated).async {
                RimeEngine.shared.ensureStarted()
            }
        }
        Task { @MainActor in
            HostSyncClient.shared.startBackgroundSyncLoop()
            ClipboardSyncClient.shared.start()
            DesktopUpdater.shared.configure()
        }
    }
}

MacUpdateFiles.activateOnLaunch()
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
