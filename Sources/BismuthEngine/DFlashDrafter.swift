import BismuthCore
import Foundation
import llama

/// How much of the positions a drafter's cache holds.
struct DraftCoverage {
    private(set) var length = 0
    /// A picture or video chunk was followed only in part. Nothing more is followed or guessed until the next `rewind`.
    private(set) var broken = false

    func covers(_ position: Int) -> Bool { !broken && length == position }
    /// What starts past `length` would leave a hole.
    func canFollow(from position: Int) -> Bool { !broken && position <= length }
    mutating func followed(to end: Int) { length = end }
    /// The cache from `position` on is gone.
    mutating func rewind(to position: Int) {
        length = min(length, max(0, position))
        broken = false
    }
    mutating func lose() { broken = true }
    /// The cache was put back from a saved one.
    mutating func restored(to position: Int) {
        length = max(0, position)
        broken = false
    }
}

/// The DFlash 2 selector's path. Row i of the lattice (i from 1) holds `topK` candidate ids, then for each candidate of the
/// position before a score for each of its own; position 1 follows the anchor, so any predecessor's scores will do there.
/// After llama.cpp's common/speculative.cpp (MIT).
func walkLattice(_ lattice: UnsafePointer<Float>, positions: Int, topK: Int, width: Int) -> [llama_token] {
    var predecessor = 0
    return (0..<positions).map { i in
        let row = lattice + (i + 1) * width
        let scores = row + topK + predecessor * topK
        var best = 0
        for k in 1..<topK where scores[k] > scores[best] { best = k }
        predecessor = best
        return llama_token(row[best])
    }
}

/// DFlash 2: a small model of its own that guesses a block of tokens at once from the model's layer inputs, set up and driven
/// as llama.cpp b13468's common/speculative.cpp does (MIT). Its cache is filled straight from the model's device buffer, so
/// every follow has to come right after the model's decode. Not thread safe. The target context must outlive it, and it must
/// be the only user of that context's layer input settings.
final class DFlashDrafter: Drafter {
    struct Unavailable: Error, CustomStringConvertible {
        var description: String
    }

    let fixedGuesses: Int?
    let isWindowed = true
    var length: Int { coverage.length }

    private var coverage = DraftCoverage()
    private let target: OpaquePointer
    /// Held so that it outlives `context`.
    private let draftModel: LlamaModel
    /// Its own cache, which a saved chat keeps beside the model's.
    let context: OpaquePointer
    private let batch: OpaquePointer
    private let contextLength: Int
    private let microBatch: Int
    private let layers: [UInt32]
    private let topK: Int
    private let width: Int
    private let mask: llama_token

    /// How far it guesses: always 7, a block of 4 costing as much, or what `BISMUTH_ENGINE_MTP` fixes.
    static func guesses(environment: [String: String]) -> Int {
        DraftPlanner.fixedCount(environment: environment) ?? DraftPlanner.maximum
    }

    /// Why this drafter cannot work beside that model; nil when it can.
    static func mismatch(isDFlash2: Bool, draftVocab: Int, targetVocab: Int, draftWidth: Int, targetWidth: Int,
                         targetLayerIDs: [Int], targetLayers: Int, selectorTopK: Int) -> String? {
        if !isDFlash2 || selectorTopK <= 0 { return "the file is not a DFlash 2 drafter" }
        if draftVocab != targetVocab { return "the drafter's vocabulary differs from the model's" }
        if draftWidth != targetWidth { return "the drafter's width differs from the model's" }
        if targetLayerIDs.isEmpty || !targetLayerIDs.allSatisfy({ (0..<targetLayers).contains($0) }) {
            return "the drafter reads layers the model does not have"
        }
        return nil
    }

    /// Throws why it cannot start. The target context must be able to roll back `fixedGuesses` tokens.
    init(target: OpaquePointer, targetModel: LlamaModel, draft: LlamaModel) throws {
        let model = draft.pointer
        let count = Int(llama_model_target_layer_ids_n(model))
        let ids = llama_model_target_layer_ids(model).map { ids in (0..<count).map { Int(ids[$0]) } } ?? []
        let topK = Int(llama_model_dflash_selector_top_k(model))
        let width = Int(llama_model_n_embd(model))
        if let why = Self.mismatch(isDFlash2: llama_model_dflash_variant(model) == LLAMA_DFLASH_VARIANT_DFLASH2,
                                   draftVocab: Int(llama_vocab_n_tokens(draft.vocab)),
                                   targetVocab: Int(llama_vocab_n_tokens(targetModel.vocab)),
                                   draftWidth: width, targetWidth: Int(llama_model_n_embd(targetModel.pointer)),
                                   targetLayerIDs: ids, targetLayers: Int(llama_model_n_layer(targetModel.pointer)),
                                   selectorTopK: topK) {
            throw Unavailable(description: why)
        }
        var params = llama_context_default_params()
        params.n_ctx = llama_n_ctx(target)
        params.type_k = GGML_TYPE_F16
        params.type_v = GGML_TYPE_F16
        params.n_threads = LlamaRuntime.threadCount
        params.n_threads_batch = LlamaRuntime.threadCount
        params.no_perf = true
        params.n_batch = llama_n_batch(target)
        params.n_ubatch = llama_n_ubatch(target)
        params.swa_full = true  // no sliding-window pruning, so it can go back to a checkpoint
        params.ctx_other = target
        guard let context = llama_init_from_model(model, params) else {
            let cause = LlamaRuntime.takeLastError()
            throw Unavailable(description: "could not create its context\(cause.isEmpty ? "" : ": \(cause)")")
        }
        guard let batch = llama_batch_ext_init(context) else {
            llama_free(context)
            throw Unavailable(description: "could not create its batch")
        }
        self.target = target
        self.draftModel = draft
        self.context = context
        self.batch = batch
        self.contextLength = min(Int(llama_n_ctx(context)), Int(llama_n_ctx(target)))
        self.microBatch = max(1, Int(llama_n_ubatch(context)))
        self.layers = ids.map { UInt32($0) }
        self.topK = topK
        self.width = width
        self.mask = llama_vocab_mask(draft.vocab)
        self.fixedGuesses = Self.guesses(environment: ProcessInfo.processInfo.environment)

        llama_set_embeddings_nextn(context, true, false)  // the selector's lattice
        llama_set_causal_attn(context, false)  // the masks of a block see each other
        // Makes the model write the drafter's layer inputs to the device with every decode.
        for layer in layers { llama_set_embeddings_layer_inp(target, layer, true) }
        llama_set_embeddings_layer_inp_dev(target, true)
        guard llama_supports_embd_row(context) else {
            release()
            throw Unavailable(description: "it cannot read the model's layer inputs on the GPU")
        }
    }

    private var released = false

    private func release() {
        guard !released else { return }
        released = true
        llama_set_embeddings_layer_inp_dev(target, false)
        for layer in layers { llama_set_embeddings_layer_inp(target, layer, false) }
        llama_batch_ext_free(batch)
        llama_free(context)
    }

    deinit { release() }

    func mark() -> DraftMark { DraftMark(position: length, state: []) }

    func covers(_ position: Int) -> Bool { coverage.covers(position) }

    func follow(tokens: ArraySlice<llama_token>, from position: Int) -> Bool {
        guard coverage.canFollow(from: position) else { return false }
        return follow(count: tokens.count, end: position + tokens.count) { k in
            let part = llama_pos(position + k)
            return (part, part, part, 0)
        }
    }

    /// The rows are those of the model's decode of the sub-batch, as for text; only the positions come from the chunk.
    func follow(embeddings: mtmd_helper_embd_batch, chunkStart: Int, nextPosition: Int) -> Bool {
        let count = Int(embeddings.n_tokens)
        let sections = Int(embeddings.n_pos)
        guard coverage.canFollow(from: chunkStart) else { return false }
        /// Sub-batches already followed have set `length` past the chunk's start: take them back.
        func fail() -> Bool {
            rewind(to: chunkStart, mark: nil)
            coverage.lose()
            return false
        }
        guard count > 0, sections > 0, let pos = embeddings.pos else { return fail() }
        // Positions are section-major: all of the first section, then all of the second.
        let followed = follow(count: count, end: nextPosition) { k in
            sections >= 4 ? (pos[k], pos[count + k], pos[2 * count + k], pos[3 * count + k]) : (pos[k], pos[k], pos[k], 0)
        }
        return followed || fail()
    }

    /// Puts the first `count` rows of the model's last decode into the cache. `position` gives row k's four position parts.
    /// Without causal attention the drafter takes at most its micro-batch in one call, and the model's decode of a prompt
    /// holds more rows than that.
    private func follow(count: Int, end: Int, position: (Int) -> (llama_pos, llama_pos, llama_pos, llama_pos)) -> Bool {
        for rows in Self.parts(of: count, atMost: microBatch) {
            llama_batch_ext_clear(batch)
            var accepted = true
            for k in rows where accepted {
                let index = llama_batch_ext_add_embd_row(batch, 0, Int32(k))
                accepted = index >= 0
                if accepted { setPosition(index, position(k)) }
            }
            guard accepted, run() else {
                remove(from: length)  // earlier parts too
                return false
            }
        }
        if count > 0 { coverage.followed(to: end) }
        return true
    }

    /// `count` rows in runs of at most `size`, in order.
    static func parts(of count: Int, atMost size: Int) -> [Range<Int>] {
        stride(from: 0, to: max(0, count), by: max(1, size)).map { $0..<min($0 + max(1, size), count) }
    }

    func draft(after token: llama_token, at position: Int, count: Int) -> [llama_token] {
        // The target checks `token` and the guesses together, so the last guess needs a position too.
        let count = min(count, contextLength - position - 1)
        guard count > 0, covers(position) else { return [] }
        llama_batch_ext_clear(batch)
        for i in 0...count {
            let index = llama_batch_ext_add_token(batch, 0, i == 0 ? token : mask)
            guard index >= 0 else { return [] }
            let part = llama_pos(position + i)
            setPosition(index, (part, part, part, 0))
            llama_batch_ext_set_output_logits(batch, index, false)
        }
        var guesses: [llama_token] = []
        if run(), let lattice = llama_get_embeddings_nextn(context) {
            guesses = walkLattice(lattice, positions: count, topK: topK, width: width)
        }
        remove(from: position)  // the block
        return guesses
    }

    func rewind(to position: Int, mark: DraftMark?) {
        remove(from: max(0, position))
        coverage.rewind(to: position)
    }

    func restored(to position: Int, mark: DraftMark?) { coverage.restored(to: position) }

    /// A text position in all of the up to four parts M-RoPE reads.
    private func setPosition(_ index: Int32, _ parts: (llama_pos, llama_pos, llama_pos, llama_pos)) {
        var parts = [parts.0, parts.1, parts.2, parts.3]
        llama_batch_ext_set_pos(batch, index, &parts)
    }

    /// Waits for the work: the next decode of the model overwrites the rows this one read.
    private func run() -> Bool {
        guard llama_process(context, LLAMA_PROCESS_TYPE_DECODE, batch) == 0 else { return false }
        llama_synchronize(context)
        return true
    }

    /// Drops the cache from `position` on. When that is refused, everything goes and `length` shows it.
    private func remove(from position: Int) {
        let memory = llama_get_memory(context)
        if !llama_memory_seq_rm(memory, 0, llama_pos(position), -1) {
            llama_memory_clear(memory, false)
            coverage.rewind(to: 0)
        }
    }
}
