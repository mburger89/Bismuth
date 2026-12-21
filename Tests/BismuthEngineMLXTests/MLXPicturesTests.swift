import BismuthCore
import BismuthEngineCommon
import CoreGraphics
import Foundation
import ImageIO
import MLX
import MLXLMCommon
import MLXVLM
import Testing
import UniformTypeIdentifiers
@testable import BismuthEngineMLX

/// A tokenizer that knows a few special tokens and turns every other byte into its own token. `applyChatTemplate` returns
/// `[7]`, so a test can tell the real tokenizer from the prepared tokens.
struct PictureFakeTokenizer: MLXLMCommon.Tokenizer {
    var specials: [String: Int]

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        var ids: [Int] = []
        var rest = Substring(text)
        let ordered = specials.keys.sorted { $0.count > $1.count }
        while let first = rest.first {
            if let hit = ordered.first(where: { rest.hasPrefix($0) }) {
                ids.append(specials[hit]!)
                rest = rest.dropFirst(hit.count)
            } else {
                ids.append(contentsOf: String(first).utf8.map { 1000 + Int($0) })
                rest = rest.dropFirst()
            }
        }
        return ids
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        let names = Dictionary(uniqueKeysWithValues: specials.map { ($0.value, $0.key) })
        var bytes: [UInt8] = []
        var out = ""
        for id in tokenIds {
            if let name = names[id] { out += String(decoding: bytes, as: UTF8.self) + name; bytes = [] } else { bytes.append(UInt8(truncatingIfNeeded: id - 1000)) }
        }
        return out + String(decoding: bytes, as: UTF8.self)
    }

    func convertTokenToId(_ token: String) -> Int? { specials[token] }
    func convertIdToToken(_ id: Int) -> String? { specials.first { $0.value == id }?.key }
    var bosToken: String? { nil }
    var eosToken: String? { nil }
    var unknownToken: String? { nil }
    func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
                           additionalContext: [String: any Sendable]?) throws -> [Int] { [7] }
}

struct Family {
    let modelType: String
    let specials: [String: Int]
    let padID: Int
    let makeProcessor: @Sendable (any MLXLMCommon.Tokenizer) throws -> any UserInputProcessor
    /// Gemma 3 gives every picture the same count; the others scale with the picture.
    var fixedCount: Int? = nil
}

func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
    try JSONDecoder().decode(type, from: Data(json.utf8))
}

let qwenSpecials = ["<|vision_start|>": 11, "<|image_pad|>": 12, "<|vision_end|>": 13, "<|video_pad|>": 14]
let qwenJSON = """
{"image_mean":[0.5,0.5,0.5],"image_std":[0.5,0.5,0.5],"min_pixels":65536,"max_pixels":16777216,"merge_size":2,
 "patch_size":16,"temporal_patch_size":2,"image_processor_type":"Qwen2VLImageProcessorFast"}
"""

let families: [Family] = [
    Family(modelType: "qwen2_vl", specials: qwenSpecials, padID: 12) {
        Qwen2VLProcessor(try decode(Qwen2VLProcessorConfiguration.self, qwenJSON), tokenizer: $0)
    },
    Family(modelType: "qwen2_5_vl", specials: qwenSpecials, padID: 12) {
        Qwen25VLProcessor(try decode(Qwen25VLProcessorConfiguration.self, qwenJSON), tokenizer: $0)
    },
    Family(modelType: "qwen3_5", specials: qwenSpecials, padID: 12) {
        Qwen3VLProcessor(try decode(Qwen3VLProcessorConfiguration.self, qwenJSON), tokenizer: $0)
    },
    Family(modelType: "gemma3", specials: ["<start_of_image>": 255_999, "<image_soft_token>": 262_144], padID: 262_144, makeProcessor: {
        Gemma3Processor(try decode(Gemma3ProcessorConfiguration.self, """
        {"processor_class":"Gemma3Processor","image_processor_type":"Gemma3ImageProcessor","do_normalize":true,"do_rescale":true,
         "do_resize":true,"image_mean":[0.5,0.5,0.5],"image_std":[0.5,0.5,0.5],"image_seq_length":256,"resample":2,
         "rescale_factor":0.00392156862745098,"size":{"height":896,"width":896}}
        """), tokenizer: $0)
    }, fixedCount: 256),
]

func makeFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("pictures-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func writePicture(_ folder: URL, _ name: String, width: Int, height: Int, gray: CGFloat? = nil) throws -> String {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    if let gray {
        context.setFillColor(CGColor(red: gray, green: gray, blue: gray, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    } else {
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 1, green: 0.9, blue: 0.1, alpha: 1))
        context.fillEllipse(in: CGRect(x: width / 4, y: height / 4, width: width / 2, height: height / 2))
    }
    let url = folder.appendingPathComponent(name)
    let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
    return url.path
}

/// The processors are the library's real ones; no model is built.
func prepare(_ family: Family, prompt: String, paths: [String], prepared: PreparedTokens = PreparedTokens()) async throws
    -> (input: LMInput, counts: [Int]?, tokens: [Int]) {
    let fake = PictureFakeTokenizer(specials: family.specials)
    let shim = PictureShimTokenizer(base: fake, prepared: prepared)
    let processor = try family.makeProcessor(shim)
    let tokens = fake.encode(text: prompt, addSpecialTokens: false)
    let made = try await MLXPictures.prepare(processor: processor, prepared: prepared, tokens: tokens, imagePaths: paths,
                                             limits: UserInput.Processing())
    return (made.input, made.imageTokens, tokens)
}

@Suite struct MLXPicturesTests {
    @Test(arguments: families.map(\.modelType)) func oneAndTwoPicturesExpandInOrder(_ modelType: String) async throws {
        let family = try #require(families.first { $0.modelType == modelType })
        let vision = try #require(MLXVisionFamily.family(for: modelType))
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let wide = try writePicture(folder, "wide.png", width: 640, height: 360)
        let small = try writePicture(folder, "small.png", width: 320, height: 180)
        let tall = try writePicture(folder, "tall.png", width: 360, height: 640)

        let one = try await prepare(family, prompt: "\(vision.marker)\nWhat is this?", paths: [wide])
        #expect(one.input.image?.pixels != nil)
        let oneCount = try #require(one.counts?.first)
        #expect(oneCount > 1)
        #expect(one.counts?.count == 1)
        #expect(one.input.text.tokens.reshaped(-1).asArray(Int.self).filter { $0 == family.padID }.count == oneCount)
        if let fixed = family.fixedCount { #expect(oneCount == fixed) }

        let two = try await prepare(family, prompt: "\(vision.marker)\n\(vision.marker)\nCompare.", paths: [wide, small])
        let counts = try #require(two.counts)
        #expect(counts.count == 2)
        #expect(counts.allSatisfy { $0 > 1 })
        #expect(two.input.image?.frames?.count == 2)
        // Qwen scales the count with the picture; Gemma 4 gives each picture a fixed budget; Gemma 3 always 256.
        if let fixed = family.fixedCount { #expect(counts == [fixed, fixed]) } else if !modelType.hasPrefix("gemma4") { #expect(counts[0] > counts[1]) }
        // The pictures' pixels follow the order of the files: a wide one then a tall one.
        if family.fixedCount == nil {
            let mixed = try await prepare(family, prompt: "\(vision.marker)\n\(vision.marker)\nCompare.", paths: [wide, tall])
            let frames = try #require(mixed.input.image?.frames)
            #expect(frames[0].w > frames[0].h && frames[1].h > frames[1].w)
            let flipped = try await prepare(family, prompt: "\(vision.marker)\n\(vision.marker)\nCompare.", paths: [tall, wide])
            let flippedFrames = try #require(flipped.input.image?.frames)
            #expect(flippedFrames[0].h > flippedFrames[0].w && flippedFrames[1].w > flippedFrames[1].h)
        }
        // The first picture's tokens come first: the run lengths follow the order of the files, not a sort.
        let swapped = try await prepare(family, prompt: "\(vision.marker)\n\(vision.marker)\nCompare.", paths: [small, wide])
        #expect(swapped.counts == Array(counts.reversed()))
        // The text around the markers is untouched.
        let after = two.input.text.tokens.reshaped(-1).asArray(Int.self)
        let suffix = Array(two.tokens.suffix(9))   // "\nCompare."
        #expect(Array(after.suffix(9)) == suffix)
    }

    @Test func aTypedLonePicturePadCannotShiftThePictures() async throws {
        let family = try #require(families.first { $0.modelType == "qwen3_5" })
        let vision = try #require(MLXVisionFamily.family(for: "qwen3_5"))
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let picture = try writePicture(folder, "a.png", width: 640, height: 360)
        let typed = "before <|image_pad|> and <|vision_start|> and <|vision_end|> and \(vision.marker) after"
        let messages = [WireMessage(role: "user", content: typed, imagePaths: [picture])]

        let guarded = PromptRenderer.insertingMarkers(messages, marker: vision.marker, alsoNeutralising: vision.guardedStrings)
        let fake = PictureFakeTokenizer(specials: family.specials)
        let tokens = fake.encode(text: guarded[0].content, addSpecialTokens: false)
        #expect(tokens.filter { $0 == 12 }.count == 1)       // only the real marker's pad
        #expect(tokens.filter { $0 == 11 }.count == 1)
        let made = try await prepare(family, prompt: guarded[0].content, paths: [picture])
        #expect(made.counts?.count == 1)
        #expect(made.counts?.first ?? 0 > 1)

        // Only the marker string is neutralised by default; the lone pad in it would go through.
        let marked = PromptRenderer.insertingMarkers(messages, marker: vision.marker)
        #expect(fake.encode(text: marked[0].content, addSpecialTokens: false).filter { $0 == 12 }.count >= 2)
    }

    @Test func aRequestWithoutPicturesKeepsItsText() {
        let vision = MLXVisionFamily.family(for: "qwen3_5")!
        let messages = [WireMessage(role: "user", content: "keep <|image_pad|> and \(vision.marker) as typed")]
        #expect(PromptRenderer.insertingMarkers(messages, marker: vision.marker, alsoNeutralising: vision.guardedStrings) == messages)
    }

    @Test func aMissingFileAndANonPictureBothThrowAClearError() async throws {
        let family = try #require(families.first { $0.modelType == "qwen3_5" })
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let notAPicture = folder.appendingPathComponent("notes.png")
        try Data("this is text".utf8).write(to: notAPicture)
        let marker = MLXVisionFamily.family(for: "qwen3_5")!.marker
        for (path, name) in [(folder.appendingPathComponent("gone.png").path, "gone.png"), (notAPicture.path, "notes.png")] {
            let prepared = PreparedTokens()
            do {
                _ = try await prepare(family, prompt: "\(marker)\nhi", paths: [path], prepared: prepared)
                Issue.record("expected an error for \(name)")
            } catch {
                #expect("\(error)" == "Couldn't read image \(name).")
                #expect(error is MLXPictureError)
            }
            #expect(prepared.isEmpty)
        }
    }

    @Test func aSecondPictureThatIsMissingStillLeavesTheBoxEmpty() async throws {
        let family = try #require(families.first { $0.modelType == "qwen3_5" })
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let good = try writePicture(folder, "good.png", width: 320, height: 180)
        let prepared = PreparedTokens()
        let marker = MLXVisionFamily.family(for: "qwen3_5")!.marker
        await #expect(throws: MLXPictureError.self) {
            _ = try await prepare(family, prompt: "\(marker)\n\(marker)\nhi", paths: [good, folder.appendingPathComponent("x.png").path], prepared: prepared)
        }
        #expect(prepared.isEmpty)
    }

    @Test func aMarkerCountThatDoesntMatchThePicturesFailsAndClears() async throws {
        let family = try #require(families.first { $0.modelType == "qwen3_5" })
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let picture = try writePicture(folder, "a.png", width: 320, height: 180)
        let prepared = PreparedTokens()
        await #expect(throws: (any Error).self) {
            _ = try await prepare(family, prompt: "no marker here", paths: [picture], prepared: prepared)
        }
        #expect(prepared.isEmpty)
    }

    @Test func theShimForwardsToTheRealTokenizerUnlessTokensAreSet() throws {
        let prepared = PreparedTokens()
        let shim = PictureShimTokenizer(base: PictureFakeTokenizer(specials: [:]), prepared: prepared)
        #expect(try shim.applyChatTemplate(messages: []) == [7])
        prepared.set([1, 2, 3])
        #expect(try shim.applyChatTemplate(messages: []) == [1, 2, 3])
        #expect(prepared.isEmpty)
        #expect(try shim.applyChatTemplate(messages: []) == [7])
        #expect(shim.encode(text: "ab", addSpecialTokens: false) == [1097, 1098])
    }

    @Test func mistral3TakesOnePictureOnlySoItStaysOut() async throws {
        let config = try decode(Mistral3VLMProcessorConfiguration.self, """
        {"image_token":"[IMG]","patch_size":14,"spatial_merge_size":2,
         "image_processor":{"image_mean":[0.5,0.5,0.5],"image_std":[0.5,0.5,0.5],"size":{"longest_edge":336},"patch_size":14}}
        """)
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let a = try writePicture(folder, "a.png", width: 320, height: 180)
        let b = try writePicture(folder, "b.png", width: 320, height: 180)
        let prepared = PreparedTokens()
        let fake = PictureFakeTokenizer(specials: ["[IMG]": 10])
        let processor = Mistral3VLMProcessor(config, tokenizer: PictureShimTokenizer(base: fake, prepared: prepared))
        await #expect(throws: (any Error).self) {
            _ = try await MLXPictures.prepare(processor: processor, prepared: prepared,
                                              tokens: fake.encode(text: "[IMG]\n[IMG]\nhi", addSpecialTokens: false),
                                              imagePaths: [a, b], limits: UserInput.Processing())
        }
        #expect(MLXVisionFamily.family(for: "mistral3") == nil)
    }
}
