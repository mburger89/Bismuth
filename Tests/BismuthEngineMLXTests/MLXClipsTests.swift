import BismuthCore
import BismuthEngineCommon
import CoreGraphics
import Foundation
import MLX
import MLXLMCommon
import MLXVLM
import Testing
@testable import BismuthEngineMLX

/// How clips go to the library's own processors. The processors are the real ones (with a fake tokenizer); no model is built.
@Suite struct MLXClipsTests {
    static let videoPad = 14
    static let imagePad = 12

    /// A family from `families` with its vision marker facts.
    static func setup(_ modelType: String = "qwen3_5") throws -> (family: Family, vision: MLXVisionFamily) {
        (try #require(families.first { $0.modelType == modelType }), try #require(MLXVisionFamily.family(for: modelType)))
    }

    /// The same limits the loader builds for a Qwen model: pictures cover at least 1,024 tokens.
    static let limits = MLXPictures.limits(minimumTokens: 1_024, tokenSide: 32)

    struct Prepared {
        var input: LMInput
        var imageTokens: [Int]?
        var momentTokens: [Int]?
        var tokens: [Int]
        var plan: MLXPictures.Plan
    }

    /// The whole route the engine takes: plan the media, render a prompt the simple way (the content of the messages), tokenize
    /// it, and let the processor expand it.
    static func run(_ messages: [WireMessage], modelType: String = "qwen3_5", limits: UserInput.Processing = limits,
                    prepared: PreparedTokens = PreparedTokens(),
                    makeProcessor: (@Sendable (any MLXLMCommon.Tokenizer) throws -> any UserInputProcessor)? = nil) async throws -> Prepared {
        let (family, vision) = try setup(modelType)
        let plan = MLXPictures.plan(messages, family: vision)
        let fake = PictureFakeTokenizer(specials: family.specials)
        let shim = PictureShimTokenizer(base: fake, prepared: prepared)
        let processor = try (makeProcessor ?? family.makeProcessor)(shim)
        let tokens = fake.encode(text: plan.messages.map(\.content).joined(separator: "\n"), addSpecialTokens: false)
        let made = try await MLXPictures.prepare(processor: processor, prepared: prepared, tokens: tokens, inputs: plan.inputs,
                                                 limits: limits, tokenSide: 32)
        return Prepared(input: made.input, imageTokens: made.imageTokens, momentTokens: made.momentTokens, tokens: tokens, plan: plan)
    }

    static func moment(_ seconds: Double, _ paths: String...) -> WireMoment { WireMoment(seconds: seconds, paths: paths) }

    /// The mean of a normalized pixel segment: -1 for black, +1 for white.
    static func mean(_ pixels: MLXArray, rows: Range<Int>) -> Double {
        pixels[rows.lowerBound ..< rows.upperBound].mean().item(Double.self)
    }

    /// Patch rows a grid takes.
    static func rows(_ grid: THW) -> Int { grid.t * grid.h * grid.w }

    // MARK: - What the library does with a moment's two frames

    @Test func aMomentGoesInAsItsTwoFramesWithNothingAddedOrDropped() async throws {
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let black = try writePicture(folder, "k.png", width: 448, height: 252, gray: 0)
        let white = try writePicture(folder, "w.png", width: 448, height: 252, gray: 1)
        let message = WireMessage(role: "user", content: "What changes?", clips: [[Self.moment(3.5, black, white)]])
        let made = try await Self.run([message])
        let video = try #require(made.input.video)
        #expect(made.input.image == nil)
        // One video of one time step (two frames), 448 x 252 rounded to whole tokens: 14 x 8 tokens, 112 of them.
        let grids = try #require(video.frames)
        #expect(grids.count == 1)
        #expect(grids[0].t == 1)
        #expect(made.momentTokens == [112])
        #expect(made.imageTokens == nil)
        // Both frames are in the pixels as given: half black, half white, so the mean is in the middle. A dropped second
        // frame (sent as the first twice) would give -1.
        let mean = Self.mean(video.pixels, rows: 0 ..< Self.rows(grids[0]))
        #expect(abs(mean) < 0.05, "mean \(mean)")
        // The text is the prompt's own: only the video pads were added, and the library wrote no time or other text.
        let expanded = made.input.text.tokens.reshaped(-1).asArray(Int.self)
        #expect(expanded.filter { $0 != Self.videoPad }.count == made.tokens.filter { $0 != Self.videoPad }.count)
        #expect(expanded.filter { $0 == Self.videoPad }.count == 112)
        #expect(made.plan.messages[0].content.hasPrefix("<3.5 seconds><|vision_start|><|video_pad|><|vision_end|>\n"))
    }

    @Test func aMomentWithOneFrameSendsItTwice() async throws {
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let white = try writePicture(folder, "w.png", width: 448, height: 252, gray: 1)
        let message = WireMessage(role: "user", content: "x", clips: [[Self.moment(1, white)]])
        let made = try await Self.run([message])
        let video = try #require(made.input.video)
        let grids = try #require(video.frames)
        #expect(grids.count == 1 && grids[0].t == 1)
        #expect(Self.mean(video.pixels, rows: 0 ..< Self.rows(grids[0])) > 0.95)
        #expect(made.momentTokens == [112])
    }

    @Test func frameSizesCostWhatTheEstimateSays() async throws {
        // 896 x 504 -> 448 tokens, 640 x 360 -> 220, 448 x 252 -> 112: the numbers ClipPolicy.frameTokens works with. The
        // pictures' own 1,024-token minimum must not reach a video frame.
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let costs = ImageCosts(minimum: 1_024, tokenPixels: 32, maximum: 1_280, mergesVideoFrames: true)
        for (side, width, height) in [(896, 896, 504), (640, 640, 360), (448, 448, 252)] {
            let a = try writePicture(folder, "a\(side).png", width: width, height: height, gray: 0)
            let b = try writePicture(folder, "b\(side).png", width: width, height: height, gray: 1)
            let made = try await Self.run([WireMessage(role: "user", content: "x", clips: [[Self.moment(0.3, a, b)]])])
            let expected = ClipPolicy.frameTokens(width: width, height: height, longestSide: side, costs: costs)
            #expect(made.momentTokens == [expected], "side \(side)")
        }
        #expect(ClipPolicy.frameTokens(width: 896, height: 504, longestSide: 896, costs: costs) == 448)
    }

    @Test func portraitFramesAndOddSizesFollowTheEstimateToo() async throws {
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let costs = ImageCosts(minimum: 1_024, tokenPixels: 32, maximum: 1_280, mergesVideoFrames: true)
        for (width, height) in [(252, 448), (448, 448), (448, 336), (638, 358)] {
            let a = try writePicture(folder, "a\(width)x\(height).png", width: width, height: height, gray: 0)
            let b = try writePicture(folder, "b\(width)x\(height).png", width: width, height: height, gray: 1)
            let made = try await Self.run([WireMessage(role: "user", content: "x", clips: [[Self.moment(0.3, a, b)]])])
            let expected = ClipPolicy.frameTokens(width: width, height: height, longestSide: max(width, height), costs: costs)
            // A side that falls exactly half way between two whole tokens (336 = 10.5 x 32) rounds up in the estimate and to
            // the even one in the library: the estimate may be one row of tokens too high, never too low.
            let half = [width, height].contains { $0 % 32 == 16 }
            let actual = try #require(made.momentTokens?.first)
            if half { #expect(actual <= expected && expected - actual <= max(width, height) / 32, "\(width) x \(height): \(actual) vs \(expected)") }
            else { #expect(actual == expected, "\(width) x \(height)") }
        }
    }

    // MARK: - Several videos, and videos with pictures

    @Test func severalMomentsEachGetTheirOwnPixelsInOrder() async throws {
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let black = try writePicture(folder, "k.png", width: 448, height: 252, gray: 0)
        let white = try writePicture(folder, "w.png", width: 448, height: 252, gray: 1)
        let tall = try writePicture(folder, "t.png", width: 252, height: 448, gray: 1)
        // Moment 1 is black twice, moment 2 black then white, moment 3 white twice but in a different shape, in another clip.
        let message = WireMessage(role: "user", content: "x", clips: [
            [Self.moment(0.3, black, black), Self.moment(1.5, black, white)], [Self.moment(2.0, tall, tall)],
        ])
        let made = try await Self.run([message])
        let video = try #require(made.input.video)
        let grids = try #require(video.frames)
        #expect(grids.count == 3)
        #expect(grids[0].w > grids[0].h && grids[1].w > grids[1].h && grids[2].h > grids[2].w)
        var start = 0
        var means: [Double] = []
        for grid in grids {
            means.append(Self.mean(video.pixels, rows: start ..< start + Self.rows(grid)))
            start += Self.rows(grid)
        }
        #expect(abs(means[0] + 1) < 0.05 && abs(means[1]) < 0.05 && abs(means[2] - 1) < 0.05, "\(means)")
        #expect(made.momentTokens == [112, 112, 112])
        // The three runs of video pads follow the three markers, in order.
        let expanded = made.input.text.tokens.reshaped(-1).asArray(Int.self)
        var runs: [Int] = []
        var current = 0
        for token in expanded {
            if token == Self.videoPad { current += 1 } else if current > 0 { runs.append(current); current = 0 }
        }
        #expect(runs == [112, 112, 112])
    }

    @Test func picturesThenVideosKeepEachMarkersOwnPixels() async throws {
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let white = try writePicture(folder, "w.png", width: 640, height: 360, gray: 1)
        let black = try writePicture(folder, "k.png", width: 640, height: 360, gray: 0)
        let wide = try writePicture(folder, "wide.png", width: 448, height: 252, gray: 1)
        let tall = try writePicture(folder, "tall.png", width: 252, height: 448, gray: 0)
        // One message: a white picture, a black picture, then a clip of two moments.
        let message = WireMessage(role: "user", content: "x", imagePaths: [white, black],
                                  clips: [[Self.moment(0.3, wide, wide), Self.moment(1.0, tall, tall)]])
        let made = try await Self.run([message])
        #expect(made.plan.merged)
        #expect(made.plan.inputs.count == 4)
        let images = try #require(made.input.image)
        let videos = try #require(made.input.video)
        let imageGrids = try #require(images.frames)
        let videoGrids = try #require(videos.frames)
        #expect(imageGrids.count == 2 && videoGrids.count == 2)
        #expect(Self.mean(images.pixels, rows: 0 ..< Self.rows(imageGrids[0])) > 0.95)
        #expect(Self.mean(images.pixels, rows: Self.rows(imageGrids[0]) ..< Self.rows(imageGrids[0]) + Self.rows(imageGrids[1])) < -0.95)
        #expect(Self.mean(videos.pixels, rows: 0 ..< Self.rows(videoGrids[0])) > 0.95)
        #expect(Self.mean(videos.pixels, rows: Self.rows(videoGrids[0]) ..< Self.rows(videoGrids[0]) + Self.rows(videoGrids[1])) < -0.95)
        // Sequence order is image, image, video, video; the run of each marker has its own grid's token count.
        let expanded = made.input.text.tokens.reshaped(-1).asArray(Int.self)
        var runs: [(token: Int, length: Int)] = []
        var previous = -1
        for token in expanded {
            defer { previous = token }
            guard token == Self.imagePad || token == Self.videoPad else { continue }
            if previous == token { runs[runs.count - 1].length += 1 } else { runs.append((token, 1)) }
        }
        #expect(runs.map(\.token) == [Self.imagePad, Self.imagePad, Self.videoPad, Self.videoPad])
        #expect(runs.map(\.length) == (imageGrids + videoGrids).map { $0.product / 4 })
        #expect(made.imageTokens == [runs[0].length, runs[1].length])
        #expect(made.momentTokens == [runs[2].length, runs[3].length])
        // Pictures keep their 1,024-token minimum next to the clip; the clip's frames do not get it.
        #expect(made.imageTokens?.allSatisfy { $0 >= 1_024 } == true)
        #expect(made.momentTokens == [112, 112])
    }

    @Test func theLibraryTakesAllPicturesBeforeAllVideos() async throws {
        // The reason a video before a picture cannot go as a video: the library puts every picture's pixels before every
        // video's, whatever the order of the markers, and the model fills the markers in order from that one list.
        let (family, vision) = try Self.setup()
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let picture = try writePicture(folder, "p.png", width: 640, height: 360, gray: 1)
        let wide = try writePicture(folder, "wide.png", width: 448, height: 252, gray: 0)
        let prompt = "<3.0 seconds>\(vision.momentMarker!)\n\(vision.marker)\nx"
        let prepared = PreparedTokens()
        let fake = PictureFakeTokenizer(specials: family.specials)
        let processor = try family.makeProcessor(PictureShimTokenizer(base: fake, prepared: prepared))
        let tokens = fake.encode(text: prompt, addSpecialTokens: false)
        let made = try await MLXPictures.prepare(processor: processor, prepared: prepared, tokens: tokens,
                                                 inputs: [.moment(frames: [wide, wide], merged: true), .picture(picture)],
                                                 limits: Self.limits, tokenSide: 32)
        let expanded = made.input.text.tokens.reshaped(-1).asArray(Int.self)
        let firstPad = try #require(expanded.first { $0 == Self.imagePad || $0 == Self.videoPad })
        #expect(firstPad == Self.videoPad)                      // the prompt has the video first ...
        #expect(made.input.image != nil && made.input.video != nil)   // ... but the pixels are a picture list and a video list
        #expect(MLXPictures.plan([WireMessage(role: "user", content: "x", imagePaths: [picture]),
                                  WireMessage(role: "user", content: "y", clips: [[Self.moment(3, wide, wide)]])],
                                 family: vision).merged)
        #expect(!MLXPictures.plan([WireMessage(role: "user", content: "y", clips: [[Self.moment(3, wide, wide)]]),
                                   WireMessage(role: "user", content: "x", imagePaths: [picture])],
                                  family: vision).merged)
    }

    @Test func aVideoBeforeAPictureGoesAsFirstFramePicturesWithTheirOwnPixels() async throws {
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let wide = try writePicture(folder, "wide.png", width: 448, height: 252, gray: 0)
        let wide2 = try writePicture(folder, "wide2.png", width: 448, height: 252, gray: 1)
        let white = try writePicture(folder, "w.png", width: 640, height: 360, gray: 1)
        let messages = [
            WireMessage(role: "user", content: "first", clips: [[Self.moment(1, wide, wide2)]]),
            WireMessage(role: "assistant", content: "ok"),
            WireMessage(role: "user", content: "second", imagePaths: [white]),
        ]
        let made = try await Self.run(messages)
        #expect(!made.plan.merged)
        #expect(made.plan.inputs == [.moment(frames: [wide], merged: false), .picture(white)])
        #expect(made.input.video == nil)
        let images = try #require(made.input.image)
        let grids = try #require(images.frames)
        #expect(grids.count == 2)
        // The first marker is the moment's first frame (black, no 1,024 minimum), the second the picture (white, with it).
        #expect(Self.mean(images.pixels, rows: 0 ..< Self.rows(grids[0])) < -0.95)
        #expect(Self.mean(images.pixels, rows: Self.rows(grids[0]) ..< Self.rows(grids[0]) + Self.rows(grids[1])) > 0.95)
        #expect(made.momentTokens == [112])
        #expect((made.imageTokens?.first ?? 0) >= 1_024)
        // Every marker in the prompt is the picture marker, and the time text is still there.
        let text = made.plan.messages[0].content
        #expect(text.hasPrefix("<1.0 seconds><|vision_start|><|image_pad|><|vision_end|>"))
        #expect(!made.plan.messages.contains { $0.content.contains("<|video_pad|>") })
    }

    @Test func videosAndPicturesInTheOtherOrderAcrossMessagesStayInOrder() async throws {
        // A picture in an older message, a clip in a newer one: pictures come first in the prompt, so the video route holds.
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let white = try writePicture(folder, "w.png", width: 640, height: 360, gray: 1)
        let black = try writePicture(folder, "k.png", width: 448, height: 252, gray: 0)
        let messages = [
            WireMessage(role: "user", content: "first", imagePaths: [white]),
            WireMessage(role: "assistant", content: "ok"),
            WireMessage(role: "user", content: "second", clips: [[Self.moment(1, black, black), Self.moment(2, black, black)]]),
        ]
        let made = try await Self.run(messages)
        #expect(made.plan.merged)
        #expect(made.plan.inputs.count == 3)
        #expect(made.imageTokens?.count == 1 && made.momentTokens == [112, 112])
        let video = try #require(made.input.video)
        #expect(video.frames?.count == 2)
    }

    // MARK: - Marker text a user typed

    @Test func aTypedVideoPadIsMadeHarmlessLikeAnImagePad() async throws {
        let (_, vision) = try Self.setup()
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let a = try writePicture(folder, "a.png", width: 448, height: 252, gray: 0)
        let typed = "x <|video_pad|> y <|image_pad|> z <|vision_start|> \(vision.momentMarker!)"
        let withClip = MLXPictures.plan([WireMessage(role: "user", content: typed, clips: [[Self.moment(1, a, a)]])], family: vision)
        let content = withClip.messages[0].content
        #expect(content.components(separatedBy: "<|video_pad|>").count - 1 == 1)    // the moment's own
        #expect(content.components(separatedBy: "<|image_pad|>").count - 1 == 0)
        #expect(content.components(separatedBy: "<|vision_start|>").count - 1 == 1)
        let withPicture = MLXPictures.plan([WireMessage(role: "user", content: typed, imagePaths: [a])], family: vision)
        #expect(withPicture.messages[0].content.components(separatedBy: "<|video_pad|>").count - 1 == 0)
        // Neither pictures nor clips: the text stays exactly as typed.
        let plain = [WireMessage(role: "user", content: typed)]
        #expect(MLXPictures.plan(plain, family: vision).messages == plain)
        #expect(MLXPictures.plan(plain, family: vision).inputs.isEmpty)
    }

    // MARK: - Other families

    @Test(arguments: ["gemma3"]) func otherFamiliesGetTheFirstFrameAsAPicture(_ modelType: String) async throws {
        let (_, vision) = try Self.setup(modelType)
        #expect(vision.momentMarker == nil)
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let a = try writePicture(folder, "a.png", width: 448, height: 252, gray: 0)
        let b = try writePicture(folder, "b.png", width: 448, height: 252, gray: 1)
        let p = try writePicture(folder, "p.png", width: 640, height: 360, gray: 1)
        let message = WireMessage(role: "user", content: "What?", imagePaths: [p], clips: [[Self.moment(3.5, a, b), Self.moment(7, b, a)]])
        let made = try await Self.run([message], modelType: modelType, limits: UserInput.Processing())
        #expect(made.plan.inputs == [.picture(p), .moment(frames: [a], merged: false), .moment(frames: [b], merged: false)])
        let text = made.plan.messages[0].content
        #expect(text == "\(vision.marker)\n<3.5 seconds>\(vision.marker)<7.0 seconds>\(vision.marker)\nWhat?")
        #expect(made.input.video == nil)
        #expect(made.input.image?.frames?.count == 3)
        #expect(made.imageTokens?.count == 1)
        #expect(made.momentTokens?.count == 2)
    }

    // MARK: - Errors

    @Test func aMissingFrameGivesAPlainErrorAndTheNextMessageWorks() async throws {
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let a = try writePicture(folder, "secret-name.png", width: 448, height: 252, gray: 0)
        let gone = folder.appendingPathComponent("vanished-frame.png").path
        let prepared = PreparedTokens()
        for frames in [[a, gone], [gone, a], [gone, gone]] {
            do {
                _ = try await Self.run([WireMessage(role: "user", content: "x", clips: [[Self.moment(1, frames[0], frames[1])]])],
                                       prepared: prepared)
                Issue.record("expected an error")
            } catch {
                #expect("\(error)" == "Couldn't read a frame of a video.")
                #expect(error is MLXPictureError)
                #expect(!"\(error)".contains("vanished") && !"\(error)".contains("secret") && !"\(error)".contains(folder.path))
            }
            #expect(prepared.isEmpty)
        }
        let made = try await Self.run([WireMessage(role: "user", content: "x", clips: [[Self.moment(1, a, a)]])], prepared: prepared)
        #expect(made.momentTokens == [112])
    }

    @Test func aFrameThatIsNotAPictureIsTheSameError() async throws {
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let notes = folder.appendingPathComponent("notes.jpg")
        try Data("text".utf8).write(to: notes)
        let a = try writePicture(folder, "a.png", width: 448, height: 252, gray: 0)
        do {
            _ = try await Self.run([WireMessage(role: "user", content: "x", clips: [[Self.moment(1, a, notes.path)]])])
            Issue.record("expected an error")
        } catch {
            #expect("\(error)" == "Couldn't read a frame of a video.")
        }
    }

    // MARK: - The plan

    @Test func aRequestWithoutMediaIsLeftAlone() {
        let vision = MLXVisionFamily.family(for: "qwen3_5")!
        let messages = [WireMessage(role: "user", content: "hello"), WireMessage(role: "assistant", content: "hi")]
        let plan = MLXPictures.plan(messages, family: vision)
        #expect(plan.messages == messages && plan.inputs.isEmpty)
    }

    @Test func qwenFamiliesMergeAndGemmaDoesNot() {
        for type in ["qwen3_vl", "qwen3_5", "qwen3_5_moe"] {
            #expect(MLXVisionFamily.family(for: type)?.momentMarker == "<|vision_start|><|video_pad|><|vision_end|>", "\(type)")
            #expect(MLXVisionFamily.family(for: type)?.mergesVideoFrames == true)
        }
        // Qwen2-VL and Qwen2.5-VL: priced as one merged frame, but sent as a first-frame picture (see `picturesOnlyVideo`).
        for type in ["qwen2_vl", "qwen2_5_vl"] {
            #expect(MLXVisionFamily.family(for: type)?.momentMarker == nil, "\(type)")
            #expect(MLXVisionFamily.family(for: type)?.mergesVideoFrames == true, "\(type)")
        }
        for type in ["gemma3"] {
            #expect(MLXVisionFamily.family(for: type)?.momentMarker == nil)
            #expect(MLXVisionFamily.family(for: type)?.mergesVideoFrames == false)
        }
    }

    @Test(arguments: ["qwen2_vl", "qwen2_5_vl"]) func qwen2MomentsGoAsFirstFramePicturesAtTheClipPrice(_ modelType: String) async throws {
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        // The loader's limits for these models: 28 px a token, pictures at least 1,024 tokens (dropped when the request has clips).
        let limits = MLXPictures.limits(minimumTokens: 1_024, tokenSide: 28)
        // The real Qwen2-VL / Qwen2.5-VL processor settings: patch 14, merge 2 (28 px a token), min 56 x 56 pixels.
        let json = """
        {"image_mean":[0.5,0.5,0.5],"image_std":[0.5,0.5,0.5],"min_pixels":3136,"max_pixels":12845056,"merge_size":2,
         "patch_size":14,"temporal_patch_size":2,"image_processor_type":"Qwen2VLImageProcessor"}
        """
        @Sendable func make(_ tokenizer: any MLXLMCommon.Tokenizer) throws -> any UserInputProcessor {
            if modelType == "qwen2_vl" { return Qwen2VLProcessor(try decode(Qwen2VLProcessorConfiguration.self, json), tokenizer: tokenizer) }
            return Qwen25VLProcessor(try decode(Qwen25VLProcessorConfiguration.self, json), tokenizer: tokenizer)
        }
        let costs = ImageCosts(minimum: 1_024, tokenPixels: 28, maximum: 1_280, mergesVideoFrames: true)
        for (width, height) in [(896, 504), (640, 360), (448, 252)] {
            let a = try writePicture(folder, "a\(width).png", width: width, height: height, gray: 0)
            let b = try writePicture(folder, "b\(width).png", width: width, height: height, gray: 1)
            let made = try await Self.run([WireMessage(role: "user", content: "x", clips: [[Self.moment(1, a, b)]])],
                                          modelType: modelType, limits: limits, makeProcessor: make)
            #expect(made.input.video == nil, "\(modelType) \(width)")
            #expect(made.input.image != nil)
            #expect(made.plan.inputs.count == 1)
            if case .moment(let frames, let merged) = made.plan.inputs[0] { #expect(frames == [a] && !merged) } else { Issue.record("not a moment") }
            #expect(!made.plan.messages.map(\.content).joined().contains("<|video_pad|>"))
            #expect(made.imageTokens == nil || made.imageTokens == [], "a moment is not a picture")
            let expected = ClipPolicy.frameTokens(width: width, height: height, longestSide: width, costs: costs)
            #expect(made.momentTokens == [expected], "\(modelType) \(width) x \(height) got \(String(describing: made.momentTokens)) imageTokens \(String(describing: made.imageTokens))")
        }
    }

    @Test(arguments: ["qwen3_5"]) func everyQwenProcessorTakesAMomentAsOneVideo(_ modelType: String) async throws {
        let folder = try makeFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let a = try writePicture(folder, "a.png", width: 448, height: 252, gray: 0)
        let b = try writePicture(folder, "b.png", width: 448, height: 252, gray: 1)
        let made = try await Self.run([WireMessage(role: "user", content: "x", clips: [[Self.moment(1, a, b), Self.moment(2, b, a)]])],
                                      modelType: modelType)
        let video = try #require(made.input.video)
        #expect(video.frames?.count == 2)
        #expect(video.frames?.allSatisfy { $0.t == 1 } == true)
        #expect(made.momentTokens == [112, 112])
        let first = try #require(video.frames?[0])
        #expect(abs(Self.mean(video.pixels, rows: 0 ..< Self.rows(first))) < 0.1)
    }
}
