import SwiftUI

struct BehaviorSettings: View {
    @ObservedObject var store: ConfigStore
    @AppStorage("typeflow.aiPreview") private var preview = false
    @State private var applications = ""

    var body: some View {
        SettingsCard("触发快捷键") {
            HStack {
                Text("主转换热键")
                Spacer()
                Picker("主转换热键", selection: $store.config.convertHotkey) {
                    ForEach(HotkeyOption.allCases) { Text($0.displayName).tag($0) }
                }.labelsHidden().frame(width: 190)
            }
            Toggle("双击右侧 Shift 转换拼音", isOn: $store.config.enableDoubleTapRightShift)
            Toggle("单按 Caps Lock 转换拼音", isOn: $store.config.enableCapsLockTrigger)
            Toggle("双击 Caps Lock 智能润色", isOn: $store.config.enableCapsLockDoubleTap)
            Text("仅响应系统交给输入法的 Caps Lock 事件，系统大小写和切换输入源的行为仍然生效。")
                .font(.caption).foregroundStyle(DesktopStyle.muted)
        }
        SettingsCard("自动触发") {
            Toggle("停打 600 ms 后向主机预计算长拼音", isOn: $preview)
            Toggle("输入停顿自动触发拼音转换", isOn: $store.config.enableAutoPauseTrigger)
            HStack {
                Text("停顿延迟　\(Int(store.config.autoPauseDelayMs)) ms").frame(width: 170, alignment: .leading)
                Slider(value: $store.config.autoPauseDelayMs, in: 250...1500, step: 50).accessibilityLabel("停顿延迟")
            }.disabled(!store.config.enableAutoPauseTrigger)
            Toggle("标点或回车触发拼音转换", isOn: $store.config.enableAutoBoundaryTrigger)
            Text("开启后，直通输入中识别出的拼音会自动发送到当前模型。本地组词时回车仍上屏原始字母。")
                .font(.caption).foregroundStyle(DesktopStyle.muted)
        }
        SettingsCard("开发工具与终端") {
            Toggle("禁用自动触发和预计算", isOn: $store.config.disableAutoForDevApps)
            Toggle("默认英文直通", isOn: $store.config.enableAutoAsciiForDevApps)
            Text("应用 Bundle ID，用逗号分隔，以点结尾可匹配前缀").font(.caption).foregroundStyle(DesktopStyle.muted)
            TextField("应用 Bundle ID", text: $applications, axis: .vertical).lineLimit(2...6)
                .onAppear { applications = store.config.asciiAppBundleIDs.joined(separator: ", ") }
                .onChange(of: applications) { store.config.asciiAppBundleIDs = TypeFlowConfig.parseList(applications) }
        }
        SettingsCard("输出与标点") {
            Toggle("禁止句尾自动加句号", isOn: $store.config.suppressTrailingPeriod)
            Toggle("AI 转换时在中英文与数字之间添加空格", isOn: $store.config.addCJKSpacing)
            Toggle("英文选词后自动加空格", isOn: $store.config.englishAutoSpace)
            Toggle("英文句首自动大写", isOn: $store.config.englishAutoCapitalize)
            Toggle("成对中文标点自动闭合（光标居中）", isOn: $store.config.enableAutoPairPunctuation)
            Toggle("存在歧义时显示多个候选", isOn: $store.config.enableMultiCandidates)
            HStack {
                Text("候选浮窗自动隐藏　\(store.config.candidateAutoHideSeconds, specifier: "%.1f") 秒")
                Slider(value: $store.config.candidateAutoHideSeconds, in: 1.5...10, step: 0.5).accessibilityLabel("候选浮窗自动隐藏")
            }
        }
        SettingsCard("快捷键速查") {
            LabeledContent("上屏原始字母", value: "Return")
            LabeledContent("确认本地候选", value: "空格")
            LabeledContent("智能润色", value: "Option + Shift + Return")
            LabeledContent("中英互译", value: "Control + Option + Return")
            LabeledContent("切换 AI 候选", value: "1 – 4   /   ↑ ↓")
            LabeledContent("还原或取消", value: "Esc")
        }
    }
}
