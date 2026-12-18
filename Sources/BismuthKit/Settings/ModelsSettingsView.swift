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

    static let footer = "Models stay where they are. Remove only takes a place off this list; it never deletes files."
    static let emptyAdded = "Nothing added yet."
    static let missingText = "Not found. The drive may be disconnected, or it was moved."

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
        let locations = app.addedLocations
        let problems = Self.visibleProblems(app.addModelProblems, locations: locations, status: app.locationStatus)
        ScrollView {
            VStack(alignment: .leading, spacing: Pixels(14)) {
                header("Searched automatically")
                VStack(alignment: .leading, spacing: Pixels(2)) {
                    ForEach(app.builtInFolderLabels, id: \.self) { label in
                        Text(verbatim: label).font(size: 13).lineLimit(1)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("models-builtin")

                header("Added by you")
                HStack(spacing: Pixels(8)) {
                    Spacer()
                    Button("Add\u{2026}") { picking = true }
                        .accessibilityIdentifier("models-add")
                }
                if locations.isEmpty {
                    Text(verbatim: Self.emptyAdded).font(size: 12).foregroundColor(.mutedInk)
                        .accessibilityIdentifier("models-added-empty")
                }
                ForEach(Array(locations.enumerated()), id: \.offset) { index, location in
                    VStack(alignment: .leading, spacing: Pixels(2)) {
                        HStack(spacing: Pixels(8)) {
                            Text(verbatim: PermissionsSettingsView.display(location.path, home: home)).font(size: 13).lineLimit(1)
                                .accessibilityIdentifier("models-location-\(index)")
                            Spacer()
                            Button("Remove") { Task { await app.removeModelLocation(location) } }
                                .accessibilityIdentifier("models-remove-\(index)")
                        }
                        Text(verbatim: Self.statusText(app.locationStatus[location.id])).font(size: 11).foregroundColor(.mutedInk)
                            .accessibilityIdentifier("models-status-\(index)")
                    }
                }
                ForEach(Array(problems.enumerated()), id: \.offset) { index, problem in
                    Text(verbatim: problem).font(size: 12).foregroundColor(.errorInk)
                        .accessibilityIdentifier("models-problem-\(index)")
                }
                Text(verbatim: Self.footer).font(size: 11).foregroundColor(.mutedInk)
                    .accessibilityIdentifier("models-footer")
            }
            .padding(Pixels(16))
            .frame(maxWidth: .infinity, alignment: .leading)
            .fileImporter(isPresented: importing, allowedContentTypes: Self.importTypes, allowsMultipleSelection: true) { result in
                guard case .success(let urls) = result, !urls.isEmpty else { return }
                Task { await app.addModels(urls) }
            }
            .fileDialogConfirmationLabel("Add")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("settings.models")
    }

    @ElementBuilder
    private func header(_ title: String) -> some ElementGroup {
        Text(verbatim: title).font(size: 14).padding(Edges(top: Pixels(6), right: Pixels(0), bottom: Pixels(0), left: Pixels(0)))
    }
}
