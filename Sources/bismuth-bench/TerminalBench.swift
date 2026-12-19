import BismuthCore
import Foundation

/// What the terminal client costs the app's main actor, in a release build, on a 1,000-block chat.
///
/// `bismuth-bench terminal [--mode none|client|snapshot] [--blocks 1000] [--pieces 2000] [--reps 15] [--run terminal] [--out <file>]`
///
/// - `none`: per-piece cost of a scripted reply with the journal off (no client). Run on the base commit it is the "no feature" figure.
/// - `client`: the same reply with the journal on and one client attached: the journal append, one drain per piece (the worst case;
///   the feed drains once per main-actor turn) and the hand-off to the pump. Translating and encoding run on the pump's task
///   off the main actor, and are reproduced here on a detached task so they compete for CPU, but are not timed as main-actor cost.
/// - `snapshot`: the main-actor work of an attach with 20 blocks: journal on, clip and map the last blocks, title, build the snapshot.
///
/// The harness stands in for `ChatSession` (a log with a `didSet` that notifies while the journal is on) and for `ChatFeed`'s drain;
/// BismuthKit's types are internal to that module, so the same path is measured at BismuthCore level.
enum TerminalBench {
    @MainActor static func run(_ arguments: [String]) async throws {
        var mode = "none", blocks = 1_000, pieces = 2_000, reps = 15, run = "terminal", out = "Bench/results/perf-history.jsonl"
        var index = 2
        while index + 1 < arguments.count {
            switch arguments[index] {
            case "--mode": mode = arguments[index + 1]
            case "--blocks": blocks = Int(arguments[index + 1]) ?? blocks
            case "--pieces": pieces = Int(arguments[index + 1]) ?? pieces
            case "--reps": reps = Int(arguments[index + 1]) ?? reps
            case "--run": run = arguments[index + 1]
            case "--out": out = arguments[index + 1]
            default: throw BenchRunError("unknown argument \(arguments[index])")
            }
            index += 2
        }
        let load = BenchRunner.currentLoad()
        let base = makeLog(blocks: blocks)
        let metrics: [(String, BenchStats)]
        if mode == "snapshot" {
            metrics = snapshotMetrics(base, reps: reps * 10)
        } else {
            metrics = await pieceMetrics(base, client: mode == "client", pieces: pieces, reps: reps)
        }
        try BenchRunner.appendHistory(out: out, scenario: "terminal-\(mode)-blocks=\(blocks)", run: run, load: load, metrics: metrics,
                                      note: "release, BismuthCore-level harness; pieces=\(pieces), reps=\(reps); load is the 1-minute average before the run")
    }

    static func makeLog(blocks: Int) -> ChatLog {
        var log = ChatLog()
        log.appendUser("Read the notes one by one and summarise them.")
        var step = 0
        while log.blocks.count < blocks {
            step += 1
            let block = log.appendToolCall(ToolCall(id: "c\(step)", name: "read_file", arguments: ["path": .string("notes/\(step).txt")]))
            log.updateTool(block) { $0.status = .done; $0.result = StepsBench.toolResult(step: step, tag: "term") }
        }
        return log
    }

    /// Stands in for `ChatSession`: a log whose `didSet` notifies while the journal is on.
    @MainActor final class SessionStandIn {
        var log: ChatLog {
            didSet {
                // JOURNAL-BEGIN
                if log.journaling { onLogChange?() }
                // JOURNAL-END
            }
        }
        var onLogChange: (() -> Void)?
        init(log: ChatLog) { self.log = log }
    }

    // One attached client's feed: a dirty flag, a drain, and a pump the encoder task reads.
    // JOURNAL-BEGIN
    @MainActor final class FeedStandIn {
        let session: SessionStandIn
        let continuation: AsyncStream<[LogChange]>.Continuation
        let encoder: Task<Int, Never>
        var dirty = false
        var draining = false

        init(session: SessionStandIn) {
            self.session = session
            let (stream, continuation) = AsyncStream<[LogChange]>.makeStream()
            self.continuation = continuation
            encoder = Task.detached(priority: .userInitiated) {
                var bytes = 0
                for await changes in stream {
                    var pending: (id: String, text: String)?
                    var events: [RemoteEvent] = []
                    for case .text(let id, let appended) in changes {
                        if pending?.id == id { pending?.text += appended } else {
                            if let p = pending { events.append(.textAppended(blockID: p.id, text: p.text)) }
                            pending = (id, appended)
                        }
                    }
                    if let p = pending { events.append(.textAppended(blockID: p.id, text: p.text)) }
                    for event in events { bytes += (try? ServerMessage.event(event).encodedLine().count) ?? 0 }
                }
                return bytes
            }
            session.log.journaling = true
            session.onLogChange = { [weak self] in self?.changed() }
        }

        func changed() {
            guard !draining else { return }
            dirty = true
        }

        func drain() {
            guard dirty, session.log.journaling else { return }
            dirty = false
            draining = true
            let changes = session.log.drainChanges()
            draining = false
            if !changes.isEmpty { continuation.yield(changes) }
        }

        func finish() async -> Int {
            continuation.finish()
            return await encoder.value
        }
    }
    // JOURNAL-END

    static let words = ["The", "harbour", "ledger", "lists", "items", "and", "the", "orchard", "notes", "agree", "with", "it", "so", "far,"]

    @MainActor static func pieceMetrics(_ base: ChatLog, client: Bool, pieces: Int, reps: Int) async -> [(String, BenchStats)] {
        var perPiece: [Double] = []
        var drainShare: [Double] = []
        for rep in 0...reps {
            let session = SessionStandIn(log: base)
            session.log.beginReply(modelName: "bench")
            session.log.applyPiece("Start. ")
            var feed: AnyObject?
            var loopNanos: UInt64 = 0
            var drainNanos: UInt64 = 0
            if client {
                // JOURNAL-BEGIN
                let f = FeedStandIn(session: session)
                feed = f
                for i in 0..<pieces {
                    let piece = words[i % words.count] + " \(i) "
                    let start = DispatchTime.now().uptimeNanoseconds
                    session.log.applyPiece(piece)
                    // The feed drains once per main-actor turn; a piece per turn is the worst case.
                    let mid = DispatchTime.now().uptimeNanoseconds
                    f.drain()
                    let end = DispatchTime.now().uptimeNanoseconds
                    loopNanos += end - start
                    drainNanos += end - mid
                }
                _ = await f.finish()
                // JOURNAL-END
            } else {
                for i in 0..<pieces {
                    let piece = words[i % words.count] + " \(i) "
                    let start = DispatchTime.now().uptimeNanoseconds
                    session.log.applyPiece(piece)
                    loopNanos += DispatchTime.now().uptimeNanoseconds - start
                }
            }
            _ = feed
            if rep == 0 { continue } // warm-up
            perPiece.append(Double(loopNanos) / Double(pieces) / 1e6)
            drainShare.append(Double(drainNanos) / Double(pieces) / 1e6)
        }
        let stats = BenchFormat.stats(perPiece)
        print(String(format: "%@: median %.5f ms/piece [min %.5f, max %.5f]", client ? "client attached" : "no client", stats.median, stats.min, stats.max))
        var result = [("perPieceMs", stats)]
        if client {
            let drains = BenchFormat.stats(drainShare)
            print(String(format: "  of which drain + hand-off: median %.5f ms/piece", drains.median))
            result.append(("drainMs", drains))
        }
        return result
    }

    @MainActor static func snapshotMetrics(_ base: ChatLog, reps: Int) -> [(String, BenchStats)] {
        // JOURNAL-BEGIN
        var mainActor: [Double] = []
        var encode: [Double] = []
        for _ in 0...reps {
            let session = SessionStandIn(log: base)
            let start = DispatchTime.now().uptimeNanoseconds
            // attach: the journal goes on (the real feed also drains first; nothing is journaled yet, so that is a no-op), then the last 20
            // blocks are clipped and mapped, and the snapshot is built.
            session.log.journaling = true
            let all = session.log.blocks
            let count = max(0, min(20, all.count))
            let tail = all.suffix(count).map { RemoteBlock.clipped(StoredBlock($0)) }
            let first = all.first { if case .user = $0 { true } else { false } }
            let snapshot = RemoteSnapshot(chatID: UUID(), title: ChatRecord.title(from: first.map { [StoredBlock($0)] } ?? []), modelName: "bench",
                                          card: TaskCard(), blocks: tail, hasMoreBefore: all.count > count, flags: RemoteFlags(),
                                          permissionLevel: nil, loadLine: nil)
            let mid = DispatchTime.now().uptimeNanoseconds
            // Encoding happens on the pump's task, off the main actor; timed for reference.
            let bytes = (try? ServerMessage.reply(id: 1, .snapshot(snapshot)).encodedLine().count) ?? 0
            let end = DispatchTime.now().uptimeNanoseconds
            session.log.journaling = false
            if bytes == 0 { print("encode failed") }
            mainActor.append(Double(mid - start) / 1e6)
            encode.append(Double(end - mid) / 1e6)
        }
        mainActor.removeFirst()
        encode.removeFirst()
        let main = BenchFormat.stats(mainActor), enc = BenchFormat.stats(encode)
        print(String(format: "attach snapshot main actor: median %.4f ms [min %.4f, max %.4f]", main.median, main.min, main.max))
        print(String(format: "snapshot encode (off main): median %.4f ms [min %.4f, max %.4f]", enc.median, enc.min, enc.max))
        return [("snapshotMainActorMs", main), ("snapshotEncodeOffMainMs", enc)]
        // JOURNAL-END
    }
}
