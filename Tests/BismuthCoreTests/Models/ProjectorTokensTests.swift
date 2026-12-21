import Foundation
import Testing
@testable import BismuthCore

@Suite struct ProjectorTokensTests {
    @Test func qwenVLMergersNeed1024() {
        for type in ["qwen2vl_merger", "qwen2.5vl_merger", "qwen3vl_merger"] {
            #expect(ProjectorTokens.minimumImageTokens(projectorType: type) == 1_024)
        }
        #expect(ProjectorTokens.minimumImageTokens(projectorType: "gemma3") == nil)
        #expect(ProjectorTokens.minimumImageTokens(projectorType: nil) == nil)
    }

    @Test func stringKeyReadsProjectorType() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("proj-\(UUID().uuidString).gguf")
        defer { try? FileManager.default.removeItem(at: url) }
        try GGUFFixture.write(to: url, kv: [("general.architecture", .string("clip")),
                                            ("clip.projector_type", .string("qwen3vl_merger")),
                                            ("clip.vision.image_size", .u32(768))])
        #expect(try GGUFReader.string("clip.projector_type", url: url) == "qwen3vl_merger")
        #expect(try GGUFReader.string("clip.audio.type", url: url) == nil)
        #expect(try GGUFReader.string("clip.vision.image_size", url: url) == nil)   // not a string
    }

    @Test func tokenPixelsAreThePatchTimesTwoForQwenVL() {
        #expect(ProjectorTokens.tokenPixels(projectorType: "qwen3vl_merger", patchSize: 16) == 32)
        #expect(ProjectorTokens.tokenPixels(projectorType: "qwen2.5vl_merger", patchSize: 14) == 28)
        #expect(ProjectorTokens.tokenPixels(projectorType: "gemma3", patchSize: 14) == nil)
        #expect(ProjectorTokens.tokenPixels(projectorType: "qwen3vl_merger", patchSize: nil) == nil)
        #expect(ProjectorTokens.tokenPixels(projectorType: "qwen3vl_merger", patchSize: 0) == nil)
    }

    @Test func integerKeyReadsPatchSize() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("proj-\(UUID().uuidString).gguf")
        defer { try? FileManager.default.removeItem(at: url) }
        try GGUFFixture.write(to: url, kv: [("general.architecture", .string("clip")), ("clip.vision.patch_size", .u32(16))])
        #expect(try GGUFReader.integer("clip.vision.patch_size", url: url) == 16)
        #expect(try GGUFReader.integer("clip.vision.image_size", url: url) == nil)
    }

    @Test func onlyQwenProjectorsMergeVideoFrames() {
        for type in ProjectorTokens.qwenVLTypes { #expect(ProjectorTokens.mergesVideoFrames(projectorType: type)) }
        #expect(!ProjectorTokens.mergesVideoFrames(projectorType: "gemma3"))
        #expect(!ProjectorTokens.mergesVideoFrames(projectorType: nil))
    }
}
