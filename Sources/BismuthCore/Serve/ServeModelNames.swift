import Foundation

/// The readable names the local server uses for models: lowercase, `[a-z0-9.]` with `-` between, unique across the catalogue.
public enum ServeModelNames {
    /// Maps each model id to its slug, in two passes so a newly listed model never renames one a client already uses.
    /// First the models found before added places and Hugging Face GGUF files existed (every source except `.folder` and Hugging Face
    /// GGUF files) get the names they get when only they exist: a clash gives every member its source's name
    /// as a suffix (`-lmstudio`, `-ollama`, `-hermes`, `-hf`), and members that still clash get `-2`, `-3` in the given order.
    /// Then the others, in the given order: the plain name when nobody has it and no other newcomer wants it, else with the
    /// source suffix (`-folder`, `-hf`), then `-2`, `-3`. No two models share a name.
    public static func slugs(_ models: [(id: String, displayName: String, source: ModelSource)]) -> [String: String] {
        var result: [String: String] = [:]
        let older = models.filter { !isNewcomer($0.id, $0.source) }
        let newer = models.filter { isNewcomer($0.id, $0.source) }
        var taken = Set<String>()
        for (model, name) in zip(older, uniqueNames(older)) {
            result[model.id] = name
            taken.insert(name)
        }
        var wanted: [String: Int] = [:]
        for model in newer { wanted[slug(model.displayName), default: 0] += 1 }
        for model in newer {
            let base = slug(model.displayName)
            var name = base
            if taken.contains(name) || wanted[base] != 1 {
                name = base + "-" + suffix(model.source)
                var count = 1
                while taken.contains(name) {
                    count += 1
                    name = "\(base)-\(suffix(model.source))-\(count)"
                }
            }
            taken.insert(name)
            if result[model.id] == nil { result[model.id] = name }
        }
        return result
    }

    /// Whether a model came with added places or Hugging Face GGUF files: a folder entry, or a Hugging Face GGUF file (MLX models are listed by repo).
    private static func isNewcomer(_ id: String, _ source: ModelSource) -> Bool {
        switch source {
        case .folder: true
        case .huggingFace: id.lowercased().hasSuffix(".gguf")
        default: false
        }
    }

    /// The names of `models` among themselves: a suffix for every member of a clash, then a counter.
    private static func uniqueNames(_ models: [(id: String, displayName: String, source: ModelSource)]) -> [String] {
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
        return named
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
