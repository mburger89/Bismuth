import Foundation
import Testing
@testable import BismuthCore

@Suite struct AgentChatRecordTests {
    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-agent-\(UUID().uuidString)")
    }

    private func agentRecord(_ kind: AgentKind = .claude) -> ChatRecord {
        var record = LocalChatFixture.record()
        record.agent = ChatAgent(kind: kind, model: "opus", modelName: "Opus", session: "session-1")
        return record
    }

    /// The top-level `version` and `agent` as they stand in the bytes.
    private struct Header: Decodable {
        var version: RawJSON
        var agent: RawJSON?
    }

    private func header(_ data: Data) throws -> Header { try JSONDecoder().decode(Header.self, from: data) }

    @Test func titleNamesTheModel() {
        #expect(ChatAgent(kind: .claude, model: "opus", modelName: "Opus").title == "Claude Opus")
        #expect(ChatAgent(kind: .codex, model: "", modelName: "").title == "Codex")
        #expect(ChatAgent(kind: .codex, model: "gpt-x", modelName: "GPT-X").title == "Codex GPT-X")
    }

    @Test func localFileIsUnchanged() throws {
        let before = try Data(contentsOf: LocalChatFixture.url)
        #expect(try ChatDates.encoder().encode(LocalChatFixture.record()) == before)
        let decoded = try ChatDates.decoder().decode(ChatRecord.self, from: before)
        #expect(decoded.agent == nil)
        #expect(try ChatDates.encoder().encode(decoded) == before)
    }

    @Test func agentFileRoundTrips() throws {
        for kind in AgentKind.allCases {
            let record = agentRecord(kind)
            let data = try ChatDates.encoder().encode(record)
            #expect(try header(data).version == .string("agent-2"))
            let decoded = try ChatDates.decoder().decode(ChatRecord.self, from: data)
            #expect(decoded == record)
            #expect(decoded.version == ChatRecord.currentVersion)
            #expect(decoded.extraFields["agent"] == nil)
            #expect(try ChatDates.encoder().encode(decoded) == data)
        }
    }

    @Test func aNumberDecoderRejectsIt() throws {
        // What every released version does with `version`.
        struct Released: Decodable { var version: Int? }
        let local = try ChatDates.encoder().encode(LocalChatFixture.record())
        #expect(try JSONDecoder().decode(Released.self, from: local).version == 1)
        let agent = try ChatDates.encoder().encode(agentRecord())
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(Released.self, from: agent) }
    }

    @Test func unknownVersionIsSkippedAndKept() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let text = String(decoding: try ChatDates.encoder().encode(agentRecord()), as: UTF8.self)
        for unknown in ["agent-3", "2", ""] {
            let newer = text.replacingOccurrences(of: "\"version\":\"agent-2\"", with: "\"version\":\"\(unknown)\"")
            #expect(newer != text)
            #expect(throws: DecodingError.self) { try ChatDates.decoder().decode(ChatRecord.self, from: Data(newer.utf8)) }
        }
        let file = dir.appendingPathComponent("\(LocalChatFixture.record().id.uuidString).json")
        let bytes = Data(text.replacingOccurrences(of: "\"agent-2\"", with: "\"agent-3\"").utf8)
        try bytes.write(to: file)
        let store = ChatStore(directory: dir)
        #expect(await store.unreadableCount == 1)
        #expect(await store.list().isEmpty)
        #expect(try Data(contentsOf: file) == bytes)
    }

    /// A block with a key from a newer build is written back through a second encoder; its dates must stay text.
    @Test func unknownBlockKeysKeepDatesReadable() async throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let blocks: [StoredBlock] = [
            .tool(id: "call-1", record: ToolBlockRecord(call: ToolCall(id: "call-1", name: "read_file", arguments: [:]),
                                                         status: .done, result: "text", finishedAt: date)),
            .compaction(id: "c2", record: CompactionRecord(summary: "s", summarySkipped: false, covered: [], clipped: [],
                                                           coveredSteps: 1, trigger: .manual, modelName: "m", at: date)),
        ]
        for (kind, id) in [("tool", "call-1"), ("compaction", "c2")] {
            let dir = tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let record = ChatRecord(createdAt: date, blocks: blocks)
            let file = dir.appendingPathComponent("\(record.id.uuidString).json")
            let text = String(decoding: try ChatDates.encoder().encode(record), as: UTF8.self)
            let newer = text.replacingOccurrences(of: "\"kind\":\"\(kind)\"", with: "\"future\":true,\"kind\":\"\(kind)\"")
            #expect(newer != text)
            try Data(newer.utf8).write(to: file)
            let store = ChatStore(directory: dir)
            let loaded = try await store.load(record.id)
            #expect(loaded.blockExtras == [id: ["future": .bool(true)]])
            try await store.save(loaded)
            let again = try await store.load(record.id)
            #expect(again.blockExtras == loaded.blockExtras)
            #expect(again.blocks == record.blocks)
        }
    }

    @Test func summaryNamesTheAgent() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ChatStore(directory: dir)
        try await store.save(agentRecord(.codex))
        #expect(await store.list().map(\.agent) == [.codex])
        #expect(await ChatStore(directory: dir).list().map(\.agent) == [.codex])
        #expect(await store.search("reading").map(\.agent) == [.codex])
        #expect(ChatSummary(id: UUID(), title: "t", updatedAt: Date()).agent == nil)
    }

    @Test func savingAnAgentChatOverItselfKeepsIt() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ChatStore(directory: dir)
        let record = agentRecord()
        try await store.save(record)
        // As the app rebuilds it from the live chat: no unknown fields, which the store takes from the file.
        var rebuilt = ChatRecord(id: record.id, createdAt: record.createdAt, updatedAt: record.updatedAt, blocks: record.blocks)
        rebuilt.agent = record.agent
        try await store.save(rebuilt)
        let loaded = try await store.load(record.id)
        #expect(loaded.agent == record.agent)
        #expect(loaded.version == ChatRecord.currentVersion)
        #expect(loaded.extraFields == record.extraFields)
        #expect(loaded.blockExtras == record.blockExtras)
        #expect(loaded.unknownBlocks == record.unknownBlocks)
        #expect(try header(Data(contentsOf: dir.appendingPathComponent("\(record.id.uuidString).json"))).version == .string("agent-2"))
    }

    @Test func agentMayChangeWhileTheChatIsEmpty() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ChatStore(directory: dir)
        var record = ChatRecord()
        let file = dir.appendingPathComponent("\(record.id.uuidString).json")
        for agent in [ChatAgent(kind: .claude, model: "opus", modelName: "Opus"), ChatAgent(kind: .codex, model: "", modelName: ""), nil,
                      ChatAgent(kind: .claude, model: "haiku", modelName: "Haiku"), nil] {
            record.agent = agent
            try await store.save(record)
            let written = try header(Data(contentsOf: file))
            #expect(written.version == (agent == nil ? .int(1) : .string("agent-2")))
            #expect((written.agent == nil) == (agent == nil))
            #expect(try await store.load(record.id).agent == agent)
            #expect(await store.list().map(\.agent) == [agent?.kind])
        }
    }
}
