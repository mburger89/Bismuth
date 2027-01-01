/// How a prompt with marks (``ControlTokenGuard``) becomes token ids. Engine-neutral: the engine passes its own encoder,
/// which reads control tokens as such.
package enum PieceEncoding {
    package enum Mode: Equatable, Sendable {
        /// A piece encodes on its own.
        case plain
        /// Encode prefix + piece and drop the prefix's ids: the tokenizer adds a space to every text it gets.
        case afterPrefix
        /// Last resort: U+200B in place of the mark.
        case hiddenCharacter
    }

    package static let prefixes = ["\n", "\r", "\t", "\u{1}"]
    package static let hidden = "\u{200B}"
    /// Tokens looked at when detecting.
    private static let sampled = 8

    /// Which mode the tokenizer needs, tried on the tails of a few of the listed tokens. Done once, at load.
    package static func detect<ID: Equatable>(tokens: [String], encode: (String) throws -> [ID]) rethrows -> Mode {
        var tails: [String] = []
        for token in tokens where token.unicodeScalars.dropFirst().first != nil {
            tails.append(String(token.unicodeScalars.dropFirst()))
            if tails.count == sampled { break }
        }
        guard !tails.isEmpty else { return .plain }
        tails.append("|x")
        for prefix in prefixes {
            let lead = try encode(prefix)
            guard !lead.isEmpty else { continue }
            var plain = true
            var fits = true
            for tail in tails {
                let whole = try encode(prefix + tail)
                guard whole.starts(with: lead) else {
                    fits = false
                    break
                }
                if try !encode(tail).elementsEqual(whole.dropFirst(lead.count)) { plain = false }
            }
            if fits { return plain ? .plain : .afterPrefix }
        }
        return .hiddenCharacter
    }

    /// The text split at the mark, empty pieces dropped. On unicode scalars: a combining mark after a cut would hide it
    /// inside one `Character`.
    package static func pieces(_ text: String, mark: Unicode.Scalar?) -> [String] {
        guard let mark else { return text.isEmpty ? [] : [text] }
        return text.unicodeScalars.split(separator: mark).map { String($0) }
    }

    /// The ids of `text`. Without a mark, one call with the whole text.
    package static func encode<ID: Equatable>(_ text: String, mark: Unicode.Scalar?, mode: Mode,
                                              encode: (String) throws -> [ID]) rethrows -> [ID] {
        guard let mark else { return try encode(text) }
        let pieces = pieces(text, mark: mark)
        switch mode {
        case .plain: return try pieces.flatMap(encode)
        case .hiddenCharacter: return try encode(pieces.joined(separator: hidden))
        case .afterPrefix: return try afterPrefix(pieces, encode: encode)
        }
    }

    /// A run of pieces encoded as one: a piece, and behind it those that no prefix fits.
    private struct Unit<ID> {
        var parts: [String]
        /// nil once a part was added.
        var ids: [ID]?
    }

    private static func afterPrefix<ID: Equatable>(_ pieces: [String], encode: (String) throws -> [ID]) rethrows -> [ID] {
        var leads: [(prefix: String, ids: [ID])] = []
        for prefix in prefixes { leads.append((prefix, try encode(prefix))) }
        var units: [Unit<ID>] = []
        for piece in pieces {
            if units.isEmpty {
                units.append(Unit(parts: [piece], ids: nil))
            } else if let ids = try after(piece, leads: leads, encode: encode) {
                try close(&units, leads: leads, encode: encode)
                units.append(Unit(parts: [piece], ids: ids))
            } else {
                units[units.count - 1].parts.append(piece)
                units[units.count - 1].ids = nil
            }
        }
        try close(&units, leads: leads, encode: encode)
        return units.flatMap { $0.ids ?? [] }
    }

    /// The ids of `text` behind the first prefix whose own ids lead the two together; nil when none does.
    private static func after<ID: Equatable>(_ text: String, leads: [(prefix: String, ids: [ID])],
                                             encode: (String) throws -> [ID]) rethrows -> [ID]? {
        for lead in leads where !lead.ids.isEmpty {
            let whole = try encode(lead.prefix + text)
            if whole.starts(with: lead.ids) { return Array(whole.dropFirst(lead.ids.count)) }
        }
        return nil
    }

    /// Encodes the last unit if parts were added to it; one that no prefix fits joins the one before. The first unit is
    /// encoded as it is.
    private static func close<ID: Equatable>(_ units: inout [Unit<ID>], leads: [(prefix: String, ids: [ID])],
                                             encode: (String) throws -> [ID]) rethrows {
        while var unit = units.last, unit.ids == nil {
            units.removeLast()
            let text = unit.parts.joined(separator: hidden)
            if units.isEmpty {
                unit.ids = try encode(text)
            } else {
                unit.ids = try after(text, leads: leads, encode: encode)
            }
            if unit.ids != nil {
                units.append(unit)
            } else {
                units[units.count - 1].parts += unit.parts
                units[units.count - 1].ids = nil
            }
        }
    }
}
