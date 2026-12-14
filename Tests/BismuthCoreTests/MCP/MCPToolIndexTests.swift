@testable import BismuthCore
import Foundation
import Testing

extension ProcessSuites {
    /// The index, the catalogue, the mode choice and the tools-in-use list. The 100-tool set is the fake server's own.
    @Suite struct MCPToolIndexTests {
        /// The fake's tools (`--tools count`), as the registry would expose them under server `fake`.
        static func fakeSpecs(_ count: Int, server: String = "fake") throws -> [ToolSpec] {
            let (out, _) = try FakeMCPSmokeTests.run(["--tools", "\(count)"], lines: [
                FakeMCPSmokeTests.initialize,
                #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
            ])
            return (out[1]["result"]?["tools"]?.arrayValue ?? []).map { tool in
                let name = tool["name"]?.stringValue ?? ""
                return spec(name, tool["description"]?.stringValue ?? "", schema: tool["inputSchema"] ?? .object([:]), server: server)
            }
        }

        static func spec(_ name: String, _ description: String, schema: JSONValue = .object(["type": .string("object")]),
                         server: String = "fake") -> ToolSpec {
            ToolSpec(name: name, description: description, parameters: schema, isReadOnly: false, group: .mcp,
                     origin: MCPOrigin(serverID: UUID(), server: server, tool: name, outsideContent: true, unsandboxed: false,
                                       readOnlyHint: nil))
        }

        @Test func findsCreateIssue() throws {
            let index = MCPToolIndex(try Self.fakeSpecs(100))
            #expect(index.search("open a new issue").first?.name == "create_issue")
            #expect(index.search("add two numbers").first?.name == "add")
            #expect(index.search("open a new issue").count == 5)
        }

        @Test func serverFilter() throws {
            let index = MCPToolIndex(try Self.fakeSpecs(10, server: "one") + (try Self.fakeSpecs(10, server: "two")))
            let all = index.search("issue", limit: 20)
            #expect(Set(all.compactMap { $0.origin?.server }) == ["one", "two"])
            let only = index.search("issue", server: "two", limit: 20)
            #expect(!only.isEmpty && only.allSatisfy { $0.origin?.server == "two" })
            #expect(index.search("issue", server: "nothing").isEmpty)
        }

        @Test func tokensSplitStemAndDropStopWords() {
            #expect(MCPToolIndex.tokens("createIssue_in the repo") == ["create", "issue", "repo"])
            #expect(MCPToolIndex.tokens("Searching issues, branches") == ["search", "issue", "branch"])
            #expect(MCPToolIndex.tokens("issues") == MCPToolIndex.tokens("issue"))
            #expect(MCPToolIndex.tokens("boxes") == MCPToolIndex.tokens("box"))
        }

        @Test func tiesBreakByName() {
            let index = MCPToolIndex([Self.spec("b_tool", "same words"), Self.spec("a_tool", "same words")])
            #expect(index.search("same words").map(\.name) == ["a_tool", "b_tool"])
        }

        @Test func renderFitsBudget() {
            let big = String(repeating: "word ", count: 200)
            let properties = JSONValue.object(["path": .object(["type": .string("string"), "description": .string(big),
                                                                "extra": .string("dropped")])])
            let specs = (0..<5).map { Self.spec("big_tool_\($0)", big, schema: .object(["type": .string("object"), "properties": properties,
                                                                                         "required": .array([.string("path")])])) }
            let text = MCPToolIndex.render(specs)
            #expect(text.count <= 4_800)
            #expect(text.hasPrefix("big_tool_0 (fake): "))
            // Whole tools only: every block that is there is complete.
            let blocks = text.components(separatedBy: "\n").filter { !$0.hasPrefix(" ") }
            #expect(blocks.count == text.components(separatedBy: "\n  parameters: ").count - 1)
            #expect(text.contains(#"{"properties":{"path":{"description":"#))
            #expect(!text.contains("dropped"))
            let tight = MCPToolIndex.render(specs, maxChars: 1_500)
            #expect(tight.count <= 1_500)
            #expect(tight.components(separatedBy: "\n  parameters: ").count - 1 == tight.components(separatedBy: "(fake): ").count - 1)
            #expect(MCPToolIndex.render(specs, maxChars: 1_500).count < text.count)
        }

        @Test func renderCutsDescriptionAndParameterText() {
            let long = String(repeating: "d", count: 400)
            let spec = Self.spec("t", long, schema: .object(["properties": .object(["p": .object([
                "type": .string("string"), "enum": .array([.string("a")]), "description": .string(String(repeating: "x", count: 200))])])]))
            let text = MCPToolIndex.render([spec])
            let first = text.components(separatedBy: "\n")[0]
            #expect(first == "t (fake): " + String(repeating: "d", count: 299) + "\u{2026}")
            #expect(text.contains(#""enum":["a"]"#))
            #expect(text.contains(String(repeating: "x", count: 79) + "\u{2026}"))
        }

        @Test func fiveHundredToolsUnder20ms() throws {
            #if DEBUG
            guard ProcessInfo.processInfo.environment["BISMUTH_PERF"] == "1" else { return }
            #endif
            let specs = (0..<500).map { i in
                Self.spec("tool_\(i)", "Find a \(["issue", "file", "branch"][i % 3]) number \(i) in the repository",
                          schema: .object(["properties": .object(["repo": .object([:]), "path": .object([:])])]))
            }
            let clock = ContinuousClock()
            let took = clock.measure {
                let index = MCPToolIndex(specs)
                _ = index.search("find the branch in the repository")
            }
            #expect(took <= .milliseconds(20))
        }

        // MARK: - Mode

        @Test func smallSetIsDirect() throws {
            let specs = try Self.fakeSpecs(3)
            #expect(MCPOfferMode.choose(mcpSpecs: specs, contextLength: 8_192, alwaysLookUp: false) == .direct)
        }

        @Test func largeSetIsLookup() throws {
            let specs = try Self.fakeSpecs(100)
            #expect(MCPOfferMode.choose(mcpSpecs: specs, contextLength: 8_192, alwaysLookUp: false) == .lookup)
        }

        @Test func alwaysLookUpForces() throws {
            let specs = try Self.fakeSpecs(3)
            #expect(MCPOfferMode.choose(mcpSpecs: specs, contextLength: 8_192, alwaysLookUp: true) == .lookup)
        }

        @Test func noToolsIsNone() {
            #expect(MCPOfferMode.choose(mcpSpecs: [], contextLength: 8_192, alwaysLookUp: true) == .none)
            #expect(MCPOfferMode.choose(mcpSpecs: [], contextLength: 8_192, alwaysLookUp: false) == .none)
        }

        // MARK: - Catalogue

        @Test func catalogueLines() {
            let text = MCPCatalogue.render([("fake", "A fake server", 100), ("long", String(repeating: "w", count: 300), 7)])
            let lines = text.components(separatedBy: "\n")
            #expect(lines[0] == "Tools from these MCP servers are not listed here. Call find_tools with what you need to get their names and parameters, then call them.")
            #expect(lines[1] == "- fake: A fake server (100 tools)")
            #expect(lines[2].count == 160 && lines[2].hasSuffix("\u{2026} (7 tools)"))
        }

        @Test func neverListedServerHasNoCount() {
            let text = MCPCatalogue.render([("new", "Just added", nil), ("old", "Listed", 4)])
            #expect(text.hasSuffix("- new: Just added\n- old: Listed (4 tools)"))
        }

        @Test func findToolsIsNeverATaskFact() {
            let find = ToolBlockRecord(call: ToolCall(id: "f", name: "find_tools", arguments: ["query": .string("x")]), status: .done,
                                       result: "add (fake): Adds\n  parameters: {}")
            let read = ToolBlockRecord(call: ToolCall(id: "r", name: "read_file", arguments: ["path": .string("/a")]), status: .done,
                                       result: "body")
            let facts = TaskFacts.facts(from: [.user(id: "u", text: "go"), .tool(id: "k1", record: find), .tool(id: "k2", record: read)],
                                        covering: nil)
            #expect(facts.map(\.tool) == ["read_file"])
        }

        @Test func catalogueLineSource() {
            #expect(MCPCatalogue.line(name: "n", note: " My note ", instructions: "Other.") == "My note")
            #expect(MCPCatalogue.line(name: "n", note: nil, instructions: "Reads the tracker. Use it often.") == "Reads the tracker.")
            #expect(MCPCatalogue.line(name: "n", note: "", instructions: "One sentence\nover two lines") == "One sentence over two lines.")
            #expect(MCPCatalogue.line(name: "n", note: nil, instructions: nil) == "n")
        }

        // MARK: - Tools in use

        private func block(_ id: String, _ name: String, result: String? = "ok", mcp: Bool = false) -> ChatBlock {
            let origin = mcp ? ToolOrigin(server: "fake", tool: name, outsideContent: true, unsandboxed: false) : nil
            return .tool(id: id, record: ToolBlockRecord(call: ToolCall(id: id, name: name, arguments: [:]), status: .done,
                                                         result: result, origin: origin))
        }

        @Test func toolsInUseFromCallsAndLookups() {
            let found = "create_issue (fake): Create\n  parameters: {}\nadd (fake): Adds\n  parameters: {}"
            let blocks = [block("1", "echo", mcp: true), block("2", "find_tools", result: found), block("3", "read_file"),
                          block("4", "echo", mcp: true), block("5", "find_tools", result: "No tools matched \"x\". Servers: fake.")]
            #expect(MCPToolsInUse.names(blocks) == ["create_issue", "add", "echo"])
        }

        @Test func toolsInUseKeepsNewestTen() {
            let blocks = (0..<14).map { block("\($0)", "t\($0)", mcp: true) }
            let names = MCPToolsInUse.names(blocks)
            #expect(names == (4..<14).map { "t\($0)" })
        }

        @Test func toolsInUseByRange() {
            let blocks = [block("1", "a", mcp: true), block("2", "b", mcp: true), block("3", "c", mcp: true)]
            let range = [BlockRange(first: "1", last: "2")]
            #expect(MCPToolsInUse.names(blocks, ranges: range, inside: true) == ["a", "b"])
            #expect(MCPToolsInUse.names(blocks, ranges: range, inside: false) == ["c"])
        }

        @Test func renderersPrintToolsInUse() {
            let live = TaskCardRenderer.renderLive(TaskCard(), contextLength: 8_192, toolsInUse: ["a", "b"])
            #expect(live?.contains("Tools in use: a, b") == true)
            #expect(TaskCardRenderer.renderLive(TaskCard(), contextLength: 8_192) == nil)
            #expect(TaskCardRenderer.renderPinned(TaskCard(), facts: [], contextLength: 8_192, toolsInUse: ["a"]) == "Tools in use: a")
        }
    }
}
