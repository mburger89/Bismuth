import BismuthCore
import BismuthEngineCommon
import CoreImage
import CoreMedia
import Foundation
import MLX
import MLXLMCommon
import MLXVLM

/// A one-shot box for the prompt tokens Bismuth rendered itself. The tokenizer shim hands them to whichever processor asks
/// for a chat template, so the model's own picture processor works on our prompt instead of building one.
/// It is set and consumed inside `container.perform`, so two requests can't mix.
final class PreparedTokens: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [Int]?

    func set(_ tokens: [Int]) { lock.lock(); self.tokens = tokens; lock.unlock() }

    /// The tokens, once. Empty afterwards.
    func take() -> [Int]? { lock.lock(); defer { lock.unlock() }; let taken = tokens; tokens = nil; return taken }

    func clear() { lock.lock(); tokens = nil; lock.unlock() }

    var isEmpty: Bool { lock.lock(); defer { lock.unlock() }; return tokens == nil }
}

/// Forwards everything to the real tokenizer, except that `applyChatTemplate` returns (and clears) the prepared tokens when
/// some are set. With nothing set it is the real tokenizer.
struct PictureShimTokenizer: MLXLMCommon.Tokenizer {
    let base: any MLXLMCommon.Tokenizer
    let prepared: PreparedTokens

    func encode(text: String, addSpecialTokens: Bool) -> [Int] { base.encode(text: text, addSpecialTokens: addSpecialTokens) }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { base.decode(tokenIds: tokenIds, skipSpecialTokens: skipSpecialTokens) }
    func convertTokenToId(_ token: String) -> Int? { base.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { base.convertIdToToken(id) }
    func makeStreamingDetokenizer() -> any StreamingDetokenizer { base.makeStreamingDetokenizer() }
    var bosToken: String? { base.bosToken }
    var eosToken: String? { base.eosToken }
    var unknownToken: String? { base.unknownToken }

    func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
                           additionalContext: [String: any Sendable]?) throws -> [Int] {
        if let tokens = prepared.take() { return tokens }
        return try base.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext)
    }
}

/// A picture that can't be sent. Its text is shown to the user; it names the file but nothing else, and stays out of stderr.
struct MLXPictureError: Error, CustomStringConvertible {
    let description: String
}

enum MLXPictures {
    /// What a request sends: the messages with their markers, and the media in marker order.
    struct Plan: Equatable {
        var messages: [WireMessage]
        var inputs: [EngineReply.MediaInput]
        /// True when a moment goes as two frames in one video.
        var merged: Bool { inputs.contains { if case .moment(_, true) = $0 { true } else { false } } }
    }

    /// The library lists every picture's pixels before every video's, and the model fills the markers in order from that one
    /// list. So a video before a picture would get the picture's pixels and the other way round. Merged moments are only safe
    /// when no picture comes after one.
    static func orderIsSafe(_ inputs: [EngineReply.MediaInput]) -> Bool {
        var seenMoment = false
        for input in inputs {
            switch input {
            case .moment(_, true): seenMoment = true
            case .picture: if seenMoment { return false }
            case .moment: break
            }
        }
        return true
    }

    /// The markers and media for a request. A Qwen3 model gets each moment as one video of its two frames; where a picture
    /// follows a video, or for any other family, each moment is its first frame as a picture. A request with neither pictures
    /// nor clips comes back exactly as it was.
    static func plan(_ messages: [WireMessage], family: MLXVisionFamily) -> Plan {
        var merging = family.momentMarker != nil   // not `mergesVideoFrames`: Qwen2/2.5-VL are priced merged but sent as pictures
        var inputs = EngineReply.mediaInputs(in: messages, merging: merging)
        if merging, !orderIsSafe(inputs) {
            merging = false
            inputs = EngineReply.mediaInputs(in: messages, merging: false)
        }
        let marked = PromptRenderer.insertingMarkers(messages, marker: family.marker, alsoNeutralising: family.guardedStrings,
                                                     clipFrames: 1, momentMarker: merging ? family.momentMarker : nil)
        return Plan(messages: marked, inputs: inputs)
    }

    /// Reads the media, hands `tokens` (our rendered prompt, with one marker per input) to the model's own processor and
    /// returns its input: pixels, and the prompt with each marker expanded. `imageTokens` is how many tokens each picture
    /// took and `momentTokens` each moment, in order; nil when that can't be told.
    /// `tokenSide` (pixels one token covers) lets pictures keep the minimum size in `limits` when a request also has
    /// clips: the library applies one minimum to pictures and videos alike, so with clips the minimum is taken out of the
    /// request and the pictures are enlarged here instead.
    static func prepare(context: ModelContext, prepared: PreparedTokens, tokens: [Int], inputs: [EngineReply.MediaInput],
                        limits: UserInput.Processing, tokenSide: Int? = nil) async throws
        -> (input: LMInput, imageTokens: [Int]?, momentTokens: [Int]?) {
        try await prepare(processor: context.processor, prepared: prepared, tokens: tokens, inputs: inputs, limits: limits, tokenSide: tokenSide)
    }

    /// The same on a bare processor, so tests can use the library's real processors without building a model.
    static func prepare(processor: any UserInputProcessor, prepared: PreparedTokens, tokens: [Int], inputs: [EngineReply.MediaInput],
                        limits: UserInput.Processing, tokenSide: Int? = nil) async throws
        -> (input: LMInput, imageTokens: [Int]?, momentTokens: [Int]?) {
        let hasMoments = inputs.contains { if case .moment = $0 { true } else { false } }
        var processing = limits
        var minimum: Int?
        if hasMoments {
            // Two frames per video, as given: no resampling by time, none dropped.
            processing.video = UserInput.VideoProcessing(targetFrames: 2)
            minimum = limits.minPixels
            processing.minPixels = nil
        }
        var images: [UserInput.Image] = []
        var videos: [UserInput.Video] = []
        for input in inputs {
            switch input {
            case .picture(let path):
                var picture = try read(path)
                if let minimum, let tokenSide { picture = raised(picture, minPixels: minimum, factor: tokenSide) }
                images.append(.ciImage(picture))
            case .moment(let frames, let merged):
                let pictures = try frames.map { try read($0, frame: true) }
                if merged {
                    // Distinct times, or the library takes the two frames for one.
                    let stamped = pictures.enumerated().map { index, picture in
                        UserInput.VideoFrame(image: .ciImage(picture), timeStamp: CMTime(value: CMTimeValue(index) * 300, timescale: 600))
                    }
                    videos.append(.frames(stamped))
                } else if let first = pictures.first {
                    images.append(.ciImage(first))
                }
            }
        }
        prepared.set(tokens)
        defer { prepared.clear() }
        var request = UserInput(prompt: "", images: images, videos: videos)
        request.processing = processing
        let input = try await processor.prepare(input: request)
        let counts = markerRuns(before: tokens, after: input, inputs: inputs)
        return (input, counts?.pictures, counts?.moments)
    }

    /// The old route: pictures only.
    static func prepare(processor: any UserInputProcessor, prepared: PreparedTokens, tokens: [Int], imagePaths: [String],
                        limits: UserInput.Processing) async throws -> (input: LMInput, imageTokens: [Int]?) {
        let made = try await prepare(processor: processor, prepared: prepared, tokens: tokens,
                                     inputs: imagePaths.map { .picture($0) }, limits: limits)
        return (made.input, made.imageTokens)
    }

    /// Throws "Couldn't read image <file name>." for a picture that is gone or isn't one; for a video's frame, "Couldn't read a
    /// frame of a video." with no name.
    static func read(_ path: String, frame: Bool = false) throws -> CIImage {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.isReadableFile(atPath: path), let image = CIImage(contentsOf: url),
              image.extent.width >= 1, image.extent.height >= 1, image.extent.width.isFinite, image.extent.height.isFinite else {
            throw MLXPictureError(description: frame ? "Couldn't read a frame of a video." : "Couldn't read image \(url.lastPathComponent).")
        }
        return image
    }

    /// The picture enlarged the way the library would for `minPixels` (whole tokens of `factor` pixels a side), so a picture
    /// keeps its minimum when the request has no minimum of its own. A picture that already covers it is returned as it is.
    static func raised(_ image: CIImage, minPixels: Int, factor: Int) -> CIImage {
        let width = Double(image.extent.width), height = Double(image.extent.height)
        func rounded(_ x: Double) -> Int { max(factor, Int((x / Double(factor)).rounded(.toNearestOrEven)) * factor) }
        guard rounded(width) * rounded(height) < minPixels else { return image }
        let beta = (Double(minPixels) / (width * height)).squareRoot()
        let target = CGSize(width: Int((width * beta / Double(factor)).rounded(.up)) * factor,
                            height: Int((height * beta / Double(factor)).rounded(.up)) * factor)
        return image.resampled(to: target, method: .lanczos)
    }

    /// Each marker's run of pad tokens, in order, split into pictures and moments. The pad token is the one the processor
    /// added most of; with merged moments the next most added is the video pad. nil unless the runs match the inputs one to one.
    static func markerRuns(before: [Int], after input: LMInput, inputs: [EngineReply.MediaInput]) -> (pictures: [Int]?, moments: [Int]?)? {
        guard !inputs.isEmpty, input.image != nil || input.video != nil else { return nil }
        let expanded = input.text.tokens.reshaped(-1).asArray(Int.self)
        var added: [Int: Int] = [:]
        for token in expanded { added[token, default: 0] += 1 }
        for token in before { added[token, default: 0] -= 1 }
        let ranked = added.filter { $0.value > 0 }.sorted { $0.value > $1.value }
        guard let first = ranked.first else { return nil }
        let merged = inputs.contains { if case .moment(_, true) = $0 { true } else { false } }
        var pads: Set<Int> = [first.key]
        if merged, ranked.count > 1 { pads.insert(ranked[1].key) }
        var runs: [Int] = []
        var current = 0
        var currentToken = -1
        for token in expanded {
            if pads.contains(token), current == 0 || token == currentToken { current += 1; currentToken = token }
            else {
                if current > 0 { runs.append(current); current = 0 }
                if pads.contains(token) { current = 1; currentToken = token }
            }
        }
        if current > 0 { runs.append(current) }
        guard runs.count == inputs.count else { return nil }
        var pictures: [Int] = [], moments: [Int] = []
        for (input, run) in zip(inputs, runs) {
            if case .picture = input { pictures.append(run) } else { moments.append(run) }
        }
        return (pictures.isEmpty ? nil : pictures, moments.isEmpty ? nil : moments)
    }

    /// The picture token is the one the processor added most of; each picture is one run of it. nil unless the runs match
    /// the pictures one to one.
    static func imageTokens(before: [Int], after input: LMInput, pictures: Int) -> [Int]? {
        guard input.image != nil, pictures > 0 else { return nil }
        let expanded = input.text.tokens.reshaped(-1).asArray(Int.self)
        var added: [Int: Int] = [:]
        for token in expanded { added[token, default: 0] += 1 }
        for token in before { added[token, default: 0] -= 1 }
        guard let (pad, gained) = added.max(by: { $0.value < $1.value }), gained > 0 else { return nil }
        var runs: [Int] = []
        var current = 0
        for token in expanded {
            if token == pad { current += 1 } else if current > 0 { runs.append(current); current = 0 }
        }
        if current > 0 { runs.append(current) }
        return runs.count == pictures ? runs : nil
    }

    /// Pixels a Qwen picture must have at least, and the pixels one token covers on a side, from `vision_config`.
    static func qwenTokenSide(configURL: URL) -> Int? {
        guard let data = try? Data(contentsOf: configURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let vision = json["vision_config"] as? [String: Any],
              let patch = (vision["patch_size"] as? NSNumber)?.intValue, (4...64).contains(patch) else { return nil }
        let merge = (vision["spatial_merge_size"] as? NSNumber)?.intValue ?? 2
        guard (1...8).contains(merge) else { return nil }
        return patch * merge
    }

    /// The size limits for a request: a picture covers at least `minimumTokens` tokens of `tokenSide` pixels a side.
    static func limits(minimumTokens: Int?, tokenSide: Int) -> UserInput.Processing {
        guard let minimumTokens else { return UserInput.Processing() }
        return UserInput.Processing(minPixels: minimumTokens * tokenSide * tokenSide)
    }

    /// The fewest tokens a Qwen picture takes (nil: the library's own minimum). Chosen by measurement on the 4B model.
    static let qwenMinimumTokens: Int? = 1_024

    /// The most tokens the library gives a Qwen picture (its own default budget, 1,280 of `tokenSide` squared pixels; measured
    /// 1,225 for a 1,500 x 1,500 picture). The app uses it to cap its estimate of a big picture.
    static let qwenMaximumTokens: Int? = 1_280
}
