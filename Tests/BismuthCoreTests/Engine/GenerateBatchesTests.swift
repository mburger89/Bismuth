@testable import BismuthCore
import Foundation
import Testing

/// `EngineClient.generateBatches` against the fake engine: the same pieces, in order and with their boundaries, as
/// `generate`, handed over in as few steps as the consumer's pace allows.
@Suite struct GenerateBatchesTests {
    private typealias Helpers = EngineClientTests

    @Test func piecesInOrderThenFinished() async throws {
        let tokens = ["<think>", "hi", "</think>", "Hello", " world"]
        try await Helpers.withClient(Helpers.script(tokens: tokens)) { client in
            _ = try await client.start()
            var pieces: [String] = []
            var finished: GenerateResult?
            var afterFinished = 0
            for try await batch in await client.generateBatches(Helpers.params()) {
                for event in batch {
                    if finished != nil { afterFinished += 1 }
                    switch event {
                    case .text(let piece): pieces.append(piece)
                    case .finished(let result): finished = result
                    }
                }
            }
            #expect(pieces == tokens)
            #expect(finished?.stopReason == .endOfText)
            #expect(afterFinished == 0)
        }
    }

    /// A consumer that falls behind gets what piled up in one batch, not one step per piece.
    @Test func aSlowConsumerTakesWhatPiledUpAtOnce() async throws {
        let tokens = (0..<200).map { "w\($0) " }
        try await Helpers.withClient(Helpers.script(tokens: tokens, delayMs: 0)) { client in
            _ = try await client.start()
            var pieces: [String] = []
            var batches = 0
            for try await batch in await client.generateBatches(Helpers.params()) {
                batches += 1
                for case .text(let piece) in batch { pieces.append(piece) }
                if batches == 1 { try await Task.sleep(for: .milliseconds(500)) }
            }
            #expect(pieces == tokens)
            #expect(batches < 20, "batches: \(batches)")
        }
    }

    @Test func piecesBeforeACrashComeBeforeTheError() async throws {
        try await Helpers.withClient(Helpers.script(tokens: ["a", "b", "c", "d"], delayMs: 5, crashAfter: 2)) { client in
            _ = try await client.start()
            var pieces: [String] = []
            var thrown: EngineError?
            do {
                for try await batch in await client.generateBatches(Helpers.params()) {
                    for case .text(let piece) in batch { pieces.append(piece) }
                }
            } catch let error as EngineError { thrown = error }
            guard case .crashed? = thrown else {
                Issue.record("expected .crashed, got \(String(describing: thrown))")
                return
            }
            #expect(!pieces.isEmpty, "no piece came before the error")
            #expect(pieces == Array(["a", "b"].prefix(pieces.count)))
            #expect(Helpers.isCrashed(await client.state))
        }
    }

    @Test func stopDuringGenerateEndsTheBatchesWithoutHang() async throws {
        try await Helpers.withClient(Helpers.script(tokens: Array(repeating: "x", count: 500), delayMs: 10)) { client in
            _ = try await client.start()
            var thrown: EngineError?
            var stopped = false
            do {
                for try await _ in await client.generateBatches(Helpers.params()) where !stopped {
                    stopped = true
                    await client.stop()
                }
            } catch let error as EngineError { thrown = error }
            #expect(thrown == .stopped)
            #expect(await client.state == .stopped)
        }
    }

    @Test func noHelperFinishesWithTheErrorAtOnce() async throws {
        let client = try Helpers.makeClient(Helpers.script())
        var thrown: EngineError?
        do {
            for try await _ in await client.generateBatches(Helpers.params()) {}
        } catch let error as EngineError { thrown = error }
        #expect(thrown == .notStarted)
    }

    // MARK: - Cancellation

    private func cancelScript(_ log: URL, tokens: Int = 400) -> String {
        let object: [String: Any] = ["tokens": Array(repeating: "x", count: tokens), "delayMs": 5,
                                     "recordCancelsTo": log.path]
        return String(decoding: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), as: UTF8.self)
    }

    private func cancelCount(_ log: URL, id: String) -> Int {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").filter { $0.contains("\"\(id)\"") }.count
    }

    private func waitForCancel(_ log: URL, id: String) async -> Int {
        for _ in 0..<200 where cancelCount(log, id: id) == 0 { try? await Task.sleep(for: .milliseconds(10)) }
        return cancelCount(log, id: id)
    }

    @Test func breakingOutCancelsTheRequest() async throws {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("cancels-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: log) }
        try await Helpers.withClient(cancelScript(log)) { client in
            _ = try await client.start()
            for try await _ in await client.generateBatches(Helpers.params("brk")) { break }
            #expect(await waitForCancel(log, id: "brk") >= 1)
        }
    }

    /// A cancelled consumer must cancel the request even when pieces keep arriving ahead of it.
    @Test func aCancelledTaskCancelsTheRequestWhilePiecesKeepComing() async throws {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("cancels-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: log) }
        try await Helpers.withClient(cancelScript(log)) { client in
            _ = try await client.start()
            let batches = await client.generateBatches(Helpers.params("tsk"))
            let consumer = Task {
                var steps = 0
                do {
                    for try await _ in batches {
                        steps += 1
                        // Busy for longer than a piece takes, so the mailbox is never empty when the next step runs.
                        if steps == 1 { try? await Task.sleep(for: .milliseconds(100)) }
                        let until = ContinuousClock.now + .milliseconds(20)
                        while ContinuousClock.now < until {}
                    }
                } catch {}
                return steps
            }
            try await Task.sleep(for: .milliseconds(150))
            consumer.cancel()
            let steps = await consumer.value
            #expect(steps < 100, "the consumer ran on after its task was cancelled: \(steps)")
            #expect(await waitForCancel(log, id: "tsk") >= 1)
        }
    }

    @Test func cancelRequestEndsWithACancelledFinish() async throws {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("cancels-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: log) }
        try await Helpers.withClient(cancelScript(log)) { client in
            _ = try await client.start()
            var count = 0
            var finished: GenerateResult?
            for try await batch in await client.generateBatches(Helpers.params("c1")) {
                for event in batch {
                    switch event {
                    case .text: count += 1
                    case .finished(let result): finished = result
                    }
                }
                if count > 0 { await client.cancel(requestID: "c1") }
            }
            #expect(finished?.stopReason == .cancelled)
            #expect(count < 400)
        }
    }
}
