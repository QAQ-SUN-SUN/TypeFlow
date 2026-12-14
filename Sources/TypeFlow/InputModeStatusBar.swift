import AppKit
import Combine

/// Displays a crisp, template-rendered CN/EN badge in the macOS menu bar
/// while TypeFlow is the active input source, with quick access to mode toggle
/// and the TypeFlow Preferences window.
@MainActor
public final class InputModeStatusBar {
    public static let shared = InputModeStatusBar()

    private var statusItem: NSStatusItem?
    private var hideTask: Task<Void, Never>?
    private var currentIsAscii: Bool = false
    private var configObservation: AnyCancellable?
    private var clipboardObservation: AnyCancellable?
    private var updaterObservation: AnyCancellable?

    public var onToggleMode: (() -> Void)?
    public var onOpenPreferences: (() -> Void)?
    public var onSyncLexicon: (() -> Void)?
    public var onRedeployRime: (() -> Void)?

    private init() {
        configObservation = ConfigStore.shared.$config
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, let item = self.statusItem else { return }
                self.rebuildMenu(for: item, isAsciiMode: self.currentIsAscii)
            }
        clipboardObservation = ClipboardSyncClient.shared.$items
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, let item = self.statusItem else { return }
                self.rebuildMenu(for: item, isAsciiMode: self.currentIsAscii)
            }
        updaterObservation = Publishers.CombineLatest(
            DesktopUpdater.shared.$readyVersion.removeDuplicates(),
            DesktopUpdater.shared.$applying.removeDuplicates()
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _, _ in
            guard let self, let item = self.statusItem else { return }
            self.rebuildMenu(for: item, isAsciiMode: self.currentIsAscii)
        }
    }

    public func show(isAsciiMode: Bool) {
        hideTask?.cancel()
        hideTask = nil
        currentIsAscii = isAsciiMode

        let item: NSStatusItem
        if let existing = statusItem {
            item = existing
        } else {
            item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            if let button = item.button {
                button.toolTip = "TypeFlow 输入法状态与设置"
            }
            statusItem = item
        }

        item.isVisible = true
        applyBadge(to: item, isAsciiMode: isAsciiMode)
        rebuildMenu(for: item, isAsciiMode: isAsciiMode)
    }

    public func update(isAsciiMode: Bool) {
        currentIsAscii = isAsciiMode
        guard let item = statusItem, item.isVisible else { return }
        applyBadge(to: item, isAsciiMode: isAsciiMode)
        rebuildMenu(for: item, isAsciiMode: isAsciiMode)
    }

    public func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled else { return }
            self?.statusItem?.isVisible = false
        }
    }

    private func rebuildMenu(for item: NSStatusItem, isAsciiMode: Bool) {
        let menu = NSMenu(title: "TypeFlow")

        let modeTitle = isAsciiMode ? "当前：英文 (En) — 点击切回中文" : "当前：中文 (中) — 点击切到英文"
        let toggleItem = NSMenuItem(title: modeTitle, action: #selector(handleToggle(_:)), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)

        menu.addItem(.separator())

        if let ver = DesktopUpdater.shared.readyVersion {
            let updateTitle = DesktopUpdater.shared.applying
                ? "正在应用 v\(ver) 并重启…"
                : "立即更新到 v\(ver) 并重启"
            let updateItem = NSMenuItem(title: updateTitle, action: #selector(handleApplyUpdate(_:)), keyEquivalent: "")
            updateItem.target = self
            updateItem.isEnabled = !DesktopUpdater.shared.applying
            menu.addItem(updateItem)
            menu.addItem(.separator())
        }

        let prefsItem = NSMenuItem(title: "打开 TypeFlow 设置窗口…", action: #selector(handleOpenPrefs(_:)), keyEquivalent: ",")
        prefsItem.target = self
        menu.addItem(prefsItem)

        let punctuationItem = NSMenuItem(title: "程序员标点模式", action: #selector(handleToggleProgrammerPunctuation(_:)), keyEquivalent: "")
        punctuationItem.target = self
        punctuationItem.state = ConfigStore.shared.config.enableProgrammerPunctuation ? .on : .off
        menu.addItem(punctuationItem)

        menu.addItem(.separator())

        let syncItem = NSMenuItem(title: "立即同步跨端词库", action: #selector(handleSync(_:)), keyEquivalent: "")
        syncItem.target = self
        menu.addItem(syncItem)

        let redeployItem = NSMenuItem(title: "重新部署本地 Rime 词库", action: #selector(handleRedeploy(_:)), keyEquivalent: "")
        redeployItem.target = self
        menu.addItem(redeployItem)

        if ConfigStore.shared.config.useHostServer {
            menu.addItem(ClipboardStatusMenu.shared.item())
            menu.addItem(HostProfileMenu.shared.item())
        }
        item.menu = menu
    }

    @objc private func handleToggle(_ sender: Any?) {
        onToggleMode?()
    }

    @objc private func handleToggleProgrammerPunctuation(_ sender: Any?) {
        ConfigStore.shared.config.enableProgrammerPunctuation.toggle()
    }

    @objc private func handleOpenPrefs(_ sender: Any?) {
        if let handler = onOpenPreferences {
            handler()
        } else {
            PreferencesWindowController.shared.show()
        }
    }

    @objc private func handleSync(_ sender: Any?) {
        onSyncLexicon?()
    }

    @objc private func handleRedeploy(_ sender: Any?) {
        onRedeployRime?()
    }

    @objc private func handleApplyUpdate(_ sender: Any?) {
        DesktopUpdater.shared.applyNow(reopenSettings: PreferencesWindowController.shared.isVisible)
    }

    private func applyBadge(to item: NSStatusItem, isAsciiMode: Bool) {
        guard let button = item.button else { return }
        let label = isAsciiMode ? "En" : "中"
        button.image = renderTemplateBadge(text: label)
        button.imagePosition = .imageOnly
        button.title = ""
        button.toolTip = isAsciiMode
            ? "TypeFlow：当前英文模式（点击打开菜单或设置窗口）"
            : "TypeFlow：当前中文模式（点击打开菜单或设置窗口）"
    }

    private func renderTemplateBadge(text: String) -> NSImage {
        let size = NSSize(width: 24, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setStroke()
            NSColor.black.setFill()

            let borderRect = NSRect(x: 1.5, y: 1.5, width: rect.width - 3.0, height: rect.height - 3.0)
            let path = NSBezierPath(roundedRect: borderRect, xRadius: 3.5, yRadius: 3.5)
            path.lineWidth = 1.25
            path.stroke()

            let fontSize: CGFloat = text.count == 1 ? 11.0 : 10.5
            let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor.black
            ]
            let attrStr = NSAttributedString(string: text, attributes: attrs)
            let textSize = attrStr.size()
            let drawOrigin = NSPoint(
                x: (rect.width - textSize.width) / 2.0,
                y: (rect.height - textSize.height) / 2.0 + (text.count == 1 ? 0.5 : 0.0)
            )
            attrStr.draw(at: drawOrigin)
            return true
        }
        image.isTemplate = true
        return image
    }
}

@MainActor
final class HostProfileMenu: NSObject {
    static let shared = HostProfileMenu()

    func item() -> NSMenuItem {
        let config = ConfigStore.shared.config
        let root = NSMenuItem(title: "当前主机模型", action: nil, keyEquivalent: "")
        let menu = NSMenu()
        let choices = [("", "跟随主机默认")] + config.cachedHostProfiles.map { ($0.id, $0.name) }
        for (id, name) in choices {
            let option = NSMenuItem(title: name, action: #selector(selectProfile(_:)), keyEquivalent: "")
            option.target = self
            option.representedObject = id
            option.state = config.hostProfileID == id ? .on : .off
            menu.addItem(option)
        }
        root.submenu = menu
        return root
    }

    @objc private func selectProfile(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { ConfigStore.shared.config.hostProfileID = id }
    }
}

@MainActor
final class ClipboardStatusMenu: NSObject {
    static let shared = ClipboardStatusMenu()

    func item() -> NSMenuItem {
        let root = NSMenuItem(title: "跨端剪贴板", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "跨端剪贴板")
        let enabled = ConfigStore.shared.config.enableClipboardSync
        let recent = Array(ClipboardSyncClient.shared.items.prefix(5))

        if !enabled {
            let off = NSMenuItem(title: "同步已暂停（可在设置中开启）", action: nil, keyEquivalent: "")
            off.isEnabled = false
            menu.addItem(off)
        } else if recent.isEmpty {
            let empty = NSMenuItem(title: "暂无云端剪贴板记录", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            for entry in recent {
                let entryItem = NSMenuItem(
                    title: entry.truncatedSummary(limit: 28),
                    action: #selector(copyEntry(_:)),
                    keyEquivalent: ""
                )
                entryItem.target = self
                entryItem.representedObject = entry
                if !entry.device_name.isEmpty {
                    entryItem.toolTip = "\(entry.device_name)：\(entry.singleLineSummary)"
                }
                menu.addItem(entryItem)
            }
        }

        menu.addItem(.separator())

        let syncNow = NSMenuItem(title: "立即同步", action: #selector(syncClipboard(_:)), keyEquivalent: "")
        syncNow.target = self
        menu.addItem(syncNow)

        let clearAll = NSMenuItem(title: "清空云端剪贴板", action: #selector(clearClipboard(_:)), keyEquivalent: "")
        clearAll.target = self
        clearAll.isEnabled = !ClipboardSyncClient.shared.items.isEmpty
        menu.addItem(clearAll)

        root.submenu = menu
        return root
    }

    @objc private func copyEntry(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? SyncedClipboardItem else { return }
        ClipboardSyncClient.shared.copyItemToLocal(entry)
    }

    @objc private func syncClipboard(_ sender: Any?) {
        Task { @MainActor in
            await ClipboardSyncClient.shared.syncNow(force: true)
        }
    }

    @objc private func clearClipboard(_ sender: Any?) {
        Task { @MainActor in
            await ClipboardSyncClient.shared.clearAll()
        }
    }
}
