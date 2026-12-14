import CryptoKit
import Foundation
import Testing
@testable import BismuthCore

/// Serves canned responses keyed by URL host, so tests never touch the network and don't share state.
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    enum Behavior: Sendable {
        case body(Data, status: Int, chunk: Int)
        /// Sends `Data` then never finishes (until cancelled).
        case hang(Data)
        /// Sends `Data` then fails the connection.
        case fail(Data)
        /// Sends `Data` in `chunk`-byte pieces with `delayMs` between them, then finishes.
        case slow(Data, chunk: Int, delayMs: Int)
    }
    nonisolated(unsafe) private static var behaviors: [String: Behavior] = [:]
    private static let lock = NSLock()

    static func register(host: String, _ behavior: Behavior) {
        lock.lock(); behaviors[host] = behavior; lock.unlock()
    }
    static func unregister(host: String) {
        lock.lock(); behaviors[host] = nil; lock.unlock()
    }
    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return config
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else { return }
        Self.lock.lock(); let behavior = Self.behaviors[host]; Self.lock.unlock()
        func respond(_ status: Int) {
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!,
                                cacheStoragePolicy: .notAllowed)
        }
        switch behavior {
        case .body(let data, let status, let chunk)?:
            respond(status)
            var offset = 0
            while offset < data.count {
                let end = min(offset + chunk, data.count)
                client?.urlProtocol(self, didLoad: data.subdata(in: offset..<end))
                offset = end
            }
            client?.urlProtocolDidFinishLoading(self)
        case .hang(let data)?:
            respond(200)
            client?.urlProtocol(self, didLoad: data)
        case .fail(let data)?:
            respond(200)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        case .slow(let data, let chunk, let delayMs)?:
            respond(200)
            var offset = 0
            while offset < data.count, !stopped {
                let end = min(offset + chunk, data.count)
                client?.urlProtocol(self, didLoad: data.subdata(in: offset..<end))
                offset = end
                Thread.sleep(forTimeInterval: Double(delayMs) / 1000)
            }
            if !stopped { client?.urlProtocolDidFinishLoading(self) }
        case nil:
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
        }
    }
    private let stopLock = NSLock()
    private var stoppedFlag = false
    private var stopped: Bool { stopLock.lock(); defer { stopLock.unlock() }; return stoppedFlag }
    override func stopLoading() { stopLock.lock(); stoppedFlag = true; stopLock.unlock() }
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []
    func add(_ v: Double) { lock.lock(); values.append(v); lock.unlock() }
    var all: [Double] { lock.lock(); defer { lock.unlock() }; return values }
}

@Suite(.serialized) struct ProjectorTests {
    private let fm = FileManager.default

    private func makeTemp() throws -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent("projector-\(UUID().uuidString)")
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func writeGGUF(_ url: URL, name: String = "Test Model") throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var kv = GGUFFixture.qwenKV()
        kv[1] = ("general.name", .string(name))
        try GGUFFixture.write(to: url, kv: kv)
    }

    private func write(_ url: URL, bytes: Int) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: bytes).write(to: url)
    }

    private func scan(lm: URL? = nil, ollama: URL? = nil, in temp: URL, index: ProjectorIndex? = nil) -> [ModelEntry] {
        ModelCatalog(roots: ModelRoots(lmStudio: lm, hermes: nil, ollama: ollama, extraFolders: []),
                     cacheFile: temp.appendingPathComponent("cache/catalog.json"), projectorIndex: index).scan()
    }

    private func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Discovery

    @Test func siblingMmprojFound() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm")
        try writeGGUF(lm.appendingPathComponent("pub/repo/model.gguf"))
        try write(lm.appendingPathComponent("pub/repo/mmproj-model-Q8_0.gguf"), bytes: 10)
        try writeGGUF(lm.appendingPathComponent("pub/other/plain.gguf"))
        let entries = scan(lm: lm, in: temp)
        #expect(entries.count == 2)
        let seeing = try #require(entries.first { $0.fileURL.lastPathComponent == "model.gguf" })
        #expect(seeing.projectorURL?.lastPathComponent == "mmproj-model-Q8_0.gguf")
        #expect(seeing.knownVisionModel == nil)
        let blind = try #require(entries.first { $0.fileURL.lastPathComponent == "plain.gguf" })
        #expect(blind.projectorURL == nil)
    }

    @Test func prefersF16ThenBF16ThenLargest() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm")
        let folder = lm.appendingPathComponent("p/r")
        try writeGGUF(folder.appendingPathComponent("model.gguf"))
        try write(folder.appendingPathComponent("mmproj-F32.gguf"), bytes: 300)
        try write(folder.appendingPathComponent("mmproj-BF16.gguf"), bytes: 100)
        try write(folder.appendingPathComponent("mmproj-F16.gguf"), bytes: 50)
        #expect(scan(lm: lm, in: temp).first?.projectorURL?.lastPathComponent == "mmproj-F16.gguf")
        try fm.removeItem(at: folder.appendingPathComponent("mmproj-F16.gguf"))
        #expect(scan(lm: lm, in: temp).first?.projectorURL?.lastPathComponent == "mmproj-BF16.gguf")
        try fm.removeItem(at: folder.appendingPathComponent("mmproj-BF16.gguf"))
        try write(folder.appendingPathComponent("mmproj-Q8_0.gguf"), bytes: 10)
        #expect(scan(lm: lm, in: temp).first?.projectorURL?.lastPathComponent == "mmproj-F32.gguf")
    }

    @Test func mmprojStillNotListedAsModel() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm")
        try writeGGUF(lm.appendingPathComponent("p/r/model.gguf"))
        try writeGGUF(lm.appendingPathComponent("p/r/mmproj-model-F16.gguf"))
        let entries = scan(lm: lm, in: temp)
        #expect(entries.map(\.fileURL.lastPathComponent) == ["model.gguf"])
    }

    @Test func ollamaProjectorLayerFound() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let ollama = temp.appendingPathComponent("ollama")
        let modelDigest = "sha256:" + String(repeating: "a", count: 64)
        let projDigest = "sha256:" + String(repeating: "b", count: 64)
        try writeGGUF(ollama.appendingPathComponent("blobs/" + modelDigest.replacingOccurrences(of: ":", with: "-")))
        try write(ollama.appendingPathComponent("blobs/" + projDigest.replacingOccurrences(of: ":", with: "-")), bytes: 10)
        let manifest = """
        {"schemaVersion":2,"mediaType":"application/vnd.docker.distribution.manifest.v2+json",
         "config":{"mediaType":"application/vnd.docker.container.image.v1+json","digest":"sha256:\(String(repeating: "c", count: 64))","size":1},
         "layers":[
          {"mediaType":"application/vnd.ollama.image.model","digest":"\(modelDigest)","size":1},
          {"mediaType":"application/vnd.ollama.image.template","digest":"sha256:\(String(repeating: "d", count: 64))","size":1},
          {"mediaType":"application/vnd.ollama.image.projector","digest":"\(projDigest)","size":10}]}
        """
        let path = ollama.appendingPathComponent("manifests/registry.ollama.ai/library/vis/latest")
        try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(manifest.utf8).write(to: path)
        let entry = try #require(scan(ollama: ollama, in: temp).first)
        #expect(entry.projectorURL?.lastPathComponent == "sha256-" + String(repeating: "b", count: 64))
    }

    @Test func indexMapsModelToProjector() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm")
        try writeGGUF(lm.appendingPathComponent("p/r/model.gguf"))
        let projector = temp.appendingPathComponent("Projectors/x.gguf")
        try write(projector, bytes: 10)
        let index = ProjectorIndex(file: temp.appendingPathComponent("Projectors/index.json"))
        let before = try #require(scan(lm: lm, in: temp, index: index).first)
        #expect(before.projectorURL == nil)
        try index.record(projector, for: before)
        #expect(index.projector(for: before) == projector)
        #expect(scan(lm: lm, in: temp, index: index).first?.projectorURL == projector)
        // A fresh index object reads the same file.
        #expect(ProjectorIndex(file: temp.appendingPathComponent("Projectors/index.json")).projector(for: before) == projector)
    }

    @Test func replacedModelLosesProjector() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let model = temp.appendingPathComponent("lm/p/r/model.gguf")
        try writeGGUF(model)
        let projector = temp.appendingPathComponent("Projectors/x.gguf")
        try write(projector, bytes: 10)
        let index = ProjectorIndex(file: temp.appendingPathComponent("Projectors/index.json"))
        let entry = ModelEntry(id: "m", displayName: "m", source: .folder, fileURL: model)
        try index.record(projector, for: entry)
        #expect(index.projector(for: entry) == projector)
        // Same path, different size.
        try Data(count: 5000).write(to: model, options: [])
        let grown = try Data(contentsOf: model)
        try (grown + Data(count: 1)).write(to: model)
        #expect(index.projector(for: entry) == nil)
        // Same size, different modification date.
        try Data(count: grown.count + 1).write(to: model)
        let recorded = ModelEntry(id: "m", displayName: "m", source: .folder, fileURL: model)
        try index.record(projector, for: recorded)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: model.path)
        #expect(index.projector(for: recorded) == nil)
    }

    @Test func replacedSymlinkTargetLosesProjector() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let target = temp.appendingPathComponent("drive/model.gguf")
        try writeGGUF(target)
        let link = temp.appendingPathComponent("lm/model.gguf")
        try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
        let projector = temp.appendingPathComponent("Projectors/x.gguf")
        try write(projector, bytes: 10)
        let index = ProjectorIndex(file: temp.appendingPathComponent("Projectors/index.json"))
        let entry = ModelEntry(id: "m", displayName: "m", source: .lmStudio, fileURL: link)
        try index.record(projector, for: entry)
        #expect(index.projector(for: entry) == projector)
        // Different size at the target; the link itself is untouched.
        try (try Data(contentsOf: target) + Data(count: 7)).write(to: target)
        #expect(index.projector(for: entry) == nil)
        // Same size again, different modification date.
        try index.record(projector, for: entry)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -7200)], ofItemAtPath: target.path)
        #expect(index.projector(for: entry) == nil)
    }

    @Test func knownProjectorMatchesTheUsersQwen36Model() throws {
        // general.name and general.architecture read from Qwen3.6-35B-A3B-UD-Q4_K_M.gguf (unsloth).
        let info = GGUFInfo(architecture: "qwen35moe", name: "Qwen3.6-35B-A3B", blockCount: 1, contextLength: 1,
                            embeddingLength: 1, headCount: 1, headCountKV: [1], fileSize: 1)
        let known = try #require(KnownProjector.matching(info))
        #expect(known.url.host == "huggingface.co")
        #expect(known.sha256.count == 64)
        var other = info
        other.name = "Llama 3"
        other.architecture = "llama"
        #expect(KnownProjector.matching(other) == nil)
    }

    @Test func modelWithoutProjectorGetsKnownVisionModel() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm")
        try writeGGUF(lm.appendingPathComponent("p/r/model.gguf"), name: "Qwen3.6-35B-A3B")
        let entry = try #require(scan(lm: lm, in: temp).first)
        #expect(entry.projectorURL == nil)
        #expect(entry.knownVisionModel == KnownProjector.all.first)
    }

    // MARK: Download

    private func downloadFixture(body: Data, wrongHash: Bool = false, bytes: Int? = nil)
        -> (known: KnownProjector, host: String) {
        let host = "h\(UUID().uuidString.prefix(8).lowercased()).test"
        let known = KnownProjector(match: "x", url: URL(string: "https://\(host)/p.gguf")!,
                                   sha256: wrongHash ? String(repeating: "0", count: 64) : sha(body),
                                   bytes: bytes ?? body.count)
        return (known, host)
    }

    private func files(_ dir: URL) -> [String] {
        ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    }

    private func entry(in temp: URL) throws -> ModelEntry {
        let model = temp.appendingPathComponent("model.gguf")
        try writeGGUF(model)
        return ModelEntry(id: "m", displayName: "m", source: .folder, fileURL: model)
    }

    @Test func downloadVerifiesChecksum() async throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let body = Data((0..<10_000).map { UInt8($0 % 251) })
        let (known, host) = downloadFixture(body: body)
        StubURLProtocol.register(host: host, .body(body, status: 200, chunk: 1000))
        defer { StubURLProtocol.unregister(host: host) }
        let dir = temp.appendingPathComponent("Projectors")
        let model = try entry(in: temp)
        let log = ProgressLog()
        let url = try await ProjectorDownload(configuration: StubURLProtocol.configuration(), directory: dir)
            .start(known, for: model) { log.add($0) }
        #expect(url == dir.appendingPathComponent("\(known.sha256).gguf"))
        #expect(try Data(contentsOf: url) == body)
        #expect(files(dir).contains("\(known.sha256).gguf"))
        #expect(!files(dir).contains { $0.hasSuffix(".part") })
        #expect(log.all.last == 1)
        #expect(log.all == log.all.sorted())
        #expect(ProjectorIndex(file: dir.appendingPathComponent("index.json")).projector(for: model) == url)
    }

    @Test func badChecksumLeavesNoFile() async throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let body = Data(repeating: 7, count: 4000)
        let (known, host) = downloadFixture(body: body, wrongHash: true)
        StubURLProtocol.register(host: host, .body(body, status: 200, chunk: 1000))
        defer { StubURLProtocol.unregister(host: host) }
        let dir = temp.appendingPathComponent("Projectors")
        await #expect(throws: ProjectorDownloadError.checksumMismatch) {
            _ = try await ProjectorDownload(configuration: StubURLProtocol.configuration(), directory: dir)
                .start(known, for: self.entry(in: temp)) { _ in }
        }
        #expect(files(dir).isEmpty)
    }

    @Test func failureMidwayLeavesNoFile() async throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let body = Data(repeating: 7, count: 4000)
        let dir = temp.appendingPathComponent("Projectors")
        let model = try entry(in: temp)

        // Connection drops after part of the body.
        var (known, host) = downloadFixture(body: body)
        StubURLProtocol.register(host: host, .fail(body.prefix(1500)))
        await #expect(throws: (any Error).self) {
            _ = try await ProjectorDownload(configuration: StubURLProtocol.configuration(), directory: dir)
                .start(known, for: model) { _ in }
        }
        StubURLProtocol.unregister(host: host)
        #expect(files(dir).isEmpty)

        // Short body that ends cleanly.
        (known, host) = downloadFixture(body: body)
        StubURLProtocol.register(host: host, .body(body.prefix(1500), status: 200, chunk: 500))
        await #expect(throws: ProjectorDownloadError.sizeMismatch(expected: 4000, received: 1500)) {
            _ = try await ProjectorDownload(configuration: StubURLProtocol.configuration(), directory: dir)
                .start(known, for: model) { _ in }
        }
        StubURLProtocol.unregister(host: host)
        #expect(files(dir).isEmpty)

        // HTTP error.
        (known, host) = downloadFixture(body: body)
        StubURLProtocol.register(host: host, .body(Data("nope".utf8), status: 404, chunk: 100))
        await #expect(throws: ProjectorDownloadError.httpStatus(404)) {
            _ = try await ProjectorDownload(configuration: StubURLProtocol.configuration(), directory: dir)
                .start(known, for: model) { _ in }
        }
        StubURLProtocol.unregister(host: host)
        #expect(files(dir).isEmpty)
    }

    @Test func cancelStopsDownload() async throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let body = Data(repeating: 7, count: 4000)
        let (known, host) = downloadFixture(body: body)
        StubURLProtocol.register(host: host, .hang(body.prefix(1000)))
        defer { StubURLProtocol.unregister(host: host) }
        let dir = temp.appendingPathComponent("Projectors")
        let model = try entry(in: temp)
        let (gotChunk, signal) = AsyncStream<Void>.makeStream()
        let task = Task {
            try await ProjectorDownload(configuration: StubURLProtocol.configuration(), directory: dir)
                .start(known, for: model) { _ in signal.yield() }
        }
        var iterator = gotChunk.makeAsyncIterator()
        _ = await iterator.next()
        task.cancel()
        await #expect(throws: (any Error).self) { _ = try await task.value }
        #expect(files(dir).isEmpty)
    }

    @Test func restartAfterCancelCompletes() async throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let body = Data((0..<20_000).map { UInt8($0 % 251) })
        let (known, host) = downloadFixture(body: body)
        StubURLProtocol.register(host: host, .hang(body.prefix(1000)))
        defer { StubURLProtocol.unregister(host: host) }
        let dir = temp.appendingPathComponent("Projectors")
        let model = try entry(in: temp)
        let (gotChunk, signal) = AsyncStream<Void>.makeStream()
        let first = Task {
            try await ProjectorDownload(configuration: StubURLProtocol.configuration(), directory: dir)
                .start(known, for: model) { _ in signal.yield() }
        }
        var iterator = gotChunk.makeAsyncIterator()
        _ = await iterator.next()
        first.cancel()
        // At once, without waiting for the first task to wind down: a slow second download of the same file.
        StubURLProtocol.register(host: host, .slow(body, chunk: 1000, delayMs: 20))
        let second = Task {
            try await ProjectorDownload(configuration: StubURLProtocol.configuration(), directory: dir)
                .start(known, for: model) { _ in }
        }
        let url = try await second.value
        _ = try? await first.value
        #expect(try Data(contentsOf: url) == body)
        #expect(!files(dir).contains { $0.hasSuffix(".part") })
    }

    @Test func leftoverPartFilesAreSwept() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let dir = temp.appendingPathComponent("Projectors")
        try write(dir.appendingPathComponent("abc.1111.part"), bytes: 10)
        try write(dir.appendingPathComponent("abc.gguf.part"), bytes: 10)
        try write(dir.appendingPathComponent("abc.gguf"), bytes: 10)
        try write(dir.appendingPathComponent("index.json"), bytes: 2)
        ProjectorDownload.removeLeftovers(in: dir)
        #expect(files(dir).sorted() == ["abc.gguf", "index.json"])
    }
}
