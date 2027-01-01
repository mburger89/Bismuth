@testable import BismuthCore
import Foundation
import Testing

@Suite struct MCPFoundMergeTests {
    private func stdio(_ command: String = "npx", _ args: [String] = ["-y", "browse"],
                       env: [String: MCPValue] = [:]) -> MCPTransport {
        .stdio(MCPStdio(command: command, arguments: args, environment: env))
    }

    private func candidate(_ app: MCPFoundApp, _ name: String, _ transport: MCPTransport,
                           scope: MCPFoundScope = .user, problem: String? = nil) -> MCPFoundCandidate {
        MCPFoundCandidate(key: MCPFoundKey(app: app, scope: scope, sourceName: name), transport: transport,
                          file: "/fake/\(app.rawValue).json", problem: problem)
    }

    private func browseEverywhere() -> [MCPFoundCandidate] {
        [MCPFoundApp.openCode, .vsCode, .cursor, .claudeDesktop, .claudeCode].map { candidate($0, "browse", stdio()) }
    }

    // MARK: Approved setup

    private func digest(_ transport: MCPTransport, id: UUID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!) -> String {
        MCPFoundMerge.digest(id: id, transport)
    }

    @Test func digestSeesEveryPartOfAProgram() {
        let base = MCPStdio(command: "npx", arguments: ["-y", "a"], environment: ["K": .plain("v")])
        var command = base, argument = base, value = base, reference = base, folder = base, moved = base
        command.command = "sh"
        argument.arguments = ["-y", "b"]
        value.environment["K"] = .plain("w")
        reference.environment["K"] = .plain("${NEW_NAME}")
        folder.workingDirectory = "/tmp"
        moved.arguments = ["-y"]
        moved.environment = ["a": .plain("K")]
        for changed in [command, argument, value, reference, folder, moved] {
            #expect(digest(.stdio(changed)) != digest(.stdio(base)))
        }
        let again = digest(.stdio(base))
        #expect(digest(.stdio(base)) == again)
        #expect(digest(.stdio(base), id: UUID()) != digest(.stdio(base)))
    }

    @Test func digestOfAnAddressLeavesHeaderValuesOut() {
        func http(_ headers: [String: MCPValue], url: String = "https://example.com/mcp") -> String {
            digest(.http(MCPHTTP(url: url, headers: headers)))
        }
        let base = http(["Authorization": .plain("Bearer ${TOKEN} one")])
        #expect(http(["Authorization": .plain("Bearer ${TOKEN} two")]) == base)
        #expect(http(["Authorization": .plain("Bearer ${OTHER} one")]) != base)
        #expect(http(["X-Key": .plain("Bearer ${TOKEN} one")]) != base)
        #expect(http(["Authorization": .plain("Bearer ${TOKEN} one")], url: "https://example.org/mcp") != base)
    }

    @Test func checkSwitchesOffOnlyWhatChanged() {
        let first = MCPFoundMerge.merge([candidate(.cursor, "a", stdio("a", [])), candidate(.cursor, "b", stdio("b", []))],
                                        own: [], entries: [])
        var entries = first.entries
        entries[0].enabled = true
        entries[0].safeTools = ["read"]
        // An entry from an earlier version has no digest: it stays on and gets one.
        #expect(MCPFoundMerge.checkApproved(first.servers, entries: &entries).isEmpty)
        #expect(entries[0].enabled && entries[0].approvedDigest != nil && entries[1].approvedDigest == nil)
        #expect(MCPFoundMerge.checkApproved(first.servers, entries: &entries).isEmpty)

        let second = MCPFoundMerge.merge([candidate(.cursor, "a", stdio("a", ["x"])), candidate(.cursor, "b", stdio("b", []))],
                                         own: [], entries: entries)
        entries = second.entries
        #expect(MCPFoundMerge.checkApproved(second.servers, entries: &entries) == [entries[0].id])
        #expect(!entries[0].enabled && entries[0].setupChanged && entries[0].safeTools.isEmpty)
        entries[0].setEnabled(true, shown: second.servers[0].transport)
        #expect(entries[0].enabled && !entries[0].setupChanged)
        #expect(MCPFoundMerge.checkApproved(second.servers, entries: &entries).isEmpty)
    }

    @Test func entryFromAnEarlierVersionDecodes() throws {
        let json = #"{"key":{"app":"cursor","scope":{"user":{}},"sourceName":"a"},"name":"a","enabled":true}"#
        let entry = try JSONDecoder().decode(MCPFoundEntry.self, from: Data(json.utf8))
        #expect(entry.enabled && entry.approvedDigest == nil && !entry.setupChanged)
    }

    @Test func sameServerInFiveAppsIsOne() {
        let merged = MCPFoundMerge.merge(browseEverywhere(), own: [], entries: [])
        #expect(merged.servers.count == 1)
        #expect(merged.servers[0].key.app == .claudeCode)
        #expect(merged.servers[0].sources.count == 5)
        #expect(merged.servers[0].sources.first?.app == .claudeCode)
        #expect(merged.entries.count == 1)
    }

    @Test func sameNameDifferentConnectionGetsSuffix() {
        let http = MCPTransport.http(MCPHTTP(url: "https://example.com/mcp"))
        let merged = MCPFoundMerge.merge([candidate(.claudeCode, "github", http),
                                          candidate(.codex, "github", stdio("gh-mcp", []))], own: [], entries: [])
        #expect(merged.servers.map(\.name) == ["github", "github-2"])
    }

    @Test func matchingOwnServerIsHidden() {
        let own = MCPServerConfig(name: "browse", transport: stdio(env: ["A": .plain("own")]))
        let merged = MCPFoundMerge.merge([candidate(.cursor, "browse", stdio(env: ["A": .plain("${A}")]))],
                                         own: [own], entries: [])
        #expect(merged.servers.isEmpty)
    }

    @Test func ownNameDifferentConnectionGetsSuffix() {
        let own = MCPServerConfig(name: "browse", transport: stdio("other", []))
        let merged = MCPFoundMerge.merge([candidate(.cursor, "browse", stdio())], own: [own], entries: [])
        #expect(merged.servers.map(\.name) == ["browse-2"])
    }

    @Test func newEntriesAreOffAndUnannounced() {
        let merged = MCPFoundMerge.merge(browseEverywhere(), own: [], entries: [])
        let entry = merged.entries[0]
        #expect(!entry.enabled && !entry.announced)
        #expect(entry.id == merged.servers[0].id && entry.name == "browse")
    }

    @Test func sharedServerSurvivesRemovalFromFollowedApp() {
        let all = browseEverywhere()
        let first = MCPFoundMerge.merge(all, own: [], entries: [])
        let rest = all.filter { $0.key.app != .claudeCode }
        let second = MCPFoundMerge.merge(rest, own: [], entries: first.entries)
        #expect(second.servers.count == 1)
        #expect(second.servers[0].id == first.servers[0].id)
        #expect(second.servers[0].name == first.servers[0].name)
        #expect(second.servers[0].key.app == .claudeDesktop)
        #expect(second.entries.count == 1)
    }

    @Test func assignedNameIsStable() {
        let first = MCPFoundMerge.merge([candidate(.claudeCode, "sketch", stdio("a", []))], own: [], entries: [])
        let own = MCPServerConfig(name: "sketch-2", transport: stdio("z", []))
        let second = MCPFoundMerge.merge([candidate(.claudeCode, "sketch", stdio("b", ["x"]))], own: [own],
                                         entries: first.entries)
        #expect(second.servers[0].name == "sketch")
        #expect(second.servers[0].id == first.servers[0].id)
        let settings = MCPSettings(servers: [own], found: second.entries)
        #expect(settings.takenNames.contains("sketch"))
        let fresh = MCPServerConfig.normalizedName("sketch", taken: settings.takenNames)
        #expect(fresh == "sketch-3")
    }

    @Test func unmatchedEntriesKept() {
        let first = MCPFoundMerge.merge([candidate(.claudeCode, "gone", stdio())], own: [], entries: [])
        let second = MCPFoundMerge.merge([], own: [], entries: first.entries)
        #expect(second.servers.isEmpty)
        #expect(second.entries == first.entries)
    }

    @Test func effectiveEnablesOnlyResolvedEnabledEntries() {
        let merged = MCPFoundMerge.merge([candidate(.cursor, "a", stdio("a", [])), candidate(.cursor, "b", stdio("b", [])),
                                          candidate(.cursor, "c", stdio("c", [])),
                                          candidate(.cursor, "d", stdio("d", []), problem: "Needs a value")],
                                         own: [], entries: [])
        var entries = merged.entries
        for index in entries.indices { entries[index].enabled = true }
        entries[1].enabled = false
        entries[0].sandbox = MCPSandbox(network: false)
        let ids = merged.servers.map(\.id)
        let resolved: [UUID: MCPTransport] = [ids[0]: stdio("a2", []), ids[1]: stdio("b", []), ids[3]: stdio("d", [])]
        let own = MCPServerConfig(name: "mine", transport: stdio())
        let settings = MCPSettings(servers: [own], found: entries)
        let effective = settings.effective(found: merged.servers, resolved: resolved)
        #expect(effective.servers.count == 4)
        #expect(effective.servers[0] == own)
        let byName = Dictionary(uniqueKeysWithValues: effective.servers.map { ($0.name, $0) })
        #expect(byName["a"]?.enabled == true && byName["a"]?.transport == stdio("a2", []))
        #expect(byName["a"]?.sandbox.network == false && byName["a"]?.id == ids[0])
        #expect(byName["b"]?.enabled == false)   // entry off
        #expect(byName["c"] == nil)              // nothing resolved: left out
        #expect(byName["d"]?.enabled == false)   // problem
        #expect(settings.servers.count == 1)     // original untouched
    }

    @Test func effectiveOffWhenFindInOtherAppsOff() {
        let merged = MCPFoundMerge.merge([candidate(.cursor, "a", stdio())], own: [], entries: [])
        var entries = merged.entries
        entries[0].enabled = true
        let settings = MCPSettings(found: entries, findInOtherApps: false)
        let effective = settings.effective(found: merged.servers, resolved: [merged.servers[0].id: stdio()])
        #expect(effective.servers.allSatisfy { !$0.enabled })
    }

    @Test func entrySettingsAreNotInheritedBySameNameDifferentConnection() {
        let first = MCPFoundMerge.merge([candidate(.claudeCode, "github", stdio("a", []))], own: [], entries: [])
        var entries = first.entries
        entries[0].enabled = true
        entries[0].safeTools = ["push"]
        let other = [candidate(.cursor, "github", stdio("b", []), scope: .project("/proj/x"))]
        let second = MCPFoundMerge.merge(other, own: [], entries: entries)
        #expect(second.servers.count == 1)
        #expect(second.servers[0].id != first.servers[0].id)
        let fresh = second.entries.first { $0.id == second.servers[0].id }
        #expect(fresh?.enabled == false && fresh?.safeTools.isEmpty == true && fresh?.name == "github-2")
        #expect(second.entries.contains { $0 == entries[0] })
        let back = MCPFoundMerge.merge([candidate(.claudeCode, "github", stdio("a", []))], own: [], entries: second.entries)
        #expect(back.servers[0].id == first.servers[0].id)
    }

    @Test func oldEntryWithoutSourcesDecodes() throws {
        let json = #"{"key":{"app":"cursor","scope":{"user":{}},"sourceName":"x"},"name":"x"}"#
        let entry = try JSONDecoder().decode(MCPFoundEntry.self, from: Data(json.utf8))
        #expect(entry.sources == [entry.key])
    }

    @Test func scopeEncodesStably() throws {
        for scope in [MCPFoundScope.user, .project("/Users/x/proj")] {
            let data = try JSONEncoder().encode(scope)
            #expect(try JSONDecoder().decode(MCPFoundScope.self, from: data) == scope)
        }
        #expect(String(decoding: try JSONEncoder().encode(MCPFoundScope.user), as: UTF8.self) == #"{"user":{}}"#)
        #expect(String(decoding: try JSONEncoder().encode(MCPFoundScope.project("/p")), as: UTF8.self)
            == #"{"project":"\/p"}"#)
    }

    // MARK: Final fix pass

    @Test func copiedFoundServerIsHiddenWhileTheCopyExists() {
        let first = MCPFoundMerge.merge([candidate(.cursor, "alpha", stdio("a", ["${P}"]))], own: [], entries: [])
        var entries = first.entries
        var copy = MCPServerConfig(name: "alpha", transport: stdio("a", ["8080"]))
        entries[0].copiedTo = copy.id
        let hidden = MCPFoundMerge.merge([candidate(.cursor, "alpha", stdio("a", ["${P}"]))], own: [copy], entries: entries)
        #expect(hidden.servers.isEmpty)
        #expect(hidden.entries.count == 1 && hidden.entries[0].copiedTo == copy.id)
        copy = MCPServerConfig(name: "other", transport: stdio())   // the copy is gone
        let back = MCPFoundMerge.merge([candidate(.cursor, "alpha", stdio("a", ["${P}"]))], own: [copy], entries: hidden.entries)
        #expect(back.servers.map(\.id) == [first.servers[0].id] && back.servers[0].name == "alpha")
        #expect(back.entries[0].copiedTo == nil)
    }

    @Test func visibleFoundServerNeverSharesAnOwnName() {
        let first = MCPFoundMerge.merge([candidate(.cursor, "alpha", stdio("a", []))], own: [], entries: [])
        let own = MCPServerConfig(name: "alpha", transport: stdio("z", []))
        let second = MCPFoundMerge.merge([candidate(.cursor, "alpha", stdio("a", []))], own: [own], entries: first.entries)
        #expect(second.servers.map(\.name) == ["alpha-2"])
        #expect(second.servers[0].id == first.servers[0].id)
        let third = MCPFoundMerge.merge([candidate(.cursor, "alpha", stdio("a", []))], own: [own], entries: second.entries)
        #expect(third.servers.map(\.name) == ["alpha-2"] && third.entries == second.entries)   // stable
        let gone = MCPFoundMerge.merge([candidate(.cursor, "alpha", stdio("a", []))], own: [], entries: third.entries)
        #expect(gone.servers.map(\.name) == ["alpha-2"])   // not flipped back
    }

    @Test func hiddenGroupGetsAnAnnouncedEntry() {
        let own = MCPServerConfig(name: "browse", transport: stdio())
        let merged = MCPFoundMerge.merge([candidate(.cursor, "browse", stdio())], own: [own], entries: [])
        #expect(merged.servers.isEmpty)
        #expect(merged.entries.count == 1 && merged.entries[0].announced && merged.entries[0].name == "browse")
        let after = MCPFoundMerge.merge([candidate(.cursor, "browse", stdio())], own: [], entries: merged.entries)
        #expect(after.servers.map(\.id) == [merged.entries[0].id] && after.entries[0].announced)
    }

    @Test func entryWithoutCopiedToDecodes() throws {
        let json = #"{"key":{"app":"cursor","scope":{"user":{}},"sourceName":"x"},"name":"x"}"#
        var entry = try JSONDecoder().decode(MCPFoundEntry.self, from: Data(json.utf8))
        #expect(entry.copiedTo == nil)
        entry.copiedTo = UUID()
        #expect(try JSONDecoder().decode(MCPFoundEntry.self, from: JSONEncoder().encode(entry)) == entry)
    }
}
