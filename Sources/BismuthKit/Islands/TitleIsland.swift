// Adapted from Alloy Sources/AlloyKit/Islands/TitleIsland.swift at c0b3276
import BismuthCore
import BismuthWire
import Foundation
import MetalUI

/// The island across the top. Over the chat list: room for the traffic lights, then search and New chat, ending where the
/// list does. Over the chat: its title, the model picker and the load and serve status, the permission level and the model
/// settings button. Loading, a load error, serving with its Stop and the Full access and Sandbox off badges are never cut
/// for the others (layout priority): the title truncates first, then the model name. Where several of them crowd
/// it, the serving words shrink to "Serving" before the name does. The spacer reserves the lights' cluster up front and
/// grows only for a wider reported one. Reads the model list, the load state and the chat's title; never the log.
struct TitleIsland: Component, Equatable {
    let app: AppModel
    @Environment(\.titleBarInsets) var titleBarInsets

    nonisolated static func == (a: Self, b: Self) -> Bool { MainActor.assumeIsolated { a.app === b.app } }

    /// The drawing's "New chat" for a chat with nothing sent (the saved title of one is "New Chat").
    static func title(_ title: String?) -> String {
        guard let title, title != ChatRecord.title(from: []) else { return "New chat" }
        return title
    }

    /// A load error without the name the picker beside it shows, so the reason has the room.
    static func shownError(_ message: String, beside name: String?) -> String {
        guard let name, message.hasPrefix("Couldn't load \(name): ") else { return message }
        return "Couldn't load: " + message.dropFirst("Couldn't load \(name): ".count)
    }

    /// Whether the room beside the chat list is under the limit of the present states. All that is kept of the width.
    @State private var narrow = false


    @MainActor static var buildCount = 0
    @MainActor private static func noteBuild() { buildCount += 1 }

    private func servingStatus(_ text: String, words: String, help: String) -> some Element {
        Text(verbatim: text).font(size: 12).foregroundColor(.mutedInk).lineLimit(1)
            .help(help)
            .accessibilityLabel(words)
            .accessibilityIdentifier("serve.window.status")
    }

    var content: some ElementGroup {
        let _ = Self.noteBuild()
        let app = app
        let style = app.appearance
        // MetalUI writes `false` only to dismiss it.
        let picker = Binding(get: { app.pickerOpen }, set: { if $0 { app.pickerOpen = true } else { app.dismissPicker() } })
        let settings = Binding(get: { app.settingsOpen }, set: { app.settingsOpen = $0 })
        let prompt = Binding(get: { app.limitPrompt }, set: { app.limitPrompt = $0 })
        let adding = Binding(get: { app.addingModels }, set: { app.addingModels = $0 })
        let model = app.currentModel
        // An agent chat is named by its agent, and shows nothing of the local model: no load state and no settings.
        let agent = app.current?.agent
        // A load error takes the room it needs, but the name stays long enough to say which model failed.
        let failed = if agent == nil, case .failed = app.loadState { true } else { false }
        let nameRoom: Float = failed ? 80 : 0
        let lights = Float(style.titleLightsSpacer(rightEdge: Double(titleBarInsets.left.value)))
        let loading = if agent == nil, case .loading = app.loadState { true } else { false }
        let serving = app.serveHost?.generatingClient != nil
        let badged = !app.permissionSettings.scopes.sandbox
            || (agent == nil && (app.current?.permissionLevel ?? app.permissionSettings.level) == .fullAccess)
        // In a narrow island an error leaves no room for the badges' words, and nor do two of a load, a client's reply
        // and a badge; then those are pictures with their words as help.
        let lead = max(app.sidebarWidth, lights + 74)
        let limit: Float = loading && serving && badged ? 640 : 560
        let crowded = [loading, serving, badged].count(where: \.self) > 1
        let tight = narrow && (failed || crowded)
        let errorIsIcon = tight && failed && serving
        HStack(spacing: Pixels(tight ? 6 : 10)) {
            HStack(spacing: Pixels(6)) {
                Spacer().frame(width: Pixels(lights))
                Spacer(minLength: 0)
                IconButton(.search, id: "search-button", shortcut: KeyboardShortcut("f"), glyph: 12) { app.openSearch() }
                IconButton(.newChat, id: "new-chat", ink: Color(.textPrimary), shortcut: KeyboardShortcut("n")) { app.newChat() }
            }
            // A wide cluster of lights pushes the buttons past the list: 74 is the two buttons and their gaps.
            .frame(width: Pixels(lead))
            HStack(spacing: Pixels(10)) {
                Text(verbatim: Self.title(app.current?.shownTitle)).font(size: 13).lineLimit(1)
                    .accessibilityIdentifier("chat-title")
                if agent != nil {
                    Image(systemName: HelpIcon.leavesThisMac.symbol).font(.system(size: 13)).foregroundColor(.mutedInk)
                        .help(HelpIcon.leavesThisMac.words)
                        .accessibilityLabel(HelpIcon.leavesThisMac.words)
                        .accessibilityIdentifier("title-cloud")
                }
            }
            .padding(Edges(top: Pixels(0), right: Pixels(0), bottom: Pixels(0), left: Pixels(tight ? 0 : 14)))
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(-1)
            Button {
                app.pickerOpen.toggle()   // opening it also re-reads the system's memory limits
                if app.pickerOpen { Task { await app.refreshModels() } }
            } label: {
                HStack(spacing: Pixels(6)) {
                    Text(verbatim: agent?.shownTitle ?? model?.shownName ?? "Choose a model").font(size: 13).lineLimit(1)
                        .frame(minWidth: Pixels(nameRoom), alignment: .leading)
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 10))
                }
            }
            .buttonStyle(.plain)
            .cornerRadius(Pixels(7))   // the focus ring's
            .layoutPriority(1)   // the title shrinks first, then this
            .accessibilityIdentifier("model-picker")
            .popover(isPresented: picker, arrowEdge: .bottom) { ModelPickerView(app: app) }
            // What the local model is doing is nothing to an agent chat.
            if agent == nil {
                switch app.loadState {
                case .idle: Spacer(minLength: 0).frame(width: 0, height: 0)
                case .loading(let name) where tight:
                    let words = "Loading \(VisibleText.label(name))\u{2026}"
                    Image(systemName: "hourglass").font(.system(size: 13)).foregroundColor(.mutedInk)
                        .help(words)
                        .accessibilityLabel(words)
                        .accessibilityIdentifier("load-state")
                        .layoutPriority(2)
                case .loading(let name):
                    // The picker beside it names the model already; VoiceOver hears it here too.
                    let shown = VisibleText.label(name)
                    Text(verbatim: name == model?.displayName ? "Loading\u{2026}" : "Loading \(shown)\u{2026}")
                        .font(size: 12).foregroundColor(.mutedInk).lineLimit(1)
                        .accessibilityLabel("Loading \(shown)\u{2026}")
                        .accessibilityIdentifier("load-state")
                        .layoutPriority(2)
                case .failed(let raw) where errorIsIcon:
                    let message = VisibleText.label(raw)
                    Image(systemName: "exclamationmark.triangle").font(.system(size: 13)).foregroundColor(.errorInk)
                        .help(message)
                        .accessibilityLabel(message)
                        .accessibilityIdentifier("load-error")
                        .layoutPriority(2)
                case .failed(let raw):
                    let message = VisibleText.label(raw)
                    // Two 11 pt lines fit the 38 pt island, so the engine's reason (the end of the message) stays readable;
                    // the whole message is also the hover help.
                    Text(verbatim: Self.shownError(message, beside: model?.shownName))
                        .font(size: 11).foregroundColor(.errorInk).lineLimit(2)
                        .help(message)
                        .accessibilityLabel(message)
                        .accessibilityIdentifier("load-error")
                        .layoutPriority(2)
                }
                if let client = app.pickWaitingFor {
                    Text(verbatim: "Waiting for \(client)\u{2026}").font(size: 12).foregroundColor(.mutedInk).lineLimit(1)
                        .accessibilityIdentifier("pick-waiting-for")
                }
                if let client = app.loadedForClient {
                    Text(verbatim: "Loaded for \(client)").font(size: 12).foregroundColor(.mutedInk).lineLimit(1)
                        .accessibilityIdentifier("loaded-for")
                }
            }
            Spacer(minLength: 0).frame(maxWidth: Pixels(110))
            // While an API client's reply is generating: who, and the pill that ends it.
            if let host = app.serveHost, let client = host.generatingClient {
                let words = "Serving \u{B7} \(client) is generating"
                // The whole sentence, or one word of it: never a stump. Among other states it gives way to the model's name.
                ViewThatFits(in: .horizontal) {
                    servingStatus(words, words: words, help: errorIsIcon ? words : "")
                    servingStatus("Serving", words: words, help: words).fixedSize()
                }
                .layoutPriority(crowded ? 0.5 : 2)
                Button { host.stopCurrent() } label: { Text("Stop").font(size: 11).lineLimit(1) }
                    .buttonStyle(PillButtonStyle(style: style))
                    .cornerRadius(Pixels(Float(style.buttonCornerRadius)))
                    .layoutPriority(3)   // never cut: it is the way to end the reply
                    .accessibilityIdentifier("serve.stop")
            }
            PermissionLevelMenu(app: app, iconBadges: tight).layoutPriority(2)
            if agent == nil {
                VStack(spacing: Pixels(0)) {
                    IconButton(.modelSettings, id: "model-settings", isDisabled: model == nil) { app.settingsOpen.toggle() }
                }
                .popover(isPresented: settings, arrowEdge: .bottom) {
                    if let model { ModelSettingsView(app: app, model: model, onClose: { app.settingsOpen = false }) }
                }
            }
            Spacer().frame(width: Pixels(5))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: Bool.self, of: { $0.size.width.value - lead < limit }) { narrow = $0 }
        // The limit explanation is a real sheet; the picker and settings popovers hang from their own buttons.
        .sheet(item: prompt) { prompt in RaiseLimitSheet(app: app, prompt: prompt) }
        // "Add model\u{2026}" in the picker: GGUF files and folders. The picker closed first; it opens again once they are added.
        .fileImporter(isPresented: adding, allowedContentTypes: ModelsSettingsView.importTypes, allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result, !urls.isEmpty else { return }
            Task {
                await app.addModels(urls)
                app.pickerOpen = true
            }
        }
        .fileDialogConfirmationLabel("Add")
    }
}
