import Foundation

/// What a picture's address in a model's answer points at.
public enum AnswerImageAddress: Equatable, Sendable {
    /// An `http` or `https` address.
    case web(URL)
    /// A file on this Mac (a `file://` URL or an absolute path).
    case local(URL)
    /// A `data:image/...;base64,...` URL, already decoded.
    case inline(mime: String, data: Data)
    case unsupported

    /// Sorts an address. Pure: nothing is read, resolved or fetched.
    public static func classify(_ raw: String) -> AnswerImageAddress {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("/"), !text.hasPrefix("//") { return .local(URL(fileURLWithPath: text)) }
        let lower = text.lowercased()
        if lower.hasPrefix("data:") { return classifyData(text) }
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased() else { return .unsupported }
        switch scheme {
        case "http", "https":
            guard let host = url.host, !host.isEmpty else { return .unsupported }
            return .web(url)
        case "file":
            let host = url.host?.lowercased() ?? ""
            guard host.isEmpty || host == "localhost", url.path.hasPrefix("/") else { return .unsupported }
            return .local(URL(fileURLWithPath: url.path))
        default:
            return .unsupported
        }
    }

    private static func classifyData(_ text: String) -> AnswerImageAddress {
        guard let comma = text.firstIndex(of: ",") else { return .unsupported }
        let head = text[text.index(text.startIndex, offsetBy: 5)..<comma].lowercased()
        let parts = head.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, parts.last == "base64", parts[0].hasPrefix("image/"), parts[0].count > 6 else {
            return .unsupported
        }
        let payload = String(text[text.index(after: comma)...]).filter { !$0.isWhitespace }
        guard let data = Data(base64Encoded: payload) else { return .unsupported }
        return .inline(mime: parts[0], data: data)
    }
}
