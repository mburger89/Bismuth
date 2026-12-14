import Foundation

/// A coding key for any string, used to look at the case name of a synthesized enum encoding.
struct AnyCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

extension KeyedDecodingContainer {
    /// Decodes an enum encoded as `{"caseName": {...}}`. A case name not in `knownCases` yields `fallback`
    /// instead of throwing; a known case that is malformed still throws.
    func decodeTolerant<T: Decodable>(_ type: T.Type, forKey key: Key, knownCases: Set<String>, fallback: T) throws -> T {
        let nested = try superDecoder(forKey: key)
        let names = try nested.container(keyedBy: AnyCodingKey.self).allKeys.map(\.stringValue)
        if let name = names.first, !knownCases.contains(name) { return fallback }
        return try T(from: nested)
    }
}
