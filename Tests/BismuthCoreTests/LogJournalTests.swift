import Foundation
import Testing
@testable import BismuthCore

struct LogJournalTests {
    private func reply(_ log: inout ChatLog, _ pieces: [String]) {
        log.beginReply(modelName: "m")
        for piece in pieces { log.applyPiece(piece) }
        log.finishReply(nil)
    }

    private static let call = ToolCall(id: "c1", name: "read_file", arguments: [:])

    /// The mirrors' form of the same change, mapped by hand.
    private func event(_ change: LogChange) -> RemoteEvent {
        switch change {
        case .appended(let block): .blockAppended(.clipped(StoredBlock(block)))
        case .text(let id, let appended): .textAppended(blockID: id, text: appended)
        case .updated(let block): .blockChanged(.clipped(StoredBlock(block)))
        case .truncated(let after): .blocksTruncated(after: after)
        case .removed(let id): .blockRemoved(id)
        }
    }

    /// Runs each step of a chat's life on one log with journaling on, checking both mirrors after every step.
    private func runScript(_ check: (inout ChatLog, String) -> Void) {
        var log = ChatLog()
        log.journaling = true
        func step(_ name: String, _ body: (inout ChatLog) -> Void) {
            body(&log)
            check(&log, name)
        }
        var userID = ""
        var toolID = ""
        step("user message") { userID = $0.appendUser("hi") }
        step("thinking and text reply") { reply(&$0, ["<think>hm", "m</think>", "Hel", "lo"]) }
        step("late think tag") { reply(&$0, ["abc", "</think>def"]) }
        step("tool awaiting approval") {
            toolID = $0.appendToolCall(Self.call)
            $0.updateTool(toolID) { $0.status = .awaitingApproval }
        }
        step("tool running") { $0.updateTool(toolID) { $0.status = .running } }
        step("tool done") {
            let long = (1...30).map { "line \($0)" }.joined(separator: "\n")
            $0.updateTool(toolID) { $0.status = .done; $0.result = long }
        }
        step("notice") { $0.appendNotice(.info, "note") }
        step("compaction") {
            _ = $0.appendCompaction(CompactionRecord(
                summary: "s", summarySkipped: false, covered: [BlockRange(first: userID, last: toolID)], clipped: [],
                coveredSteps: 1, trigger: .manual, modelName: "m", at: Date(timeIntervalSince1970: 0)))
        }
        step("replace user text and truncate") {
            $0.replaceUserText(userID, with: "hello")
            $0.truncate(after: userID)
        }
        step("discarded reply") {
            $0.beginReply(modelName: "m")
            $0.applyPiece("Par")
            $0.applyPiece("tial")
            $0.discardReply()
        }
        step("failed reply") {
            $0.beginReply(modelName: "m")
            $0.applyPiece("x")
            $0.failReply("boom")
        }
        step("settle interrupted tools") {
            _ = $0.appendToolCall(Self.call)
            $0.settleInterruptedTools()
        }
        step("image delivery") { $0.recordImageDelivery(canSee: true) }
    }

    @Test func journalOffRecordsNothing() {
        var log = ChatLog()
        log.appendUser("hi")
        reply(&log, ["<think>a</think>", "Hel", "lo"])
        let id = log.appendToolCall(Self.call)
        log.updateTool(id) { $0.status = .done }
        log.truncate(after: "u1")
        log.journaling = true
        #expect(log.drainChanges().isEmpty)
        log.journaling = false
        log.appendUser("again")
        log.journaling = true
        #expect(log.drainChanges().isEmpty)
    }

    @Test func turningJournalingOffClearsIt() {
        var log = ChatLog()
        log.journaling = true
        log.appendUser("hi")
        log.journaling = false
        log.journaling = true
        #expect(log.drainChanges().isEmpty)
    }

    @Test func textChangesAreDeltas() {
        var log = ChatLog()
        log.journaling = true
        log.beginReply(modelName: "m")
        log.applyPiece("Hel")
        log.applyPiece("lo")
        log.finishReply(nil)
        let changes = log.drainChanges()
        var initial = ""
        var deltas = ""
        var appendedCount = 0
        for change in changes {
            switch change {
            case .appended(let block):
                appendedCount += 1
                if case .assistantText(_, let text, _) = block { initial = text }
            case .text(_, let appended): deltas += appended
            default: Issue.record("unexpected change \(change)")
            }
        }
        #expect(appendedCount == 1)
        #expect(initial + deltas == "Hello")
        #expect(!deltas.isEmpty)
        #expect(!changes.contains { if case .updated = $0 { true } else { false } })
        #expect(log.drainChanges().isEmpty)
    }

    @Test func mirrorMatchesAfterEveryMutation() {
        var mirror = LogMirror()
        runScript { log, name in
            for change in log.drainChanges() { mirror.apply(change) }
            #expect(mirror.blocks == log.blocks, "after \(name)")
        }
    }

    @Test func remoteMirrorFollowsEvents() {
        var mirror = RemoteMirror()
        var sawClipped = false
        runScript { log, name in
            for change in log.drainChanges() { mirror.apply(event(change)) }
            #expect(mirror.blocks == log.blocks.map { RemoteBlock.clipped(StoredBlock($0)) }, "after \(name)")
            sawClipped = sawClipped || mirror.blocks.contains { $0.resultClipped }
        }
        #expect(sawClipped)
    }

    @Test func emptyTruncationEmptiesMirror() {
        var mirror = RemoteMirror(blocks: [.init(block: StoredBlock(.user(id: "u1", text: "a")))])
        mirror.apply(.blocksTruncated(after: nil))
        #expect(mirror.blocks.isEmpty)
    }

    @Test func textAppendedGrowsInPlace() {
        var mirror = RemoteMirror(blocks: [
            .init(block: StoredBlock(.user(id: "u1", text: "hi"))),
            .init(block: StoredBlock(.assistantText(id: "a1", text: "", modelName: "m"))),
            .init(block: StoredBlock(.thinking(id: "t1", text: ""))),
        ])
        mirror.apply(.textAppended(blockID: "a1", text: "Hel"))
        mirror.apply(.textAppended(blockID: "a1", text: "lo"))
        mirror.apply(.textAppended(blockID: "t1", text: "hm"))
        mirror.apply(.textAppended(blockID: "u1", text: "ignored"))
        mirror.apply(.textAppended(blockID: "missing", text: "ignored"))
        #expect(mirror.blocks[0].block == .user(id: "u1", text: "hi", images: []))
        #expect(mirror.blocks[1].block == .assistant(id: "a1", text: "Hello", modelName: "m"))
        #expect(mirror.blocks[2].block == .thinking(id: "t1", text: "hm"))
        // A quadratic rebuild of a 1.6 MB block would take tens of seconds; in place it is a fraction of one.
        let start = ContinuousClock.now
        for _ in 0..<200_000 { mirror.apply(.textAppended(blockID: "a1", text: "01234567")) }
        #expect(ContinuousClock.now - start < .seconds(5))
        guard case .assistant(_, let text, _) = mirror.blocks[1].block else { Issue.record("not assistant"); return }
        #expect(text.utf8.count == 5 + 1_600_000)
    }
}
