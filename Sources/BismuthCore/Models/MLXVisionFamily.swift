import Foundation

/// How an MLX model family marks where a picture goes in the prompt. Only families whose processor takes a marker from
/// the chat template are listed; the others (paligemma, idefics3, pixtral, mistral3) build their own prompt and stay text-only.
public struct MLXVisionFamily: Sendable, Equatable {
    /// The text the chat template writes for one picture.
    public let marker: String

    /// The library model type this family was found for.
    public let modelType: String

    init(marker: String, modelType: String) {
        self.marker = marker
        self.modelType = modelType
    }

    /// Qwen2-VL and Qwen2.5-VL in the library put every frame, videos included, in the picture grid and pass no video grid, so a
    /// `<|video_pad|>` there loses the position of every patch (the rope index stops at the first video token). A moment goes as
    /// its first frame and the picture marker instead.
    private var picturesOnlyVideo: Bool { modelType == "qwen2_vl" || modelType == "qwen2_5_vl" }

    /// The text the chat template writes for one video moment (its two frames as one video), nil where a moment goes as its
    /// first frame and the picture marker.
    public var momentMarker: String? { isQwen && !picturesOnlyVideo ? Self.qwenVideo : nil }

    /// True where a moment is priced as the one frame the engine merges it into (the Qwen-VL families, no projector minimum).
    /// For Qwen2-VL and Qwen2.5-VL a moment goes as a picture but, as the request has clips, without the minimum, so it costs the same.
    public var mergesVideoFrames: Bool { isQwen }

    /// True for the Qwen-VL families, whose pictures cost (patch size x merge size)^2 pixels a token and need a minimum size.
    public var isQwen: Bool { marker.contains(Self.qwenPad) }

    /// Text that, typed by the user next to a picture, could shift which picture goes where: the marker, and for Qwen
    /// each of its three pieces, because the processor expands every picture token it finds.
    public var guardedStrings: [String] {
        isQwen ? [marker, Self.qwenPad, Self.qwenVideoPad, Self.qwenVideo, "<|vision_start|>", "<|vision_end|>"] : [marker]
    }

    public static func family(for modelType: String) -> MLXVisionFamily? {
        table[modelType].map { MLXVisionFamily(marker: $0, modelType: modelType) }
    }

    private static let qwenPad = "<|image_pad|>"
    private static let qwenVideoPad = "<|video_pad|>"
    private static let qwenVideo = "<|vision_start|><|video_pad|><|vision_end|>"
    private static let qwen = "<|vision_start|><|image_pad|><|vision_end|>"

    // mistral3 stays out: its processor takes one picture only and decodes and re-encodes the prompt, which would change our tokens.
    // gemma4 and gemma4_unified stay out too: with a picture in the request the library runs the whole prompt through the
    // model in one pass and works out scores (logits) for every position, about 4 GB at 8,192 tokens with its 262,000-word
    // vocabulary and a multiple of that for the softcap, and Stop can't interrupt it. Only its text-only path reads in chunks.
    // A Gemma 4 folder loads and chats as text only until the library reads pictures in chunks, as Gemma 3 does.
    // qwen3_vl_moe stays out for the same reason: the library reads its whole prompt in one pass, without chunks and
    // without a chance to stop, so a long prompt can't be interrupted. Its folders load and chat as text only.
    private static let table: [String: String] = [
        "qwen2_vl": qwen, "qwen2_5_vl": qwen, "qwen3_vl": qwen,
        "qwen3_5": qwen, "qwen3_5_moe": qwen, "qwen3_8": qwen, "qwen3_8_moe": qwen,
        "gemma3": "<start_of_image>",
    ]
}
