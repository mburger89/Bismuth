import BismuthCore
import Foundation
import MetalUI

/// Settings › Models: the places Bismuth searches by itself, and the places the user added, each with what the last scan found.
/// Remove only forgets a place; files are never touched.
struct ModelsSettingsView: Component {
    let app: AppModel
    @State private var picking = false

    /// A GGUF model file, by extension.
    static let ggufType = ContentType("com.bismuth.gguf", filenameExtensions: ["gguf"], localizedDescription: "GGUF model")
    /// What both model importers (the picker's and this tab's) offer: GGUF files and folders.
    static let importTypes: [ContentType] = [ggufType, .folder]

    static let addHelp = "Add a model file or folder"
    static let removeHelp = "Take off this list"
    static let clearHelp = "Clear the read chats"

    /// A place that is gone, or could not be read, stands out from a count.
    static func statusInk(_ status: ModelLocationStatus?) -> Color {
        switch status {
        case .missing, .problem: .warnInk
        case .found, nil: .mutedInk
        }
    }

    static let footer = "Models stay where they are. Remove only takes a place off this list; it never deletes files."
    static let emptyAdded = "Nothing added yet."
    static let missingText = "Not found. The drive may be disconnected, or it was moved."

    static let keepChatsLabel = "Keep read chats on disk"
    static let keepChatsNote = "With GGUF models, going back to a chat can start faster. Uses up to 5 GB. "
        + keepChatsWarning
    /// Shown while the switch is on: turning it off deletes at once.
    static let keepChatsWarning = "Turning this off deletes what is kept."

    static func usageText(_ bytes: Int64) -> String { String(format: "Using %.1f GB", Double(bytes) / 1e9) }

    /// The status line of an added place; `nil` is "no scan yet".
    static func statusText(_ status: ModelLocationStatus?) -> String {
        switch status {
        case nil: return "Looking\u{2026}"
        case .missing: return missingText
        case .problem(let sentence): return sentence
        case .found(let models, let leftOut):
            var text = models == 1 ? "1 model" : "\(models) models"
            if leftOut > 0 { text += " \u{B7} " + (leftOut == 1 ? "1 other file left out" : "\(leftOut) other files left out") }
            return text
        }
    }

    /// The problems of the last add that no status line shows already.
    static func visibleProblems(_ problems: [String], locations: [ModelLocation], status: [String: ModelLocationStatus]) -> [String] {
        let inStatusLines = Set(locations.compactMap { location -> String? in
            if case .problem(let sentence)? = status[location.id] { AppModel.problemLine(for: location, sentence: sentence) } else { nil }
        })
        return problems.filter { !inStatusLines.contains($0) }
    }

    var content: some ElementGroup {
        let app = app
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let importing = Binding(get: { picking }, set: { picking = $0 })
        let keepChats = Binding(get: { app.keepReadChats }, set: { app.setKeepReadChats($0) })
        let locations = app.addedLocations
        let problems = Self.visibleProblems(app.addModelProblems, locations: locations, status: app.locationStatus)
        ScrollView {
            SettingsPage {
                SettingsHeader("Searched automatically")
                SettingsCard {
                    VStack(alignment: .leading, spacing: Pixels(4)) {
                        ForEach(app.builtInFolderLabels, id: \.self) { label in
                            Text(verbatim: label).font(size: 13).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    .padding(inset(0, 14))
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("models-builtin")
                }

                SettingsHeader("Added by you") {
                    IconButton(.add, help: Self.addHelp, id: "models-add") { picking = true }
                }
                SettingsCard {
                    if locations.isEmpty {
                        SettingsRow(title: Self.emptyAdded, help: Self.footer, titleInk: .mutedInk,
                                    titleID: "models-added-empty") { EmptyGroup() }
                    }
                    ForEach(Array(locations.enumerated()), id: \.offset) { index, location in
                        let status = app.locationStatus[location.id]
                        VStack(alignment: .leading, spacing: Pixels(0)) {
                            if index > 0 { SettingsRule() }
                            SettingsRow(title: PermissionsSettingsView.display(location.path, home: home),
                                        status: Self.statusText(status), help: Self.footer,
                                        statusInk: Self.statusInk(status), titleLines: 1,
                                        titleID: "models-location-\(index)", statusID: "models-status-\(index)") {
                                IconButton(.takeOff, help: Self.removeHelp, id: "models-remove-\(index)") {
                                    Task { await app.removeModelLocation(location) }
                                }
                            }
                        }
                    }
                }
                ForEach(Array(problems.enumerated()), id: \.offset) { index, problem in
                    Text(verbatim: problem).font(size: 12).foregroundColor(.errorInk)
                        .accessibilityIdentifier("models-problem-\(index)")
                }

                SettingsHeader("Read chats")
                SettingsCard {
                    SettingsRow(title: Self.keepChatsLabel, status: app.keepReadChats ? Self.keepChatsWarning : nil,
                                help: Self.keepChatsNote, statusID: "saved-chats-warning", isOn: keepChats,
                                id: "saved-chats-toggle")
                    SettingsRule()
                    SettingsRow(title: Self.usageText(app.savedChatsBytes), titleID: "saved-chats-usage") {
                        IconButton(.remove, help: Self.clearHelp, id: "saved-chats-clear") {
                            Task { await app.clearSavedChats() }
                        }
                    }
                }
            }
            .fileImporter(isPresented: importing, allowedContentTypes: Self.importTypes, allowsMultipleSelection: true) { result in
                guard case .success(let urls) = result, !urls.isEmpty else { return }
                Task { await app.addModels(urls) }
            }
            .fileDialogConfirmationLabel("Add")
            .onAppear { Task { await app.refreshSavedChatsBytes() } }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("settings.models")
    }

}
