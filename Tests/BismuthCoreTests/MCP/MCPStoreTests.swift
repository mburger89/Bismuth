@testable import BismuthCore
import Foundation
import Testing

@Suite struct MCPStoreTests {
    private func tempDir() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-mcp-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func sampleServer(secretAccount: String) -> MCPServerConfig {
        MCPServerConfig(name: "github", transport: .http(MCPHTTP(
            url: "https://example.com/mcp",
            headers: ["Authorization": .secret(account: secretAccount), "X-Plain": .plain("hello")])))
    }

    @Test func roundTripWithSecretReference() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("mcp.json")
        let secrets = MemorySecretStore()
        let server = sampleServer(secretAccount: "x/header/Authorization")
        try secrets.set("TOPSECRET-123", for: "x/header/Authorization")
        let settings = MCPSettings(servers: [server])

        let store = MCPStore(file: file)
        try await store.save(settings)

        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.contains("{\"secret\":"))
        #expect(!text.contains("TOPSECRET-123"))
        let reloaded = MCPStore(file: file)
        #expect(await reloaded.load() == settings)
    }

    @Test func oldFileWithoutFoundDecodes() throws {
        let json = #"{"enabled":true,"servers":[{"name":"a","transport":{"type":"stdio","command":"npx"}}]}"#
        let settings = try JSONDecoder().decode(MCPSettings.self, from: Data(json.utf8))
        #expect(settings.found.isEmpty && settings.findInOtherApps)
        #expect(settings.servers.count == 1)
    }

    @Test func foundEntriesRoundTrip() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var entry = MCPFoundEntry(key: MCPFoundKey(app: .claudeCode, scope: .project("/p"), sourceName: "sketch"),
                                  name: "sketch")
        entry.enabled = true
        entry.announced = true
        entry.disabledTools = ["x"]
        entry.timeoutSeconds = 30
        let settings = MCPSettings(servers: [sampleServer(secretAccount: "a")], unreadable: [.string("odd")],
                                   found: [entry], findInOtherApps: false)
        let file = dir.appendingPathComponent("mcp.json")
        try await MCPStore(file: file).save(settings)
        let reloaded = await MCPStore(file: file).load()
        #expect(reloaded == settings)
        #expect(reloaded.unreadable.count == 1)
    }

    @Test func unreadableFoundEntryIsKeptAndOwnServersSurvive() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("mcp.json")
        let future = #"{"key":{"app":"someFutureApp","scope":{"user":{}},"sourceName":"z"},"name":"z","extra":[1,2]}"#
        let good = #"{"key":{"app":"cursor","scope":{"user":{}},"sourceName":"g"},"name":"g","enabled":true}"#
        let json = #"{"servers":[{"name":"own","transport":{"type":"stdio","command":"npx"}}],"found":[\#(future),\#(good)]}"#
        try Data(json.utf8).write(to: file)
        let store = MCPStore(file: file)
        let settings = await store.load()
        #expect(settings.servers.map(\.name) == ["own"])
        #expect(settings.found.map(\.name) == ["g"] && settings.foundUnreadable.count == 1)
        try await store.save(settings)
        let object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let found = try #require(object["found"] as? [[String: Any]])
        #expect(found.count == 2 && found[1]["name"] as? String == "z" && found[1]["extra"] != nil)
        let key = try #require(found[1]["key"] as? [String: Any])
        #expect(key["app"] as? String == "someFutureApp")
        #expect(await MCPStore(file: file).load().servers.map(\.name) == ["own"])
    }

    @Test func foundEntryEncodesNoConnection() throws {
        let transport = MCPTransport.stdio(MCPStdio(command: "run-it", arguments: ["--flag"],
                                                    environment: ["API_KEY": .plain("s3cr3t")]))
        let candidate = MCPFoundCandidate(
            key: MCPFoundKey(app: .cursor, scope: .user, sourceName: "thing"), transport: transport, file: "/f")
        let merged = MCPFoundMerge.merge([candidate], own: [], entries: [])
        let http = MCPFoundCandidate(key: MCPFoundKey(app: .codex, scope: .user, sourceName: "web"),
                                     transport: .http(MCPHTTP(url: "https://h.example/x",
                                                              headers: ["Authorization": .plain("Bearer t0k3n")])),
                                     file: "/f")
        let both = MCPFoundMerge.merge([candidate, http], own: [], entries: merged.entries)
        let text = String(decoding: try JSONEncoder().encode(MCPSettings(found: both.entries)), as: UTF8.self)
        for forbidden in ["s3cr3t", "t0k3n", "command", "run-it", "--flag", "API_KEY", "\"url\"", "h.example",
                          "Authorization"] {
            #expect(!text.contains(forbidden), "leaked \(forbidden)")
        }
        #expect(text.contains("thing") && text.contains("web"))
    }

    @Test func lenientDecode() throws {
        let json = """
        {"servers":[{"name":"a","transport":{"type":"stdio","command":"npx"},"surprise":1}],"future":true}
        """
        let settings = try JSONDecoder().decode(MCPSettings.self, from: Data(json.utf8))
        #expect(settings.enabled && !settings.alwaysLookUp)
        let server = try #require(settings.servers.first)
        #expect(server.sandbox == MCPSandbox())
        #expect(server.enabled && server.outsideContent && server.timeoutSeconds == 120)
        #expect(server.disabledTools.isEmpty && server.safeTools.isEmpty)
    }

    @Test func transportsRoundTripFlat() throws {
        let stdio = MCPTransport.stdio(MCPStdio(command: "npx", arguments: ["-y"], environment: ["K": .plain("v")],
                                                workingDirectory: "/tmp"))
        let http = MCPTransport.http(MCPHTTP(url: "https://x", headers: ["H": .secret(account: "a")]))
        for transport in [stdio, http] {
            let data = try JSONEncoder().encode(transport)
            #expect(try JSONDecoder().decode(MCPTransport.self, from: data) == transport)
        }
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(stdio)) as? [String: Any])
        #expect(object["type"] as? String == "stdio" && object["command"] as? String == "npx")
        let bare = try JSONDecoder().decode(MCPTransport.self, from: Data(#"{"type":"http","url":"u"}"#.utf8))
        #expect(bare == .http(MCPHTTP(url: "u")))
    }

    @Test func decodeNormalizesNamesAndKeepsThemUnique() throws {
        let json = """
        {"servers":[{"name":"..","transport":{"type":"http","url":"u"}},
        {"name":"a/b","transport":{"type":"http","url":"u"}},
        {"name":"","transport":{"type":"http","url":"u"}},
        {"name":"ok","transport":{"type":"http","url":"u"}},
        {"name":"ok","transport":{"type":"http","url":"u"}}]}
        """
        let names = try JSONDecoder().decode(MCPSettings.self, from: Data(json.utf8)).servers.map(\.name)
        #expect(names.allSatisfy(MCPServerConfig.isValidName))
        #expect(Set(names).count == names.count)
    }

    @Test func removeServerRefusesUnsafeNames() throws {
        for bad in ["..", "../..", "", "a/b", "."] {
            let dir = tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let marker = dir.appendingPathComponent("MCP/other/file")
            try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: marker)
            try Data("x".utf8).write(to: dir.appendingPathComponent("keep.txt"))
            var server = MCPServerConfig(name: "tmp", transport: .http(MCPHTTP(url: "u")))
            server.name = bad
            var settings = MCPSettings(servers: [server])
            let taken = settings.removeServer(id: server.id)
            let removed = try #require(taken)
            #expect(settings.servers.isEmpty)
            #expect(MCPSettings.discardState(of: removed, secrets: MemorySecretStore(), dataDirectory: dir) == nil)
            #expect(FileManager.default.fileExists(atPath: marker.path), "name \(bad)")
            #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("keep.txt").path))
        }
    }

    @Test func valueEncoding() throws {
        let data = try JSONEncoder().encode(["a": MCPValue.plain("p"), "b": .secret(account: "acc")])
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["a"] as? String == "p")
        #expect((object["b"] as? [String: String]) == ["secret": "acc"])
    }

    @Test func badFileSetAside() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("mcp.json")
        try Data("not json {".utf8).write(to: file)
        let store = MCPStore(file: file)
        #expect(await store.load() == MCPSettings())
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(names.contains { $0.hasPrefix("mcp.json.bad-") })
        #expect(!names.contains("mcp.json"), "nothing is written until the first save")
        try await store.save(MCPSettings(alwaysLookUp: true))
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    /// A fresh install leaves no `mcp.json` until something is saved.
    @Test func missingFileIsNotWritten() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("mcp.json")
        let store = MCPStore(file: file)
        #expect(await store.load() == MCPSettings())
        try await Task.sleep(for: .milliseconds(100))
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try await store.save(MCPSettings(alwaysLookUp: true))
        #expect(await MCPStore(file: file).load() == MCPSettings(alwaysLookUp: true))
    }

    /// One entry this version can't read leaves the others loaded, and is written back unchanged on save.
    @Test func badEntrySurvivesASave() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("mcp.json")
        let good = MCPServerConfig(name: "good", transport: .stdio(MCPStdio(command: "npx")))
        let other = MCPServerConfig(name: "other", transport: .http(MCPHTTP(url: "https://example.com/mcp")))
        // The bad entry as the store itself writes JSON (sorted keys), so its bytes can be found again.
        let bad = #"{"enabled":true,"name":"future","timeoutSeconds":30,"transport":{"pigeons":4,"type":"carrier"}}"#
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let goodText = String(decoding: try encoder.encode(good), as: UTF8.self)
        let otherText = String(decoding: try encoder.encode(other), as: UTF8.self)
        let original: String = #"{"alwaysLookUp":false,"enabled":true,"servers":["# + goodText + "," + bad + "," + otherText + "]}"
        try Data(original.utf8).write(to: file)
        let store = MCPStore(file: file)
        var settings = await store.load()
        #expect(settings.servers.map(\.name) == ["good", "other"])
        #expect(settings.unreadable.count == 1)
        #expect(!(try FileManager.default.contentsOfDirectory(atPath: dir.path)).contains { $0.hasPrefix("mcp.json.bad-") })
        settings.alwaysLookUp = true
        settings.servers.removeFirst()
        try await store.save(settings)
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.contains(bad), "the entry is written back byte for byte")
        let reloaded = await MCPStore(file: file).load()
        #expect(reloaded.servers.map(\.name) == ["other"])
        #expect(reloaded.unreadable == settings.unreadable)
        #expect(reloaded.alwaysLookUp)
    }

    @Test func normalizedNames() {
        #expect(MCPServerConfig.normalizedName("GitHub MCP!", taken: []) == "github-mcp")
        #expect(MCPServerConfig.normalizedName("GitHub MCP!", taken: ["github-mcp"]) == "github-mcp-2")
        #expect(MCPServerConfig.normalizedName("GitHub MCP!", taken: ["github-mcp", "github-mcp-2"]) == "github-mcp-3")
        let long = MCPServerConfig.normalizedName(String(repeating: "a", count: 40), taken: [])
        #expect(long.count == 24)
        let suffixed = MCPServerConfig.normalizedName(String(repeating: "a", count: 40), taken: [long])
        #expect(suffixed.count <= 24 && suffixed.hasSuffix("-2"))
        #expect(MCPServerConfig.normalizedName("!!!", taken: []) == "server")
    }

    @Test func missingSecretReported() {
        let secrets = MemorySecretStore()
        let server = MCPServerConfig(name: "s", transport: .stdio(MCPStdio(command: "x", environment: [
            "TOKEN": .secret(account: "id/env/TOKEN"), "MODE": .plain("fast")])))
        #expect(server.missingSecrets(secrets) == ["TOKEN"])
        #expect(server.resolvedEnvironment(secrets) == ["TOKEN": "", "MODE": "fast"])
        try? secrets.set("abc", for: "id/env/TOKEN")
        #expect(server.missingSecrets(secrets).isEmpty)
        #expect(server.resolvedEnvironment(secrets)["TOKEN"] == "abc")
    }

    @Test func accountNames() {
        let id = UUID()
        #expect(MCPSecrets.account(server: id, kind: "env", key: "KEY") == "\(id.uuidString)/env/KEY")
        #expect(MCPSecrets.account(server: id, kind: "header", key: "Authorization") == "\(id.uuidString)/header/Authorization")
    }

    @Test func removeServerCleansUp() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let secrets = MemorySecretStore()
        let keep = MCPServerConfig(name: "keep", transport: .http(MCPHTTP(url: "https://k")))
        var gone = MCPServerConfig(name: "gone", transport: .stdio(MCPStdio(command: "x")))
        let account = MCPSecrets.account(server: gone.id, kind: "env", key: "TOKEN")
        gone.transport = .stdio(MCPStdio(command: "x", environment: ["TOKEN": .secret(account: account)]))
        try secrets.set("s3cret", for: account)
        try secrets.set("other", for: "unrelated")
        let folder = dir.appendingPathComponent("MCP/gone")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appendingPathComponent("file"))

        var settings = MCPSettings(servers: [keep, gone])
        let taken = settings.removeServer(id: gone.id)
        let removed = try #require(taken)
        #expect(settings.servers.map(\.name) == ["keep"])
        #expect(secrets.accounts == [account, "unrelated"], "removing from the list touches nothing")
        let trash = try #require(MCPSettings.discardState(of: removed, secrets: secrets, dataDirectory: dir))
        #expect(secrets.accounts == ["unrelated"])
        #expect(!FileManager.default.fileExists(atPath: folder.path), "moved aside at once")
        #expect(trash.lastPathComponent.hasPrefix(".trash-"))
        #expect(trash.deletingLastPathComponent().standardizedFileURL == dir.appendingPathComponent("MCP").standardizedFileURL)
        // The trash is deleted in the background.
        for _ in 0..<200 where FileManager.default.fileExists(atPath: trash.path) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!FileManager.default.fileExists(atPath: trash.path))
    }

    /// Touches the real login Keychain under a unique service; runs only with BISMUTH_KEYCHAIN_TEST=1.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BISMUTH_KEYCHAIN_TEST"] == "1"))
    func keychainRoundTrip() throws {
        let store = KeychainSecretStore(service: "Bismuth MCP test \(UUID().uuidString)")
        let account = "test/env/KEY"
        defer { try? store.remove(account) }
        #expect(store.value(for: account) == nil)
        try store.set("one", for: account)
        #expect(store.value(for: account) == "one")
        try store.set("two", for: account)
        #expect(store.value(for: account) == "two")
        try store.remove(account)
        #expect(store.value(for: account) == nil)
        try store.remove(account)
    }
}
