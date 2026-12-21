import BismuthCore
import Testing
@testable import BismuthEngine

@Suite struct DecodeFailureTests {
    @Test func statusMapsToOutcome() {
        #expect(DecodeOutcome(status: 0) == .ok)
        #expect(DecodeOutcome(status: 1) == .noKVSlot)
        #expect(DecodeOutcome(status: 2) == .aborted)
        #expect(DecodeOutcome(status: -1) == .fatal(-1))
        #expect(DecodeOutcome(status: -3) == .fatal(-3))
        #expect(DecodeOutcome(status: 3) == .fatal(3))
    }

    @Test func logMatcher() {
        #expect(DecodeFailureText.isOutOfMemoryLog("ggml_metal_synchronize: error: command buffer 0 failed with status 5\nerror: Insufficient Memory (00000008:kIOGPUCommandBufferCallbackErrorOutOfMemory)\n"))
        #expect(DecodeFailureText.isOutOfMemoryLog("Insufficient Memory"))
        #expect(DecodeFailureText.isOutOfMemoryLog("kIOGPUCommandBufferCallbackErrorOutOfMemory"))
        #expect(!DecodeFailureText.isOutOfMemoryLog("backend is in error state from a previous command buffer failure"))
        #expect(!DecodeFailureText.isOutOfMemoryLog(""))
    }

    @Test func messages() {
        #expect(DecodeFailureText.message(status: -3, outOfMemory: true)
            == "Your Mac ran out of graphics memory. Close other apps that use a lot of it, or lower the context length in model settings, then send again.")
        #expect(DecodeFailureText.message(status: -3, outOfMemory: false) == "The model stopped working (code -3). Send again to reload it.")
    }

    @Test func outOfMemoryFlagResetsPerLoad() {
        LlamaRuntime.beginLoad()
        #expect(!LlamaRuntime.sawOutOfMemory)
        LlamaRuntime.noteLog("unrelated line")
        #expect(!LlamaRuntime.sawOutOfMemory)
        LlamaRuntime.noteLog("Insufficient Memory (kIOGPU...)")
        #expect(LlamaRuntime.sawOutOfMemory)
        LlamaRuntime.beginLoad()
        #expect(!LlamaRuntime.sawOutOfMemory)
    }

    @Test func errorCodeIsDistinct() {
        let codes = [EngineErrorCode.projectorLoadFailed, EngineErrorCode.engineNeedsReload, -32000, -32001, -32002, -32003]
        #expect(Set(codes).count == codes.count)
        #expect(EngineErrorCode.engineNeedsReload == -32005)
    }

    @Test func imageStatusDecisions() {
        let oom = DecodeFailureText.outOfGraphicsMemory
        #expect(MediaDecision.decide(status: 0, isImage: true, outOfMemory: false) == .ok)
        #expect(MediaDecision.decide(status: 0, isImage: true, outOfMemory: true) == .ok)
        // An encoder failure or a bad chunk keeps the load, unless the library reported out of memory.
        #expect(MediaDecision.decide(status: 1, isImage: true, outOfMemory: false) == .failed)
        #expect(MediaDecision.decide(status: -1, isImage: true, outOfMemory: false) == .failed)
        #expect(MediaDecision.decide(status: 1, isImage: true, outOfMemory: true) == .needsReload(message: oom))
        // A text chunk's "no KV slot" is the context being full, even after an out-of-memory report.
        #expect(MediaDecision.decide(status: 1, isImage: false, outOfMemory: false) == .contextFull)
        // A decode status other than 0/1/2 is fatal.
        #expect(MediaDecision.decide(status: -3, isImage: true, outOfMemory: false)
            == .needsReload(message: "The model stopped working (code -3). Send again to reload it."))
        #expect(MediaDecision.decide(status: -3, isImage: true, outOfMemory: true) == .needsReload(message: oom))
        #expect(MediaDecision.decide(status: 2, isImage: true, outOfMemory: false) == .failed)
    }
}
