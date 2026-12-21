import Foundation

/// What a multimodal projector needs for an image to be read well.
public enum ProjectorTokens {
    /// The `clip.projector_type` values of the Qwen-VL projectors.
    public static let qwenVLTypes: Set<String> = ["qwen2vl_merger", "qwen2.5vl_merger", "qwen3vl_merger"]

    /// The fewest tokens an image should take: llama.cpp warns that Qwen-VL models need at least 1,024 to work
    /// correctly on grounding tasks, and fewer make the model misread pictures. nil leaves llama.cpp's own default.
    public static func minimumImageTokens(projectorType: String?) -> Int? {
        guard let projectorType, qwenVLTypes.contains(projectorType) else { return nil }
        return 1_024
    }

    /// Pixels one image token covers on a side: the projector's patch size times its 2 x 2 merge, for the Qwen-VL types
    /// (patch 14 gives 28, patch 16 gives 32). nil for other projectors or an implausible patch size.
    public static func tokenPixels(projectorType: String?, patchSize: Int?) -> Int? {
        guard let projectorType, qwenVLTypes.contains(projectorType), let patchSize, (4...64).contains(patchSize) else { return nil }
        return patchSize * 2
    }

    /// Whether the engine merges the two frames of a video moment into one chunk: the Qwen-VL projectors do (mtmd's
    /// temporal merge of two neighbouring video frames). Read from the projector file's header, so it is known at load,
    /// before the projector itself is created on the first picture.
    public static func mergesVideoFrames(projectorType: String?) -> Bool {
        guard let projectorType else { return false }
        return qwenVLTypes.contains(projectorType)
    }
}
