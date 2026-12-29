import CryptoKit
import Foundation
import Testing
@testable import BismuthCore

@Suite(.serialized) struct VerifiedDownloadTests {
    private let fm = FileManager.default

    private func makeTemp() -> URL {
        fm.temporaryDirectory.appendingPathComponent("verified-\(UUID().uuidString)", isDirectory: true)
    }

    private func files(_ dir: URL) -> [String] {
        ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    }

    private func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    private func host() -> String { "v\(UUID().uuidString.prefix(8).lowercased()).test" }

    private func download(freeBytes: Int64? = nil) -> VerifiedDownload {
        VerifiedDownload(configuration: StubURLProtocol.configuration(), freeSpace: { _ in freeBytes })
    }

    @Test func movesTheCheckedFileIntoPlace() async throws {
        let dir = makeTemp()
        defer { try? fm.removeItem(at: dir) }
        let body = Data((0..<10_000).map { UInt8($0 % 251) }), name = host()
        StubURLProtocol.register(host: name, .body(body, status: 200, chunk: 1000))
        defer { StubURLProtocol.unregister(host: name) }
        let url = try #require(URL(string: "https://\(name)/d.gguf"))
        let final = dir.appendingPathComponent("d.gguf")
        try await download().fetch(url, bytes: body.count, sha256: sha(body), to: final) { _ in }
        #expect(try Data(contentsOf: final) == body)
        #expect(files(dir) == ["d.gguf"])
    }

    /// Refused before anything is asked for: the host isn't registered, so a request would fail differently.
    @Test func refusesWithoutRoomForTheFileAndOneGigabyteMore() async throws {
        let dir = makeTemp()
        defer { try? fm.removeItem(at: dir) }
        let url = try #require(URL(string: "https://\(host())/d.gguf"))
        let needed = Int64(5000 + (1 << 30))
        await #expect(throws: VerifiedDownloadError.notEnoughSpace) {
            try await download(freeBytes: needed - 1).fetch(url, bytes: 5000, sha256: "00", to: dir.appendingPathComponent("d")) { _ in }
        }
        #expect(files(dir).isEmpty)
    }

    @Test func startsWithJustEnoughRoom() async throws {
        let dir = makeTemp()
        defer { try? fm.removeItem(at: dir) }
        let body = Data(repeating: 3, count: 100), name = host()
        StubURLProtocol.register(host: name, .body(body, status: 200, chunk: 10))
        defer { StubURLProtocol.unregister(host: name) }
        let url = try #require(URL(string: "https://\(name)/d.gguf"))
        try await download(freeBytes: Int64(100 + (1 << 30))).fetch(url, bytes: 100, sha256: sha(body),
                                                                   to: dir.appendingPathComponent("d")) { _ in }
        #expect(files(dir) == ["d"])
    }

    @Test func aWrongHashLeavesNothing() async throws {
        let dir = makeTemp()
        defer { try? fm.removeItem(at: dir) }
        let body = Data(repeating: 7, count: 4000), name = host()
        StubURLProtocol.register(host: name, .body(body, status: 200, chunk: 1000))
        defer { StubURLProtocol.unregister(host: name) }
        let url = try #require(URL(string: "https://\(name)/d.gguf"))
        await #expect(throws: VerifiedDownloadError.checksumMismatch) {
            try await download().fetch(url, bytes: 4000, sha256: String(repeating: "0", count: 64),
                                       to: dir.appendingPathComponent("d")) { _ in }
        }
        #expect(files(dir).isEmpty)
    }

    @Test func cancelThenStartAgainAtOnce() async throws {
        let dir = makeTemp()
        defer { try? fm.removeItem(at: dir) }
        let body = Data((0..<20_000).map { UInt8($0 % 251) }), name = host()
        StubURLProtocol.register(host: name, .hang(body.prefix(1000)))
        defer { StubURLProtocol.unregister(host: name) }
        let url = try #require(URL(string: "https://\(name)/d.gguf"))
        let final = dir.appendingPathComponent("d"), hash = sha(body), count = body.count
        let loader = download()
        let (gotChunk, signal) = AsyncStream<Void>.makeStream()
        let first = Task { try await loader.fetch(url, bytes: count, sha256: hash, to: final) { _ in signal.yield() } }
        var iterator = gotChunk.makeAsyncIterator()
        _ = await iterator.next()
        first.cancel()
        StubURLProtocol.register(host: name, .slow(body, chunk: 1000, delayMs: 10))
        let second = Task { try await loader.fetch(url, bytes: count, sha256: hash, to: final) { _ in } }
        try await second.value
        await #expect(throws: (any Error).self) { try await first.value }
        #expect(try Data(contentsOf: final) == body)
        #expect(files(dir) == ["d"])
    }
}
