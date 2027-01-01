import Darwin
import Foundation
import Testing
@testable import BismuthCore

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func withValue<R>(_ body: (inout T) -> R) -> R { lock.withLock { body(&value) } }
    var current: T { lock.withLock { value } }
}

private func eventually(timeout: Double = 5, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return condition()
}

private func dial(port: UInt16) -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    inet_pton(AF_INET, "127.0.0.1", &address.sin_addr)
    let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    precondition(result == 0, "connect failed: \(errno)")
    return fd
}

private func dial6(port: UInt16) -> Int32 {
    let fd = socket(AF_INET6, SOCK_STREAM, 0)
    var address = sockaddr_in6()
    address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
    address.sin6_family = sa_family_t(AF_INET6)
    address.sin6_port = port.bigEndian
    inet_pton(AF_INET6, "::1", &address.sin6_addr)
    let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
    }
    precondition(result == 0, "connect failed: \(errno)")
    return fd
}

/// Whether the other side closed (or reset) this connection.
private func isClosed(_ fd: Int32) -> Bool {
    var byte: UInt8 = 0
    let count = recv(fd, &byte, 1, MSG_DONTWAIT | MSG_PEEK)
    return count == 0 || count < 0 && errno != EAGAIN
}

/// A listener on loopback that keeps what it was told; a line "hi" greets.
private final class Recording: Sendable {
    let listener: TCPListener
    let accepted = Box(0)
    let lengths = Box<[Int]>([])

    init(_ listener: TCPListener) throws {
        self.listener = listener
        try listener.start { [accepted, lengths] connection in
            connection.onLine = { [weak connection] line in
                if line == Data("hi".utf8) { connection?.greeted() }
                lengths.withValue { $0.append(line.count) }
            }
            accepted.withValue { $0 += 1 }
        }
    }

    /// Dials and waits until the listener has taken the connection, so the order of accepting is the order of dialling.
    func dialled(_ dial: (UInt16) -> Int32) async -> Int32 {
        let before = accepted.current
        let fd = dial(listener.boundPort)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = await eventually { accepted.current > before }
        return fd
    }
}

private func write(_ fd: Int32, _ text: String) {
    let bytes = Array(text.utf8)
    _ = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
}

@Suite struct TCPListenerTests {
    @Test func classifiesTailscaleAddresses() {
        for address in ["100.64.0.1", "100.127.255.254", "fd7a:115c:a1e0::1"] {
            #expect(TailscaleAddresses.isTailscale(address), "\(address)")
        }
        for address in ["100.63.255.255", "100.128.0.0", "192.168.1.5", "127.0.0.1", "::1", "0.0.0.0",
                        "fd7a:115c:a1e1::1", "not an address"] {
            #expect(!TailscaleAddresses.isTailscale(address), "\(address)")
        }
    }

    @Test func refusesNonTailscaleBind() {
        let listener = TCPListener(addresses: ["192.168.1.5"], port: 0)
        #expect(throws: TCPListener.StartError.notTailscale("192.168.1.5")) { try listener.start { _ in } }
    }

    @Test func refusesWildcard() {
        for address in ["0.0.0.0", "::"] {
            let listener = TCPListener(addresses: [address], port: 0, allowLoopbackForTests: true)
            #expect(throws: TCPListener.StartError.notTailscale(address)) { try listener.start { _ in } }
        }
    }

    @Test func loopbackForTestsAcceptsAndFramesLines() async throws {
        let listener = TCPListener(addresses: ["127.0.0.1"], port: 0, allowLoopbackForTests: true)
        let lines = Box<[String]>([])
        try listener.start { connection in
            connection.onLine = { line in lines.withValue { $0.append(String(decoding: line, as: UTF8.self)) } }
        }
        defer { listener.stop() }
        #expect(listener.boundAddresses == ["127.0.0.1"])
        #expect(listener.boundPort != 0)
        let fd = dial(port: listener.boundPort)
        defer { close(fd) }
        write(fd, "hel")
        try await Task.sleep(nanoseconds: 30_000_000)
        write(fd, "lo\nwor")
        try await Task.sleep(nanoseconds: 30_000_000)
        write(fd, "ld\n")
        #expect(await eventually { lines.current.count == 2 })
        #expect(lines.current == ["hello", "world"])
    }

    private func local(timeout: TimeInterval = 10, addresses: [String] = ["127.0.0.1"]) throws -> Recording {
        try Recording(TCPListener(addresses: addresses, port: 0, greetingTimeout: timeout, allowLoopbackForTests: true))
    }

    @Test func tooManyBytesBeforeAGreetingCloses() async throws {
        let server = try local()
        defer { server.listener.stop() }
        let fd = await server.dialled(dial)
        defer { close(fd) }
        write(fd, String(repeating: "a", count: 65 << 10) + "\n")
        #expect(await eventually { isClosed(fd) })
        #expect(server.lengths.current.isEmpty)
    }

    @Test func aGreetedConnectionSendsALongLine() async throws {
        let server = try local()
        defer { server.listener.stop() }
        let fd = await server.dialled(dial)
        defer { close(fd) }
        write(fd, "hi\n")
        #expect(await eventually { server.lengths.current == [2] })
        let long = Data(repeating: 0x61, count: 200_000) + Data([0x0A])
        var sent = 0
        long.withUnsafeBytes { raw in
            while sent < raw.count, let base = raw.baseAddress {
                let n = Darwin.write(fd, base + sent, raw.count - sent)
                if n <= 0 { break }
                sent += n
            }
        }
        #expect(await eventually { server.lengths.current == [2, 200_000] })
        #expect(!isClosed(fd))
    }

    @Test func noGreetingInTimeCloses() async throws {
        let server = try local(timeout: 0.3)
        defer { server.listener.stop() }
        let silent = await server.dialled(dial)
        let greeted = await server.dialled(dial)
        defer { close(silent); close(greeted) }
        write(greeted, "hi\n")
        #expect(await eventually { isClosed(silent) })
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(!isClosed(greeted))
    }

    @Test func aNinthUngreetedConnectionPushesOutTheOldest() async throws {
        let server = try local()
        defer { server.listener.stop() }
        var fds: [Int32] = []
        defer { for fd in fds { close(fd) } }
        for _ in 0 ..< 8 {
            fds.append(await server.dialled(dial))
            write(fds[fds.count - 1], "hi\n")
        }
        #expect(await eventually { server.lengths.current.count == 8 })
        for _ in 0 ..< 9 { fds.append(await server.dialled(dial)) }
        #expect(await eventually { isClosed(fds[8]) })
        // The greeted ones don't count, and the other eight ungreeted stay.
        for (index, fd) in fds.enumerated() where index != 8 { #expect(!isClosed(fd), "\(index)") }
    }

    @Test func aFloodFromOneAddressLeavesAnotherItsPlace() async throws {
        let server = try local(addresses: ["127.0.0.1", "::1"])
        defer { server.listener.stop() }
        let phone = await server.dialled(dial6)
        var strangers: [Int32] = []
        defer { close(phone); for fd in strangers { close(fd) } }
        for _ in 0 ..< 20 { strangers.append(await server.dialled(dial)) }
        #expect(await eventually { strangers.prefix(13).allSatisfy(isClosed) })
        #expect(!isClosed(phone))
    }

    @Test func stopClosesConnections() async throws {
        let listener = TCPListener(addresses: ["127.0.0.1"], port: 0, allowLoopbackForTests: true)
        let closed = Box(false)
        try listener.start { connection in connection.onClose = { closed.withValue { $0 = true } } }
        let fd = dial(port: listener.boundPort)
        defer { close(fd) }
        write(fd, "x\n")
        try await Task.sleep(nanoseconds: 50_000_000)
        listener.stop()
        #expect(await eventually { closed.current })
        var byte: UInt8 = 0
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        #expect(read(fd, &byte, 1) == 0)
    }

    @Test func acceptedSocketsHaveKeepAlive() async throws {
        let listener = TCPListener(addresses: ["127.0.0.1"], port: 0, allowLoopbackForTests: true)
        let accepted = Box<Connection?>(nil)
        try listener.start { connection in accepted.withValue { $0 = connection } }
        defer { listener.stop() }
        let fd = dial(port: listener.boundPort)
        defer { close(fd) }
        #expect(await eventually { accepted.current != nil })
        let server = try #require(accepted.current?.fd)
        func option(_ level: Int32, _ name: Int32) -> Int32 {
            var value: Int32 = -1
            var length = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(server, level, name, &value, &length)
            return value
        }
        #expect(option(SOL_SOCKET, SO_KEEPALIVE) != 0)
        #expect(option(IPPROTO_TCP, TCP_KEEPALIVE) == 15)
        #expect(option(IPPROTO_TCP, TCP_KEEPINTVL) == 5)
        #expect(option(IPPROTO_TCP, TCP_KEEPCNT) == 3)
    }

    @Test func tailscaleNeedsAPointToPointUtunInterface() {
        typealias Entry = TailscaleAddresses.InterfaceAddress
        let found = TailscaleAddresses.tailscale(in: [
            Entry(name: "en0", address: "100.64.1.2", isPointToPoint: false),     // carrier-grade NAT on Wi-Fi
            Entry(name: "utun3", address: "100.90.0.5", isPointToPoint: true),
            Entry(name: "utun4", address: "100.90.0.6", isPointToPoint: false),   // utun, not point to point
            Entry(name: "ppp0", address: "100.90.0.7", isPointToPoint: true),     // point to point, not utun
            Entry(name: "utun3", address: "fd7a:115c:a1e0::5", isPointToPoint: true),
            Entry(name: "utun3", address: "10.0.0.2", isPointToPoint: true),      // utun but outside the range
        ])
        #expect(found == ["100.90.0.5", "fd7a:115c:a1e0::5"])
    }
}
