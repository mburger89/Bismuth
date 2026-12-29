import CryptoKit
import Foundation

public enum VerifiedDownloadError: Error, Equatable {
    case httpStatus(Int)
    case sizeMismatch(expected: Int, received: Int)
    case checksumMismatch
    case notEnoughSpace
}

/// Downloads one file of a known size and SHA-256. The destination only ever holds a file that passed both checks.
public struct VerifiedDownload: Sendable {
    /// Kept free beyond the file itself, so a download never fills the disk to the last byte.
    static let spareBytes: Int64 = 1 << 30

    private let configuration: URLSessionConfiguration
    private let freeSpace: @Sendable (URL) -> Int64?

    public init(configuration: URLSessionConfiguration = .default,
                freeSpace: @escaping @Sendable (URL) -> Int64? = VerifiedDownload.availableBytes) {
        self.configuration = configuration
        self.freeSpace = freeSpace
    }

    /// The room on the volume holding `folder`, nil when it can't be told.
    public static func availableBytes(at folder: URL) -> Int64? {
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                          .volumeAvailableCapacityKey])
        // Some volumes answer 0 for the first key only, because they don't know it.
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values?.volumeAvailableCapacity.map(Int64.init)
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

    /// Streams to `<sha256>.<UUID>.part` (unique per download) beside `final` while hashing, then renames. A file of the right
    /// size already at `final` is kept: it got there only after its hash was checked. Any failure, including cancellation,
    /// deletes the `.part` file and throws.
    public func fetch(_ url: URL, bytes: Int, sha256: String, to final: URL,
                      progress: @Sendable (Double) -> Void) async throws {
        let fm = FileManager.default
        let directory = final.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if let size = (try? final.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size == bytes { return }
        if let free = freeSpace(directory), free < Int64(bytes) + Self.spareBytes { throw VerifiedDownloadError.notEnoughSpace }
        let part = directory.appendingPathComponent("\(sha256).\(UUID().uuidString).part")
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
        let task = session.dataTask(with: URLRequest(url: url))
        var hasher = SHA256()
        var received = 0
        try await withTaskCancellationHandler {
            task.resume()
            for try await chunk in receiver.chunks {
                try Task.checkCancellation()
                try handle.write(contentsOf: chunk)
                hasher.update(data: chunk)
                received += chunk.count
                progress(min(1, Double(received) / Double(max(bytes, 1))))
            }
        } onCancel: {
            task.cancel()
        }
        try Task.checkCancellation()
        guard received == bytes else {
            throw VerifiedDownloadError.sizeMismatch(expected: bytes, received: received)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == sha256.lowercased() else { throw VerifiedDownloadError.checksumMismatch }
        try handle.close()
        try? fm.removeItem(at: final)
        try fm.moveItem(at: part, to: final)
        succeeded = true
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
            continuation.finish(throwing: VerifiedDownloadError.httpStatus(http.statusCode))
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
