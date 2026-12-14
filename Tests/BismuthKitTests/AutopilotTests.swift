import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

@MainActor
@Suite struct AutopilotTests {
    private func entry(_ id: String, _ path: String) -> ModelEntry {
        ModelEntry(id: id, displayName: id, source: .folder, fileURL: URL(fileURLWithPath: path))
    }

    @Test func offWithoutBothVariables() {
        #expect(AutopilotConfig(environment: [:]) == nil)
        #expect(AutopilotConfig(environment: ["BISMUTH_AUTOPILOT_MODEL": "m"]) == nil)
        #expect(AutopilotConfig(environment: ["BISMUTH_AUTOPILOT_PROMPT": "p"]) == nil)
        #expect(AutopilotConfig(environment: ["BISMUTH_AUTOPILOT_MODEL": "", "BISMUTH_AUTOPILOT_PROMPT": "p"]) == nil)
    }

    @Test func parsesModelPromptAndQuit() throws {
        let plain = try #require(AutopilotConfig(environment: ["BISMUTH_AUTOPILOT_MODEL": "m", "BISMUTH_AUTOPILOT_PROMPT": "hi"]))
        #expect(plain.model == "m" && plain.prompt == "hi" && !plain.quit)
        let quit = try #require(AutopilotConfig(environment: [
            "BISMUTH_AUTOPILOT_MODEL": "m", "BISMUTH_AUTOPILOT_PROMPT": "hi", "BISMUTH_AUTOPILOT_QUIT": "1"]))
        #expect(quit.quit)
        let no = try #require(AutopilotConfig(environment: [
            "BISMUTH_AUTOPILOT_MODEL": "m", "BISMUTH_AUTOPILOT_PROMPT": "hi", "BISMUTH_AUTOPILOT_QUIT": "0"]))
        #expect(!no.quit)
    }

    @Test func matchesByIDOrFilePath() throws {
        let models = [entry("folder:/a/one.gguf", "/a/one.gguf"), entry("folder:/b/two.gguf", "/b/two.gguf")]
        let byID = try #require(AutopilotConfig(environment: ["BISMUTH_AUTOPILOT_MODEL": "folder:/b/two.gguf", "BISMUTH_AUTOPILOT_PROMPT": "p"]))
        #expect(byID.pick(from: models)?.id == "folder:/b/two.gguf")
        let byPath = try #require(AutopilotConfig(environment: ["BISMUTH_AUTOPILOT_MODEL": "/a/one.gguf", "BISMUTH_AUTOPILOT_PROMPT": "p"]))
        #expect(byPath.pick(from: models)?.id == "folder:/a/one.gguf")
        let none = try #require(AutopilotConfig(environment: ["BISMUTH_AUTOPILOT_MODEL": "/c/x.gguf", "BISMUTH_AUTOPILOT_PROMPT": "p"]))
        #expect(none.pick(from: models) == nil)
    }

    @Test func runSelectsModelChatsAndSaves() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            let small = try f.model(AppFixture.small)
            let config = try #require(AutopilotConfig(environment: [
                "BISMUTH_AUTOPILOT_MODEL": small.fileURL.path, "BISMUTH_AUTOPILOT_PROMPT": "hello"]))
            let ok = await f.app.runAutopilot(config)
            #expect(ok)
            #expect(f.app.loadedModelID == small.id)
            #expect(await f.chats.list().count == 1)
        }
    }

    @Test func runFailsForUnknownModel() async throws {
        try await withFixture { f in
            await f.app.refreshModels()
            let config = try #require(AutopilotConfig(environment: ["BISMUTH_AUTOPILOT_MODEL": "nope", "BISMUTH_AUTOPILOT_PROMPT": "p"]))
            #expect(await f.app.runAutopilot(config) == false)
        }
    }
}
