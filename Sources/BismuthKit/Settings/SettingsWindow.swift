// Adapted from Alloy Sources/AlloyKit/SettingsWindow.swift at c0b3276
import MetalUI

/// The tabs of the Settings window.
public enum SettingsTab: Hashable, Sendable { case models, permissions, mcp, serve, phone, appearance, updates }

/// The root of the Settings window: a title island over one content island holding a tab strip and the permissions, MCP servers, Serve or Appearance view, and an Esc shortcut that closes the window wherever the focus is.
public struct SettingsWindowRoot: Component {
    let app: AppModel
    let close: @MainActor () -> Void
    /// Runs when the window goes away (its `onDisappear`), so the opener forgets it.
    let gone: @MainActor () -> Void
    @State private var tab = SettingsTab.permissions

    init(app: AppModel, close: @escaping @MainActor () -> Void, gone: @escaping @MainActor () -> Void) {
        self.app = app; self.close = close; self.gone = gone
    }

    public var content: some ElementGroup {
        let app = app, close = close, gone = gone
        let selection = Binding(get: { tab }, set: { tab = $0 })
        let style = app.appearance
        let gutter = Pixels(Float(style.gutter))
        ZStack {
            VStack(spacing: Pixels(0)) {
                SettingsTitleIsland(style: style).equatable()
                VStack(spacing: Pixels(0)) {
                  VStack(spacing: Pixels(0)) {
                    TabStrip(selection: selection, tabs: ([
                        TabStripItem(id: SettingsTab.models, title: "Models", isClosable: false,
                                     accessibilityIdentifier: "settings.tab.models"),
                        TabStripItem(id: SettingsTab.permissions, title: "Permissions", isClosable: false,
                                     accessibilityIdentifier: "settings.tab.permissions"),
                        TabStripItem(id: SettingsTab.mcp, title: "MCP servers", isClosable: false,
                                     accessibilityIdentifier: "settings.tab.mcp"),
                        TabStripItem(id: SettingsTab.serve, title: "Serve", isClosable: false,
                                     accessibilityIdentifier: "settings.tab.serve"),
                        TabStripItem(id: SettingsTab.phone, title: "Phone", isClosable: false,
                                     accessibilityIdentifier: "settings.tab.phone"),
                        TabStripItem(id: SettingsTab.appearance, title: "Appearance", isClosable: false,
                                     accessibilityIdentifier: "settings.tab.appearance"),
                    ] + (app.updates == nil ? [] : [
                        // Last, and only when this build has an updater.
                        TabStripItem(id: SettingsTab.updates, title: "Updates", isClosable: false,
                                     accessibilityIdentifier: "settings.tab.updates"),
                    ])))
                    .stripBackground(.clear)
                    .selectedTabShape(.capsule)
                    .selectedTabFill(.color(.glassRim))
                    switch tab {
                    case .models: ModelsSettingsView(app: app)
                    case .permissions: PermissionsSettingsView(app: app)
                    case .mcp: MCPSettingsView(app: app)
                    case .serve: ServeSettingsView(app: app)
                    case .phone: PhoneSettingsView(app: app)
                    case .appearance: AppearanceSettingsView(app: app)
                    case .updates: if let updates = app.updates { UpdatesSection(model: updates) }
                    }
                  }
                  .frame(maxWidth: .infinity, maxHeight: .infinity)
                  .island(style: style, identifier: "island-settings")
                }
                .padding(Edges(top: Pixels(0), right: gutter, bottom: gutter, left: gutter))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .windowTitleBarMetrics(height: Pixels(Float(style.titleBandHeight)),
                                   controlsLeading: Pixels(Float(style.titleControlsLeading)))
            Button("Close Settings") { close() }
                .keyboardShortcut(.cancelAction)
                .frame(width: Pixels(0), height: Pixels(0))
                .opacity(0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(alignment: .center) { WindowBackdropView(style: style).equatable() }
        .onAppear { consumeRequestedTab() }
        .onChange(of: app.requestedSettingsTab) { _, _ in consumeRequestedTab() }
        .onDisappear { gone() }
    }

    /// Switches to the tab the app asked for (a notification's click) and clears the request.
    func consumeRequestedTab() {
        guard let requested = app.requestedSettingsTab else { return }
        tab = requested
        app.requestedSettingsTab = nil
    }
}

/// The Settings window's title island: room for the traffic lights, then "Settings", laid out as ``TitleIsland`` is.
struct SettingsTitleIsland: Component, Equatable {
    let style: AppearanceStyle
    @Environment(\.titleBarInsets) var titleBarInsets

    nonisolated static func == (a: Self, b: Self) -> Bool { a.style == b.style }

    var content: some ElementGroup {
        let style = style
        VStack(spacing: Pixels(0)) {
            HStack(spacing: Pixels(0)) {
                Spacer().frame(width: Pixels(Float(style.titleLightsSpacer(rightEdge: Double(titleBarInsets.left.value)))))
                Text("Settings").font(size: 13).accessibilityIdentifier("settings-title")
                Spacer()
            }
            .frame(maxWidth: .infinity)
            .frame(height: Pixels(Float(style.titleIslandHeight)))
            .island(style: style, identifier: "island-settings-title")
        }
        .padding(style.gutterInsets)
    }
}

/// The window's root as an element (a window's root is an element; a component is not one).
@MainActor
public func settingsWindowElement(_ root: SettingsWindowRoot) -> some Element {
    VStack(spacing: 0) { root }
}

/// Opens Settings as a window of its own (the app menu's "Settings…", ⌘,, and the sidebar's gear), one at a time: asking
/// again brings the open one to the front.
@MainActor
public final class SettingsWindowController {
    /// Opens a window with the given title, size, minimum size and root, shown through `settingsWindowElement`.
    public typealias Opener = @MainActor (_ title: String, _ size: Size<Pixels>, _ minSize: Size<Pixels>,
                                          _ root: SettingsWindowRoot) throws -> Window

    public static let windowSize = Size(width: Pixels(680), height: Pixels(720))
    public static let minimumSize = Size(width: Pixels(420), height: Pixels(360))

    private let opener: Opener
    /// The open Settings window, nil once it closed.
    public private(set) var window: Window?

    public init(opener: @escaping Opener) { self.opener = opener }

    public var isOpen: Bool { window != nil }

    /// Opens Settings for `app`, or fronts the window that is open.
    public func open(app: AppModel) {
        if let window {
            window.makeKeyAndOrderFront()
            return
        }
        Task { await app.reloadPermissions() }
        let box = WindowBox()
        let root = SettingsWindowRoot(app: app, close: { box.window?.close() }, gone: { [weak self] in self?.window = nil })
        guard let opened = try? opener("Settings", Self.windowSize, Self.minimumSize, root) else { return }
        box.window = opened
        window = opened
    }

    /// Closes the window if it is open (the main window's close takes Settings with it).
    public func close() {
        window?.close()
        window = nil
    }

    @MainActor private final class WindowBox { var window: Window? }
}
