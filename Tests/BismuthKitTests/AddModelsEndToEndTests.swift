import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// Adding places over the real catalog scan: temp folders only, no scan override.
@MainActor
@Suite struct AddModelsEndToEndTests {
    private let fm = FileManager.default

    private func has(_ w: TestWindow, _ id: String) -> Bool { (try? w.element(identifier: id)) != nil }

    /// A folder inside the fixture's root holding one chat GGUF named `name`.
    private func modelFolder(_ f: AppFixture, _ folder: String, name: String) throws -> URL {
        let dir = f.root.appendingPathComponent(folder, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try GGUFWriter.write(to: dir.appendingPathComponent("\(name).gguf"), name: name)
        return dir
    }

    /// The paths in the saved file, read back as a new launch would.
    private func savedPaths(_ f: AppFixture) async -> [String] {
        await ModelLocationStore(file: f.root.appendingPathComponent("data/model-locations.json")).load().map(\.path)
    }

    @Test func addedFolderIsFoundAndChosenLikeAnyModel() async throws {
        try await withFixture(withModels: false) { f in
            await f.app.start()
            let dir = try modelFolder(f, "mine", name: "Added Model")
            await f.app.addModels([dir])
            #expect(f.app.addModelProblems.isEmpty)
            let place = ModelLocation(path: dir.path, kind: .folder)
            #expect(f.app.locationStatus[place.id] == .found(models: 1, leftOut: 0))
            let model = try f.model("Added Model")
            #expect(model.source == .folder)
            await f.app.choose(model)
            #expect(f.app.currentModel?.id == model.id)
            #expect(f.app.loadedModelID == model.id)
        }
    }

    @Test func unsupportedMLXFolderSaysWhyInSettings() async throws {
        try await withFixture(withModels: false) { f in
            await f.app.start()
            let dir = f.root.appendingPathComponent("future", isDirectory: true)
            try MLXFolderWriter.write(to: dir)
            let config: [String: Any] = ["model_type": "future_arch", "num_hidden_layers": 4]
            try JSONSerialization.data(withJSONObject: config).write(to: dir.appendingPathComponent("config.json"))
            await f.app.addModels([dir])
            #expect(f.app.addedLocations.count == 1)
            let sentence = "This MLX model type isn\u{2019}t supported yet: future_arch."
            #expect(f.app.locationStatus[dir.path] == .problem(sentence))
            #expect(f.app.models.isEmpty)

            let w = try TestWindow(size: Size(width: Pixels(600), height: Pixels(1000))) {
                settingsWindowElement(SettingsWindowRoot(app: f.app, close: {}, gone: {}))
            }
            w.tick(); w.tick()
            try await w.runUntil { has(w, "settings.tab.models") }
            try w.click(w.element(identifier: "settings.tab.models"))
            try await w.runUntil { has(w, "models-status-0") }
            let element = try w.element(identifier: "models-status-0")
            #expect((element.value ?? element.label) == sentence)
        }
    }

    @Test func removingForgetsTheModelButKeepsTheFiles() async throws {
        try await withFixture(withModels: false) { f in
            await f.app.start()
            let dir = try modelFolder(f, "mine", name: "Added Model")
            await f.app.addModels([dir])
            _ = try f.model("Added Model")
            #expect(await savedPaths(f) == [dir.path])
            await f.app.removeModelLocation(ModelLocation(path: dir.path, kind: .folder))
            #expect(f.app.models.isEmpty)
            #expect(f.app.addedLocations.isEmpty)
            #expect(fm.fileExists(atPath: dir.appendingPathComponent("Added Model.gguf").path))
            #expect(await savedPaths(f).isEmpty)
        }
    }

    @Test func aPlaceThatGoesMissingComesBackWithTheSameModel() async throws {
        try await withFixture(withModels: false) { f in
            await f.app.start()
            let dir = try modelFolder(f, "drive", name: "Added Model")
            await f.app.addModels([dir])
            let id = try f.model("Added Model").id
            let away = f.root.appendingPathComponent("drive-away", isDirectory: true)
            try fm.moveItem(at: dir, to: away)
            await f.app.refreshModels()
            let place = ModelLocation(path: dir.path, kind: .folder)
            #expect(f.app.locationStatus[place.id] == .missing)
            #expect(f.app.addedLocations == [place])
            let offline = try #require(f.app.models.first { $0.id == id })
            #expect(offline.isOffline)
            try fm.moveItem(at: away, to: dir)
            await f.app.refreshModels()
            let back = try #require(f.app.models.first { $0.id == id })
            #expect(!back.isOffline)
            #expect(f.app.locationStatus[place.id] == .found(models: 1, leftOut: 0))
            #expect(f.app.models.count == 1)
        }
    }

    @Test func aLinkedFolderKeepsItsIdAndSettingsAcrossARelaunch() async throws {
        try await withFixture(withModels: false) { f in
            await f.app.start()
            let real = try modelFolder(f, "real", name: "Added Model")
            let link = f.root.appendingPathComponent("link", isDirectory: true)
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: real.path)
            await f.app.addModels([link])
            #expect(f.app.addedLocations.map(\.path) == [link.path])
            let model = try f.model("Added Model")
            var changed = f.app.modelSettings(for: model)
            changed.contextLength = 16_384
            f.app.updateSettings(changed, for: model)
            await f.app.flushSaves()

            let again = f.relaunch()
            await again.loadLocationsIfNeeded()
            await again.refreshModels()
            let reloaded = try #require(again.models.first { $0.id == model.id })
            #expect(again.models.count == 1)
            #expect(again.modelSettings(for: reloaded).contextLength == 16_384)
        }
    }

    @Test func anAddedModelIsListedByTheServerAndThePhone() async throws {
        try await withServer(selectModel: false) { f, _, path in
            await f.app.refreshModels()
            let dir = try modelFolder(f, "mine", name: "Added Model")
            await f.app.addModels([dir])
            let model = try f.model("Added Model")
            #expect(f.app.serveModels().contains { $0.entry.id == model.id })
            let client = try TestClient(path: path)
            _ = await client.hello()
            guard case .models(let models)? = await client.request(.models) else { Issue.record("no models"); return }
            #expect(models.rows.contains { $0.id == model.id && $0.name == "Added Model" })
        }
    }
}
