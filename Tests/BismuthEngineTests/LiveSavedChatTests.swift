import BismuthCore
import Foundation
import os
import Testing
@testable import BismuthEngine

/// Chats saved to disk and read back by real helper processes, with a real model. Each helper loads one model in a process of
/// its own and ends before the next starts. Gated by `BISMUTH_LIVE=1`; build the helper first and run one test per process:
/// `swift build -j 2 --product bismuth-engine && BISMUTH_LIVE=1 BISMUTH_TEST_STATE_MODEL=<gguf>
/// swift test -j 2 --no-parallel --filter LiveSavedChatTests/chatsComeBack`.
/// The variables are those of `LiveSeqStateTests`: `BISMUTH_TEST_STATE_MODEL`, `BISMUTH_TEST_STATE_MTP` (`1` or the
/// `mtp-*.gguf`), `BISMUTH_TEST_DFLASH` (used instead of MTP when set), `BISMUTH_TEST_STATE_PROJECTOR`,
/// `BISMUTH_TEST_STATE_CACHE`. Numbers are on the `LIVE_SAVED` lines.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1")) struct LiveSavedChatTests {
    static var path: String { LiveMTPTests.variable("BISMUTH_TEST_STATE_MODEL") }
    static var projector: String { LiveMTPTests.variable("BISMUTH_TEST_STATE_PROJECTOR") }
    private static var mtp: String { LiveMTPTests.variable("BISMUTH_TEST_STATE_MTP") }
    private static var dflash: String { LiveMTPTests.variable("BISMUTH_TEST_DFLASH") }
    private static var cache: KVCacheType { KVCacheType(rawValue: LiveMTPTests.variable("BISMUTH_TEST_STATE_CACHE")) ?? .q8_0 }
    private static var drafting: Bool { !mtp.isEmpty || !dflash.isEmpty }

    @Test(.enabled(if: !path.isEmpty)) func chatsComeBack() async throws {
        let folder = Self.temporary()
        defer { Self.remove(folder) }
        let (a, b, c) = (UUID(), UUID(), UUID())
        let first = [Self.instructions, Self.user(Self.material(1000, lines: 110) + "Copy the first three lines word for word.")]
        let other = [Self.instructions, Self.user(Self.material(5000, lines: 80) + "Which yard is named most often?")]
        let new = [Self.instructions, Self.user(Self.material(9000, lines: 20) + "Copy the last line word for word.")]

        // The same requests without saving, in the order that reads them from the same places.
        var expected: (first: Reply, second: Reply, new: Reply)
        var second: [WireMessage] = []
        do {
            let helper = try await Helper.start(saving: nil)
            let one = try await helper.ask(first, chat: a)
            second = first + [WireMessage(role: "assistant", content: one.text), Self.user("And the three after those?")]
            let two = try await helper.ask(second, chat: a)
            expected = (one, two, try await helper.ask(new, chat: c))
            await helper.stop()
        }

        var readInFull = 0
        do {
            let helper = try await Helper.start(saving: folder)
            let one = try await helper.ask(first, chat: a)
            Self.same("first read", one, expected.first)
            #expect(one.result.restoredTokens == nil)
            readInFull = one.result.promptTokens
            // The wait after a turn.
            try await helper.send(EngineMethod.turnEnded, ChatNote(chatID: a))
            let deadline = ContinuousClock.now.advanced(by: .seconds(120))
            while !Self.files(folder).contains(where: { $0.hasSuffix("\(a.uuidString).chat") }), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(500))
            }
            #expect(Self.files(folder).contains { $0.hasSuffix("\(a.uuidString).chat") })
            #expect(Self.files(folder).contains { $0.hasSuffix(".start") })
            _ = try await helper.ask(other, chat: b)

            let back = try await helper.ask(second, chat: a)
            Self.restored("back to A", back, expected.second, atLeast: readInFull - 600, atMost: readInFull)
            let start = try await helper.ask(new, chat: c)
            Self.restored("new chat", start, expected.new, atLeast: LlamaGeneration.restoreMinimum, atMost: readInFull - 600)
            try await helper.send(EngineMethod.flush, Optional<Int>.none)
            print("LIVE_SAVED bytes=\(Self.bytes(folder)) files=\(Self.files(folder).count)")
            await helper.stop()
        }
        // After a restart, and at another context length.
        for context in [8192, 12288] {
            let helper = try await Helper.start(saving: folder, context: context)
            let back = try await helper.ask(second, chat: a)
            Self.restored("restart at \(context)", back, expected.second, atLeast: readInFull - 600,
                          atMost: back.result.promptTokens)
            await helper.stop()
        }
    }

    /// A prompt that fills the context is refused before it is read, and the state stays the chat before's.
    @Test(.enabled(if: !path.isEmpty)) func aRefusedPromptSavesNothingUnderItsChat() async throws {
        let folder = Self.temporary()
        defer { Self.remove(folder) }
        let (a, b) = (UUID(), UUID())
        let helper = try await Helper.start(saving: folder)
        _ = try await helper.ask([Self.instructions, Self.user(Self.material(1000, lines: 40) + "Which yard?")], chat: a)
        let refused = try await helper.ask([Self.instructions, Self.user(Self.material(5000, lines: 400))], chat: b)
        #expect(refused.result.stopReason == .contextFull)
        try await helper.send(EngineMethod.flush, Optional<Int>.none)
        #expect(Self.files(folder).contains { $0.hasSuffix("\(a.uuidString).chat") })
        #expect(!Self.files(folder).contains { $0.hasSuffix("\(b.uuidString).chat") })
        await helper.stop()
    }

    @Test(.enabled(if: !path.isEmpty)) func aTurnWithToolsComesBack() async throws {
        let folder = Self.temporary()
        defer { Self.remove(folder) }
        let tools = [ToolSpec(name: "read_file", description: "Reads a file.",
                              parameters: .object(["type": .string("object")]), isReadOnly: true, group: .files)]
        /// A turn with one tool call: its first prompt, its second, and the next turn's.
        func turn(_ seed: Int) -> (first: [WireMessage], second: [WireMessage], answered: [WireMessage]) {
            let first = [Self.instructions, Self.user(Self.material(seed, lines: 60) + "Read the other list, then say how long it is.")]
            let second = first + [
                WireMessage(role: "assistant", content: "",
                            toolCalls: [WireToolCall(id: "1", name: "read_file", arguments: ["path": .string("list")])]),
                WireMessage(role: "tool", content: Self.material(seed + 500, lines: 80), toolCallID: "1", name: "read_file"),
            ]
            return (first, second, second + [WireMessage(role: "assistant", content: "It has 80 lines."),
                                             Self.user("Copy its first line word for word.")])
        }
        let (without, with) = (turn(1000), turn(5000))
        let (d, e) = (UUID(), UUID())
        let ahead = with.answered.dropLast() + [Self.user("x")]

        // Without a read-ahead the next turn goes on from the first prompt's checkpoint; with one, from its own.
        var expected: (without: Reply, with: Reply)
        do {
            let helper = try await Helper.start(saving: nil, context: 12288)
            _ = try await helper.ask(without.first, chat: d, tools: tools)
            let one = try await helper.ask(without.answered, chat: d, tools: tools)
            _ = try await helper.ask(with.first, chat: e, tools: tools)
            _ = try await helper.ask(with.second, chat: e, tools: tools)
            _ = try await helper.ask(Array(ahead), chat: e, tools: tools, readAhead: true)
            expected = (one, try await helper.ask(with.answered, chat: e, tools: tools))
            await helper.stop()
        }

        let helper = try await Helper.start(saving: folder, context: 12288)
        let start = try await helper.ask(without.first, chat: d, tools: tools)
        _ = try await helper.ask(without.second, chat: d, tools: tools)
        _ = try await helper.ask(with.first, chat: e, tools: tools)   // saves D: its turn's start
        _ = try await helper.ask(with.second, chat: e, tools: tools)
        let read = try await helper.ask(Array(ahead), chat: e, tools: tools, readAhead: true)
        // A template that rewrites the tool turn leaves memory nothing to go on from; then the start D left on disk is used.
        #expect(read.result.restoredTokens ?? 0 < start.result.promptTokens)
        try await helper.send(EngineMethod.turnEnded, ChatNote(chatID: e))

        let first = try await helper.ask(without.answered, chat: d, tools: tools)   // saves E: the read-ahead's point
        Self.restored("tools, no read-ahead", first, expected.without, atLeast: start.result.promptTokens - 600,
                      atMost: start.result.promptTokens)
        let second = try await helper.ask(with.answered, chat: e, tools: tools)
        Self.restored("tools, read-ahead", second, expected.with, atLeast: start.result.promptTokens + 1000,
                      atMost: second.result.promptTokens)
        await helper.stop()
    }

    @Test(.enabled(if: !path.isEmpty && !projector.isEmpty)) func aChatWithAPictureComesBack() async throws {
        let folder = Self.temporary()
        defer { Self.remove(folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = try LiveVisionTests.writeFixture(in: folder).path
        let a = UUID()
        let first = [Self.instructions, WireMessage(role: "user", content: Self.material(1000, lines: 80)
            + "What error code is shown?", imagePaths: [image])]

        // The reply to compare with goes on from memory, not from disk, with everything else alike: batches that are split
        // differently can tip a near tie. So it saves too (the read is split where the instructions end), and the other
        // question takes memory back to the checkpoint that the restore puts back.
        let unused = Self.temporary()
        defer { Self.remove(unused) }
        var expected: Reply
        var second: [WireMessage] = []
        do {
            let helper = try await Helper.start(saving: unused, projector: true)
            let one = try await helper.ask(first, chat: a)
            second = first + [WireMessage(role: "assistant", content: one.text), Self.user("Copy the first line word for word.")]
            var other = first
            other[1].content = other[1].content.replacingOccurrences(of: "What error code is shown?", with: "Which colour is the text?")
            _ = try await helper.ask(other, chat: a)
            expected = try await helper.ask(second, chat: a)
            #expect(expected.result.restoredTokens == nil)
            print("LIVE_SAVED picture, from memory: cached=\(expected.result.cachedPromptTokens ?? 0) \(expected.text.debugDescription)")
            await helper.stop()
        }
        var read = 0
        do {
            let helper = try await Helper.start(saving: folder, projector: true)
            read = try await helper.ask(first, chat: a).result.promptTokens
            try await helper.send(EngineMethod.flush, Optional<Int>.none)
            await helper.stop()
        }
        let helper = try await Helper.start(saving: folder, projector: true)
        // Positions, not tokens: a picture takes fewer of the one than of the other.
        let back = try await helper.ask(second, chat: a)
        print("LIVE_SAVED picture, restored: \(back.text.debugDescription)")
        #expect(back.result.restoredTokens == expected.result.cachedPromptTokens, "both read on from the same point")
        Self.restored("picture", back, expected, atLeast: LlamaGeneration.restoreMinimum,
                      atMost: read + 600)
        await helper.stop()
    }

    // MARK: - Made-up chats

    static var instructions: WireMessage {
        WireMessage(role: "system", content: "You look after warehouses. Standing notes:\n" + material(1, lines: 60))
    }

    static func user(_ text: String) -> WireMessage { WireMessage(role: "user", content: text) }

    static func material(_ from: Int, lines: Int) -> String {
        (from..<(from + lines)).map {
            "Warehouse \($0) takes deliveries on \(["Monday", "Tuesday", "Wednesday", "Thursday", "Friday"][$0 % 5]) "
                + "and holds \($0 * 37 + 11) pallets; with fewer than \($0 + 4) free, lorries wait in yard \($0 % 7).\n"
        }.joined()
    }

    static func temporary() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-live-saved-\(UUID().uuidString)")
    }

    /// Ends a helper that still saves there, which a failed test leaves running, then removes the folder.
    static func remove(_ folder: URL) {
        for helper in saving.withLock({ $0.removeValue(forKey: folder.path) ?? [] }) where helper.isRunning {
            if let group = helper.processGroupID { kill(-group, SIGKILL) }
        }
        try? FileManager.default.removeItem(at: folder)
    }

    /// The helpers started on each folder.
    private static let saving = OSAllocatedUnfairLock<[String: [ServerProcess]]>(initialState: [:])

    static func files(_ folder: URL) -> [String] {
        (FileManager.default.enumerator(atPath: folder.path)?.allObjects as? [String]) ?? []
    }

    static func bytes(_ folder: URL) -> Int {
        files(folder).reduce(0) {
            $0 + ((try? folder.appendingPathComponent($1).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]))
                .flatMap { $0.isRegularFile == true ? $0.fileSize : nil } ?? 0)
        }
    }

    // MARK: - Checks

    struct Reply {
        var text: String
        var result: GenerateResult
        /// From sending the request to the first piece's arrival: with the waiting that the helper's own time leaves out.
        var firstWordMs = 0.0
    }

    private static func same(_ label: String, _ reply: Reply, _ expected: Reply) {
        let r = reply.result
        print("LIVE_SAVED \(label) prompt=\(r.promptTokens) restored=\(r.restoredTokens ?? 0) cached=\(r.cachedPromptTokens ?? 0) "
              + "ttft=\(Int(r.timeToFirstTokenMs))ms drafted=\(r.draftedTokens ?? 0) accepted=\(r.acceptedTokens ?? 0) "
              + "same=\(reply.text == expected.text)")
        #expect(reply.text == expected.text, "\(label)")
    }

    private static func restored(_ label: String, _ reply: Reply, _ expected: Reply, atLeast: Int, atMost: Int) {
        same(label, reply, expected)
        let restored = reply.result.restoredTokens ?? 0
        #expect(restored >= atLeast && restored <= atMost, "\(label): \(restored) of \(atLeast)...\(atMost)")
        #expect(reply.result.cachedPromptTokens == reply.result.restoredTokens, "\(label)")
        if drafting { #expect((reply.result.draftedTokens ?? 0) > 0, "\(label)") }
    }

    // MARK: - A helper process

    final class Pieces: @unchecked Sendable {
        private let lock = NSLock()
        private var texts: [String: String] = [:]
        private var first: [String: ContinuousClock.Instant] = [:]
        func add(_ note: TokenNote) {
            lock.withLock {
                if first[note.requestID] == nil { first[note.requestID] = .now }
                texts[note.requestID, default: ""] += note.text
            }
        }
        /// The reply, and when its first piece arrived.
        func take(_ id: String) -> (text: String, first: ContinuousClock.Instant?) {
            lock.withLock { (texts.removeValue(forKey: id) ?? "", first.removeValue(forKey: id)) }
        }
    }

    struct Helper {
        var process: ServerProcess
        var connection: JSONRPCConnection
        var pieces = Pieces()

        static func start(saving folder: URL?, context: Int = 8192, projector: Bool = false) async throws -> Helper {
            var environment = ProcessInfo.processInfo.environment
            environment["BISMUTH_ENGINE_DEBUG"] = "1"
            // The same guess count in every run, so that they batch alike.
            if drafting { environment["BISMUTH_ENGINE_MTP"] = "4" }
            let process = try ServerProcess(executable: LiveEngineTests.engineURL().path, arguments: [], environment: environment,
                                            currentDirectory: URL(fileURLWithPath: "/"), processGroup: true)
            if let folder { LiveSavedChatTests.saving.withLock { $0[folder.path, default: []].append(process) } }
            let connection = JSONRPCConnection(channel: process, requestTimeout: .seconds(600))
            let helper = Helper(process: process, connection: connection)
            let pieces = helper.pieces
            await connection.onNotification { method, params in
                guard method == EngineMethod.token, let params, let data = try? JSONEncoder().encode(params),
                      let note = try? JSONDecoder().decode(TokenNote.self, from: data) else { return }
                pieces.add(note)
            }
            await connection.start()
            do {
                let mtpParams = dflash.isEmpty && !mtp.isEmpty ? MTPParams(path: mtp == "1" ? nil : mtp) : nil
                let loaded: LoadResult = try await helper.call(EngineMethod.load, LoadParams(
                    path: path, contextLength: context, kvCache: cache, gpuLayers: -1,
                    projectorPath: projector ? Self.projectorPath : nil, mtp: mtpParams,
                    dflash: dflash.isEmpty ? nil : DFlashParams(path: dflash),
                    savedChats: folder.map { SavedChatsParams(folder: $0.path, limitBytes: 5_000_000_000) }))
                if mtpParams != nil { try #require(loaded.mtpActive == true) }
                if !dflash.isEmpty { try #require(loaded.dflashActive == true, "\(loaded.dflashFailure ?? "")") }
            } catch {
                print(process.stderrTail)
                await helper.stop()
                throw error
            }
            return helper
        }

        private static var projectorPath: String { LiveSavedChatTests.projector }

        func ask(_ messages: [WireMessage], chat: UUID?, tools: [ToolSpec]? = nil, readAhead: Bool = false,
                 length: Int = 40) async throws -> Reply {
            let id = UUID().uuidString
            var sampling = LiveMTPTests.seeded(readAhead ? 1 : length, temperature: 0)
            sampling.ignoreEOS = true
            let sent = ContinuousClock.now
            do {
                let result: GenerateResult = try await call(EngineMethod.generate, GenerateParams(
                    requestID: id, messages: messages, sampling: sampling, thinking: false, tools: tools,
                    prefillOnly: readAhead ? true : nil, chatID: chat))
                let reply = pieces.take(id)
                return Reply(text: reply.text, result: result,
                             firstWordMs: reply.first.map { sent.duration(to: $0).seconds * 1000 } ?? 0)
            } catch {
                print(process.stderrTail)
                throw error
            }
        }

        func send(_ method: String, _ params: (some Encodable & Sendable)?) async throws {
            let _: JSONValue = try await call(method, params)
        }

        private func call<R: Decodable>(_ method: String, _ params: (some Encodable & Sendable)?) async throws -> R {
            let encoded = try params.map { try #require(JSONValue.parse(JSONEncoder().encode($0))) }
            let value = try await connection.request(method, encoded, timeout: .seconds(600))
            return try JSONDecoder().decode(R.self, from: JSONEncoder().encode(value))
        }

        func stop() async {
            // The helper's own times: copying, writing, looking for a save and putting it back.
            for line in process.stderrTail.split(separator: "\n") where line.contains("saved chats") {
                print("LIVE_SAVED \(line)")
            }
            await process.stop(grace: .seconds(2))
            await connection.close()
            // The model's pages count as in use for a moment after the helper is gone; the next load waits until they don't.
            for _ in 0..<60 where Self.freePercent < 60 { try? await Task.sleep(for: .milliseconds(500)) }
        }

        private static var freePercent: Int32 {
            var level: Int32 = 100
            var size = MemoryLayout<Int32>.size
            sysctlbyname("kern.memorystatus_level", &level, &size, nil, 0)
            return level
        }
    }
}
