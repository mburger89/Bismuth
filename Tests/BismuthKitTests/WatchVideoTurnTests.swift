@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// The two 6-second test clips, encoded once per test process (off the main actor) and written into each rig's folder.
/// They are kept in memory: a folder of their own would outlive the process.
private actor SharedClips {
    static let shared = SharedClips()
    private var task: Task<[String: Data], Error>?

    func files() async throws -> [String: Data] {
        if let task { return try await task.value }
        let made = Task.detached { () throws -> [String: Data] in
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-wv-clips-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            try await LiveVideoTests.writeClip([WatchVideoTurnTests.red, WatchVideoTurnTests.green], seconds: 3, width: 320, height: 180,
                                               to: dir.appendingPathComponent("a.mp4"))
            try await LiveVideoTests.writeClip([WatchVideoTurnTests.blue, WatchVideoTurnTests.red], seconds: 3, width: 320, height: 180,
                                               to: dir.appendingPathComponent("b.mp4"))
            return ["a.mp4": try Data(contentsOf: dir.appendingPathComponent("a.mp4")),
                    "b.mp4": try Data(contentsOf: dir.appendingPathComponent("b.mp4"))]
        }
        task = made
        return try await made.value
    }
}

/// `watch_video` through a real chat turn and the fake engine, and videos added through the composer's one intake path.
@MainActor
@Suite(.serialized) struct WatchVideoTurnTests {
    static let red: (UInt8, UInt8, UInt8) = (220, 30, 30)
    static let green: (UInt8, UInt8, UInt8) = (30, 200, 40)
    static let blue: (UInt8, UInt8, UInt8) = (30, 40, 220)

    @MainActor struct Rig {
        var path: (String) -> String { { folder.appendingPathComponent($0).path } }
        let f: AppFixture
        let session: ChatSession
        let paramsFile: URL
        let folder: URL

        var records: [ToolBlockRecord] { session.log.blocks.compactMap { if case .tool(_, let r) = $0 { r } else { nil } } }
        var toolIDs: [String] { session.log.blocks.compactMap { if case .tool(let id, _) = $0 { id } else { nil } } }
        var requests: [[String: Any]] {
            guard let text = try? String(contentsOf: paramsFile, encoding: .utf8) else { return [] }
            return text.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        }
        func toolMessages() throws -> [[String: Any]] {
            let last = try #require(requests.last)
            return try #require(last["messages"] as? [[String: Any]]).filter { $0["role"] as? String == "tool" }
        }
        var frameFiles: [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: f.app.attachmentStore.root.appendingPathComponent(session.id.uuidString).path)) ?? [])
                .filter { $0.hasPrefix("frame-") }
        }
        func finish() async {
            await f.tearDown()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    static func call(_ arguments: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: ["name": "watch_video", "arguments": arguments])
        return "<tool_call>\n\(String(decoding: data, as: UTF8.self))\n</tool_call>"
    }

    /// A chat with the fake engine. `calls` are the model's replies in order (given the folder), then "Done.". The folder holds
    /// `a.mp4` (6 s) and `b.mp4` (6 s) and is readable.
    static func rig(canSee: Bool = true, level: PermissionLevel = .fullAccess, minimumTokens: Int? = nil, context: Int = 8_192,
                    readable: Bool = true, calls: (URL) -> [[String: Any]]) async throws -> Rig {
        let folder = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-wv-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // The rig removes the folder when it finishes; this covers a rig that never came to be.
        var made = false
        defer { if !made { try? FileManager.default.removeItem(at: folder) } }
        for (name, data) in try await SharedClips.shared.files() { try data.write(to: folder.appendingPathComponent(name)) }
        let record = folder.appendingPathComponent("params.jsonl")
        let replies = try calls(folder).map { [try call($0)] } + [["Done."]]
        var script: [String: Any] = ["replies": replies, "delayMs": 1, "canSeeImages": canSee, "recordParamsTo": record.path]
        if let minimumTokens { script["loadImageMinTokens"] = minimumTokens }
        let f = try AppFixture(script: script, tools: ToolRegistry(tools: [ReadFileTool(), WatchVideoTool()]))
        do {
            await f.app.refreshModels()
            f.app.setByHand(try f.model(AppFixture.small)) { $0.contextLength = context }
            await f.app.select(model: try f.model(AppFixture.small))
            var settings = await f.permissions.settings
            if readable { settings.scopes.readable.append(folder.path) }
            try await f.permissions.update(settings)
            await f.app.reloadPermissions()
            let session = try #require(f.app.current)
            session.permissionLevel = level
            made = true
            return Rig(f: f, session: session, paramsFile: record, folder: folder)
        } catch {
            await f.tearDown()
            throw error
        }
    }

    /// A user video attached the way the composer does it.
    static func attach(_ r: Rig, _ name: String) async throws -> ImageAttachment {
        let target = try #require(r.session.attachmentTarget)
        let result = await ComposerModel.intake(file: r.folder.appendingPathComponent(name), target: target)
        return try result.get()
    }

    // MARK: the turn

    @Test func aSeeingModelGetsTheFramesAndTheStepKeepsThem() async throws {
        let r = try await Self.rig { [["path": $0.appendingPathComponent("a.mp4").path, "start": "0:01", "end": 5]] }
        defer { await r.finish() }
        await r.f.send("look")
        let record = try #require(r.records.first)
        #expect(record.status == .done)
        #expect(record.result == "Frames from 0:01 to 0:05 of \"a.mp4\", 0:06.")
        let clip = try #require(record.clip)
        #expect(record.hasModelClip && record.snapshotFile == nil && clip.sourcePath == nil)
        #expect(Set(r.frameFiles) == Set(clip.frameFiles))
        let message = try #require(r.toolMessages().first)
        let sent = try #require(message["clips"] as? [[[String: Any]]])
        #expect(sent.count == 1 && !sent[0].isEmpty)
        let times = sent[0].compactMap { $0["seconds"] as? Double }
        #expect(times.allSatisfy { $0 >= 1 && $0 <= 5 })
        #expect(message["content"] as? String == record.result)
        // Deleting the chat takes the frames with it.
        try r.f.app.attachmentStore.deleteAll(chatID: r.session.id)
        #expect(r.frameFiles.isEmpty)
    }

    @Test func aModelThatCannotSeeIsNotOfferedTheTool() async throws {
        let r = try await Self.rig(canSee: false) { _ in [] }
        defer { await r.finish() }
        await r.f.send("hi")
        let last = try #require(r.requests.last)
        let names = (last["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
        #expect(names.contains("read_file") && !names.contains("watch_video"))
        let seeing = try await Self.rig { _ in [] }
        defer { await seeing.finish() }
        await seeing.f.send("hi")
        let offered = (try #require(seeing.requests.last)["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
        #expect(offered.contains("watch_video"))
    }

    @Test func aBadCallLeavesNoClipAndNoFiles() async throws {
        let r = try await Self.rig { [["path": $0.appendingPathComponent("a.mp4").path, "start": 90]] }
        defer { await r.finish() }
        await r.f.send("look")
        let record = try #require(r.records.first)
        #expect(record.status == .failed && record.clip == nil && !record.hasModelClip)
        #expect(record.result == VideoError.badRange.userMessage)
        #expect(r.frameFiles.isEmpty)
        let message = try #require(r.toolMessages().first)
        #expect(message["clips"] == nil)
    }

    @Test func aPathAsksLikeReadFileButAnAttachedNameDoesNot() async throws {
        let byPath = try await Self.rig(level: .askFirst) { [["path": $0.appendingPathComponent("a.mp4").path]] }
        defer { await byPath.finish() }
        byPath.session.send("look")
        #expect(await waitUntil { byPath.records.first?.status == .awaitingApproval })
        byPath.session.deny(byPath.toolIDs[0])
        #expect(await waitUntil { !byPath.session.isGenerating })
        #expect(byPath.records.first?.status == .denied && byPath.frameFiles.isEmpty)

        // The same level, a video attached to the chat, named by its name: no question.
        let named = try await Self.rig(level: .askFirst, readable: false) { _ in [["path": "b.mp4"]] }
        defer { await named.finish() }
        let video = try await Self.attach(named, "b.mp4")
        #expect(named.session.send("what is in it?", images: [video]) == nil)
        #expect(await waitUntil { !named.session.isGenerating })
        let record = try #require(named.records.first)
        #expect(record.status == .done && record.askReason == nil)
        #expect(record.hasModelClip)
        // The user's own rule to ask still asks.
        #expect(named.records.count == 1)
    }

    @Test func aNeverRuleStillRefusesAnAttachedName() async throws {
        let r = try await Self.rig(level: .askFirst, readable: false) { _ in [["path": "b.mp4"]] }
        defer { await r.finish() }
        var settings = await r.f.permissions.settings
        settings.rules["watch_video"] = .never
        try await r.f.permissions.update(settings)
        await r.f.app.reloadPermissions()
        let video = try await Self.attach(r, "b.mp4")
        #expect(r.session.send("hm", images: [video]) == nil)
        #expect(await waitUntil { !r.session.isGenerating })
        // A tool ruled `never` is not offered, so the call is refused as an unknown name; either way nothing runs.
        #expect(r.records.first?.status != .done && r.records.first?.clip == nil)
        #expect(r.frameFiles.allSatisfy { f in video.allFiles.contains(f) })
    }

    @Test func anAttachedVideoWhoseFileMovedIsGone() async throws {
        let r = try await Self.rig(readable: false) { _ in [["path": "b.mp4"]] }
        defer { await r.finish() }
        let video = try await Self.attach(r, "b.mp4")
        try FileManager.default.removeItem(at: r.folder.appendingPathComponent("b.mp4"))
        #expect(r.session.send("hm", images: [video]) == nil)
        #expect(await waitUntil { !r.session.isGenerating })
        let record = try #require(r.records.first)
        #expect(record.status == .failed && record.result == "The original file of \"b.mp4\" is gone.")
        // The chat's own frames of the video are still there and still sent.
        let user = try #require(r.requests.first?["messages"] as? [[String: Any]])
        #expect(user.contains { $0["clips"] != nil })
    }

    @Test func theSameCallTwiceIsNotedAndTheThirdSkipped() async throws {
        let r = try await Self.rig { f in Array(repeating: ["path": f.appendingPathComponent("a.mp4").path, "start": 1, "end": 4], count: 3) }
        defer { await r.finish() }
        await r.f.send("look")
        #expect(r.records.count == 3)
        #expect(r.records[1].result?.hasPrefix(LoopGuard.note(step: 1)) == true)
        #expect(r.records[2].result == LoopGuard.skipNote(steps: [1, 2]))
        // A different part is a different call.
    }

    @Test func aCallRunsAgainWhenItsEarlierFramesAreNoLongerSent() async throws {
        // Each moment costs the projector's minimum, so a newer video pushes the earlier one out of half the context.
        let r = try await Self.rig(minimumTokens: 1_000, context: 8_192) { f in
            let a = f.appendingPathComponent("a.mp4").path, b = f.appendingPathComponent("b.mp4").path
            return [["path": a], ["path": a], ["path": b], ["path": a]]
        }
        defer { await r.finish() }
        await r.f.send("look")
        #expect(r.records.count == 4)
        #expect(r.records[3].result != LoopGuard.skipNote(steps: [1, 2]))
        #expect(r.records[3].hasModelClip)
    }

    @Test func anOlderStepsFramesBecomeALineWhenTheyNoLongerFit() async throws {
        let r = try await Self.rig(minimumTokens: 1_000, context: 8_192) { f in
            [["path": f.appendingPathComponent("a.mp4").path], ["path": f.appendingPathComponent("b.mp4").path],
             ["path": f.appendingPathComponent("a.mp4").path, "start": 2]]
        }
        defer { await r.finish() }
        await r.f.send("look")
        let messages = try r.toolMessages()
        #expect(messages.count == 3)
        #expect(messages[0]["clips"] == nil)
        #expect((messages[0]["content"] as? String)?.hasSuffix("\n[Earlier video frames, not shown.]") == true)
        #expect(messages[2]["clips"] != nil)
    }

    @Test func readFileOnAVideoPointsToTheTool() async throws {
        let r = try await Self.rig { _ in [] }
        defer { await r.finish() }
        let result = try await ReadFileTool().run(ToolCall(id: "1", name: "read_file", arguments: ["path": .string(r.path("a.mp4"))]),
                                                  context: ToolContext(chatID: UUID(), resultBudgetTokens: 1_000,
                                                                       scopes: Scopes(readable: [r.folder.path], writable: [], network: false, shell: false),
                                                                       home: r.folder, workDirectory: r.folder,
                                                                       images: ToolImages(canSee: true) { _, _ in r.folder }))
        #expect(result.text == "Video, 0:06, 320x180. Use watch_video to see it.")
    }

    // MARK: sending, the badge and the shared budget

    @Test func theBadgeSaysSeenForAVideoThatWasSentAndTextOnlyForOneThatWasNot() async throws {
        let r = try await Self.rig { _ in [] }
        defer { await r.finish() }
        let video = try await Self.attach(r, "a.mp4")
        #expect(r.session.send("what is it", images: [video]) == nil)
        #expect(await waitUntil { !r.session.isGenerating })
        guard case .user(_, _, let images)? = r.session.log.blocks.first else { Issue.record("no user block"); return }
        #expect(images.first?.sentAsImage == true)
        let blind = try await Self.rig(canSee: false) { _ in [] }
        defer { await blind.finish() }
        let v2 = try await Self.attach(blind, "a.mp4")
        #expect(blind.session.send("what is it", images: [v2]) == nil)
        #expect(await waitUntil { !blind.session.isGenerating })
        guard case .user(_, _, let images2)? = blind.session.log.blocks.first else { Issue.record("no user block"); return }
        #expect(images2.first?.sentAsImage == false)
    }

    @Test func aToolsVideoAndAUserVideoShareOneBudget() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-rv-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AttachmentStore(root: root)
        let chat = UUID()
        let png = ComposerImageTests.png(width: 320, height: 180)
        func clip(_ n: Int) throws -> VideoClip {
            let moments = try (0..<n).map { VideoMoment(seconds: Double($0), files: [try store.saveFrame(png, chatID: chat)], startsScene: $0 == 0) }
            return VideoClip(seconds: Double(n), start: 0, end: Double(n), moments: moments, pixelWidth: 320, pixelHeight: 180)
        }
        let user = ImageAttachment(name: "u.mov", file: "x", pixelWidth: 320, pixelHeight: 180, byteCount: 1, clip: try clip(4))
        let record = ToolBlockRecord(call: ToolCall(id: "c1", name: "watch_video", arguments: [:]), status: .done, result: "r", clip: try clip(4))
        let blocks: [ChatBlock] = [.user(id: "u", text: "", images: [user]), .tool(id: "t", record: record)]
        let costs = ImageCosts(tokenPixels: 32, mergesVideoFrames: true)
        // Roomy: both resolve, the tool's by its call id.
        let both = await ChatSession.resolveVideos(blocks: blocks, length: 32_768, chatID: chat, costs: costs, attachments: store)
        #expect(both.moments[user.id]?.count == 4 && both.toolMoments["c1"]?.count == 4)
        // Tight: the newest (the tool's) stays, the older user video no longer fits beside it.
        let tight = await ChatSession.resolveVideos(blocks: blocks, length: 1_000, chatID: chat, costs: ImageCosts(minimum: 300), attachments: store)
        #expect(tight.toolMoments["c1"] != nil && tight.moments[user.id] == nil)
        // And the old entry point still answers for attachments only.
        let (moments, _) = await ChatSession.resolveClips(blocks: blocks, length: 32_768, chatID: chat, costs: costs, attachments: store)
        #expect(moments[user.id]?.count == 4)
    }

    @Test func theSentFramesOfAStepAndAnAttachmentCanBeAskedFor() async throws {
        let r = try await Self.rig(minimumTokens: 1_000, context: 8_192) { f in
            [["path": f.appendingPathComponent("a.mp4").path], ["path": f.appendingPathComponent("b.mp4").path],
             ["path": f.appendingPathComponent("a.mp4").path, "start": 2]]
        }
        defer { await r.finish() }
        await r.f.send("look")
        let calls = r.records.map(\.call.id)
        // The newest step goes as frames with their times; the oldest was pushed out.
        let newest = await r.session.sentMoments(callID: calls[2])
        #expect(!newest.isEmpty && newest.allSatisfy { $0.seconds >= 2 && FileManager.default.fileExists(atPath: $0.paths[0]) })
        #expect(await r.session.sentMoments(callID: calls[0]).isEmpty)
        #expect(await r.session.sentMoments(callID: "nope").isEmpty)
    }

    // MARK: composer intake

    @Test func theComposerTakesAVideoAsOneAttachmentAndCountsIt() async throws {
        let r = try await Self.rig { _ in [] }
        defer { await r.finish() }
        let composer = r.session.ui.composer
        composer.host = r.session
        composer.attach(files: [r.folder.appendingPathComponent("a.mp4")])
        #expect(composer.pending == 1 && composer.pendingAttachments.first?.isVideo == true)
        #expect(await waitUntil { composer.pending == 0 && !composer.isBusy })
        let video = try #require(composer.attachments.first)
        let clip = try #require(video.clip)
        #expect(video.name == "a.mp4" && video.file == clip.moments[0].files[0])
        #expect(clip.sourcePath != nil && clip.pixelWidth == 320)
        // It counts toward the 8.
        for _ in 0..<7 { composer.attachments.append(video) }
        composer.attach(files: [r.folder.appendingPathComponent("b.mp4")])
        #expect(composer.error == ImageIntakeError.tooMany.userMessage && composer.pending == 0)
    }

    @Test func removingAPendingVideoStopsItAndLeavesNoFrames() async throws {
        let r = try await Self.rig { _ in [] }
        defer { await r.finish() }
        let composer = r.session.ui.composer
        composer.host = r.session
        composer.attach(files: [r.folder.appendingPathComponent("a.mp4")])
        let id = try #require(composer.pendingAttachments.first?.id)
        composer.cancelPending(id)
        #expect(composer.pending == 0)
        try await Task.sleep(for: .milliseconds(1_500))
        #expect(composer.attachments.isEmpty && composer.error == nil)
        #expect(r.frameFiles.isEmpty)
    }

    @Test func aFileWithNoPictureShowsTheVideoMessage() async throws {
        let r = try await Self.rig { _ in [] }
        defer { await r.finish() }
        let composer = r.session.ui.composer
        composer.host = r.session
        let bad = r.folder.appendingPathComponent("junk.mov")
        try Data(repeating: 0, count: 100).write(to: bad)
        composer.attach(files: [bad])
        #expect(await waitUntil { composer.pending == 0 })
        #expect(composer.attachments.isEmpty && composer.error == VideoError.unreadable.userMessage)
        #expect(r.frameFiles.isEmpty)
    }

    @Test func aSendWaitsForAVideoStillBeingTakenIn() async throws {
        let r = try await Self.rig { _ in [] }
        defer { await r.finish() }
        let composer = r.session.ui.composer
        composer.host = r.session
        composer.attach(files: [r.folder.appendingPathComponent("a.mp4")])
        composer.draft = "what happens"
        composer.send()
        #expect(await waitUntil { r.session.log.blocks.contains { if case .user(_, _, let i) = $0 { i.first?.clip != nil } else { false } } })
        #expect(await waitUntil { !r.session.isGenerating })
    }
}
