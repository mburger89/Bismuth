import AppKit
import Carbon.OpenScripting
import Foundation
import ServiceManagement

/// Registers Bismuth to start at login. Tests use a fake; only `SMAppServiceLoginItem` touches the real login items.
public protocol LoginItemControlling: Sendable {
    func register() throws
    func unregister() throws
    var isRegistered: Bool { get }
    /// Registered, but the user still has to allow it in System Settings.
    var needsApproval: Bool { get }
}

public extension LoginItemControlling {
    var needsApproval: Bool { false }
}

/// `SMAppService.mainApp`: the app itself is the login item. A login start is recognised through `LaunchKind`.
public struct SMAppServiceLoginItem: LoginItemControlling {
    public init() {}

    private var service: SMAppService { SMAppService.mainApp }

    public func register() throws { try service.register() }

    public func unregister() throws { try service.unregister() }

    public var isRegistered: Bool { service.status == .enabled }

    public var needsApproval: Bool { service.status == .requiresApproval }
}

/// How this launch started: a normal start, the terminal client's `--headless`, or a login start (no window, Dock icon).
public enum LaunchKind {
    public enum Kind: Equatable, Sendable { case normal, headless, login }

    /// `--headless` and `--login` on the command line, or a launch Apple event that carries `keyAELaunchedAsLogInItem`.
    public static func current(arguments: [String], appleEvent: NSAppleEventDescriptor?) -> Kind {
        let flags = arguments.dropFirst()
        if flags.contains("--headless") { return .headless }
        if flags.contains("--login") { return .login }
        if let event = appleEvent,
           event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem) {
            return .login
        }
        return .normal
    }

    /// Whether the main window opens at launch. A login start opens none only when serving is on (the app then runs in the
    /// background for other apps); with serving off, a hand-added login item still shows its window.
    public static func opensWindow(_ kind: Kind, serving: Bool) -> Bool {
        switch kind {
        case .normal: true
        case .headless: false
        case .login: !serving
        }
    }
}
