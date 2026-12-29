@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// `read_file` on an image, through a real chat turn and the fake engine: a model that can see gets the picture, a
/// text-only model gets the recognised text, and the step shows the picture either way.
@MainActor
@Suite struct ReadFileImageTurnTests {
    @MainActor private struct Rig {
        let f: AppFixture
        let session: ChatSession
        let paramsFile: URL
        let folder: URL

        var records: [ToolBlockRecord] {
            session.log.blocks.compactMap { if case .tool(_, let r) = $0 { r } else { nil } }
        }
        var toolIDs: [String] {
            session.log.blocks.compactMap { if case .tool(let id, _) = $0 { id } else { nil } }
        }
        /// The messages of the last request the engine got.
        func lastMessages() throws -> [[String: Any]] {
            let text = try String(contentsOf: paramsFile, encoding: .utf8)
            let last = try #require(text.split(separator: "\n").last)
            let json = try #require(try JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any])
            return try #require(json["messages"] as? [[String: Any]])
        }
        func toolMessages() throws -> [[String: Any]] { try lastMessages().filter { $0["role"] as? String == "tool" } }

        func finish() async {
            await f.tearDown()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func call(_ path: String) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: ["name": "read_file", "arguments": ["path": path]])
        return "<tool_call>\n\(String(decoding: data, as: UTF8.self))\n</tool_call>"
    }

    private func rig(paths: [String], canSee: Bool, images: [(String, Data)], minimumTokens: Int? = nil) async throws -> Rig {
        let folder = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-rfi-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, data) in images { try data.write(to: folder.appendingPathComponent(name)) }
        let record = folder.appendingPathComponent("params.jsonl")
        let replies = try paths.map { [try call(folder.appendingPathComponent($0).path)] } + [["Done."]]
        var script: [String: Any] = ["replies": replies, "delayMs": 1, "canSeeImages": canSee, "recordParamsTo": record.path]
        if let minimumTokens { script["loadImageMinTokens"] = minimumTokens }
        let f = try AppFixture(script: script,
                               tools: ToolRegistry(tools: [ReadFileTool()]))
        do {
            await f.app.refreshModels()
            // The pictures' budget is half the context; these tests were written at the old 8,192 default.
            f.app.setByHand(try f.model(AppFixture.small)) { $0.contextLength = 8_192 }
            await f.app.select(model: try f.model(AppFixture.small))
            var settings = await f.permissions.settings
            settings.scopes.readable.append(folder.path)
            try await f.permissions.update(settings)
            await f.app.reloadPermissions()
            let session = try #require(f.app.current)
            session.permissionLevel = .fullAccess
            return Rig(f: f, session: session, paramsFile: record, folder: folder)
        } catch {
            await f.tearDown()
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    @Test func visionModelGetsThePictureAndStepShowsIt() async throws {
        let r = try await rig(paths: ["a.png"], canSee: true, images: [("a.png", ComposerImageTests.png(width: 40, height: 30))])
        defer { await r.finish() }
        await r.f.send("look")
        let record = try #require(r.records.first)
        #expect(record.status == .done)
        #expect(try #require(record.snapshotFile).hasPrefix("read-"))
        #expect(record.modelImage == true)
        #expect(record.hasModelImage)
        let message = try #require(r.toolMessages().first)
        let paths = try #require(message["imagePaths"] as? [String])
        #expect(paths.count == 1)
        #expect(FileManager.default.fileExists(atPath: paths[0]))
        #expect(message["content"] as? String == "")
    }

    @Test func textOnlyModelGetsTextAndStepStillShowsPicture() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-rfi-src-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let shot = try LiveImageTests.errorFixture(in: dir)
        let r = try await rig(paths: ["shot.png"], canSee: false, images: [("shot.png", try Data(contentsOf: shot))])
        defer { await r.finish() }
        await r.f.send("look")
        let record = try #require(r.records.first)
        #expect(record.status == .done)
        #expect(record.snapshotFile != nil)
        #expect(!record.hasModelImage)
        #expect(record.modelImage == nil)
        #expect(record.result?.hasPrefix("[Text read from image") == true)
        let message = try #require(r.toolMessages().first)
        #expect((message["content"] as? String)?.hasPrefix("[Text read from image") == true)
        #expect(message["imagePaths"] == nil)
        #expect(r.session.log.blocks.contains { if case .notice = $0 { true } else { false } } == false)
    }

    @Test func rereadOfImageHasNoRepeatNote() async throws {
        let png = ComposerImageTests.png(width: 40, height: 30)
        let r = try await rig(paths: ["a.png", "a.png"], canSee: true, images: [("a.png", png)])
        defer { await r.finish() }
        await r.f.send("look")
        #expect(r.records.count == 2)
        #expect(RepeatRead.noteLength(in: r.records[1].result ?? "") == 0)
        // The loop guard still notes the second identical read; its note stands alone.
        #expect(r.records[1].result == LoopGuard.note(step: 1) + "\n")
        #expect(r.records[0].result == "")
    }

    @Test func thirdIdenticalImageReadIsSkipped() async throws {
        let png = ComposerImageTests.png(width: 40, height: 30)
        let r = try await rig(paths: ["a.png", "a.png", "a.png"], canSee: true, images: [("a.png", png)])
        defer { await r.finish() }
        await r.f.send("look")
        #expect(r.records.count == 3)
        #expect(r.records[2].result == LoopGuard.skipNote(steps: [1, 2]))
    }

    private var threeImages: [(String, Data)] {
        [("a.png", ComposerImageTests.png(width: 40, height: 30)), ("b.png", ComposerImageTests.png(width: 50, height: 30))]
    }

    @Test func runsAnIdenticalReadWhenAnEarlierPictureWasDemoted() async throws {
        // Each picture costs 1,500 and the budget is 4,096: the newest two stay pictures.
        let r = try await rig(paths: ["a.png", "a.png", "b.png", "a.png"], canSee: true, images: threeImages, minimumTokens: 1_500)
        await r.f.send("look")
        // At the fourth read, steps 1 and 2 hold the picture; step 1's was demoted by step 3, so the read runs.
        #expect(r.records.count == 4)
        #expect(r.records[3].result != LoopGuard.skipNote(steps: [1, 2]))
        #expect(r.records[3].hasModelImage)
        await r.finish()
    }

    @Test func aDemotedPictureLetsTheThirdReadRunAndTheNextOnePauses() async throws {
        let r = try await rig(paths: ["a.png", "a.png", "b.png", "a.png", "a.png"], canSee: true, images: threeImages, minimumTokens: 1_500)
        r.session.send("look")
        #expect(await waitUntil { r.session.pausedNoticeID != nil })
        #expect(r.records.count == 5)
        #expect(r.records[3].hasModelImage)
        #expect(r.records[4].hasModelImage)
        await r.finish()
    }

    @Test func theSkipStillHappensWhenTheEarlierPicturesAreVisible() async throws {
        let r = try await rig(paths: ["a.png", "a.png", "a.png"], canSee: true, images: threeImages, minimumTokens: 1_500)
        await r.f.send("look")
        #expect(r.records[2].result == LoopGuard.skipNote(steps: [1, 2]))
        #expect(!r.records[2].hasModelImage)
        await r.finish()
    }

    @Test func pictureReadHasNoSizeInTheRecord() async throws {
        let r = try await rig(paths: ["a.png"], canSee: true, images: [("a.png", ComposerImageTests.png(width: 40, height: 30))])
        defer { await r.finish() }
        await r.f.send("look")
        let facts = TaskFacts.facts(from: r.session.log.blocks, covering: nil)
        #expect(facts.count == 1)
        #expect(facts[0].chars == nil)
    }

    @Test func olderPictureGoesAsEarlierImageLineWhenPicturesOutgrowHalfTheContext() async throws {
        let images = [("a.png", ComposerImageTests.png(width: 40, height: 30)),
                      ("b.png", ComposerImageTests.png(width: 50, height: 30)),
                      ("c.png", ComposerImageTests.png(width: 60, height: 30))]
        // The projector's minimum makes each picture cost 1,500: three are more than half the context, two are not.
        let r = try await rig(paths: ["a.png", "b.png", "c.png"], canSee: true, images: images, minimumTokens: 1_500)
        defer { await r.finish() }
        await r.f.send("look")
        let messages = try r.toolMessages()
        #expect(messages.count == 3)
        #expect(messages[0]["imagePaths"] == nil)
        #expect((messages[0]["content"] as? String)?.hasSuffix("\n[Earlier image from this tool result.]") == true)
        #expect((messages[1]["imagePaths"] as? [String])?.count == 1)
        #expect((messages[2]["imagePaths"] as? [String])?.count == 1)
    }

    @Test func picturesStayPicturesWhileTheyFit() async throws {
        let images = [("a.png", ComposerImageTests.png(width: 40, height: 30)),
                      ("b.png", ComposerImageTests.png(width: 50, height: 30)),
                      ("c.png", ComposerImageTests.png(width: 60, height: 30))]
        let r = try await rig(paths: ["a.png", "b.png", "c.png"], canSee: true, images: images)
        defer { await r.finish() }
        await r.f.send("look")
        let messages = try r.toolMessages()
        #expect(messages.count == 3)
        #expect(messages.allSatisfy { ($0["imagePaths"] as? [String])?.count == 1 })
    }

    @Test func stepTitleIsReadPath() async throws {
        let r = try await rig(paths: ["a.png"], canSee: true, images: [("a.png", ComposerImageTests.png(width: 40, height: 30))])
        defer { await r.finish() }
        await r.f.send("look")
        let record = try #require(r.records.first)
        let path = r.folder.appendingPathComponent("a.png").path
        #expect(ToolBlockView.title(record) == "Read \(path)")
    }
}
