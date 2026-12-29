import Foundation
import Testing
@testable import BismuthCore

@Suite struct PermissionsStoreTests {
    private let home = URL(fileURLWithPath: "/Users/test")

    private func tempFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-perm-\(UUID().uuidString)/permissions.json")
    }

    /// A store whose first write is done, so nothing puts the folder back after a test has removed it.
    private func opened(_ file: URL) async -> PermissionsStore {
        let store = PermissionsStore(file: file, home: home)
        await store.waitForInitialWrite()
        return store
    }

    @Test func defaultsWhenNoFile() async {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let s = await opened(file).settings
        #expect(s.level == .askFirst && s.scopes == .defaults(home: home))
    }

    private func settled(_ file: URL, containing key: String) async -> Bool {
        for _ in 0..<100 {
            if let d = try? Data(contentsOf: file), String(decoding: d, as: UTF8.self).contains(key) { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    @Test func browserStoreIDPersistsWithNoFile() async {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let first = await opened(file).settings.browserDataStoreID
        #expect(await settled(file, containing: first.uuidString))
        #expect(await opened(file).settings.browserDataStoreID == first)
    }

    @Test func browserStoreIDPersistsWhenKeyMissing() async throws {
        let file = tempFile()
        let dir = file.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"level":"trusted"}"#.utf8).write(to: file)
        let first = await opened(file).settings
        #expect(await settled(file, containing: first.browserDataStoreID.uuidString))
        let second = await opened(file).settings
        #expect(second.browserDataStoreID == first.browserDataStoreID && second.level == .trusted)
    }

    @Test func roundTripAcrossInstances() async throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        var s = PermissionSettings.defaults(home: home)
        s.level = .trusted
        s.rules["run_shell"] = .never
        s.scopes.writable = ["/Users/test/code"]
        s.searchEngine = .brave
        try await opened(file).update(s)
        #expect(await opened(file).settings == s)
    }

    @Test func corruptFileIsSetAside() async throws {
        let file = tempFile()
        let dir = file.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: file)
        let store = await opened(file)
        #expect(await store.settings.level == .askFirst)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let bad = try #require(names.first { $0.hasPrefix("permissions.json.bad-") })
        #expect(try Data(contentsOf: dir.appendingPathComponent(bad)) == Data("not json".utf8))
        try await store.update(await store.settings)
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test func addAlwaysRulePersists() async throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let store = await opened(file)
        try await store.addAlwaysRule(for: "run_shell")
        #expect(await store.settings.rules["run_shell"] == .always)
        #expect(await opened(file).settings.rules == ["run_shell": .always])
    }

    @Test func fileMissingAKeyKeepsTheOthers() async throws {
        let file = tempFile()
        let dir = file.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let id = UUID()
        let json = """
        {"level":"trusted","rules":{"run_shell":"never"},"browserDataStoreID":"\(id.uuidString)",
         "scopes":{"readable":["/x"],"network":false}}
        """
        try Data(json.utf8).write(to: file)
        let s = await opened(file).settings
        #expect(s.level == .trusted && s.rules == ["run_shell": .never] && s.browserDataStoreID == id)
        #expect(s.searchEngine == .duckDuckGo)
        #expect(s.scopes.readable == ["/x"] && !s.scopes.network && s.scopes.shell && s.scopes.writable.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["permissions.json"])
    }

    @Test func unknownRuleValueIsDropped() async throws {
        let file = tempFile()
        let dir = file.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"rules":{"a":"always","b":"sometimes"}}"#.utf8).write(to: file)
        #expect(await opened(file).settings.rules == ["a": .always])
    }

    @Test func autoLoadImagesDefaultsOffAndRoundTrips() async throws {
        let file = tempFile()
        let dir = file.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"level":"trusted"}"#.utf8).write(to: file)
        let store = await opened(file)
        #expect(await store.settings.autoLoadImages == false)
        var changed = await store.settings
        changed.autoLoadImages = true
        try await store.update(changed)
        #expect(await opened(file).settings.autoLoadImages)
        #expect(PermissionSettings.defaults(home: home).autoLoadImages == false)
    }
}
