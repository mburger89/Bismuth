import Foundation

/// What a `llama_process` status means for the request and for the load. Pure, so it is tested without a model.
enum DecodeOutcome: Equatable {
    case ok
    /// 1: no free KV slot; the prompt or reply does not fit the context.
    case noKVSlot
    /// 2: aborted (a cancel); the load is still usable.
    case aborted
    /// Anything else (invalid input, allocation or compute failure): the backend may be stuck in an error state, so
    /// the load must not serve another request.
    case fatal(Int32)

    init(status: Int32) {
        switch status {
        case 0: self = .ok
        case 1: self = .noKVSlot
        case 2: self = .aborted
        default: self = .fatal(status)
        }
    }
}

/// A fatal decode: the engine answers with `EngineErrorCode.engineNeedsReload` and drops the load.
struct EngineNeedsReload: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

enum DecodeFailureText {
    static let outOfGraphicsMemory = "Your Mac ran out of graphics memory. Close other apps that use a lot of it, or lower the context length in model settings, then send again."

    static func message(status: Int32, outOfMemory: Bool) -> String {
        outOfMemory ? outOfGraphicsMemory : "The model stopped working (code \(status)). Send again to reload it."
    }

    /// True for a library log chunk that reports the GPU running out of memory.
    static func isOutOfMemoryLog(_ text: String) -> Bool {
        text.contains("kIOGPUCommandBufferCallbackErrorOutOfMemory") || text.contains("Insufficient Memory")
    }
}

/// What an image chunk's evaluation status means for the request and the load.
enum MediaDecision: Equatable {
    case ok
    case contextFull
    /// An ordinary failure (a bad image, the encoder failing): the request fails, the load stays.
    case failed
    /// The backend is probably stuck (out of graphics memory, a failed compute): drop the load.
    case needsReload(message: String)

    /// The helper returns 1 for an encoder failure and otherwise the status of `llama_decode`, so a status other than 0, 1,
    /// 2 and -1 (the helper's own "no such chunk") is a fatal decode. An out-of-memory report from the library makes any
    /// failure fatal: the Metal error surfaces on whichever command buffer synchronises next.
    static func decide(status: Int32, isImage: Bool, outOfMemory: Bool) -> MediaDecision {
        switch LlamaGeneration.mediaOutcome(status: status, isImage: isImage) {
        case .ok: return .ok
        case .contextFull: return .contextFull
        case .failed:
            let fatal = outOfMemory || (status != -1 && DecodeOutcome(status: status) == .fatal(status))
            return fatal ? .needsReload(message: DecodeFailureText.message(status: status, outOfMemory: outOfMemory)) : .failed
        }
    }
}
