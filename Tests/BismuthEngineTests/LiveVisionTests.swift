import BismuthCore
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import BismuthEngine

/// A real vision model (Qwen3.6, or `BISMUTH_TEST_VISION_MODEL`) with its projector reads a generated screenshot. Gated by `BISMUTH_LIVE=1` and skipped unless an
/// `mmproj*.gguf` sits next to the Qwen3.6 GGUF (or `BISMUTH_TEST_PROJECTOR` names one).
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1")) struct LiveVisionTests {
    static var qwenModel: URL {
        if let path = ProcessInfo.processInfo.environment["BISMUTH_TEST_VISION_MODEL"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".lmstudio/models/unsloth/Qwen3.6-35B-A3B-GGUF/Qwen3.6-35B-A3B-UD-Q4_K_M.gguf")
    }

    static var projector: URL? {
        if let path = ProcessInfo.processInfo.environment["BISMUTH_TEST_PROJECTOR"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        return projector(beside: qwenModel)
    }

    /// The first `mmproj*.gguf` in the model's folder.
    static func projector(beside model: URL) -> URL? {
        let folder = model.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.sorted().first { $0.hasPrefix("mmproj") && $0.hasSuffix(".gguf") }
            .map { folder.appendingPathComponent($0) }
    }

    /// Black text on white, `ERROR 0xBEEF: disk full`, written as a PNG into `directory`.
    static func writeFixture(in directory: URL) throws -> URL {
        let width = 960, height = 240
        let space = CGColorSpaceCreateDeviceRGB()
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateWithName("Menlo-Bold" as CFString, 64, nil)
        let attributes: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorFromContextAttributeName: true]
        let line = CTLineCreateWithAttributedString(
            CFAttributedStringCreate(nil, "ERROR 0xBEEF: disk full" as CFString, attributes as CFDictionary))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.textPosition = CGPoint(x: 30, y: 90)
        CTLineDraw(line, context)
        let image = try #require(context.makeImage())
        let url = directory.appendingPathComponent("fixture.png")
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return url
    }

    @Test(.enabled(if: LiveVisionTests.projector != nil)) func liveVisionReadsErrorCode() async throws {
        let projector = try #require(Self.projector)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-vision-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = try Self.writeFixture(in: directory)

        let client = EngineClient(executable: LiveEngineTests.engineURL())
        do {
            _ = try await client.start()
            let loaded = try await client.load(LoadParams(path: Self.qwenModel.path, contextLength: 8192, kvCache: .f16,
                                                          gpuLayers: -1, projectorPath: projector.path))
            #expect(loaded.canSeeImages)
            let message = WireMessage(role: "user", content: "What error code is shown?", imagePaths: [image.path])
            let sampling = Sampling(temperature: 0, topP: 1, topK: 0, minP: 0, seed: 1, maxTokens: 128)
            let params = GenerateParams(requestID: "vision", messages: [message], sampling: sampling, thinking: false)
            let (pieces, _) = try await LiveEngineTests.collect(await client.generate(params))
            let reply = pieces.joined()
            #expect(reply.contains("0xBEEF"), "reply: \(reply)")
        } catch {
            await client.stop()
            throw error
        }
        await client.stop()
    }

    /// The projector loads on the first image: the footprint and load time after `model.load` match a no-projector load, the
    /// first image request pays the projector load, the second does not. Prints the numbers.
    @Test(.enabled(if: LiveVisionTests.projector != nil)) func liveProjectorLoadsLazily() async throws {
        let projector = try #require(Self.projector)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-vision-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = try Self.writeFixture(in: directory)
        let sampling = Sampling(temperature: 0, topP: 1, topK: 0, minP: 0, seed: 1, maxTokens: 8)
        func ask(_ client: EngineClient, _ id: String) async throws -> Double {
            let message = WireMessage(role: "user", content: "What error code is shown?", imagePaths: [image.path])
            let params = GenerateParams(requestID: id, messages: [message], sampling: sampling, thinking: false)
            let (_, result) = try await LiveEngineTests.collect(await client.generate(params))
            return try #require(result).timeToFirstTokenMs
        }
        var report: [String] = []
        for label in ["without", "with"] {
            let client = EngineClient(executable: LiveEngineTests.engineURL())
            do {
                _ = try await client.start()
                let loaded = try await client.load(LoadParams(path: Self.qwenModel.path, contextLength: 8192, kvCache: .f16,
                                                              gpuLayers: -1, projectorPath: label == "with" ? projector.path : nil))
                #expect(loaded.canSeeImages == (label == "with"))
                let resident = try await client.status().residentBytes
                report.append("\(label) projector: load \(Int(loaded.loadMilliseconds)) ms, resident after load \(resident >> 20) MB")
                if label == "with" {
                    let first = try await ask(client, "first")
                    let afterFirst = try await client.status().residentBytes
                    let second = try await ask(client, "second")
                    report.append("first image TTFT \(Int(first)) ms, second \(Int(second)) ms, resident after first image \(afterFirst >> 20) MB")
                }
            } catch {
                await client.stop()
                throw error
            }
            await client.stop()
        }
        print("LAZY-PROJECTOR " + report.joined(separator: " | "))
    }

    /// A file that is not a projector is refused at load by the header check: text-only, no error.
    @Test func liveNonProjectorFileIsTextOnly() async throws {
        let client = EngineClient(executable: LiveEngineTests.engineURL())
        do {
            _ = try await client.start()
            let loaded = try await client.load(LoadParams(path: Self.qwenModel.path, contextLength: 4096, kvCache: .f16,
                                                          gpuLayers: -1, projectorPath: Self.qwenModel.path))
            #expect(!loaded.canSeeImages)
        } catch {
            await client.stop()
            throw error
        }
        await client.stop()
    }

    /// A follow-up in an image chat reuses the cached prefix, the image included: the second turn encodes nothing. Runs
    /// the generator in process with a hand-written ChatML prompt, so the image encode time can be read off it.
    @Test(.enabled(if: LiveVisionTests.projector != nil)) func liveFollowUpReusesImage() throws {
        let projector = try #require(Self.projector)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-vision-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = try Self.writeFixture(in: directory)

        let model = try LlamaModel(path: Self.qwenModel.path, gpuLayers: -1)
        let vision = try #require(VisionSupport(projectorPath: projector.path, model: model))
        let generation = try LlamaGeneration(model: model, contextLength: 8192, kvCache: .f16)
        let sampling = Sampling(temperature: 0, topP: 1, topK: 0, minP: 0, seed: 1, maxTokens: 48)
        let firstPrompt = "<|im_start|>user\n\(vision.marker)\nWhat error code is shown?<|im_end|>\n<|im_start|>assistant\n"
        let firstPositions = try vision.tokenize(prompt: firstPrompt, inputs: [.picture(image.path)]).positionCount

        var firstReply = ""
        let one = try generation.run(prompt: firstPrompt, sampling: sampling, vision: vision, inputs: [.picture(image.path)],
                                     isCancelled: { false }, emit: { firstReply += $0 })
        let firstEncode = generation.imageEvalSeconds
        let secondPrompt = firstPrompt + firstReply + "<|im_end|>\n<|im_start|>user\nAnd what does the rest say?<|im_end|>\n<|im_start|>assistant\n"
        var reply = ""
        let two = try generation.run(prompt: secondPrompt, sampling: sampling, vision: vision, inputs: [.picture(image.path)],
                                     isCancelled: { false }, emit: { reply += $0 })
        let secondEncode = generation.imageEvalSeconds
        print("LIVE_TIMING visionFollowUp firstPositions=\(firstPositions) cached=\(two.cachedPromptTokens ?? -1) "
            + "encode first=\(Int(firstEncode * 1000))ms second=\(Int(secondEncode * 1000))ms "
            + "ttft first=\(Int(one.timeToFirstTokenMs))ms second=\(Int(two.timeToFirstTokenMs))ms reply=\(reply)")
        #expect((two.cachedPromptTokens ?? 0) >= firstPositions)
        #expect(firstEncode > 0)
        #expect(secondEncode < firstEncode * 0.1)
        #expect(reply.contains("disk full"))
    }

    /// The same follow-up through the engine process: it reuses a prefix and still answers from the image.
    @Test(.enabled(if: LiveVisionTests.projector != nil)) func liveFollowUpThroughEngine() async throws {
        let projector = try #require(Self.projector)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-vision-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = try Self.writeFixture(in: directory)

        let client = EngineClient(executable: LiveEngineTests.engineURL())
        do {
            _ = try await client.start()
            _ = try await client.load(LoadParams(path: Self.qwenModel.path, contextLength: 8192, kvCache: .f16,
                                                 gpuLayers: -1, projectorPath: projector.path))
            let sampling = Sampling(temperature: 0, topP: 1, topK: 0, minP: 0, seed: 1, maxTokens: 64)
            let first = WireMessage(role: "user", content: "What error code is shown?", imagePaths: [image.path])
            let (firstPieces, firstResult) = try await LiveEngineTests.collect(await client.generate(
                GenerateParams(requestID: "v1", messages: [first], sampling: sampling, thinking: false)))
            let one = try #require(firstResult)
            let conversation = [first, WireMessage(role: "assistant", content: firstPieces.joined()),
                                WireMessage(role: "user", content: "And what does the rest say?")]
            let (secondPieces, secondResult) = try await LiveEngineTests.collect(await client.generate(
                GenerateParams(requestID: "v2", messages: conversation, sampling: sampling, thinking: false)))
            let two = try #require(secondResult)
            let reply = secondPieces.joined()
            print("LIVE_TIMING visionFollowUp first: prompt=\(one.promptTokens) cached=\(one.cachedPromptTokens ?? -1) "
                + "ttft=\(Int(one.timeToFirstTokenMs))ms; second: prompt=\(two.promptTokens) "
                + "cached=\(two.cachedPromptTokens ?? -1) ttft=\(Int(two.timeToFirstTokenMs))ms reply=\(reply)")
            // The first prompt's positions are fewer than its tokens on an M-RoPE model, so its token count is an upper bound.
            #expect((two.cachedPromptTokens ?? 0) > 0)
            #expect(reply.contains("disk full"))
        } catch {
            await client.stop()
            throw error
        }
        await client.stop()
    }

    /// A file that is not a projector leaves the model text-only: no VisionSupport, one stderr line.
    @Test(.enabled(if: LiveVisionTests.projector != nil)) func liveBadProjectorStaysTextOnly() throws {
        let model = try LlamaModel(path: Self.qwenModel.path, gpuLayers: 0)
        #expect(VisionSupport(projectorPath: Self.qwenModel.path, model: model) == nil)
    }
}
