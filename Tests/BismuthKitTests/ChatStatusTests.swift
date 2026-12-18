@testable import BismuthCore
@testable import BismuthKit
import BismuthWire
import Foundation
import Observation
import Testing

/// Counts how often one observed property of a session announces a change.
@MainActor private final class Fires {
    private(set) var count = 0
    init<T>(_ read: @escaping @MainActor () -> T) { arm(read) }
    private func arm<T>(_ read: @escaping @MainActor () -> T) {
        withObservationTracking { _ = read() } onChange: { [weak self] in
            Task { @MainActor in
                self?.count += 1
                self?.arm(read)
            }
        }
    }
}

@MainActor
@Suite struct ChatStatusTests {
    private func rig(prompts: [Int], speeds: [Double], delayMs: Int = 1, reply: String = "Hi") async throws -> (AppFixture, ChatSession) {
        let script: [String: Any] = ["replies": [[reply]], "delayMs": delayMs, "summaryTokens": ["Earlier", " work."],
                                     "reportPromptTokens": prompts, "reportTokensPerSecond": speeds]
        let f = try AppFixture(script: script)
        do {
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small)
            var model = f.app.modelSettings(for: small)
            model.contextLength = 10_000
            f.app.updateSettings(model, for: small)
            await f.app.select(model: small)
            return (f, try #require(f.app.current))
        } catch {
            await f.tearDown()
            throw error
        }
    }

    private func reply(_ session: ChatSession, _ text: String) async {
        session.send(text)
        _ = await waitUntil(timeout: .seconds(20)) { !session.isGenerating }
    }

    @Test func figuresAfterReply() async throws {
        let (f, session) = try await rig(prompts: [4250], speeds: [38])
        await reply(session, "hi")
        #expect(session.contextPercent == 42)
        #expect(session.replySpeed == 38)
        await f.tearDown()
    }

    @Test func nextReplyReplacesSpeed() async throws {
        let (f, session) = try await rig(prompts: [4250], speeds: [38, 20], delayMs: 40)
        await reply(session, "one")
        #expect(session.replySpeed == 38)
        session.send("two")
        #expect(await waitUntil { session.isGenerating })
        #expect(session.replySpeed == 38)
        #expect(await waitUntil(timeout: .seconds(20)) { !session.isGenerating })
        #expect(session.replySpeed == 20)
        await f.tearDown()
    }

    @Test func equalFiguresDoNotNotify() async throws {
        let (f, session) = try await rig(prompts: [4250], speeds: [38])
        await reply(session, "one")
        let percent = Fires { session.contextPercent }
        let speed = Fires { session.replySpeed }
        await reply(session, "two")
        try await Task.sleep(for: .milliseconds(50))
        #expect(percent.count == 0)
        #expect(speed.count == 0)
        await f.tearDown()
    }

    @Test func firstFiguresNotifyOnce() async throws {
        let (f, session) = try await rig(prompts: [4250], speeds: [38])
        let percent = Fires { session.contextPercent }
        let speed = Fires { session.replySpeed }
        await reply(session, "one")
        try await Task.sleep(for: .milliseconds(50))
        #expect(percent.count == 1)
        #expect(speed.count == 1)
        await f.tearDown()
    }

    @Test func statusCarriesChosenModelName() async throws {
        let (f, session) = try await rig(prompts: [4250], speeds: [38])
        #expect(session.status.modelName == AppFixture.small)
        await reply(session, "hi")
        #expect(session.status == ChatStatus(modelName: AppFixture.small, contextPercent: 42, tokensPerSecond: 38))
        await f.tearDown()
    }

    @Test func openModelPickerOpensPicker() async throws {
        let (f, session) = try await rig(prompts: [4250], speeds: [38])
        f.app.pickerOpen = false
        session.openModelPicker()
        #expect(f.app.pickerOpen)
        await f.tearDown()
    }

    @Test func reopenedChatHasNoFigures() async throws {
        let (f, _) = try await rig(prompts: [4250], speeds: [38])
        let record = ChatRecord(id: UUID(), blocks: [.user(id: "u1", text: "go"), .assistant(id: "a1", text: "ok", modelName: "m")])
        let reopened = ChatSession(record: record, app: f.app)
        #expect(reopened.contextPercent == nil)
        #expect(reopened.replySpeed == nil)
        await f.tearDown()
    }

    @Test func eachChatKeepsItsOwnFigures() async throws {
        let (f, first) = try await rig(prompts: [4250], speeds: [38])
        await reply(first, "one")
        f.app.newChat()
        let second = try #require(f.app.current)
        #expect(second.id != first.id)
        #expect(second.contextPercent == nil)
        #expect(second.replySpeed == nil)
        #expect(first.contextPercent == 42)
        await f.tearDown()
    }

    @Test func generateWithoutPromptCountKeepsPercent() async throws {
        let (f, session) = try await rig(prompts: [4250, 0], speeds: [38])
        await reply(session, "one")
        await reply(session, "two")
        #expect(session.contextPercent == 42)
        await f.tearDown()
    }

    @Test func compactionHidesPercentUntilNextGenerate() async throws {
        let long = String(repeating: "A long answer about the notes. ", count: 40)
        let (f, session) = try await rig(prompts: [4250], speeds: [38], reply: long)
        for text in ["one", "two", "three"] { await reply(session, text) }
        #expect(session.contextPercent == 42)
        #expect(session.compact(hint: nil) == nil)
        #expect(await waitUntil(timeout: .seconds(20)) { session.contextPercent == nil })
        _ = await waitUntil(timeout: .seconds(20)) { !session.isGenerating }
        #expect(session.contextPercent == nil)
        await reply(session, "two")
        #expect(session.contextPercent == 42)
        await f.tearDown()
    }

    @Test func modelSwitchClearsFigures() async throws {
        let (f, session) = try await rig(prompts: [4250], speeds: [38])
        await reply(session, "hi")
        #expect(session.contextPercent == 42)
        #expect(session.replySpeed == 38)
        await f.app.select(model: try f.model(AppFixture.medium))
        #expect(session.contextPercent == nil)
        #expect(session.replySpeed == nil)
        #expect(session.status.isMeasured == false)
        await f.tearDown()
    }
}
