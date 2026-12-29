import BismuthCore
import Darwin
import Foundation
import Testing
@testable import BismuthEngine

/// How long saved chats take, through real helper processes. Gated and set up as `LiveSavedChatTests` is, with the same
/// variables; run one test per process: `swift build -j 2 --product bismuth-engine && BISMUTH_LIVE=1
/// BISMUTH_TEST_STATE_MODEL=<gguf> swift test -j 2 --no-parallel --filter LiveSavedChatTimings/switchingSaved`.
/// `BISMUTH_TIME_TOKENS` sets the size of the chats. Numbers are on the `LIVE_TIME` lines, a `summary` at the end of each
/// case. Times are only printed: what is checked is that replies did restore, and saves were made.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1")) struct LiveSavedChatTimings {
    private typealias Chats = LiveSavedChatTests
    private typealias Helper = LiveSavedChatTests.Helper
    private typealias Reply = LiveSavedChatTests.Reply

    @Test(.enabled(if: !Chats.path.isEmpty)) func switchingSaved() async throws {
        try await switching(tokens: Self.tokens(4000), saving: true)
    }

    /// The same without saving. It goes back once: every return reads the whole chat again, as after the restart.
    @Test(.enabled(if: !Chats.path.isEmpty)) func switchingUnsaved() async throws {
        try await switching(tokens: Self.tokens(4000), saving: false)
    }

    /// Chats A and B with the same instructions, back and forth; then A after a restart of the helper, and a new chat.
    private func switching(tokens: Int, saving: Bool) async throws {
        let folder = Chats.temporary()
        defer { Chats.remove(folder) }
        let label = "switching tokens=\(tokens) saving=\(saving ? "on" : "off")"
        let ids = (UUID(), UUID(), UUID())
        var a = Self.chat(1000, tokens: tokens), b = Self.chat(5000, tokens: tokens)
        var times: [String] = []

        /// One turn, and the chat grown by it.
        func turn(_ step: String, _ helper: Helper, _ messages: inout [WireMessage], chat: UUID, restores: Bool) async throws {
            let reply = try await helper.ask(messages, chat: chat)
            Self.line("\(label) \(step)", reply)
            times.append("\(step)=\(Int(reply.firstWordMs))")
            if saving, restores { #expect((reply.result.restoredTokens ?? 0) > 0, "\(step)") }
            messages += [WireMessage(role: "assistant", content: reply.text), Chats.user("And the three after those?")]
        }

        let context = Self.context(tokens)
        var helper = try await Helper.start(saving: saving ? folder : nil, context: context)
        try await turn("firstA", helper, &a, chat: ids.0, restores: false)
        try await turn("firstB", helper, &b, chat: ids.1, restores: false)
        try await turn("backToA1", helper, &a, chat: ids.0, restores: true)
        if saving {
            try await turn("backToB", helper, &b, chat: ids.1, restores: true)
            try await turn("backToA2", helper, &a, chat: ids.0, restores: true)
        }
        try await helper.send(EngineMethod.flush, Optional<Int>.none)
        await helper.stop()

        helper = try await Helper.start(saving: saving ? folder : nil, context: context)
        try await turn("afterRestart", helper, &a, chat: ids.0, restores: true)
        var new = [a[0], Chats.user(Chats.material(9000, lines: 20) + "Copy the last line word for word.")]
        try await turn("newChat", helper, &new, chat: ids.2, restores: true)
        await helper.stop()
        print("LIVE_TIME summary \(label) firstWordMs \(times.joined(separator: " "))")
    }

    /// A 200-token reply after a restore against the same after a normal read, which saving switched off makes.
    @Test(.enabled(if: !Chats.path.isEmpty)) func replySpeed() async throws {
        let folder = Chats.temporary()
        defer { Chats.remove(folder) }
        let tokens = Self.tokens(4000)
        let a = UUID()
        let helper = try await Helper.start(saving: folder, context: Self.context(tokens))
        var messages = Self.chat(1000, tokens: tokens)
        let one = try await helper.ask(messages, chat: a)
        messages += [WireMessage(role: "assistant", content: one.text), Chats.user("Explain the rule for the yards at length.")]
        try await helper.send(EngineMethod.flush, Optional<Int>.none)

        var speeds: (restored: [Double], read: [Double]) = ([], [])
        var texts: Set<String> = []
        for round in 1...2 {
            for restored in [true, false] {
                if !restored { try await helper.send(EngineMethod.saving, SavingParams(on: false)) }
                // Takes the chat out of the model's memory; the flush lets the save it causes finish first.
                _ = try await helper.ask(Self.short, chat: nil, length: 8)
                try await helper.send(EngineMethod.flush, Optional<Int>.none)
                let reply = try await helper.ask(messages, chat: a, length: 200)
                Self.line("replySpeed round=\(round) \(restored ? "restored" : "read")", reply)
                if restored {
                    #expect((reply.result.restoredTokens ?? 0) > 0)
                    speeds.restored.append(reply.result.tokensPerSecond)
                } else {
                    #expect(reply.result.restoredTokens == nil)
                    speeds.read.append(reply.result.tokensPerSecond)
                    try await helper.send(EngineMethod.saving, SavingParams(on: true))
                }
                texts.insert(reply.text)
            }
        }
        await helper.stop()
        let (restored, read) = (speeds.restored.reduce(0, +) / 2, speeds.read.reduce(0, +) / 2)
        print("LIVE_TIME summary replySpeed tokens=\(tokens) restored=\(Self.one(restored)) read=\(Self.one(read)) tok/s "
              + "ratio=\(String(format: "%.3f", restored / read)) differentReplies=\(texts.count)")
    }

    private enum Moment: String, CaseIterable { case noSave, duringCopy, duringWrite }

    /// How much later a short request's first word comes while a save of an 8,000-token chat is under way. The save's files
    /// are removed before each try, so all of it is written: the most a save writes.
    @Test(.enabled(if: !Chats.path.isEmpty)) func requestDuringASave() async throws {
        let folder = Chats.temporary()
        defer { Chats.remove(folder) }
        let tokens = Self.tokens(8000)
        let a = UUID()
        let helper = try await Helper.start(saving: folder, context: Self.context(tokens))
        let messages = Self.chat(1000, tokens: tokens)
        var times: [Moment: [Double]] = [:]
        for attempt in 1...5 {
            for moment in Moment.allCases {
                // Puts the chat in memory, from disk after the first time, and has it saved.
                let back = try await helper.ask(messages, chat: a, length: 8)
                try await helper.send(EngineMethod.flush, Optional<Int>.none)
                #expect(Self.saved(folder, a), "no save: memory may be short")
                var save: Task<Void, Error>?
                var state = ""
                if moment != .noSave {
                    for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.count == 64 {
                        try FileManager.default.removeItem(at: folder.appendingPathComponent(name))
                    }
                    save = Task { try await helper.send(EngineMethod.flush, Optional<Int>.none) }
                    if moment == .duringCopy {
                        // Long enough for the flush to be there first, shorter than the copy.
                        try await Task.sleep(for: .milliseconds(2))
                    } else {
                        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
                        while !Self.writing(folder), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
                    }
                    state = " filesAtSend=\(Self.writing(folder)) finishedAtSend=\(Self.saved(folder, a))"
                }
                let reply = try await helper.ask(Self.short, chat: nil, length: 8)
                try await save?.value
                if moment != .noSave { #expect(Self.saved(folder, a), "nothing was saved") }
                let label = "requestDuringASave try=\(attempt) \(moment.rawValue)\(state)"
                Self.line("\(label) chatRestored=\(back.result.restoredTokens ?? 0)", reply)
                times[moment, default: []].append(reply.firstWordMs)
            }
        }
        await helper.stop()
        let medians = times.mapValues { $0.sorted()[$0.count / 2] }
        let none = medians[.noSave] ?? 0
        print("LIVE_TIME summary requestDuringASave tokens=\(tokens) medianFirstWordMs "
              + Moment.allCases.map { "\($0.rawValue)=\(Int(medians[$0] ?? 0))" }.joined(separator: " ")
              + " laterDuringCopy=\(Int((medians[.duringCopy] ?? 0) - none))"
              + " laterDuringWrite=\(Int((medians[.duringWrite] ?? 0) - none))")
    }

    /// Five turns of a growing chat, each saved at once: the helper's memory during the save, and what it wrote.
    @Test(.enabled(if: !Chats.path.isEmpty)) func memoryAndBytes() async throws {
        let folder = Chats.temporary()
        defer { Chats.remove(folder) }
        let tokens = Self.tokens(8000)
        let a = UUID()
        let helper = try await Helper.start(saving: folder, context: Self.context(tokens))
        let pid = helper.process.processIdentifier
        var messages = Self.chat(1000, tokens: tokens)
        var extra: [Int] = [], written: [Int] = []
        for turn in 1...5 {
            let start = Self.usage(pid)
            let reply = try await helper.ask(messages, chat: a)
            let before = Self.usage(pid).ri_phys_footprint
            let sampler = Task.detached {
                var highest: UInt64 = 0
                repeat {
                    highest = max(highest, Self.usage(pid).ri_phys_footprint)
                    try? await Task.sleep(for: .milliseconds(5))
                } while !Task.isCancelled
                return highest
            }
            try await helper.send(EngineMethod.flush, Optional<Int>.none)
            sampler.cancel()
            let peak = await sampler.value
            // Writes are counted as they reach the disk.
            sync()
            try await Task.sleep(for: .seconds(2))
            let end = Self.usage(pid)
            extra.append(Self.megabytes(peak) - Self.megabytes(before))
            written.append(Self.megabytes(end.ri_diskio_byteswritten - start.ri_diskio_byteswritten))
            #expect(Self.saved(folder, a), "no save: memory may be short")
            Self.line("memoryAndBytes turn=\(turn) footprintMB before=\(Self.megabytes(before)) peak=\(Self.megabytes(peak)) "
                      + "writtenMB=\(written[turn - 1]) logicalMB=\(Self.megabytes(end.ri_logical_writes - start.ri_logical_writes)) "
                      + "onDiskMB=\(Chats.bytes(folder) / 1_000_000)", reply)
            // About 500 tokens more, so that a piece or two are new each time.
            messages += [WireMessage(role: "assistant", content: reply.text),
                         Chats.user(Chats.material(20_000 + turn * 100, lines: 14) + "And the three after those?")]
        }
        await helper.stop()
        print("LIVE_TIME summary memoryAndBytes tokens=\(tokens) extraFootprintMB=\(extra) writtenMB=\(written) "
              + "onDiskMB=\(Chats.bytes(folder) / 1_000_000)")
    }

    // MARK: - Chats and numbers

    private static func tokens(_ usual: Int) -> Int { Int(LiveMTPTests.variable("BISMUTH_TIME_TOKENS")) ?? usual }

    private static func context(_ tokens: Int) -> Int { tokens + 4096 }

    /// Instructions of about 1,900 tokens, the same in every chat, and a first message that fills up to `tokens`: a line of
    /// the material is about 37.
    private static func chat(_ from: Int, tokens: Int) -> [WireMessage] {
        [Chats.instructions,
         Chats.user(Chats.material(from, lines: max(10, (tokens - 1900) / 37)) + "Copy the first three lines word for word.")]
    }

    private static var short: [WireMessage] { [Chats.user("Which is larger, 3 or 4?")] }

    private static func one(_ value: Double) -> String { String(format: "%.1f", value) }

    private static func line(_ label: String, _ reply: Reply) {
        let r = reply.result
        print("LIVE_TIME \(label) firstWordMs=\(Int(reply.firstWordMs)) engineMs=\(Int(r.timeToFirstTokenMs)) "
              + "prompt=\(r.promptTokens) restored=\(r.restoredTokens ?? 0) cached=\(r.cachedPromptTokens ?? 0) "
              + "generated=\(r.generatedTokens) tok/s=\(one(r.tokensPerSecond)) drafted=\(r.draftedTokens ?? 0) "
              + "accepted=\(r.acceptedTokens ?? 0) text=\(String(reply.text.prefix(40)).debugDescription)")
    }

    /// Whether the chat's index is there: the last thing a save writes.
    private static func saved(_ folder: URL, _ chat: UUID) -> Bool {
        Chats.files(folder).contains { $0.hasSuffix("\(chat.uuidString).chat") }
    }

    /// Whether any file of a key is there.
    private static func writing(_ folder: URL) -> Bool { Chats.files(folder).contains { $0.contains("/") } }

    private static func megabytes(_ bytes: UInt64) -> Int { Int(bytes / 1_000_000) }

    private static func usage(_ pid: Int32) -> rusage_info_v4 {
        var info = rusage_info_v4()
        _ = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return info
    }
}
