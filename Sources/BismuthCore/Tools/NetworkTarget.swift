import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Tells whether an address points at this Mac or the home network (ruling R21).
public enum NetworkTarget {
    /// Says whether a name's addresses include a local one. Blocks; tests put their own in place of the system's.
    public typealias Resolver = @Sendable (_ host: String) -> Bool
    @TaskLocal public static var resolver: Resolver = { resolvesToLocal($0) }

    /// True when the host is `localhost`, ends in `.local`, or is a literal IP in a local range.
    public static func isLocalLiteral(_ url: URL) -> Bool {
        guard let host = url.host else { return false }
        return isLocalHost(host)
    }

    public static func isLocalHost(_ rawHost: String) -> Bool {
        var host = rawHost.lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        while host.hasSuffix(".") { host.removeLast() }
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") { return true }
        if let v4 = parseIPv4(host) { return isLocalV4(v4) }
        if let v6 = parseIPv6(host) { return isLocalV6(v6) }
        return false
    }

    /// The literal check, then (when `resolve` is set) the host's addresses, looked up off the main actor. A lookup slower
    /// than `timeout` counts as local; one that fails does not, as the load fails too.
    public static func isLocal(_ url: URL, resolve: Bool = true, timeout: DispatchTimeInterval = .seconds(2),
                               resolver: Resolver? = nil) async -> Bool {
        if isLocalLiteral(url) { return true }
        guard resolve, let host = url.host, parseIPv4(host) == nil, parseIPv6(host) == nil else { return false }
        let lookUp = resolver ?? Self.resolver
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let once = Once(continuation)
            DispatchQueue.global().async { once.resume(lookUp(host)) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { once.resume(true) }
        }
    }

    /// The host and port `url` goes to, written one way, for comparing two addresses; nil without a host.
    public static func origin(of url: URL) -> String? {
        guard var host = url.host?.lowercased() else { return nil }
        while host.hasSuffix(".") { host.removeLast() }
        if let v4 = parseIPv4(host) { host = String(v4) }
        return "\(host) \(url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80))"
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Bool, Never>?
        init(_ c: CheckedContinuation<Bool, Never>) { continuation = c }
        func resume(_ value: Bool) {
            lock.lock()
            let c = continuation
            continuation = nil
            lock.unlock()
            c?.resume(returning: value)
        }
    }

    private static func resolvesToLocal(_ host: String) -> Bool {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else { return false }
        defer { freeaddrinfo(first) }
        var node: UnsafeMutablePointer<addrinfo>? = first
        while let current = node {
            if let addr = current.pointee.ai_addr {
                if current.pointee.ai_family == AF_INET {
                    let sin = UnsafeRawPointer(addr).load(as: sockaddr_in.self)
                    if isLocalV4(UInt32(bigEndian: sin.sin_addr.s_addr)) { return true }
                } else if current.pointee.ai_family == AF_INET6 {
                    let sin6 = UnsafeRawPointer(addr).load(as: sockaddr_in6.self)
                    let bytes = withUnsafeBytes(of: sin6.sin6_addr) { Array($0) }
                    if isLocalV6(bytes) { return true }
                }
            }
            node = current.pointee.ai_next
        }
        return false
    }

    /// Host-order value. `inet_aton` also takes the short and hex forms a browser would (`127.1`, `0x7f.1`).
    private static func parseIPv4(_ host: String) -> UInt32? {
        var addr = in_addr()
        guard inet_aton(host, &addr) == 1 else { return nil }
        return UInt32(bigEndian: addr.s_addr)
    }

    private static func parseIPv6(_ host: String) -> [UInt8]? {
        var addr = in6_addr()
        guard host.contains(":"), inet_pton(AF_INET6, host, &addr) == 1 else { return nil }
        return withUnsafeBytes(of: addr) { Array($0) }
    }

    private static func isLocalV4(_ ip: UInt32) -> Bool {
        let a = ip >> 24, b = (ip >> 16) & 0xff
        return a == 127 || a == 10 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168)
            || (a == 169 && b == 254) || a == 0 || (a == 100 && (64...127).contains(b))  // 100.64/10: Tailscale
    }

    private static func isLocalV6(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }
        if bytes.dropLast().allSatisfy({ $0 == 0 }), bytes[15] <= 1 { return true }       // :: and ::1
        if (bytes[0] & 0xfe) == 0xfc { return true }                                      // fc00::/7
        if bytes[0] == 0xfe, (bytes[1] & 0xc0) == 0x80 { return true }                    // fe80::/10
        if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xff, bytes[11] == 0xff {  // ::ffff:a.b.c.d
            let ip = UInt32(bytes[12]) << 24 | UInt32(bytes[13]) << 16 | UInt32(bytes[14]) << 8 | UInt32(bytes[15])
            return isLocalV4(ip)
        }
        return false
    }
}
