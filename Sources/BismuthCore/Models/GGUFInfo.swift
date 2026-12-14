public struct GGUFInfo: Sendable, Equatable, Codable {
    public var architecture: String
    public var name: String?
    public var fileType: UInt32?
    public var blockCount: Int
    public var contextLength: Int
    public var embeddingLength: Int
    public var headCount: Int
    /// One per layer when the key is an array, else `[n]`.
    public var headCountKV: [Int]
    public var keyLength: Int?
    public var valueLength: Int?
    public var expertCount: Int?
    public var expertUsedCount: Int?
    public var chatTemplate: String?
    public var fileSize: Int64

    public init(architecture: String, name: String? = nil, fileType: UInt32? = nil, blockCount: Int,
                contextLength: Int, embeddingLength: Int, headCount: Int, headCountKV: [Int],
                keyLength: Int? = nil, valueLength: Int? = nil, expertCount: Int? = nil,
                expertUsedCount: Int? = nil, chatTemplate: String? = nil, fileSize: Int64) {
        self.architecture = architecture
        self.name = name
        self.fileType = fileType
        self.blockCount = blockCount
        self.contextLength = contextLength
        self.embeddingLength = embeddingLength
        self.headCount = headCount
        self.headCountKV = headCountKV
        self.keyLength = keyLength
        self.valueLength = valueLength
        self.expertCount = expertCount
        self.expertUsedCount = expertUsedCount
        self.chatTemplate = chatTemplate
        self.fileSize = fileSize
    }
}
