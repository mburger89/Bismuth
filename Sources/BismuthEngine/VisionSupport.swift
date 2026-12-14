import CryptoKit
import Foundation
import BismuthCore
import llama

/// An owned `mtmd_input_chunks`: a prompt split into text and image chunks. Freed on deinit.
final class MediaPrompt: @unchecked Sendable {
    let chunks: OpaquePointer
    /// The chunks in order; an image is one entry however many tokens it takes.
    let items: [PromptItem]
    /// Per chunk, in order: whether it is an image and which `items` it covers (an image covers exactly one).
    let segments: [(isImage: Bool, items: Range<Int>)]
    /// KV cells the prompt takes (text tokens plus image tokens).
    let tokenCount: Int
    var chunkCount: Int { mtmd_input_chunks_size(chunks) }
    /// Positions the prompt spans; differs from `tokenCount` for M-RoPE models.
    let positionCount: Int

    init(chunks: OpaquePointer) throws {
        self.chunks = chunks
        var items: [PromptItem] = []
        var segments: [(isImage: Bool, items: Range<Int>)] = []
        for index in 0..<mtmd_input_chunks_size(chunks) {
            guard let chunk = mtmd_input_chunks_get(chunks, index) else { continue }
            switch mtmd_input_chunk_get_type(chunk) {
            case MTMD_INPUT_CHUNK_TYPE_TEXT:
                var count = 0
                if let tokens = mtmd_input_chunk_get_tokens_text(chunk, &count) {
                    let first = items.count
                    items.append(contentsOf: UnsafeBufferPointer(start: tokens, count: count).map { .token($0) })
                    segments.append((false, first..<items.count))
                }
            case MTMD_INPUT_CHUNK_TYPE_IMAGE:
                let id = mtmd_input_chunk_get_id(chunk).map { String(cString: $0) } ?? ""
                segments.append((true, items.count..<items.count + 1))
                items.append(.image(id: id, nPos: Int(mtmd_input_chunk_get_n_pos(chunk))))
            default:
                mtmd_input_chunks_free(chunks)
                throw LlamaEngineError(description: "This model can't read that kind of attachment.")
            }
        }
        self.items = items
        self.segments = segments
        self.tokenCount = mtmd_helper_get_n_tokens(chunks)
        self.positionCount = Int(mtmd_helper_get_n_pos(chunks))
    }

    deinit { mtmd_input_chunks_free(chunks) }
}

/// Runs its loader at most once, on first `get()`; a nil result is remembered, so a failed load is never retried.
final class LazyLoad<T: AnyObject>: @unchecked Sendable {
    private let lock = NSLock()
    private var loader: (() -> T?)?
    private var value: T?
    private(set) var failedFlag = false

    init(_ loader: @escaping () -> T?) { self.loader = loader }

    var hasFailed: Bool { lock.lock(); defer { lock.unlock() }; return failedFlag }

    func get() -> T? {
        lock.lock()
        defer { lock.unlock() }
        if let value { return value }
        guard let load = loader else { return nil }
        loader = nil
        value = load()
        failedFlag = value == nil
        return value
    }
}

/// The cheap check that a file is a multimodal projector: a GGUF whose `general.architecture` is `clip`. Reads the header
/// only, never tensors.
enum ProjectorCheck {
    static func isProjector(path: String) -> Bool {
        (try? GGUFReader.architecture(url: URL(fileURLWithPath: path))) == "clip"
    }
}

/// The multimodal projector of a loaded model: owns the `mtmd_context`. Not thread safe: tokenizing is, but encoding is
/// not, and the engine only evaluates on the generation queue.
final class VisionSupport: @unchecked Sendable {
    private let context: OpaquePointer
    private let model: LlamaModel
    /// The text that stands for one image in a prompt.
    let marker: String
    static var defaultMarker: String { String(cString: mtmd_default_marker()) }
    private let markerCString: UnsafeMutablePointer<CChar>

    /// nil when the projector does not load or cannot read images; one line goes to stderr and the model stays text-only.
    init?(projectorPath: String, model: LlamaModel) {
        _ = LlamaRuntime.shared
        _ = LlamaRuntime.takeLastError()
        let defaultMarker = String(cString: mtmd_default_marker())
        guard let cMarker = strdup(defaultMarker) else { return nil }
        var params = mtmd_context_params_default()
        params.use_gpu = true
        params.n_threads = Int32(LlamaRuntime.threadCount)
        params.print_timings = false
        params.media_marker = UnsafePointer(cMarker)
        guard let context = mtmd_init_from_file(projectorPath, model.pointer, params) else {
            free(cMarker)
            let cause = LlamaRuntime.takeLastError()
            EngineState.diagnostic("projector failed to load: \(cause.isEmpty ? "unknown error" : cause); model stays text-only")
            return nil
        }
        guard mtmd_support_vision(context) else {
            mtmd_free(context)
            free(cMarker)
            EngineState.diagnostic("projector has no vision input; model stays text-only")
            return nil
        }
        self.context = context
        self.model = model
        self.marker = defaultMarker
        self.markerCString = cMarker
    }

    deinit {
        mtmd_free(context)
        free(markerCString)
    }

    var usesMRope: Bool { mtmd_decode_use_mrope(context) }

    /// Splits `prompt` (with one marker per image) into text and image chunks and preprocesses the images, read whole
    /// from `imagePaths` in prompt order. Each bitmap's id is the SHA-256 hex of its file bytes.
    func tokenize(prompt: String, imagePaths: [String]) throws -> MediaPrompt {
        var bitmaps: [OpaquePointer] = []
        defer { bitmaps.forEach { mtmd_bitmap_free($0) } }
        for path in imagePaths {
            let name = URL(fileURLWithPath: path).lastPathComponent
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)), !data.isEmpty else {
                throw LlamaEngineError(description: "Couldn't read image \(name).")
            }
            let wrapper = data.withUnsafeBytes { raw in
                mtmd_helper_bitmap_init_from_buf(context, raw.bindMemory(to: UInt8.self).baseAddress, data.count, false,
                                                 mtmd_helper_init_opt_default())
            }
            guard let bitmap = wrapper.bitmap else {
                if let video = wrapper.video_ctx { mtmd_helper_video_free(video) }
                throw LlamaEngineError(description: "Couldn't read image \(name).")
            }
            if let video = wrapper.video_ctx {  // a clip, not a picture
                mtmd_helper_video_free(video)
                mtmd_bitmap_free(bitmap)
                throw LlamaEngineError(description: "Couldn't read image \(name).")
            }
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            mtmd_bitmap_set_id(bitmap, digest)
            bitmaps.append(bitmap)
        }
        guard let chunks = mtmd_input_chunks_init() else { throw LlamaEngineError(description: "could not create prompt chunks") }
        let special = LlamaGeneration.addSpecial(prompt: prompt, bosText: model.bosText)
        var utf8 = Array(prompt.utf8)
        let status: Int32 = utf8.withUnsafeMutableBytes { raw in
            let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self)
            var input = mtmd_input_text(text: base, text_len: raw.count, add_special: special, parse_special: true)
            var pointers: [OpaquePointer?] = bitmaps
            return mtmd_tokenize(context, chunks, &input, &pointers, pointers.count)
        }
        switch status {
        case 0:
            return try MediaPrompt(chunks: chunks)
        case 1:
            mtmd_input_chunks_free(chunks)
            throw LlamaEngineError(description: "The number of images doesn't match the number of image markers in the prompt.")
        default:
            mtmd_input_chunks_free(chunks)
            let names = imagePaths.map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: ", ")
            throw LlamaEngineError(description: "Couldn't read image \(names).")
        }
    }

    /// Encodes and decodes one chunk into sequence 0 at `position`; returns the position after it and the status.
    func evaluate(chunk index: Int, of prompt: MediaPrompt, context lctx: OpaquePointer, position: Int, batchSize: Int,
                  logitsLast: Bool) -> (next: Int, status: Int32) {
        guard let chunk = mtmd_input_chunks_get(prompt.chunks, index) else { return (position, -1) }
        // new_n_past is accumulated into, not assigned: it must start at the position the chunk is decoded at.
        var next = llama_pos(position)
        let status = mtmd_helper_eval_chunk_single(context, lctx, chunk, llama_pos(position), 0, Int32(batchSize), logitsLast, &next)
        return (Int(next), status)
    }
}
