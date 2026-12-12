import Foundation

enum HostEndpoint {
    static func base(_ raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains("\\"), !text.hasPrefix("/") else { return nil }
        if !text.contains("://") {
            guard !text.contains(":/") else { return nil }
            text = "https://" + text
        }
        guard let parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(),
              ["https", "http"].contains(scheme), let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.fragment == nil, parts.query == nil,
              (1...65535).contains(parts.port ?? 443) else { return nil }
        return URL(string: text.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
    }
}

// Never forward host requests or their bodies across redirects.
final class HostRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
