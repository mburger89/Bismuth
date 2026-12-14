import BismuthCore
import Foundation
import Testing

/// Runs the built `bismuth-engine-mlx` as a subprocess; no MLX op runs in the test process.
struct MLXHelperProcessTests {
    static func helperURL(filePath: String = #filePath) -> URL {
        let root = URL(fileURLWithPath: filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return root.appendingPathComponent(".build/debug/bismuth-engine-mlx")
    }

    static func requireHelper() throws -> URL {
        let url = helperURL()
        try #require(FileManager.default.isExecutableFile(atPath: url.path), "run `swift build --product bismuth-engine-mlx`")
        return url
    }

    @Test func selfTestPassesFromTheBuildFolder() throws {
        let process = Process()
        process.executableURL = try Self.requireHelper()
        process.arguments = ["--self-test"]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(String(decoding: data, as: UTF8.self).contains("self-test ok"))
    }

    @Test func helloOverStdio() async throws {
        let client = EngineClient(executable: try Self.requireHelper())
        let hello = try await client.start()
        #expect(hello.protocolVersion == 1)
        #expect(hello.llamaBuild.hasPrefix("mlx-swift-lm"))
        await client.stop()
    }

    @Test func loadingANonMLXFolderFails() async throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()
            .appendingPathComponent("mlx-helper-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("x".utf8).write(to: dir.appendingPathComponent("a.gguf"))
        let client = EngineClient(executable: try Self.requireHelper())
        _ = try await client.start()
        do {
            _ = try await client.load(LoadParams(path: dir.path, contextLength: 4096, kvCache: .f16, gpuLayers: -1))
            Issue.record("load should have failed")
        } catch EngineError.rpc(let error) {
            #expect(error.message.contains("Not an MLX model folder"))
        }
        #expect(await client.state == .ready)
        await client.stop()
    }

    @Test func generateWithoutModelIsRefused() async throws {
        let client = EngineClient(executable: try Self.requireHelper())
        _ = try await client.start()
        let params = GenerateParams(requestID: "r1", messages: [WireMessage(role: "user", content: "hi")],
                                    sampling: Sampling(temperature: 0.7, topP: 0.9, topK: 40, minP: 0.05, seed: 1, maxTokens: 8),
                                    thinking: false)
        do {
            for try await _ in await client.generate(params) {}
            Issue.record("generate should have failed")
        } catch EngineError.rpc(let error) {
            #expect(error.code == -32001)
        }
        await client.stop()
    }
}
