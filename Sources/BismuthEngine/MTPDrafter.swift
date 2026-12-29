import Accelerate
import BismuthCore
import Foundation
import llama

/// The model's MTP layer as a second llama context: it guesses the next tokens, and the model's own context checks them.
/// Its cache must cover the same positions as the model's. Each entry pairs a token with the model's hidden state of the
/// token before it, so the drafter keeps the newest hidden state between calls. Not thread safe. The target context must
/// outlive it, and it must be the only user of that context's NextN settings.
final class MTPDrafter: Drafter {
    typealias Mark = DraftMark
    /// The planner picks how far it guesses.
    let fixedGuesses: Int? = nil
    let isWindowed = false

    /// Positions its cache covers.
    private(set) var length = 0
    /// A picture or video chunk was followed only in part. Nothing more is followed or guessed until the next `rewind`.
    private var broken = false

    private let target: OpaquePointer
    /// The separate MTP file's model, nil when the layer is in the model file. Held so it outlives `context`.
    private let file: LlamaModel?
    /// Its own cache, which a saved chat keeps beside the model's.
    let context: OpaquePointer
    private let batch: OpaquePointer
    private let contextLength: Int
    private let width: Int
    /// The width of an embedding the MTP context reads.
    private let inputWidth: Int
    private let vocabSize: Int
    /// The free row of the target's device buffer, where the saved state goes before a `follow`.
    private let stateRow: Int
    /// True when the hidden states are read straight from the target's device buffer, false when they come through host memory.
    private let onDevice: Bool
    /// The target's hidden state of the last followed token; zeros when unknown.
    private var state: [Float]

    /// nil, with one line on stderr, when the context can't be made or the layer's width differs from the model's.
    /// `file` nil means the layer is in `targetModel`, which then has to be loaded with `loadMTP`.
    init?(target: OpaquePointer, targetModel: LlamaModel, file: LlamaModel?, contextLength: Int, kvCache: KVCacheType) {
        let head = file ?? targetModel
        let width = Int(llama_model_n_embd_nextn(head.pointer))
        let vocabSize = Int(llama_vocab_n_tokens(head.vocab))
        guard llama_model_n_layer_nextn(head.pointer) > 0, width > 0 else {
            Self.off("the model has no MTP layer")
            return nil
        }
        // A guess has to be a token the model knows, so the vocabularies must match too.
        guard width == Int(llama_model_n_embd_nextn(targetModel.pointer)),
              vocabSize == Int(llama_vocab_n_tokens(targetModel.vocab)) else {
            Self.off("the MTP layer belongs to a different model")
            return nil
        }
        var params = LlamaGeneration.contextParams(contextLength: UInt32(clamping: contextLength), kvCache: kvCache)
        params.ctx_type = LLAMA_CONTEXT_TYPE_MTP
        params.ctx_other = target
        params.n_rs_seq = 0
        params.n_seq_max = 1
        params.n_ubatch = llama_n_ubatch(target)
        params.kv_unified = true
        guard let context = llama_init_from_model(head.pointer, params) else {
            let cause = LlamaRuntime.takeLastError()
            Self.off("could not create its context\(cause.isEmpty ? "" : ": \(cause)")")
            return nil
        }
        guard let batch = llama_batch_ext_init(context) else {
            llama_free(context)
            Self.off("could not create its batch")
            return nil
        }
        self.target = target
        self.file = file
        self.context = context
        self.batch = batch
        self.contextLength = Int(llama_n_ctx(context))
        self.width = width
        self.inputWidth = Int(llama_model_n_embd_inp(head.pointer))
        self.vocabSize = vocabSize
        self.stateRow = Int(llama_n_batch(target))
        self.state = [Float](repeating: 0, count: width)

        llama_set_embeddings_nextn(target, true, false)  // every token's hidden state, for `follow`
        llama_set_embeddings_nextn(context, true, true)  // the guessed token's, for the next guess
        var onDevice = llama_set_embeddings_nextn_dev(target, true)
        if onDevice { onDevice = llama_set_ctx_state_src(context, target) }
        if !onDevice {
            llama_set_ctx_state_src(context, nil)
            llama_set_embeddings_nextn_dev(target, false)
        }
        self.onDevice = onDevice
    }

    deinit {
        if onDevice {
            llama_set_ctx_state_src(context, nil)
            llama_set_embeddings_nextn_dev(target, false)
        }
        llama_set_embeddings_nextn(target, false, false)
        llama_batch_ext_free(batch)
        llama_free(context)
    }

    func mark() -> Mark { Mark(position: length, state: state) }

    /// True when the cache covers exactly `position` positions, so guesses can go on from there.
    func covers(_ position: Int) -> Bool { !broken && length == position }

    /// Reads tokens the target has just decoded. `tokens` must be the first entries of the target's last batch, in order,
    /// starting at `position`. False leaves the cache as it was, and is the answer when `position` is past `length`
    /// (see `canFollow`).
    func follow(tokens: ArraySlice<llama_token>, from position: Int) -> Bool {
        guard Self.canFollow(from: position, length: length, broken: broken) else { return false }
        return follow(count: tokens.count, end: position + tokens.count) { k in
            let index = llama_batch_ext_add_token(batch, 0, tokens[tokens.startIndex + k])
            guard index >= 0 else { return nil }
            var pos = llama_pos(position + k)
            llama_batch_ext_set_pos(batch, index, &pos)
            return index
        }
    }

    /// The same for a sub-batch of picture or video embeddings the target has just decoded. `chunkStart` is where the
    /// whole chunk starts and `nextPosition` where the target goes on after it (its start plus
    /// `mtmd_input_chunk_get_n_pos`), which the sub-batch does not tell: an M-RoPE picture spans more positions than its
    /// entries show. `length` becomes it, so the text that follows is accepted. After a false, nothing of the chunk is
    /// kept and nothing more is followed or guessed until the next `rewind`.
    func follow(embeddings: mtmd_helper_embd_batch, chunkStart: Int, nextPosition: Int) -> Bool {
        let count = Int(embeddings.n_tokens)
        let positionsPerToken = Int(embeddings.n_pos)
        let rowWidth = Int(embeddings.n_embd)
        guard Self.canFollow(from: chunkStart, length: length, broken: broken) else { return false }
        /// Sub-batches already followed have set `length` past the chunk's start: take them back.
        func fail() -> Bool {
            rewind(to: chunkStart, mark: nil)
            broken = true
            return false
        }
        // An MTP file whose inputs are another width can't read the target's embeddings.
        guard count > 0, positionsPerToken > 0, rowWidth == inputWidth, let data = embeddings.embd,
              let positions = embeddings.pos else { return fail() }
        // Positions are section-major: all of the first section, then all of the second.
        var pos = [llama_pos](repeating: 0, count: positionsPerToken)
        let followed = follow(count: count, end: nextPosition) { k in
            let index = llama_batch_ext_add_embd(batch, 0, llama_embd(data: data + k * rowWidth, n_rows: 1, n_embd: rowWidth))
            guard index >= 0 else { return nil }
            for section in 0..<positionsPerToken { pos[section] = positions[section * count + k] }
            llama_batch_ext_set_pos(batch, index, pos)
            return index
        }
        return followed || fail()
    }

    /// Entry `k` gets the hidden state of the target batch's entry `k - 1`, the first one the saved state. `add` puts
    /// entry `k` into the batch and returns its index.
    private func follow(count: Int, end: Int, add: (Int) -> Int32?) -> Bool {
        guard count > 0 else { return true }
        llama_batch_ext_clear(batch)
        let rows: UnsafeMutablePointer<Float>?
        if onDevice {
            guard llama_set_embeddings_nextn_rows(target, Int64(stateRow), 1, state) else { return false }
            rows = nil
        } else {
            guard let host = llama_get_embeddings_nextn(target) else { return false }
            rows = host
        }
        // The batch may keep pointers to the state until it is processed.
        let decoded = state.withUnsafeBufferPointer { saved -> Bool in
            for k in 0..<count {
                guard let index = add(k) else { return false }
                if let rows {
                    let row = k == 0 ? saved.baseAddress : UnsafePointer(rows + (k - 1) * width)
                    guard llama_batch_ext_set_embd_state(batch, index, llama_embd(data: row, n_rows: 1, n_embd: width)) else { return false }
                } else {
                    guard llama_batch_ext_set_embd_state_row(batch, index, Int32(k == 0 ? stateRow : k - 1)) else { return false }
                }
            }
            return llama_process(context, LLAMA_PROCESS_TYPE_DECODE, batch) == 0
        }
        guard decoded else {
            remove(from: length)
            return false
        }
        // Keep the last followed token's own hidden state for what comes next.
        if let rows {
            state.withUnsafeMutableBufferPointer { $0.baseAddress?.update(from: rows + (count - 1) * width, count: width) }
        } else if !llama_get_embeddings_nextn_rows(target, Int64(count - 1), 1, &state) {
            state = [Float](repeating: 0, count: width)
        }
        length = end
        return true
    }

    /// Up to `count` guesses for what follows `token`, which sits at `position` and has not been followed yet. Always the
    /// top choice. The cache and the saved state are as before afterwards. Empty when the cache doesn't reach `position`.
    func draft(after token: llama_token, at position: Int, count: Int) -> [llama_token] {
        // The target checks `token` and the guesses together, so the last guess needs a position too.
        let count = min(count, contextLength - position - 1)
        guard count > 0, covers(position) else { return [] }
        var guesses: [llama_token] = []
        var token = token
        var hidden = state
        while guesses.count < count {
            llama_batch_ext_clear(batch)
            let index = llama_batch_ext_add_token(batch, 0, token)
            guard index >= 0 else { break }
            var pos = llama_pos(position + guesses.count)
            llama_batch_ext_set_pos(batch, index, &pos)
            llama_batch_ext_set_output_logits(batch, index, true)
            let decoded = hidden.withUnsafeBufferPointer { row -> Bool in
                guard llama_batch_ext_set_embd_state(batch, index, llama_embd(data: row.baseAddress, n_rows: 1, n_embd: width)) else { return false }
                return llama_process(context, LLAMA_PROCESS_TYPE_DECODE, batch) == 0
            }
            guard decoded, let logits = llama_get_logits_ith(context, index) else { break }
            var best: Float = 0
            var top: vDSP_Length = 0
            vDSP_maxvi(logits, 1, &best, &top, vDSP_Length(vocabSize))
            token = llama_token(top)
            guesses.append(token)
            if guesses.count < count {
                guard let next = llama_get_embeddings_nextn_ith(context, index) else { break }
                hidden.withUnsafeMutableBufferPointer { $0.baseAddress?.update(from: next, count: width) }
            }
        }
        remove(from: position)
        return guesses
    }

    /// Forgets everything from `position` on; `mark` supplies the hidden state to go on with, zeros without one.
    func rewind(to position: Int, mark: Mark?) {
        remove(from: max(0, position))
        length = min(length, max(0, position))
        broken = false
        state = mark?.state ?? [Float](repeating: 0, count: width)
    }

    func reset() { rewind(to: 0, mark: nil) }

    func restored(to position: Int, mark: Mark?) {
        length = max(0, position)
        broken = false
        state = Self.hidden(mark, width: width)
    }

    /// The mark's hidden state, zeros without one of this width: llama.cpp reads `width` floats from it.
    static func hidden(_ mark: Mark?, width: Int) -> [Float] {
        if let state = mark?.state, state.count == width { state } else { [Float](repeating: 0, count: width) }
    }

    /// Drops the cache from `position` on. When that is refused, everything goes and `length` shows it.
    private func remove(from position: Int) {
        let memory = llama_get_memory(context)
        if !llama_memory_seq_rm(memory, 0, llama_pos(position), -1) {
            llama_memory_clear(memory, false)
            length = 0
        }
    }

    private static func off(_ reason: String) {
        EngineState.diagnostic("\(BenchMTP.offPrefix): \(reason)")
    }
}
