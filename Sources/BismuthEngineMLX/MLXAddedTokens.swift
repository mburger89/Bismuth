import Foundation

/// The added tokens of a `tokenizer.json`. The file can be tens of megabytes, nearly all of it the vocabulary, so it is
/// mapped and only the `added_tokens` array is parsed. The array stands near the front, so little of the file is read.
enum MLXAddedTokens {
    struct Tokens: Equatable {
        /// The special ones.
        var control: [String] = []
        var userDefined: [String] = []
    }

    /// nil when the file is missing or isn't what a tokenizer file looks like. Without the array there are no tokens.
    static func read(_ url: URL) -> Tokens? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        let found: Range<Int>?? = data.withUnsafeBytes { bytes in
            var scanner = Scanner(bytes: bytes)
            return scanner.value(of: "added_tokens")
        }
        guard let found else { return nil }
        guard let range = found else { return Tokens() }
        let slice = data.subdata(in: data.startIndex + range.lowerBound..<data.startIndex + range.upperBound)
        guard let entries = try? JSONSerialization.jsonObject(with: slice) as? [[String: Any]] else { return nil }
        var tokens = Tokens()
        for entry in entries {
            guard let content = entry["content"] as? String else { continue }
            if entry["special"] as? Bool == true {
                tokens.control.append(content)
            } else {
                tokens.userDefined.append(content)
            }
        }
        return tokens
    }

    /// Walks the top level of a JSON object, stepping over values without building them.
    private struct Scanner {
        let bytes: UnsafeRawBufferPointer
        var at = 0

        /// Where the value of a top-level key stands. `.some(nil)`: the object has no such key. nil: not an object, or cut off.
        mutating func value(of key: String) -> Range<Int>?? {
            guard take("{") else { return nil }
            if take("}") { return .some(nil) }
            while true {
                skipSpace()
                let start = at
                guard skipString() else { return nil }
                let name = bytes[start + 1..<at - 1]
                guard take(":") else { return nil }
                skipSpace()
                let from = at
                guard skipValue() else { return nil }
                if name.elementsEqual(key.utf8) { return .some(from..<at) }
                if take("}") { return .some(nil) }
                guard take(",") else { return nil }
            }
        }

        private func isNext(_ character: Unicode.Scalar) -> Bool {
            at < bytes.count && bytes[at] == UInt8(ascii: character)
        }

        private mutating func skipSpace() {
            while at < bytes.count, bytes[at] == 0x20 || bytes[at] == 0x0A || bytes[at] == 0x0D || bytes[at] == 0x09 { at += 1 }
        }

        private mutating func take(_ character: Unicode.Scalar) -> Bool {
            skipSpace()
            guard isNext(character) else { return false }
            at += 1
            return true
        }

        private mutating func skipString() -> Bool {
            guard isNext("\"") else { return false }
            at += 1
            while at < bytes.count {
                if isNext("\"") {
                    at += 1
                    return true
                }
                at += isNext("\\") ? 2 : 1
            }
            return false
        }

        private mutating func skipValue() -> Bool {
            if isNext("\"") { return skipString() }
            var depth = 0
            while at < bytes.count {
                if isNext("\"") {
                    guard skipString() else { return false }
                    continue
                }
                if isNext("{") || isNext("[") {
                    depth += 1
                } else if isNext("}") || isNext("]") {
                    // At depth 0 this closes the object around a number, true, false or null.
                    if depth == 0 { return true }
                    depth -= 1
                    if depth == 0 {
                        at += 1
                        return true
                    }
                } else if depth == 0, isNext(",") {
                    return true
                }
                at += 1
            }
            return false
        }
    }
}
