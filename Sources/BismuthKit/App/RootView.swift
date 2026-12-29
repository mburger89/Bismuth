import BismuthCore
import Foundation
import MetalUI

/// The window's one root: the title island over the sidebar and chat islands, on the window backdrop.
@MainActor
public func rootView(app: AppModel) -> some Element {
    VStack(spacing: 0) { RootView(app: app).equatable().windowRoot() }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
}

struct RootView: Component {
    let app: AppModel

    var content: some ElementGroup {
        let app = app
        let style = app.appearance
        let question = app.quitQuestion
        // Put away with no button is Cancel. A button's own action comes after this write, so this one waits a turn.
        let asking = Binding(get: { app.quitQuestion != nil }, set: { shown in
            if !shown { Task { @MainActor in app.answerQuit(false) } }
        })
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                TitleIsland(app: app).equatable()
                    .frame(maxWidth: .infinity)
                    .frame(height: Pixels(Float(style.titleIslandHeight)))
                    .island(style: style, identifier: "island.title")
            }
            .padding(style.gutterInsets)
            IslandRow(app: app).equatable()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(alignment: .center) { WindowBackdropView(style: style).equatable() }
        .windowTitleBarMetrics(height: Pixels(Float(style.titleBandHeight)),
                               controlsLeading: Pixels(Float(style.titleControlsLeading)))
        .alert(question ?? "", isPresented: asking) {
            Button("Quit Anyway", role: .destructive) { app.answerQuit(true) }
            Button("Cancel", role: .cancel) {}
        }
    }
}

/// The sidebar and the open chat as two islands split by a gutter-wide hidden divider.
struct IslandRow: Component {
    let app: AppModel

    var content: some ElementGroup {
        let app = app
        let style = app.appearance
        let gutter = Pixels(Float(style.gutter))
        HSplitView {
            SidebarView(app: app).equatable()
                .island(style: style, identifier: "island.sidebar")
                .onGeometryChange(for: Float.self, of: { $0.size.width.value }) { app.sidebarWidth = $0 }
                .frame(minWidth: Pixels(200), idealWidth: Pixels(320), maxWidth: Pixels(380))
            ChatPane(app: app).equatable()
                .island(style: style, identifier: "island.chat")
                .frame(minWidth: Pixels(420), maxWidth: .infinity)
        }
        .splitViewDivider(.hidden, thickness: CGFloat(style.gutter))
        .padding(Edges(top: Pixels(0), right: gutter, bottom: gutter, left: gutter))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The open chat. A new chat is a new session, so the column is rebuilt with it (fresh focus and scroll).
struct ChatPane: Component {
    let app: AppModel

    var content: some ElementGroup {
        let app = app
        // The release notes of a waiting update open over the chat. The overlay's ZStack exists only while the notes are open:
        // an always-present wrapper would add nodes to every keystroke's path (ComposerKeystrokeCostTests).
        if let updates = app.updates, updates.showingNotes {
            ZStack {
                VStack(spacing: 0) {
                    if let session = app.current {
                        ChatColumn(host: session, style: app.appearance).equatable().id(session.id.uuidString)
                    } else {
                        Spacer()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                UpdateNotesOverlay(model: updates)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 0) {
                if let session = app.current {
                    ChatColumn(host: session, style: app.appearance).equatable().id(session.id.uuidString)
                } else {
                    Spacer()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

// Identity is the whole value of these screen-level components (they read the models through observation).
extension RootView: Equatable {
    nonisolated static func == (a: Self, b: Self) -> Bool { MainActor.assumeIsolated { a.app === b.app } }
}

extension SidebarView: Equatable {
    nonisolated static func == (a: Self, b: Self) -> Bool { MainActor.assumeIsolated { a.app === b.app } }
}

extension IslandRow: Equatable {
    nonisolated static func == (a: Self, b: Self) -> Bool { MainActor.assumeIsolated { a.app === b.app } }
}

extension ChatPane: Equatable {
    nonisolated static func == (a: Self, b: Self) -> Bool { MainActor.assumeIsolated { a.app === b.app } }
}
