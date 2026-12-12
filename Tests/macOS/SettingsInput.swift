// Local, opt-in integration test. Only the test window receives the generated key events.
import AppKit
import Carbon

let identifier = "com.local.inputmethod.TypeFlow"
let launcher = URL(fileURLWithPath: "build/TypeFlow.app", isDirectory: true)
let installed = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Input Methods/TypeFlow.app")
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 150),
                      styleMask: [.titled], backing: .buffered, defer: false)
window.title = "TypeFlow · 本地输入验证"
let text = NSTextView(frame: window.contentView!.bounds)
text.font = .systemFont(ofSize: 24)
window.contentView = text
window.center()
window.makeKeyAndOrderFront(nil)
window.makeFirstResponder(text)
app.activate(ignoringOtherApps: true)

func fail(_ reason: String) -> Never {
    print(reason)
    exit(1)
}

func inputSource() -> NSRunningApplication? {
    let processes = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
    guard processes.count == 1, processes.first?.bundleURL?.path == installed.path else { return nil }
    return processes.first
}

func verifySwitcherIcon() {
    let filter = [kTISPropertyInputSourceID as String: identifier] as CFDictionary
    let sources = TISCreateInputSourceList(filter, false).takeRetainedValue() as! [TISInputSource]
    guard let source = sources.first,
          let raw = TISGetInputSourceProperty(source, kTISPropertyIconImageURL),
          let bundle = Bundle(url: installed),
          let name = bundle.object(forInfoDictionaryKey: "tsInputMethodIconFileKey") as? String,
          let expected = bundle.resourceURL?.appendingPathComponent(name),
          (Unmanaged<CFURL>.fromOpaque(raw).takeUnretainedValue() as URL).standardizedFileURL.path == expected.standardizedFileURL.path,
          bundle.object(forInfoDictionaryKey: "TISIconIsTemplate") as? Bool == true,
          let image = bundle.image(forResource: name), image.isTemplate, image.isValid,
          image.size == NSSize(width: 16, height: 16),
          Set(image.representations.map(\.pixelsWide)).isSuperset(of: [16, 32])
    else { fail("系统输入源图标路径、模板标记或分辨率异常") }
}

func verifySettings(owner: pid_t, deadline: TimeInterval) {
    guard let source = inputSource(), source.processIdentifier == owner, source.isActive else {
        if ProcessInfo.processInfo.systemUptime >= deadline { fail("设置窗口没有回到原输入法进程") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { verifySettings(owner: owner, deadline: deadline) }
        return
    }
    let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
    guard windows.contains(where: {
        $0["kCGWindowOwnerPID"] as? pid_t == owner && $0["kCGWindowLayer"] as? Int == 0
    }) else { fail("未找到输入法设置窗口") }
    print("通过：系统输入法已上屏「你好」，同一进程已打开设置窗口")
    exit(0)
}

let keys = [kVK_ANSI_N, kVK_ANSI_I, kVK_ANSI_H, kVK_ANSI_A, kVK_ANSI_O, kVK_Space]
func send(_ index: Int) {
    guard window.isKeyWindow, window.firstResponder === text, !IsSecureEventInputEnabled(),
          text.inputContext?.selectedKeyboardInputSource == identifier else {
        fail("请选中 TypeFlow 中文模式并保持测试窗口在前台")
    }
    if index == keys.count {
        guard text.string == "你好", !text.hasMarkedText() else { fail("nihao + 空格未上屏「你好」") }
        verifySwitcherIcon()
        guard let source = inputSource(), NSWorkspace.shared.open(launcher) else { fail("请先安装并构建 TypeFlow") }
        verifySettings(owner: source.processIdentifier, deadline: ProcessInfo.processInfo.systemUptime + 10)
        return
    }
    if index == keys.count - 1 && !text.hasMarkedText() { fail("系统没有进入拼音组词状态") }
    guard let key = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(keys[index]), keyDown: true) else {
        fail("无法创建测试按键")
    }
    key.flags = []
    guard let event = NSEvent(cgEvent: key) else { fail("无法转换测试按键") }
    app.postEvent(event, atStart: false)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { send(index + 1) }
}

DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { send(0) }
app.run()
