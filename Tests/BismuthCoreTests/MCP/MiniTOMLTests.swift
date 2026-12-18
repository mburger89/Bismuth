@testable import BismuthCore
import Foundation
import Testing

@Suite struct MiniTOMLTests {
    @Test func codexMcpTables() throws {
        let text = "[mcp_servers.docs]\ncommand = \"npx\"\nargs = [\"-y\", \"docs-mcp\"]\n[mcp_servers.docs.env]\nTOKEN_NAME = \"x\"\n[mcp_servers.web]\nurl = \"https://e.example/mcp\"\nbearer_token_env_var = \"WEB_TOKEN\"\nenabled = false"
        let root = try MiniTOML.parse(text)
        let servers = root["mcp_servers"] as? [String: Any]
        let docs = servers?["docs"] as? [String: Any]
        #expect(docs?["command"] as? String == "npx")
        #expect(docs?["args"] as? [String] == ["-y", "docs-mcp"])
        #expect((docs?["env"] as? [String: Any])?["TOKEN_NAME"] as? String == "x")
        let web = servers?["web"] as? [String: Any]
        #expect(web?["enabled"] as? Bool == false)
        #expect(web?["url"] as? String == "https://e.example/mcp")
    }

    @Test func inlineTablesAndEscapes() throws {
        let root = try MiniTOML.parse("h = { \"X-Key\" = \"a\\\"b\" }\ns = 'lit\\n'\nu = \"\\u00e9\\t\\\\\"")
        #expect((root["h"] as? [String: Any])?["X-Key"] as? String == "a\"b")
        #expect(root["s"] as? String == "lit\\n")
        #expect(root["u"] as? String == "é\t\\")
    }

    @Test func dottedKeysCommentsNumbersAndMultiline() throws {
        let text = "# top\na.b = 5 # c\nn = -3\nml = \"\"\"\nline1\nline2\"\"\"\nt = [{ k = 1 }, { k = 2 }]\n"
        let root = try MiniTOML.parse(text)
        #expect((root["a"] as? [String: Any])?["b"] as? Int == 5)
        #expect(root["n"] as? Int == -3)
        #expect(root["ml"] as? String == "line1\nline2")
        #expect((root["t"] as? [Any])?.count == 2)
    }

    @Test func arrayOfTablesThrowsUnsupported() {
        #expect(throws: MiniTOML.Error.unsupported(line: 2)) { try MiniTOML.parse("a = 1\n[[x]]\nb = 2") }
        #expect(throws: MiniTOML.Error.unsupported(line: 1)) { try MiniTOML.parse("d = 1979-05-27") }
        #expect(throws: MiniTOML.Error.unsupported(line: 1)) { try MiniTOML.parse("f = 1.5") }
    }

    @Test func malformedThrows() {
        #expect(throws: MiniTOML.Error.malformed(line: 1)) { try MiniTOML.parse("a = \"open") }
        #expect(throws: MiniTOML.Error.malformed(line: 2)) { try MiniTOML.parse("a = 1\nb") }
    }

    @Test func hugeDottedKeysThrowNotCrash() {
        let long = Array(repeating: "a", count: 100_000).joined(separator: ".")
        #expect(throws: MiniTOML.Error.self) { try MiniTOML.parse("[\(long)]") }
        #expect(throws: MiniTOML.Error.self) { try MiniTOML.parse("\(long) = 1") }
        #expect(throws: MiniTOML.Error.self) { try MiniTOML.parse("h = { \(long) = 1 }") }
    }

    @Test func duplicateKeysThrowWhateverTheValue() {
        #expect(throws: MiniTOML.Error.malformed(line: 2)) { try MiniTOML.parse("a = 1\na = { x = 1 }") }
        #expect(throws: MiniTOML.Error.malformed(line: 4)) { try MiniTOML.parse("[a.env]\nx = 1\n[a]\nenv = { y = 2 }") }
        #expect(throws: MiniTOML.Error.malformed(line: 2)) { try MiniTOML.parse("a = 1\na = 2") }
    }

    @Test func garbageThrowsNotCrashes() {
        var rng = SplitMix(seed: 42)
        let alphabet = Array("[]{}=\"'\\#.,\n \tabc019-+:\u{e9}".utf8)
        for i in 0..<100 {
            let n = Int(rng.next() % 80)
            var bytes: [UInt8] = []
            for _ in 0..<n {
                bytes.append(i % 2 == 0 ? UInt8(truncatingIfNeeded: rng.next()) : alphabet[Int(rng.next() % UInt64(alphabet.count))])
            }
            let text = String(decoding: bytes, as: UTF8.self)
            _ = try? MiniTOML.parse(text)
            _ = try? LenientJSON.object(Data(bytes))
        }
    }
}

struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
