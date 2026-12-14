import BismuthCore
import Foundation
import Testing
@testable import BismuthTerminal

@Suite struct ConnectionTests {
    /// The socket client adds the newline itself; a second one would reach the server as an empty line.
    @Test func sendWritesExactlyOneLine() async throws {
        let dir = URL(fileURLWithPath: "/tmp/bt-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("c.sock")
        let server = SocketServer(path: path)
        let lock = NSLock()
        nonisolated(unsafe) var lines: [String] = []
        try server.start { connection in
            connection.onLine = { line in lock.withLock { lines.append(String(decoding: line, as: UTF8.self)) } }
        }
        defer { server.stop() }
        let connection = SocketConnection(try SocketClient.connect(path: path, timeout: .seconds(2)))
        defer { connection.close() }
        try connection.send(ClientMessage(id: 1, request: .hello(version: 1)))
        try connection.send(ClientMessage(id: 2, request: .chats))
        for _ in 0..<200 where lock.withLock({ lines.count }) < 2 { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(100))
        let received = lock.withLock { lines }
        #expect(received.count == 2)
        #expect(!received.contains(""))
    }
}
