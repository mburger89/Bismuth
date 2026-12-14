import Darwin
import Foundation

/// Tailscale's address ranges: 100.64.0.0/10 (IPv4) and fd7a:115c:a1e0::/48 (IPv6).
public enum TailscaleAddresses {
    public static func isTailscale(_ address: String) -> Bool {
        var v4 = in_addr()
        if inet_pton(AF_INET, address, &v4) == 1 {
            let host = UInt32(bigEndian: v4.s_addr)
            return host & 0xFFC0_0000 == 0x6440_0000
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, address, &v6) == 1 {
            return withUnsafeBytes(of: &v6) { Array($0.prefix(6)) == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0] }
        }
        return false
    }

    /// One interface address as `getifaddrs` reports it.
    public struct InterfaceAddress: Sendable, Equatable {
        public var name: String
        public var address: String
        public var isPointToPoint: Bool

        public init(name: String, address: String, isPointToPoint: Bool) {
            self.name = name
            self.address = address
            self.isPointToPoint = isPointToPoint
        }
    }

    /// The addresses (IPv4 first) that are Tailscale's: in its range and on a point-to-point `utun*` interface. The range
    /// alone is not enough, since 100.64.0.0/10 is also carrier-grade NAT space that some ordinary networks hand out.
    public static func tailscale(in interfaces: [InterfaceAddress]) -> [String] {
        let matching = interfaces.filter { $0.isPointToPoint && $0.name.hasPrefix("utun") && isTailscale($0.address) }
        return matching.filter { !$0.address.contains(":") }.map(\.address)
            + matching.filter { $0.address.contains(":") }.map(\.address)
    }

    /// Tailscale addresses currently assigned to local interfaces, IPv4 first.
    public static func current() -> [String] { tailscale(in: interfaces()) }

    static func interfaces() -> [InterfaceAddress] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var found: [InterfaceAddress] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let sa = entry.pointee.ifa_addr else { continue }
            let family = Int32(sa.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let length = socklen_t(sa.pointee.sa_len)
            guard getnameinfo(sa, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let text = String(cString: host)
            let pointToPoint = entry.pointee.ifa_flags & UInt32(IFF_POINTOPOINT) != 0
            found.append(InterfaceAddress(name: String(cString: entry.pointee.ifa_name), address: text,
                                          isPointToPoint: pointToPoint))
        }
        return found
    }
}
