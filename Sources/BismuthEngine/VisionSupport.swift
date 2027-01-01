import CryptoKit
import Foundation
import BismuthCore
import BismuthEngineCommon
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
    /// KV cells each image takes, in prompt order.
    let imageTokenCounts: [Int]

    init(chunks: OpaquePointer) throws {
        self.chunks = chunks
        var imageTokenCounts: [Int] = []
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
                imageTokenCounts.append(Int(mtmd_input_chunk_get_n_tokens(chunk)))
                items.append(.image(id: id, nPos: Int(mtmd_input_chunk_get_n_pos(chunk))))
            default:
                mtmd_input_chunks_free(chunks)
                throw LlamaEngineError(description: "This model can't read that kind of attachment.")
            }
        }
        self.items = items
        self.segments = segments
        self.imageTokenCounts = imageTokenCounts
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

    /// The projector's `clip.projector_type`, from the header; nil when it has none.
    /// A mixed-modality projector keeps it under `clip.vision.projector_type`.
    static func projectorType(path: String) -> String? {
        let url = URL(fileURLWithPath: path)
        if let type = (try? GGUFReader.string("clip.projector_type", url: url)) ?? nil { return type }
        return (try? GGUFReader.string("clip.vision.projector_type", url: url)) ?? nil
    }

    /// The vision patch size, from the header.
    static func patchSize(path: String) -> Int? {
        (try? GGUFReader.integer("clip.vision.patch_size", url: URL(fileURLWithPath: path))) ?? nil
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

    /// The params the context is created with. `image_min_tokens` is set only for a projector that needs a minimum
    /// (Qwen-VL: fewer image tokens make the model misread pictures); otherwise llama.cpp's own default stands.
    static func contextParams(projectorType: String?, threads: Int32, marker: UnsafePointer<CChar>?) -> mtmd_context_params {
        var params = mtmd_context_params_default()
        params.use_gpu = true
        params.n_threads = threads
        params.print_timings = false
        params.media_marker = marker
        if let minimum = ProjectorTokens.minimumImageTokens(projectorType: projectorType) {
            params.image_min_tokens = Int32(minimum)
        }
        return params
    }

    /// nil when the projector does not load or cannot read images; one line goes to stderr and the model stays text-only.
    init?(projectorPath: String, model: LlamaModel) {
        _ = LlamaRuntime.shared
        _ = LlamaRuntime.takeLastError()
        let defaultMarker = String(cString: mtmd_default_marker())
        guard let cMarker = strdup(defaultMarker) else { return nil }
        var params = Self.contextParams(projectorType: ProjectorCheck.projectorType(path: projectorPath),
                                        threads: Int32(LlamaRuntime.threadCount), marker: UnsafePointer(cMarker))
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

    /// A marked picture prompt in order: its texts and where the pictures go.
    enum Part: Equatable {
        case text(String)
        case media
    }

    /// Splits `prompt` at each marker (on bytes, as mtmd does), then each text at the mark. No text part is empty: two
    /// frames merge only when their parts are neighbours.
    static func parts(of prompt: String, marker: String, mark: Unicode.Scalar) -> [Part] {
        let bytes = Array(prompt.utf8)
        let needle = Array(marker.utf8)
        var out: [Part] = []
        var done = 0, at = 0
        func text(to end: Int) {
            out += PieceEncoding.pieces(String(decoding: bytes[done..<end], as: UTF8.self), mark: mark).map { .text($0) }
        }
        while !needle.isEmpty, at + needle.count <= bytes.count {
            if bytes[at..<(at + needle.count)].elementsEqual(needle) {
                text(to: at)
                out.append(.media)
                at += needle.count
                done = at
            } else {
                at += 1
            }
        }
        text(to: bytes.count)
        return out
    }

    /// Splits `prompt` (with one marker per picture, and per frame of each merged moment) into text and image chunks and
    /// preprocesses the media, read whole from `inputs` in prompt order. A picture's bitmap id is the SHA-256 hex of its
    /// file bytes. A merged moment's two frames are marked as video frames that may merge; mtmd gives the one chunk they
    /// become the id of the first frame only, so the first frame's id is the hash of both files' bytes, and the same two
    /// frames match across turns while no other pair can share it. A moment sent as a picture is hashed like a picture.
    ///
    /// With a `mark` (ControlTokenGuard) each piece of text is a part of its own, so what was marked stays text. mtmd
    /// tokenizes a part itself, so a tokenizer whose pieces need a prefix gets a zero-width space at each mark instead.
    func tokenize(prompt: String, inputs: [EngineReply.MediaInput], mark: Unicode.Scalar? = nil) throws -> MediaPrompt {
        var bitmaps: [OpaquePointer] = []
        defer { bitmaps.forEach { mtmd_bitmap_free($0) } }
        func bitmap(_ path: String, video: Bool) throws -> (bitmap: OpaquePointer, data: Data) {
            let name = URL(fileURLWithPath: path).lastPathComponent
            let failure = video ? "Couldn't read a frame of a video." : "Couldn't read image \(name)."
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)), !data.isEmpty else {
                throw LlamaEngineError(description: failure)
            }
            let wrapper = data.withUnsafeBytes { raw in
                mtmd_helper_bitmap_init_from_buf(context, raw.bindMemory(to: UInt8.self).baseAddress, data.count, false,
                                                 mtmd_helper_init_opt_default())
            }
            guard let bitmap = wrapper.bitmap else {
                if let video = wrapper.video_ctx { mtmd_helper_video_free(video) }
                throw LlamaEngineError(description: failure)
            }
            if let video = wrapper.video_ctx {  // a clip, not a picture
                mtmd_helper_video_free(video)
                mtmd_bitmap_free(bitmap)
                throw LlamaEngineError(description: failure)
            }
            return (bitmap, data)
        }
        func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }
        for input in inputs {
            switch input {
            case .picture(let path):
                let (bmp, data) = try bitmap(path, video: false)
                bitmaps.append(bmp)
                mtmd_bitmap_set_id(bmp, hex(SHA256.hash(data: data)))
            case .moment(let frames, let merged):
                if merged {
                    var hasher = SHA256()
                    let first = bitmaps.count
                    for path in frames {
                        let (bmp, data) = try bitmap(path, video: true)
                        bitmaps.append(bmp)  // freed with the rest, also when the next frame fails
                        hasher.update(data: data)
                        mtmd_bitmap_set_mergeable(bmp, true)
                        mtmd_bitmap_set_is_video(bmp, true)
                    }
                    let id = hex(hasher.finalize())
                    for bmp in bitmaps[first...] { mtmd_bitmap_set_id(bmp, id) }
                } else {
                    let (bmp, data) = try bitmap(frames[0], video: true)
                    bitmaps.append(bmp)
                    mtmd_bitmap_set_id(bmp, hex(SHA256.hash(data: data)))
                }
            }
        }
        guard let chunks = mtmd_input_chunks_init() else { throw LlamaEngineError(description: "could not create prompt chunks") }
        let special = LlamaGeneration.addSpecial(prompt: prompt, bosText: model.bosText)
        let status: Int32
        if let mark, model.pieceMode == .plain {
            let parts = Self.parts(of: prompt, marker: marker, mark: mark)
            // The parts call can't tell that markers and bitmaps differ in number.
            if parts.filter({ $0 == .media }).count != bitmaps.count {
                status = 1
            } else {
                status = tokenize(parts, bitmaps: bitmaps, into: chunks, addSpecial: special)
            }
        } else {
            var utf8 = Array(LlamaGeneration.hiding(mark, in: prompt).utf8)
            status = utf8.withUnsafeMutableBytes { raw in
                let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self)
                var input = mtmd_input_text(text: base, text_len: raw.count, add_special: special, parse_special: true)
                var pointers: [OpaquePointer?] = bitmaps
                return mtmd_tokenize(context, chunks, &input, &pointers, pointers.count)
            }
        }
        switch status {
        case 0:
            return try MediaPrompt(chunks: chunks)
        case 1:
            mtmd_input_chunks_free(chunks)
            throw LlamaEngineError(description: "The number of images doesn't match the number of image markers in the prompt.")
        default:
            mtmd_input_chunks_free(chunks)
            let hasVideo = inputs.contains { if case .moment = $0 { true } else { false } }
            let names = inputs.compactMap { input -> String? in
                if case .picture(let path) = input { URL(fileURLWithPath: path).lastPathComponent } else { nil }
            }.joined(separator: ", ")
            throw LlamaEngineError(description: names.isEmpty ? (hasVideo ? "Couldn't read a frame of a video." : "Couldn't read the images.")
                                                              : "Couldn't read image \(names).")
        }
    }

    /// `mtmd_tokenize_from_parts` over `parts`, whose media entries take `bitmaps` in order.
    private func tokenize(_ parts: [Part], bitmaps: [OpaquePointer], into chunks: OpaquePointer, addSpecial: Bool) -> Int32 {
        var buffers: [UnsafeMutableBufferPointer<CChar>] = []
        var texts: [UnsafeMutablePointer<mtmd_input_text>] = []
        var inputs: [UnsafeMutablePointer<mtmd_input_part>] = []
        defer {
            inputs.forEach { $0.deallocate() }
            texts.forEach { $0.deallocate() }
            buffers.forEach { $0.deallocate() }
        }
        var next = 0
        for part in parts {
            let input = UnsafeMutablePointer<mtmd_input_part>.allocate(capacity: 1)
            inputs.append(input)
            switch part {
            case .media:
                input.initialize(to: mtmd_input_part(text: nil, bitmap: bitmaps[next]))
                next += 1
            case .text(let string):
                let buffer = UnsafeMutableBufferPointer<CChar>.allocate(capacity: string.utf8.count)
                buffers.append(buffer)
                _ = buffer.initialize(from: string.utf8.lazy.map { CChar(bitPattern: $0) })
                let text = UnsafeMutablePointer<mtmd_input_text>.allocate(capacity: 1)
                texts.append(text)
                text.initialize(to: mtmd_input_text(text: buffer.baseAddress, text_len: buffer.count, add_special: false,
                                                    parse_special: true))
                input.initialize(to: mtmd_input_part(text: text, bitmap: nil))
            }
        }
        var pointers: [UnsafePointer<mtmd_input_part>?] = inputs.map { UnsafePointer($0) }
        return mtmd_tokenize_from_parts(context, chunks, &pointers, pointers.count, addSpecial)
    }

    /// Encodes and decodes one chunk into sequence 0 at `position`; returns the position after it and the status.
    /// `onDecoded` is called after each decoded sub-batch of a picture or video, with the embeddings it held, until it
    /// returns false; the chunk is decoded in full either way. It is not called with `logitsLast`, which only
    /// `mtmd_helper_eval_chunk_single` takes.
    func evaluate(chunk index: Int, of prompt: MediaPrompt, context lctx: OpaquePointer, position: Int, batchSize: Int,
                  logitsLast: Bool, onDecoded: ((mtmd_helper_embd_batch) -> Bool)? = nil) -> (next: Int, status: Int32) {
        guard let chunk = mtmd_input_chunks_get(prompt.chunks, index) else { return (position, -1) }
        // new_n_past is accumulated into, not assigned: it must start at the position the chunk is decoded at.
        var next = llama_pos(position)
        guard let onDecoded, !logitsLast, mtmd_input_chunk_get_type(chunk) != MTMD_INPUT_CHUNK_TYPE_TEXT else {
            let status = mtmd_helper_eval_chunk_single(context, lctx, chunk, llama_pos(position), 0, Int32(batchSize), logitsLast, &next)
            return (Int(next), status)
        }
        // The same two steps the helper takes, with a callback between the sub-batches.
        let encoded = mtmd_encode_chunk(context, chunk)
        guard encoded == 0 else { return (position, encoded) }
        final class Observer {
            var call: ((mtmd_helper_embd_batch) -> Bool)?
            init(_ call: @escaping (mtmd_helper_embd_batch) -> Bool) { self.call = call }
        }
        let observer = Observer(onDecoded)
        let status = withExtendedLifetime(observer) {
            mtmd_helper_decode_image_chunk(context, lctx, chunk, mtmd_get_output_embd(context), llama_pos(position), 0,
                                           Int32(batchSize), &next, { batch, data in
                guard let batch, let data else { return 0 }
                let observer = Unmanaged<Observer>.fromOpaque(data).takeUnretainedValue()
                if observer.call?(batch.pointee) == false { observer.call = nil }
                return 0  // never fail the decode for the observer
            }, Unmanaged.passUnretained(observer).toOpaque())
        }
        return (Int(next), status)
    }
}
