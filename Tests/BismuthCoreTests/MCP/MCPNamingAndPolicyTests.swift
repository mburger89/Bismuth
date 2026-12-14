import Foundation
import ImageIO
import UniformTypeIdentifiers
import Testing
@testable import BismuthCore

@Suite struct MCPNamingAndPolicyTests {
    private let reserved: Set<String> = ["read_file", "run_shell", "task_update", "recall", "find_tools"]

    @Test func uniqueNamesKept() {
        #expect(MCPToolNaming.exposedNames([("srv", "echo")], reserved: reserved) == ["echo"])
    }

    @Test func clashPrefixed() {
        let names = MCPToolNaming.exposedNames([("a", "search"), ("b", "search"), ("a", "other")], reserved: reserved)
        #expect(names == ["a_search", "b_search", "other"])
    }

    @Test func reservedPrefixed() {
        #expect(MCPToolNaming.exposedNames([("srv", "read_file")], reserved: reserved) == ["srv_read_file"])
    }

    /// The app reads `web_*` as its own page tools (task card verbs, page links, recall), so an MCP tool never keeps such
    /// a name, even one that only becomes `web_…` once cleaned.
    @Test func webPrefixIsReserved() {
        let names = MCPToolNaming.exposedNames([("srv", "web_fetch"), ("srv", "web.search"), ("srv", "webhook")],
                                               reserved: reserved)
        #expect(names == ["srv_web_fetch", "srv_web_search", "webhook"])
    }

    @Test func sanitizedAndCut() {
        #expect(MCPToolNaming.exposedNames([("srv", "weird.tool name!")], reserved: reserved) == ["weird_tool_name_"])
        let long = String(repeating: "x", count: 100)
        let names = MCPToolNaming.exposedNames([("a", long), ("b", long), ("c", long.prefix(64) + "y")], reserved: reserved)
        #expect(names.allSatisfy { $0.count <= 64 })
        #expect(Set(names).count == 3)
    }

    private func mcpSpec(server: String = "srv", tool: String = "echo", safe: Bool = false) -> ToolSpec {
        ToolSpec(name: tool, description: "", parameters: .object([:]), isReadOnly: safe, group: .mcp,
                 origin: MCPOrigin(serverID: UUID(), server: server, tool: tool, outsideContent: true, unsandboxed: false,
                                   readOnlyHint: safe ? true : nil))
    }

    private func settings(_ rules: [String: ToolRule] = [:], shell: Bool = true, network: Bool = true) -> PermissionSettings {
        var s = PermissionSettings.defaults(home: URL(fileURLWithPath: "/tmp"))
        s.rules = rules
        s.scopes.shell = shell
        s.scopes.network = network
        return s
    }

    @Test func ruleKeys() {
        #expect(mcpSpec().ruleKey == "mcp:srv/echo")
        #expect(PermissionSettings.serverRuleKey("srv") == "mcp:srv")
        let builtin = ToolSpec(name: "read_file", description: "", parameters: .object([:]), isReadOnly: true, group: .files)
        #expect(builtin.ruleKey == "read_file")
    }

    @Test func serverRuleApplies() {
        let spec = mcpSpec()
        let never = settings(["mcp:srv": .never])
        #expect(PermissionPolicy.decide(spec, settings: never, level: .trusted, tainted: false)
            == .deny(reason: "Blocked by your rule for the srv server."))
        #expect(PermissionPolicy.offeredTools([spec], settings: never, level: .trusted).isEmpty)
        let toolNever = settings(["mcp:srv/echo": .never])
        #expect(PermissionPolicy.offeredTools([spec], settings: toolNever, level: .trusted).isEmpty)
        let mixed = settings(["mcp:srv": .ask, "mcp:srv/echo": .always])
        #expect(PermissionPolicy.decide(spec, settings: mixed, level: .askFirst, tainted: false) == .run)
        #expect(PermissionPolicy.decide(mcpSpec(tool: "other"), settings: mixed, level: .askFirst, tainted: false) == .ask(reason: nil))
        #expect(PermissionPolicy.offeredTools([spec], settings: mixed, level: .trusted).count == 1)
    }

    @Test func serverNeverBeatsEveryToolRule() {
        let spec = mcpSpec()
        for toolRule in [ToolRule.always, .ask] {
            let s = settings(["mcp:srv": .never, "mcp:srv/echo": toolRule])
            #expect(PermissionPolicy.decide(spec, settings: s, level: .trusted, tainted: false)
                == .deny(reason: "Blocked by your rule for the srv server."))
            #expect(PermissionPolicy.decide(spec, settings: s, level: .fullAccess, tainted: false)
                == .deny(reason: "Blocked by your rule for the srv server."))
            #expect(PermissionPolicy.offeredTools([spec], settings: s, level: .trusted).isEmpty)
        }
        // A tool never still reads as the tool's own rule.
        let own = settings(["mcp:srv/echo": .never])
        #expect(PermissionPolicy.decide(spec, settings: own, level: .trusted, tainted: false)
            == .deny(reason: "Blocked by your rule for echo."))
    }

    @Test func outsideTaintWording() {
        let d = PermissionPolicy.decide(mcpSpec(safe: true), settings: settings(), level: .trusted, tainted: true,
                                        taintedByWeb: false)
        #expect(d == .ask(reason: "Asking because this reply read outside content."))
    }

    @Test func emptyToolNameGetsAName() {
        let names = MCPToolNaming.exposedNames([("srv", ""), ("srv", ""), ("srv", "srv_tool")], reserved: [])
        #expect(names.first == "srv_tool")
        #expect(Set(names).count == 3 && names.allSatisfy { !$0.isEmpty })
    }

    @Test func safeOnlyWhenMarked() {
        let s = settings()
        // The server's own hint alone does not make a tool safe.
        var hinted = mcpSpec()
        hinted.origin?.readOnlyHint = true
        #expect(PermissionPolicy.decide(hinted, settings: s, level: .trusted, tainted: false) == .ask(reason: nil))
        #expect(PermissionPolicy.decide(mcpSpec(safe: true), settings: s, level: .trusted, tainted: false) == .run)
    }

    @Test func taintedAsksEvenSafe() {
        let d = PermissionPolicy.decide(mcpSpec(safe: true), settings: settings(), level: .trusted, tainted: true,
                                        readLocalData: true)
        #expect(d == .ask(reason: "Asking because this reply read web content."))
    }

    @Test func mcpGroupIgnoresShellAndNetworkSwitches() {
        let s = settings(shell: false, network: false)
        #expect(PermissionPolicy.decide(mcpSpec(safe: true), settings: s, level: .trusted, tainted: false) == .run)
        #expect(PermissionPolicy.offeredTools([mcpSpec()], settings: s, level: .trusted).count == 1)
    }

    @Test func allowAlwaysWritesRuleKey() async throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mcp-policy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PermissionsStore(file: dir.appendingPathComponent("permissions.json"), home: dir)
        try await store.addAlwaysRule(for: mcpSpec().ruleKey)
        #expect(await store.settings.rules["mcp:srv/echo"] == .always)
    }

    @Test func oldToolRecordsStillDecode() throws {
        let json = #"{"call":{"id":"1","name":"x","arguments":{}},"status":"done"}"#
        let record = try JSONDecoder().decode(ToolBlockRecord.self, from: Data(json.utf8))
        #expect(record.origin == nil)
        let origin = ToolOrigin(server: "s", tool: "t", outsideContent: true, unsandboxed: false)
        let round = try JSONDecoder().decode(ToolBlockRecord.self, from: JSONEncoder().encode(
            ToolBlockRecord(call: record.call, status: .done, origin: origin)))
        #expect(round.origin == origin)
    }

    // MARK: result mapping

    static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==") ?? Data()

    @Test func resultMapping() {
        let url = URL(fileURLWithPath: "/tmp/x.jpg")
        let r = MCPCallResult(content: [.text("a"), .image(Self.png, mimeType: "image/png"), .text("b"),
                                        .image(Self.png, mimeType: "image/png"), .other(#"{"type":"audio"}"#)])
        let out = MCPResultMapping.output(r, budgetTokens: 100) { _, _ in url }
        #expect(out.text == "a\n\nb\n\n[1 more image]\n\n[1 audio item omitted]")
        #expect(out.imageForModel == url && !out.isError)
        let blind = MCPResultMapping.output(r, budgetTokens: 100, canSeeImages: false) { _, _ in url }
        #expect(blind.imageForModel == nil && blind.text.contains("[image omitted: the model can't see images]"))
        let structured = MCPResultMapping.output(MCPCallResult(content: [], structured: .object(["ok": .bool(true)]), isError: true),
                                                 budgetTokens: 100) { _, _ in url }
        #expect(structured.text.contains("\"ok\"") && structured.isError)
        let big = MCPResultMapping.output(MCPCallResult(content: [.text(String(repeating: "z", count: 10_000))]), budgetTokens: 100) { _, _ in url }
        #expect(big.text.hasPrefix(String(repeating: "z", count: 400) + "\n[... cut 9600 characters"))
    }

    @Test func omittedNotesStayInBudget() {
        let budget = 100
        let bound = budget * 4 + 100
        let many = MCPCallResult(content: (0..<10_000).map { _ in .other(#"{"type":"resource_link"}"#) })
        let a = MCPResultMapping.output(many, budgetTokens: budget) { _, _ in URL(fileURLWithPath: "/x") }
        #expect(a.text == "[10000 resource_link items omitted]")
        let huge = String(repeating: "a", count: 1_000_000)
        let b = MCPResultMapping.output(MCPCallResult(content: [.other(#"{"type":"\#(huge)"}"#)]), budgetTokens: budget) { _, _ in URL(fileURLWithPath: "/x") }
        #expect(b.text.count <= bound)
        let distinct = MCPCallResult(content: (0..<2_000).map { .other(#"{"type":"t\#($0)"}"#) }
            + [.text(String(repeating: "q", count: 5_000))])
        let c = MCPResultMapping.output(distinct, budgetTokens: budget) { _, _ in URL(fileURLWithPath: "/x") }
        #expect(c.text.count <= bound)
        #expect(c.text.contains("[1995 other items omitted]"))
    }

    @Test func imagesAreCheckedBeforeSaving() {
        let png = Self.png
        var saved: [String] = []
        let save: (Data, String) throws -> URL = { _, ext in saved.append(ext); return URL(fileURLWithPath: "/x.\(ext)") }
        let good = MCPResultMapping.output(MCPCallResult(content: [.image(png, mimeType: "image/png")]), budgetTokens: 100, saveImage: save)
        #expect(saved == ["png"] && good.imageForModel != nil)
        for bytes in [Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="1" height="1"/>"#.utf8), Data([1, 2, 3, 4])] {
            saved = []
            let bad = MCPResultMapping.output(MCPCallResult(content: [.image(bytes, mimeType: "image/png")]), budgetTokens: 100, saveImage: save)
            #expect(saved.isEmpty && bad.imageForModel == nil)
            #expect(bad.text == "[image omitted: not a supported image]")
        }
    }

    @Test func heicIsConvertedToPNG() throws {
        let context = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let image = try #require(context.makeImage())
        let encoded = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(encoded, UTType.heic.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        try #require(CGImageDestinationFinalize(dest))
        var savedBytes = Data()
        var savedExt = ""
        let out = MCPResultMapping.output(MCPCallResult(content: [.image(encoded as Data, mimeType: "image/heic")]), budgetTokens: 100) { data, ext in
            savedBytes = data; savedExt = ext
            return URL(fileURLWithPath: "/x.\(ext)")
        }
        #expect(out.imageForModel != nil && savedExt == "png")
        let source = try #require(CGImageSourceCreateWithData(savedBytes as CFData, nil))
        #expect(CGImageSourceGetType(source) as String? == "public.png")
    }
}
