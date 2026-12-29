import Foundation
import Testing
@testable import BismuthCore

/// The options `bismuth-bench run` needs to measure MTP.
@Suite struct BenchOptionsTests {
    private func parse(_ extra: [String]) throws -> BenchOptions {
        try BenchOptions.parse(["run", "--model", "/m/q.gguf"] + extra)
    }

    private func error(_ extra: [String]) -> String {
        do {
            _ = try parse(extra)
            return ""
        } catch {
            return "\(error)"
        }
    }

    private func withFile(_ text: String, _ body: (String) throws -> Void) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bench-prompt-\(UUID().uuidString).txt")
        try Data(text.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        try body(url.path)
    }

    @Test func mtpIsOffUnlessAsked() throws {
        #expect(try parse([]).mtp == false)
        #expect(try parse(["--mtp", "off"]).mtp == false)
        #expect(try parse(["--mtp", "auto"]).mtp)
    }

    @Test func anyOtherMTPValueIsAUsageError() {
        #expect(error(["--mtp", "on"]) == "--mtp must be auto or off")
        #expect(error(["--mtp"]) == "--mtp needs a value")
    }

    @Test func mtpNeedsTheGGUFEngineAndASingleMessage() {
        #expect(error(["--mtp", "auto", "--engine", "mlx"]) == "--mtp auto runs on the GGUF engine only")
        #expect(error(["--mtp", "auto", "--followup"]) == "--followup takes none of --mtp auto, --prompt-file, --warmup, --thinking, --sampled")
    }

    @Test func readsThePromptFromAFile() throws {
        try withFile("Write a haiku.\n") { path in
            let options = try parse(["--prompt-file", path])
            #expect(options.promptFile == path)
            #expect(options.promptText == "Write a haiku.\n")
        }
    }

    @Test func aMissingOrEmptyPromptFileIsAnError() throws {
        #expect(error(["--prompt-file", "/nonexistent/p.txt"]) == "cannot read the prompt file /nonexistent/p.txt")
        try withFile(" \n\n") { path in
            #expect(error(["--prompt-file", path]) == "the prompt file \(path) is empty")
        }
    }

    @Test func aPromptFileAndAPromptLengthDoNotCombine() throws {
        try withFile("Hello.") { path in
            let message = "--prompt-file and --prompt-tokens do not combine: the file is sent as it is"
            #expect(error(["--prompt-file", path, "--prompt-tokens", "100"]) == message)
            #expect(error(["--prompt-tokens", "100", "--prompt-file", path]) == message)
        }
    }

    @Test func aFilePromptIsTheSameInEveryRunAndDiffersByRep() throws {
        try withFile("Hello.") { path in
            let first = try parse(["--prompt-file", path])
            let second = try parse(["--prompt-file", path, "--mtp", "auto"])
            #expect(first.filePrompt(rep: 0) == "Run 1.\nHello.")
            #expect(first.filePrompt(rep: 0) == second.filePrompt(rep: 0))
            #expect(first.filePrompt(rep: 1) == "Run 2.\nHello.")
        }
        #expect(try parse([]).filePrompt(rep: 0) == nil)
    }

    @Test func warmupThinkingAndSampledAreOffUnlessAsked() throws {
        let plain = try parse([])
        #expect(!plain.warmup && !plain.thinking && !plain.sampled)
        let all = try parse(["--warmup", "--thinking", "--sampled"])
        #expect(all.warmup && all.thinking && all.sampled)
    }

    @Test func theLMStudioComparisonKeepsItsSettings() {
        for flag in ["--warmup", "--thinking", "--sampled"] {
            #expect(error(["--lmstudio", flag]) == "--lmstudio takes none of --warmup, --thinking, --sampled")
        }
    }

    @Test func countsTheEnginesRollbackReReads() {
        #expect(BenchMTP.rollbackRereads(inStderr: "") == 0)
        #expect(BenchMTP.rollbackRereads(inStderr: "bismuth-engine: loaded in 5 ms, MTP on\n") == 0)
        let line = "bismuth-engine: \(BenchMTP.rollbackLine)\n"
        #expect(BenchMTP.rollbackRereads(inStderr: "warning\n" + line + "other\n" + line) == 2)
    }

    // MARK: - Whether an `--mtp auto` run stands for one with MTP

    private func verdict(active: Bool = true, reason: String? = nil, drafted: [Int?] = [40, 38], genTokens: Int = 200,
                         stderr: String = "bismuth-engine: loaded in 5 ms, MTP on\n", limit: Int = 1000) -> BenchMTP.Verdict {
        BenchMTP.verdict(active: active, reason: reason, drafted: drafted, genTokens: genTokens, stderr: stderr, stderrLimit: limit)
    }

    @Test func aRunThatDraftedInEveryReplyIsFine() {
        #expect(verdict() == .fine)
    }

    @Test func aRunWhoseLoadDidNotGetMTPHasNone() {
        #expect(verdict(active: false, reason: "no layer") == .missing("no layer"))
        #expect(verdict(active: false) == .missing("the engine could not start it (see its stderr above)"))
    }

    @Test func aReplyWithNothingDraftedFailsTheRun() {
        #expect(verdict(drafted: [40, 0]) == .missing("nothing was drafted in rep 2: the drafter dropped out, or it chose not to guess"))
        #expect(verdict(drafted: [nil, 30]) == .missing("nothing was drafted in rep 1: the drafter dropped out, or it chose not to guess"))
    }

    @Test func aReplyTooShortToDraftInMayDraftNothing() {
        #expect(verdict(drafted: [0, 0], genTokens: BenchMTP.minTokensToDraft - 1) == .fine)
        #expect(verdict(drafted: [0], genTokens: BenchMTP.minTokensToDraft) != .fine)
        // An engine that reports nothing at all has no drafter.
        #expect(verdict(drafted: [nil], genTokens: 1) != .fine)
    }

    @Test func theEngineTurningMTPOffFailsTheRun() {
        let line = "bismuth-engine: \(BenchMTP.offPrefix): the MTP layer belongs to a different model\n"
        #expect(verdict(stderr: line) == .missing("the engine turned MTP off (see its stderr above)"))
    }

    @Test func aReReadChatMakesTheSpeedUntrustworthy() {
        let line = "bismuth-engine: \(BenchMTP.rollbackLine)\n"
        #expect(verdict(stderr: line + line) == .untrusted("the chat was read again 2 times after a failed rollback"))
    }

    @Test func aCutStderrMakesTheSpeedUntrustworthy() {
        #expect(verdict(stderr: String(repeating: "x", count: 10), limit: 10)
            == .untrusted("the engine's stderr was cut, so lines about MTP may be lost"))
    }
}
