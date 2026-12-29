import Foundation
import Testing
@testable import BismuthCore

@Suite struct SettingsStoreTests {
    private func tempFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-set-\(UUID().uuidString)/settings.json")
    }

    private func info(context: Int) -> GGUFInfo {
        GGUFInfo(architecture: "llama", blockCount: 2, contextLength: context, embeddingLength: 8,
                 headCount: 2, headCountKV: [2], fileSize: 1)
    }

    @Test func defaultsCapContextAt8192() {
        let s = ModelSettings.defaults(for: info(context: 131_072))
        #expect(s.contextLength == 8192)
        #expect(s.sampling == Sampling(temperature: 0.7, topP: 0.95, topK: 40, minP: 0.05, seed: nil, maxTokens: nil))
        #expect(s.systemPrompt.isEmpty && s.thinking && s.kvCache == .f16)
    }

    @Test func defaultsUseModelContextWhenSmaller() {
        #expect(ModelSettings.defaults(for: info(context: 4096)).contextLength == 4096)
    }

    @Test func updatePersistsAcrossInstances() async throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        var s = ModelSettings.defaults(for: nil)
        s.systemPrompt = "be brief"
        s.kvCache = .q8_0
        try await SettingsStore(file: file).update(s, for: "m1")
        let reopened = SettingsStore(file: file)
        #expect(await reopened.settings(for: "m1", info: nil) == s)
        #expect(await reopened.settings(for: "m2", info: nil) == .defaults(for: nil))
    }

    @Test func customRoundTrips() async throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        var s = ModelSettings.defaults(for: nil)
        #expect(s.custom == [])
        s.custom = [.topK]
        try await SettingsStore(file: file).update(s, for: "m1")
        #expect(await SettingsStore(file: file).settings(for: "m1", info: nil).custom == [.topK])
        s.custom = []
        try await SettingsStore(file: file).update(s, for: "m1")
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.contains("\"custom\":[]"))
        #expect(await SettingsStore(file: file).settings(for: "m1", info: nil).custom == [])
    }

    /// The MTP switch is written only when off, so other people's settings files don't change.
    @Test func mtpOffRoundTripsAndOnIsNotWritten() async throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        var s = ModelSettings.defaults(for: nil)
        #expect(s.mtp)
        try await SettingsStore(file: file).update(s, for: "m1")
        #expect(try !String(contentsOf: file, encoding: .utf8).contains("\"mtp\""))
        #expect(await SettingsStore(file: file).settings(for: "m1", info: nil).mtp)
        s.mtp = false
        try await SettingsStore(file: file).update(s, for: "m1")
        #expect(try String(contentsOf: file, encoding: .utf8).contains("\"mtp\":false"))
        #expect(await SettingsStore(file: file).settings(for: "m1", info: nil) == s)
        // Back on: the saved `false` must not be carried over with the keys of a newer build.
        s.mtp = true
        let store = SettingsStore(file: file)
        try await store.update(s, for: "m1")
        #expect(try !String(contentsOf: file, encoding: .utf8).contains("\"mtp\""))
        #expect(await SettingsStore(file: file).settings(for: "m1", info: nil).mtp)
    }

    /// The DFlash 2 switch is off by default and written only when on, so other people's settings files don't change.
    @Test func dflashOnRoundTripsAndOffIsNotWritten() async throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        var s = ModelSettings.defaults(for: nil)
        #expect(!s.dflash)
        try await SettingsStore(file: file).update(s, for: "m1")
        #expect(try !String(contentsOf: file, encoding: .utf8).contains("\"dflash\""))
        s.dflash = true
        try await SettingsStore(file: file).update(s, for: "m1")
        #expect(try String(contentsOf: file, encoding: .utf8).contains("\"dflash\":true"))
        #expect(await SettingsStore(file: file).settings(for: "m1", info: nil) == s)
        // Back off: the saved `true` must not be carried over with the keys of a newer build.
        s.dflash = false
        let store = SettingsStore(file: file)
        try await store.update(s, for: "m1")
        #expect(try !String(contentsOf: file, encoding: .utf8).contains("\"dflash\""))
        #expect(await !SettingsStore(file: file).settings(for: "m1", info: nil).dflash)
    }

    @Test(arguments: ["\"no\"", "0", "null", "[]"]) func aMalformedMTPSwitchReadsOn(value: String) throws {
        var s = ModelSettings.defaults(for: nil)
        s.systemPrompt = "kept"
        let text = String(decoding: try JSONEncoder().encode(s), as: UTF8.self)
        let bad = "{\"mtp\":\(value)," + text.dropFirst()
        #expect(try JSONDecoder().decode(ModelSettings.self, from: Data(bad.utf8)) == s)
    }

    @Test func lastModelIDPersists() async throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try await SettingsStore(file: file).setLastModelID("m1")
        #expect(await SettingsStore(file: file).lastModelID == "m1")
    }

    @Test func oneBadEntryKeepsTheOthers() async throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        var good = ModelSettings.defaults(for: nil)
        good.systemPrompt = "keep me"
        try await SettingsStore(file: file).update(good, for: "good")
        var text = try String(contentsOf: file, encoding: .utf8)
        text = text.replacingOccurrences(of: "\"models\":{", with: "\"models\":{\"future\":{\"newShape\":[1,2],\"contextLength\":\"huge\"},")
        try Data(text.utf8).write(to: file)
        let store = SettingsStore(file: file)
        #expect(await store.settings(for: "good", info: nil) == good)
        #expect(await store.settings(for: "future", info: nil) == .defaults(for: nil))
        try await store.setLastModelID("good")
        var other = good
        other.thinking = false
        try await store.update(other, for: "another")
        let raw = try String(contentsOf: file, encoding: .utf8)
        #expect(raw.contains("newShape") && raw.contains("huge"))
        #expect(await SettingsStore(file: file).settings(for: "good", info: nil) == good)
    }

    @Test func corruptFileIsSetAsideNotOverwritten() async throws {
        let file = tempFile()
        let dir = file.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: file)
        let store = SettingsStore(file: file)
        #expect(await store.settings(for: "m", info: nil) == .defaults(for: nil))
        try await store.setLastModelID("m")
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let aside = try #require(names.first { $0.hasPrefix("settings.json.corrupt-") })
        #expect(try String(contentsOf: dir.appendingPathComponent(aside), encoding: .utf8) == "{ not json")
        #expect(await SettingsStore(file: file).lastModelID == "m")
    }

    @Test func knownEntryKeepsFutureKeys() async throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        var s = ModelSettings.defaults(for: nil)
        s.systemPrompt = "x"
        try await SettingsStore(file: file).update(s, for: "m")
        var text = try String(contentsOf: file, encoding: .utf8)
        text = text.replacingOccurrences(of: "\"contextLength\"", with: "\"futureKnob\":3,\"contextLength\"")
        try Data(text.utf8).write(to: file)
        let store = SettingsStore(file: file)
        #expect(await store.settings(for: "m", info: nil) == s)
        try await store.setLastModelID("m")
        s.thinking = false
        try await store.update(s, for: "m")
        let raw = try String(contentsOf: file, encoding: .utf8)
        #expect(raw.contains("\"futureKnob\":3"))
        #expect(await SettingsStore(file: file).settings(for: "m", info: nil) == s)
    }

    @Test func unreadableFileRefusesWrites() async throws {
        let file = tempFile()
        let dir = file.deletingLastPathComponent()
        defer {
            _ = try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
            try? FileManager.default.removeItem(at: dir)
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{\"lastModelID\":\"keep\"}".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        let store = SettingsStore(file: file)
        var threw = false
        do { try await store.setLastModelID("other") } catch { threw = true }
        #expect(threw)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        #expect(try String(contentsOf: file, encoding: .utf8).contains("keep"))
    }

    @Test func glassDefaultsOffAndRoundTrips() async throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"lastModelID\":\"m\"}".utf8).write(to: file)   // an old file without the key
        let store = SettingsStore(file: file)
        #expect(await store.glass == false, "never saved")
        try await store.setGlass(true)
        #expect(await SettingsStore(file: file).glass)
        #expect(SettingsStore.savedGlass(in: file))
        try await store.setGlass(false)
        #expect(await SettingsStore(file: file).glass == false)
        #expect(await SettingsStore(file: file).lastModelID == "m")
        try Data("not json".utf8).write(to: file)
        #expect(await SettingsStore(file: file).glass == false, "unreadable")
    }

    @Test func glassSurvivesOtherWritesAndKeepsFutureEntryKeys() async throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        var s = ModelSettings.defaults(for: nil)
        s.systemPrompt = "x"
        try await SettingsStore(file: file).update(s, for: "m")
        var text = try String(contentsOf: file, encoding: .utf8)
        text = text.replacingOccurrences(of: "\"contextLength\"", with: "\"futureKnob\":3,\"contextLength\"")
        try Data(text.utf8).write(to: file)
        let store = SettingsStore(file: file)
        try await store.setGlass(false)
        try await store.setLastModelID("m")
        s.thinking = false
        try await store.update(s, for: "m")
        let reread = SettingsStore(file: file)
        #expect(await reread.glass == false)
        #expect(try String(contentsOf: file, encoding: .utf8).contains("\"futureKnob\":3"))
    }

    @Test func defaultContextIsEightKOrTheSmallerTrainedLength() {
        #expect(ModelSettings.defaultContext(trained: 1_048_576) == 8192)
        #expect(ModelSettings.defaultContext(trained: 4096) == 4096)
        #expect(ModelSettings.defaultContext(trained: 0) == 8192)
        #expect(ModelSettings.defaultContext(trained: -1) == 8192)
        #expect(ModelSettings.defaults(for: nil).contextLength == 8192)
    }
}

@Suite struct HideToolPicturesSettingTests {
    @Test func settingIsSavedAndReadBack() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-set-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("settings.json")
        let first = SettingsStore(file: file)
        #expect(await first.hideToolPicturesInNewChats == false)
        try await first.setHideToolPicturesInNewChats(true)
        #expect(await SettingsStore(file: file).hideToolPicturesInNewChats == true)
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.contains("\"hideToolPicturesInNewChats\""))
        try await first.setGlass(false)
        let again = SettingsStore(file: file)
        #expect(await again.hideToolPicturesInNewChats == true)
        #expect(await again.glass == false)
    }
}
