import BismuthCore
import Foundation

extension AppModel {
    /// The model `/model <query>` switches to. The query and the names are lowercased with everything but letters and
    /// digits dropped, then tried as an exact name or id, a name prefix, all the query's words contained in the name, and last in the file name. Ties go to
    /// the first in `models`; models that can't be chosen (offline, too big, a missing part) are skipped.
    func bestModelMatch(_ query: String, includeUnusable: Bool = false) -> ModelEntry? {
        let wanted = Self.squash(query)
        guard !wanted.isEmpty else { return nil }
        let words = query.split { !$0.isLetter && !$0.isNumber }.map { Self.squash(String($0)) }.filter { !$0.isEmpty }
        let usable = includeUnusable ? models : models.filter { row(for: $0).disabledReason == nil }
        let named = usable.map { ($0, Self.squash($0.displayName)) }
        return usable.first { Self.squash($0.displayName) == wanted || Self.squash($0.id) == wanted }
            ?? named.first { $0.1.hasPrefix(wanted) }?.0
            ?? named.first { name in words.allSatisfy { name.1.contains($0) } }?.0
            ?? usable.first { Self.fileNameMatches($0, words: words) }
    }

    /// Whether all the words are in the file name without its quant suffix. An Ollama blob is named by its hash, which says
    /// nothing about the model, so it never matches.
    static func fileNameMatches(_ model: ModelEntry, words: [String]) -> Bool {
        guard model.source != .ollama else { return false }
        let stem = squash(ModelCatalog.strippedStem(model.fileURL.lastPathComponent))
        return words.allSatisfy { stem.contains($0) }
    }

    private static func squash(_ text: String) -> String {
        String(text.lowercased().filter { $0.isLetter || $0.isNumber })
    }
}
