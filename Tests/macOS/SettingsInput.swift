// Local, opt-in integration test. Only the test window receives the generated key events.
import AppKit
import Carbon

let identifier = "com.local.inputmethod.TypeFlow"
let launcher = URL(fileURLWithPath: "build/TypeFlow.app", isDirectory: true)
let installed = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Input Methods/TypeFlow.app")
if CommandLine.arguments.contains("--icons-only") {
    verifySwitcherIcon()
    print("通过：TypeFlow 的输入源已注册，常规、白色选中和兼容图标均使用声波图案")
    exit(0)
}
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

// Older menu processes can keep the former PDF URL across an app upgrade.
// Compare the actual silhouettes, not just the bundle's registered filename.
func iconMask(_ url: URL, pixels: Int, highlighted: Bool = false) -> [Bool] {
    guard let image = NSImage(contentsOf: url), image.size == NSSize(width: 16, height: 16),
          let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                       bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                       colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let context = NSGraphicsContext(bitmapImageRep: bitmap) else { fail("无法读取图标 " + url.lastPathComponent) }
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = context
    image.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
    return (0..<(pixels * pixels)).map {
        guard let color = bitmap.colorAt(x: $0 % pixels, y: $0 / pixels),
              color.alphaComponent > 0.5 else { return false }
        if highlighted && min(color.redComponent, color.greenComponent, color.blueComponent) < 0.95 {
            fail("选中图标缺少白色前景")
        }
        return true
    }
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
    let legacy = expected.deletingLastPathComponent().appendingPathComponent("TypeFlowTemplate.pdf")
    guard let alternate = bundle.object(forInfoDictionaryKey: "tsInputMethodAlternateIconFileKey") as? String,
          let selected = bundle.resourceURL?.appendingPathComponent(alternate) else { fail("未声明选中图标") }
    for pixels in [16, 32] {
        let mask = iconMask(expected, pixels: pixels)
        let middle = mask[(pixels * pixels / 2)..<(pixels * pixels / 2 + pixels)]
        let bars = zip(middle, middle.dropFirst()).filter { !$0 && $1 }.count
        guard bars == 5, mask == iconMask(legacy, pixels: pixels),
              mask == iconMask(selected, pixels: pixels, highlighted: true) else {
            fail("常规、选中和兼容图标在 \(pixels) 像素下未同时显示五条声波")
        }
    }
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
