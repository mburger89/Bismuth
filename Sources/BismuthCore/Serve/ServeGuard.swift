import Foundation

/// Browser-safety checks for every request, always on. A web page must not be able to reach the server
/// (DNS rebinding, cross-origin fetches), so Host and Origin are pinned to this machine and port.
public enum ServeGuard {
    /// Returns the error to send, or nil when the request may proceed.
    public static func check(_ r: HTTPRequest, port: UInt16, requiredKey: String?) -> ServeError? {
        checkHead(r, port: port, requiredKey: requiredKey)
    }

    /// The same rules, which read only the method and headers. Pass it as `HTTPServer`'s `headCheck` so a bad request
    /// is refused before its body is read.
    public static func checkHead(_ r: HTTPRequest, port: UInt16, requiredKey: String?) -> ServeError? {
        let hosts: Set<String> = ["127.0.0.1:\(port)", "localhost:\(port)"]
        guard let host = r.header("host")?.lowercased(), hosts.contains(host) else {
            return .forbidden("Bismuth only answers requests addressed to 127.0.0.1 or localhost on port \(port).",
                              code: "host_not_allowed")
        }
        if let origin = r.header("origin") {
            let origins: Set<String> = ["http://127.0.0.1:\(port)", "http://localhost:\(port)"]
            if !origins.contains(origin.lowercased()) {
                return .forbidden("Bismuth does not answer requests from web pages on other origins.",
                                  code: "origin_not_allowed")
            }
        }
        let method = r.method.uppercased()
        if method == "OPTIONS" {
            return .forbidden("Bismuth does not take cross-origin preflight requests.", code: "preflight_not_allowed")
        }
        if method == "POST" {
            let type = (r.header("content-type") ?? "")
                .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first
                .map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
            if type != "application/json" { return .unsupportedMedia() }
        }
        if let key = requiredKey {
            guard let auth = r.header("authorization"), let token = bearerToken(auth),
                  constantTimeEqual(token, key) else { return .unauthorized() }
        }
        return nil
    }

    private static func bearerToken(_ header: String) -> String? {
        let parts = header.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
        return parts[1].trimmingCharacters(in: .whitespaces)
    }

    private static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        var diff = x.count ^ y.count
        for i in 0..<max(x.count, y.count) {
            diff |= Int(i < x.count ? x[i] : 0) ^ Int(i < y.count ? y[i] : 0)
        }
        return diff == 0
    }
}
