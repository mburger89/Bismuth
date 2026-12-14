import Foundation

/// The readable names the local server uses for models: lowercase, `[a-z0-9.]` with `-` between, unique across the catalogue.
public enum ServeModelNames {
    /// Maps each model id to its slug. A clash gives every member of the clash group its source's name as a suffix
    /// (`-lmstudio`, `-ollama`, `-hermes`, `-folder`, `-hf`); members that still clash get `-2`, `-3` in the given (catalogue) order.
    public static func slugs(_ models: [(id: String, displayName: String, source: ModelSource)]) -> [String: String] {
        let bases = models.map { slug($0.displayName) }
        var counts: [String: Int] = [:]
        for base in bases { counts[base, default: 0] += 1 }
        var named = models.enumerated().map { index, model in
            counts[bases[index]] == 1 ? bases[index] : bases[index] + "-" + suffix(model.source)
        }
        var seen: [String: Int] = [:]
        for index in named.indices {
            let name = named[index]
            let count = (seen[name] ?? 0) + 1
            seen[name] = count
            if count > 1 { named[index] = "\(name)-\(count)" }
        }
        return Dictionary(zip(models.map(\.id), named), uniquingKeysWith: { first, _ in first })
    }

    static func slug(_ name: String) -> String {
        var out = ""
        var pendingDash = false
        for scalar in name.lowercased().unicodeScalars {
            let ok = (scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9") || scalar == "."
            if ok {
                if pendingDash, !out.isEmpty { out.append("-") }
                pendingDash = false
                out.unicodeScalars.append(scalar)
            } else {
                pendingDash = true
            }
        }
        return out.isEmpty ? "model" : out
    }

    private static func suffix(_ source: ModelSource) -> String {
        switch source {
        case .lmStudio: "lmstudio"
        case .ollama: "ollama"
        case .hermes: "hermes"
        case .folder: "folder"
        case .huggingFace: "hf"
        }
    }
}
