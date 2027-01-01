import BismuthCore
@testable import BismuthKit
import Foundation
import Testing
import UserNotifications

@MainActor
private final class FakePoster: NotificationPosting {
    var authorizationRequests = 0
    var grant = true
    var posted: [FoundAnnouncement] = []
    func requestAuthorization() async -> Bool {
        authorizationRequests += 1
        try? await Task.sleep(for: .milliseconds(20))
        return grant
    }
    func post(_ a: FoundAnnouncement) { posted.append(a) }
}

private func server(_ name: String, _ transport: MCPTransport, id: UUID = UUID()) -> MCPFoundServer {
    let key = MCPFoundKey(app: .cursor, scope: .user, sourceName: name)
    return MCPFoundServer(id: id, name: name, key: key, sources: [key], transport: transport)
}

private func local(_ name: String, command: String = "comfy-mcp") -> MCPFoundServer {
    server(name, .stdio(MCPStdio(command: command)))
}

private func remote(_ name: String, url: String) -> MCPFoundServer {
    server(name, .http(MCPHTTP(url: url)))
}

@MainActor @Suite struct FoundServerNotifierTests {
    @Test func addressWithoutAHostIsNeverShown() {
        for url in ["${BASE}/mcp?api_key=secretvalue", "not a url?token=secretvalue", "/mcp?key=secretvalue"] {
            let a = FoundAnnouncementText.make([remote("web", url: url)])
            #expect(a.body == "web connects to a web address", "\(url)")
            #expect(!a.body.contains("secretvalue"))
        }
    }

    @Test func singleTextLocal() {
        let s = local("comfy-mcp", command: "/opt/bin/comfy-mcp")
        let a = FoundAnnouncementText.make([s])
        #expect(a.title == "Found an MCP server")
        #expect(a.body == "comfy-mcp runs comfy-mcp on this Mac")
        #expect(a.actions == ["Enable", "Not now"])
        #expect(a.serverID == s.id)
    }

    @Test func serverFromAProjectFileOffersReview() async {
        let key = MCPFoundKey(app: .claudeCode, scope: .project("/fake/proj"), sourceName: "tool")
        let found = MCPFoundServer(id: UUID(), name: "tool", key: key, sources: [key],
                                   transport: .stdio(MCPStdio(command: "npx")))
        let a = FoundAnnouncementText.make([found])
        #expect(a.actions == ["Review", "Not now"])
        #expect(a.serverID == found.id)
        let center = FakeCenter()
        let poster = UserNotificationPoster(center: center)
        poster.post(a)
        poster.post(FoundAnnouncementText.make([local("mine")]))
        #expect(center.posted == [FoundServerNotifier.projectCategory, FoundServerNotifier.singleCategory])
    }

    @Test func singleTextRemote() {
        let a = FoundAnnouncementText.make([remote("github", url: "https://api.githubcopilot.com/mcp/")])
        #expect(a.body == "github connects to api.githubcopilot.com")
    }

    @Test func batchText() {
        let servers = (0..<6).map { local("s\($0)") }
        let a = FoundAnnouncementText.make(servers)
        #expect(a.title == "Found 6 MCP servers")
        #expect(a.actions == ["Review"])
        #expect(a.serverID == nil)
    }

    @Test func authorizationAskedOnFirstAnnounceOnly() async {
        let poster = FakePoster()
        let n = FoundServerNotifier(poster: poster, onEnable: { _ in }, onOpenSettings: {})
        #expect(poster.authorizationRequests == 0)
        await n.announce([local("a")])
        await n.announce([local("b")])
        #expect(poster.authorizationRequests == 1)
        #expect(poster.posted.count == 2)
    }

    @Test(arguments: [2, 10]) func concurrentAnnouncesAskOnce(count: Int) async {
        let poster = FakePoster()
        let n = FoundServerNotifier(poster: poster, onEnable: { _ in }, onOpenSettings: {})
        let tasks = (0..<count).map { i in Task { @MainActor in await n.announce([local("s\(i)")]) } }
        for t in tasks { await t.value }
        #expect(poster.authorizationRequests == 1)
        #expect(poster.posted.count == count)
    }

    @Test func deniedPostsNothing() async {
        let poster = FakePoster()
        poster.grant = false
        let n = FoundServerNotifier(poster: poster, onEnable: { _ in }, onOpenSettings: {})
        await n.announce([local("a")])
        #expect(poster.posted.isEmpty)
    }

    @Test func enableActionCallsOnEnable() {
        let id = UUID()
        var enabled: [UUID] = []
        var opened = 0
        let n = FoundServerNotifier(poster: FakePoster(), onEnable: { enabled.append($0) }, onOpenSettings: { opened += 1 })
        n.handle(actionIdentifier: "bismuth.found.enable", userInfo: ["serverID": id.uuidString])
        #expect(enabled == [id])
        #expect(opened == 0)
    }

    @Test func laterActionDoesNothing() {
        var enabled = 0
        var opened = 0
        let n = FoundServerNotifier(poster: FakePoster(), onEnable: { _ in enabled += 1 }, onOpenSettings: { opened += 1 })
        n.handle(actionIdentifier: "bismuth.found.later", userInfo: ["serverID": UUID().uuidString])
        #expect(enabled == 0 && opened == 0)
    }

    @Test func bodyClickOpensSettings() {
        var enabled = 0
        var opened = 0
        let n = FoundServerNotifier(poster: FakePoster(), onEnable: { _ in enabled += 1 }, onOpenSettings: { opened += 1 })
        n.handle(actionIdentifier: FoundServerNotifier.defaultActionIdentifier, userInfo: [:])
        n.handle(actionIdentifier: "bismuth.found.review", userInfo: [:])
        #expect(opened == 2 && enabled == 0)
    }

    @Test func policyRefusesXCTestAndNonApp() {
        let app = URL(fileURLWithPath: "/Applications/Bismuth.app")
        #expect(FoundNotifyPolicy.canNotify(bundleURL: app, environment: [:]))
        #expect(!FoundNotifyPolicy.canNotify(bundleURL: URL(fileURLWithPath: "/tmp/.build/debug"), environment: [:]))
        #expect(!FoundNotifyPolicy.canNotify(bundleURL: app, environment: ["XCTestConfigurationFilePath": "/x"]))
        #expect(!FoundNotifyPolicy.canNotify(bundleURL: app, environment: ["XCTestBundlePath": "/x"]))
    }
}

@MainActor
private final class FakeCenter: NotificationCenterSeam {
    var delegateSet = 0, categories = 0, authorizations = 0, added = 0
    var posted: [String] = []
    func setDelegate(_ delegate: UNUserNotificationCenterDelegate) { delegateSet += 1 }
    func setCategories(_ categories: Set<UNNotificationCategory>) { self.categories = categories.count }
    func requestAuthorization() async -> Bool { authorizations += 1; return true }
    func add(_ request: UNNotificationRequest) {
        added += 1
        posted.append(request.content.categoryIdentifier)
    }
}

@MainActor
@Suite struct UserNotificationPosterTests {
    @Test func activateSetsDelegateAndCategoriesWithoutAuthorization() async {
        let center = FakeCenter()
        let poster = UserNotificationPoster(center: center)
        #expect(center.delegateSet == 0)   // nothing at creation
        poster.activate()
        poster.activate()
        #expect(center.delegateSet == 1)
        #expect(center.categories == 3)
        #expect(center.authorizations == 0)
        #expect(center.added == 0)
    }
}
