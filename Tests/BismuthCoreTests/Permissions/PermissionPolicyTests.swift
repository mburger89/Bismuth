import Foundation
import Testing
@testable import BismuthCore

@Suite struct PermissionPolicyTests {
    private let home = URL(fileURLWithPath: "/Users/test")
    private let shell = ToolSpec(name: "run_shell", description: "", parameters: .object([:]), isReadOnly: false, group: .shell)
    private let read = ToolSpec(name: "read_file", description: "", parameters: .object([:]), isReadOnly: true, group: .files)
    private let web = ToolSpec(name: "web_read", description: "", parameters: .object([:]), isReadOnly: true, group: .web)
    private let taint = "Asking because this reply read web content."

    private func settings(rules: [String: ToolRule] = [:], network: Bool = true, shellOn: Bool = true) -> PermissionSettings {
        var s = PermissionSettings.defaults(home: home)
        s.rules = rules
        s.scopes.network = network
        s.scopes.shell = shellOn
        return s
    }

    private func decide(_ spec: ToolSpec, _ s: PermissionSettings, _ level: PermissionLevel, tainted: Bool = false) -> Decision {
        PermissionPolicy.decide(spec, settings: s, level: level, tainted: tainted)
    }

    private let open = ToolSpec(name: "web_open", description: "", parameters: .object([:]), isReadOnly: true, group: .web,
                                choosesTarget: true)
    private let follow = ToolSpec(name: "web_follow", description: "", parameters: .object([:]), isReadOnly: true, group: .web)
    private let exfil = "Asking because this chat read web content and a local file."

    private func guarded(_ spec: ToolSpec, level: PermissionLevel = .trusted, tainted: Bool = true, local: Bool = true,
                         rules: [String: ToolRule] = [:]) -> Decision {
        PermissionPolicy.decide(spec, settings: settings(rules: rules), level: level, tainted: tainted, readLocalData: local)
    }

    @Test func exfilGuardAsksForOpenAfterWebAndFile() {
        #expect(guarded(open) == .ask(reason: exfil))
        #expect(guarded(open, rules: ["web_open": .always]) == .ask(reason: exfil))
        #expect(guarded(open, rules: ["web_open": .never]) == .deny(reason: "Blocked by your rule for web_open."))
    }

    @Test func exfilGuardNotWithoutLocalRead() {
        #expect(guarded(open, local: false) == .run)
    }

    @Test func followStillRuns() {
        #expect(guarded(follow) == .run)
    }

    @Test func fullAccessRuns() {
        #expect(guarded(open, level: .fullAccess) == .run)
        let local = PermissionPolicy.decide(open, settings: settings(), level: .fullAccess, tainted: true,
                                            readLocalData: true, opensLocalAddress: true)
        #expect(local == .run)
    }

    @Test func localAddressAsksEvenWithAlways() {
        let d = PermissionPolicy.decide(open, settings: settings(rules: ["web_open": .always]), level: .trusted,
                                        tainted: false, opensLocalAddress: true)
        #expect(d == .ask(reason: "Asking because this opens an address on your Mac or local network."))
    }

    @Test func aFollowedLinkIsNamed() throws {
        func named(_ address: String, _ reason: String? = "Why.") throws -> String {
            PermissionPolicy.naming(try #require(URL(string: address)), reason)
        }
        #expect(try named("http://192.168.1.1:8080/admin?a=1#x") == "Why. The link goes to 192.168.1.1:8080/admin?a=1")
        // The host comes first, whatever stands before it in the address.
        #expect(try named("https://example.com@evil.test/x", nil) == "The link goes to evil.test/x")
        #expect(try named("https://evil.test/" + String(repeating: "a", count: 500)).count < 200)
    }

    @Test func defaultsFollowGlobalConstraints() {
        let s = PermissionSettings.defaults(home: home)
        #expect(s.level == .askFirst && s.rules.isEmpty && s.searchEngine == .duckDuckGo)
        #expect(s.scopes == Scopes(readable: ["/Users/test"], writable: [], network: true, shell: true))
    }

    @Test func denyListHasEveryEntry() {
        let list = Scopes.denyList(home: home, dataDirectory: URL(fileURLWithPath: "/data/Bismuth"))
        let first: [String] = ["/Users/test/.ssh", "/Users/test/.gnupg", "/Users/test/.aws", "/Users/test/.config/gh",
                         "/Users/test/Library/Keychains", "/Users/test/Library/Cookies", "/Users/test/Library/Safari",
                         "/Users/test/Library/Messages", "/Users/test/Library/Mail", "/Users/test/.netrc", "/Users/test/.npmrc",
                         "/Users/test/.pypirc", "/Users/test/.git-credentials", "/Users/test/.docker",
                         "/Users/test/.kube", "/Users/test/.config/gcloud", "/Users/test/.password-store",
                         "/Users/test/.zsh_history", "/Users/test/.bash_history", "/Users/test/Library/Containers",
                         "/Users/test/Library/Group Containers", "/Users/test/Library/Accounts",
                         "/Users/test/Library/Application Support/Google/Chrome",
                         "/Users/test/Library/Application Support/Firefox",
                         "/Users/test/Library/Application Support/BraveSoftware",
                         "/Users/test/Library/Application Support/Microsoft Edge",
                         "/Users/test/Library/Application Support/Arc"]
        #expect(list == first + KeyFilesTests.added.map { "/Users/test/" + $0 } + ["/data/Bismuth"])
    }

    @Test func line1ChatOnlyDenies() {
        #expect(decide(read, settings(), .chatOnly) == .deny(reason: "Tools are off in this chat."))
    }

    @Test func line2NetworkOffDenies() {
        #expect(decide(web, settings(network: false), .fullAccess) == .deny(reason: "Network is off."))
    }

    @Test func line2ShellOffDenies() {
        #expect(decide(shell, settings(shellOn: false), .fullAccess) == .deny(reason: "Shell is off."))
    }

    @Test func line3NeverDenies() {
        #expect(decide(read, settings(rules: ["read_file": .never]), .trusted)
            == .deny(reason: "Blocked by your rule for read_file."))
    }

    @Test func line4FullAccessRuns() {
        #expect(decide(shell, settings(), .fullAccess) == .run)
    }

    @Test func line5TaintAsksForNonReadOnly() {
        #expect(decide(shell, settings(), .trusted, tainted: true) == .ask(reason: taint))
    }

    @Test func line6AlwaysRuns() {
        #expect(decide(shell, settings(rules: ["run_shell": .always]), .askFirst) == .run)
    }

    @Test func line7AskRuleAsks() {
        #expect(decide(read, settings(rules: ["read_file": .ask]), .trusted) == .ask(reason: nil))
    }

    @Test func line8AskFirstAsks() {
        #expect(decide(read, settings(), .askFirst) == .ask(reason: nil))
    }

    @Test func line9TrustedRunsReadOnlyAndAsksOtherwise() {
        #expect(decide(read, settings(), .trusted) == .run)
        #expect(decide(shell, settings(), .trusted) == .ask(reason: nil))
    }

    @Test func taintAsksEvenWithAlwaysRule() {
        #expect(decide(shell, settings(rules: ["run_shell": .always]), .trusted, tainted: true) == .ask(reason: taint))
    }

    @Test func taintDoesNotAskForReadOnly() {
        #expect(decide(web, settings(), .trusted, tainted: true) == .run)
    }

    @Test func fullAccessIgnoresTaint() {
        #expect(decide(shell, settings(), .fullAccess, tainted: true) == .run)
    }

    @Test func neverBeatsFullAccess() {
        #expect(decide(shell, settings(rules: ["run_shell": .never]), .fullAccess)
            == .deny(reason: "Blocked by your rule for run_shell."))
    }

    @Test func offeredToolsDropsWebWhenNetworkOff() {
        let offered = PermissionPolicy.offeredTools([shell, read, web], settings: settings(network: false), level: .askFirst)
        #expect(offered.map(\.name) == ["run_shell", "read_file"])
    }

    @Test func offeredToolsDropsShellWhenShellOffAndNeverRules() {
        let s = settings(rules: ["read_file": .never], shellOn: false)
        #expect(PermissionPolicy.offeredTools([shell, read, web], settings: s, level: .trusted).map(\.name) == ["web_read"])
    }

    @Test func chatOnlyOffersNothing() {
        #expect(PermissionPolicy.offeredTools([shell, read, web], settings: settings(), level: .chatOnly).isEmpty)
    }

    private func asked(_ spec: ToolSpec, level: PermissionLevel = .trusted, local: Bool = true, tainted: Bool = false,
                       rules: [String: ToolRule] = [:], quoted: Bool = false, composed: Bool = false, site: Bool = false,
                       once: Bool = false) -> Decision {
        PermissionPolicy.decide(spec, settings: settings(rules: rules), level: level, tainted: tainted, readLocalData: local,
                                quotedCall: quoted, composedAddress: composed, allowedSite: site, shellAllowedOnce: once)
    }

    @Test(arguments: [PermissionLevel.askFirst, .trusted]) func aQuotedCallAsksWhateverTheRule(level: PermissionLevel) {
        let ask = Decision.ask(reason: PermissionPolicy.quotedReason)
        #expect(asked(shell, level: level, local: false, rules: ["run_shell": .always], quoted: true) == ask)
        #expect(asked(shell, level: level, rules: ["run_shell": .ask], quoted: true, once: true) == ask)
        #expect(asked(shell, level: level, rules: ["run_shell": .never], quoted: true) == .deny(reason: "Blocked by your rule for run_shell."))
    }

    @Test func fullAccessNeverAsks() {
        #expect(asked(open, level: .fullAccess, tainted: true, quoted: true, composed: true) == .run)
        #expect(asked(shell, level: .fullAccess, rules: ["run_shell": .always], quoted: true) == .run)
    }

    @Test func aComposedAddressAsksAfterALocalRead() {
        let ask = Decision.ask(reason: PermissionPolicy.composedReason)
        #expect(asked(open, composed: true) == ask)
        #expect(asked(open, rules: ["web_open": .always], composed: true) == ask)
        #expect(asked(open, local: false, composed: true) == .run)
        #expect(asked(open) == .run)
    }

    @Test func anAllowedSiteIsNotAskedAgain() {
        #expect(asked(open, composed: true, site: true) == .run)
        #expect(asked(open, tainted: true, composed: true, site: true) == .run)
        #expect(asked(open, tainted: true) == .ask(reason: exfil))
    }

    @Test(arguments: [PermissionLevel.askFirst, .trusted]) func anAlwaysShellRuleAsksOnceAfterALocalRead(level: PermissionLevel) {
        let rules: [String: ToolRule] = ["run_shell": .always]
        #expect(asked(shell, level: level, rules: rules) == .ask(reason: PermissionPolicy.shellReason))
        #expect(asked(shell, level: level, rules: rules, once: true) == .run)
        #expect(asked(shell, level: level, local: false, rules: rules) == .run)
        #expect(asked(shell, level: level, tainted: true, rules: rules, once: true) == .ask(reason: taint))
    }

    @Test func aShellCommandWithoutARuleAsksAsBefore() {
        #expect(asked(shell) == .ask(reason: nil))
    }

    @Test func anOutsideContentServerAsksAfterALocalRead() {
        let origin = MCPOrigin(serverID: UUID(), server: "s", tool: "t", outsideContent: true, unsandboxed: false, readOnlyHint: nil)
        let safe = ToolSpec(name: "t", description: "", parameters: .object([:]), isReadOnly: true, group: .mcp, origin: origin)
        let ask = Decision.ask(reason: PermissionPolicy.outsideServerReason)
        #expect(asked(safe) == ask)
        #expect(asked(safe, rules: ["mcp:s/t": .always]) == ask)
        #expect(asked(safe, level: .askFirst, rules: ["mcp:s": .always]) == ask)
        #expect(asked(safe, local: false) == .run)
        var own = safe
        own.origin?.outsideContent = false
        #expect(asked(own) == .run)
    }
}
