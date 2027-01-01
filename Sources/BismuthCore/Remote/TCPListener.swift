import Darwin
import Dispatch
import Foundation

/// Accepts TCP connections only on Tailscale addresses (one listening socket per address) and hands each accepted
/// stream to a `Connection`. Never binds a wildcard or a non-Tailscale address.
public final class TCPListener: @unchecked Sendable {
    public enum StartError: Error, Equatable {
        case notTailscale(String)
        case system(String, Int32)
    }

    private let addresses: [String]
    private let port: UInt16
    private let maxBuffered: Int
    private let maxLine: Int
    private let greetingBytes: Int
    private let greetingTimeout: TimeInterval
    private let maxUngreeted: Int
    private let allowLoopbackForTests: Bool
    private let queue = DispatchQueue(label: "bismuth.tcp-listener")
    private let group = DispatchGroup()

    // Touched on `queue` only.
    private var sources: [DispatchSourceRead] = []
    private var bound: [String] = []
    private var boundPortValue: UInt16 = 0
    private var connections: [Int: Connection] = [:]
    /// The address bytes of each connection's peer.
    private var peers: [Int: Data] = [:]
    private var nextID = 1
    private var onConnect: (@Sendable (Connection) -> Void)?
    private var acceptPaused = false

    /// Until a connection is `greeted()` it may send `greetingBytes`, stays `greetingTimeout` seconds, and is one of at
    /// most `maxUngreeted`.
    public init(addresses: [String], port: UInt16, maxBuffered: Int = 8 << 20, maxLine: Int = 64 << 20,
                greetingBytes: Int = 64 << 10, greetingTimeout: TimeInterval = 10, maxUngreeted: Int = 8,
                allowLoopbackForTests: Bool = false) {
        self.addresses = addresses
        self.port = port
        self.maxBuffered = maxBuffered
        self.maxLine = maxLine
        self.greetingBytes = greetingBytes
        self.greetingTimeout = greetingTimeout
        self.maxUngreeted = maxUngreeted
        self.allowLoopbackForTests = allowLoopbackForTests
    }

    public var boundAddresses: [String] { queue.sync { bound } }

    /// The port actually bound (differs from `port` when that is 0); 0 before `start`.
    public var boundPort: UInt16 { queue.sync { boundPortValue } }

    private func permitted(_ address: String) -> Bool {
        if TailscaleAddresses.isTailscale(address) { return true }
        return allowLoopbackForTests && (address == "127.0.0.1" || address == "::1")
    }

    /// Must not be called on the listener's own queue.
    public func start(onConnect: @escaping @Sendable (Connection) -> Void) throws {
        dispatchPrecondition(condition: .notOnQueue(queue))
        try queue.sync {
            guard sources.isEmpty else { return }
            for address in addresses where !permitted(address) { throw StartError.notTailscale(address) }

            var fds: [(Int32, String)] = []
            var chosenPort = port
            do {
                for address in addresses {
                    let fd = try Self.listenSocket(address: address, port: chosenPort)
                    fds.append((fd, address))
                    if chosenPort == 0 { chosenPort = Self.localPort(fd) }
                }
            } catch {
                for (fd, _) in fds { Darwin.close(fd) }
                throw error
            }

            self.onConnect = onConnect
            boundPortValue = chosenPort
            bound = fds.map(\.1)
            for (fd, _) in fds {
                group.enter()
                let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
                source.setEventHandler { [weak self] in self?.acceptPending(fd) }
                source.setCancelHandler { [group] in
                    Darwin.close(fd)
                    group.leave()
                }
                sources.append(source)
                source.resume()
            }
        }
    }

    /// Closes the listeners and every connection, waiting until their descriptors are closed. Must not be called on
    /// the listener's own queue.
    public func stop() {
        dispatchPrecondition(condition: .notOnQueue(queue))
        let doomed: [Connection] = queue.sync {
            guard !sources.isEmpty else { return [] }
            for source in sources {
                if acceptPaused { source.resume() }
                source.cancel()
            }
            acceptPaused = false
            sources = []
            bound = []
            onConnect = nil
            return Array(connections.values)
        }
        for connection in doomed { connection.close() }
        group.wait()
    }

    private static func listenSocket(address: String, port: UInt16) throws -> Int32 {
        var v4 = sockaddr_in()
        var v6 = sockaddr_in6()
        let isV4 = inet_pton(AF_INET, address, &v4.sin_addr) == 1
        guard isV4 || inet_pton(AF_INET6, address, &v6.sin6_addr) == 1 else { throw StartError.notTailscale(address) }

        let fd = socket(isV4 ? AF_INET : AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { throw StartError.system("socket", errno) }
        func fail(_ what: String) -> StartError {
            let error = errno
            Darwin.close(fd)
            return .system(what, error)
        }
        guard SocketAddress.configure(fd) else { throw fail("configure") }
        var on: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw fail("reuseaddr")
        }
        if !isV4 {
            guard setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &on, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                throw fail("v6only")
            }
        }
        let bound: Int32
        if isV4 {
            v4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            v4.sin_family = sa_family_t(AF_INET)
            v4.sin_port = port.bigEndian
            bound = withUnsafePointer(to: &v4) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        } else {
            v6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            v6.sin6_family = sa_family_t(AF_INET6)
            v6.sin6_port = port.bigEndian
            bound = withUnsafePointer(to: &v6) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
            }
        }
        guard bound == 0 else { throw fail("bind") }
        guard listen(fd, 16) == 0 else { throw fail("listen") }
        return fd
    }

    private static func localPort(_ fd: Int32) -> UInt16 {
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let result = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard result == 0 else { return 0 }
        return withUnsafePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin_port) }
        }
    }

    /// Out of descriptors: the pending connection stays queued and the sources would spin, so back off briefly.
    private func pauseAccepting() {
        guard !acceptPaused else { return }
        acceptPaused = true
        for source in sources { source.suspend() }
        queue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
            guard let self, self.acceptPaused else { return }
            self.acceptPaused = false
            for source in self.sources { source.resume() }
        }
    }

    /// A phone that vanished (network switch, out of range) must not stay connected: probe after 15 s idle, every 5 s,
    /// and drop after 3 misses, so a dead connection goes within about 30 s.
    static func enableKeepAlive(_ fd: Int32) {
        let size = socklen_t(MemoryLayout<Int32>.size)
        var on: Int32 = 1
        var idle: Int32 = 15
        var interval: Int32 = 5
        var count: Int32 = 3
        setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &on, size)
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPALIVE, &idle, size)
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &interval, size)
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &count, size)
    }

    private static func peerAddress(_ storage: sockaddr_storage) -> Data {
        var storage = storage
        let isV4 = Int32(storage.ss_family) == AF_INET
        let offset = isV4 ? MemoryLayout<sockaddr_in>.offset(of: \.sin_addr) : MemoryLayout<sockaddr_in6>.offset(of: \.sin6_addr)
        return withUnsafeBytes(of: &storage) { Data($0.dropFirst(offset ?? 0).prefix(isV4 ? 4 : 16)) }
    }

    /// When every ungreeted place is taken, the newcomer still gets one: the address holding most of them loses its
    /// oldest. So silent strangers can't keep a paired phone out, and one that floods pushes out its own.
    private func makeRoom(for newcomer: Data) {
        let waiting = connections.filter { $0.value.awaitsGreeting }.map(\.key).sorted()
        guard waiting.count >= maxUngreeted else { return }
        var held = [newcomer: 1]
        for id in waiting { held[peers[id] ?? Data(), default: 0] += 1 }
        let most = held.values.max()
        if let oldest = waiting.first(where: { held[peers[$0] ?? Data()] == most }) { connections[oldest]?.drop() }
    }

    private func acceptPending(_ listener: Int32) {
        while true {
            var storage = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let fd = withUnsafeMutablePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(listener, $0, &length) }
            }
            if fd < 0 {
                if errno == EMFILE || errno == ENFILE { pauseAccepting() }
                return // EAGAIN, or the listener went away
            }
            guard SocketAddress.configure(fd) else {
                Darwin.close(fd)
                continue
            }
            var nodelay: Int32 = 1
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &nodelay, socklen_t(MemoryLayout<Int32>.size))
            Self.enableKeepAlive(fd)
            let peer = Self.peerAddress(storage)
            makeRoom(for: peer)
            let id = nextID
            nextID += 1
            let connection = Connection(fd: fd, id: id, queue: queue, maxBuffered: maxBuffered, group: group,
                                        maxLine: maxLine)
            connection.awaitGreeting(bytes: greetingBytes, timeout: greetingTimeout)
            connection.onFinish = { [weak self] in
                self?.connections[id] = nil
                self?.peers[id] = nil
            }
            connections[id] = connection
            peers[id] = peer
            onConnect?(connection)
            connection.start()
        }
    }
}
