import Foundation

/// The sampling values a model file recommends for itself: GGUF `general.sampling.*` or an MLX folder's
/// `generation_config.json`.
public struct FileSampling: Codable, Sendable, Equatable {
    public var temperature: Double?, topP: Double?, topK: Int?, minP: Double?, presencePenalty: Double?

    public init(temperature: Double? = nil, topP: Double? = nil, topK: Int? = nil, minP: Double? = nil,
                presencePenalty: Double? = nil) {
        self.temperature = temperature
        self.topP = topP
        self.topK = topK
        self.minP = minP
        self.presencePenalty = presencePenalty
    }

    public var isEmpty: Bool {
        temperature == nil && topP == nil && topK == nil && minP == nil && presencePenalty == nil
    }

    /// Ranges: temperature 0...2, top_p and min_p 0...1, presence 0...2, top_k 0...200 (the settings panel's stepper). A
    /// value out of range, non-finite or fractional (top_k) is dropped on its own; a negative top_k means off, so 0.
    /// nil when nothing is left.
    public static func sanitised(temperature: Double?, topP: Double?, topK: Double?, minP: Double?,
                                 presence: Double?) -> FileSampling? {
        func within(_ value: Double?, _ range: ClosedRange<Double>) -> Double? {
            guard let value, value.isFinite, range.contains(value) else { return nil }
            return value
        }
        var k: Int?
        if let topK, topK.isFinite, topK == topK.rounded() {
            if topK < 0 { k = 0 } else if topK <= 200 { k = Int(topK) }
        }
        let result = FileSampling(temperature: within(temperature, 0...2), topP: within(topP, 0...1), topK: k,
                                  minP: within(minP, 0...1), presencePenalty: within(presence, 0...2))
        return result.isEmpty ? nil : result
    }

    /// A float32 read from a file as the decimal it was written as: `Double(Float(0.6))` is 0.6000000238.
    static func shortest(_ value: Float) -> Double {
        Double("\(value)") ?? Double(value)
    }
}
