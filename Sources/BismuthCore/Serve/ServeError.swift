import Foundation

/// One error the local model server sends. `body()` is the OpenAI error shape:
/// `{"error":{"message":…,"type":…,"param":null,"code":…}}`.
public struct ServeError: Error, Equatable, Sendable {
    public var status: Int
    public var type: String
    public var code: String
    public var message: String
    public var retryAfter: Int?

    public init(status: Int, type: String, code: String, message: String, retryAfter: Int? = nil) {
        self.status = status
        self.type = type
        self.code = code
        self.message = message
        self.retryAfter = retryAfter
    }

    public func body() -> Data {
        struct Inner: Encodable {
            let message: String
            let type: String
            let code: String
            let param: String? = nil
            enum CodingKeys: String, CodingKey { case message, type, param, code }
            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                try c.encode(message, forKey: .message)
                try c.encode(type, forKey: .type)
                try c.encodeNil(forKey: .param)
                try c.encode(code, forKey: .code)
            }
        }
        struct Outer: Encodable { let error: Inner }
        let outer = Outer(error: Inner(message: message, type: type, code: code))
        return (try? JSONEncoder().encode(outer)) ?? Data("{\"error\":{}}".utf8)
    }

    private static let invalid = "invalid_request_error"

    public static func invalidRequest(_ message: String, code: String = "invalid_request_error") -> ServeError {
        ServeError(status: 400, type: invalid, code: code, message: message)
    }

    public static func notFound(path: String) -> ServeError {
        ServeError(status: 404, type: invalid, code: "not_found", message: "Bismuth has nothing at \(path).")
    }

    public static func modelNotFound(_ name: String) -> ServeError {
        ServeError(status: 404, type: invalid, code: "model_not_found",
                   message: "Bismuth has no model called \"\(name)\". Ask GET /v1/models for the list.")
    }

    public static func modelNotAvailable(_ model: String, reason: String) -> ServeError {
        ServeError(status: 400, type: invalid, code: "model_not_available",
                   message: "\(model) isn't offered to other apps: \(reason)")
    }

    public static func unauthorized() -> ServeError {
        ServeError(status: 401, type: invalid, code: "invalid_api_key",
                   message: "Missing or wrong API key. Send it as Authorization: Bearer <key>.")
    }

    public static func forbidden(_ message: String, code: String = "forbidden") -> ServeError {
        ServeError(status: 403, type: invalid, code: code, message: message)
    }

    public static func unsupportedMedia() -> ServeError {
        ServeError(status: 415, type: invalid, code: "unsupported_media_type",
                   message: "Send the request body as Content-Type: application/json.")
    }

    public static func tooLarge(limit: Int) -> ServeError {
        ServeError(status: 413, type: invalid, code: "request_too_large",
                   message: "The request body is larger than the \(limit / 1_048_576) MB limit.")
    }

    public static func headersTooLarge() -> ServeError {
        ServeError(status: 431, type: invalid, code: "headers_too_large",
                   message: "The request headers are larger than 64 KB.")
    }

    public static func overloaded(_ message: String = "Bismuth already has 8 requests waiting. Try again shortly.") -> ServeError {
        ServeError(status: 503, type: "server_error", code: "server_is_overloaded", message: message, retryAfter: 5)
    }

    public static func serverStopping() -> ServeError {
        ServeError(status: 503, type: "server_error", code: "server_stopping", message: "Bismuth stopped serving.")
    }

    public static func contextFull(model: String, tokens: Int) -> ServeError {
        ServeError(status: 400, type: invalid, code: "context_length_exceeded",
                   message: "The prompt is longer than \(model)'s context (\(tokens) tokens). Raise Context length for \(model) in Bismuth's model settings.")
    }

    public static func loadFailed(_ message: String) -> ServeError {
        ServeError(status: 500, type: "server_error", code: "server_error", message: message)
    }

    public static func engine(_ message: String) -> ServeError {
        ServeError(status: 500, type: "server_error", code: "server_error", message: message)
    }

    public static func storedResponses() -> ServeError {
        invalidRequest("Bismuth doesn't store responses; send the full input.")
    }

    public static func imageNotInline() -> ServeError {
        invalidRequest("Bismuth only takes images sent inline as data: URLs.")
    }
}
