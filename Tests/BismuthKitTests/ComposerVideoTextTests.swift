import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// A video's chip is ready when its frames are; its text is read afterwards, like a picture's.
@MainActor
@Suite(.serialized) struct ComposerVideoTextTests {
    private func clipFile(_ folder: URL) async throws -> URL {
        let file = folder.appendingPathComponent("clip.mp4")
        try await LiveVideoTests.writeClip([(220, 30, 30), (30, 200, 40)], seconds: 2, width: 160, height: 90, to: file)
        return file
    }

    private func ready(_ f: AppFixture) async throws -> ChatSession {
        await f.app.refreshModels()
        await f.app.select(model: try f.model(AppFixture.small))
        let session = try #require(f.app.current)
        session.ui.composer.host = session
        return session
    }

    @Test func chipIsReadyBeforeTheTextIsRead() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-vt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try await clipFile(folder)
        try await withFixture { f in
            let session = try await ready(f)
            let model = session.ui.composer
            model.recognitionWait = .milliseconds(150)
            model.clipRecognizer = { _, _, _ in
                try? await Task.sleep(for: .seconds(5))
                return "late text"
            }
            model.attach(files: [file])
            let chipReady = await waitUntil(timeout: .seconds(4)) { model.pending == 0 && model.attachments.count == 1 }
            #expect(chipReady)
            #expect(model.isBusy, "the text is still being read")
            let start = ContinuousClock.now
            model.send()
            _ = await waitUntil { !session.log.blocks.isEmpty }
            #expect(ContinuousClock.now - start < .seconds(2))
            guard case .user(_, _, let images) = session.log.blocks.first else { Issue.record("no user block"); return }
            #expect(images.count == 1 && images[0].recognizedText == nil)
            _ = await waitUntil { !session.isGenerating }
        }
    }

    @Test func textReadAfterwardsLandsOnTheChip() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-vt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try await clipFile(folder)
        try await withFixture { f in
            let session = try await ready(f)
            let model = session.ui.composer
            model.clipRecognizer = { _, _, _ in "HELLO" }
            model.attach(files: [file])
            _ = await waitUntil(timeout: .seconds(4)) { model.attachments.first?.recognizedText == "HELLO" && !model.isBusy }
            #expect(model.attachments.first?.recognizedText == "HELLO")
        }
    }

    @Test func removingTheChipStopsTheReading() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-vt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try await clipFile(folder)
        try await withFixture { f in
            let session = try await ready(f)
            let model = session.ui.composer
            let stopped = Flag()
            model.clipRecognizer = { _, _, _ in
                do { try await Task.sleep(for: .seconds(30)) } catch { stopped.set() }
                return ""
            }
            model.attach(files: [file])
            _ = await waitUntil(timeout: .seconds(4)) { model.attachments.count == 1 }
            let id = try #require(model.attachments.first?.id)
            model.remove(id)
            _ = await waitUntil(timeout: .seconds(3)) { stopped.value && !model.isBusy }
            #expect(stopped.value)
            #expect(!model.isBusy)
        }
    }

    @Test func aVideoWhoseTextWasNotReadSaysSo() {
        let clip = VideoClip(seconds: 6, start: 0, end: 6, moments: [VideoMoment(seconds: 0, files: ["f"], startsScene: true)])
        let late = ImageAttachment(name: "a.mp4", file: "f", pixelWidth: 1, pixelHeight: 1, byteCount: 1, clip: clip)
        var none = late
        none.recognizedText = ""
        let blind = ChatLog(blocks: [.user(id: "u", text: "q", images: [late, none])]).wireMessages(systemPrompt: "")[0].content
        #expect(blind.contains("[Text in image \"a.mp4\" wasn't read in time.]"))
        #expect(blind.components(separatedBy: "wasn't read in time").count == 2)
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    var value: Bool { lock.withLock { on } }
    func set() { lock.withLock { on = true } }
}
