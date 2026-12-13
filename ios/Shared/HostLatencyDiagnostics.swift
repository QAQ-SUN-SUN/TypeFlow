import Foundation

public enum HostLatencyDiagnostics {
    public static func allowsDefaultRoute(url: URL, token: String) -> Bool {
        url.scheme?.lowercased() == "https" || token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @MainActor
    public static func run(config: TypeFlowConfig, report: (String) -> Void) async {
        guard let base = HostEndpoint.base(config.hostURL) else {
            report("请先填写有效的主机地址。")
            return
        }

        var measurements: [Int] = []
        for direct in [true, false] {
            if Task.isCancelled { return }
            let route = direct ? "直连" : "系统默认"
            if !direct && !allowsDefaultRoute(url: base, token: config.accessToken) {
                report("系统默认路径已跳过：明文 HTTP 携带令牌。")
                continue
            }
            report("正在检查\(route)路径…")
            let settings = URLSessionConfiguration.ephemeral
            settings.timeoutIntervalForRequest = 20
            settings.timeoutIntervalForResource = 35
            if direct {
                settings.connectionProxyDictionary = [
                    "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
                    "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0
                ]
            }
            let session = URLSession(configuration: settings, delegate: HostRedirectPolicy(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }

            do {
                func probe(_ path: String, authorized: Bool) async throws -> (Data, Int) {
                    var req = URLRequest(url: base.appendingPathComponent(path))
                    req.setValue("ios-diagnostics", forHTTPHeaderField: "X-TypeFlow-Client")
                    let token = config.accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
                    if authorized && !token.isEmpty {
                        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                    }
                    let start = ProcessInfo.processInfo.systemUptime
                    let (data, response) = try await session.data(for: req)
                    guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                        throw HostClientError.httpError(code: (response as? HTTPURLResponse)?.statusCode ?? 0, message: "")
                    }
                    return (data, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
                }

                let (_, health) = try await probe("health", authorized: false)
                report("\(route) · 健康检查 \(health) ms")

                let (data, elapsed) = try await probe("v1/profiles", authorized: true)
                let profiles = try JSONDecoder().decode(HostProfilesResponse.self, from: data).profiles
                report("\(route) · 模型列表 \(elapsed) ms，共 \(profiles.count) 项")

                var sample = config
                sample.enableMultiCandidates = false
                sample.protectedTerms = []
                let result = try await HostClient.shared.streamTransform(
                    input: "jin tian tian qi hen hao",
                    action: .convert,
                    config: sample,
                    client: "ios-diagnostics",
                    appCategory: "other",
                    trigger: ProcessInfo.processInfo.systemUptime,
                    transport: session
                ) { _ in }
                report("\(route) · 首字 \(result.ttftMs) ms，总计 \(result.totalMs) ms")
                measurements.append(result.ttftMs)

                if health > 250 {
                    report("主机往返偏慢，优先检查网络路径。")
                } else if result.ttftMs > health + 1000 {
                    report("主机响应较快，首字等待主要在转换阶段，可换模型复测。")
                } else {
                    report("本次健康检查和首字等待均未见明显异常。")
                }
            } catch {
                if Task.isCancelled { return }
                report("\(route)失败：\(error.localizedDescription)")
            }
        }

        if measurements.count == 2 {
            let diff = abs(measurements[1] - measurements[0])
            let cmp = measurements[1] >= measurements[0] ? "多" : "少"
            report("系统默认路径的首字耗时比直连\(cmp) \(diff) ms（单次采样）。")
        }
    }
}
