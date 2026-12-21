import Testing
import Foundation
@testable import BismuthCore

@Suite struct TaskCardRendererTests {
    private func fact(_ step: Int, tool: String = "read_file", target: String? = nil) -> TaskFact {
        TaskFact(step: step, tool: tool, target: target ?? "/Users/test/Sources/Module/File\(step).swift",
                 outcome: .ok, chars: 1_000 + step)
    }

    private func toolBlock(_ id: String, name: String = "read_file", args: [String: JSONValue] = [:],
                           status: ToolStatus = .done, result: String? = nil) -> ChatBlock {
        .tool(id: id, record: ToolBlockRecord(call: ToolCall(id: "call-\(id)", name: name, arguments: args),
                                              status: status, result: result))
    }

    private func goalCard() -> TaskCard { TaskCard(goal: CardLine(text: "Ship it", by: .model)) }

    @Test func lineFormat() {
        #expect(TaskCardRenderer.contextLine(used: 18_400, of: 32_768) == "Context: 18,400 of 32,768 tokens used (56%).")
    }

    @Test func percentRoundsDown() {
        #expect(TaskCardRenderer.contextLine(used: 8_499, of: 10_000) == "Context: 8,499 of 10,000 tokens used (84%).")
        #expect(TaskCardRenderer.contextLine(used: 12_000, of: 10_000).hasSuffix("(100%)."))
    }

    @Test func lineSitsBeforeClosing() {
        let lines = TaskCardRenderer.renderLive(goalCard(), contextLength: 32_768, contextUsed: 18_400)?.components(separatedBy: "\n")
        #expect(lines?.last == "[End of task card]")
        #expect(lines?[(lines?.count ?? 2) - 2] == "Context: 18,400 of 30,720 tokens used (59%).")
        #expect(TaskCardRenderer.renderLive(goalCard(), contextLength: 32_768)?.contains("Context:") == false)
    }

    @Test func lineNeverMakesACard() {
        #expect(TaskCardRenderer.renderLive(TaskCard(), contextLength: 32_768, contextUsed: 18_400) == nil)
    }

    @Test func lineSurvivesTightBudget() {
        var card = goalCard()
        card.decisions = (0..<40).map { CardLine(text: "decision number \($0) with some words to fill the card", by: .model) }
        let facts = (1...3).map { fact($0) }
        let text = TaskCardRenderer.renderLive(card, contextLength: 2_048, recent: facts, contextUsed: 1_500)
        #expect(text?.contains("Context: 1,500 of 1,792 tokens used (83%).\n[End of task card]") == true)
        #expect(text?.contains("Goal: Ship it") == true)
    }

    @Test func emptyCardRendersNil() {
        #expect(TaskCardRenderer.renderLive(TaskCard(), contextLength: 8_192) == nil)
        #expect(TaskCardRenderer.renderPinned(TaskCard(), facts: [], contextLength: 8_192) == nil)
        #expect(TaskCardRenderer.renderPinned(TaskCard(), facts: [fact(1)], contextLength: 8_192) != nil)
        // Earlier goals are pinned, not live.
        let earlierOnly = TaskCard(earlier: [EarlierGoal(text: "old", done: true)])
        #expect(TaskCardRenderer.renderLive(earlierOnly, contextLength: 8_192) == nil)
        #expect(TaskCardRenderer.renderPinned(earlierOnly, facts: [], contextLength: 8_192) != nil)
    }

    @Test func wrapperLinesExact() {
        let card = TaskCard(goal: CardLine(text: "Ship it", by: .model))
        let lines = TaskCardRenderer.renderLive(card, contextLength: 8_192)?.components(separatedBy: "\n")
        #expect(lines?.first == "[Task card — kept by Bismuth for this chat. Not a message from the user.]")
        #expect(lines?.last == "[End of task card]")
        #expect(lines?[1] == "Goal: Ship it")
    }

    @Test func sectionsInOrderWithPlanMarks() throws {
        let card = TaskCard(goal: CardLine(text: "G", by: .model),
                            plan: [PlanItem(text: "a", status: .done), PlanItem(text: "b", status: .doing),
                                   PlanItem(text: "c", status: .todo)],
                            now: CardLine(text: "N", by: .model), next: CardLine(text: "X", by: .model),
                            decisions: [CardLine(text: "D", by: .model)],
                            earlier: [EarlierGoal(text: "old", done: true)])
        let text = try #require(TaskCardRenderer.renderLive(card, contextLength: 32_768))
        let markers = ["Goal:", "Plan:", "[x] a", "[>] b", "[ ] c", "Now:", "Next:", "Decisions:", "[End of task card]"]
        var cursor = text.startIndex
        for marker in markers {
            let found = try #require(text.range(of: marker, range: cursor..<text.endIndex), "missing \(marker)")
            cursor = found.upperBound
        }
        #expect(!text.contains("Done so far") && !text.contains("Earlier in this chat"))
        let pinned = try #require(TaskCardRenderer.renderPinned(card, facts: [fact(1)], contextLength: 32_768))
        #expect(pinned.range(of: "Done so far (Bismuth's record):") != nil)
        #expect(pinned.range(of: "Earlier in this chat:") != nil)
        #expect(!pinned.contains("Goal:") && !pinned.contains("[End of task card]"))
    }

    @Test func liveCardContainsNoFacts() throws {
        let card = TaskCard(goal: CardLine(text: "Goal", by: .model), earlier: [EarlierGoal(text: "old goal", done: true)])
        let text = try #require(TaskCardRenderer.renderLive(card, contextLength: 8_192))
        #expect(!text.contains("read_file") && !text.contains("Done so far") && !text.contains("old goal"))
    }

    @Test func liveCapHolds() throws {
        let card = TaskCard(goal: CardLine(text: "Goal", by: .model),
                            plan: (1...30).map { PlanItem(text: "finished piece of work number \($0)", status: .done) },
                            decisions: (1...50).map { CardLine(text: "decision number \($0) with some explaining words", by: .model) })
        #expect(TaskCard.budgetTokens(contextLength: 32_768) == 400)
        let text = try #require(TaskCardRenderer.renderLive(card, contextLength: 32_768))
        #expect(text.count <= 400 * 4)
        #expect(text.contains("decision number 50 "))
        let small = try #require(TaskCardRenderer.renderLive(card, contextLength: 4_096))
        #expect(small.count <= 204 * 4)
    }

    @Test func liveAndPinnedTogetherStayUnderTheWholeCap() throws {
        for length in [8_192, 32_768] {
            let card = TaskCard(goal: CardLine(text: "Goal", by: .model),
                                plan: (1...30).map { PlanItem(text: "finished piece of work number \($0)", status: .done) },
                                decisions: (1...50).map { CardLine(text: "decision number \($0) with some explaining words", by: .model) },
                                earlier: (1...3).map { EarlierGoal(text: "older goal \($0)", done: true) })
            let live = try #require(TaskCardRenderer.renderLive(card, contextLength: length))
            let pinned = try #require(TaskCardRenderer.renderPinned(card, facts: (1...500).map { fact($0) }, contextLength: length))
            #expect(live.utf8.count + pinned.utf8.count <= TaskCard.wholeBudgetTokens(contextLength: length) * 4)
        }
    }

    @Test func pinnedCapHolds() throws {
        let card = TaskCard(earlier: (1...3).map { EarlierGoal(text: "older goal \($0)", done: true) })
        let text = try #require(TaskCardRenderer.renderPinned(card, facts: (1...400).map { fact($0) }, contextLength: 32_768))
        #expect(text.count <= TaskCard.pinnedBudgetTokens(contextLength: 32_768) * 4)
        #expect(text.contains("Earlier: read "))
        #expect(text.contains("older goal 1"))
    }

    @Test func userSetFieldsMarked() throws {
        let user = try #require(TaskCardRenderer.renderLive(TaskCard(goal: CardLine(text: "Do X", by: .user)),
                                                        contextLength: 8_192))
        #expect(user.contains("Goal: Do X (set by the user)\n"))
        let model = try #require(TaskCardRenderer.renderLive(TaskCard(goal: CardLine(text: "Do X", by: .model)),
                                                         contextLength: 8_192))
        #expect(!model.contains("(set by the user)"))
    }

    @Test func shrinkCollapsesOldFactsFirst() throws {
        let facts = (1...200).map { fact($0) }
        let card = TaskCard(goal: CardLine(text: "Fix the parser", by: .model),
                            earlier: [EarlierGoal(text: "the older job", done: true)])
        let text = try #require(TaskCardRenderer.renderPinned(card, facts: facts, contextLength: 8_192))
        #expect(text.count <= 800 * 4)
        #expect(!text.contains("Fix the parser"))
        #expect(text.contains("the older job"))
        #expect(text.contains("Earlier: read "))
        // Names come before full lines: 200 names don't fit, so the oldest are counted and the newest stay named.
        #expect(text.contains("File200.swift (all ok)"))
        #expect(!text.contains(facts[0].line))
        let few = try #require(TaskCardRenderer.renderPinned(card, facts: Array(facts.prefix(12)), contextLength: 8_192))
        #expect(few.contains(facts[11].line))
    }

    @Test func collapseLineCountsOnlyWhenNamesDoNotFit() throws {
        var facts = (1...3).map { fact($0) }
        facts.append(TaskFact(step: 4, tool: "run_shell", target: "swift test", outcome: .error))
        facts.append(contentsOf: (5...300).map { fact($0) })
        let text = try #require(TaskCardRenderer.renderPinned(TaskCard(), facts: facts, contextLength: 4_096))
        #expect(text.count <= TaskCard.pinnedBudgetTokens(contextLength: 4_096) * 4)
        let earlier = try #require(text.components(separatedBy: "\n").first { $0.hasPrefix("Earlier: ") })
        // 300 names can't fit 204 tokens: the oldest go as a count, the newest of the collapsed ones stay named.
        #expect(earlier.hasPrefix("Earlier: read ") && earlier.contains(" files, then "))
        #expect(earlier.contains(" (all ok)"))
        #expect(earlier.contains("failed: "))
        #expect(!earlier.contains("pages") && !earlier.contains("searches"))
    }

    @Test func earlierLineNamesGroupedByTool() {
        let facts = [fact(1, target: "/n/file-01.txt"), fact(2, tool: "list_directory", target: "/n/notes"),
                     fact(3, target: "/n/file-02.txt"),
                     TaskFact(step: 4, tool: "read_file", target: "/n/gone.txt", outcome: .error),
                     TaskFact(step: 5, tool: "run_shell", target: "make", outcome: .denied),
                     fact(6, target: "/n/file-03.txt")]
        let line = TaskCardRenderer.EarlierLine(facts: facts)
        let text = line.text(older: 6, hidden: 0)
        #expect(text == "Earlier: read file-01.txt, file-02.txt, file-03.txt (ok); listed notes (all ok); "
            + "failed: read gone.txt (error), ran make (denied)")
        #expect(line.size(older: 6, hidden: 0) == text.utf8.count)
        // Counted from the oldest; the size agrees with the text at every split.
        #expect(line.text(older: 6, hidden: 3) == "Earlier: read 2 files, then file-03.txt (ok); listed 1 folder (all ok); "
            + "failed: read gone.txt (error), ran make (denied)")
        for older in 1...6 {
            for hidden in 0...older { #expect(line.size(older: older, hidden: hidden) == line.text(older: older, hidden: hidden).utf8.count) }
        }
        #expect(line.text(older: 2, hidden: 0) == "Earlier: read file-01.txt (all ok); listed notes (all ok)")
        #expect(line.text(older: 6, hidden: 6).hasSuffix("failed: 2 earlier"))
    }

    @Test func twelveReadsKeepEveryFileName() throws {
        // The diagnosis fixture: 128-character paths into a temp folder.
        let folder = "/private/var/folders/67/mp31lvkj38b4dbjrq20qyjlw0000gn/T/bismuth-live-cmp-592ACE7D-1F2E-4C3B-9A8D-0123456789AB/notes"
        let blocks = (1...40).map { toolBlock("k\($0)", args: ["path": .string(folder + String(format: "/file-%02d.txt", $0))],
                                               result: String(repeating: "w", count: 5_000)) }
        let facts = TaskFacts.facts(from: blocks, covering: nil)
        #expect(facts[0].target.count <= 120)
        #expect(facts[0].target.hasSuffix("…/notes/file-01.txt"))
        let text = try #require(TaskCardRenderer.renderPinned(TaskCard(), facts: facts, contextLength: 8_192))
        #expect(text.count <= TaskCard.pinnedBudgetTokens(contextLength: 8_192) * 4)
        for n in 1...40 { #expect(text.contains(String(format: "file-%02d.txt", n)), "file \(n) is named") }
        #expect(!text.contains(" files, then"))
    }

    @Test func chatToolsAreNotFacts() {
        let blocks: [ChatBlock] = [
            toolBlock("k1", name: "task_update"), toolBlock("k2", name: "recall"), toolBlock("k3", args: ["path": .string("/p")])
        ]
        let facts = TaskFacts.facts(from: blocks, covering: nil)
        #expect(facts.map(\.tool) == ["read_file"])
        #expect(facts[0].step == 3)
    }

    @Test func failedReadShowsNoChars() {
        let blocks: [ChatBlock] = [toolBlock("k1", args: ["path": .string("/p")], status: .failed, result: String(repeating: "e", count: 40))]
        #expect(TaskFacts.facts(from: blocks, covering: nil).map(\.line) == ["read_file /p — error"])
    }

    @Test func shrinkThenDoneItems() throws {
        let card = TaskCard(goal: CardLine(text: "Goal", by: .model),
                            plan: (1...40).map { PlanItem(text: "finished piece of work number \($0) in full", status: .done) }
                                + [PlanItem(text: "the open one", status: .doing)])
        let text = try #require(TaskCardRenderer.renderLive(card, contextLength: 4_096))
        #expect(text.contains("(40 steps done)"))
        #expect(text.contains("the open one"))
        #expect(!text.contains("finished piece of work number 1 "))
    }

    @Test func pinnedDropsEarlierGoalsWhenTheyCannotFit() throws {
        let card = TaskCard(earlier: (1...30).map { EarlierGoal(text: "an older goal about topic \($0) in detail", done: true) })
        let text = try #require(TaskCardRenderer.renderPinned(card, facts: (1...50).map { fact($0) }, contextLength: 1_024))
        #expect(!text.contains("Earlier in this chat:"))
        #expect(text.count <= 102 * 4)
    }

    @Test func shrinkThenDecisionsKeepNewest() throws {
        let card = TaskCard(goal: CardLine(text: "Goal", by: .model),
                            decisions: (1...60).map { CardLine(text: "decision number \($0) with some explaining words", by: .model) })
        let text = try #require(TaskCardRenderer.renderLive(card, contextLength: 4_096))
        #expect(text.contains("decision number 60 "))
        #expect(!text.contains("decision number 1 "))
        #expect(text.count <= 204 * 4)
    }

    @Test func neverCutsGoalOpenNowNext() throws {
        let goal = String(repeating: "g", count: 6_000)
        let card = TaskCard(goal: CardLine(text: goal, by: .model),
                            plan: [PlanItem(text: "open", status: .todo)],
                            now: CardLine(text: "now text", by: .model), next: CardLine(text: "next text", by: .model),
                            decisions: [CardLine(text: "a decision", by: .model)])
        let text = try #require(TaskCardRenderer.renderLive(card, contextLength: 2_048))
        #expect(text.contains(goal))
        #expect(text.contains("open") && text.contains("now text") && text.contains("next text"))
    }

    @Test func factsFromToolBlocks() {
        let blocks: [ChatBlock] = [
            toolBlock("k1", args: ["path": .string("/x/a.swift")], result: String(repeating: "a", count: 12_000)),
            toolBlock("k2", name: "run_shell", args: ["command": .string("swift test")], status: .denied),
            toolBlock("k3", name: "run_shell", args: ["command": .string("make")], status: .failed),
            toolBlock("k4", name: "run_shell", args: ["command": .string("ls")], status: .stopped),
            toolBlock("k5", name: "run_shell", args: ["command": .string("pwd")], status: .notRun),
            toolBlock("k6", name: "other", args: ["zeta": .string("z"), "alpha": .string("first")])
        ]
        let facts = TaskFacts.facts(from: blocks, covering: nil)
        #expect(facts.map(\.line) == [
            "read_file /x/a.swift — ok, 12,000 chars",
            "run_shell swift test — denied",
            "run_shell make — error",
            "run_shell ls — stopped",
            "run_shell pwd — stopped",
            "other first — ok"
        ])
        #expect(facts.map(\.step) == [1, 2, 3, 4, 5, 6])
    }

    @Test func inFlightCallsAreNotFacts() {
        let blocks: [ChatBlock] = [
            toolBlock("k1", status: .running), toolBlock("k2", status: .awaitingApproval),
            toolBlock("k3", status: .waitingForBrowser), toolBlock("k4", args: ["path": .string("/p")])
        ]
        let facts = TaskFacts.facts(from: blocks, covering: nil)
        #expect(facts.count == 1)
        #expect(facts[0].step == 4)
    }

    @Test func targetIsCappedAndLengthsOnlyForFileAndPageTools() {
        let long = String(repeating: "x", count: 300)
        let blocks: [ChatBlock] = [
            toolBlock("k1", name: "web_search", args: ["query": .string("q")], result: "abc"),
            toolBlock("k2", name: "web_open", args: ["url": .string(long)], result: "abc"),
            toolBlock("k3", name: "run_shell", args: ["command": .string("ls")], result: "abc")
        ]
        let facts = TaskFacts.facts(from: blocks, covering: nil)
        #expect(facts[0].chars == nil)
        #expect(facts[1].chars == 3)
        #expect(facts[1].target.count == 120)
        #expect(facts[2].chars == nil)
    }

    @Test func factsOnlyFromCoveredRanges() {
        let blocks: [ChatBlock] = [
            .user(id: "u1", text: "q"), toolBlock("k2"), toolBlock("k3"), toolBlock("k4"),
            .assistantText(id: "a5", text: "x", modelName: "m"), toolBlock("k6"), toolBlock("k7")
        ]
        let facts = TaskFacts.facts(from: blocks, covering: [BlockRange(first: "u1", last: "k3"),
                                                             BlockRange(first: "k6", last: "k6")])
        #expect(facts.map(\.step) == [1, 2, 4])
        #expect(TaskFacts.facts(from: blocks, covering: []).isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["BISMUTH_PERF"] == "1"))
    func renderIsCheap() {
        let facts = (1...500).map { fact($0) }
        let card = TaskCard(goal: CardLine(text: "Goal", by: .model), decisions: [CardLine(text: "d", by: .model)])
        _ = TaskCardRenderer.renderPinned(card, facts: facts, contextLength: 8_192)
        let clock = ContinuousClock()
        var best = Duration.seconds(1)
        for _ in 0..<20 {
            best = min(best, clock.measure { _ = TaskCardRenderer.renderPinned(card, facts: facts, contextLength: 8_192) })
        }
        print("PERF taskcard render 500 facts best \(best)")
        #expect(best < .milliseconds(1))
    }

    @Test func appGoalHasItsOwnPrefix() {
        let card = TaskCard(goal: CardLine(text: "Read the notes", by: .app))
        let lines = TaskCardRenderer.renderLive(card, contextLength: 8_192)?.components(separatedBy: "\n")
        #expect(lines?[1] == "Goal (from your request): Read the notes")
    }

    @Test func requestGoalCutsAtASentenceEnd() {
        #expect(TaskCard.goalText(fromRequest: "  Read\nthe notes. ") == "Read the notes.")
        #expect(TaskCard.goalText(fromRequest: "   ") == nil)
        let sentence = String(repeating: "a", count: 100) + ". "
        let long = sentence + String(repeating: "b", count: 90) + "! " + String(repeating: "c", count: 200)
        #expect(TaskCard.goalText(fromRequest: long) == String(repeating: "a", count: 100) + ". " + String(repeating: "b", count: 90) + "!")
        let words = (0..<80).map { _ in "word" }.joined(separator: " ")
        let cut = TaskCard.goalText(fromRequest: words)
        #expect(cut?.hasSuffix("word…") == true)
        #expect((cut?.count ?? 999) <= TaskCard.requestGoalLimit + 1)
        #expect(TaskCard.goalText(fromRequest: String(repeating: "x", count: 500))?.count == TaskCard.requestGoalLimit + 1)
    }

    @Test func planNudgeIsGone() throws {
        let bare = TaskCard(goal: CardLine(text: "G", by: .app))
        let text = try #require(TaskCardRenderer.renderLive(bare, contextLength: 8_192))
        #expect(!text.contains("Plan:"))
        #expect(!text.contains("task_update"))
    }

    // MARK: - P14: facts keep names, skip malformed calls, show on the live card

    @Test func longTargetKeepsFileNameAndParent() {
        let path = "/private/var/folders/67/mp31lvkj38b4dbjrq20qyjlw0000gn/T/bismuth-live-cmp-592ACE7D-1F2E-4C3B-9A8D-0123456789AB/notes/file-01.txt"
        #expect(path.count > 120)
        let short = TaskFacts.shorten(path, to: 120)
        #expect(short.count == 120)
        #expect(short.hasPrefix("/private/var/folders/"))
        #expect(short.hasSuffix("…/notes/file-01.txt"))
        // A short path is untouched; a huge file name keeps its end.
        #expect(TaskFacts.shorten("/a/b.txt", to: 120) == "/a/b.txt")
        let huge = "/x/" + String(repeating: "n", count: 200) + ".txt"
        #expect(TaskFacts.shorten(huge, to: 120).hasSuffix("nnn.txt"))
        #expect(TaskFacts.shorten(huge, to: 120).count == 120)
        // Text with no folders keeps its start and its end.
        let command = String(repeating: "a", count: 100) + String(repeating: "z", count: 100)
        let cut = TaskFacts.shorten(command, to: 120)
        #expect(cut.count == 120 && cut.hasPrefix("aaa") && cut.hasSuffix("zzz") && cut.contains("…"))
    }

    @Test func malformedCallsAreNotFacts() {
        let blocks: [ChatBlock] = [
            toolBlock("k1", name: "tool_call", status: .failed, result: ChatLog.unreadableCallResult("bad JSON")),
            toolBlock("k2", name: "read_fil", args: ["path": .string("/p")], status: .failed, result: "Error: no tool named read_fil"),
            toolBlock("k3", status: .failed, result: "Missing argument: path."),
            toolBlock("k4", args: ["path": .string("/missing")], status: .failed, result: "No such file: /missing"),
            toolBlock("k5", args: ["path": .string("/p")], result: "abc")
        ]
        let facts = TaskFacts.facts(from: blocks, covering: nil)
        #expect(facts.map(\.line) == ["read_file /missing — error", "read_file /p — ok, 3 chars"])
        // Step numbers still count every tool block, so recall's steps line up.
        #expect(facts.map(\.step) == [4, 5])
    }

    @Test func recordedLineMergesRunsAndNamesFailuresAlone() {
        func fact(_ step: Int, _ tool: String, _ target: String, _ outcome: FactOutcome = .ok) -> TaskFact {
            TaskFact(step: step, tool: tool, target: target, outcome: outcome, chars: outcome == .ok ? 5_052 : nil)
        }
        let reads = [fact(3, "read_file", "/a/notes/file-03.txt"), fact(4, "read_file", "/a/notes/file-04.txt"),
                     fact(5, "read_file", "/a/notes/file-05.txt")]
        #expect(TaskCardRenderer.recordedText(reads[...]) == "read file-03.txt, file-04.txt, file-05.txt (all ok)")
        let mixed = [fact(1, "list_directory", "/a/notes/"), fact(2, "read_file", "/a/notes/file-01.txt"),
                     fact(3, "read_file", "/a/notes/gone.txt", .error)]
        #expect(TaskCardRenderer.recordedText(mixed[...]) == "listed notes (ok); read file-01.txt, gone.txt (error)")
        // Runs merge only when next to each other.
        let split = [fact(1, "read_file", "/n/a.txt"), fact(2, "run_shell", "make", .denied), fact(3, "read_file", "/n/b.txt")]
        #expect(TaskCardRenderer.recordedText(split[...]) == "read a.txt (ok); ran make (denied); read b.txt (ok)")
        #expect(TaskCardRenderer.recordedText([fact(9, "web_open", "https://example.com/docs/page.html?x=1")][...])
            == "opened page.html (ok)")
    }

    @Test func liveCardShowsTheNewestThreeFacts() throws {
        let facts = (1...5).map { TaskFact(step: $0, tool: "read_file", target: "/n/file-0\($0).txt", outcome: .ok, chars: 5_000) }
        let card = TaskCard(goal: CardLine(text: "Read the notes", by: .app), next: CardLine(text: "Read file-03.txt", by: .model))
        let lines = try #require(TaskCardRenderer.renderLive(card, contextLength: 8_192, recent: facts)).components(separatedBy: "\n")
        #expect(lines[lines.count - 2] == "Done so far (recorded by Bismuth): read file-03.txt, file-04.txt, file-05.txt (all ok)")
        #expect(lines.last == "[End of task card]")
        // With facts and nothing else written, the card still goes; with neither, it doesn't.
        let bare = try #require(TaskCardRenderer.renderLive(TaskCard(), contextLength: 8_192, recent: [facts[0]]))
        #expect(bare.contains("Done so far (recorded by Bismuth): read file-01.txt (ok)"))
        #expect(TaskCardRenderer.renderLive(TaskCard(), contextLength: 8_192, recent: []) == nil)
    }

    @Test func liveCapHoldsWithFacts() throws {
        let facts = (1...3).map { TaskFact(step: $0, tool: "web_open", target: "https://example.com/" + String(repeating: "p", count: 50) + "\($0)",
                                           outcome: .ok, chars: 12_345) }
        let card = TaskCard(goal: CardLine(text: "Goal", by: .model),
                            plan: (1...30).map { PlanItem(text: "finished piece of work number \($0)", status: .done) },
                            decisions: (1...50).map { CardLine(text: "decision number \($0) with some explaining words", by: .model) })
        for length in [2_048, 4_096, 8_192, 32_768] {
            let text = try #require(TaskCardRenderer.renderLive(card, contextLength: length, recent: facts))
            #expect(text.utf8.count <= TaskCard.budgetTokens(contextLength: length) * 4, "live cap at \(length)")
        }
        // Decisions go before facts: at 8K the facts stay while the oldest decisions are dropped.
        let text = try #require(TaskCardRenderer.renderLive(card, contextLength: 8_192, recent: facts))
        #expect(text.contains("Done so far (recorded by Bismuth): opened " + String(repeating: "p", count: 50) + "1, "))
        #expect(!text.contains("decision number 1 "))
        // A goal that fills the cap alone leaves no room for facts; it is never cut.
        let huge = TaskCard(goal: CardLine(text: String(repeating: "g", count: 3_000), by: .model))
        let full = try #require(TaskCardRenderer.renderLive(huge, contextLength: 8_192, recent: facts))
        #expect(!full.contains("Done so far") && full.contains(String(repeating: "g", count: 3_000)))
    }
}
