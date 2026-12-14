@testable import BismuthCore
import Foundation
import Testing

@Suite struct ServeModelNamesTests {
    private func entry(_ id: String, _ name: String, _ source: ModelSource) -> (id: String, displayName: String, source: ModelSource) {
        (id, name, source)
    }

    @Test func huggingFaceClashGetsHFSuffix() {
        let slugs = ServeModelNames.slugs([entry("a", "Same", .lmStudio), entry("b", "Same", .huggingFace)])
        #expect(slugs["a"] == "same-lmstudio")
        #expect(slugs["b"] == "same-hf")
    }

    @Test func slugsAreReadableAndUnique() {
        let plain = ServeModelNames.slugs([entry("a", "Qwen3.6 35B A3B", .folder), entry("b", "  Llama (3.1) 8B_Instruct!! ", .lmStudio)])
        #expect(plain["a"] == "qwen3.6-35b-a3b")
        #expect(plain["b"] == "llama-3.1-8b-instruct")

        let clash = ServeModelNames.slugs([entry("a", "Same Name", .lmStudio), entry("b", "same name", .ollama),
                                           entry("c", "Same-Name", .hermes), entry("d", "Other", .folder)])
        #expect(clash["a"] == "same-name-lmstudio")
        #expect(clash["b"] == "same-name-ollama")
        #expect(clash["c"] == "same-name-hermes")
        #expect(clash["d"] == "other")

        let folder = ServeModelNames.slugs([entry("a", "Same", .folder), entry("b", "Same", .lmStudio)])
        #expect(folder["a"] == "same-folder")
        #expect(folder["b"] == "same-lmstudio")

        let triple = ServeModelNames.slugs([entry("a", "Dup", .folder), entry("b", "Dup", .folder), entry("c", "Dup", .folder)])
        #expect(triple["a"] == "dup-folder")
        #expect(triple["b"] == "dup-folder-2")
        #expect(triple["c"] == "dup-folder-3")
        #expect(Set(triple.values).count == 3)
    }

    @Test func emptySlugFallsBack() {
        #expect(ServeModelNames.slugs([entry("a", "!!!", .folder)])["a"] == "model")
    }

    @Test func loadResultWithoutOpensThinkingDecodesFalse() throws {
        let json = #"{"loadMilliseconds":1,"contextLength":8,"chatTemplateFallback":false}"#
        #expect(try JSONDecoder().decode(LoadResult.self, from: Data(json.utf8)).opensThinking == false)
        let on = #"{"loadMilliseconds":1,"contextLength":8,"chatTemplateFallback":false,"opensThinking":true}"#
        #expect(try JSONDecoder().decode(LoadResult.self, from: Data(on.utf8)).opensThinking == true)
    }
}
