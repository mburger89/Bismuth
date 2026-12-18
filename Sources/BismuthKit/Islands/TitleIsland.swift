// Adapted from Alloy Sources/AlloyKit/Islands/TitleIsland.swift at c0b3276
import Foundation
import MetalUI

/// The island across the top: room for the traffic lights, the model picker and the load and serve status, then the
/// permission level and the model settings button. The serve Stop pill and the Full access and Sandbox off badges are never
/// truncated (layout priority); status text truncates first, then the model name. The spacer reserves the lights' cluster up
/// front and grows only for a wider reported one. Reads the model list and load state; never the log.
struct TitleIsland: Component, Equatable {
    let app: AppModel
    @Environment(\.titleBarInsets) var titleBarInsets

    nonisolated static func == (a: Self, b: Self) -> Bool { MainActor.assumeIsolated { a.app === b.app } }

    var content: some ElementGroup {
        let app = app
        let style = app.appearance
        let picker = Binding(get: { app.pickerOpen }, set: { app.pickerOpen = $0 })
        let settings = Binding(get: { app.settingsOpen }, set: { app.settingsOpen = $0 })
        let prompt = Binding(get: { app.limitPrompt }, set: { app.limitPrompt = $0 })
        let adding = Binding(get: { app.addingModels }, set: { app.addingModels = $0 })
        let model = app.currentModel
        HStack(spacing: Pixels(10)) {
            Spacer().frame(width: Pixels(Float(style.titleLightsSpacer(rightEdge: Double(titleBarInsets.left.value)))))
            Button {
                app.pickerOpen.toggle()   // opening it also re-reads the system's memory limits
                if app.pickerOpen { Task { await app.refreshModels() } }
            } label: {
                HStack(spacing: Pixels(6)) {
                    Text(verbatim: model?.displayName ?? "Choose a model").font(size: 13).lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 10))
                }
            }
            .buttonStyle(PillButtonStyle(style: style))
            .layoutPriority(1)   // status text (priority 0) shrinks first, then this
            .accessibilityIdentifier("model-picker")
            .popover(isPresented: picker, arrowEdge: .bottom) { ModelPickerView(app: app) }
            switch app.loadState {
            case .idle: Spacer(minLength: 0).frame(width: 0, height: 0)
            case .loading(let name):
                Text(verbatim: "Loading \(name)\u{2026}").font(size: 12).foregroundColor(.mutedInk).lineLimit(1)
                    .accessibilityIdentifier("load-state")
            case .failed(let message):
                // Two 11 pt lines fit the 38 pt island, so the engine's reason (the end of the message) stays readable;
                // the whole message is also the hover help.
                Text(verbatim: message).font(size: 11).foregroundColor(.errorInk).lineLimit(2)
                    .help(message)
                    .accessibilityIdentifier("load-error")
            }
            if let client = app.pickWaitingFor {
                Text(verbatim: "Waiting for \(client)\u{2026}").font(size: 12).foregroundColor(.mutedInk).lineLimit(1)
                    .accessibilityIdentifier("pick-waiting-for")
            }
            if let client = app.loadedForClient {
                Text(verbatim: "Loaded for \(client)").font(size: 12).foregroundColor(.mutedInk).lineLimit(1)
                    .accessibilityIdentifier("loaded-for")
            }
            Spacer()
            // While an API client's reply is generating: who, and the pill that ends it.
            if let host = app.serveHost, let client = host.generatingClient {
                Text(verbatim: "Serving \u{B7} \(client) is generating").font(size: 12).foregroundColor(.mutedInk).lineLimit(1)
                    .accessibilityIdentifier("serve.window.status")
                Button { host.stopCurrent() } label: { Text("Stop").font(size: 11).lineLimit(1) }
                    .buttonStyle(PillButtonStyle(style: style))
                    .layoutPriority(2)
                    .accessibilityIdentifier("serve.stop")
            }
            PermissionLevelMenu(app: app).layoutPriority(2)
            Button { app.settingsOpen.toggle() } label: {
                Image(systemName: "slider.horizontal.3").font(.system(size: 14)).padding(Pixels(4))
            }
            .buttonStyle(PillButtonStyle(style: style))
            .disabled(model == nil)
            .help("Model settings")
            .accessibilityLabel("Model settings")
            .accessibilityIdentifier("model-settings")
            .popover(isPresented: settings, arrowEdge: .bottom) {
                if let model { ModelSettingsView(app: app, model: model) }
            }
            Spacer().frame(width: Pixels(2))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
