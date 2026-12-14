import CryptoKit
import Foundation
import ImageIO

/// Why a picture in an answer did not load. `message` is the one plain sentence the card shows.
public enum AnswerImageError: Error, Equatable, Sendable {
    case localNetwork
    case notAPicture
    case tooLarge
    case timedOut
    case failed
    case outsideFolders
    case unsupported

    public var message: String {
        switch self {
        case .localNetwork: "This address is on your local network."
        case .notAPicture: "That isn\u{2019}t a picture."
        case .tooLarge: "The picture is larger than 20 MB."
        case .timedOut: "The picture didn\u{2019}t load in time."
        case .failed: "The picture didn\u{2019}t load."
        case .outsideFolders: "This picture is outside the folders Bismuth may read."
        case .unsupported: "Bismuth can\u{2019}t show pictures from this kind of address."
        }
    }
}

/// A picture that is ready to draw: a file on disk (a cache copy, or the user's own file for a local picture).
public struct AnswerImage: Equatable, Sendable {
    public let file: URL
    public let mime: String
}

/// What the picture view needs from a loader; tests give it a fake.
public protocol AnswerImageFetching: Sendable {
    func cached(_ url: URL, chatID: UUID) -> AnswerImage?
    func load(_ address: AnswerImageAddress, chatID: UUID, scopes: Scopes) async throws -> AnswerImage
}

/// Loads the pictures a model's answer points at: web pictures (fetched, then cached in the chat's attachments
/// folder), local files and `data:` URLs. Nothing here reaches the hidden browser's data store or any shared
/// session, cookie jar or cache.
public struct AnswerImageLoader: AnswerImageFetching {
    public static let maxBytes = 20 * 1024 * 1024
    static let allowedTypes: [String: String] = ["image/png": "png", "image/jpeg": "jpg", "image/gif": "gif",
                                                 "image/webp": "webp", "image/heic": "heic"]

    private let session: URLSession
    private let store: AttachmentStore
    private let home: URL
    private let dataDirectory: URL
    private let timeout: TimeInterval
    private let resolveHosts: Bool

    /// - Parameters:
    ///   - session: made by ``makeSession(protocolClasses:)``; tests pass one with a stubbed transport.
    ///   - resolveHosts: also looks a host's addresses up before connecting (see `NetworkTarget.isLocal`).
    public init(session: URLSession = AnswerImageLoader.makeSession(), store: AttachmentStore, home: URL,
                dataDirectory: URL, timeout: TimeInterval = 15, resolveHosts: Bool = true) {
        self.session = session
        self.store = store
        self.home = home
        self.dataDirectory = dataDirectory
        self.timeout = timeout
        self.resolveHosts = resolveHosts
    }

    /// An ephemeral session: no cookies, no URL cache, no credential storage, default headers only.
    public static func makeSession(protocolClasses: [AnyClass] = []) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 15
        if !protocolClasses.isEmpty { config.protocolClasses = protocolClasses }
        return URLSession(configuration: config)
    }

    /// The saved copy of a web picture, if this chat already loaded it. Reads the file system only.
    public func cached(_ url: URL, chatID: UUID) -> AnswerImage? {
        guard let hit = store.answerImage(key: url.absoluteString, chatID: chatID) else { return nil }
        return AnswerImage(file: hit.file, mime: hit.mime)
    }

    /// Loads a picture. Web pictures come from the cache when this chat has them, so there is no second fetch.
    public func load(_ address: AnswerImageAddress, chatID: UUID, scopes: Scopes) async throws -> AnswerImage {
        switch address {
        case .web(let url):
            if let hit = cached(url, chatID: chatID) { return hit }
            let (data, mime) = try await fetch(url)
            return try save(data, mime: mime, key: url.absoluteString, chatID: chatID)
        case .local(let url):
            return try await Task.detached { try loadLocal(url, scopes: scopes, chatID: chatID) }.value
        case .inline(let mime, let data):
            guard Self.allowedTypes[mime] != nil else { throw AnswerImageError.notAPicture }
            guard data.count <= Self.maxBytes else { throw AnswerImageError.tooLarge }
            let key = "data:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            if let hit = store.answerImage(key: key, chatID: chatID) { return AnswerImage(file: hit.file, mime: hit.mime) }
            return try save(data, mime: mime, key: key, chatID: chatID)
        case .unsupported:
            throw AnswerImageError.unsupported
        }
    }

    // MARK: local

    private func loadLocal(_ url: URL, scopes: Scopes, chatID: UUID) throws -> AnswerImage {
        let work = BismuthPaths.workDirectory(chatID: chatID, environment: ["BISMUTH_DATA_DIR": dataDirectory.path])
        let real: URL
        switch PathScope.check(url.path, scopes: scopes, home: home, workDirectory: work, dataDirectory: dataDirectory) {
        case .failure: throw AnswerImageError.outsideFolders
        case .success(let resolved): real = resolved
        }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: real.path),
              attributes[.type] as? FileAttributeType == .typeRegular else { throw AnswerImageError.failed }
        if let size = attributes[.size] as? Int, size > Self.maxBytes { throw AnswerImageError.tooLarge }
        guard let handle = try? FileHandle(forReadingFrom: real) else { throw AnswerImageError.failed }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: Self.maxBytes + 1)) ?? Data()
        if data.count > Self.maxBytes { throw AnswerImageError.tooLarge }
        let mime = try Self.sniff(data)
        return AnswerImage(file: real, mime: mime)
    }

    // MARK: web

    private func fetch(_ url: URL) async throws -> (Data, String) {
        try await withThrowingTaskGroup(of: (Data, String).self) { group in
            group.addTask { try await fetchBody(url) }
            group.addTask {
                try await Task.sleep(for: .seconds(timeout))
                throw AnswerImageError.timedOut
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw AnswerImageError.failed }
            return first
        }
    }

    private func fetchBody(_ url: URL) async throws -> (Data, String) {
        guard await !isLocal(url) else { throw AnswerImageError.localNetwork }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        let guardian = RedirectGuard(resolveHosts: resolveHosts)
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: guardian)
            // Stops the transfer however this scope ends (a size stop, a timeout, a refusal).
            defer { bytes.task.cancel() }
            if guardian.blocked { throw AnswerImageError.localNetwork }
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw AnswerImageError.failed
            }
            let label = (http.value(forHTTPHeaderField: "Content-Type") ?? "")
                .split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
            guard Self.allowedTypes[label] != nil else { throw AnswerImageError.notAPicture }
            if http.expectedContentLength > Int64(Self.maxBytes) { throw AnswerImageError.tooLarge }
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count > Self.maxBytes { throw AnswerImageError.tooLarge }
            }
            return (data, label)
        } catch let error as AnswerImageError {
            throw error
        } catch let error as URLError where error.code == .timedOut {
            throw AnswerImageError.timedOut
        } catch is CancellationError {
            throw AnswerImageError.timedOut
        } catch {
            if guardian.blocked { throw AnswerImageError.localNetwork }
            throw AnswerImageError.failed
        }
    }

    private func isLocal(_ url: URL) async -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return true }
        return await NetworkTarget.isLocal(url, resolve: resolveHosts)
    }

    /// Refuses a redirect to a local address (checked the same way as the first address) or off `http`/`https`.
    private final class RedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var _blocked = false
        private let resolveHosts: Bool
        init(resolveHosts: Bool) { self.resolveHosts = resolveHosts }
        var blocked: Bool { lock.withLock { _blocked } }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            guard let url = request.url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  await !NetworkTarget.isLocal(url, resolve: resolveHosts) else {
                lock.withLock { _blocked = true }
                task.cancel()
                return nil
            }
            return request
        }
    }

    // MARK: shared

    /// The kind of picture the bytes are, by what ImageIO sees (not by a label); throws unless it decodes as one of the
    /// five accepted types.
    static func sniff(_ data: Data) throws -> String {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
              CGImageSourceCreateImageAtIndex(source, 0, nil) != nil,
              let type = CGImageSourceGetType(source) as String? else { throw AnswerImageError.notAPicture }
        let known = ["public.png": "image/png", "public.jpeg": "image/jpeg", "com.compuserve.gif": "image/gif",
                     "org.webmproject.webp": "image/webp", "public.heic": "image/heic"]
        guard let mime = known[type] else { throw AnswerImageError.notAPicture }
        return mime
    }

    private func save(_ data: Data, mime: String, key: String, chatID: UUID) throws -> AnswerImage {
        // The saved type is what the bytes are, not what the server or the data: URL called them.
        let actual = try Self.sniff(data)
        guard Self.allowedTypes[mime] != nil, let ext = Self.allowedTypes[actual] else { throw AnswerImageError.notAPicture }
        do {
            return AnswerImage(file: try store.saveAnswerImage(data, key: key, ext: ext, chatID: chatID), mime: actual)
        } catch {
            throw AnswerImageError.failed
        }
    }
}
