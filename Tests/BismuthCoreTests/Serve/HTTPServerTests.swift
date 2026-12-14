import Darwin
import Foundation
import Testing
@testable import BismuthCore

/// A blocking raw-socket client, so the exact bytes on the wire are under the test's control.
final class RawClient: @unchecked Sendable {
    let fd: Int32
    private var buffer = Data()

    init?(port: UInt16, address: String = "127.0.0.1") {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, address, &addr.sin_addr)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if rc != 0 { Darwin.close(fd); return nil }
    }

    deinit { Darwin.close(fd) }

    func send(_ s: String) { send(Data(s.utf8)) }

    func send(_ d: Data) {
        d.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = Darwin.send(fd, raw.baseAddress! + off, raw.count - off, 0)
                if n <= 0 { return }
                off += n
            }
        }
    }

    /// Reads more bytes into the buffer. Returns false on EOF, error or timeout.
    @discardableResult
    func fill(timeoutMs: Int32 = 3000) -> Bool {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&p, 1, timeoutMs) > 0 else { return false }
        var tmp = [UInt8](repeating: 0, count: 65_536)
        let n = recv(fd, &tmp, tmp.count, 0)
        if n <= 0 { return false }
        buffer.append(contentsOf: tmp[0..<n])
        return true
    }

    /// Reads until `marker` appears; returns everything buffered up to and including it.
    func read(until marker: String, timeoutMs: Int32 = 3000) -> String? {
        let m = Data(marker.utf8)
        while true {
            if let r = buffer.range(of: m) {
                let out = buffer[buffer.startIndex..<r.upperBound]
                buffer.removeSubrange(buffer.startIndex..<r.upperBound)
                return String(decoding: out, as: UTF8.self)
            }
            if !fill(timeoutMs: timeoutMs) { return nil }
        }
    }

    /// One response with a Content-Length body.
    func readResponse() -> (head: String, body: String)? {
        guard let head = read(until: "\r\n\r\n") else { return nil }
        var length = 0
        for line in head.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("content-length:") {
            length = Int(line.dropFirst(15).trimmingCharacters(in: .whitespaces)) ?? 0
        }
        while buffer.count < length { if !fill() { return nil } }
        let body = buffer.prefix(length)
        buffer.removeFirst(length)
        return (head, String(decoding: body, as: UTF8.self))
    }

    /// True when the server closed the connection within the timeout.
    func waitsForEOF(timeoutMs: Int32) -> Bool {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&p, 1, timeoutMs) > 0 else { return false }
        var b = [UInt8](repeating: 0, count: 16)
        return recv(fd, &b, 16, 0) <= 0
    }
}

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ v: T) { value = v }
    func with<R>(_ f: (inout T) -> R) -> R { lock.withLock { f(&value) } }
    var get: T { lock.withLock { value } }
}

private func waitFor(_ timeout: Double = 3, _ cond: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if cond() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return cond()
}

private func echoServer(limits: HTTPLimits = .standard) -> HTTPServer {
    HTTPServer(port: 0, limits: limits) { req, w in
        w.respond(status: 200, headers: [("Content-Type", "text/plain")],
                  body: Data("\(req.method) \(req.path) \(req.query ?? "-") \(req.body.count):".utf8) + req.body)
    }
}

@Suite("HTTPServer", .serialized)
struct HTTPServerTests {
    @Test func servesOnAnEphemeralLoopbackPort() async throws {
        let s = echoServer()
        let port = try await s.start()
        defer { s.stop() }
        #expect(port != 0)
        let c = try #require(RawClient(port: port))
        c.send("GET /v1/models?x=1 HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n")
        let r = try #require(c.readResponse())
        #expect(r.head.hasPrefix("HTTP/1.1 200 OK"))
        #expect(r.body == "GET /v1/models x=1 0:")
    }

    @Test func keepAliveServesTwoRequestsOnOneConnection() async throws {
        let s = echoServer()
        let port = try await s.start()
        defer { s.stop() }
        let c = try #require(RawClient(port: port))
        c.send("GET /a HTTP/1.1\r\nHost: x\r\n\r\n")
        #expect(try #require(c.readResponse()).body == "GET /a - 0:")
        c.send("POST /b HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n\r\nhi")
        #expect(try #require(c.readResponse()).body == "POST /b - 2:hi")
    }

    @Test func pipelinedRequestsAnswerInOrder() async throws {
        let s = echoServer()
        let port = try await s.start()
        defer { s.stop() }
        let c = try #require(RawClient(port: port))
        c.send("GET /a HTTP/1.1\r\nHost: x\r\n\r\nGET /b HTTP/1.1\r\nHost: x\r\n\r\n")
        #expect(try #require(c.readResponse()).body == "GET /a - 0:")
        #expect(try #require(c.readResponse()).body == "GET /b - 0:")
    }

    @Test func chunkedRequestBodyIsJoined() async throws {
        let s = echoServer()
        let port = try await s.start()
        defer { s.stop() }
        let c = try #require(RawClient(port: port))
        c.send("POST /c HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n")
        try await Task.sleep(for: .milliseconds(50))
        c.send("6;ext=1\r\n world\r\n0\r\n\r\n")
        #expect(try #require(c.readResponse()).body == "POST /c - 11:hello world")
    }

    @Test func oversizedHeadersGet431() async throws {
        let s = echoServer()
        let port = try await s.start()
        defer { s.stop() }
        let c = try #require(RawClient(port: port))
        c.send("GET / HTTP/1.1\r\nHost: x\r\nX-Big: " + String(repeating: "a", count: 70_000) + "\r\n\r\n")
        let r = try #require(c.readResponse())
        #expect(r.head.hasPrefix("HTTP/1.1 431"))
        #expect(r.body.contains("\"param\":null"))
    }

    @Test func oversizedBodyGet413() async throws {
        let s = echoServer()
        let port = try await s.start()
        defer { s.stop() }
        let c = try #require(RawClient(port: port))
        // Declared 100 MB, none sent: the answer must come without the body.
        c.send("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 104857600\r\n\r\n")
        let r = try #require(c.readResponse())
        #expect(r.head.hasPrefix("HTTP/1.1 413"))
    }

    @Test func oversizedChunkedBodyGet413() async throws {
        let s = echoServer(limits: HTTPLimits(maxBodyBytes: 8))
        let port = try await s.start()
        defer { s.stop() }
        let c = try #require(RawClient(port: port))
        c.send("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n20\r\n")
        #expect(try #require(c.readResponse()).head.hasPrefix("HTTP/1.1 413"))
    }

    @Test func hugeChunkSizeGets413NotACrash() async throws {
        let s = echoServer()
        let port = try await s.start()
        defer { s.stop() }
        for size in ["7FFFFFFFFFFFFFFF", "FFFFFFFFFFFFFFFF"] {
            let c = try #require(RawClient(port: port))
            c.send("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n1\r\na\r\n\(size)\r\n")
            #expect(try #require(c.readResponse()).head.hasPrefix("HTTP/1.1 413"))
        }
    }

    @Test("malformed chunk sizes get 400", arguments: ["+5", "-1", "0x5", "zz", "11111111111111111"])
    func malformedChunkSizeGets400(_ size: String) async throws {
        let s = echoServer()
        let port = try await s.start()
        defer { s.stop() }
        let c = try #require(RawClient(port: port))
        c.send("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n\(size)\r\nhello\r\n")
        #expect(try #require(c.readResponse()).head.hasPrefix("HTTP/1.1 400"))
    }

    @Test func stopBeforeReadyEndsStart() async throws {
        let s = echoServer()
        let task = Task { try await s.start() }
        s.stop()
        let outcome = Box<String?>(nil)
        let waiter = Task { do { _ = try await task.value; outcome.with { $0 = "returned" } } catch { outcome.with { $0 = "threw" } } }
        #expect(await waitFor(1) { outcome.get != nil })
        waiter.cancel()
    }

    @Test func secondStartThrowsAndKeepsFirstListener() async throws {
        let s = echoServer()
        let port = try await s.start()
        defer { s.stop() }
        await #expect(throws: HTTPServerError.self) { _ = try await s.start() }
        let c = try #require(RawClient(port: port))
        c.send("GET /a HTTP/1.1\r\nHost: x\r\n\r\n")
        #expect(try #require(c.readResponse()).body == "GET /a - 0:")
    }

    @Test func expectContinueWithBodyInOneWriteSendsNo100() async throws {
        let s = echoServer()
        let port = try await s.start()
        defer { s.stop() }
        let c = try #require(RawClient(port: port))
        c.send("POST /x HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 2\r\n\r\nhi")
        let r = try #require(c.readResponse())
        #expect(r.head.hasPrefix("HTTP/1.1 200"))
        c.send("GET /y HTTP/1.1\r\nHost: x\r\n\r\n")
        let r2 = try #require(c.readResponse())
        #expect(r2.head.hasPrefix("HTTP/1.1 200"))
        #expect(r2.body == "GET /y - 0:")
    }

    @Test func expectContinueWithSplitBodyGets100() async throws {
        let s = echoServer()
        let port = try await s.start()
        defer { s.stop() }
        let c = try #require(RawClient(port: port))
        c.send("POST /x HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 2\r\n\r\n")
        #expect(c.read(until: "100 Continue\r\n\r\n") != nil)
        c.send("hi")
        #expect(try #require(c.readResponse()).body == "POST /x - 2:hi")
    }

    @Test func headCheckRejectsBeforeTheBodyIsRead() async throws {
        let port0 = Box<UInt16>(0)
        let s = HTTPServer(port: 0, headCheck: { ServeGuard.checkHead($0, port: port0.get, requiredKey: nil) }) { _, w in
            w.respond(status: 200)
        }
        let port = try await s.start()
        port0.with { $0 = port }
        defer { s.stop() }
        let c = try #require(RawClient(port: port))
        c.send("POST / HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Type: text/plain\r\nContent-Length: 50000000\r\n\r\n")
        let r = try #require(c.readResponse())
        #expect(r.head.hasPrefix("HTTP/1.1 415"))
        #expect(r.head.contains("Connection: close"))
        #expect(c.waitsForEOF(timeoutMs: 2000))
        // A good request still gets through.
        let ok = try #require(RawClient(port: port))
        ok.send("GET / HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n")
        #expect(try #require(ok.readResponse()).head.hasPrefix("HTTP/1.1 200"))
    }

    @Test func streamedResponseArrivesChunkedAndInOrder() async throws {
        let s = HTTPServer(port: 0) { _, w in
            w.startStream(status: 200, headers: [("Content-Type", "text/event-stream")])
            #expect(w.write(Data("first".utf8)))
            #expect(w.write(Data("second!".utf8)))
            w.finish()
        }
        let port = try await s.start()
        defer { s.stop() }
        let c = try #require(RawClient(port: port))
        c.send("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
        let head = try #require(c.read(until: "\r\n\r\n"))
        #expect(head.contains("Transfer-Encoding: chunked"))
        #expect(!head.lowercased().contains("content-length"))
        let rest = try #require(c.read(until: "0\r\n\r\n"))
        #expect(rest == "5\r\nfirst\r\n7\r\nsecond!\r\n0\r\n\r\n")
        // The connection stays usable.
        c.send("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
        #expect(c.read(until: "\r\n\r\n") != nil)
    }

    @Test func clientCloseFiresOnClientGoneOnce() async throws {
        let writer = Box<HTTPResponseWriter?>(nil)
        let fired = Box(0)
        let s = HTTPServer(port: 0) { _, w in
            w.onClientGone = { fired.with { $0 += 1 } }
            w.startStream(status: 200)
            _ = w.write(Data("x".utf8))
            writer.with { $0 = w }
        }
        let port = try await s.start()
        defer { s.stop() }
        var c: RawClient? = try #require(RawClient(port: port))
        c?.send("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
        #expect(c?.read(until: "1\r\nx\r\n") != nil)
        c = nil
        #expect(await waitFor { fired.get == 1 })
        let w = try #require(writer.get)
        #expect(w.isClientGone)
        #expect(w.write(Data("y".utf8)) == false)
        w.finish()
        try await Task.sleep(for: .milliseconds(150))
        #expect(fired.get == 1)
    }

    @Test func handlerRunsOffTheMainThreadAndWriterWorksFromAnotherThread() async throws {
        let onMain = Box<Bool?>(nil)
        let s = HTTPServer(port: 0) { _, w in
            onMain.with { $0 = Thread.isMainThread }
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
                w.respond(status: 200, body: Data("late".utf8))
            }
        }
        let port = try await s.start()
        defer { s.stop() }
        let c = try #require(RawClient(port: port))
        c.send("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
        #expect(try #require(c.readResponse()).body == "late")
        #expect(onMain.get == false)
    }

    @Test func portInUseThrowsPortInUse() async throws {
        let first = echoServer()
        let port = try await first.start()
        defer { first.stop() }
        let second = HTTPServer(port: port) { _, _ in }
        do {
            _ = try await second.start()
            second.stop()
            Issue.record("expected portInUse")
        } catch let e as HTTPServerError {
            #expect(e == .portInUse(port))
        }
    }

    @Test func idleConnectionClosesAfterTimeout() async throws {
        let s = echoServer(limits: HTTPLimits(idleTimeout: .milliseconds(200)))
        let port = try await s.start()
        defer { s.stop() }
        let c = try #require(RawClient(port: port))
        #expect(c.waitsForEOF(timeoutMs: 2000))
    }

    @Test func stopClosesOpenConnections() async throws {
        let s = echoServer()
        let port = try await s.start()
        let c = try #require(RawClient(port: port))
        c.send("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
        _ = c.readResponse()
        s.stop()
        #expect(c.waitsForEOF(timeoutMs: 2000))
    }

    @Test func notReachableOnOtherInterfaces() async throws {
        var found: String?
        var ifap: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifap) == 0 {
            var p = ifap
            while let cur = p {
                if let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET), cur.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0 {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
                    found = String(cString: host)
                    break
                }
                p = cur.pointee.ifa_next
            }
            freeifaddrs(ifap)
        }
        guard let address = found else { return }
        let s = echoServer()
        let port = try await s.start()
        defer { s.stop() }
        #expect(RawClient(port: port, address: address) == nil)
        #expect(RawClient(port: port) != nil)
    }
}
