@testable import BismuthCore
import Foundation
import Testing

@Suite struct PathsTests {
    @Test func dataDirectoryHonoursOverride() {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-paths-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let url = BismuthPaths.dataDirectory(environment: ["BISMUTH_DATA_DIR": base.path])
        #expect(url.path == base.path)
    }

    @Test func defaultIsApplicationSupportBismuth() {
        // Pure computation: must not create the real directory.
        let url = BismuthPaths.baseDirectory(environment: [:])
        #expect(url.path.hasSuffix("Library/Application Support/Bismuth"))
    }

    @Test func subdirectoriesAreCreated() {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-paths-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let env = ["BISMUTH_DATA_DIR": base.path]
        let chats = BismuthPaths.chatsDirectory(environment: env)
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: chats.path, isDirectory: &isDir) && isDir.boolValue)
        #expect(BismuthPaths.settingsFile(environment: env).deletingLastPathComponent().path == base.path)
        #expect(BismuthPaths.catalogCacheFile(environment: env).lastPathComponent == "catalog-cache.json")
    }
}
