import SwiftUI

// Geometry and colors follow windows/UI/PreferencesStyles.xaml.
extension Color {
    init(rgb: Int) {
        self.init(.sRGB, red: Double(rgb >> 16 & 255) / 255,
                  green: Double(rgb >> 8 & 255) / 255, blue: Double(rgb & 255) / 255)
    }
}

enum DesktopStyle {
    static let ink = Color(rgb: 0x20233D)
    static let muted = Color(rgb: 0x626B84)
    static let accent = Color(rgb: 0x594BD8)
    static let line = Color(rgb: 0xDEE2EE)
    static let tint = Color(rgb: 0xEFEDFF)
    static let background = Color(rgb: 0xF8F9FD)
}

struct SettingsCard<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String = "", @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !title.isEmpty {
                Text(title).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 16).padding(.horizontal, 19)
        .background(.white, in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(DesktopStyle.line))
    }
}

struct DesktopButton: ButtonStyle {
    var primary = false
    @Environment(\.isEnabled) private var enabled
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .fontWeight(primary ? .semibold : .regular)
            .foregroundStyle(primary ? .white : DesktopStyle.ink)
            .padding(.horizontal, 15).frame(minHeight: 34)
            .background(primary ? DesktopStyle.accent : .white)
            .overlay(DesktopStyle.accent.opacity(configuration.isPressed ? 0.18 : hovered ? 0.08 : 0))
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(primary ? DesktopStyle.accent : DesktopStyle.line))
            .opacity(enabled ? 1 : 0.5)
            .onHover { hovered = $0 }
    }
}

struct DesktopField: TextFieldStyle {
    @FocusState private var focused: Bool

    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration.textFieldStyle(.plain).focused($focused)
            .padding(.horizontal, 10).frame(minHeight: 36)
            .background(Color(rgb: 0xFAFBFE), in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(focused ? DesktopStyle.accent : DesktopStyle.line))
    }
}

struct DesktopSwitch: ToggleStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 10) {
                Capsule().fill(configuration.isOn ? DesktopStyle.accent : Color(rgb: 0xA2ABC0))
                    .frame(width: 32, height: 18)
                    .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                        Circle().fill(.white).frame(width: 12, height: 12).padding(3)
                    }
                configuration.label
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain).opacity(enabled ? 1 : 0.55)
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch) }
    }
}

enum SettingsPage: String, CaseIterable {
    case host = "主机与模型", behavior = "热键与行为", learning = "词库与学习"
    case terms = "保护词表", playground = "实时测试台", latency = "延迟诊断"

    var icon: String {
        switch self {
        case .host: return "server.rack"
        case .behavior: return "keyboard"
        case .learning: return "book"
        case .terms: return "shield"
        case .playground: return "play.circle"
        case .latency: return "waveform.path.ecg"
        }
    }

    var subtitle: String {
        switch self {
        case .host: return "连接中转主机，选择用于拼音转换、润色和翻译的模型。"
        case .behavior: return "设置转换快捷键、自动触发条件和候选浮窗。更改会自动保存。"
        case .learning: return "管理本地拼音引擎、跨端个人词库和 AI 个人记忆。"
        case .terms: return "转换拼音时，优先保留以下英文单词、技术缩写和自定义名称。"
        case .playground: return ""
        case .latency: return "使用当前主机和模型发送固定测试短句，对比直连与系统代理的响应速度。"
        }
    }
}

struct SettingsSidebar: View {
    @Binding var selection: SettingsPage
    @State private var hover: SettingsPage?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Canvas { context, _ in
                    var path = Path()
                    for (x, top, bottom): (CGFloat, CGFloat, CGFloat) in [(8,13,19),(13,9,24),(18,14,27),(23,9,22),(28,12,16)] {
                        path.move(to: CGPoint(x: x, y: top))
                        path.addLine(to: CGPoint(x: x, y: bottom))
                    }
                    context.stroke(path, with: .color(.white), style: StrokeStyle(lineWidth: 2.6, lineCap: .round))
                }
                .frame(width: 36, height: 36)
                .background(LinearGradient(colors: [Color(rgb: 0x9584FF), Color(rgb: 0x5140D4)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 10))
                Text("TypeFlow").font(.system(size: 21, weight: .bold))
            }.padding(.vertical, 25)

            ForEach(SettingsPage.allCases, id: \.self) { page in
                let selected = selection == page
                Button { selection = page } label: {
                    HStack(spacing: 12) {
                        Image(systemName: page.icon).font(.system(size: 16)).frame(width: 19)
                        Text(page.rawValue).font(.system(size: 14, weight: selected ? .semibold : .regular))
                    }
                    .foregroundStyle(Color(rgb: selected ? 0x4D3DCC : 0x505974))
                    .padding(.leading, 15).frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
                    .contentShape(Rectangle())
                    .background(selected ? Color(rgb: 0xE4E1FF) : hover == page ? Color(rgb: 0xEBECF7) : .clear,
                                in: RoundedRectangle(cornerRadius: 9))
                }
                .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                .onHover { hover = $0 ? page : nil }
                .padding(.horizontal, 12).padding(.vertical, 2).padding(.top, page == .playground ? 16 : 0)
            }
            Spacer(minLength: 0)
            landscape.frame(maxHeight: 169).accessibilityHidden(true)
        }
        .frame(width: 182).background(Color(rgb: 0xF0F2FB))
        .overlay(alignment: .trailing) { Rectangle().fill(DesktopStyle.line).frame(width: 1) }
    }

    private var landscape: some View {
        Canvas { context, size in
            context.translateBy(x: 0, y: size.height - 169)
            context.fill(Path(ellipseIn: CGRect(x: 97, y: 30, width: 50, height: 50)), with: .color(Color(rgb: 0xFFF9EE)))
            func hill(_ color: Int, _ y: CGFloat, _ draw: (inout Path) -> Void) {
                var path = Path()
                path.move(to: CGPoint(x: 0, y: y))
                draw(&path)
                path.addLine(to: CGPoint(x: 182, y: 169))
                path.addLine(to: CGPoint(x: 0, y: 169))
                path.closeSubpath()
                context.fill(path, with: .color(Color(rgb: color)))
            }
            hill(0xE0E3FA, 45) {
                $0.addQuadCurve(to: CGPoint(x: 81, y: 76), control: CGPoint(x: 35, y: 40))
                $0.addQuadCurve(to: CGPoint(x: 182, y: 60), control: CGPoint(x: 127, y: 112))
            }
            hill(0xD1D4FA, 108) { $0.addCurve(to: .init(x: 182, y: 71), control1: .init(x: 68, y: 118), control2: .init(x: 97, y: 40)) }
            hill(0xBBBFF4, 81) { $0.addCurve(to: .init(x: 182, y: 100), control1: .init(x: 61, y: 62), control2: .init(x: 110, y: 123)) }
            hill(0xA7A9ED, 127) { $0.addCurve(to: .init(x: 182, y: 93), control1: .init(x: 71, y: 155), control2: .init(x: 108, y: 80)) }
            var birds = Path()
            birds.move(to: .init(x: 45, y: 34))
            birds.addQuadCurve(to: .init(x: 51, y: 37), control: .init(x: 49, y: 33))
            birds.addQuadCurve(to: .init(x: 57, y: 32), control: .init(x: 52, y: 32))
            birds.move(to: .init(x: 62, y: 23))
            birds.addQuadCurve(to: .init(x: 66, y: 25), control: .init(x: 65, y: 23))
            birds.addQuadCurve(to: .init(x: 70, y: 22), control: .init(x: 67, y: 22))
            context.stroke(birds, with: .color(Color(rgb: 0x8F96E0)), lineWidth: 1.2)
        }.clipped()
    }
}
