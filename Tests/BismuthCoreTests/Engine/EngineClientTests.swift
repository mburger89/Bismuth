@testable import BismuthCore
import Foundation
import Testing

/// Drives `EngineClient` against the `BismuthFakeEngine` binary. Build it first: `swift build --product BismuthFakeEngine`.
@Suite struct EngineClientTests {
    // MARK: - Helpers

    static func fakeEngineURL(filePath: String = #filePath) throws -> URL {
        if let path = ProcessInfo.processInfo.environment["BISMUTH_ENGINE_PATH"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        // Tests/BismuthCoreTests/Engine/EngineClientTests.swift -> package root.
        let root = URL(fileURLWithPath: filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent(".build/debug/BismuthFakeEngine")
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            throw FakeEngineMissing()
        }
        return url
    }

    struct FakeEngineMissing: Error, CustomStringConvertible {
        var description: String { "BismuthFakeEngine not built: run `swift build --product BismuthFakeEngine`" }
    }

    static func script(tokens: [String] = ["<think>", "hi", "</think>", "Hello", " world"], delayMs: Int = 1,
                       crashAfter: Int? = nil, stopReason: String = "endOfText") -> String {
        var object: [String: Any] = ["tokens": tokens, "delayMs": delayMs, "stopReason": stopReason]
        if let crashAfter { object["crashAfter"] = crashAfter }
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    static func makeClient(_ script: String, extra: [String: String] = [:]) throws -> EngineClient {
        var env = ["BISMUTH_FAKE_SCRIPT": script]
        env.merge(extra) { _, new in new }
        return EngineClient(executable: try fakeEngineURL(), environment: env)
    }

    /// Runs `body` and always stops the client afterwards, so the fake process never outlives the test.
    static func withClient(_ script: String = script(), _ body: (EngineClient) async throws -> Void) async throws {
        let client = try makeClient(script)
        do { try await body(client) } catch {
            await client.stop()
            throw error
        }
        await client.stop()
    }

    static func params(_ id: String = "r1") -> GenerateParams {
        GenerateParams(requestID: id, messages: [WireMessage(role: "user", content: "hello there")],
                       sampling: Sampling(temperature: 0.7, topP: 0.9, topK: 40, minP: 0.05), thinking: true)
    }

    static let loadParams = LoadParams(path: "/tmp/model.gguf", contextLength: 4096, kvCache: .f16, gpuLayers: -1)

    static func isCrashed(_ state: EngineState) -> Bool {
        if case .crashed = state { return true }
        return false
    }

    static func processIsGone(_ pid: Int32) -> Bool {
        kill(pid, 0) != 0 && errno == ESRCH
    }

    // MARK: - Tests

    @Test func helloReturnsProtocolVersion1() async throws {
        try await Self.withClient { client in
            let hello = try await client.start()
            #expect(hello.protocolVersion == 1)
            #expect(await client.state == .ready)
        }
    }

    @Test func generateStreamsPiecesInOrderThenFinishes() async throws {
        let tokens = ["<think>", "hi", "</think>", "Hello", " world"]
        try await Self.withClient(Self.script(tokens: tokens)) { client in
            _ = try await client.start()
            _ = try await client.load(Self.loadParams)
            var pieces: [String] = []
            var finished: GenerateResult?
            for try await event in await client.generate(Self.params()) {
                switch event {
                case .text(let piece): pieces.append(piece)
                case .finished(let result): finished = result
                }
            }
            #expect(pieces == tokens)
            #expect(pieces.joined() == tokens.joined())
            #expect(finished?.stopReason == .endOfText)
            #expect(finished?.generatedTokens == tokens.count)
        }
    }

    @Test func cancelStopsWithCancelled() async throws {
        let tokens = Array(repeating: "x", count: 400)
        try await Self.withClient(Self.script(tokens: tokens, delayMs: 10)) { client in
            _ = try await client.start()
            var count = 0
            var finished: GenerateResult?
            for try await event in await client.generate(Self.params("c1")) {
                switch event {
                case .text:
                    count += 1
                    if count == 1 { await client.cancel(requestID: "c1") }
                case .finished(let result): finished = result
                }
            }
            #expect(finished?.stopReason == .cancelled)
            #expect(count < tokens.count)
        }
    }

    @Test func crashMidReplyThrowsAndMarksCrashed() async throws {
        try await Self.withClient(Self.script(delayMs: 5, crashAfter: 2)) { client in
            _ = try await client.start()
            var pieces: [String] = []
            var thrown: EngineError?
            do {
                for try await event in await client.generate(Self.params()) {
                    if case .text(let piece) = event { pieces.append(piece) }
                }
            } catch let error as EngineError { thrown = error }
            guard case .crashed(let reason) = try #require(thrown) else {
                Issue.record("expected .crashed, got \(String(describing: thrown))")
                return
            }
            #expect(reason.contains("fake engine: crash after 2 tokens"))
            #expect(pieces.count <= 2)
            #expect(Self.isCrashed(await client.state))
        }
    }

    @Test func nextLoadRespawnsAfterCrash() async throws {
        try await Self.withClient(Self.script(delayMs: 1, crashAfter: 1)) { client in
            _ = try await client.start()
            let firstPID = try #require(await client.processID)
            do { for try await _ in await client.generate(Self.params()) {} } catch {}
            #expect(Self.isCrashed(await client.state))
            let result = try await client.load(Self.loadParams)
            #expect(result.contextLength == 4096)
            #expect(await client.state == .ready)
            let secondPID = try #require(await client.processID)
            #expect(secondPID != firstPID)
            let status = try await client.status()
            #expect(status.loadedModelPath == Self.loadParams.path)
        }
    }

    @Test func restartLimitAfterThreeCrashesInWindow() async throws {
        try await Self.withClient(Self.script(delayMs: 1, crashAfter: 1)) { client in
            // First spawn, then three restarts: each is crashed by a generate.
            for round in 0..<4 {
                _ = try await client.start()
                do { for try await _ in await client.generate(Self.params("r\(round)")) {} } catch {}
                #expect(Self.isCrashed(await client.state))
            }
            // Four crashes within the window: the fourth restart is refused.
            await #expect(throws: EngineError.restartLimit) { _ = try await client.start() }
            await #expect(throws: EngineError.restartLimit) { _ = try await client.load(Self.loadParams) }
            #expect(Self.isCrashed(await client.state))
        }
    }

    @Test func stopTerminatesProcess() async throws {
        let client = try Self.makeClient(Self.script())
        do {
            _ = try await client.start()
            let pid = try #require(await client.processID)
            #expect(kill(pid, 0) == 0)
            await client.stop()
            #expect(Self.processIsGone(pid))
            #expect(await client.state == .stopped)
        } catch {
            await client.stop()
            throw error
        }
    }

    @Test func setExecutableToAnotherHelperStopsTheRunningOne() async throws {
        let dir = URL(fileURLWithPath: "/private" + NSTemporaryDirectory()).appendingPathComponent("engine-swap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let link = dir.appendingPathComponent("bismuth-engine-mlx")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: try Self.fakeEngineURL())
        try await Self.withClient { client in
            _ = try await client.start()
            let pid1 = try #require(await client.processID)
            await client.setExecutable(link)
            #expect(await client.state == .stopped)
            #expect(Self.processIsGone(pid1))
            _ = try await client.start()
            let pid2 = try #require(await client.processID)
            #expect(pid2 != pid1)
            #expect(await client.currentExecutable == link)
        }
    }

    @Test func setExecutableToSameURLKeepsTheHelper() async throws {
        try await Self.withClient { client in
            _ = try await client.start()
            let pid = try #require(await client.processID)
            await client.setExecutable(client.defaultExecutable)
            #expect(await client.processID == pid)
            #expect(await client.state == .ready)
        }
    }

    @Test func helloTimeoutKillsProcessAndMarksCrashed() async throws {
        let client = EngineClient(executable: try Self.fakeEngineURL(),
                                  environment: ["BISMUTH_FAKE_SCRIPT": #"{"helloDelayMs":5000}"#],
                                  helloTimeout: .milliseconds(200))
        do {
            await #expect(throws: EngineError.self) { _ = try await client.start() }
            #expect(Self.isCrashed(await client.state))
            #expect(await client.processID == nil)
        } catch {
            await client.stop()
            throw error
        }
        await client.stop()
    }

    @Test func reusedRequestIDIsNotStillCancelled() async throws {
        try await Self.withClient(Self.script(tokens: Array(repeating: "x", count: 300), delayMs: 5)) { client in
            _ = try await client.start()
            var first = 0
            for try await event in await client.generate(Self.params("same")) {
                if case .text = event {
                    first += 1
                    if first == 1 { await client.cancel(requestID: "same") }
                }
            }
            var second = 0
            for try await event in await client.generate(Self.params("same")) {
                if case .text = event {
                    second += 1
                    if second == 2 { await client.cancel(requestID: "other") }
                }
                if second >= 3 { break }
            }
            #expect(second >= 3)
        }
    }

    @Test func stopDuringStartLeavesNoLiveProcess() async throws {
        let client = EngineClient(executable: try Self.fakeEngineURL(),
                                  environment: ["BISMUTH_FAKE_SCRIPT": #"{"helloDelayMs":3000}"#],
                                  helloTimeout: .seconds(20))
        let starting = Task { try await client.start() }
        // Wait until the spawn is under way, then stop it.
        for await state in await client.stateChanges() where state == .starting { break }
        let pid = await client.processID
        await client.stop()
        _ = try? await starting.value
        #expect(await client.state == .stopped)
        #expect(await client.processID == nil)
        if let pid { #expect(Self.processIsGone(pid)) }
        await client.stop()
    }

    @Test func stopDuringGenerateEndsStreamWithoutHang() async throws {
        let tokens = Array(repeating: "x", count: 500)
        try await Self.withClient(Self.script(tokens: tokens, delayMs: 10)) { client in
            _ = try await client.start()
            var thrown: EngineError?
            var count = 0
            do {
                for try await event in await client.generate(Self.params()) {
                    if case .text = event {
                        count += 1
                        if count == 1 { await client.stop() }
                    }
                }
            } catch let error as EngineError { thrown = error }
            #expect(thrown == .stopped)
            #expect(await client.state == .stopped)
        }
    }

    @Test func stateChangesReportsLifecycle() async throws {
        try await Self.withClient(Self.script(delayMs: 1, crashAfter: 1)) { client in
            var states = await client.stateChanges().makeAsyncIterator()
            #expect(await states.next() == .stopped)
            _ = try await client.start()
            #expect(await states.next() == .starting)
            #expect(await states.next() == .ready)
            do { for try await _ in await client.generate(Self.params()) {} } catch {}
            let next = try #require(await states.next())
            #expect(Self.isCrashed(next))
        }
    }

    @Test func loadReportsTemplateFallbackFromScript() async throws {
        let script = #"{"tokens":["a"],"delayMs":0,"templateFallback":true,"helloBuild":"b123"}"#
        try await Self.withClient(script) { client in
            let hello = try await client.start()
            #expect(hello.llamaBuild == "b123")
            #expect(try await client.load(Self.loadParams).chatTemplateFallback)
            try await client.unload()
            #expect(try await client.status().loadedModelPath == nil)
        }
    }
}

@Suite struct EngineLocatorTests {
    @Test func environmentOverrideWins() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("loc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let exe = dir.appendingPathComponent("engine")
        try Data("#!/bin/sh\n".utf8).write(to: exe)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        let url = EngineLocator.engineURL(bundle: .main, environment: ["BISMUTH_ENGINE_PATH": exe.path])
        #expect(url?.path == exe.path)
    }

    @Test func missingEverywhereIsNil() {
        let bundle = Bundle(path: NSTemporaryDirectory()) ?? .main
        let url = EngineLocator.engineURL(bundle: bundle, environment: ["BISMUTH_ENGINE_PATH": "/nonexistent/engine"])
        #expect(url == nil || url?.lastPathComponent == "bismuth-engine")
    }
}

@Suite struct SamplingWireTests {
    @Test func decodesWithoutIgnoreEOSAsNil() throws {
        let json = #"{"temperature":0.7,"topP":0.9,"topK":40,"minP":0.05}"#
        let decoded = try JSONDecoder().decode(Sampling.self, from: Data(json.utf8))
        #expect(decoded.ignoreEOS == nil)
        let round = try JSONDecoder().decode(Sampling.self, from: JSONEncoder().encode(
            Sampling(temperature: 0, topP: 1, topK: 1, minP: 0, ignoreEOS: true)))
        #expect(round.ignoreEOS == true)
    }

    @Test func samplingWithoutPresenceDecodes() throws {
        let json = #"{"temperature":0.7,"topP":0.9,"topK":40,"minP":0.05}"#
        #expect(try JSONDecoder().decode(Sampling.self, from: Data(json.utf8)).presencePenalty == nil)
        let round = try JSONDecoder().decode(Sampling.self, from: JSONEncoder().encode(
            Sampling(temperature: 0.7, topP: 0.9, topK: 40, minP: 0.05, presencePenalty: 1.5)))
        #expect(round.presencePenalty == 1.5)
    }
}

@Suite struct EngineLocatorMLXTests {
    @Test func mlxEngineURLHonoursEnvironment() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()
            .appendingPathComponent("locator-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("bismuth-engine-mlx")
        try Data("#!/bin/sh\n".utf8).write(to: file)
        #expect(EngineLocator.mlxEngineURL(bundle: Bundle(for: Anchor.self), environment: ["BISMUTH_MLX_ENGINE_PATH": file.path]) == nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        #expect(EngineLocator.mlxEngineURL(bundle: Bundle(for: Anchor.self), environment: ["BISMUTH_MLX_ENGINE_PATH": file.path])?.path == file.path)
    }

    private final class Anchor {}
}
