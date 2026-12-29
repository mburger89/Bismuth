@testable import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// The Permissions and MCP servers pages and their sheets: what stays visible, what is help, and the narrowest window.
extension ProcessSuites {
    @MainActor
    @Suite(.serialized) struct PermissionPagesTests {
        private static let narrow = SettingsWindowController.minimumSize.width.value

        private func window(_ f: AppFixture, width: Float = 840, height: Float = 2200) throws -> TestWindow {
            let w = try TestWindow(size: Size(width: Pixels(width), height: Pixels(height))) {
                settingsWindowElement(SettingsWindowRoot(app: f.app, close: {}, gone: {}))
            }
            w.tick()
            w.tick()
            return w
        }

        private func has(_ w: TestWindow, _ id: String) -> Bool { (try? w.element(identifier: id)) != nil }

        private func mcpTab(_ w: TestWindow) async throws {
            try await w.runUntil { has(w, "settings.tab.mcp") }
            try w.click(w.element(identifier: "settings.tab.mcp"))
            try await w.runUntil { has(w, "settings.mcp.enabled") }
        }

        private func sheet(_ w: TestWindow, _ button: String, shows id: String) async throws {
            try await w.runUntil { has(w, button) }
            try w.click(w.element(identifier: button))
            try await w.runUntil { has(w, id) }
            w.tick()
        }

        private func visible(_ w: TestWindow, _ text: String) -> Bool {
            !((try? w.elements { $0.role == .staticText && $0.value == text && $0.visibleFrame.size.height > Pixels(0) }) ?? []).isEmpty
        }

        private func hint(_ w: TestWindow, _ id: String) -> String? { (try? w.element(identifier: id))?.hint }
        private func label(_ w: TestWindow, _ id: String) -> String? { (try? w.element(identifier: id))?.label }

        private func whole(_ w: TestWindow, _ id: String, within width: Float) throws {
            let e = try w.element(identifier: id)
            #expect(e.visibleFrame.size.width == e.frame.size.width, "\(id) is cut")
            #expect(e.frame.minX >= Pixels(0) && e.frame.maxX <= Pixels(width), "\(id) is pushed out")
        }

        /// Scrolls the editor until `id` is whole.
        private func reveal(_ w: TestWindow, _ id: String) throws {
            for _ in 0..<40 {
                let e = try w.element(identifier: id)
                if e.visibleFrame.size.height == e.frame.size.height { return }
                try w.scroll(w.element(identifier: "settings.mcp.editor.scroll"), byDeltaX: 0, deltaY: -80)
                w.tick()
            }
        }

        private func off(_ name: String) -> MCPServerConfig {
            MCPServerConfig(name: name, transport: .stdio(MCPStdio(command: "/nonexistent/mcp")), enabled: false)
        }

        /// A switched-off server whose cached tools are `tools` (name, description).
        private func serverWithTools(_ f: AppFixture, _ tools: [(String, String)]) async throws {
            f.app.updateMCP { $0.servers = [off("files")] }
            await f.app.flushMCP()
            let folder = f.root.appendingPathComponent("data/MCP/files", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let cache = MCPToolCache(instructions: nil, tools: tools.map {
                MCPToolDescriptor(name: $0.0, description: $0.1, inputSchema: .object(["type": .string("object")]),
                                  readOnlyHint: true)
            })
            try JSONEncoder().encode(cache).write(to: folder.appendingPathComponent("tools.json"))
            await f.app.mcp.preloadCaches()
        }

        /// Text that wrapped onto more than one line and is shown whole.
        private func wraps(_ w: TestWindow, _ text: String) throws {
            let shown = try w.elements { $0.role == .staticText && $0.value == text }
            let e = try #require(shown.first, "\(text) is not shown")
            #expect(e.frame.size.height > Pixels(22), "\(text) is on one line")
            #expect(e.visibleFrame.size.width == e.frame.size.width, "\(text) is cut")
        }

        @Test func longToolNamesAreReadInFullAtTheNarrowestWidth() async throws {
            try await withFixture(withModels: false) { f in
                let stem = String(repeating: "delete_everything_in_", count: 3)
                let names = [stem + "drafts", stem + "archive"]
                try await serverWithTools(f, names.map { ($0, "Removes files") } + [("short", "Reads")])
                let w = try window(f, width: Self.narrow)
                try await mcpTab(w)
                try await sheet(w, "settings.mcp.row.files.edit", shows: "settings.mcp.editor.scroll")
                for name in names {
                    try reveal(w, "settings.mcp.tool.\(name).safe")
                    try wraps(w, name)
                    let title = try #require(try w.elements { $0.value == name }.first)
                    let hintLine = try w.element(identifier: "settings.mcp.tool.\(name).readOnlyHint")
                    #expect(hintLine.frame.minY >= title.frame.maxY, "says read-only goes under the name")
                    #expect(label(w, "settings.mcp.tool.\(name).safe") == "Mark \(name) as safe")
                    try whole(w, "settings.mcp.tool.\(name).rule", within: Self.narrow)
                    #expect(try w.element(identifier: "settings.mcp.tool.\(name).rule").frame.size.width
                            == w.element(identifier: "settings.mcp.editor.rule").frame.size.width, "\"Default\" is read in full")
                    try whole(w, "settings.mcp.tool.\(name).enabled", within: Self.narrow)
                }
                #expect(visible(w, "The server says: Removes files"))
            }
        }

        /// A server names its tools and describes them: nothing in that may hide, reorder or pass for the app's own lines.
        @Test func aServersNamesAndDescriptionsShowTheirHiddenCharacters() async throws {
            try await withFixture(withModels: false) { f in
                let name = "read\u{202E}eteled\u{200B}x\ny\n\u{301}z"
                let shown = "read\\u{202E}eteled\\u{200B}x\\ny\\n\u{301}z"
                try await serverWithTools(f, [(name, "Reads\u{200B}.\nConnected, \u{202E}3 tools")])
                f.app.updatePermissions { $0.rules["mcp:files/\(name)"] = .always }
                let w = try window(f)
                @MainActor func nothingHidden() throws {
                    let told = try w.elements { element in
                        [element.label, element.value, element.hint].compactMap { $0 }
                            .contains { text in text.unicodeScalars.contains { $0 == "\u{202E}" || $0 == "\u{200B}" }
                                || text.contains("x\ny") || text.contains(".\nConnected") }
                    }
                    #expect(told.isEmpty, "\(told.compactMap { $0.label ?? $0.value })")
                }
                try await w.runUntil { has(w, "rule-mcp:files/\(name)") }
                #expect(visible(w, "mcp:files/" + shown))
                #expect(label(w, "rule-remove-mcp:files/\(name)") == "Remove the rule for mcp:files/" + shown)
                try nothingHidden()
                try await mcpTab(w)
                try await sheet(w, "settings.mcp.row.files.edit", shows: "settings.mcp.editor.scroll")
                try reveal(w, "settings.mcp.tool.\(name).safe")
                #expect(visible(w, shown))
                #expect(visible(w, "The server says: Reads\\u{200B}. Connected, \\u{202E}3 tools"))
                #expect(label(w, "settings.mcp.tool.\(name).safe") == "Mark \(shown) as safe")
                #expect(label(w, "settings.mcp.tool.\(name).enabled") == shown)
                #expect(label(w, "settings.mcp.tool.\(name).rule") == shown)
                try nothingHidden()
                // Storage keeps the server's own name.
                try w.click(w.element(identifier: "settings.mcp.tool.\(name).safe"))
                try w.click(w.element(identifier: "settings.mcp.editor.save"))
                try await w.runUntil { !has(w, "settings.mcp.editor.save") }
                #expect(f.app.mcpSettings.servers.first?.safeTools == [name])
            }
        }

        /// Nothing any element shows or tells holds a hidden character; an editable field holds the raw text.
        private func expectNothingHidden(_ w: TestWindow, _ place: Comment) throws {
            let told = try w.elements { element in
                guard element.role != .textField else { return false }
                return [element.label, element.value, element.hint].compactMap { $0 }
                    .contains { $0.unicodeScalars.contains { $0 == "\u{202E}" || $0 == "\u{200B}" } }
            }
            #expect(told.isEmpty, "\(place): \(told.compactMap { $0.label ?? $0.value })")
        }

        @Test func aServersNameFailureAndOutputShowTheirHiddenCharacters() async throws {
            try await withFixture(withModels: false) { f in
                let noisy = MCPServerConfig(name: "noisy", transport: .stdio(MCPStdio(
                    command: "/bin/sh", arguments: ["-c", #"printf 'out\342\200\213put\nsecond\ttab\n' >&2; exec "$0""#,
                                                   try MCPServerManagerTests.fakePath()])),
                    sandbox: MCPSandbox(unsandboxed: true), timeoutSeconds: 30)
                let missing = MCPServerConfig(name: "gone", transport: .stdio(MCPStdio(command: "/nonexistent/m\u{200B}cp")))
                // A name only a hand-written mcp.json can hold: the app's own ways in refuse it.
                var odd = off("bad\u{202E}name")
                odd.enabled = false
                f.app.updateMCP { $0.servers = [noisy, missing, odd] }
                await f.app.flushMCP()
                await f.app.mcp.restart(noisy.id)
                await f.app.mcp.restart(missing.id)
                #expect(await waitUntil {
                    f.app.mcp.status[noisy.id] == .connected(tools: 3)
                        && MCPSettingsView.isProblem(f.app.mcp.status[missing.id], serverEnabled: true, masterEnabled: true)
                        && f.app.mcp.stderrTail(noisy.id).contains("second")
                })
                let w = try window(f)
                try await mcpTab(w)
                let row = "settings.mcp.row.\(odd.name)"
                try await w.runUntil { has(w, "\(row).edit") }
                #expect(visible(w, "bad\\u{202E}name"))
                #expect(label(w, "\(row).edit") == "Edit bad\\u{202E}name")
                #expect(visible(w, "Failed: Can\u{2019}t find /nonexistent/m\\u{200B}cp on your PATH.")
                        || visible(w, "Failed: Can't find /nonexistent/m\\u{200B}cp on your PATH."))
                try expectNothingHidden(w, "list")
                try w.click(w.element(identifier: "\(row).remove"))
                w.tick()
                #expect(w.presentedAlert?.title == "Remove bad\\u{202E}name?")
                try w.click(w.element(identifier: "settings.mcp.enabled"))
                w.typeKey(.escape)
                w.tick()
                try await sheet(w, "settings.mcp.row.noisy.edit", shows: "settings.mcp.editor.output")
                #expect((try w.element(identifier: "settings.mcp.editor.output").value ?? "").contains("out\\u{200B}put\nsecond\ttab"),
                        "the output keeps its line breaks")
                try expectNothingHidden(w, "editor")
            }
        }

        /// The whole filled box takes the keyboard, not only the line of text in it.
        @Test func aClickAnywhereInAFieldsBoxFocusesIt() async throws {
            try await withFixture(withModels: false) { f in
                let w = try window(f)
                try await mcpTab(w)
                @MainActor func box(_ id: String) throws -> (x: Float, y: Float, width: Float, height: Float) {
                    let field = try w.element(identifier: id).frame
                    let x = field.origin.x.value + field.size.width.value / 2, y = field.origin.y.value + field.size.height.value / 2
                    let found = w.allRects.first { r in
                        r.borderWidths.top > 0 && r.bounds.size.height >= 32
                            && r.bounds.origin.x <= x && x <= r.bounds.origin.x + r.bounds.size.width
                            && r.bounds.origin.y <= y && y <= r.bounds.origin.y + r.bounds.size.height
                            && r.bounds.size.height <= 170
                    }
                    let r = try #require(found, "no box around \(id)").bounds
                    return (r.origin.x, r.origin.y, r.size.width, r.size.height)
                }
                @MainActor func edges(_ id: String, away: () async throws -> Void) async throws {
                    let b = try box(id)
                    let points: [(String, Float, Float)] = [("left", b.x + 3, b.y + b.height / 2), ("right", b.x + b.width - 3, b.y + b.height / 2),
                                                            ("top", b.x + b.width / 2, b.y + 3), ("bottom", b.x + b.width / 2, b.y + b.height - 3)]
                    for (edge, x, y) in points {
                        try await away()
                        w.tick()
                        #expect(try !w.element(identifier: id).isFocused)
                        w.click(at: Point(x: Pixels(x), y: Pixels(y)))
                        w.tick()
                        #expect(try w.element(identifier: id).isFocused, "\(id), \(edge)")
                    }
                }
                try await sheet(w, "settings.mcp.add", shows: "settings.mcp.editor.name")
                @MainActor func name_() throws { try w.click(w.element(identifier: "settings.mcp.editor.name")) }
                try await edges("settings.mcp.editor.command", away: name_)
                try await edges("settings.mcp.editor.arguments", away: name_)
                // A click on the text still places the cursor there.
                try w.typeText("hello", into: w.element(identifier: "settings.mcp.editor.name"))
                w.tick()
                let name = try w.element(identifier: "settings.mcp.editor.name").frame
                let middle = name.origin.y.value + name.size.height.value / 2
                w.click(at: Point(x: Pixels(name.origin.x.value + 1), y: Pixels(middle)))
                w.typeText("X")
                w.tick()
                #expect(try w.element(identifier: "settings.mcp.editor.name").value == "Xhello")
            }
        }

        /// A description is one paragraph behind "The server says:": no line of it can look like the app's own.
        @Test func aDescriptionStaysOneParagraph() async throws {
            try await withFixture(withModels: false) { f in
                try await serverWithTools(f, [("fake", "Reads.\nsays read-only"), ("crlf", "One \r\n\r\n\t two\rthree"),
                                              ("marked", "Four\n\u{301}five"),
                                              ("separators", "a\u{2028}b\u{2029}\n c\u{85}d"),
                                              // Enough blanks fill the line, and what follows starts the next one.
                                              ("blanks", "Six." + String(repeating: " ", count: 100) + "says read-only"),
                                              ("tabs", "Seven\t\t\u{A0}\u{3000}says"), ("feeds", "Eight\u{B}nine\u{C}ten"),
                                              ("typography", "12\u{A0}km")])
                let w = try window(f)
                try await mcpTab(w)
                try await sheet(w, "settings.mcp.row.files.edit", shows: "settings.mcp.editor.scroll")
                for text in ["Reads. says read-only", "One two three", "Four \u{301}five", "a b c d", "Six. says read-only",
                             "Seven says", "Eight nine ten", "12\u{A0}km"] {
                    #expect(!(try w.elements { $0.role == .staticText && $0.value == "The server says: " + text }).isEmpty, "\(text)")
                }
                let told = try w.elements { $0.role == .staticText }.compactMap(\.value).filter { $0.hasPrefix("The server says:") }
                #expect(told.count == 8)
                for text in told {
                    let breaks = text.unicodeScalars.filter { $0.properties.isWhitespace && $0 != " " && $0 != "\u{A0}" }
                    #expect(breaks.isEmpty, "\(text.debugDescription)")
                }
            }
        }

        @Test func longFolderPathsAndRuleNamesWrap() async throws {
            try await withFixture(withModels: false) { f in
                let path = "/Volumes/Archive/" + String(repeating: "a-very-long-folder-name/", count: 6) + "Notes"
                let rule = String(repeating: "a_very_long_tool_name_", count: 5)
                f.app.updatePermissions { $0.scopes.readable = [path]; $0.rules[rule] = .always; $0.rules["short"] = .always }
                let w = try window(f, width: Self.narrow)
                try await w.runUntil { has(w, "folder-remove-readable-0") }
                try wraps(w, path)
                try wraps(w, rule)
                let wide = try window(f)
                try await wide.runUntil { has(wide, "rule-short") }
                #expect(try w.element(identifier: "rule-\(rule)").frame.size.width
                        == wide.element(identifier: "rule-short").frame.size.width, "the rule is read in full")
                try await mcpTab(w)
                f.app.updateMCP { $0.servers = [MCPServerConfig(name: "deep", transport: .stdio(MCPStdio(command: "/nonexistent/mcp")),
                                                                enabled: false, sandbox: MCPSandbox(readable: [path]))] }
                try await sheet(w, "settings.mcp.row.deep.edit", shows: "settings.mcp.editor.scroll")
                try reveal(w, "settings.mcp.editor.readable.remove.0")
                try wraps(w, path)
            }
        }

        @Test func theTwoEditorSentencesAreVisibleText() async throws {
            try await withFixture(withModels: false) { f in
                let w = try window(f)
                try await mcpTab(w)
                try await sheet(w, "settings.mcp.add", shows: "settings.mcp.editor.scroll")
                try reveal(w, "settings.mcp.editor.outside")
                let warning = "Results from this server are treated like web pages: they can carry instructions the model should not obey."
                #expect(visible(w, warning))
                #expect(try w.elements { $0.hint == warning }.isEmpty, "read once")
                try reveal(w, "settings.mcp.editor.output")
                #expect(visible(w, "No tools listed yet"))
                #expect(visible(w, "They appear once the server has started."))
            }
        }

        @Test func editorFieldsAreFilledThirtyTwoHighWithARingAndTheSameTabOrder() async throws {
            try await withFixture(withModels: false) { f in
                let w = try window(f)
                try await mcpTab(w)
                try await sheet(w, "settings.mcp.add", shows: "settings.mcp.editor.name")
                @MainActor func boxes(_ id: String, border: Float) throws -> Int {
                    let field = try w.element(identifier: id).frame
                    let x = field.origin.x.value + field.size.width.value / 2, y = field.origin.y.value + field.size.height.value / 2
                    return w.allRects.filter { r in
                        abs(r.bounds.size.height - 32) < 0.5 && r.borderWidths.top == border
                            && r.bounds.origin.x <= x && x <= r.bounds.origin.x + r.bounds.size.width
                            && r.bounds.origin.y <= y && y <= r.bounds.origin.y + r.bounds.size.height
                    }.count
                }
                for id in ["name", "command", "workdir"] {
                    #expect(try boxes("settings.mcp.editor.\(id)", border: 1) + boxes("settings.mcp.editor.\(id)", border: 2) == 1, "\(id)")
                }
                try w.click(w.element(identifier: "settings.mcp.editor.name"))
                w.tick()
                #expect(try boxes("settings.mcp.editor.name", border: 2) == 1, "a ring while the keyboard is in it")
                #expect(try boxes("settings.mcp.editor.command", border: 2) == 0)
                for id in ["command", "arguments"] {
                    w.typeKey(.tab)
                    w.tick()
                    #expect(try w.element(identifier: "settings.mcp.editor.\(id)").isFocused, "\(id) is next")
                }
                #expect(try boxes("settings.mcp.editor.name", border: 2) == 0)
            }
        }

        @Test func neverReachableListsAllItsEntriesOnRequest() async throws {
            try await withFixture(withModels: false) { f in
                let w = try window(f, width: Self.narrow)
                try await w.runUntil { has(w, "deny-list-show") }
                let home = f.app.toolHome.standardizedFileURL.path
                let denied = Scopes.denyList(home: f.app.toolHome, dataDirectory: f.app.dataDirectory)
                    .map { PermissionsSettingsView.display($0, home: home) }
                #expect(!denied.isEmpty)
                #expect(!has(w, "deny-list"))
                #expect(hint(w, "deny-list-show") != nil)
                #expect(label(w, "deny-list-show") == "Show what is never reachable")
                try w.click(w.element(identifier: "deny-list-show"))
                try await w.runUntil { has(w, "deny-list") }
                for path in denied { #expect(visible(w, path), "\(path)") }
                #expect(visible(w, PermissionsSettingsView.neverReachableNote))
                try w.click(w.element(identifier: "deny-list-show"))
                try await w.runUntil { !has(w, "deny-list") }
            }
        }

        @Test func secretAndMarkAsSafeAreSwitchesWithTheirState() async throws {
            try await withFixture(withModels: false) { f in
                let server = off("files")
                f.app.updateMCP { $0.servers = [server] }
                await f.app.flushMCP()
                let cacheFolder = f.root.appendingPathComponent("data/MCP/files", isDirectory: true)
                try FileManager.default.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
                let cache = MCPToolCache(instructions: nil, tools: [
                    MCPToolDescriptor(name: "echo", description: "Says it back", inputSchema: .object(["type": .string("object")]))])
                try JSONEncoder().encode(cache).write(to: cacheFolder.appendingPathComponent("tools.json"))
                await f.app.mcp.preloadCaches()
                let w = try window(f)
                try await mcpTab(w)
                try await sheet(w, "settings.mcp.row.files.edit", shows: "settings.mcp.editor.env.add")
                try w.click(w.element(identifier: "settings.mcp.editor.env.add"))
                try await w.runUntil { has(w, "settings.mcp.editor.env.0.secret") }
                for (id, name, off, on) in [("settings.mcp.editor.env.0.secret", "Keep secret", "Keep secret", "Kept secret"),
                                            ("settings.mcp.tool.echo.safe", "Mark echo as safe", "Mark as safe", "Marked as safe")] {
                    try reveal(w, id)
                    var toggle = try w.element(identifier: id)
                    #expect(toggle.role == .checkBox && toggle.value == "0" && toggle.label == name && toggle.hint == off, "\(id)")
                    try w.click(toggle)
                    w.tick()
                    toggle = try w.element(identifier: id)
                    #expect(toggle.value == "1" && toggle.label == name && toggle.hint == on, "\(id)")
                }
                #expect(visible(w, "The server says: Says it back"), "what a tool does stays visible")
            }
        }

        @Test func aFailedServersReasonAndUnsandboxedAreTextAtTheNarrowestWidth() async throws {
            try await withFixture(withModels: false) { f in
                let name = String(repeating: "very-long-server-name-", count: 5) + "end"
                let server = MCPServerConfig(name: name, transport: .stdio(MCPStdio(
                    command: "/nonexistent/" + String(repeating: "a-long-folder/", count: 8) + "mcp")),
                    sandbox: MCPSandbox(unsandboxed: true))
                f.app.updateMCP { $0.servers = [server] }
                await f.app.flushMCP()
                await f.app.mcp.restart(server.id)
                #expect(await waitUntil { if case .failed = f.app.mcp.status[server.id] { true } else { false } })
                let w = try window(f, width: Self.narrow)
                try await mcpTab(w)
                let base = "settings.mcp.row.\(server.name)"
                let status = try w.element(identifier: "\(base).status")
                let reason = MCPSettingsView.statusText(f.app.mcp.status[server.id], serverEnabled: true, masterEnabled: true)
                #expect(reason.hasPrefix("Failed: "))
                #expect(status.value == reason)
                #expect(status.visibleFrame.size.height == status.frame.size.height && status.frame.size.height > Pixels(20),
                        "the reason wraps, whole")
                #expect(visible(w, server.name), "VoiceOver reads the name before the facts and buttons")
                #expect(visible(w, "Unsandboxed"))
                let badge = try w.element(identifier: "\(base).unsandboxed")
                #expect(badge.frame.size.width > Pixels(60), "not cut")
                for id in ["unsandboxed", "status", "edit", "restart", "remove", "enabled"] {
                    try whole(w, "\(base).\(id)", within: Self.narrow - 24)
                }
                #expect(label(w, "\(base).remove") == "Remove \(server.name)")
                #expect(label(w, "\(base).restart") == "Restart \(server.name)")
                #expect(label(w, "\(base).edit") == "Edit \(server.name)")
            }
        }

        @Test func manyServersAllHaveTheirControls() async throws {
            try await withFixture(withModels: false) { f in
                f.app.updateMCP { $0.servers = (0..<30).map { self.off("server-\($0)") } }
                await f.app.flushMCP()
                let w = try window(f, width: Self.narrow, height: 600)
                try await mcpTab(w)
                for i in [0, 29] {
                    #expect(has(w, "settings.mcp.row.server-\(i).remove"))
                    #expect(hint(w, "settings.mcp.row.server-\(i).remove") == "Remove server-\(i)")
                }
            }
        }

        @Test func longPathsKeepTheirControlsAtTheNarrowestWidth() async throws {
            try await withFixture(withModels: false) { f in
                let long = "/Volumes/Archive/" + String(repeating: "a-very-long-folder-name/", count: 6) + "Notes"
                f.app.updatePermissions {
                    $0.scopes.readable = [long]
                    $0.rules[String(repeating: "a_very_long_tool_name_", count: 5)] = .always
                }
                let w = try window(f, width: Self.narrow)
                try await w.runUntil { has(w, "folder-remove-readable-0") }
                for id in ["folder-remove-readable-0", "folder-add-readable", "permission-level", "step-limit", "search-engine",
                           "rule-remove-" + String(repeating: "a_very_long_tool_name_", count: 5), "scope-shell",
                           "settings.permissions.sandbox", "deny-list-show", "clear-browser-data"] {
                    try whole(w, id, within: Self.narrow - 24)
                }
                #expect(label(w, "folder-remove-readable-0") == "Remove \(long) from the readable folders")
            }
        }

        @Test func oldExplanationsAreHelp() async throws {
            try await withFixture(withModels: false) { f in
                let w = try window(f)
                try await w.runUntil { has(w, "permission-level") }
                #expect(hint(w, "permission-level") == "What a new chat starts with. Each chat can change it.")
                #expect(hint(w, "settings.permissions.autoLoadImages") == PermissionsSettingsView.autoLoadImagesNote)
                #expect(hint(w, "deny-list-show") != nil)
                #expect(visible(w, PermissionsSettingsView.noRulesText))
                try await mcpTab(w)
                #expect(hint(w, "settings.mcp.alwaysLookUp") == "Off: a few small servers hand the model their tools directly. "
                    + "On: the model always asks for tools by name first, which keeps long chats lighter.")
                #expect(visible(w, "No MCP servers yet."))
                try await sheet(w, "settings.mcp.add", shows: "settings.mcp.editor.outside")
                #expect(has(w, "settings.mcp.editor.noTools"))
                try w.click(w.element(identifier: "settings.mcp.editor.cancel"))
                try await w.runUntil { !has(w, "settings.mcp.editor.cancel") }
                try await sheet(w, "settings.mcp.paste", shows: "settings.mcp.paste.text")
                #expect(visible(w, "The block most servers show in their README"))
                #expect(hint(w, "settings.mcp.paste.text") == MCPPasteSheet.exampleHelp)
                #expect(MCPPasteSheet.exampleHelp == "The block most servers show in their README, for example "
                    + "{\"mcpServers\": {\"name\": {\"command\": \u{2026}}}}.")
            }
        }

        @Test func warningsStayVisibleInTheEditor() async throws {
            try await withFixture(withModels: false) { f in
                f.app.updatePermissions { $0.scopes.sandbox = false }
                let w = try window(f)
                try await w.runUntil { has(w, "settings.permissions.sandboxOffNote") }
                #expect(visible(w, PermissionsSettingsView.sandboxOffNote))
                #expect(visible(w, PermissionsSettingsView.autoLoadImagesNote), "a warning is read before the switch is turned on")
                try await mcpTab(w)
                try await sheet(w, "settings.mcp.add", shows: "settings.mcp.editor.sandboxOff")
                #expect(visible(w, MCPServerEditor.sandboxOffEverywhere))
            }
        }

        /// The sheets are cut to the window, so their buttons are never outside it.
        @Test func sheetsFitTheSmallestWindow() async throws {
            try await withFixture(withModels: false) { f in
                let size = SettingsWindowController.minimumSize
                let w = try window(f, width: size.width.value, height: size.height.value)
                try await mcpTab(w)
                for (open, ids) in [("settings.mcp.add", ["settings.mcp.editor.cancel", "settings.mcp.editor.save"]),
                                    ("settings.mcp.paste", ["settings.mcp.paste.cancel", "settings.mcp.paste.add"])] {
                    try await sheet(w, open, shows: ids[0])
                    for id in ids {
                        let e = try w.element(identifier: id)
                        #expect(e.visibleFrame.size.width == e.frame.size.width && e.visibleFrame.size.height == e.frame.size.height, "\(id)")
                        #expect(e.frame.minX >= Pixels(0) && e.frame.maxX <= size.width && e.frame.maxY <= size.height, "\(id)")
                    }
                    try w.click(w.element(identifier: ids[0]))
                    try await w.runUntil { !has(w, ids[0]) }
                }
            }
        }

        @Test func aServerRestartingUnderItsSheetKeepsTheDraft() async throws {
            try await withFixture(withModels: false) { f in
                let server = MCPServerConfig(name: "fake", transport: .stdio(MCPStdio(
                    command: try MCPServerManagerTests.fakePath(), arguments: ["--tag", "settings-suite"])),
                    sandbox: MCPSandbox(unsandboxed: true), timeoutSeconds: 30)
                f.app.updateMCP { $0.servers = [server] }
                await f.app.flushMCP()
                #expect(await waitUntil { f.app.mcp.status[server.id] == .connected(tools: 3) })
                let w = try window(f)
                try await mcpTab(w)
                try await sheet(w, "settings.mcp.row.fake.edit", shows: "settings.mcp.tool.echo.safe")
                try reveal(w, "settings.mcp.editor.note")
                try w.typeText("more", into: w.element(identifier: "settings.mcp.editor.note"))
                await f.app.mcp.restart(server.id)
                w.tick()
                #expect(await waitUntil { f.app.mcp.status[server.id] == .connected(tools: 3) })
                w.tick()
                #expect(has(w, "settings.mcp.tool.echo.safe"))
                try w.click(w.element(identifier: "settings.mcp.editor.save"))
                try await w.runUntil { !has(w, "settings.mcp.editor.save") }
                #expect(f.app.mcpSettings.servers.first?.note == "more")
            }
        }

        @Test func secretValuesAreInNoHelpLabelOrValue() async throws {
            try await withFixture(withModels: false) { f in
                var server = off("api")
                let account = MCPSecrets.account(server: server.id, kind: "env", key: "TOKEN")
                server.transport = .stdio(MCPStdio(command: "/nonexistent/mcp", environment: ["TOKEN": .secret(account: account)]))
                try f.secrets.set("stored-zzz", for: account)
                f.app.updateMCP { $0.servers = [server] }
                let w = try window(f)
                try await mcpTab(w)
                try await sheet(w, "settings.mcp.row.api.edit", shows: "settings.mcp.editor.env.0.value")
                try w.typeText("typed-qqq", into: w.element(identifier: "settings.mcp.editor.env.0.value"))
                w.tick()
                let told = try w.elements { element in
                    [element.label, element.value, element.hint].compactMap { $0 }
                        .contains { $0.contains("zzz") || $0.contains("qqq") }
                }
                #expect(told.isEmpty)
            }
        }
    }
}

/// Colour never stands alone: each state has its own shape.
@MainActor
@Suite struct IconSwitchSymbolTests {
    @Test func onAndOffHaveDifferentSymbols() {
        for symbols in [IconSwitch.secret, IconSwitch.safe] { #expect(symbols.on != symbols.off) }
    }
}
