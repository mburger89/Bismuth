@testable import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

@MainActor
@Suite struct ModelsSettingsViewTests {
    private func has(_ w: TestWindow, _ id: String) -> Bool { (try? w.element(identifier: id)) != nil }

    private func text(_ w: TestWindow, _ id: String) -> String? {
        guard let element = try? w.element(identifier: id) else { return nil }
        return element.value ?? element.label
    }

    private func settingsWindow(_ f: AppFixture) throws -> TestWindow {
        let w = try TestWindow(size: Size(width: Pixels(600), height: Pixels(1000))) {
            settingsWindowElement(SettingsWindowRoot(app: f.app, close: {}, gone: {}))
        }
        w.tick()
        w.tick()
        return w
    }

    private func openModelsTab(_ f: AppFixture) async throws -> TestWindow {
        let w = try settingsWindow(f)
        try await w.runUntil { has(w, "settings.tab.models") }
        try w.click(w.element(identifier: "settings.tab.models"))
        try await w.runUntil { has(w, "settings.models") }
        return w
    }

    // MARK: Status text

    @Test func statusTexts() {
        let text = ModelsSettingsView.statusText
        #expect(text(.found(models: 3, leftOut: 0)) == "3 models")
        #expect(text(.found(models: 1, leftOut: 0)) == "1 model")
        #expect(text(.found(models: 3, leftOut: 2)) == "3 models \u{B7} 2 other files left out")
        #expect(text(.found(models: 1, leftOut: 1)) == "1 model \u{B7} 1 other file left out")
        #expect(text(.missing) == "Not found. The drive may be disconnected, or it was moved.")
        #expect(text(.problem("No models in this folder.")) == "No models in this folder.")
        #expect(text(nil) == "Looking\u{2026}")
    }

    @Test func importerTypesHoldGGUFAndFolders() {
        let types = ModelsSettingsView.importTypes
        #expect(types.contains(.folder))
        #expect(types.count == 2)
        #expect(types.first?.identifier == "com.bismuth.gguf")
        #expect(types.last == .folder)
    }

    // MARK: Settings tab

    @Test func modelsTabIsFirstButNotTheDefault() async throws {
        try await withFixture(withModels: false) { f in
            let w = try settingsWindow(f)
            try await w.runUntil { has(w, "settings.tab.models") }
            let models = try w.element(identifier: "settings.tab.models")
            let permissions = try w.element(identifier: "settings.tab.permissions")
            #expect(models.frame.origin.x < permissions.frame.origin.x)
            #expect(has(w, "permission-level"), "Permissions is still the tab that opens")
            #expect(!has(w, "settings.models"))
        }
    }

    @Test func emptyState() async throws {
        try await withFixture(withModels: false) { f in
            let w = try await openModelsTab(f)
            #expect(text(w, "models-added-empty") == "Nothing added yet.")
            #expect((try w.element(identifier: "models-added-empty")).hint == ModelsSettingsView.footer)
            #expect(has(w, "models-builtin"))
            #expect(has(w, "models-add"))
            #expect(!has(w, "models-location-0"))
        }
    }

    @Test func listsAddedPlacesWithStatusAndHomeAsTilde() async throws {
        try await withFixture(withModels: false) { f in
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let a = ModelLocation(path: home + "/Models/one.gguf", kind: .file)
            let b = ModelLocation(path: "/Volumes/Drive/models", kind: .folder)
            let c = ModelLocation(path: "/tmp/empty", kind: .folder)
            f.app.addedLocations = [a, b, c]
            f.app.locationStatus = [a.id: .found(models: 1, leftOut: 0), b.id: .missing]
            let w = try await openModelsTab(f)
            #expect(text(w, "models-location-0") == "~/Models/one.gguf")
            #expect(text(w, "models-location-1") == "/Volumes/Drive/models")
            #expect(text(w, "models-status-0") == "1 model")
            #expect(text(w, "models-status-1") == ModelsSettingsView.missingText)
            #expect(text(w, "models-status-2") == "Looking\u{2026}")
            #expect(has(w, "models-remove-2"))
            #expect(!has(w, "models-added-empty"))
        }
    }

    @Test func showsProblemsFromTheLastAdd() async throws {
        try await withFixture(withModels: false) { f in
            f.app.addModelProblems = ["\u{201C}x\u{201D} isn\u{2019}t a GGUF file. For an MLX model, add its folder."]
            let w = try await openModelsTab(f)
            #expect(text(w, "models-problem-0") == f.app.addModelProblems[0])
        }
    }

    // MARK: Picker

    @Test func pickerHasAddButtonWithModelsAndWhenEmpty() async throws {
        for withModels in [true, false] {
            try await withFixture(withModels: withModels) { f in
                await f.app.refreshModels()
                #expect(f.app.models.isEmpty == !withModels)
                let w = try TestWindow(size: Size(width: Pixels(500), height: Pixels(500))) { VStack { ModelPickerView(app: f.app) } }
                w.tick()
                w.tick()
                #expect(has(w, "model-add"))
                #expect(!has(w, "model-add-problem-0"))
            }
        }
    }

    @Test func pickerAddClosesItAndStartsAdding() async throws {
        try await withFixture { f in
            f.app.pickerOpen = true
            let w = try TestWindow(size: Size(width: Pixels(500), height: Pixels(500))) { VStack { ModelPickerView(app: f.app) } }
            w.tick()
            w.tick()
            #expect(!f.app.addingModels)
            try w.click(w.element(identifier: "model-add"))
            #expect(!f.app.pickerOpen)
            #expect(f.app.addingModels)
        }
    }

    @Test func pickerHasAHeaderWithACloseButton() async throws {
        for withModels in [true, false] {
            try await withFixture(withModels: withModels) { f in
                await f.app.refreshModels()
                f.app.pickerOpen = true
                let w = try TestWindow(size: Size(width: Pixels(500), height: Pixels(500))) { VStack { ModelPickerView(app: f.app) } }
                w.tick()
                w.tick()
                #expect((try? w.element(label: "Models")) != nil)
                let close = try w.element(identifier: "model-picker-close")
                #expect(close.label == "Close models")
                let list = try w.element(identifier: "model-picker-list").frame
                #expect(list.maxX.value - close.frame.maxX.value <= 12, "at the right end")
                #expect(close.frame.minY.value - list.minY.value <= 8, "at the top, above the scrolling rows")
                try w.click(close)
                #expect(!f.app.pickerOpen)
            }
        }
    }

    @Test func pickerShowsProblemsAboveTheButton() async throws {
        try await withFixture { f in
            f.app.addModelProblems = ["First problem.", "Second problem."]
            let w = try TestWindow(size: Size(width: Pixels(500), height: Pixels(500))) { VStack { ModelPickerView(app: f.app) } }
            w.tick()
            w.tick()
            #expect(text(w, "model-add-problem-0") == "First problem.")
            #expect(text(w, "model-add-problem-1") == "Second problem.")
            let line = try w.element(identifier: "model-add-problem-1")
            let button = try w.element(identifier: "model-add")
            #expect(line.frame.origin.y < button.frame.origin.y)
        }
    }

    // MARK: Title island importer

    @Test func titleIslandWithImporterRendersBesideItsSheetAndPopovers() async throws {
        try await withFixture { f in
            f.app.addingModels = true
            let w = try TestWindow(size: Size(width: Pixels(1000), height: Pixels(120))) { VStack { TitleIsland(app: f.app) } }
            w.tick()
            w.tick()
            #expect(has(w, "model-picker"))
        }
    }
}
