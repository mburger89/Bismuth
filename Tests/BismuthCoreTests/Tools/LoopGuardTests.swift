import Foundation
import Testing
@testable import BismuthCore

@Suite struct LoopGuardTests {
    private func key(_ name: String = "t", _ args: [String: JSONValue] = [:], id: String = "c") -> LoopGuard.Key {
        LoopGuard.key(ToolCall(id: id, name: name, arguments: args))
    }

    @Test func noteWording() {
        #expect(LoopGuard.note(step: 4) == "[Bismuth: this exact call already ran at step 4 with the same result.]")
    }

    @Test func skipNoteWording() {
        #expect(LoopGuard.skipNote(steps: [2, 5])
                == "[Bismuth: skipped \u{2014} this exact call already ran 2 times with the same result (steps 2, 5). Its result is above.]")
    }

    @Test func keyIgnoresArgumentOrderAndCallID() {
        let one = key("t", ["a": .number(1), "b": .string("x")], id: "1")
        let two = key("t", ["b": .string("x"), "a": .number(1)], id: "2")
        #expect(one == two)
        #expect(one != key("t", ["a": .number(1), "b": .string("y")]))
    }

    @Test func secondNotesThirdSkipsFourthPauses() {
        var guardian = LoopGuard()
        let k = key()
        #expect(guardian.decide(k) == .run)
        #expect(guardian.ran(k, result: "r", step: 1) == .none)
        #expect(guardian.ran(k, result: "r", step: 3) == .note(step: 1))
        #expect(guardian.decide(k) == .skip(steps: [1, 3]))
        #expect(guardian.skipped(k, step: 5) == .none)
        #expect(guardian.decide(k) == .skipAndPause(steps: [1, 3]))
        #expect(guardian.skipped(k, step: 6) == .pause)
        #expect(guardian.decide(k) == .skipAndPause(steps: [1, 3]))
    }

    @Test func notesAreLeftOutWhenComparing() {
        var guardian = LoopGuard()
        let k = key()
        #expect(guardian.ran(k, result: "body", step: 1) == .none)
        #expect(guardian.ran(k, result: RepeatRead.note(step: 1) + "\nbody", step: 2) == .note(step: 1))
        var other = LoopGuard()
        #expect(other.ran(k, result: "body", step: 1) == .none)
        #expect(other.ran(k, result: LoopGuard.note(step: 1) + "\nbody", step: 2) == .note(step: 1))
        #expect(LoopGuard.comparable(LoopGuard.note(step: 9) + "\nbody") == "body")
        #expect(LoopGuard.comparable("body") == "body")
    }

    @Test func noteLengthCounts() {
        let note = LoopGuard.note(step: 3)
        #expect(LoopGuard.noteLength(in: note + "\nbody") == note.count + 1)
        #expect(LoopGuard.noteLength(in: "x" + note + "\nbody") == 0)
        #expect(LoopGuard.noteLength(in: "") == 0)
    }

    @Test func factSizeLeavesOutTheLoopNote() {
        #expect(TaskFacts.contentLength(LoopGuard.note(step: 2) + "\nbody") == 4)
    }

    @Test func twoCallCyclePausesOnTheThirdRound() {
        var guardian = LoopGuard()
        let a = key("a"), b = key("b")
        #expect(guardian.ran(a, result: "ra", step: 1) == .none)
        #expect(guardian.ran(b, result: "rb", step: 2) == .none)
        #expect(guardian.ran(a, result: "ra", step: 3) == .note(step: 1))
        #expect(guardian.ran(b, result: "rb", step: 4) == .note(step: 2))
        guard case .skip = guardian.decide(a) else { Issue.record("A5 not skipped"); return }
        #expect(guardian.skipped(a, step: 5) == .none)
        guard case .skip = guardian.decide(b) else { Issue.record("B6 not skipped"); return }
        #expect(guardian.skipped(b, step: 6) == .pause)
    }

    @Test func alternatingResultsCycleNotesThenPauses() {
        var guardian = LoopGuard()
        let k = key()
        let results = ["x", "y", "x", "y", "x", "y", "x", "y"]
        var outcomes: [LoopGuard.Outcome] = []
        for (index, result) in results.enumerated() {
            outcomes.append(guardian.ran(k, result: result, step: index + 1))
        }
        #expect(outcomes == [.none, .none, .none, .note(step: 2), .none, .pause, .none, .pause])
    }

    @Test func oneCallRepeatingIsNotAlsoACycle() {
        var guardian = LoopGuard()
        let a = key()
        #expect(guardian.ran(a, result: "r", step: 1) == .none)
        #expect(guardian.ran(a, result: "r", step: 2) == .note(step: 1))
        #expect(guardian.decide(a) == .skip(steps: [1, 2]))
        #expect(guardian.skipped(a, step: 3) == .none)
        #expect(guardian.decide(a) == .skipAndPause(steps: [1, 2]))
        #expect(guardian.skipped(a, step: 4) == .pause)
    }

    @Test func aNotedCallGetsOneNote() {
        var guardian = LoopGuard()
        let a = key("a"), b = key("b")
        _ = guardian.ran(a, result: "ra", step: 1)
        _ = guardian.ran(b, result: "rb", step: 2)
        _ = guardian.ran(a, result: "ra", step: 3)
        let outcome = guardian.ran(b, result: "rb", step: 4)
        #expect(outcome == .note(step: 2))
    }

    @Test func changedResultRestartsTheStreak() {
        var guardian = LoopGuard()
        let k = key()
        #expect(guardian.ran(k, result: "r1", step: 1) == .none)
        #expect(guardian.ran(k, result: "r2", step: 2) == .none)
        #expect(guardian.ran(k, result: "r2", step: 3) == .note(step: 2))
        #expect(guardian.decide(k) == .skip(steps: [2, 3]))
    }

    /// Drives one call the way the session does: decide, then run or skip it.
    private func step(_ guardian: inout LoopGuard, _ key: LoopGuard.Key, _ result: String, _ number: Int) -> LoopGuard.Outcome {
        switch guardian.decide(key) {
        case .run: return guardian.ran(key, result: result, step: number)
        case .skip, .skipAndPause: return guardian.skipped(key, step: number)
        }
    }

    @Test func threeCallCycleNotesThenPauses() {
        var guardian = LoopGuard()
        let keys = ["a", "b", "c"].map { key($0) }
        var outcomes: [LoopGuard.Outcome] = []
        for number in 1...9 { outcomes.append(step(&guardian, keys[(number - 1) % 3], "r\((number - 1) % 3)", number)) }
        #expect(outcomes == [.none, .none, .none, .note(step: 1), .note(step: 2), .note(step: 3), .none, .none, .pause])
    }

    @Test func fourCallCycleNotesThenPauses() {
        var guardian = LoopGuard()
        let keys = ["a", "b", "c", "d"].map { key($0) }
        var outcomes: [LoopGuard.Outcome] = []
        for number in 1...12 { outcomes.append(step(&guardian, keys[(number - 1) % 4], "r\((number - 1) % 4)", number)) }
        #expect(outcomes[0..<4].allSatisfy { $0 == .none })
        #expect(Array(outcomes[4..<8]) == [.note(step: 1), .note(step: 2), .note(step: 3), .note(step: 4)])
        #expect(Array(outcomes[8..<11]) == [.none, .none, .none])
        #expect(outcomes[11] == .pause)
    }

    @Test func aSkippedCallInACycleCarriesItsResult() {
        var guardian = LoopGuard()
        let a = key("a"), b = key("b")
        _ = guardian.ran(a, result: "ra", step: 1)
        _ = guardian.ran(b, result: "rb", step: 2)
        _ = guardian.ran(a, result: "ra", step: 3)
        _ = guardian.ran(b, result: "rb", step: 4)
        #expect(guardian.skipped(a, step: 5) == .none)
        // B6 matches the signatures the skipped A5 stands for, so the cycle reaches 4 here.
        #expect(guardian.ran(b, result: "rb", step: 6) == .pause)
    }

    @Test func historyStaysShortOverALongReply() {
        var guardian = LoopGuard()
        for number in 1...200 { _ = guardian.ran(key("t\(number)"), result: "r\(number)", step: number) }
        #expect(Mirror(reflecting: guardian).children.first { $0.label == "history" }.map { ($0.value as? [Any])?.count } == 4)
    }

    @Test func differentPicturesAreDifferentResults() {
        var guardian = LoopGuard()
        let k = key("screenshot")
        #expect(guardian.ran(k, result: "", image: "aa", step: 1) == .none)
        #expect(guardian.ran(k, result: "", image: "bb", step: 3) == .none)
        #expect(guardian.decide(k) == .run)
        #expect(guardian.ran(k, result: "", image: "bb", step: 5) == .note(step: 3))
        #expect(guardian.decide(k) == .skip(steps: [3, 5]))
    }

    @Test func aSkipHasTheStatusOfTheRunsItStandsFor() {
        var guardian = LoopGuard()
        let k = key()
        _ = guardian.ran(k, result: "boom", status: .failed, step: 1)
        _ = guardian.ran(k, result: "boom", status: .failed, step: 2)
        #expect(guardian.skipStatus(k) == .failed)
        var fine = LoopGuard()
        _ = fine.ran(k, result: "r", step: 1)
        _ = fine.ran(k, result: "r", step: 2)
        #expect(fine.skipStatus(k) == .done)
    }

    @Test func skipNoteIsRecognised() {
        #expect(LoopGuard.isSkipNote(LoopGuard.skipNote(steps: [2, 5])))
        #expect(!LoopGuard.isSkipNote(LoopGuard.note(step: 2) + "\nbody"))
        #expect(!LoopGuard.isSkipNote("ok"))
        #expect(!LoopGuard.isSkipNote(LoopGuard.skipNote(steps: [2, 5]) + "\nmore"))
    }

    @Test func aChangeRestartsOtherCallsStreaks() {
        var guardian = LoopGuard()
        let tests = key("run_tests"), edit = key("edit")
        _ = guardian.ran(tests, result: "fail", step: 1)
        _ = guardian.ran(tests, result: "fail", step: 3)
        guardian.changed(except: edit)
        #expect(guardian.decide(tests) == .run)
        #expect(guardian.ran(tests, result: "fail", step: 5) == .none)
        // The changing call's own streak stays.
        _ = guardian.ran(edit, result: "e", step: 6)
        _ = guardian.ran(edit, result: "e", step: 7)
        guardian.changed(except: edit)
        #expect(guardian.decide(edit) == .skip(steps: [6, 7]))
    }

    @Test func factsLeaveSkippedCallsOut() {
        let skip = LoopGuard.skipNote(steps: [1, 2])
        func block(_ id: String, _ status: ToolStatus, _ result: String) -> ChatBlock {
            .tool(id: id, record: ToolBlockRecord(call: ToolCall(id: "c" + id, name: "read_file", arguments: ["path": .string("/p")]),
                                                  status: status, result: result))
        }
        let blocks = [block("a", .done, "body"), block("b", .done, "body"), block("c", .done, skip), block("d", .failed, skip)]
        #expect(TaskFacts.facts(from: blocks, covering: nil).map(\.step) == [1, 2])
    }
}
