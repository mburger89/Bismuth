import CryptoKit
import Foundation

public enum ProjectorDownloadError: Error, Equatable {
    case httpStatus(Int)
    case sizeMismatch(expected: Int, received: Int)
    case checksumMismatch
}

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

    /// Deletes every `*.part` file in `directory`: leftovers of a download the app did not get to clean up.
    /// Call at launch, when no download can be running.
    public static func removeLeftovers(in directory: URL) {
        let fm = FileManager.default
        for url in (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        where url.pathExtension == "part" {
            try? fm.removeItem(at: url)
        }
    }

    /// Streams to `<sha256>.<UUID>.part` (unique per download) while hashing, then renames to `<sha256>.gguf` and records it for `model`.
    /// Any failure, including cancellation, deletes the `.part` file and throws.
    public func start(_ known: KnownProjector, for model: ModelEntry,
                      progress: @Sendable (Double) -> Void) async throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let final = directory.appendingPathComponent("\(known.sha256).gguf")
        let part = directory.appendingPathComponent("\(known.sha256).\(UUID().uuidString).part")
        // A finished file only exists after its hash was verified.
        if let size = (try? final.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size == known.bytes {
            try index.record(final, for: model)
            return final
        }
        guard fm.createFile(atPath: part.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let handle = try FileHandle(forWritingTo: part)
        var succeeded = false
        defer {
            try? handle.close()
            if !succeeded { try? fm.removeItem(at: part) }
        }

        let receiver = ChunkReceiver()
        let session = URLSession(configuration: configuration, delegate: receiver, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: URLRequest(url: known.url))
        var hasher = SHA256()
        var received = 0
        try await withTaskCancellationHandler {
            task.resume()
            for try await chunk in receiver.chunks {
                try Task.checkCancellation()
                try handle.write(contentsOf: chunk)
                hasher.update(data: chunk)
                received += chunk.count
                progress(min(1, Double(received) / Double(max(known.bytes, 1))))
            }
        } onCancel: {
            task.cancel()
        }
        try Task.checkCancellation()
        guard received == known.bytes else {
            throw ProjectorDownloadError.sizeMismatch(expected: known.bytes, received: received)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == known.sha256.lowercased() else { throw ProjectorDownloadError.checksumMismatch }
        try handle.close()
        try? fm.removeItem(at: final)
        try fm.moveItem(at: part, to: final)
        succeeded = true
        try index.record(final, for: model)
        return final
    }
}

/// Feeds the body of one data task into an async stream; fails the stream on an HTTP error or a transport error.
private final class ChunkReceiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let chunks: AsyncThrowingStream<Data, Error>
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation

    override init() {
        (chunks, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        super.init()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            continuation.finish(throwing: ProjectorDownloadError.httpStatus(http.statusCode))
            completionHandler(.cancel)
        } else {
            completionHandler(.allow)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        continuation.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        continuation.finish(throwing: error)
    }
}
