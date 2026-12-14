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

    @Test func defaultsFollowGlobalConstraints() {
        let s = PermissionSettings.defaults(home: home)
        #expect(s.level == .askFirst && s.rules.isEmpty && s.searchEngine == .duckDuckGo)
        #expect(s.scopes == Scopes(readable: ["/Users/test"], writable: [], network: true, shell: true))
    }

    @Test func denyListHasEveryEntry() {
        let list = Scopes.denyList(home: home, dataDirectory: URL(fileURLWithPath: "/data/Bismuth"))
        #expect(list == ["/Users/test/.ssh", "/Users/test/.gnupg", "/Users/test/.aws", "/Users/test/.config/gh",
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
                         "/Users/test/Library/Application Support/Arc", "/data/Bismuth"])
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
}
