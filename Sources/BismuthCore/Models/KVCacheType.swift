public enum KVCacheType: String, Codable, Sendable, CaseIterable {
    case f16, q8_0, q4_0

    public var bytesPerElement: Double {
        switch self {
        case .f16: 2
        case .q8_0: 34.0 / 32.0
        case .q4_0: 18.0 / 32.0
        }
    }
}
