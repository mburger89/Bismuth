import Foundation

public typealias ProjectorDownloadError = VerifiedDownloadError

/// Downloads a known projector into Bismuth's own `Projectors/` folder (never into another app's library).
public actor ProjectorDownload {
    private let configuration: URLSessionConfiguration
    private let directory: URL
    private let index: ProjectorIndex

    public init(configuration: URLSessionConfiguration = .default,
                directory: URL = BismuthPaths.projectorsDirectory(),
                index: ProjectorIndex? = nil) {
        self.configuration = configuration
        self.directory = directory
        self.index = index ?? ProjectorIndex(file: directory.appendingPathComponent("index.json"))
    }

    /// Deletes leftover `*.part` files (see `VerifiedDownload.removeLeftovers`).
    public static func removeLeftovers(in directory: URL) { VerifiedDownload.removeLeftovers(in: directory) }

    /// Fetches to `<sha256>.gguf` (see `VerifiedDownload`) and records it for `model`.
    public func start(_ known: KnownProjector, for model: ModelEntry,
                      progress: @Sendable (Double) -> Void) async throws -> URL {
        let final = directory.appendingPathComponent("\(known.sha256).gguf")
        try await VerifiedDownload(configuration: configuration)
            .fetch(known.url, bytes: known.bytes, sha256: known.sha256, to: final, progress: progress)
        try index.record(final, for: model)
        return final
    }
}
