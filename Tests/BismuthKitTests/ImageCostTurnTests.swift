@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// What the engine reports about pictures reaches the app: the projector's minimum at load, each picture's token count
/// after a generate, both gone at the next load.
@MainActor
@Suite struct ImageCostTurnTests {
    private func call(_ path: String) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: ["name": "read_file", "arguments": ["path": path]])
        return "<tool_call>\n\(String(decoding: data, as: UTF8.self))\n</tool_call>"
    }

    /// A fixture whose model sees images and whose engine reports `imageTokensEach` for each picture.
    private func fixture(minimum: Int?, each: Int?, maximum: Int? = nil) async throws -> (AppFixture, URL) {
        let folder = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-ict-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try ComposerImageTests.png(width: 40, height: 30).write(to: folder.appendingPathComponent("a.png"))
        var script: [String: Any] = ["replies": [[try call(folder.appendingPathComponent("a.png").path)], ["Done."]],
                                     "delayMs": 1, "canSeeImages": true]
        if let minimum { script["loadImageMinTokens"] = minimum }
        if let each { script["imageTokensEach"] = each }
        if let maximum { script["loadImageMaxTokens"] = maximum }
        let f = try AppFixture(script: script, tools: ToolRegistry(tools: [ReadFileTool()]))
        do {
            await f.app.refreshModels()
            await f.app.select(model: try f.model(AppFixture.small))
            var settings = await f.permissions.settings
            settings.scopes.readable.append(folder.path)
            try await f.permissions.update(settings)
            await f.app.reloadPermissions()
            try #require(f.app.current).permissionLevel = .fullAccess
            return (f, folder)
        } catch {
            await f.tearDown()
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    @Test func loadMinimumReachesTheSession() async throws {
        let (f, folder) = try await fixture(minimum: 1_024, each: nil)
        await f.send("look")
        #expect(f.app.loadedImageMinTokens == 1_024)
        #expect(f.app.currentImageCosts.minimum == 1_024)
        await f.tearDown()
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func loadMaximumReachesTheSession() async throws {
        let (f, folder) = try await fixture(minimum: 1_024, each: nil, maximum: 1_280)
        await f.send("look")
        #expect(f.app.loadedImageMaxTokens == 1_280)
        #expect(f.app.currentImageCosts.maximum == 1_280)
        await f.tearDown()
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func noMaximumMeansNoCap() async throws {
        let (f, folder) = try await fixture(minimum: 1_024, each: nil)
        await f.send("look")
        #expect(f.app.currentImageCosts.maximum == Int.max)
        await f.tearDown()
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func noMinimumIsZero() async throws {
        let (f, folder) = try await fixture(minimum: nil, each: nil)
        await f.send("look")
        #expect(f.app.loadedImageMinTokens == 0)
        await f.tearDown()
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func engineCountsAreRememberedPerPath() async throws {
        let (f, folder) = try await fixture(minimum: 1_024, each: 1_500)
        await f.send("look")
        // The picture the second step sent is counted 1,500, whatever its estimate.
        let counted = f.app.imageCosts
        #expect(counted.count == 1)
        #expect(counted.values.first == 1_500)
        let path = try #require(counted.keys.first)
        let message = WireMessage(role: "tool", content: "", toolCallID: "c", name: "read_file", imagePaths: [path])
        func total(_ costs: ImageCosts) -> Int {
            PromptEstimate.estimate(messages: [message], newMessagesFrom: nil, baseline: nil, toolsChars: 0, card: nil,
                                    compactionID: nil, blockCount: 1, contextLength: 32_768, imageCosts: costs)
        }
        let withCounts = total(f.app.currentImageCosts)
        let without = total(ImageCosts(minimum: 1_024))
        #expect(withCounts - without == 1_500 - 2_308)
        await f.tearDown()
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func countsClearedOnReload() async throws {
        let (f, folder) = try await fixture(minimum: 1_024, each: 1_500)
        await f.send("look")
        #expect(!f.app.imageCosts.isEmpty)
        await f.app.select(model: try f.model(AppFixture.medium))
        _ = await f.app.ensureLoaded(try f.model(AppFixture.medium), notify: nil)
        #expect(f.app.imageCosts.isEmpty)
        f.app.noteImageCosts(paths: ["/a"], tokens: [1, 2])   // counts that do not match the paths are ignored
        #expect(f.app.imageCosts.isEmpty)
        f.app.noteImageCosts(paths: ["/a"], tokens: nil)
        #expect(f.app.imageCosts.isEmpty)
        await f.tearDown()
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func plannerPricesPicturesAsTheLastSendDid() async throws {
        let (f, folder) = try await fixture(minimum: 1_500, each: nil)
        await f.send("look")
        let session = try #require(f.app.current)
        let cost = try #require(await session.plannerPictureCost(app: f.app))
        let picture = try #require(session.log.blocks.first { if case .tool(_, let r) = $0 { r.hasModelImage } else { false } })
        #expect(cost(picture) >= 1_500)
        #expect(cost(.user(id: "u", text: "hi", images: [])) == 0)
        await f.tearDown()
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func idleCompactRebuildsAMissingOrStaleImageContext() async throws {
        let (f, folder) = try await fixture(minimum: 1_500, each: nil)
        await f.send("look")
        let session = try #require(f.app.current)
        let picture = try #require(session.log.blocks.first { if case .tool(_, let r) = $0 { r.hasModelImage } else { false } })
        // Nothing remembered, as after a load.
        session.lastImageContext = nil
        let rebuilt = try #require(await session.plannerPictureCost(app: f.app))
        #expect(rebuilt(picture) >= 1_500)
        #expect(session.lastImageContext?.costs.minimum == 1_500)
        // A context left from another model (a different minimum) is replaced too.
        var stale = try #require(session.lastImageContext)
        stale.costs.minimum = 64
        session.lastImageContext = stale
        let fresh = try #require(await session.plannerPictureCost(app: f.app))
        #expect(fresh(picture) >= 1_500)
        #expect(session.lastImageContext?.costs.minimum == 1_500)
        await f.tearDown()
        try? FileManager.default.removeItem(at: folder)
    }
}
