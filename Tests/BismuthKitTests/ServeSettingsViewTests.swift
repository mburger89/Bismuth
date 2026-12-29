@testable import BismuthCore
@testable import BismuthKit
import Darwin
import Foundation
import MetalUI
import MetalUITesting
import Testing

extension ProcessSuites {
    /// The Serve tab and the settings behind it. Keys go to a memory store, files to a temp folder, listeners to port 0.
    @MainActor
    @Suite(.serialized) struct ServeSettingsViewTests {
        private func window(_ f: AppFixture) throws -> TestWindow {
            let window = try TestWindow(size: Size(width: Pixels(700), height: Pixels(1800))) {
                settingsWindowElement(SettingsWindowRoot(app: f.app, close: {}, gone: {}))
            }
            window.tick()
            window.tick()
            return window
        }

        private func has(_ w: TestWindow, _ id: String) -> Bool { (try? w.element(identifier: id)) != nil }

        private func openServeTab(_ f: AppFixture) async throws -> TestWindow {
            let w = try window(f)
            try await w.runUntil { has(w, "settings.tab.serve") }
            try w.click(w.element(identifier: "settings.tab.serve"))
            try await w.runUntil { has(w, "serve.enabled") }
            return w
        }

        private func serveFile(_ f: AppFixture) -> URL {
            BismuthPaths.serveFile(environment: ["BISMUTH_DATA_DIR": f.root.appendingPathComponent("data").path])
        }

        @Test func turningOnStartsTheHostAndOffStopsIt() async throws {
            try await withFixture { f in
                await f.app.refreshModels()
                f.app.updateServe { $0.enabled = true }
                await f.app.flushServe()
                guard case .serving = f.app.serveHost?.status else { Issue.record("not serving"); return }
                f.app.updateServe { $0.enabled = false }
                await f.app.flushServe()
                #expect(f.app.serveHost == nil)
                #expect(f.app.serveSettings.enabled == false)
            }
        }

        @Test func startUsesTheSavedSetting() async throws {
            try await withFixture { f in
                let file = serveFile(f)
                try await ServeStore(file: file).save(ServeSettings(enabled: true))
                let app = AppModel(engine: f.engine, catalog: f.catalog, chats: f.chats, settings: f.settings, budget: AppFixture.budget,
                                   permissions: f.permissions, tools: nil, dataDirectory: f.root.appendingPathComponent("data"),
                                   toolHome: f.root, projectorsDirectory: f.root.appendingPathComponent("projectors"),
                                   secrets: f.secrets, serveSecrets: f.serveSecrets)
                app.controlServerEnabled = false
                app.servePortOverride = 0
                await app.start()
                guard case .serving = app.serveHost?.status else { Issue.record("not serving"); return }
                await app.shutdown()
            }
        }

        @Test func portChangeRestarts() async throws {
            try await withFixture { f in
                f.app.updateServe { $0.enabled = true }
                await f.app.flushServe()
                let first = try #require(f.app.serveHost)
                f.app.updateServe { $0.port = 12345 }
                await f.app.flushServe()
                let second = try #require(f.app.serveHost)
                #expect(first !== second)
                guard case .serving = second.status else { Issue.record("not serving"); return }
                #expect(f.app.serveSettings.port == 12345)
                // An out-of-range port is not kept.
                f.app.updateServe { $0.port = 80 }
                await f.app.flushServe()
                #expect(f.app.serveSettings.port == 12345)
                #expect(f.app.serveHost === second)
            }
        }

        @Test func portInUseShowsCopy() async throws {
            try await withFixture { f in
                f.app.servePortOverride = nil
                let fd = socket(AF_INET, SOCK_STREAM, 0)
                defer { close(fd) }
                var address = sockaddr_in()
                address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                address.sin_family = sa_family_t(AF_INET)
                address.sin_addr.s_addr = inet_addr("127.0.0.1")
                address.sin_port = 0
                let bound = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
                }
                #expect(bound == 0)
                #expect(listen(fd, 4) == 0)
                var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                _ = withUnsafeMutablePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
                }
                let port = Int(UInt16(bigEndian: address.sin_port))
                try #require(port >= 1024)
                f.app.updateServe { $0.enabled = true; $0.port = port }
                await f.app.flushServe()
                #expect(f.app.serveHost?.status == .failed("Can't serve: port \(port) is in use. Choose another port."))
                #expect(f.app.serveSettings.enabled, "the switch stays on")
                let w = try await openServeTab(f)
                try await w.runUntil { has(w, "serve.status") }
                let status = try w.element(identifier: "serve.status")
                #expect((status.value ?? status.label) == "Can't serve: port \(port) is in use. Choose another port.")
            }
        }

        @Test func keyIsInTheSecretStoreNotTheFile() async throws {
            try await withFixture { f in
                #expect(f.app.serveKey() == nil)
                f.app.updateServe { $0.enabled = true; $0.requireKey = true }
                await f.app.flushServe()
                let key = try #require(f.app.serveKey())
                #expect(f.serveSecrets.value(for: "api-key") == key)
                #expect(key.hasPrefix("bismuth-") && key.count == 40)
                #expect(key.dropFirst(8).allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) })
                await f.app.flushSaves()
                let text = try String(contentsOf: serveFile(f), encoding: .utf8)
                #expect(!text.contains(key) && !text.contains("bismuth-"))

                // The host demands the key now.
                let port = try #require({ () -> UInt16? in if case .serving(let p)? = f.app.serveHost?.status { p } else { nil } }())
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("GET", "/v1/models", port: port))
                #expect(await c.response()?.status == 401)

                // Regenerate changes it and restarts; off keeps it; on again reuses it.
                f.app.regenerateServeKey()
                await f.app.flushServe()
                let second = try #require(f.app.serveKey())
                #expect(second != key)
                f.app.updateServe { $0.requireKey = false }
                await f.app.flushServe()
                #expect(f.app.serveKey() == second)
                f.app.updateServe { $0.requireKey = true }
                await f.app.flushServe()
                #expect(f.app.serveKey() == second)
            }
        }

        @Test func contextWarningUnder32K() async throws {
            try await withFixture { f in
                await f.app.refreshModels()
                let small = try f.model(AppFixture.small)
                await f.app.select(model: small)
                var settings = f.app.modelSettings(for: small)
                settings.contextLength = 8192
                f.app.updateByHand(settings, for: small)
                #expect(f.app.serveContextWarnings().map(\.text) == ["Small Model is set to 8K context. Coding agents need 32K or more."])
                settings.contextLength = 32_768
                f.app.updateByHand(settings, for: small)
                #expect(f.app.serveContextWarnings().isEmpty)

                settings.contextLength = 16_384
                f.app.updateByHand(settings, for: small)
                f.app.updateServe { $0.enabled = true }
                await f.app.flushServe()
                let w = try await openServeTab(f)
                try await w.runUntil { has(w, "serve.contextWarning") }
                #expect(has(w, "serve.contextWarning.settings"))
                #expect(try w.element(identifier: "serve.contextWarning").value == "Small Model is set to 16K context")
                #expect(try w.element(identifier: "serve.contextWarning.need").value == "Coding agents need 32K or more.")
                // The panel's x closes this popover, not the title bar's.
                try w.click(w.element(identifier: "serve.contextWarning.settings"))
                try await w.runUntil { has(w, "model-settings-panel") }
                try w.click(w.element(identifier: "model-settings-close"))
                try await w.runUntil { !has(w, "model-settings-panel") }
            }
        }

        @Test func offTurnsOpenAtLoginOff() async throws {
            try await withFixture { f in
                f.app.updateServe { $0.enabled = true; $0.openAtLogin = true }
                await f.app.flushServe()
                #expect(f.app.serveSettings.openAtLogin)
                f.app.updateServe { $0.enabled = false }
                await f.app.flushServe()
                #expect(f.app.serveSettings.openAtLogin == false)
            }
        }

        @Test func statusCopy() {
            typealias V = ServeSettingsView
            #expect(V.statusText(.off, loading: nil, generating: nil, waiting: 0) == "Off")
            #expect(V.statusText(.serving(port: 1), loading: nil, generating: nil, waiting: 0) == "Serving, idle")
            #expect(V.statusText(.serving(port: 1), loading: nil, generating: "Codex", waiting: 0) == "Serving, Codex is generating")
            #expect(V.statusText(.serving(port: 1), loading: "Qwen", generating: "Codex", waiting: 2) == "Serving, loading Qwen")
            #expect(V.statusText(.serving(port: 1), loading: nil, generating: nil, waiting: 3) == "Serving, 3 waiting")
            #expect(V.statusText(.failed("Boom"), loading: nil, generating: nil, waiting: 0) == "Boom")
        }

        @Test func activityRowCopy() {
            let entry = ServeActivityEntry(date: Date(timeIntervalSince1970: 0), client: "Codex", model: "qwen", promptTokens: 9100,
                                           outputTokens: 310, durationMs: 4200, outcome: .done, loadSeconds: 12, rereadTokens: 500,
                                           skipped: [])
            let text = ServeSettingsView.activityDetail(entry)
            #expect(text.contains("Codex") && text.contains("qwen") && text.contains("9.1K\u{2192}310") && text.contains("4.2 s"))
            #expect(text.contains("done"))
            #expect(text.contains("loaded qwen (12 s)"))
            #expect(text.contains("prompt re-read: 500 tokens"))
        }

        @Test func tabExistsWithItsRows() async throws {
            try await withFixture { f in
                await f.app.refreshModels()
                let w = try window(f)
                try await w.runUntil { has(w, "settings.tab.serve") }
                try w.click(w.element(identifier: "settings.tab.serve"))
                try await w.runUntil { has(w, "serve.enabled") }
                // Off: only the switch, the setup snippets and the activity show.
                #expect(!has(w, "serve.port") && !has(w, "serve.requireKey") && !has(w, "serve.openAtLogin"))
                #expect(has(w, "serve.snippet.codex") && has(w, "serve.snippet.opencode") && has(w, "serve.activity"))
                try w.click(w.element(identifier: "serve.enabled"))
                try await w.runUntil { has(w, "serve.port") }
                for id in ["serve.url.copy", "serve.requireKey", "serve.openAtLogin", "serve.status"] { #expect(has(w, id), "\(id)") }
                #expect(f.app.serveSettings.enabled)
                #expect(!has(w, "serve.key.copy"))
                try w.click(w.element(identifier: "serve.requireKey"))
                try await w.runUntil { has(w, "serve.key.copy") }
                #expect(has(w, "serve.key.regenerate"))
                await f.app.flushServe()
                #expect(f.app.serveKey() != nil)
                f.app.updateServe { $0.enabled = false }
                await f.app.flushServe()
            }
        }

        @Test func portFieldKeepsPreviousOnInvalid() async throws {
            try await withFixture { f in
                f.app.updateServe { $0.enabled = true }
                await f.app.flushServe()
                let w = try await openServeTab(f)
                try await w.runUntil { has(w, "serve.port") }
                let field = try w.element(identifier: "serve.port")
                try w.click(field)
                w.typeText("99999\n")
                await f.app.flushServe()
                #expect(f.app.serveSettings.port == 11535)
                f.app.updateServe { $0.enabled = false }
                await f.app.flushServe()
            }
        }
    }
}
