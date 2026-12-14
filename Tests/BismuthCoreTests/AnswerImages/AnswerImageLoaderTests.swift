@testable import BismuthCore
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

/// Answers requests from a script; counts requests and what it sent. Tests using it run one at a time.
final class AnswerStubProtocol: URLProtocol, @unchecked Sendable {
    enum Reply: Sendable {
        case body(Data, type: String?, status: Int = 200)
        case redirect(String)
        case endless(type: String)
        case hang
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _reply: @Sendable (URLRequest) -> Reply = { _ in .hang }
    nonisolated(unsafe) private static var _seen: [URLRequest] = []
    nonisolated(unsafe) private static var _sent = 0
    nonisolated(unsafe) private static var _stopped = false
    static var reply: @Sendable (URLRequest) -> Reply {
        get { lock.withLock { _reply } }
        set { lock.withLock { _reply = newValue } }
    }
    static var seen: [URLRequest] { lock.withLock { _seen } }
    static var sent: Int { lock.withLock { _sent } }
    static var stopped: Bool { lock.withLock { _stopped } }
    static func reset() { lock.withLock { _reply = { _ in .hang }; _seen = []; _sent = 0; _stopped = false } }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.withLock { Self._seen.append(request) }
        let url = request.url!
        let reply = Self.reply(request)
        DispatchQueue.global().async { [self] in
            switch reply {
            case .body(let data, let type, let status):
                var headers = ["Content-Length": "\(data.count)"]
                if let type { headers["Content-Type"] = type }
                client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                                                      headerFields: headers)!, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            case .redirect(let to):
                let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: ["Location": to])!
                client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: to)!), redirectResponse: response)
            case .endless(let type):
                client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                                      headerFields: ["Content-Type": type])!,
                                    cacheStoragePolicy: .notAllowed)
                let chunk = Data(count: 1 << 20)
                while !Self.stopped, Self.sent < 200 << 20 {
                    client?.urlProtocol(self, didLoad: chunk)
                    Self.lock.withLock { Self._sent += chunk.count }
                    Thread.sleep(forTimeInterval: 0.05)
                }
            case .hang:
                break
            }
        }
    }

    override func stopLoading() { Self.lock.withLock { Self._stopped = true } }
}

@Suite(.serialized) struct AnswerImageLoaderTests {
    let chat = UUID()
    let home: URL
    let root: URL
    let png: Data

    init() {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-answer-\(UUID().uuidString)")
        root = home.appendingPathComponent("data/Attachments")
        png = ImageIntakeTests.encode([ImageIntakeTests.makeImage(32, 16)], as: .png)
        AnswerStubProtocol.reset()
    }

    func loader(timeout: TimeInterval = 15, resolve: Bool = false) -> AnswerImageLoader {
        AnswerImageLoader(session: AnswerImageLoader.makeSession(protocolClasses: [AnswerStubProtocol.self]),
                          store: AttachmentStore(root: root), home: home, dataDirectory: home.appendingPathComponent("data"),
                          timeout: timeout, resolveHosts: resolve)
    }

    func scopes(_ readable: [String] = []) -> Scopes { Scopes(readable: readable, writable: [], network: true, shell: false) }

    func web(_ s: String) -> AnswerImageAddress { AnswerImageAddress.classify(s) }

    func fail(_ loader: AnswerImageLoader, _ address: AnswerImageAddress, _ expected: AnswerImageError,
              scopes: Scopes? = nil, sourceLocation: SourceLocation = #_sourceLocation) async {
        do {
            _ = try await loader.load(address, chatID: chat, scopes: scopes ?? self.scopes())
            Issue.record("expected \(expected)", sourceLocation: sourceLocation)
        } catch {
            #expect(error as? AnswerImageError == expected, sourceLocation: sourceLocation)
        }
    }

    // MARK: web

    @Test func loadsAndSavesUnderTheChatsFolder() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        AnswerStubProtocol.reply = { [png] _ in .body(png, type: "image/png") }
        let result = try await loader().load(web("https://img.test/cat.png"), chatID: chat, scopes: scopes())
        #expect(result.file.path.hasPrefix(root.appendingPathComponent(chat.uuidString).path))
        #expect(result.file.pathExtension == "png")
        #expect(try Data(contentsOf: result.file) == png)
    }

    @Test func secondRequestReadsTheFileWithNoFetch() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        AnswerStubProtocol.reply = { [png] _ in .body(png, type: "image/png") }
        let l = loader()
        let first = try await l.load(web("https://img.test/cat.png"), chatID: chat, scopes: scopes())
        #expect(AnswerStubProtocol.seen.count == 1)
        #expect(l.cached(URL(string: "https://img.test/cat.png")!, chatID: chat)?.file == first.file)
        let second = try await l.load(web("https://img.test/cat.png"), chatID: chat, scopes: scopes())
        #expect(second.file == first.file)
        #expect(AnswerStubProtocol.seen.count == 1)
        #expect(l.cached(URL(string: "https://img.test/other.png")!, chatID: chat) == nil)
        #expect(l.cached(URL(string: "https://img.test/cat.png")!, chatID: UUID()) == nil)
    }

    @Test func requestCarriesNoRefererCookiesOrCache() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        AnswerStubProtocol.reply = { [png] _ in .body(png, type: "image/png") }
        _ = try await loader().load(web("https://img.test/cat.png"), chatID: chat, scopes: scopes())
        let request = try #require(AnswerStubProtocol.seen.first)
        #expect(request.value(forHTTPHeaderField: "Referer") == nil)
        #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
        let config = AnswerImageLoader.makeSession().configuration
        #expect(config.urlCache == nil && config.httpCookieStorage == nil && config.urlCredentialStorage == nil)
        #expect(config.httpShouldSetCookies == false)
        #expect(config.timeoutIntervalForResource == 15)
    }

    @Test(arguments: ["image/jpeg", "image/gif", "image/webp", "image/heic"])
    func acceptedTypesNeedDecodableBytes(_ type: String) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let bytes = ImageIntakeTests.encode([ImageIntakeTests.makeImage(8, 8)], as: .png)
        AnswerStubProtocol.reply = { _ in .body(bytes, type: type) }
        // The bytes are what decodes, not the label: a PNG sent as these types still loads, and is saved as a PNG.
        let result = try await loader().load(web("https://img.test/a"), chatID: chat, scopes: scopes())
        #expect(result.file.pathExtension == "png")
        #expect(result.mime == "image/png")
    }

    @Test func wrongTypeOrUndecodableBytesIsNotAPicture() async {
        defer { try? FileManager.default.removeItem(at: home) }
        AnswerStubProtocol.reply = { [png] _ in .body(png, type: "text/html") }
        await fail(loader(), web("https://img.test/a"), .notAPicture)
        AnswerStubProtocol.reply = { [png] _ in .body(png, type: "image/svg+xml") }
        await fail(loader(), web("https://img.test/b"), .notAPicture)
        AnswerStubProtocol.reply = { [png] _ in .body(png, type: nil) }
        await fail(loader(), web("https://img.test/c"), .notAPicture)
        AnswerStubProtocol.reply = { _ in .body(Data("not an image".utf8), type: "image/png") }
        await fail(loader(), web("https://img.test/d"), .notAPicture)
    }

    @Test func httpErrorStatusFails() async {
        defer { try? FileManager.default.removeItem(at: home) }
        AnswerStubProtocol.reply = { _ in .body(Data(), type: "image/png", status: 404) }
        await fail(loader(), web("https://img.test/a"), .failed)
    }

    @Test func overTwentyMegabytesStopsReading() async {
        defer { try? FileManager.default.removeItem(at: home) }
        AnswerStubProtocol.reply = { _ in .endless(type: "image/png") }
        await fail(loader(), web("https://img.test/huge.png"), .tooLarge)
        for _ in 0..<100 where !AnswerStubProtocol.stopped { try? await Task.sleep(for: .milliseconds(20)) }
        #expect(AnswerStubProtocol.stopped)
        #expect(AnswerStubProtocol.sent < 60 << 20, "stopped well before the stub's 200 MB, sent \(AnswerStubProtocol.sent)")
    }

    @Test func slowServerTimesOut() async {
        defer { try? FileManager.default.removeItem(at: home) }
        AnswerStubProtocol.reply = { _ in .hang }
        await fail(loader(timeout: 0.3), web("https://img.test/slow.png"), .timedOut)
    }

    // MARK: safety

    @Test func localAddressesAreRefusedWithoutConnecting() async {
        defer { try? FileManager.default.removeItem(at: home) }
        for host in ["localhost", "127.0.0.1", "printer.local", "10.1.2.3", "172.16.0.9", "192.168.1.5", "169.254.1.1",
                     "0.0.0.0", "[::1]", "[fc00::1]", "[fd12::1]", "[fe80::1]", "[::]"] {
            await fail(loader(), web("http://\(host)/a.png"), .localNetwork)
        }
        #expect(AnswerStubProtocol.seen.isEmpty)
    }

    @Test func redirectToALocalAddressIsRefused() async {
        defer { try? FileManager.default.removeItem(at: home) }
        AnswerStubProtocol.reply = { [png] request in
            request.url?.host == "img.test" ? .redirect("http://192.168.1.1/a.png") : .body(png, type: "image/png")
        }
        await fail(loader(), web("https://img.test/a.png"), .localNetwork)
        #expect(AnswerStubProtocol.seen.map { $0.url?.host } == ["img.test"], "the redirect target was never requested")
    }

    @Test func redirectToAPublicAddressIsFollowed() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        AnswerStubProtocol.reply = { [png] request in
            request.url?.host == "img.test" ? .redirect("https://cdn.test/a.png") : .body(png, type: "image/png")
        }
        let result = try await loader().load(web("https://img.test/a.png"), chatID: chat, scopes: scopes())
        #expect(try Data(contentsOf: result.file) == png)
        #expect(AnswerStubProtocol.seen.count == 2)
    }

    // MARK: local and inline

    func write(_ name: String, _ data: Data, in folder: URL) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    @Test func localFileInsideReadableFoldersShows() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = home.appendingPathComponent("pics")
        let file = try write("a.png", png, in: folder)
        let real = file.resolvingSymlinksInPath()
        let s = scopes([folder.resolvingSymlinksInPath().path])
        let viaPath = try await loader().load(.local(file), chatID: chat, scopes: s)
        #expect(viaPath.file.resolvingSymlinksInPath() == real)
        #expect(AnswerStubProtocol.seen.isEmpty)
    }

    @Test func localFileOutsideOrDeniedIsRefused() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = home.appendingPathComponent("pics")
        let outside = try write("a.png", png, in: home.appendingPathComponent("elsewhere"))
        let denied = try write("k.png", png, in: home.appendingPathComponent(".ssh"))
        let s = scopes([folder.resolvingSymlinksInPath().path])
        await fail(loader(), .local(outside), .outsideFolders, scopes: s)
        // Readable folder covering home, but the deny list still wins.
        let wide = scopes([home.resolvingSymlinksInPath().path])
        await fail(loader(), .local(denied), .outsideFolders, scopes: wide)
        await fail(loader(), .local(home.appendingPathComponent("data/Attachments/x.png")), .outsideFolders, scopes: wide)
    }

    @Test func localFileLimitsApply() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = home.appendingPathComponent("pics")
        let s = scopes([folder.resolvingSymlinksInPath().path])
        let text = try write("t.txt", Data("hello".utf8), in: folder)
        await fail(loader(), .local(text), .notAPicture, scopes: s)
        let fake = try write("f.png", Data("not an image".utf8), in: folder)
        await fail(loader(), .local(fake), .notAPicture, scopes: s)
        let big = try write("big.png", Data(count: AnswerImageLoader.maxBytes + 1), in: folder)
        await fail(loader(), .local(big), .tooLarge, scopes: s)
        await fail(loader(), .local(folder.appendingPathComponent("missing.png")), .failed, scopes: s)
    }

    @Test func inlinePicturesDecodeWithNoNetwork() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let good = try await loader().load(.inline(mime: "image/png", data: png), chatID: chat, scopes: scopes())
        #expect(try Data(contentsOf: good.file) == png)
        await fail(loader(), .inline(mime: "image/png", data: Data("nope".utf8)), .notAPicture)
        await fail(loader(), .inline(mime: "image/svg+xml", data: png), .notAPicture)
        await fail(loader(), .inline(mime: "image/png", data: Data(count: AnswerImageLoader.maxBytes + 1)), .tooLarge)
        #expect(AnswerStubProtocol.seen.isEmpty)
    }

    @Test func unsupportedAddressFails() async {
        await fail(loader(), .unsupported, .unsupported)
    }

    @Test func everyErrorHasOnePlainSentence() {
        let all: [AnswerImageError] = [.localNetwork, .notAPicture, .tooLarge, .timedOut, .failed, .outsideFolders, .unsupported]
        #expect(all.map(\.message).allSatisfy { $0.hasSuffix(".") && !$0.isEmpty })
        #expect(AnswerImageError.localNetwork.message == "This address is on your local network.")
        #expect(AnswerImageError.notAPicture.message == "That isn\u{2019}t a picture.")
        #expect(AnswerImageError.tooLarge.message == "The picture is larger than 20 MB.")
        #expect(AnswerImageError.timedOut.message == "The picture didn\u{2019}t load in time.")
        #expect(AnswerImageError.outsideFolders.message == "This picture is outside the folders Bismuth may read.")
    }
}

@Suite struct AnswerImageStoreTests {
    @Test func savedPicturesAreKeyedByURLAndRemovedWithTheChat() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-answerstore-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AttachmentStore(root: root)
        let chat = UUID()
        let file = try store.saveAnswerImage(Data([1]), key: "https://a.test/x.png", ext: "jpg", chatID: chat)
        #expect(file.lastPathComponent.hasPrefix("answer-") && file.pathExtension == "jpg")
        #expect(store.answerImage(key: "https://a.test/x.png", chatID: chat)?.mime == "image/jpeg")
        #expect(store.answerImage(key: "https://a.test/y.png", chatID: chat) == nil)
        #expect(store.imageCount(chatID: chat) == 0, "answer pictures are not composer images")
        try store.deleteAll(chatID: chat)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
}
