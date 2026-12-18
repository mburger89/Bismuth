@testable import BismuthCore
import Foundation
import Testing

@Suite struct ServeModelNamesTests {
    private func entry(_ id: String, _ name: String, _ source: ModelSource) -> (id: String, displayName: String, source: ModelSource) {
        (id, name, source)
    }

    @Test func huggingFaceClashGetsHFSuffix() {
        let slugs = ServeModelNames.slugs([entry("a", "Same", .lmStudio), entry("hf:o/r/m.gguf", "Same", .huggingFace)])
        #expect(slugs["a"] == "same")
        #expect(slugs["hf:o/r/m.gguf"] == "same-hf")
    }

    @Test func slugsAreReadableAndUnique() {
        let plain = ServeModelNames.slugs([entry("a", "Qwen3.6 35B A3B", .folder), entry("b", "  Llama (3.1) 8B_Instruct!! ", .lmStudio)])
        #expect(plain["a"] == "qwen3.6-35b-a3b")
        #expect(plain["b"] == "llama-3.1-8b-instruct")

        let clash = ServeModelNames.slugs([entry("a", "Same Name", .lmStudio), entry("b", "same name", .ollama),
                                           entry("c", "Same-Name", .hermes), entry("d", "Other", .folder)])
        #expect(clash["a"] == "same-name-lmstudio")
        #expect(clash["b"] == "same-name-ollama")
        #expect(clash["c"] == "same-name-hermes")   // the old rule among the models that existed before
        #expect(clash["d"] == "other")

        let folder = ServeModelNames.slugs([entry("a", "Same", .folder), entry("b", "Same", .lmStudio)])
        #expect(folder["a"] == "same-folder")
        #expect(folder["b"] == "same")

        let triple = ServeModelNames.slugs([entry("a", "Dup", .folder), entry("b", "Dup", .folder), entry("c", "Dup", .folder)])
        #expect(triple["a"] == "dup-folder")
        #expect(triple["b"] == "dup-folder-2")
        #expect(triple["c"] == "dup-folder-3")
        #expect(Set(triple.values).count == 3)
    }

    @Test func newModelsNeverRenameOnesAClientAlreadyUses() {
        let before = [entry("l", "Qwen3.5 9B", .lmStudio), entry("o", "Other", .ollama)]
        #expect(ServeModelNames.slugs(before) == ["l": "qwen3.5-9b", "o": "other"])
        let after = ServeModelNames.slugs([entry("l", "Qwen3.5 9B", .lmStudio), entry("hf:org/repo/Qwen3.5-9B.gguf", "Qwen3.5 9B", .huggingFace),
                                           entry("o", "Other", .ollama), entry("folder:/x/q.gguf", "Qwen3.5 9B", .folder)])
        #expect(after["l"] == "qwen3.5-9b")
        #expect(after["o"] == "other")
        #expect(after["hf:org/repo/Qwen3.5-9B.gguf"] == "qwen3.5-9b-hf")
        #expect(after["folder:/x/q.gguf"] == "qwen3.5-9b-folder")
        #expect(Set(after.values).count == 4)
    }

    @Test func clashingOldModelsKeepTheirOldNamesWhenNewOnesAppear() {
        let old = [entry("a", "Same", .lmStudio), entry("b", "same", .ollama)]
        let names = ServeModelNames.slugs(old)
        #expect(names == ["a": "same-lmstudio", "b": "same-ollama"])
        let more = ServeModelNames.slugs(old + [entry("c", "Same", .folder), entry("d", "Same", .folder)])
        #expect(more["a"] == "same-lmstudio")
        #expect(more["b"] == "same-ollama")
        #expect(more["c"] == "same-folder")
        #expect(more["d"] == "same-folder-2")
    }

    @Test func aNewModelWithAFreeNameKeepsItPlainAndMLXFromHuggingFaceIsOld() {
        let names = ServeModelNames.slugs([entry("hf:org/repo", "Mlx Model", .huggingFace), entry("folder:/a", "Fresh", .folder),
                                           entry("folder:/b", "Mlx Model", .folder)])
        #expect(names["hf:org/repo"] == "mlx-model")
        #expect(names["folder:/a"] == "fresh")
        #expect(names["folder:/b"] == "mlx-model-folder")
    }

    @Test func twoNewModelsWantingTheSameNameBothGetSuffixes() {
        let names = ServeModelNames.slugs([entry("folder:/a", "Pair", .folder), entry("hf:o/r/p.gguf", "Pair", .huggingFace)])
        #expect(names["folder:/a"] == "pair-folder")
        #expect(names["hf:o/r/p.gguf"] == "pair-hf")
    }

    @Test func aGGUFFromARepoWithoutAnOwnerIsNewToo() {
        let names = ServeModelNames.slugs([entry("a", "Same", .lmStudio), entry("hf:gpt2/same.gguf", "Same", .huggingFace)])
        #expect(names["a"] == "same")
        #expect(names["hf:gpt2/same.gguf"] == "same-hf")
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
