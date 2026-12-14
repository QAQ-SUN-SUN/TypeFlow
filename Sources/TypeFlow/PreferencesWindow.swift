import AppKit
import SwiftUI

@MainActor
public final class PreferencesWindowController: NSObject, NSWindowDelegate {
    public static let shared = PreferencesWindowController()

    private var window: NSWindow?

    public var isVisible: Bool { window?.isVisible == true }

    private override init() { super.init() }

    public func windowWillClose(_ notification: Notification) {
        CompatibilityDiagnostics.shared.clear()
        Task { @MainActor in
            DesktopUpdater.shared.evaluateSilentApplyIfNeeded()
            DesktopUpdater.shared.scheduleDelayedEvaluate()
        }
    }

    public func show() {
        ensureStandardEditMenu()
        if NSApp.activationPolicy() == .prohibited {
            NSApp.setActivationPolicy(.accessory)
        }

        if let existing = window {
            if existing.isMiniaturized { existing.deminiaturize(nil) }
            existing.collectionBehavior.insert(.moveToActiveSpace)
            existing.orderFrontRegardless()
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let rootView = PreferencesRootView(store: ConfigStore.shared)
        let hosting = NSHostingController(rootView: rootView)

        let win = NSWindow(contentViewController: hosting)
        win.title = "TypeFlow 输入法设置 · v\(UpdateClient.currentAppVersion)"
        win.delegate = self
        win.appearance = NSAppearance(named: .aqua)
        hosting.sizingOptions = []
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.setContentSize(NSSize(width: 960, height: 700))
        win.minSize = NSSize(width: 740, height: 500)
        win.center()
        win.isReleasedWhenClosed = false
        win.collectionBehavior = [.moveToActiveSpace]

        self.window = win
        win.orderFrontRegardless()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func ensureStandardEditMenu() {
        if NSApp.mainMenu?.item(withTitle: "Edit") != nil {
            return
        }
        let mainMenu = NSApp.mainMenu ?? NSMenu()
        let editMenuItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)
        NSApp.mainMenu = mainMenu
    }
}

struct PreferencesRootView: View {
    @ObservedObject var store: ConfigStore
    @State var page: SettingsPage = .host

    var body: some View {
        HStack(spacing: 0) {
            SettingsSidebar(selection: $page)
            VStack(alignment: .leading, spacing: 5) {
                Text(page.rawValue).font(.system(size: 25, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 28)
                // Keep drafts, test results and scroll positions when changing sections.
                ZStack {
                    ForEach(SettingsPage.allCases, id: \.self) { item in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 14) {
                                if !item.subtitle.isEmpty {
                                    Text(item.subtitle).foregroundStyle(DesktopStyle.muted).padding(.bottom, 6)
                                }
                                switch item {
                                case .host: HostSettings(store: store)
                                case .behavior: BehaviorSettings(store: store)
                                case .learning: LearningSettings(store: store)
                                case .terms: ProtectedTerms(store: store)
                                case .playground: PlaygroundView(store: store)
                                case .latency: HostLatencyDiagnosticsView(store: store)
                                }
                            }.padding(.horizontal, 28).padding(.bottom, 22)
                        }
                        .opacity(page == item ? 1 : 0)
                        .disabled(page != item).allowsHitTesting(page == item).accessibilityHidden(page != item)
                    }
                }
            }.padding(.top, 22)
        }
        .font(.system(size: 13)).foregroundStyle(DesktopStyle.ink)
        .background(DesktopStyle.background)
        .tint(DesktopStyle.accent).buttonStyle(DesktopButton())
        .textFieldStyle(DesktopField()).toggleStyle(DesktopSwitch())
        .environment(\.colorScheme, .light)
        .defaultAppStorage(AppEnvironment.defaults)
    }
}

private struct HostSettings: View {
    @ObservedObject var store: ConfigStore
    @State private var address = ""
    @State private var token = ""
    @State private var status = ""
    @State private var syncing = false

    var body: some View {
        SettingsCard("主机连接") {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                GridRow {
                    Text("主机地址").frame(width: 70, alignment: .leading)
                    TextField("https://ime.example.com", text: $address).accessibilityLabel("主机地址")
                }
                GridRow {
                    Text("访问令牌")
                    SecureField("主机未配置令牌时可留空", text: $token).accessibilityLabel("访问令牌")
                }
                GridRow {
                    Color.clear.frame(width: 1, height: 1)
                    HStack(spacing: 12) {
                        Button { save() } label: {
                            Label(syncing ? "同步中…" : "保存并同步模型", systemImage: "arrow.triangle.2.circlepath")
                        }.buttonStyle(DesktopButton(primary: true)).disabled(syncing)
                        Text(edited && status.isEmpty ? "尚未保存，仍使用原配置" : status).font(.system(size: 12)).foregroundStyle(DesktopStyle.muted).lineLimit(3)
                    }
                }
            }.disabled(syncing)
            Toggle("走自建主机中转服务", isOn: $store.config.useHostServer)
            if store.config.useHostServer {
                Toggle("主机转换时保留口语表达", isOn: $store.config.preserveColloquial)
            }
        }
        .onChange(of: address) { if edited { status = "" } }
        .onChange(of: token) { if edited { status = "" } }
        .onAppear {
            address = store.config.hostServerURL
            token = store.config.hostAccessToken
        }
        SettingsCard {
            HStack {
                Text("可用模型").font(.system(size: 15, weight: .semibold))
                Text("\(store.config.cachedHostProfiles.count)").fontWeight(.semibold)
                    .foregroundStyle(DesktopStyle.accent).padding(.horizontal, 7).padding(.vertical, 2)
                    .background(DesktopStyle.tint, in: RoundedRectangle(cornerRadius: 6))
                Spacer()
                Text("选择后立即使用主机模型").font(.caption).foregroundStyle(DesktopStyle.muted)
            }
            if store.config.cachedHostProfiles.isEmpty {
                Text("尚无模型，请先保存主机信息并同步。")
                    .foregroundStyle(DesktopStyle.muted).frame(maxWidth: .infinity, minHeight: 55)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        modelRow(id: "", name: "跟随主机默认", model: "", provider: "")
                        ForEach(store.config.cachedHostProfiles) { profile in
                            modelRow(id: profile.id, name: profile.name, model: profile.model, provider: profile.provider ?? "")
                        }
                    }
                }.frame(height: min(177, CGFloat(store.config.cachedHostProfiles.count * 53 + 42)))
            }
        }
        ClipboardSyncSettings(store: store)
        UpdateSettings()
        if !store.config.useHostServer {
            SettingsCard("模型与接口 · 本机直连") {
                DirectModelsView(store: store).frame(minHeight: 330)
                    .buttonStyle(.automatic).textFieldStyle(.roundedBorder)
            }
        }
    }

    private func modelRow(id: String, name: String, model: String, provider: String) -> some View {
        let selected = store.config.useHostServer && store.config.hostProfileID == id
        return Button {
            store.config.hostProfileID = id
            store.config.useHostServer = true
        } label: {
            HStack(spacing: 11) {
                Image(systemName: "square.3.layers.3d").font(.system(size: 17))
                    .foregroundStyle(DesktopStyle.accent).frame(width: 34, height: 34)
                    .background(Color(rgb: 0xF3F4FC), in: RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.system(size: 14, weight: .semibold))
                    if !model.isEmpty { Text(model).font(.caption).foregroundStyle(DesktopStyle.muted) }
                }
                Spacer()
                Text(provider).foregroundStyle(DesktopStyle.muted)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 17)).foregroundStyle(selected ? DesktopStyle.accent : DesktopStyle.line)
            }.lineLimit(1).padding(.horizontal, 10).padding(.vertical, 5).contentShape(Rectangle())
                .background(selected ? DesktopStyle.tint : .clear, in: RoundedRectangle(cornerRadius: 7))
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var edited: Bool {
        address != store.config.hostServerURL || token != store.config.hostAccessToken
    }

    private func save() {
        guard let url = HostEndpoint.base(address) else { status = HostSyncError.invalidHostURL.localizedDescription; return }
        address = url.absoluteString
        token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        var config = store.config
        config.hostServerURL = address
        config.hostAccessToken = token
        config.useHostServer = true
        store.config = config
        syncing = true
        status = "正在获取模型…"
        Task {
            defer { syncing = false }
            do {
                try await HostSyncClient.shared.fetchHostProfiles(config: store.config)
                status = "已同步 \(store.config.cachedHostProfiles.count) 个可用模型"
            } catch { status = "已保存。\(error.localizedDescription)" }
        }
    }
}

private struct ClipboardSyncSettings: View {
    @ObservedObject var store: ConfigStore
    @ObservedObject private var clipboard = ClipboardSyncClient.shared

    var body: some View {
        SettingsCard("跨端剪贴板同步") {
            Toggle("启用跨端剪贴板同步", isOn: $store.config.enableClipboardSync)
            Text("AES-256-GCM 端到端加密同步，主机仅存密文，验证码/密钥均可安全跨端粘贴。")
                .font(.caption).foregroundStyle(DesktopStyle.muted)
            if !store.config.useHostServer {
                Text("请先开启「走自建主机中转服务」以在多台设备间同步剪贴板。")
                    .font(.caption).foregroundStyle(DesktopStyle.muted)
            } else if store.config.enableClipboardSync {
                HStack(spacing: 8) {
                    Button(clipboard.isSyncing ? "同步中…" : "刷新") {
                        Task { await clipboard.syncNow(force: true) }
                    }.disabled(clipboard.isSyncing)
                    Button("立即推送") {
                        Task { await clipboard.pushCurrentClipboard() }
                    }.disabled(clipboard.isSyncing)
                    Button("清空云端") {
                        Task { await clipboard.clearAll() }
                    }.disabled(clipboard.isSyncing || clipboard.items.isEmpty)
                    Spacer()
                    Text(clipboard.lastStatus)
                        .font(.caption).foregroundStyle(DesktopStyle.muted).lineLimit(2)
                }
                if clipboard.items.isEmpty {
                    Text("暂无云端剪贴板记录。复制文本后将自动端到端加密并同步。")
                        .font(.caption).foregroundStyle(DesktopStyle.muted)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(clipboard.items) { item in
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.singleLineSummary)
                                            .font(.system(size: 13))
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        Text(metaLine(for: item))
                                            .font(.caption)
                                            .foregroundStyle(DesktopStyle.muted)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 8)
                                    Button("复制") {
                                        clipboard.copyItemToLocal(item)
                                    }
                                    Button("删除") {
                                        Task { await clipboard.deleteItem(item.id) }
                                    }
                                }
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(Color(rgb: 0xFAFBFE), in: RoundedRectangle(cornerRadius: 7))
                                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(DesktopStyle.line))
                            }
                        }
                    }.frame(height: min(190, CGFloat(clipboard.items.count * 52)))
                }
            }
        }
    }

    private func metaLine(for item: SyncedClipboardItem) -> String {
        let source = item.device_name.isEmpty ? "未知设备" : item.device_name
        guard item.ts > 0 else { return source }
        let date = Date(timeIntervalSince1970: TimeInterval(item.ts))
        let timeText = DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .short)
        return "\(source) · \(timeText)"
    }
}

private struct UpdateSettings: View {
    @ObservedObject private var updater = DesktopUpdater.shared
    @AppStorage(DesktopUpdater.preference) private var download = false
    @AppStorage(DesktopUpdater.automaticPreference) private var automatic = false

    var body: some View {
        SettingsCard {
            HStack(spacing: 12) {
                Text("软件更新").font(.system(size: 15, weight: .semibold))
                Text("v\(UpdateClient.currentAppVersion)").foregroundStyle(DesktopStyle.muted)
                Spacer()
                if let ver = updater.readyVersion {
                    Button(updater.applying ? "正在重启…" : "立即更新并重启") {
                        updater.applyNow(reopenSettings: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(updater.applying || updater.checking)
                    .help("应用已就绪的 v\(ver) 并重新打开设置窗口")
                }
                Button(updater.checking ? "检查中…" : "检查更新") { Task { await updater.check() } }
                    .disabled(updater.checking || updater.applying)
            }
            HStack(spacing: 24) {
                Toggle("自动检查", isOn: $automatic)
                Toggle("后台下载更新", isOn: $download).disabled(!automatic)
            }
            Text(updater.status).foregroundStyle(DesktopStyle.muted).textSelection(.enabled)
        }
        .onChange(of: automatic) {
            if !automatic { download = false }
            updater.configure()
        }
        .onChange(of: download) { updater.configure() }
    }
}

private struct ProtectedTerms: View {
    @ObservedObject var store: ConfigStore
    @State private var rawText = ""

    var body: some View {
        SettingsCard {
            HStack {
                Text("受保护的词汇").font(.system(size: 15, weight: .semibold))
                Spacer()
                Text("共 \(store.config.protectedTerms.count) 个").foregroundStyle(DesktopStyle.muted)
            }
            TextEditor(text: $rawText).accessibilityLabel("保护词表").font(.system(size: 14))
                .frame(minHeight: 300).padding(10)
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(DesktopStyle.line))
                .onAppear { rawText = store.config.protectedTerms.joined(separator: ", ") }
                .onChange(of: rawText) { store.config.protectedTerms = TypeFlowConfig.parseList(rawText) }
            HStack {
                Text("用逗号或换行分隔，编辑后自动保存。").foregroundStyle(DesktopStyle.muted)
                Spacer()
                Button("恢复默认词表") { rawText = TypeFlowConfig.default.protectedTerms.joined(separator: ", ") }
            }
        }
    }
}
