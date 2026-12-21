import Testing
import Foundation
@testable import BismuthCore

@Suite struct ContextMarksTests {
    @Test func marksFireOnce() {
        var marks = ContextMarks()
        #expect(marks.crossed(percent: 70) == 70)
        #expect(marks.crossed(percent: 72) == nil)
        #expect(marks.crossed(percent: 86) == 85)
        #expect(marks.crossed(percent: 99) == 95)
        #expect(marks.crossed(percent: 99) == nil)
    }

    @Test func belowTheFirstMarkIsNil() {
        var marks = ContextMarks()
        #expect(marks.crossed(percent: 69) == nil)
        #expect(marks.crossed(percent: nil) == nil)
        #expect(marks.fired.isEmpty)
    }

    @Test func jumpFiresHighestOnly() {
        var marks = ContextMarks()
        #expect(marks.crossed(percent: 60) == nil)
        #expect(marks.crossed(percent: 90) == 85)
        #expect(marks.fired == [70, 85])
        #expect(marks.crossed(percent: 95) == 95)
    }

    @Test func resetStartsAgain() {
        var marks = ContextMarks()
        _ = marks.crossed(percent: 99)
        #expect(marks.crossed(percent: 99) == nil)
        marks.reset()
        #expect(marks == ContextMarks())
        #expect(marks.crossed(percent: 71) == 70)
    }

    @Test func noteText() {
        #expect(ContextMarks.note(mark: 85) == "[Bismuth: context 85% full; older steps will be compacted at 100%.]\n")
    }

    @Test func noteLengthCountsTheNoteAndItsBreak() {
        let note = ContextMarks.note(mark: 70)
        #expect(ContextMarks.noteLength(in: note + "body") == note.count)
        #expect(ContextMarks.noteLength(in: note) == note.count)
        #expect(ContextMarks.noteLength(in: "body") == 0)
        #expect(ContextMarks.noteLength(in: "[Bismuth: context x% full; older steps will be compacted at 100%.]\nbody") == 0)
        #expect(ContextMarks.noteLength(in: "body " + note) == 0)
    }

    @Test func factLengthIgnoresTheNote() {
        let note = ContextMarks.note(mark: 70)
        #expect(TaskFacts.contentLength(note + "body") == 4)
        #expect(TaskFacts.contentLength(note + LoopGuard.note(step: 2) + "\nbody") == 4)
        #expect(TaskFacts.contentLength(note + RepeatRead.note(step: 2) + "\nbody") == 4)
    }

    @Test func skipCarryingTheMarkNoteIsNoFact() {
        let skipped = ContextMarks.note(mark: 85) + LoopGuard.skipNote(steps: [1, 2])
        let blocks: [ChatBlock] = [
            .tool(id: "t1", record: ToolBlockRecord(call: ToolCall(id: "c1", name: "read_file", arguments: ["path": .string("/p")]),
                                                    status: .done, result: "ok")),
            .tool(id: "t2", record: ToolBlockRecord(call: ToolCall(id: "c2", name: "read_file", arguments: ["path": .string("/p")]),
                                                    status: .done, result: skipped)),
        ]
        #expect(TaskFacts.facts(from: blocks, covering: nil).count == 1)
    }

    private func tool(_ id: String, name: String = "read_file", result: String, status: ToolStatus = .done) -> ChatBlock {
        .tool(id: id, record: ToolBlockRecord(call: ToolCall(id: "call-\(id)", name: name, arguments: ["path": .string("/a")]),
                                              status: status, result: result))
    }

    @Test func withoutNoteStripsOnlyALeadingNote() {
        let note = ContextMarks.note(mark: 95)
        #expect(ContextMarks.withoutNote(note + "body") == "body")
        #expect(ContextMarks.withoutNote("body") == "body")
        #expect(ContextMarks.withoutNote("body " + note) == "body " + note)
    }

    @Test func afterACompactionAKeptStepGoesWithoutTheNote() {
        let note = ContextMarks.note(mark: 85)
        var log = ChatLog(blocks: [.user(id: "u1", text: "go"), tool("k2", result: "old"), tool("k3", result: note + "kept")])
        #expect(log.wireMessages(systemPrompt: "").filter { $0.role == "tool" }.last?.content == note + "kept")
        _ = log.appendCompaction(CompactionRecord(summary: "S", summarySkipped: false, covered: [BlockRange(first: "k2", last: "k2")],
                                                  clipped: [], coveredSteps: 1, trigger: .auto, modelName: "m",
                                                  at: Date(timeIntervalSince1970: 0)))
        let wire = log.wireMessages(systemPrompt: "")
        #expect(wire.filter { $0.role == "tool" }.map(\.content) == ["kept"])
        // The stored text is unchanged.
        if case .tool(_, let record) = log.blocks[2] { #expect(record.result == note + "kept") }
        // A result stored after the compaction keeps its note.
        let fresh = log.appendToolCall(ToolCall(id: "call-k5", name: "read_file", arguments: ["path": .string("/b")]))
        log.updateTool(fresh) { $0.status = .done; $0.result = note + "fresh" }
        #expect(log.wireMessages(systemPrompt: "").filter { $0.role == "tool" }.map(\.content) == ["kept", note + "fresh"])
    }

    @Test func theSummaryTranscriptHasNoNote() throws {
        let blocks: [ChatBlock] = [.user(id: "u1", text: "go"), tool("k2", result: ContextMarks.note(mark: 70) + "body")]
        let text = try #require(SummaryRequest.transcriptChunks(blocks: blocks, coveredIDs: ["u1", "k2"], contextLength: 8_192).first)
        #expect(text.contains("ok:\nbody"))
        #expect(!text.contains("[Bismuth: context"))
    }

    @Test func recallOutputHasNoNote() {
        let blocks: [ChatBlock] = [.user(id: "u1", text: "go"), tool("k2", result: ContextMarks.note(mark: 70) + "needle body")]
        let found = Recall.run(["query": .string("needle")], blocks: blocks, contextLength: 8_192)
        #expect(found.text.contains("needle body"))
        #expect(!found.text.contains("[Bismuth: context"))
        let step = Recall.run(["step": .number(1)], blocks: blocks, contextLength: 8_192)
        #expect(step.text.contains("needle body"))
        #expect(!step.text.contains("[Bismuth: context"))
    }

    @Test func toolsInUseIgnoresTheNote() {
        let note = ContextMarks.note(mark: 70)
        let blocks: [ChatBlock] = [tool("k1", name: MCPToolsInUse.findTools, result: note + "fs_read (fs): reads\n  parameters: x"),
                                   tool("k2", name: MCPToolsInUse.findTools, result: note + "No tools matched \"zzz\". Servers: fs.")]
        #expect(MCPToolsInUse.names(blocks) == ["fs_read"])
    }

    @Test func unknownToolCarryingTheNoteIsNoFact() {
        let blocks: [ChatBlock] = [tool("k1", name: "nope", result: ContextMarks.note(mark: 70) + ChatLog.noSuchToolPrefix + "nope.",
                                        status: .failed)]
        #expect(TaskFacts.facts(from: blocks, covering: nil).isEmpty)
    }
}
