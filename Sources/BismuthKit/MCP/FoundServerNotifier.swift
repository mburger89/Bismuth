import BismuthCore
import Foundation
import UserNotifications

/// Whether Bismuth may post notifications: only from a real `.app`, never under XCTest or `swift run`
/// (UNUserNotificationCenter crashes outside a bundled app).
public enum FoundNotifyPolicy {
    public static func canNotify(bundleURL: URL, environment: [String: String]) -> Bool {
        guard bundleURL.pathExtension == "app" else { return false }
        if environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil { return false }
        return true
    }
}

public struct FoundAnnouncement: Equatable, Sendable {
    public var title: String
    public var body: String
    public var actions: [String]
    /// nil for a batch.
    public var serverID: UUID?

    public init(title: String, body: String, actions: [String], serverID: UUID?) {
        self.title = title
        self.body = body
        self.actions = actions
        self.serverID = serverID
    }
}

public enum FoundAnnouncementText {
    public static func make(_ servers: [MCPFoundServer]) -> FoundAnnouncement {
        guard servers.count == 1, let server = servers.first else {
            let names = servers.prefix(3).map(\.name).joined(separator: ", ")
            return FoundAnnouncement(title: "Found \(servers.count) MCP servers", body: names,
                                     actions: ["Review"], serverID: nil)
        }
        let body: String
        switch server.transport {
        case .stdio(let stdio):
            let program = stdio.command.split(separator: "/").last.map(String.init) ?? stdio.command
            body = "\(server.name) runs \(program) on this Mac"
        case .http(let http):
            // Never the raw address: it may carry a key in its query.
            if let host = URL(string: http.url)?.host, !host.isEmpty {
                body = "\(server.name) connects to \(host)"
            } else {
                body = "\(server.name) connects to a web address"
            }
        }
        // A project file's setup is not the person's own writing: it is looked at before it is switched on.
        let action = if case .project = server.key.scope { "Review" } else { "Enable" }
        return FoundAnnouncement(title: "Found an MCP server", body: body, actions: [action, "Not now"],
                                 serverID: server.id)
    }
}

@MainActor
public protocol NotificationPosting: AnyObject {
    func requestAuthorization() async -> Bool
    func post(_ a: FoundAnnouncement)
}

@MainActor
public final class FoundServerNotifier {
    public nonisolated static let defaultActionIdentifier = "com.apple.UNNotificationDefaultActionIdentifier"
    public nonisolated static let singleCategory = "bismuth.found.single"
    public nonisolated static let batchCategory = "bismuth.found.batch"
    public nonisolated static let projectCategory = "bismuth.found.project"
    public nonisolated static let enableAction = "bismuth.found.enable"
    public nonisolated static let laterAction = "bismuth.found.later"
    public nonisolated static let reviewAction = "bismuth.found.review"
    public nonisolated static let serverIDKey = "serverID"

    private let poster: NotificationPosting
    private let onEnable: (UUID) -> Void
    private let onOpenSettings: () -> Void
    private var authorization: Task<Bool, Never>?

    public init(poster: NotificationPosting, onEnable: @escaping (UUID) -> Void,
                onOpenSettings: @escaping () -> Void) {
        self.poster = poster
        self.onEnable = onEnable
        self.onOpenSettings = onOpenSettings
    }

    public func announce(_ servers: [MCPFoundServer]) async {
        guard !servers.isEmpty else { return }
        // One in-flight request, awaited by every concurrent announce: the system is asked at most once.
        if authorization == nil {
            let poster = poster
            authorization = Task { await poster.requestAuthorization() }
        }
        guard let granted = await authorization?.value, granted else { return }
        poster.post(FoundAnnouncementText.make(servers))
    }

    public func handle(actionIdentifier: String, userInfo: [AnyHashable: Any]) {
        switch actionIdentifier {
        case Self.enableAction:
            if let raw = userInfo[Self.serverIDKey] as? String, let id = UUID(uuidString: raw) { onEnable(id) }
        case Self.defaultActionIdentifier, Self.reviewAction:
            onOpenSettings()
        default:
            break
        }
    }
}

/// How the app hooks the notifier to the model: Enable switches the found server on (an Enable that arrives before
/// `mcp.json` has loaded is queued by the model and applied on top of the loaded settings); a body click or Review opens
/// Settings on the MCP tab.
public enum FoundNotificationWiring {
    @MainActor
    public static func makeNotifier(model: AppModel, poster: NotificationPosting) -> FoundServerNotifier {
        FoundServerNotifier(
            poster: poster,
            onEnable: { id in model.setFoundEnabled(id, true) },
            onOpenSettings: {
                model.requestedSettingsTab = .mcp
                model.openSettingsWindow?()
            })
    }
}

/// What the real poster needs from `UNUserNotificationCenter`; a seam so tests never touch the real center.
@MainActor
protocol NotificationCenterSeam: AnyObject {
    func setDelegate(_ delegate: UNUserNotificationCenterDelegate)
    func setCategories(_ categories: Set<UNNotificationCategory>)
    func requestAuthorization() async -> Bool
    func add(_ request: UNNotificationRequest)
}

@MainActor
private final class SystemNotificationCenter: NotificationCenterSeam {
    private var center: UNUserNotificationCenter { UNUserNotificationCenter.current() }
    func setDelegate(_ delegate: UNUserNotificationCenterDelegate) { center.delegate = delegate }
    func setCategories(_ categories: Set<UNNotificationCategory>) { center.setNotificationCategories(categories) }
    func requestAuthorization() async -> Bool {
        (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
    }
    func add(_ request: UNNotificationRequest) { center.add(request) }
}

/// The real poster. The center is only touched once `activate()`, `requestAuthorization()` or `post` runs, never at load.
@MainActor
public final class UserNotificationPoster: NSObject, NotificationPosting, UNUserNotificationCenterDelegate {
    private weak var notifier: FoundServerNotifier?
    private var registered = false
    private let center: NotificationCenterSeam

    public override convenience init() { self.init(center: SystemNotificationCenter()) }
    init(center: NotificationCenterSeam) {
        self.center = center
        super.init()
    }

    /// Set after the notifier exists; responses are routed to it.
    public func attach(_ notifier: FoundServerNotifier) { self.notifier = notifier }

    /// Becomes the center's delegate and registers the categories, without asking for authorization. Call it during launch:
    /// a click on a banner that launched the app (or one left from an earlier run) is delivered only to a delegate that is
    /// already set.
    public func activate() { register() }

    private func register() {
        guard !registered else { return }
        registered = true
        let single = UNNotificationCategory(
            identifier: FoundServerNotifier.singleCategory,
            actions: [UNNotificationAction(identifier: FoundServerNotifier.enableAction, title: "Enable", options: []),
                      UNNotificationAction(identifier: FoundServerNotifier.laterAction, title: "Not now", options: [])],
            intentIdentifiers: [], options: [])
        let batch = UNNotificationCategory(
            identifier: FoundServerNotifier.batchCategory,
            actions: [UNNotificationAction(identifier: FoundServerNotifier.reviewAction, title: "Review", options: [.foreground])],
            intentIdentifiers: [], options: [])
        let project = UNNotificationCategory(
            identifier: FoundServerNotifier.projectCategory,
            actions: [UNNotificationAction(identifier: FoundServerNotifier.reviewAction, title: "Review", options: [.foreground]),
                      UNNotificationAction(identifier: FoundServerNotifier.laterAction, title: "Not now", options: [])],
            intentIdentifiers: [], options: [])
        center.setCategories([single, batch, project])
        center.setDelegate(self)
    }

    public func requestAuthorization() async -> Bool {
        register()
        return await center.requestAuthorization()
    }

    public func post(_ a: FoundAnnouncement) {
        register()
        let content = UNMutableNotificationContent()
        content.title = a.title
        content.body = a.body
        content.categoryIdentifier = if a.serverID == nil {
            FoundServerNotifier.batchCategory
        } else if a.actions.first == "Review" {
            FoundServerNotifier.projectCategory
        } else {
            FoundServerNotifier.singleCategory
        }
        if let id = a.serverID { content.userInfo = [FoundServerNotifier.serverIDKey: id.uuidString] }
        center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    public nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                       willPresent notification: UNNotification,
                                       withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner])
    }

    public nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                       didReceive response: UNNotificationResponse,
                                       withCompletionHandler completionHandler: @escaping () -> Void) {
        let action = response.actionIdentifier
        let raw = response.notification.request.content.userInfo[FoundServerNotifier.serverIDKey] as? String
        nonisolated(unsafe) let done = completionHandler
        Task { @MainActor [weak self] in
            var info: [AnyHashable: Any] = [:]
            if let raw { info[FoundServerNotifier.serverIDKey] = raw }
            self?.notifier?.handle(actionIdentifier: action, userInfo: info)
            done()
        }
    }
}
