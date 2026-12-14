import Foundation

/// Ids the server hands out: `call_`, `resp_`, `msg_`, `rs_`, `fc_` and `chatcmpl-` plus 24 random `[A-Za-z0-9]` characters.
public enum ServeIDs {
    /// Tests set this to get repeatable ids.
    @TaskLocal public static var generator: (@Sendable (String) -> String)?

    private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789".utf8)

    public static func make(_ prefix: String) -> String {
        if let generator { return generator(prefix) }
        var rng = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: 24)
        for i in 0..<24 { bytes[i] = alphabet[Int(rng.next() % UInt64(alphabet.count))] }
        return prefix + String(decoding: bytes, as: UTF8.self)
    }
}

/// How a request ended, as the encoders see it.
public enum ServeFinish: Sendable {
    case completed(GenerateResult)
    /// The user pressed Stop in Bismuth. The result is nil when the engine never reported one.
    case stoppedInBismuth(GenerateResult?)
    case failed(ServeError)
}

public enum ServeHTTPStatus {
    /// 200 except for `.failed`, which uses the error's own status.
    public static func forNonStreaming(_ end: ServeFinish) -> Int {
        if case .failed(let e) = end { return e.status }
        return 200
    }
}

/// Small JSON writers shared by the encoders. They build text directly: this runs once per streamed delta.
enum ServeJSON {
    static func quote(_ s: String) -> String {
        var out = "\""
        out.reserveCapacity(s.utf8.count + 2)
        for u in s.unicodeScalars {
            switch u.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0..<0x20: out += String(format: "\\u%04x", u.value)
            default: out.unicodeScalars.append(u)
            }
        }
        out += "\""
        return out
    }

    /// The call's arguments as one JSON object string, keys sorted.
    static func arguments(_ args: [String: JSONValue]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(args) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
