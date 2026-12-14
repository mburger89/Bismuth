import Foundation

/// The names MCP tools are shown to the model under.
public enum MCPToolNaming {
    static let maxLength = 64

    /// Names starting with this are the app's own page tools: the task card, page links and `recall` read them so.
    static let reservedPrefix = "web_"

    /// One exposed name per tool, in input order. A tool keeps its own name when it is unique among `tools`, not
    /// reserved and doesn't start with `web_`; otherwise it is `<server>_<tool>`. Characters outside `[A-Za-z0-9_-]`
    /// become `_`, names are cut to 64 characters, and a name that still clashes gets a numbered ending so every name is
    /// unique.
    public static func exposedNames(_ tools: [(server: String, tool: String)], reserved: Set<String>) -> [String] {
        var counts: [String: Int] = [:]
        for entry in tools { counts[entry.tool, default: 0] += 1 }
        var taken = reserved
        var out: [String] = []
        out.reserveCapacity(tools.count)
        for entry in tools {
            let toolName = entry.tool.isEmpty ? "tool" : entry.tool
            let plain = !entry.tool.isEmpty && counts[entry.tool] == 1 && !reserved.contains(entry.tool)
                && !clean(entry.tool).hasPrefix(reservedPrefix)
            let base = clean(plain ? toolName : "\(entry.server)_\(toolName)")
            var name = base
            var n = 2
            while taken.contains(name) {
                let suffix = "_\(n)"
                name = String(base.prefix(maxLength - suffix.count)) + suffix
                n += 1
            }
            taken.insert(name)
            out.append(name)
        }
        return out
    }

    private static func clean(_ raw: String) -> String {
        let mapped = raw.unicodeScalars.map { scalar -> Character in
            let ok = scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "-")
            return ok ? Character(scalar) : "_"
        }
        return String(String(mapped).prefix(maxLength))
    }
}
