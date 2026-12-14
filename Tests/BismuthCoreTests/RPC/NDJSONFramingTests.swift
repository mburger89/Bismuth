@testable import BismuthCore
import Foundation
import Testing

/// A peer that reads the connection's raw bytes and can write raw bytes back.
private final class RawPeer: @unchecked Sendable {
    let channel: PairChannel
    private let lock = NSLock()
    private var received = Data()
    private var task: Task<Void, Never>?

    init(_ channel: PairChannel) {
        self.channel = channel
        task = Task { [self] in
            for await chunk in channel.incoming { append(chunk) }
        }
    }

    private func append(_ chunk: Data) { lock.lock(); received.append(chunk); lock.unlock() }

    var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: received, as: UTF8.self) }

    func write(_ string: String) async { try? await channel.send(Data(string.utf8)) }

    func waitForText(containing needle: String) async {
        for _ in 0..<500 where !text.contains(needle) { try? await Task.sleep(for: .milliseconds(10)) }
    }
}

private final class BadFrames: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Data] = []
    func add(_ d: Data) { lock.lock(); items.append(d); lock.unlock() }
    var all: [Data] { lock.lock(); defer { lock.unlock() }; return items }
}

@Suite struct NDJSONFramingTests {
    private func make(_ framing: RPCWireFraming, bad: BadFrames? = nil) async -> (JSONRPCConnection, RawPeer) {
        let (a, b) = PairChannel.pair()
        var handler: (@Sendable (Data) -> Void)?
        if let bad { handler = { bad.add($0) } }
        let connection = JSONRPCConnection(channel: a, framing: framing, onBadFrame: handler)
        await connection.start()
        return (connection, RawPeer(b))
    }

    @Test func ndjsonRoundTrip() async throws {
        let (connection, peer) = await make(.newlineDelimited)
        async let result = connection.request("ping", .object(["a": .number(1)]))
        await peer.waitForText(containing: "\n")
        #expect(peer.text == "{\"id\":1,\"jsonrpc\":\"2.0\",\"method\":\"ping\",\"params\":{\"a\":1}}\n")
        await peer.write("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}\n")
        #expect(try await result == .object(["ok": .bool(true)]))
        await connection.close()
    }

    @Test func ndjsonSplitAndJoinedChunks() async throws {
        let (connection, peer) = await make(.newlineDelimited)
        let seen = BadFrames()
        await connection.onNotification { method, _ in seen.add(Data(method.utf8)) }
        let message = "{\"jsonrpc\":\"2.0\",\"method\":\"first\"}\n"
        let bytes = Array(message.utf8)
        await peer.write(String(decoding: bytes[0..<7], as: UTF8.self))
        await peer.write(String(decoding: bytes[7..<20], as: UTF8.self))
        await peer.write(String(decoding: bytes[20...], as: UTF8.self))
        await peer.write("{\"jsonrpc\":\"2.0\",\"method\":\"second\"}\n\n{\"jsonrpc\":\"2.0\",\"method\":\"third\"}\n")
        for _ in 0..<500 where seen.all.count < 3 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(seen.all.map { String(decoding: $0, as: UTF8.self) } == ["first", "second", "third"])
        await connection.close()
    }

    @Test func ndjsonGarbageLineSkipped() async throws {
        let bad = BadFrames()
        let (connection, peer) = await make(.newlineDelimited, bad: bad)
        async let result = connection.request("ping", nil)
        await peer.waitForText(containing: "\n")
        await peer.write("npm WARN x\n{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":7}\n")
        #expect(try await result == .number(7))
        #expect(bad.all.map { String(decoding: $0, as: UTF8.self) } == ["npm WARN x"])
        await connection.close()
    }

    @Test func wholeMessagesPassThrough() async throws {
        let (connection, peer) = await make(.wholeMessages)
        async let result = connection.request("ping", nil)
        await peer.waitForText(containing: "}")
        #expect(peer.text == "{\"id\":1,\"jsonrpc\":\"2.0\",\"method\":\"ping\"}")
        await peer.write("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"hi\"}")
        #expect(try await result == .string("hi"))
        await connection.close()
    }

    @Test func requestWithIDReportsID() async throws {
        let (connection, peer) = await make(.newlineDelimited)
        let (id, task) = try await connection.requestWithID("ping", params: nil)
        #expect(id == 1)
        await peer.waitForText(containing: "\n")
        await peer.write("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":true}\n")
        #expect(try await task.value == .bool(true))
        await connection.close()
    }
}

@Suite struct NDJSONDecoderCostTests {
    @Test func tenMegabyteLineInSmallChunksIsFast() throws {
        var decoder = NDJSONLineDecoder()
        let chunk = Data(repeating: UInt8(ascii: "a"), count: 64 * 1024)
        let started = ContinuousClock.now
        for _ in 0..<160 { #expect(try decoder.append(chunk).isEmpty) }
        let lines = try decoder.append(Data("\n{\"x\":1}\n".utf8))
        #expect(ContinuousClock.now - started < .milliseconds(500))
        #expect(lines.count == 2)
        #expect(lines[0].count == 160 * 64 * 1024)
        #expect(String(decoding: lines[1], as: UTF8.self) == "{\"x\":1}")
    }

    @Test func crlfAndBlankLinesStillHandled() throws {
        var decoder = NDJSONLineDecoder()
        #expect(try decoder.append(Data("a\r\n  \n".utf8)) == [Data("a".utf8)])
        #expect(try decoder.append(Data("b".utf8)).isEmpty)
        #expect(try decoder.append(Data("c\nd\n".utf8)) == [Data("bc".utf8), Data("d".utf8)])
    }
}

@Suite struct RequestWithIDTests {
    @Test func idIsRegisteredBeforeReturn() async throws {
        let (a, b) = PairChannel.pair()
        let connection = JSONRPCConnection(channel: a, framing: .newlineDelimited)
        await connection.start()
        _ = RawPeer(b)
        let (id, task) = try await connection.requestWithID("ping", params: nil)
        await connection.cancel(id: id)
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        await connection.close()
    }

    @Test func mcpCancelStyleSendsNotificationsCancelled() async throws {
        let (a, b) = PairChannel.pair()
        let connection = JSONRPCConnection(channel: a, framing: .newlineDelimited, cancelStyle: .mcp(userReason: "Stopped"))
        await connection.start()
        let peer = RawPeer(b)
        let (id, task) = try await connection.requestWithID("ping", params: nil)
        await connection.cancel(id: id)
        _ = try? await task.value
        await peer.waitForText(containing: "notifications/cancelled")
        #expect(peer.text.contains("\"requestId\":\(id)"))
        #expect(peer.text.contains("\"reason\":\"Stopped\""))
        #expect(!peer.text.contains("$/cancelRequest"))
        await connection.close()
    }
}
