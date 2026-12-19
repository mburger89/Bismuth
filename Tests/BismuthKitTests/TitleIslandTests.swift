import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

extension ProcessSuites {
    @MainActor
    @Suite(.serialized) struct TitleIslandTests {
        private func window(_ app: AppModel, _ width: Float = 1100, _ height: Float = 750,
                            options: HeadlessPlatformWindow.Options? = nil) throws -> TestWindow {
            let size = Size(width: Pixels(width), height: Pixels(height))
            let window = try options.map { try TestWindow(size: size, options: $0) { rootView(app: app) } }
                ?? TestWindow(size: size) { rootView(app: app) }
            window.tick()
            window.tick()
            return window
        }

        private func frame(_ w: TestWindow, _ id: String) throws -> Bounds<Pixels> { try w.element(identifier: id).frame }

        private func has(_ w: TestWindow, _ id: String) -> Bool { (try? w.element(identifier: id)) != nil }

        private func inside(_ inner: Bounds<Pixels>, _ outer: Bounds<Pixels>) -> Bool {
            inner.minX.value >= outer.minX.value - 0.5 && inner.maxX.value <= outer.maxX.value + 0.5
                && inner.minY.value >= outer.minY.value - 0.5 && inner.maxY.value <= outer.maxY.value + 0.5
        }

        @Test func titleIslandHoldsTheTopBar() async throws {
            try await withFixture { f in
                await f.app.refreshModels()
                await f.app.select(model: try f.model(AppFixture.small))
                let w = try window(f.app)
                try await w.runUntil { has(w, "permission-level") && has(w, "model-settings") }
                let title = try frame(w, "island.title")
                for id in ["model-picker", "permission-level", "model-settings"] {
                    #expect(inside(try frame(w, id), title), "\(id) inside the title island")
                }
                // No permission row under the island: the menu is above the chat island.
                #expect(try frame(w, "permission-level").maxY.value <= title.maxY.value)
                #expect(abs((title.maxY.value - title.minY.value) - 38) < 0.5)
            }
        }

        @Test func titleIslandAtMinimumWidthKeepsSafetyControlsVisible() async throws {
            try await withFixture(script: ["tokens": (0..<200).map { $0 % 2 == 0 ? "x" : "y" }, "delayMs": 20], withModels: false) { f in
                let longName = String(repeating: "L", count: 60)
                try GGUFWriter.write(to: f.modelsDirectory.appendingPathComponent("\(longName).gguf"), name: longName)
                await f.app.refreshModels()
                await f.app.select(model: try f.model(longName))
                let host = ServeHost(app: f.app, port: 0, requiredKey: nil)
                let port = try await host.start()
                f.app.serveHost = host
                defer { host.stop(); f.app.serveHost = nil }
                f.app.updatePermissions { $0.level = .fullAccess; $0.scopes.sandbox = false }
                let w = try window(f.app, 700, 450)
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("POST", "/v1/responses", port: port, body: #"{"model":"\#(longName)","stream":true,"input":"hi"}"#))
                _ = try #require(await c.read(until: "response.output_text.delta"))
                try await w.runUntil { has(w, "serve.stop") && has(w, "full-access-badge") && has(w, "sandbox.off") }
                let title = try frame(w, "island.title")
                let safety = try ["full-access-badge", "sandbox.off", "serve.stop"].map { id -> Bounds<Pixels> in
                    let box = try frame(w, id)
                    #expect(box.maxX.value - box.minX.value > 8, "\(id) has width")
                    #expect(inside(box, title), "\(id) inside the title island")
                    return box
                }
                let picker = try frame(w, "model-picker")
                for box in safety { #expect(picker.maxX.value <= box.minX.value + 0.5 || picker.minX.value >= box.maxX.value - 0.5, "picker overlaps") }
                // The Stop pill's text is whole.
                #expect(try w.element(identifier: "serve.stop").frame.maxX.value - w.element(identifier: "serve.stop").frame.minX.value >= 40)
            }
        }

        @Test func loadErrorKeepsItsReasonReadable() async throws {
            try await withFixture(withModels: false) { f in
                let longName = String(repeating: "M", count: 60)
                try GGUFWriter.write(to: f.modelsDirectory.appendingPathComponent("\(longName).gguf"), name: longName)
                let bad = AppModel(engine: EngineClient(executable: URL(fileURLWithPath: "/nonexistent/bismuth-engine")),
                                   catalog: f.catalog, chats: f.chats, settings: f.settings, budget: AppFixture.budget,
                                   permissions: f.permissions, dataDirectory: f.scratchData(), secrets: f.secrets)
                await bad.refreshModels()
                await bad.select(model: try #require(bad.models.first { $0.displayName == longName }))
                guard case .failed(let message) = bad.loadState else {
                    Issue.record("expected .failed, got \(bad.loadState)")
                    return
                }
                #expect(message.count >= 100, "a long error: \(message.count) characters")
                let w = try window(bad)
                try await w.runUntil { has(w, "load-error") }
                let error = try w.element(identifier: "load-error")
                #expect(error.hint == message, "hover help carries the whole message")
                #expect(error.value == message)
                // Two lines of 11 pt, inside the 38 pt island.
                let box = error.frame
                #expect(box.maxY.value - box.minY.value > 13, "wraps to a second line instead of cutting the reason")
                #expect(inside(box, try frame(w, "island.title")))
            }
        }

        @Test func statusTextShrinksBeforeTheModelName() async throws {
            try await withFixture { f in
                await f.app.refreshModels()
                await f.app.select(model: try f.model(AppFixture.small))
                let w = try window(f.app, 700, 450)
                try await w.runUntil { has(w, "model-picker") && has(w, "permission-level") }
                let before = try frame(w, "model-picker")
                f.app.loadedForClient = String(repeating: "client", count: 20)
                try await w.runUntil { has(w, "loaded-for") }
                for _ in 0..<3 { w.tick() }
                let picker = try frame(w, "model-picker"), status = try frame(w, "loaded-for")
                #expect(abs((picker.maxX.value - picker.minX.value) - (before.maxX.value - before.minX.value)) < 0.5,
                        "the picker keeps its width while the status shrinks")
                #expect(status.maxX.value - status.minX.value < 120 * 7, "the 120-character status is cut")
                #expect(inside(try frame(w, "permission-level"), try frame(w, "island.title")))
            }
        }

        @Test func titleIslandFollowsTheTitleBarInsets() async throws {
            try await withFixture(withModels: false) { f in
                let style = f.app.appearance
                let reserve: Float = 80   // titleControlsLeading 20 + lights 60
                // Full screen: no lights, the inset is 0.
                let flat = HeadlessPlatformWindow.Options(hiddenTitleBarInsets: Edges(top: Pixels(0), right: Pixels(0), bottom: Pixels(0), left: Pixels(0)))
                let w = try window(f.app, options: flat)
                w.window.windowStyle = .hiddenTitleBar
                for _ in 0..<4 { w.tick() }
                let title = try frame(w, "island.title")
                let picker = try frame(w, "model-picker")
                let full: Float = 82   // default style: (6 + 14) + 60 + 8 - 6
                #expect(style.titleLightsSpacer(rightEdge: 0) == 82)
                // Spacer then 10 pt of spacing, from the island's left edge.
                #expect(abs(picker.minX.value - (title.minX.value + full + 10)) < 1.5, "picker at \(picker.minX.value)")
                // Normal lights inset (the reserve): the picker starts after the lights.
                let normal = HeadlessPlatformWindow.Options(hiddenTitleBarInsets: Edges(top: Pixels(32), right: Pixels(0), bottom: Pixels(0), left: Pixels(reserve)))
                let w2 = try window(f.app, options: normal)
                w2.window.windowStyle = .hiddenTitleBar
                for _ in 0..<4 { w2.tick() }
                let picker2 = try frame(w2, "model-picker")
                #expect(picker2.minX.value >= 80 - 0.5)
                // A wider cluster pushes it further.
                w2.platformWindow.titleBarInsets = Edges(top: Pixels(32), right: Pixels(0), bottom: Pixels(0), left: Pixels(reserve + 20))
                w2.window.setNeedsRedraw(); w2.tick()
                #expect(try frame(w2, "model-picker").minX.value >= picker2.minX.value + 19.5)
            }
        }

        @Test func islandsAreSplitByAGutter() async throws {
            try await withFixture(withModels: false) { f in
                let w = try window(f.app)
                let sidebar = try frame(w, "island.sidebar"), chat = try frame(w, "island.chat"), title = try frame(w, "island.title")
                #expect(abs(sidebar.minX.value - 6) < 0.5)
                #expect(abs(chat.minX.value - sidebar.maxX.value - 6) < 1.0)
                #expect(abs(chat.maxX.value - (1100 - 6)) < 0.5)
                #expect(abs(sidebar.maxY.value - (750 - 6)) < 0.5)
                #expect(abs(chat.maxY.value - (750 - 6)) < 0.5)
                #expect(abs(title.minY.value - 6) < 0.5)
                #expect(abs(sidebar.minY.value - (title.maxY.value + 6)) < 0.5)
                let width = sidebar.maxX.value - sidebar.minX.value
                #expect(width >= 200 && width <= 380)
                #expect(chat.maxX.value - chat.minX.value >= 420)
            }
        }
    }
}
