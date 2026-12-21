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

/// Reads up to `count` lines from a client's stream, failing (by returning fewer) after `timeout` instead of hanging.
private func readLines(_ client: SocketClient, count: Int, timeout: Double = 5) async -> [String] {
    let got = Box<[String]>([])
    let task = Task {
        do {
            for try await line in client.lines {
                got.withValue { $0.append(String(decoding: line, as: UTF8.self)) }
                if got.current.count >= count { return }
            }
        } catch {}
    }
    _ = await eventually(timeout: timeout) { got.current.count >= count || task.isCancelled }
    task.cancel()
    return got.current
}

/// Waits for the stream to end; returns whether it ended cleanly (true), with an error (false), or timed out (nil).
private func streamEnd(_ client: SocketClient, timeout: Double = 5) async -> Bool? {
    let result = Box<Bool?>(nil)
    let task = Task {
        do { for try await _ in client.lines {}; result.withValue { $0 = true } } catch { result.withValue { $0 = false } }
    }
    _ = await eventually(timeout: timeout) { result.current != nil }
    task.cancel()
    return result.current
}

private func tempSocket() throws -> (dir: URL, path: URL) {
    // Short path: sun_path is 104 bytes.
    let dir = URL(fileURLWithPath: "/tmp/bsock-\(UInt32.random(in: 0...UInt32.max))")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return (dir, dir.appendingPathComponent("c.sock"))
}

private func eventually(timeout: Double = 5, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

private func rawConnect(_ path: URL) throws -> Int32 {
    var address = try SocketAddress.make(path.path)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    #expect(result == 0)
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    var small: Int32 = 4096 // keep the kernel from absorbing the backlog
    setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &small, socklen_t(MemoryLayout<Int32>.size))
    return fd
}

/// Blocking read to end of stream (5 s receive timeout). Returns the complete lines and whether EOF was reached.
private func drain(_ fd: Int32) -> (lines: [String], ended: Bool) {
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var received = Data()
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    var ended = false
    while true {
        let count = read(fd, &buffer, buffer.count)
        if count <= 0 { ended = count == 0; break }
        received.append(contentsOf: buffer[0..<count])
    }
    var parts = received.split(separator: 0x0A, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
    if parts.last == "" { parts.removeLast() } else { ended = false } // a trailing partial line is a framing failure
    return (parts, ended)
}

private func openFDCount() -> Int {
    (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1
}

@Suite(.serialized) struct SocketTests {
    @Test func serverEchoesLines() async throws {
        let (dir, path) = try tempSocket()
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = SocketServer(path: path)
        let received = Box<[String]>([])
        try server.start { connection in
            connection.onLine = { line in
                received.withValue { $0.append(String(decoding: line, as: UTF8.self)) }
                _ = connection.send(line)
            }
        }
        defer { server.stop() }
        let client = try SocketClient.connect(path: path, timeout: .seconds(2))
        defer { client.close() }
        for text in ["one", "two", "three"] { try client.send(Data(text.utf8)) }
        let echoed = await readLines(client, count: 3)
        #expect(echoed == ["one", "two", "three"])
        #expect(received.current == ["one", "two", "three"])
    }

    @Test func twoClientsAreIndependent() async throws {
        let (dir, path) = try tempSocket()
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = SocketServer(path: path)
        let ids = Box<Set<Int>>([])
        try server.start { connection in
            ids.withValue { _ = $0.insert(connection.id) }
            connection.onLine = { line in _ = connection.send(Data("echo:".utf8) + line) }
        }
        defer { server.stop() }
        let a = try SocketClient.connect(path: path, timeout: .seconds(2))
        let b = try SocketClient.connect(path: path, timeout: .seconds(2))
        defer { a.close(); b.close() }
        try a.send(Data("A".utf8))
        try b.send(Data("B".utf8))
        #expect(await readLines(a, count: 1) == ["echo:A"])
        #expect(await readLines(b, count: 1) == ["echo:B"])
        #expect(ids.current.count == 2)
    }

    @Test func socketIsOwnerOnly() throws {
        let (dir, path) = try tempSocket()
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = SocketServer(path: path)
        try server.start { _ in }
        defer { server.stop() }
        let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
        #expect((attributes[.posixPermissions] as? Int) == 0o600)
    }

    /// Opening the socket must not change the file permissions of anything else the process makes meanwhile.
    @Test func foldersMadeWhileTheSocketOpensStayUsable() async throws {
        let (dir, path) = try tempSocket()
        defer { try? FileManager.default.removeItem(at: dir) }
        let done = Box(false)
        let maker = Task.detached { () -> Int in
            var broken = 0, n = 0
            while !done.current {
                let folder = dir.appendingPathComponent("f\(n)").path
                n += 1
                var info = stat()
                guard mkdir(folder, 0o755) == 0, stat(folder, &info) == 0 else { continue }
                if info.st_mode & 0o700 != 0o700 { broken += 1 }
                rmdir(folder)
            }
            return broken
        }
        for _ in 0..<400 {
            let server = SocketServer(path: path)
            try server.start { _ in }
            server.stop()
        }
        done.withValue { $0 = true }
        #expect(await maker.value == 0)
    }

    @Test func peerCheckRejects() async throws {
        let (dir, path) = try tempSocket()
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = SocketServer(path: path, peerCheck: { _ in false })
        let connected = Box(0)
        try server.start { _ in connected.withValue { $0 += 1 } }
        defer { server.stop() }
        let client = try SocketClient.connect(path: path, timeout: .seconds(2))
        defer { client.close() }
        #expect(await streamEnd(client) == true)
        #expect(connected.current == 0)
    }

    @Test func staleSocketIsReplaced() throws {
        let (dir, path) = try tempSocket()
        defer { try? FileManager.default.removeItem(at: dir) }
        // Bind a socket then close it without unlinking: a file with no listener.
        var address = try SocketAddress.make(path.path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        Darwin.close(fd)
        #expect(FileManager.default.fileExists(atPath: path.path))
        let server = SocketServer(path: path)
        try server.start { _ in }
        server.stop()
        #expect(!FileManager.default.fileExists(atPath: path.path))
    }

    @Test func liveSocketIsNotStolen() async throws {
        let (dir, path) = try tempSocket()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = SocketServer(path: path)
        try first.start { connection in
            connection.onLine = { _ in _ = connection.send(Data("alive".utf8)) }
        }
        defer { first.stop() }
        let second = SocketServer(path: path)
        #expect(throws: SocketServer.StartError.alreadyServed) { try second.start { _ in } }
        #expect(FileManager.default.fileExists(atPath: path.path))
        let client = try SocketClient.connect(path: path, timeout: .seconds(2))
        defer { client.close() }
        try client.send(Data("ping".utf8))
        #expect(await readLines(client, count: 1) == ["alive"])
    }

    @Test func isServedReflectsLock() throws {
        let (dir, path) = try tempSocket()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(!SocketServer.isServed(path: path))
        let server = SocketServer(path: path)
        try server.start { _ in }
        #expect(SocketServer.isServed(path: path))
        server.stop()
        #expect(!SocketServer.isServed(path: path))
        // The probe does not keep the lock: a server can start right after it.
        let again = SocketServer(path: path)
        try again.start { _ in }
        again.stop()
    }

    @Test func startWinsAgainstConcurrentProbe() async throws {
        let (dir, path) = try tempSocket()
        defer { try? FileManager.default.removeItem(at: dir) }
        let stop = Box(false)
        let prober = Task.detached {
            while !stop.current { _ = SocketServer.isServed(path: path) }
        }
        let deadline = Date().addingTimeInterval(1)
        var starts = 0
        while starts < 50 {
            let server = SocketServer(path: path)
            try server.start { _ in }
            server.stop()
            starts += 1
            if Date() > deadline && starts >= 1 { break }
        }
        stop.withValue { $0 = true }
        await prober.value
        #expect(starts >= 1)
    }

    @Test func linesBeforeHandlerAreHeldNotLost() async throws {
        let (dir, path) = try tempSocket()
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = SocketServer(path: path)
        let received = Box<[String]>([])
        try server.start { connection in
            // Install the handler late, from another thread, as an actor hop would.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
                connection.onLine = { line in received.withValue { $0.append(String(decoding: line, as: UTF8.self)) } }
            }
        }
        defer { server.stop() }
        let client = try SocketClient.connect(path: path, timeout: .seconds(2))
        defer { client.close() }
        try client.send(Data("hello".utf8))
        try client.send(Data("second".utf8))
        #expect(await eventually { received.current == ["hello", "second"] })
    }

    @Test func stalledClientIsDroppedNotBlocking() async throws {
        let (dir, path) = try tempSocket()
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = SocketServer(path: path, maxBuffered: 64 * 1024)
        let accepted = Box<Connection?>(nil)
        let closed = Box(false)
        try server.start { connection in
            connection.onClose = { closed.withValue { $0 = true } }
            accepted.withValue { $0 = connection }
        }
        defer { server.stop() }
        let fd = try rawConnect(path) // never reads
        defer { Darwin.close(fd) }
        #expect(await eventually(timeout: 10) { accepted.current != nil })
        let connection = try #require(accepted.current)
        let line = Data(repeating: 0x61, count: 1024)
        var slowest: Duration = .zero
        var refused = 0
        let clock = ContinuousClock()
        for _ in 0..<1024 {
            let start = clock.now
            if !connection.send(line) { refused += 1 }
            slowest = max(slowest, clock.now - start)
        }
        #expect(slowest < .milliseconds(5))
        #expect(refused > 0)
        #expect(connection.send(line) == false)
        #expect(await eventually(timeout: 10) { closed.current })
    }

    @Test func sendFinalDeliversLastLineThenCloses() async throws {
        let (dir, path) = try tempSocket()
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = SocketServer(path: path, maxBuffered: 4 << 20)
        let accepted = Box<Connection?>(nil)
        let closed = Box(false)
        try server.start { connection in
            connection.onClose = { closed.withValue { $0 = true } }
            accepted.withValue { $0 = connection }
        }
        defer { server.stop() }
        let fd = try rawConnect(path)
        defer { Darwin.close(fd) }
        #expect(await eventually { accepted.current != nil })
        let connection = try #require(accepted.current)
        // 1 MiB of backlog is far beyond the kernel buffers, so most of it is still queued when we drop it.
        let sent = 1024
        for index in 0..<sent { #expect(connection.send(Data("line-\(index)-".utf8) + Data(repeating: 0x61, count: 1000))) }
        connection.sendFinal(Data("fell behind".utf8))
        #expect(!connection.send(Data("late".utf8)))

        let (complete, ended) = drain(fd)
        #expect(ended, "expected end of stream with no partial line")
        #expect(complete.last == "fell behind")
        #expect(complete.count < sent, "the backlog should have been dropped")
        for (index, text) in complete.dropLast().enumerated() { #expect(text.hasPrefix("line-\(index)-")) }
        #expect(await eventually { closed.current })
    }

    @Test func oversizedLineClosesTheConnection() async throws {
        let (dir, path) = try tempSocket()
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = SocketServer(path: path)
        let closed = Box(false)
        try server.start { connection in
            connection.onLine = { _ in }
            connection.onClose = { closed.withValue { $0 = true } }
        }
        defer { server.stop() }
        let fd = try rawConnect(path)
        defer { Darwin.close(fd) }
        let chunk = [UInt8](repeating: 0x61, count: 1 << 20)
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var failed = false
        var failureErrno: Int32 = 0
        for _ in 0..<64 where !failed { // 64 MiB with no newline exceeds the 32 MiB cap
            failed = write(fd, chunk, chunk.count) <= 0
            if failed { failureErrno = errno }
        }
        #expect(failed)
        #expect(failureErrno == EPIPE || failureErrno == ECONNRESET)
        #expect(await eventually { closed.current })
    }

    @Test func noDescriptorsLeakAcrossConnectCloseCycles() async throws {
        let (dir, path) = try tempSocket()
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = SocketServer(path: path)
        let closes = Box(0)
        try server.start { connection in
            connection.onClose = { closes.withValue { $0 += 1 } }
            connection.onLine = { line in _ = connection.send(line) }
        }
        let before = openFDCount()
        for _ in 0..<50 {
            let client = try SocketClient.connect(path: path, timeout: .seconds(2))
            try client.send(Data("x".utf8))
            #expect(await readLines(client, count: 1) == ["x"])
            client.close()
        }
        #expect(await eventually { closes.current == 50 })
        server.stop()
        #expect(await eventually { openFDCount() <= before })
        #expect(openFDCount() <= before)
        #expect(!FileManager.default.fileExists(atPath: path.path))
    }

    @Test func overflowSendsOverflowLineThenCloses() async throws {
        let (dir, path) = try tempSocket()
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = SocketServer(path: path, maxBuffered: 2 << 20)
        let accepted = Box<Connection?>(nil)
        let closed = Box(false)
        try server.start { connection in
            connection.overflowLine = Data("fell behind".utf8)
            connection.onClose = { closed.withValue { $0 = true } }
            accepted.withValue { $0 = connection }
        }
        defer { server.stop() }
        let fd = try rawConnect(path) // not reading yet
        defer { Darwin.close(fd) }
        #expect(await eventually { accepted.current != nil })
        let connection = try #require(accepted.current)
        var sent = 0
        while connection.send(Data("line-\(sent)-".utf8) + Data(repeating: 0x61, count: 1000)) { sent += 1 }
        #expect(sent > 100)
        let (lines, ended) = drain(fd)
        #expect(ended, "expected end of stream")
        #expect(lines.last == "fell behind")
        // How much of the backlog the kernel had already absorbed is up to the OS, so only framing and order are asserted.
        #expect(lines.count <= sent + 1)
        for (index, text) in lines.dropLast().enumerated() { #expect(text.hasPrefix("line-\(index)-")) }
        #expect(await eventually { closed.current })
    }

    @Test func sendFinalWhileDrainingKeepsFraming() async throws {
        for _ in 0..<20 {
            let (dir, path) = try tempSocket()
            defer { try? FileManager.default.removeItem(at: dir) }
            let server = SocketServer(path: path, maxBuffered: 8 << 20)
            let accepted = Box<Connection?>(nil)
            try server.start { connection in accepted.withValue { $0 = connection } }
            defer { server.stop() }
            let fd = try rawConnect(path)
            defer { Darwin.close(fd) }
            #expect(await eventually { accepted.current != nil })
            let connection = try #require(accepted.current)
            let reader = Task.detached { drain(fd) } // reads while the server is flushing
            for index in 0..<400 { _ = connection.send(Data("line-\(index)-".utf8) + Data(repeating: 0x61, count: 1000)) }
            connection.sendFinal(Data("fell behind".utf8))
            let (lines, ended) = await reader.value
            #expect(ended)
            #expect(lines.last == "fell behind")
            for (index, text) in lines.dropLast().enumerated() { #expect(text.hasPrefix("line-\(index)-")) }
        }
    }

    @Test func overlongPathThrows() throws {
        let long = URL(fileURLWithPath: "/tmp/" + String(repeating: "a", count: 120) + ".sock")
        let server = SocketServer(path: long)
        #expect(throws: SocketServer.StartError.pathTooLong) { try server.start { _ in } }
    }
}
