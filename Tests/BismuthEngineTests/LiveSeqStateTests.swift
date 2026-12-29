import BismuthCore
import Foundation
import Testing
import llama
@testable import BismuthEngine

/// A real model's saved state, cut into pieces, joined and restored. Gated by `BISMUTH_LIVE=1`; run one model at a time:
/// `BISMUTH_LIVE=1 BISMUTH_TEST_STATE_MODEL=<gguf> swift test -j 2 --no-parallel --filter LiveSeqStateTests`.
/// - `BISMUTH_TEST_STATE_MODEL`: the model; every test needs it.
/// - `BISMUTH_TEST_STATE_MTP`: `1` for the model's own MTP layer, or its `mtp-*.gguf`.
/// - `BISMUTH_TEST_DFLASH`: its DFlash 2 drafter.
/// - `BISMUTH_TEST_STATE_PROJECTOR`: its projector.
/// - `BISMUTH_TEST_STATE_CACHE`: the cache type, `q8_0` unless given.
/// Each test is skipped when a variable it needs is missing. Numbers are on the `LIVE_STATE` lines.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1")) struct LiveSeqStateTests {
    static var path: String { LiveMTPTests.variable("BISMUTH_TEST_STATE_MODEL") }
    static var mtp: String { LiveMTPTests.variable("BISMUTH_TEST_STATE_MTP") }
    static var drafter: String { LiveMTPTests.variable("BISMUTH_TEST_DFLASH") }
    static var projector: String { LiveMTPTests.variable("BISMUTH_TEST_STATE_PROJECTOR") }
    static var cache: KVCacheType { KVCacheType(rawValue: LiveMTPTests.variable("BISMUTH_TEST_STATE_CACHE")) ?? .q8_0 }

    private static let piece = 512
    private static let replyLength = 40

    @Test(.enabled(if: !path.isEmpty)) func restoredStateWritesTheSameReply() throws {
        let loaded = try Self.load()
        try Self.compare("plain", loaded)
    }

    @Test(.enabled(if: !path.isEmpty && !mtp.isEmpty)) func restoredStateWithMTPGuessesAsBefore() throws {
        let loaded = try Self.load(mtp: true)
        try Self.compare("mtp", loaded, drafting: .mtp)
    }

    @Test(.enabled(if: !path.isEmpty && !drafter.isEmpty)) func restoredStateWithDFlashGuessesAsBefore() throws {
        let loaded = try Self.load(dflash: true)
        try Self.compare("dflash", loaded, drafting: .dflash)
    }

    @Test(.enabled(if: !path.isEmpty && !projector.isEmpty)) func restoredStateWithAPictureWritesTheSameReply() throws {
        let loaded = try Self.load(mtp: !Self.mtp.isEmpty)
        try Self.withPicture(loaded) { vision in
            try Self.compare("picture", loaded, vision: vision)
            if !Self.mtp.isEmpty { try Self.compare("picture mtp", loaded, drafting: .mtp, vision: vision) }
        }
    }

    @Test(.enabled(if: !path.isEmpty)) func anEarlierPointRestoresIntoAFreshContext() throws {
        let loaded = try Self.load()
        try Self.compareEarlier("earlier", loaded)
    }

    @Test(.enabled(if: !path.isEmpty && !mtp.isEmpty)) func anEarlierPointRestoresIntoAFreshContextWithMTP() throws {
        let loaded = try Self.load(mtp: true)
        try Self.compareEarlier("earlier mtp", loaded, drafting: .mtp)
    }

    @Test(.enabled(if: !path.isEmpty && !drafter.isEmpty)) func anEarlierPointRestoresIntoAFreshContextWithDFlash() throws {
        let loaded = try Self.load(dflash: true)
        try Self.compareEarlier("earlier dflash", loaded, drafting: .dflash)
    }

    @Test(.enabled(if: !path.isEmpty && !projector.isEmpty)) func anEarlierPointAfterAPictureRestoresIntoAFreshContext() throws {
        let loaded = try Self.load(mtp: !Self.mtp.isEmpty)
        try Self.withPicture(loaded) { vision in
            try Self.compareEarlier("earlier picture", loaded, vision: vision)
            if !Self.mtp.isEmpty { try Self.compareEarlier("earlier picture mtp", loaded, drafting: .mtp, vision: vision) }
        }
    }

    /// The pieces of a beginning two prompts share. A difference is reported, not failed: a piece is named by its tokens.
    @Test(.enabled(if: !path.isEmpty)) func pieceBytesDoNotDependOnWhatFollows() throws {
        let loaded = try Self.load()
        func read(_ target: Int) throws -> (tokens: [llama_token], state: SeqState) {
            let generation = try Self.generation(loaded)
            let prompt = try Self.material(generation, atLeast: target)
            try Self.read(generation, prompt)
            let blob = try Self.save(generation.context)
            return (try generation.tokenize(prompt),
                    try SeqState(blob, fixedBytes: Self.fixedBytes(generation.context)))
        }
        let short = try read(1500)
        let long = try read(3000)
        try #require(short.tokens.prefix(1024).elementsEqual(long.tokens.prefix(1024)))
        #expect(short.state.layout == long.state.layout)
        for start in [0, Self.piece] {
            let a = try [UInt8](short.state.cut(start..<start + Self.piece))
            let b = try [UInt8](long.state.cut(start..<start + Self.piece))
            #expect(a.count == b.count && !a.isEmpty)
            let differing = zip(a, b).count { $0 != $1 }
            print("LIVE_STATE piece \(start) bytes=\(a.count) differing=\(differing) first=\(zip(a, b).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? -1)")
        }
    }

    // MARK: - Loading

    private struct Loaded {
        var model: LlamaModel
        var mtpFile: LlamaModel?
        var draft: LlamaModel?
    }

    /// Loaded per test: a model still held when the process ends trips an assertion in ggml's Metal teardown.
    private static func load(mtp wantsMTP: Bool = false, dflash: Bool = false) throws -> Loaded {
        let file = wantsMTP && mtp != "1" ? mtp : nil
        let mtpFile = try file.map { try LlamaModel(path: $0, gpuLayers: -1, loadMTP: true) }
        return try Loaded(model: LlamaModel(path: path, gpuLayers: -1, loadMTP: wantsMTP && file == nil), mtpFile: mtpFile,
                          draft: dflash ? LlamaModel(path: drafter, gpuLayers: -1) : nil)
    }

    private enum Drafting { case none, mtp, dflash }

    private static func generation(_ loaded: Loaded, drafting: Drafting = .none) throws -> LlamaGeneration {
        let generation = try LlamaGeneration(model: loaded.model, contextLength: 8192, kvCache: cache, wantsMTP: drafting == .mtp,
                                             mtpFile: loaded.mtpFile, dflashModel: drafting == .dflash ? loaded.draft : nil)
        try #require((generation.mtp != nil) == (drafting == .mtp))
        try #require((generation.dflash != nil) == (drafting == .dflash), "\(generation.dflashFailure ?? "")")
        // The same guess count in both runs, so that they batch alike.
        if drafting == .mtp { generation.draftPlanner = DraftPlanner(fixed: 4) }
        return generation
    }

    private static func withPicture(_ loaded: Loaded, _ body: ((VisionSupport, String)) throws -> Void) throws {
        let vision = try #require(VisionSupport(projectorPath: projector, model: loaded.model))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-state-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body((vision, try LiveVisionTests.writeFixture(in: directory).path))
    }

    // MARK: - Prompts

    /// Made-up text of at least `target` tokens. A shorter one is the beginning of a longer one.
    private static func material(_ generation: LlamaGeneration, atLeast target: Int) throws -> String {
        var text = "<|im_start|>user\n"
        var number = 0
        while try generation.tokenize(text).count < target {
            for _ in 0..<8 {
                number += 1
                text += "Warehouse \(number) takes deliveries on \(["Monday", "Tuesday", "Wednesday", "Thursday", "Friday"][number % 5]) "
                    + "and holds \(number * 37 + 11) pallets; with fewer than \(number + 4) free, lorries wait in yard \(number % 7).\n"
            }
        }
        return text
    }

    private static let ending = "Copy the first three warehouse lines word for word.<|im_end|>\n"
    /// Another way on from the same beginning.
    private static let otherEnding = "Which yard do lorries wait in for warehouse 12? Then copy its line word for word.<|im_end|>\n"
    private static let answer = "<|im_start|>assistant\n<think>\n\n</think>\n\n"

    /// The prompt with the picture, when there is one, in the middle of the text, so that there are cells on both sides.
    private static func placing(_ vision: (VisionSupport, String)?, in prompt: String) throws -> String {
        guard let vision else { return prompt }
        var prompt = prompt
        let middle = try #require(prompt.range(of: "Warehouse 40 "))
        prompt.insert(contentsOf: vision.0.marker + "\n", at: middle.lowerBound)
        return prompt
    }

    // MARK: - Reading and writing

    private static func read(_ generation: LlamaGeneration, _ prompt: String, vision: (VisionSupport, String)? = nil) throws {
        let result = try generation.run(prompt: prompt, sampling: LiveMTPTests.seeded(0, temperature: 0), vision: vision?.0,
                                        inputs: vision.map { [.picture($0.1)] } ?? [], isCancelled: { false }, emit: { _ in })
        try #require(result.stopReason == .maxTokens)
    }

    private struct Written {
        var tokens: [llama_token] = []
        /// How far the best score was ahead of the second at each pick.
        var gaps: [Float] = []
        var cached = 0
        var drafted = 0
        var accepted = 0
        var share: Double { drafted > 0 ? Double(accepted) / Double(drafted) : 0 }
    }

    /// Writes the reply to `prompt` at temperature 0.
    private static func write(_ generation: LlamaGeneration, _ prompt: String, vision: (VisionSupport, String)?) throws -> Written {
        var written = Written()
        let vocab = generation.model.vocab
        let vocabSize = Int(llama_vocab_n_tokens(vocab))
        generation.observePick = { token, logits in
            var best = -Float.infinity, second = -Float.infinity
            // End tokens are banned here, so they are no rival.
            for index in 0..<vocabSize where logits[index] > second && !llama_vocab_is_eog(vocab, llama_token(index)) {
                if logits[index] > best { (best, second) = (logits[index], best) } else { second = logits[index] }
            }
            written.tokens.append(token)
            written.gaps.append(best - second)
        }
        defer { generation.observePick = nil }
        var sampling = LiveMTPTests.seeded(replyLength, temperature: 0)
        sampling.ignoreEOS = true
        let result = try generation.run(prompt: prompt, sampling: sampling, vision: vision?.0,
                                        inputs: vision.map { [.picture($0.1)] } ?? [], isCancelled: { false }, emit: { _ in })
        #expect(result.generatedTokens == replyLength)
        #expect(generation.rereads == 0)
        written.cached = result.cachedPromptTokens ?? 0
        written.drafted = result.draftedTokens ?? 0
        written.accepted = result.acceptedTokens ?? 0
        return written
    }

    /// Requires the restored reply to be the plain one, with the drafter guessing as well as before.
    private static func expectSame(_ label: String, _ plain: Written, _ restored: Written, drafting: Drafting) {
        print("LIVE_STATE \(label) same=\(plain.tokens == restored.tokens) drafted=\(plain.drafted)/\(restored.drafted) "
              + "accepted=\(plain.accepted)/\(restored.accepted) cached=\(plain.cached)/\(restored.cached)")
        if plain.tokens != restored.tokens {
            let first = zip(plain.tokens, restored.tokens).prefix { $0 == $1 }.count
            let gaps = [plain, restored].map { first < $0.gaps.count ? "\($0.gaps[first])" : "none" }
            print("LIVE_STATE \(label) first difference at \(first), best two apart by \(gaps[0]) plain, \(gaps[1]) restored")
        }
        #expect(plain.tokens == restored.tokens, "\(label)")
        if drafting != .none {
            #expect(restored.drafted > 0, "\(label)")
            #expect(abs(plain.share - restored.share) <= 0.05, "\(label): \(plain.share) and \(restored.share)")
        }
    }

    /// Reads the prompt, puts the state through a round trip when asked, and writes the reply to it.
    private static func reply(_ label: String, _ loaded: Loaded, drafting: Drafting, vision: (VisionSupport, String)?,
                              roundTrip: Bool) throws -> Written {
        let generation = try generation(loaded, drafting: drafting)
        let prompt = try placing(vision, in: material(generation, atLeast: 3000) + ending)
        try read(generation, prompt, vision: vision)
        let positions = LlamaGeneration.positionCount(of: generation.cachedItems[...])
        if roundTrip {
            try Self.roundTrip(label, generation.context, positions: positions, cutting: true)
            if let mtp = generation.mtp { try Self.roundTrip("\(label) drafter", mtp.context, positions: positions, cutting: true) }
            // DFlash 2 keeps a window of recent positions, which can't be cut: copied whole.
            if let dflash = generation.dflash { try Self.roundTrip("\(label) drafter", dflash.context, positions: positions, cutting: false) }
        }
        let written = try write(generation, prompt + answer, vision: vision)
        // The reply came from the state: everything read before was reused.
        #expect(written.cached == positions, "\(label)")
        return written
    }

    private static func compare(_ label: String, _ loaded: Loaded, drafting: Drafting = .none,
                                vision: (VisionSupport, String)? = nil) throws {
        let plain = try reply(label, loaded, drafting: drafting, vision: vision, roundTrip: false)
        let restored = try reply(label, loaded, drafting: drafting, vision: vision, roundTrip: true)
        expectSame(label, plain, restored, drafting: drafting)
    }

    // MARK: - An earlier point

    /// What would be on disk for a chat at position `position`, after the chat had moved on.
    private struct Point {
        var position = 0
        var items: [PromptItem] = []
        var lastPosition: llama_pos = 0
        var state = Data()
        var draftState: Data?
        var mark: DraftMark?
    }

    /// Takes what only fits the point at the end of a beginning, goes on reading and writing, and then cuts the rest of the
    /// point from that later state.
    private static func point(_ label: String, _ loaded: Loaded, drafting: Drafting,
                              vision: (VisionSupport, String)?) throws -> Point {
        let generation = try generation(loaded, drafting: drafting)
        let beginning = try material(generation, atLeast: 2000)
        try read(generation, placing(vision, in: beginning), vision: vision)
        var point = Point()
        point.items = generation.cachedItems
        point.position = LlamaGeneration.positionCount(of: point.items[...])
        try #require(point.position % piece != 0)
        point.lastPosition = llama_memory_seq_pos_max(llama_get_memory(generation.context), 0)

        let fixed = try fixed(generation.context)
        // For comparison only: a save does not hold the whole state of the point.
        let whole = try save(generation.context)
        point.mark = generation.drafter?.mark()
        let draftContext = generation.mtp?.context ?? generation.dflash?.context
        let draftFixed = generation.mtp != nil ? try draftContext.map { try Self.fixed($0) } : nil
        let draftWhole = try draftContext.map { try save($0) }

        let longer = try material(generation, atLeast: generation.tokenize(beginning).count + 1500)
        let written = try write(generation, placing(vision, in: longer + ending) + answer, vision: vision)
        // The later prompt began with the point's.
        try #require(written.cached == point.position)
        try #require(llama_memory_seq_pos_max(llama_get_memory(generation.context), 0) > point.lastPosition + 1500)

        point.state = try earlier(generation.context, end: point.position, fixed: fixed)
        let same = point.state == whole
        #expect(same, "\(label)")
        var report = "position=\(point.position) state=\(point.state.count) same_bytes=\(same) fixed=\(fixed.count)"
        if let mtp = generation.mtp, let draftFixed, let draftWhole {
            let state = try earlier(mtp.context, end: point.position, fixed: draftFixed)
            point.draftState = state
            #expect(state == draftWhole, "\(label) drafter")
            report += " drafter_at_P=\(state.count) drafter_same_bytes=\(state == draftWhole)"
        }
        if let dflash = generation.dflash, let draftWhole {
            // Copied whole at the point, since it can't be cut.
            point.draftState = draftWhole
            let later = try save(dflash.context).count
            report += " drafter_at_P=\(draftWhole.count) drafter_later=\(later) differs=\(later != draftWhole.count)"
        }
        print("LIVE_STATE \(label) \(report)")
        return point
    }

    /// Reads to the point, or puts it back into the new context, then goes on another way.
    private static func goOn(_ loaded: Loaded, drafting: Drafting, vision: (VisionSupport, String)?,
                             from point: Point, restoring: Bool) throws -> Written {
        let generation = try generation(loaded, drafting: drafting)
        let beginning = try material(generation, atLeast: 2000)
        if restoring {
            try set(generation.context, point.state)
            try #require(llama_memory_seq_pos_max(llama_get_memory(generation.context), 0) == point.lastPosition)
            generation.cachedItems = point.items
            if let drafter = generation.drafter, let context = generation.mtp?.context ?? generation.dflash?.context {
                try set(context, try #require(point.draftState))
                drafter.restored(to: point.position, mark: point.mark)
            }
        } else {
            try read(generation, placing(vision, in: beginning), vision: vision)
        }
        // Both now hold the same items, so both decode the other ending in the same batches.
        try #require(generation.cachedItems == point.items)
        return try write(generation, placing(vision, in: beginning + otherEnding) + answer, vision: vision)
    }

    private static func compareEarlier(_ label: String, _ loaded: Loaded, drafting: Drafting = .none,
                                       vision: (VisionSupport, String)? = nil) throws {
        // Each in its own context, released before the next is made.
        let point = try point(label, loaded, drafting: drafting, vision: vision)
        let restored = try goOn(loaded, drafting: drafting, vision: vision, from: point, restoring: true)
        let plain = try goOn(loaded, drafting: drafting, vision: vision, from: point, restoring: false)
        #expect(restored.cached == point.position, "\(label)")
        expectSame(label, plain, restored, drafting: drafting)
    }

    // MARK: - The state

    private static func save(_ context: OpaquePointer, flags: Int32 = LLAMA_STATE_SEQ_FLAGS_NONE) throws -> Data {
        let flags = llama_state_seq_flags(flags)
        let size = llama_state_seq_get_size_ext(context, 0, flags)
        try #require(size > 0)
        var data = Data(count: size)
        let written = data.withUnsafeMutableBytes {
            llama_state_seq_get_data_ext(context, $0.bindMemory(to: UInt8.self).baseAddress, size, 0, flags)
        }
        try #require(written == size)
        return data
    }

    private static func fixedBytes(_ context: OpaquePointer) -> Int {
        Int(llama_state_seq_get_size_ext(context, 0, llama_state_seq_flags(LLAMA_STATE_SEQ_FLAGS_PARTIAL_ONLY))) - 8
    }

    /// The recurrent part of sequence 0 as it is now.
    private static func fixed(_ context: OpaquePointer) throws -> Data {
        Data(try save(context, flags: LLAMA_STATE_SEQ_FLAGS_PARTIAL_ONLY).dropFirst(8))
    }

    /// The state at position `end`: the cells before it, cut from the state as it is now, with the recurrent part taken then.
    private static func earlier(_ context: OpaquePointer, end: Int, fixed: Data) throws -> Data {
        let state = try SeqState(try save(context), fixedBytes: fixedBytes(context))
        let cuts = try stride(from: 0, to: end, by: piece).map { try state.cut($0..<min($0 + piece, end)) }
        return try SeqState.join(layout: state.layout, cuts: cuts, fixed: fixed)
    }

    private static func set(_ context: OpaquePointer, _ state: Data) throws {
        let read = state.withUnsafeBytes {
            llama_state_seq_set_data_ext(context, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, 0, 0)
        }
        try #require(read == state.count)
    }

    /// Takes sequence 0's state, cuts and joins it when `cutting`, empties the context's memory and puts it back.
    private static func roundTrip(_ label: String, _ context: OpaquePointer, positions: Int, cutting: Bool) throws {
        func milliseconds(since start: ContinuousClock.Instant) -> String {
            String(format: "%.1f", start.duration(to: .now).seconds * 1000)
        }
        let memory = llama_get_memory(context)
        let last = llama_memory_seq_pos_max(memory, 0)
        var start = ContinuousClock.now
        let blob = try save(context)
        let copy = milliseconds(since: start)
        var restored = blob
        var report = "bytes=\(blob.count) positions=\(positions) copy=\(copy)ms"
        if cutting {
            let fixedBytes = fixedBytes(context)
            start = .now
            let state = try SeqState(blob, fixedBytes: fixedBytes)
            let end = (state.positions.max().map(Int.init) ?? 0) + 1
            let cuts = try stride(from: 0, to: end, by: piece).map { try state.cut($0..<$0 + piece) }
            let cut = milliseconds(since: start)
            let fixed = blob.subdata(in: state.fixed)
            start = .now
            restored = try SeqState.join(layout: state.layout, cuts: cuts, fixed: fixed)
            let join = milliseconds(since: start)
            // Cells that were written in position order come out as the same bytes.
            #expect(restored == blob, "\(label)")
            if fixedBytes > 0 {
                // A second reading of where the recurrent part is.
                let partial = try save(context, flags: LLAMA_STATE_SEQ_FLAGS_PARTIAL_ONLY)
                #expect(fixed == partial.dropFirst(8), "\(label)")
            }
            let split = blob.count - fixedBytes
            report += " cut=\(cut)ms join=\(join)ms same_bytes=\(restored == blob) ext=\(state.layout.ext) "
                + "cells=\(state.positions.count) pieces=\(cuts.count) fixed=\(fixedBytes) per_1000=\(split * 1000 / max(1, end))"
        }
        llama_memory_clear(memory, true)
        try #require(llama_memory_seq_pos_max(memory, 0) == -1)
        start = .now
        try set(context, restored)
        report += " set=\(milliseconds(since: start))ms"
        print("LIVE_STATE \(label) \(report)")
        try #require(llama_memory_seq_pos_max(memory, 0) == last, "\(label)")
    }
}
