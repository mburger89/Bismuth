@testable import BismuthCore
import Foundation
import Testing

@Suite struct CompactionPlannerTests {
    private func tool(_ id: String, chars: Int, name: String = "read_file", path: String = "/a") -> ChatBlock {
        .tool(id: id, record: ToolBlockRecord(call: ToolCall(id: "call-\(id)", name: name, arguments: ["path": .string(path)]),
                                              status: .done, result: String(repeating: "x", count: chars)))
    }

    /// `count` units (a short assistant text and one tool call with a result of `chars`) with ids counting up from `first`.
    private func units(from first: Int, count: Int, chars: Int) -> [ChatBlock] {
        (0..<count).flatMap { i -> [ChatBlock] in
            let n = first + i * 2
            return [.assistantText(id: "a\(n)", text: "step \(i)", modelName: "m"), tool("k\(n + 1)", chars: chars)]
        }
    }

    /// `u1 a2 k3 u4`, then ten units (a5 k6 ... a23 k24) with 1,400-token results.
    private func fixture(chars: Int = 5_600) -> [ChatBlock] {
        [.user(id: "u1", text: "start"), .assistantText(id: "a2", text: "first", modelName: "m"), tool("k3", chars: chars),
         .user(id: "u4", text: "the request")] + units(from: 5, count: 10, chars: chars)
    }

    private func record(_ plan: CompactionPlan, summary: String = "Summary text.") -> CompactionRecord {
        CompactionRecord(summary: summary, summarySkipped: false, covered: plan.covered, clipped: plan.clipped,
                         coveredSteps: plan.coveredSteps, trigger: .auto, modelName: "m", at: Date(timeIntervalSince1970: 0))
    }

    /// The real repro: a model that sends "\n" after every call (Nemotron). The empty reply must not be the newest unit.
    @Test func whitespaceOnlyRepliesAreNotUnits() throws {
        var blocks: [ChatBlock] = [.user(id: "u1", text: "read the files")]
        for i in 0..<5 {
            blocks.append(.thinking(id: "t\(i)", text: "next file"))
            blocks.append(tool("k\(i)", chars: 5_600))
            blocks.append(.assistantText(id: "w\(i)", text: "\n", modelName: "m"))
        }
        let plan = try #require(CompactionPlanner.plan(blocks: blocks, contextLength: 8_192))
        #expect(plan.coveredSteps == 4)
        #expect(plan.coveredIDs.contains("k0") && plan.coveredIDs.contains("k3"))
        #expect(plan.tailIDs.contains("k4"))
        #expect(plan.clipped.isEmpty)
        // Without the empty replies the plan is the same.
        let bare = blocks.filter { if case .assistantText = $0 { false } else { true } }
        #expect(CompactionPlanner.plan(blocks: bare, contextLength: 8_192)?.coveredSteps == 4)
    }

    @Test func numbersFromTheContextLength() {
        #expect(CompactionPlanner.tailBudgetTokens(contextLength: 8_192) == 1_638)
        #expect(CompactionPlanner.summaryCapTokens(contextLength: 8_192) == 800)
        #expect(CompactionPlanner.summaryCapTokens(contextLength: 4_096) == 409)
        #expect(CompactionPlanner.clippedResultChars == 1_200)
        #expect(CompactionPlanner.clipNotice(step: 7) == "[Clipped — recall step 7 for the full text.]")
    }

    @Test func planCoversBeforeRequestAndMiddleSteps() throws {
        let plan = try #require(CompactionPlanner.plan(blocks: fixture(), contextLength: 8_192))
        #expect(plan.requestID == "u4")
        #expect(plan.covered == [BlockRange(first: "u1", last: "k3"), BlockRange(first: "a5", last: "k22")])
        #expect(plan.tailIDs == ["a23", "k24"])
        #expect(plan.clipped.isEmpty)
        #expect(plan.coveredIDs.first == "u1")
        #expect(plan.coveredIDs.count == 3 + 18)
        #expect(plan.coveredSteps == 1 + 9)
    }

    @Test func planClipsOlderTailResults() throws {
        let blocks = [ChatBlock.user(id: "u1", text: "go")] + units(from: 2, count: 10, chars: 2_000)
        let plan = try #require(CompactionPlanner.plan(blocks: blocks, contextLength: 8_192))
        // Counted like the prompt estimate (115%, 24 a call): the newest step ~622 tokens, each clipped older one ~406.
        #expect(plan.tailIDs == ["a16", "k17", "a18", "k19", "a20", "k21"])
        #expect(plan.clipped == ["k17", "k19"])
        #expect(plan.covered == [BlockRange(first: "a2", last: "k15")])
    }

    @Test func shortOlderResultsAreNotClipped() throws {
        let blocks = [ChatBlock.user(id: "u1", text: "go")] + units(from: 2, count: 10, chars: 800)
        let plan = try #require(CompactionPlanner.plan(blocks: blocks, contextLength: 8_192))
        #expect(plan.tailIDs.count > 2)
        #expect(plan.clipped.isEmpty)
    }

    @Test func callAndResultNeverSplit() throws {
        // One reply with text and two calls, then a newer unit; the tail budget at 2,000 tokens is 400.
        // The second call is a unit of its own, so the narrow plan keeps it out of the covered text-and-call unit.
        let blocks: [ChatBlock] = [.user(id: "u1", text: "go"), .assistantText(id: "a2", text: "two calls", modelName: "m"),
                                   tool("k3", chars: 800), tool("k4", chars: 800)] + units(from: 5, count: 1, chars: 800)
        let narrow = try #require(CompactionPlanner.plan(blocks: blocks, contextLength: 2_000))
        #expect(narrow.tailIDs == ["a5", "k6"])
        #expect(narrow.coveredIDs == ["a2", "k3", "k4"])   // all three covered: the newest unit alone fills the tail
        let wide = CompactionPlanner.plan(blocks: blocks, contextLength: 8_192)
        #expect(wide == nil)   // all of it fits the tail: nothing to cover
        // Wide enough for the first reply but not for a third unit. A reply's text stays with the first call that follows it
        // (P3-cmp: each call with its result is a unit of its own).
        let more = blocks + units(from: 7, count: 1, chars: 800)
        let plan = try #require(CompactionPlanner.plan(blocks: more, contextLength: 4_096))
        #expect(plan.tailIDs.contains("k3") == plan.tailIDs.contains("a2"))
        #expect(plan.coveredIDs.contains("k3") == plan.coveredIDs.contains("a2"))
    }

    @Test func toolOnlyRepliesAreSeparateUnits() throws {
        // Six replies that are only a call (no text between them), 1,000-token results, at a 2,048 context (tail 409 tokens).
        let blocks = [ChatBlock.user(id: "u1", text: "go")] + (1...6).map { tool("k\($0)", chars: 4_000) }
        let plan = try #require(CompactionPlanner.plan(blocks: blocks, contextLength: 2_048))
        #expect(plan.covered == [BlockRange(first: "k1", last: "k5")])
        #expect(plan.tailIDs == ["k6"])
        #expect(plan.coveredSteps == 5)
    }

    @Test func coveredThinkingIsInCoveredIDsButAKeptTailOneIsNot() throws {
        var blocks: [ChatBlock] = [.user(id: "u1", text: "read the files")]
        for i in 0..<5 {
            blocks.append(.thinking(id: "t\(i)", text: "found word \(i)"))
            blocks.append(tool("k\(i)", chars: 5_600))
        }
        let plan = try #require(CompactionPlanner.plan(blocks: blocks, contextLength: 8_192))
        #expect(plan.coveredIDs.contains("t0") && plan.coveredIDs.contains("t3"))
        #expect(plan.coveredIDs.contains("k0"))
        // The thinking that goes with the kept step stays out, as does the request.
        #expect(!plan.coveredIDs.contains("t4") && !plan.coveredIDs.contains("u1"))
        #expect(plan.coveredIDs == CompactionPlanner.coveredIDs(of: plan.covered, in: blocks).filter { $0 != "u1" }.sorted { id1, id2 in
            blocks.firstIndex { $0.id == id1 }! < blocks.firstIndex { $0.id == id2 }!
        })
    }

    @Test func requestNeverCovered() throws {
        let plan = try #require(CompactionPlanner.plan(blocks: fixture(), contextLength: 8_192))
        #expect(!plan.coveredIDs.contains("u4"))
        #expect(!plan.tailIDs.contains("u4"))
        #expect(!CompactionPlanner.coveredIDs(of: plan.covered, in: fixture()).contains("u4"))
    }

    @Test func nothingToCompactIsNil() {
        let blocks = [ChatBlock.user(id: "u1", text: "go")] + units(from: 2, count: 1, chars: 5_600)
        #expect(CompactionPlanner.plan(blocks: blocks, contextLength: 8_192) == nil)
        #expect(CompactionPlanner.plan(blocks: [], contextLength: 8_192) == nil)
    }

    @Test func sendTimeTailComesBeforeRequest() throws {
        let blocks = [ChatBlock.user(id: "u1", text: "start")] + units(from: 2, count: 3, chars: 5_600)
            + [.user(id: "u8", text: "next request")]
        let plan = try #require(CompactionPlanner.plan(blocks: blocks, contextLength: 8_192))
        #expect(plan.requestID == "u8")
        #expect(plan.tailIDs == ["a6", "k7"])
        #expect(plan.covered == [BlockRange(first: "u1", last: "k5")])
    }

    @Test func laterCompactionCoversOnlyWhatIsNew() throws {
        var log = ChatLog(blocks: fixture())
        let first = try #require(CompactionPlanner.plan(blocks: log.blocks, contextLength: 8_192))
        _ = log.appendCompaction(record(first))
        var blocks = log.blocks
        blocks += units(from: 30, count: 10, chars: 5_600)
        let second = try #require(CompactionPlanner.plan(blocks: blocks, contextLength: 8_192))
        let earlier = Set(first.coveredIDs)
        #expect(second.requestID == "u4")
        #expect(Set(second.coveredIDs).isDisjoint(with: earlier))
        #expect(second.coveredIDs.contains("a23"))   // the earlier tail is now covered
        let all = CompactionPlanner.coveredIDs(of: second.covered, in: blocks)
        #expect(earlier.isSubset(of: all))
        #expect(Set(second.coveredIDs).isSubset(of: all))
        #expect(second.covered == [BlockRange(first: "u1", last: "k3"), BlockRange(first: "a5", last: "k47")])
        #expect(second.coveredSteps == 1 + 9 + 10)
    }

    @Test func postCompactionFitsBudgetAt8K() throws {
        let blocks = fixture(chars: 5_600)
        let plan = try #require(CompactionPlanner.plan(blocks: blocks, contextLength: 8_192))
        let byID = Dictionary(uniqueKeysWithValues: blocks.map { ($0.id, $0) })
        var tail = 0
        for id in plan.tailIDs {
            switch byID[id] {
            case .assistantText(_, let text, _)?: tail += CompactionPlanner.messageTokens(chars: text.count + 20)
            case .tool(_, let record)?: tail += CompactionPlanner.messageTokens(chars: record.result?.count ?? 0)
            default: break
            }
        }
        let fixed = 1_000 + 200 + 800 + 819   // tool list, request, summary, card
        #expect(Double(fixed + tail) <= 0.55 * 8_192)
    }

    @Test func tokenHelpers() {
        #expect(CompactionPlanner.tokens(chars: 0) == 0)
        #expect(CompactionPlanner.tokens(chars: 5) == 2)
        #expect(CompactionPlanner.messageTokens(chars: 5_600) == 1_408)
    }

    @Test func runsOffTheMainActor() async throws {
        let blocks = fixture()
        let plan = await Task.detached { CompactionPlanner.plan(blocks: blocks, contextLength: 8_192) }.value
        #expect(plan?.requestID == "u4")
    }

    // MARK: - P14 (G): the tail at 20% by the estimate, the prompt after under 55%

    /// The tail's cost the way `PromptEstimate` counts the wire messages it becomes.
    private func estimatedTail(_ plan: CompactionPlan, in blocks: [ChatBlock]) -> Int {
        let byID = Dictionary(uniqueKeysWithValues: blocks.map { ($0.id, $0) })
        var total = 0
        var assistant = 0
        var calls = 0
        for id in plan.tailIDs {
            switch byID[id] {
            case .assistantText(_, let text, _)?: assistant += text.count
            case .tool(_, let record)?:
                assistant += record.call.name.count + CompactionPlanner.argumentChars(of: record.call)
                calls += 1
                let length = ChatLog.toolContent(record).count
                let sent = plan.clipped.contains(id) ? CompactionPlanner.clippedResultChars + CompactionPlanner.clipNotice(step: 1_000).count + 1 : length
                total += PromptEstimate.messageTokens(chars: sent)
                total += PromptEstimate.messageTokens(chars: assistant, calls: calls)
                assistant = 0
                calls = 0
            default: break
            }
        }
        return total
    }

    /// The diagnosis's run 3: one-line reads (`limit: 1`) of 128-character paths, each result about 150 characters.
    private func smallReads(_ count: Int) -> [ChatBlock] {
        let folder = "/private/var/folders/67/mp31lvkj38b4dbjrq20qyjlw0000gn/T/bismuth-live-cmp-592ACE7D-1F2E-4C3B-9A8D-0123456789AB/notes"
        var blocks: [ChatBlock] = [.user(id: "u0", text: "Read every file in \(folder) and list each file's code word.")]
        for i in 1...count {
            let path = folder + String(format: "/file-%02d.txt", i % 12 + 1)
            blocks.append(.tool(id: "k\(i)", record: ToolBlockRecord(
                call: ToolCall(id: "c\(i)", name: "read_file", arguments: ["path": .string(path), "limit": .number(1)]),
                status: .done, result: "File \(i) of 12. The code word in file \(i) is somethingword.\n[More lines follow; continue from offset 2.]")))
            blocks.append(.assistantText(id: "w\(i)", text: "\n", modelName: "m"))
        }
        return blocks
    }

    @Test func smallStepsTailStaysUnderTwentyPercentByTheEstimate() throws {
        let blocks = smallReads(40)
        let plan = try #require(CompactionPlanner.plan(blocks: blocks, contextLength: 8_192))
        let tail = estimatedTail(plan, in: blocks)
        #expect(tail <= CompactionPlanner.tailBudgetTokens(contextLength: 8_192))
        // The old count (chars/4 + 8, no call framing, no margin) kept about twice as many of these steps.
        let steps = plan.tailIDs.filter { $0.hasPrefix("k") }.count
        #expect(steps < 20, "kept \(steps) one-line reads")
        #expect(steps >= 10)
    }

    @Test func projectedPromptOverTargetCoversMoreSteps() throws {
        let blocks = [ChatBlock.user(id: "u1", text: "go")] + units(from: 2, count: 10, chars: 2_000)
        let roomy = try #require(CompactionPlanner.plan(blocks: blocks, contextLength: 8_192, fixedTokens: 1_000))
        #expect(roomy.tailIDs.count == 6)   // 1,000 + request + summary 800 + pinned 419 + tail ~1,434 fits 4,505
        let base = CompactionPlanner.projectedBase(request: blocks[0], contextLength: 8_192, fixedTokens: 2_000)
        let tight = try #require(CompactionPlanner.plan(blocks: blocks, contextLength: 8_192, fixedTokens: 2_000))
        #expect(tight.tailIDs.count < roomy.tailIDs.count)
        #expect(base + estimatedTail(tight, in: blocks) <= CompactionPlanner.targetTokens(contextLength: 8_192))
        #expect(tight.coveredSteps > roomy.coveredSteps)
        // The newest step always stays, even when it alone passes the target.
        let huge = try #require(CompactionPlanner.plan(blocks: blocks, contextLength: 8_192, fixedTokens: 6_000))
        #expect(huge.tailIDs == ["a20", "k21"])
        #expect(huge.clipped.isEmpty)
        #expect(CompactionPlanner.targetTokens(contextLength: 8_192) == 4_505)
    }

    // MARK: - Pictures

    private func look(_ id: String) -> ChatBlock {
        .tool(id: id, record: ToolBlockRecord(call: ToolCall(id: "c\(id)", name: "web_look", arguments: [:]), status: .done,
                                              result: "Page: P", url: "https://a.test/", snapshotFile: "\(id).jpg"))
    }

    /// A projector minimum of 1,024 at 8,192: four looks are 4,096 tokens of pictures. The plan covers older looks so that
    /// the prompt after the compaction, pictures included, is under the 55% target; the send-time estimate then agrees.
    @Test func pictureCostMakesRoomForLooks() throws {
        let blocks: [ChatBlock] = [.user(id: "u1", text: "look at these")] + (1...4).map { look("k\($0)") }
        // Blind to pictures the four looks all fit the tail, so there is nothing to cover.
        #expect(CompactionPlanner.plan(blocks: blocks, contextLength: 8_192) == nil)
        let context = ImageSendContext(canSee: true, contextLength: 8_192, path: { _ in nil }, lookPath: { "/s/\($0)" },
                                       lookSize: { _ in (1_344, 1_344) }, costs: ImageCosts(minimum: 1_024))
        let plan = try #require(CompactionPlanner.plan(blocks: blocks, contextLength: 8_192, fixedTokens: 1_500,
                                                       pictureCost: { ImagePolicy.blockCost($0, context) }))
        #expect(plan.tailIDs == ["k4"])
        #expect(plan.coveredSteps == 3)
        // What the next prompt carries: fixed part, the kept look's picture, the reply reserve.
        let after = 1_500 + 1_024 + PromptEstimate.replyReserve(contextLength: 8_192)
        #expect(!PromptEstimate.needsCompaction(after, contextLength: 8_192))
    }

    @Test func requestPicturesCountInTheBase() throws {
        let images = [ImageAttachment(name: "p", file: "p.png", pixelWidth: 10, pixelHeight: 10, byteCount: 1)]
        let blocks: [ChatBlock] = [.user(id: "u1", text: "old")] + units(from: 2, count: 3, chars: 400)
            + [.user(id: "u9", text: "see this", images: images)] + units(from: 10, count: 3, chars: 400)
        let plain = try #require(CompactionPlanner.plan(blocks: blocks, contextLength: 8_192, fixedTokens: 0))
        let heavy = try #require(CompactionPlanner.plan(blocks: blocks, contextLength: 8_192, fixedTokens: 0,
                                                        pictureCost: { if case .user(_, _, let i) = $0, !i.isEmpty { 3_000 } else { 0 } }))
        #expect(heavy.tailIDs.count < plain.tailIDs.count)
    }

    @Test func costCountsTheCurrentTurnsThinking() {
        let thought = String(repeating: "r", count: 400)
        let blocks: [ChatBlock] = [.user(id: "u1", text: "go"), .thinking(id: "t2", text: thought), tool("k3", chars: 100)]
        let unit = CompactionPlanner.units(in: blocks, range: 1..<3, skip: [])[0]
        let with = CompactionPlanner.cost(of: unit, in: blocks, newest: true, turnStart: 0)
        let without = CompactionPlanner.cost(of: unit, in: blocks, newest: true)
        // The delta is what PromptEstimate adds for the same reasoning on the same message.
        let call = ToolCall(id: "call-k3", name: "read_file", arguments: ["path": .string("/a")])
        let base = "read_file".count + CompactionPlanner.argumentChars(of: call)
        #expect(with - without == PromptEstimate.messageTokens(chars: base + 400, calls: 1) - PromptEstimate.messageTokens(chars: base, calls: 1))
        #expect(with > without)
        // Thinking before the newest user message is an earlier turn's: not counted.
        #expect(CompactionPlanner.cost(of: unit, in: blocks, newest: true, turnStart: 5) == without)
    }
}
