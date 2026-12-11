import Foundation
import SwiftUI

private final class DiagnosticRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum HostLatencyDiagnostics {
    static func allowsDefaultRoute(url: URL, token: String) -> Bool {
        url.scheme?.lowercased() == "https" || token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @MainActor static func run(config: TypeFlowConfig, report: (String) -> Void) async {
        guard let base = URL(string: config.hostServerURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(base.scheme?.lowercased() ?? ""), base.host != nil
        else { report("请先填写有效的主机地址。"); return }

        var measurements: [Int] = []
        for direct in [true, false] {
            if Task.isCancelled { return }
            let route = direct ? "直连" : "系统默认"
            if !direct && !allowsDefaultRoute(url: base, token: config.hostAccessToken) {
                report("系统默认路径已跳过：明文 HTTP 携带令牌。")
                continue
            }
            report("正在检查" + route + "路径…")
            let settings = URLSessionConfiguration.ephemeral
            settings.timeoutIntervalForRequest = 20
            settings.timeoutIntervalForResource = 35
            if direct {
                settings.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
                    "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0]
            }
            let session = URLSession(configuration: settings, delegate: DiagnosticRedirectPolicy(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            do {
                func probe(_ path: String, authorized: Bool) async throws -> (Data, Int) {
                    var request = URLRequest(url: base.appendingPathComponent(path))
                    if authorized && !config.hostAccessToken.isEmpty {
                        request.setValue("Bearer " + config.hostAccessToken, forHTTPHeaderField: "Authorization")
                    }
                    let start = ProcessInfo.processInfo.systemUptime
                    let (data, response) = try await session.data(for: request)
                    guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                        throw HostSyncError.httpError((response as? HTTPURLResponse)?.statusCode ?? 0, "")
                    }
                    return (data, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
                }
                let (_, health) = try await probe("health", authorized: false)
                report("\(route) · 健康检查 \(health) ms")
                let (data, elapsed) = try await probe("v1/profiles", authorized: true)
                let profiles = try JSONDecoder().decode(HostProfileList.self, from: data).profiles
                report("\(route) · 模型列表 \(elapsed) ms，共 \(profiles.count) 项")
                var sample = config
                sample.enableMultiCandidates = false
                sample.protectedTerms = []
                let result = try await LLMClient.shared.streamViaHostServer(input: "jin tian tian qi hen hao",
                    action: .convert, config: sample, appCategory: "other", trigger: ProcessInfo.processInfo.systemUptime,
                    client: "macos-diagnostics", transport: session) { _ in }
                report("\(route) · 首字 \(result.ttftMs) ms，总计 \(result.totalMs) ms")
                measurements.append(result.ttftMs)
                if health > 250 { report("主机往返偏慢，优先检查网络路径。") }
                else if result.ttftMs > health + 1000 { report("主机响应较快，首字等待主要在转换阶段，可换模型复测。") }
                else { report("本次健康检查和首字等待均未见明显异常。") }
            } catch {
                if Task.isCancelled { return }
                report("\(route)失败：\(error.localizedDescription)")
            }
        }
        if measurements.count == 2 {
            report("系统默认路径的首字耗时比直连" + (measurements[1] >= measurements[0] ? "多" : "少") +
                   " \(abs(measurements[1] - measurements[0])) ms（单次采样）。")
        }
    }
}

struct HostLatencyDiagnosticsView: View {
    @ObservedObject var store: ConfigStore
    @State private var lines: [String] = []
    @State private var task: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("使用固定拼音短句比较直连与系统默认路径。每条可用路径会发起一次模型转换。")
            Button(task == nil ? "运行延迟诊断" : "诊断中…") {
                lines = []
                task = Task { @MainActor in
                    await HostLatencyDiagnostics.run(config: store.config) { lines.append($0) }
                    task = nil
                }
            }.disabled(task != nil)
            ScrollView {
                Text(lines.joined(separator: "\n")).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
        }.padding().onDisappear { task?.cancel() }
    }
}
