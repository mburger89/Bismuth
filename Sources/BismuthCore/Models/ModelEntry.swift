import Foundation

public enum ModelSource: String, Codable, Sendable { case lmStudio, hermes, ollama, folder, huggingFace }

public enum ModelFormat: String, Codable, Sendable { case gguf, mlx }

/// Where a model's MTP layer, which guesses the next tokens, is.
public enum MTPSource: Codable, Sendable, Equatable {
    /// In the model file itself.
    case builtIn
    /// In an `mtp-*.gguf` beside the model.
    case file(URL, bytes: UInt64)
}

public struct ModelEntry: Identifiable, Codable, Sendable, Equatable {
    /// Stable: "lmStudio:<relative path>", "hermes:<file>", "ollama:<name>:<tag>", "folder:<abs path>", "hf:<org>/<repo>".
    public var id: String
    /// GGUF general.name, else the file name without extension; Ollama: "<name>:<tag>".
    public var displayName: String
    public var source: ModelSource
    public var fileURL: URL
    public var info: GGUFInfo?
    public var isOffline: Bool
    /// File modification date when `info` was read; cached info is reused only while size and date both match.
    public var modifiedAt: Date?
    /// Why the model cannot be loaded although its first file is here (for example a missing part of a split model).
    public var unavailableReason: String?
    /// The projector (mmproj GGUF) that lets a GGUF model see images.
    public var projectorURL: URL?
    /// Set for a model that can see in principle but has no projector here; says which one to download.
    public var knownVisionModel: KnownProjector?
    /// An MLX model whose vision weights are in its own folder: it can see with no projector file.
    public var seesWithoutProjector: Bool
    /// For an MLX entry `fileURL` is the model folder (the snapshot folder in the Hugging Face cache).
    public var format: ModelFormat
    /// The model's MTP layer; nil when it has none that Bismuth uses.
    public var mtp: MTPSource?

    public init(id: String, displayName: String, source: ModelSource, fileURL: URL,
                info: GGUFInfo? = nil, isOffline: Bool = false, modifiedAt: Date? = nil,
                unavailableReason: String? = nil, projectorURL: URL? = nil,
                knownVisionModel: KnownProjector? = nil, format: ModelFormat = .gguf,
                seesWithoutProjector: Bool = false, mtp: MTPSource? = nil) {
        self.id = id
        self.displayName = displayName
        self.source = source
        self.fileURL = fileURL
        self.info = info
        self.isOffline = isOffline
        self.modifiedAt = modifiedAt
        self.unavailableReason = unavailableReason
        self.projectorURL = projectorURL
        self.knownVisionModel = knownVisionModel
        self.format = format
        self.seesWithoutProjector = seesWithoutProjector
        self.mtp = mtp
    }

    /// Whether the model can be shown pictures: it has a projector, or its own folder holds the vision weights.
    public var canSee: Bool { projectorURL != nil || seesWithoutProjector }

    /// Cache files written before MLX support have no `format`; they are GGUF.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        displayName = try c.decode(String.self, forKey: .displayName)
        source = try c.decode(ModelSource.self, forKey: .source)
        fileURL = try c.decode(URL.self, forKey: .fileURL)
        info = try c.decodeIfPresent(GGUFInfo.self, forKey: .info)
        isOffline = try c.decode(Bool.self, forKey: .isOffline)
        modifiedAt = try c.decodeIfPresent(Date.self, forKey: .modifiedAt)
        unavailableReason = try c.decodeIfPresent(String.self, forKey: .unavailableReason)
        projectorURL = try c.decodeIfPresent(URL.self, forKey: .projectorURL)
        knownVisionModel = try c.decodeIfPresent(KnownProjector.self, forKey: .knownVisionModel)
        format = try c.decodeIfPresent(ModelFormat.self, forKey: .format) ?? .gguf
        seesWithoutProjector = try c.decodeIfPresent(Bool.self, forKey: .seesWithoutProjector) ?? false
        mtp = try c.decodeIfPresent(MTPSource.self, forKey: .mtp)
    }
}
