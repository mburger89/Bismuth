// Copied from Alloy Sources/AlloyCore/Logging/AlloyLog.swift at ff5563e
import Foundation
#if canImport(os)
import os
#endif

/// Bismuth's system logging: the unified log on macOS, subsystem `dev.bismuth`, one category per area.
///
/// Read it with `log stream --predicate 'subsystem == "dev.bismuth"' --level info`, `log show --last 1h --predicate
/// 'subsystem == "dev.bismuth"'`, or in Console.app. Nothing here creates or rotates a file, and a call nobody is reading
/// costs a few instructions: the format string is built at compile time and the arguments are only serialised for a
/// reader.
///
/// Levels. `error`: a failure the user would want to know about (a server that died, a save that failed). `notice`: a
/// state change (started, stopped, connected). `debug`: detail, not kept unless the user turns it on.
///
/// Privacy. A dynamic `String` is private by default and shows as `<private>`; a call site marks `privacy: .public`
/// only for values that carry no path, alias, host name, file or chat text, tool output, environment value or token.
/// Paths, aliases and host names are never `.public`. Never log on a per-frame, per-keystroke, per-scroll or
/// per-file-in-a-walk path; a burst site (a server being restarted) logs once per state change.
public enum BismuthLog {
    public static let subsystem = "dev.bismuth"

    public enum Category: String, CaseIterable, Sendable {
        case engine, models, chat, storage, ui
    }

    /// The logger of `category`. Cached, so calling it at each site is cheap.
    public static func logger(_ category: Category) -> BismuthLogger { loggers[category] ?? BismuthLogger(subsystem: subsystem, category: category.rawValue) }

    private static let loggers: [Category: BismuthLogger] = {
        var table: [Category: BismuthLogger] = [:]
        for category in Category.allCases { table[category] = BismuthLogger(subsystem: subsystem, category: category.rawValue) }
        return table
    }()
}

#if canImport(os)
/// On macOS this is `os.Logger` itself: the same compiler-checked interpolation and privacy API
/// (`\(value, privacy: .public)`), with no wrapper layer, so a call is exactly an `os.Logger` call.
public typealias BismuthLogger = Logger
#else
/// Elsewhere (the Linux daemon, Plan 5): the same method names and `privacy:` interpolation, writing one line to
/// stderr, `bismuth[<category>] <level>: <message>`. A private value (a `String` by default) is written as `<private>`.
public struct BismuthLogger: Sendable {
    let category: String

    public init(subsystem: String, category: String) { self.category = category }

    public func debug(_ message: BismuthLogMessage) { write("debug", message) }
    public func info(_ message: BismuthLogMessage) { write("info", message) }
    public func notice(_ message: BismuthLogMessage) { write("notice", message) }
    public func error(_ message: BismuthLogMessage) { write("error", message) }
    public func fault(_ message: BismuthLogMessage) { write("fault", message) }

    private func write(_ level: String, _ message: BismuthLogMessage) {
        // stderr-ok: the non-Darwin logging backend itself
        FileHandle.standardError.write(Data("bismuth[\(category)] \(level): \(message.text)\n".utf8))
    }
}

public struct BismuthLogPrivacy: Sendable {
    enum Kind { case `public`, `private`, auto }
    let kind: Kind
    public static let `public` = BismuthLogPrivacy(kind: .public)
    public static let `private` = BismuthLogPrivacy(kind: .private)
    public static let sensitive = BismuthLogPrivacy(kind: .private)
    public static let auto = BismuthLogPrivacy(kind: .auto)
}

public struct BismuthLogMessage: ExpressibleByStringInterpolation, Sendable {
    let text: String

    public init(stringLiteral value: String) { text = value }
    public init(stringInterpolation: Interpolation) { text = stringInterpolation.text }

    public struct Interpolation: StringInterpolationProtocol {
        var text = ""
        public init(literalCapacity: Int, interpolationCount: Int) {}
        public mutating func appendLiteral(_ literal: String) { text += literal }
        /// `privacy: .auto` redacts a `String` (os.Logger's default) and shows numbers and other values.
        public mutating func appendInterpolation<T>(_ value: @autoclosure () -> T, privacy: BismuthLogPrivacy = .auto) {
            let v = value()
            let redact = privacy.kind == .private || (privacy.kind == .auto && v is String)
            text += redact ? "<private>" : "\(v)"
        }
    }
}
#endif
