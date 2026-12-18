import Foundation

/// Reads JSON-with-comments (Zed, OpenCode): `//` and `/* */` comments and trailing commas are dropped
/// outside strings, then the result goes through `JSONSerialization`. The root must be an object.
public enum LenientJSON {
    public struct NotAnObject: Swift.Error, Equatable {}

    public static func object(_ data: Data) throws -> [String: Any] {
        let cleaned = strip([UInt8](data))
        let value = try JSONSerialization.jsonObject(with: Data(cleaned))
        guard let object = value as? [String: Any] else { throw NotAnObject() }
        return object
    }

    private static func strip(_ bytes: [UInt8]) -> [UInt8] {
        let quote = UInt8(ascii: "\""), backslash = UInt8(ascii: "\\"), slash = UInt8(ascii: "/")
        let star = UInt8(ascii: "*"), comma = UInt8(ascii: ","), newline = UInt8(ascii: "\n")
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        var inString = false
        // Index in `out` of a comma not yet followed by a value token, if any.
        var pendingComma: Int?
        while i < bytes.count {
            let b = bytes[i]
            if inString {
                out.append(b)
                if b == backslash, i + 1 < bytes.count {
                    out.append(bytes[i + 1])
                    i += 1
                } else if b == quote {
                    inString = false
                }
                i += 1
                continue
            }
            if b == slash, i + 1 < bytes.count, bytes[i + 1] == slash {
                while i < bytes.count, bytes[i] != newline { i += 1 }
                continue
            }
            if b == slash, i + 1 < bytes.count, bytes[i + 1] == star {
                i += 2
                while i < bytes.count, !(bytes[i] == star && i + 1 < bytes.count && bytes[i + 1] == slash) { i += 1 }
                if i >= bytes.count { return bytes } // unterminated: let the JSON parser reject the original
                i += 2
                out.append(UInt8(ascii: " "))
                continue
            }
            switch b {
            case UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\r"), newline:
                out.append(b)
            case comma:
                pendingComma = out.count
                out.append(b)
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                if let p = pendingComma { out[p] = UInt8(ascii: " ") }
                pendingComma = nil
                out.append(b)
            default:
                pendingComma = nil
                if b == quote { inString = true }
                out.append(b)
            }
            i += 1
        }
        return out
    }
}
