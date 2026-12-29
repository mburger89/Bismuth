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

        @Test func withNoModelThePickerSaysToChooseOne() async throws {
            try await withFixture(withModels: false) { f in
                let w = try window(f.app)
                #expect(try w.element(identifier: "model-picker").label?.hasPrefix("Choose a model") == true)
            }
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
                let w = try window(f.app, 640, 450)
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("POST", "/v1/responses", port: port, body: #"{"model":"\#(longName)","stream":true,"input":"hi"}"#))
                _ = try #require(await c.read(until: "response.output_text.delta"))
                // After the client's reply has begun: a chat's reply ahead of it would hold it up.
                f.app.current?.send(String(repeating: "a long title ", count: 8))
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
                // The reason is drawn to its end, inside the 38 pt island.
                #expect(inside(error.frame, try frame(w, "island.title")))
                w.recordsDrawnText = true
                w.window.setNeedsRedraw()
                w.tick()
                let drawn = try w.drawnText(in: w.element(identifier: "load-error")).joined(separator: " ")
                #expect(!drawn.contains("\u{2026}") && drawn.hasSuffix(String(message.suffix(8))), "drawn: \(drawn)")
            }
        }

        /// Drags the divider as far as it goes, then makes the window `width` wide, where the split view keeps the list as
        /// wide as the chat allows.
        private func wideList(_ w: TestWindow, then width: Float) throws {
            let list = try frame(w, "island.sidebar")
            let y = Pixels((list.minY.value + list.maxY.value) / 2)
            w.drag(from: Point(x: Pixels(list.maxX.value + 3), y: y), to: Point(x: Pixels(700), y: y))
            for _ in 0..<3 { w.tick() }
            w.resize(to: Size(width: Pixels(width), height: Pixels(450)))
            for _ in 0..<4 { w.tick() }
        }

        /// Loading, serving, Full access and Sandbox off at once, beside a wide chat list.
        @Test(arguments: [Float(700), 800])
        func manyStatesAtOnceStayWhole(_ width: Float) async throws {
            try await withFixture(script: ["tokens": (0..<200).map { $0 % 2 == 0 ? "x" : "y" }, "delayMs": 20], withModels: false) { f in
                let name = "Qwen3.8 27B Instruct"
                try GGUFWriter.write(to: f.modelsDirectory.appendingPathComponent("qwen.gguf"), name: name)
                await f.app.refreshModels()
                await f.app.select(model: try f.model(name))
                let host = ServeHost(app: f.app, port: 0, requiredKey: nil)
                let port = try await host.start()
                f.app.serveHost = host
                defer { host.stop(); f.app.serveHost = nil }
                f.app.updatePermissions { $0.level = .fullAccess; $0.scopes.sandbox = false }
                let w = try window(f.app, 1100, 450)
                try wideList(w, then: width)
                #expect(f.app.sidebarWidth > 255, "the list is wide: \(f.app.sidebarWidth)")
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("POST", "/v1/responses", port: port,
                                            body: #"{"model":"current","stream":true,"input":"hi"}"#))
                _ = try #require(await c.read(until: "response.output_text.delta"))
                f.app.loadState = .loading(name)
                try await w.runUntil { has(w, "serve.stop") && has(w, "load-state") && has(w, "full-access-badge") }
                for _ in 0..<4 { w.tick() }
                let title = try frame(w, "island.title")
                for id in ["model-picker", "load-state", "serve.window.status", "serve.stop", "full-access-badge", "sandbox.off",
                           "permission-level", "model-settings"] {
                    let box = try frame(w, id)
                    #expect(inside(box, title), "\(id) inside the title island")
                    #expect(box.maxX.value - box.minX.value > 8, "\(id) has width")
                }
                w.recordsDrawnText = true
                w.window.setNeedsRedraw()
                w.tick()
                @MainActor func drawn(_ id: String) throws -> String { try w.drawnText(in: w.element(identifier: id)).joined() }
                let picked = try drawn("model-picker")
                #expect(picked.hasPrefix("Qwen3.8 27B"), "the model\u{2019}s name is readable: \(picked)")
                #expect(try drawn("serve.stop") == "Stop")
                let status = try drawn("serve.window.status")
                #expect(status == "Serving", "no stump: \(status)")
                let element = try w.element(identifier: "serve.window.status")
                #expect((element.value ?? element.label) == "Serving \u{B7} Codex is generating", "VoiceOver hears it all")
                for id in ["full-access-badge", "sandbox.off"] {
                    #expect(try !drawn(id).contains("\u{2026}"), "\(id) is whole")
                }
            }
        }

        /// A width change on one side of the limit writes no state, so the island is built no more than the window asks.
        @Test func resizingWithinOneSideOfTheLimitWritesNothing() async throws {
            try await withFixture { f in
                await f.app.refreshModels()
                await f.app.select(model: try f.model(AppFixture.small))
                let w = try window(f.app, 1100, 750)
                for _ in 0..<4 { w.tick() }
                @MainActor func builds(_ widths: [Float]) -> Int {
                    let before = TitleIsland.buildCount
                    for width in widths {
                        w.resize(to: Size(width: Pixels(width), height: Pixels(750)))
                        for _ in 0..<4 { w.tick() }
                    }
                    return TitleIsland.buildCount - before
                }
                #expect(builds([1120, 1140, 1160, 1180, 1200]) == 0)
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
                // The buttons sit after the lights' spacer, from the island's left edge.
                let search = try frame(w, "search-button")
                #expect(search.minX.value >= title.minX.value + full - 0.5, "search at \(search.minX.value)")
                #expect(picker.minX.value > search.maxX.value)
                // Normal lights inset (the reserve): the search button starts after the lights.
                let normal = HeadlessPlatformWindow.Options(hiddenTitleBarInsets: Edges(top: Pixels(32), right: Pixels(0), bottom: Pixels(0), left: Pixels(reserve)))
                let w2 = try window(f.app, options: normal)
                w2.window.windowStyle = .hiddenTitleBar
                for _ in 0..<4 { w2.tick() }
                let search2 = try frame(w2, "search-button")
                #expect(search2.minX.value >= 80 - 0.5)
                // A cluster wider than the sidebar leaves room for pushes the buttons past it.
                w2.platformWindow.titleBarInsets = Edges(top: Pixels(32), right: Pixels(0), bottom: Pixels(0), left: Pixels(reserve + 260))
                w2.window.setNeedsRedraw(); w2.tick()
                let pushed = try frame(w2, "search-button")
                #expect(pushed.minX.value >= reserve + 260 - 0.5, "search at \(pushed.minX.value)")
                #expect(try frame(w2, "chat-title").minX.value >= frame(w2, "new-chat").maxX.value)
            }
        }

        /// The title starts where the chat does, and the buttons end where the list does.
        @Test func theTitleFollowsTheDivider() async throws {
            try await withFixture(withModels: false) { f in
                let w = try window(f.app)
                for _ in 0..<3 { w.tick() }
                let sidebar = try frame(w, "island.sidebar")
                #expect(abs(f.app.sidebarWidth - (sidebar.maxX.value - sidebar.minX.value)) < 0.5)
                #expect(abs(try frame(w, "new-chat").maxX.value - sidebar.maxX.value) < 1.5)
                let title = try frame(w, "chat-title")
                #expect(try abs(title.minX.value - frame(w, "island.chat").minX.value - 18) < 2.5, "title at \(title.minX.value)")
                #expect(try w.element(identifier: "chat-title").value == "New chat")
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
