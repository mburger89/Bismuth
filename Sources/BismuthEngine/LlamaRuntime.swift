import Foundation
import llama

/// Process-wide llama.cpp setup. Touching `shared` initialises the backend exactly once and routes the library's log
/// to stderr at warning level and above; stdout stays reserved for the RPC stream.
enum LlamaRuntime {
    nonisolated(unsafe) private static var lastLevel = GGML_LOG_LEVEL_NONE
    private static let errorLock = NSLock()
    nonisolated(unsafe) private static var lastError = ""
    /// A failure cause is a hint, not a transcript: longer lines are cut.
    static let errorLimit = 300

    /// Appends a log chunk to the error-level record. A new error-level message replaces the previous one; a
    /// continuation of an error message extends it.
    static func recordError(_ text: String, continuation: Bool) {
        errorLock.lock()
        defer { errorLock.unlock() }
        lastError = continuation ? lastError + text : text
        if lastError.count > errorLimit { lastError = String(lastError.prefix(errorLimit)) }
    }

    nonisolated(unsafe) private static var outOfMemory = false

    /// Notes a log chunk that reports the GPU out of memory. Called from the library's log thread: one lock, no allocation
    /// unless the chunk matches.
    static func noteLog(_ text: String) {
        guard DecodeFailureText.isOutOfMemoryLog(text) else { return }
        errorLock.lock()
        outOfMemory = true
        errorLock.unlock()
    }

    /// Forgets an earlier out-of-memory report; a model load calls it as it begins. Not reset per request: the Metal error
    /// is logged when a command buffer is synchronised, so it can surface on the first decode of the next request.
    static func beginLoad() {
        errorLock.lock()
        outOfMemory = false
        errorLock.unlock()
    }

    /// True when the library reported the GPU out of memory since the last `beginLoad`.
    static var sawOutOfMemory: Bool {
        errorLock.lock()
        defer { errorLock.unlock() }
        return outOfMemory
    }

    /// The last error-level library log line since the previous call, trimmed; empty when there was none.
    static func takeLastError() -> String {
        errorLock.lock()
        defer { errorLock.unlock() }
        let line = lastError.trimmingCharacters(in: .whitespacesAndNewlines)
        lastError = ""
        return line
    }

    /// `BISMUTH_ENGINE_VERBOSE=1` lets the library's info-level lines through, for performance diagnosis.
    private static let verbose = ProcessInfo.processInfo.environment["BISMUTH_ENGINE_VERBOSE"] == "1"

    static let shared: Void = {
        let callback: ggml_log_callback = { level, text, _ in
            // CONT lines continue the previous message, so they inherit its level.
            let effective = level == GGML_LOG_LEVEL_CONT ? LlamaRuntime.lastLevel : level
            if level != GGML_LOG_LEVEL_CONT { LlamaRuntime.lastLevel = level }
            if effective == GGML_LOG_LEVEL_ERROR, let text {
                LlamaRuntime.recordError(String(cString: text), continuation: level == GGML_LOG_LEVEL_CONT)
            }
            if effective.rawValue >= GGML_LOG_LEVEL_WARN.rawValue, let text { LlamaRuntime.noteLog(String(cString: text)) }
            guard verbose || effective.rawValue >= GGML_LOG_LEVEL_WARN.rawValue, let text else { return }
            fputs(text, stderr)
        }
        llama_log_set(callback, nil)
        // mtmd and clip log through their own logger; give them the same filter and error capture.
        mtmd_helper_log_set(callback, nil)
        llama_backend_init()
    }()

    static var buildInfo: String { String(cString: llama_version()) }

    /// Performance cores, which decode fastest; falls back to the active core count.
    static var threadCount: Int32 {
        var count: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.perflevel0.physicalcpu", &count, &size, nil, 0) == 0, count > 0 { return count }
        return Int32(max(1, ProcessInfo.processInfo.activeProcessorCount))
    }
}
