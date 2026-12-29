import Foundation

/// Thread-safe state the connection's callbacks (which are `@Sendable` and synchronous) write into.
private final class MCPCallbackState: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    private var toolsChanged: (@Sendable () -> Void)?

    static let maxBadLines = 50

    /// A stored line is cut to this many bytes of the original (plus `…`), so 50 lines stay small.
    static let maxLineBytes = 4000

    func addBadLine(_ data: Data) {
        let cut = data.count > Self.maxLineBytes
        var text = String(decoding: data.prefix(Self.maxLineBytes), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if cut { text += "…" }
        guard !text.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        lines.append(text)
        if lines.count > Self.maxBadLines { lines.removeFirst(lines.count - Self.maxBadLines) }
    }

    var badLines: [String] { lock.lock(); defer { lock.unlock() }; return lines }

    func setToolsChanged(_ handler: (@Sendable () -> Void)?) { lock.lock(); toolsChanged = handler; lock.unlock() }

    func fireToolsChanged() {
        lock.lock(); let handler = toolsChanged; lock.unlock()
        handler?()
    }
}

/// Talks MCP (JSON-RPC) to one server over a byte channel.
public actor MCPClient {
    public static let protocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26"]
    /// Accepted from stdio servers only: older SDKs still speak it, and for a tools-only client over stdio the
    /// differences don't matter. Over HTTP its transport (HTTP+SSE) differs, so it stays unsupported there.
    public static let stdioOnlyVersions = ["2024-11-05"]
    public static let cancelReason = "Stopped by the user"
    private static let maxListPages = 1000

    private let channel: any RPCByteChannel
    private let framing: RPCWireFraming
    private let initializeTimeout: Duration
    private let connection: JSONRPCConnection
    private let state = MCPCallbackState()
    private var started = false

    public init(channel: any RPCByteChannel, framing: RPCWireFraming, initializeTimeout: Duration = .seconds(30)) {
        self.channel = channel
        self.framing = framing
        self.initializeTimeout = initializeTimeout
        let state = state
        connection = JSONRPCConnection(channel: channel, requestTimeout: .seconds(120), framing: framing,
                                       cancelStyle: .mcp(userReason: Self.cancelReason),
                                       onBadFrame: { state.addBadLine($0) })
    }

    /// The last 50 lines the server wrote to stdout that were not JSON.
    public var badLines: [String] { state.badLines }

    /// True once the incoming stream broke (a framing error): whatever the process does next, it did not crash.
    public var lostConnection: Bool {
        get async { await connection.closeReason?.hasPrefix(JSONRPCConnection.framingErrorReason) == true }
    }

    public func onToolsChanged(_ handler: @escaping @Sendable () -> Void) { state.setToolsChanged(handler) }

    // MARK: - Lifecycle

    public func connect() async throws -> MCPServerInfo {
        let state = state
        await connection.onNotification { method, _ in
            if method == "notifications/tools/list_changed" { state.fireToolsChanged() }
        }
        await connection.onRawRequest { request in
            // Bismuth offers no client capabilities: only ping is served.
            if request.method == "ping" { return RawResponse(result: .success(Data("{}".utf8))) }
            return RawResponse(result: .failure(JSONRPCError(code: JSONRPCError.methodNotFoundCode,
                                                             message: "Method not found: \(request.method)")))
        }
        await connection.start()
        started = true
        do {
            let params: JSONValue = .object([
                "protocolVersion": .string(Self.protocolVersions[0]),
                "capabilities": .object([:]),
                "clientInfo": .object(["name": .string("Bismuth"), "version": .string(Self.clientVersion)]),
            ])
            let result: JSONValue
            do {
                result = try await connection.request("initialize", params, timeout: initializeTimeout)
            } catch let error as JSONRPCError where error == JSONRPCError.timedOut {
                throw MCPError.initializeTimedOut
            } catch {
                throw await translate(error)
            }
            guard let version = result["protocolVersion"]?.stringValue else {
                throw MCPError.protocolError("The server's initialize reply has no protocol version.")
            }
            let accepted = framing == .newlineDelimited ? Self.protocolVersions + Self.stdioOnlyVersions : Self.protocolVersions
            guard accepted.contains(version) else { throw MCPError.unsupportedVersion(version) }
            let info = result["serverInfo"]
            (channel as? MCPHTTPChannel)?.setProtocolVersion(version)
            do { try await connection.notify("notifications/initialized", nil) } catch { throw await translate(error) }
            return MCPServerInfo(name: info?["name"]?.stringValue ?? "", version: info?["version"]?.stringValue,
                                 protocolVersion: version, instructions: result["instructions"]?.stringValue)
        } catch {
            await close()
            throw error
        }
    }

    /// How long a server has between SIGTERM and SIGKILL.
    static let stopGrace: Duration = .seconds(1)

    /// Closes the connection. Closing stdin asks a stdio server to exit; it is given a moment before SIGTERM, and SIGKILL
    /// follows a second later. `quick` (app quit) sends SIGTERM at once.
    public func close(quick: Bool = false) async {
        await connection.close()
        guard let process = channel as? ServerExitObserving else { return }
        if quick {
            await process.stop(grace: Self.stopGrace)
        } else if await Self.exitCode(of: process, within: .seconds(2)) == nil {
            await process.stop(grace: Self.stopGrace)
        }
    }

    private static var clientVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.0.0"
    }

    // MARK: - Tools

    public func listTools() async throws -> [MCPToolDescriptor] {
        var tools: [MCPToolDescriptor] = []
        var cursor: String?
        var seen: Set<String> = []
        for _ in 0..<Self.maxListPages {
            let params: JSONValue? = cursor.map { .object(["cursor": .string($0)]) }
            let result = try await send("tools/list", params, timeout: nil)
            for item in result["tools"]?.arrayValue ?? [] {
                guard let name = item["name"]?.stringValue else { continue }
                tools.append(MCPToolDescriptor(
                    name: name, title: item["title"]?.stringValue,
                    description: item["description"]?.stringValue ?? "",
                    inputSchema: item["inputSchema"] ?? .object(["type": .string("object")]),
                    readOnlyHint: item["annotations"]?["readOnlyHint"]?.boolValue))
            }
            guard let next = result["nextCursor"]?.stringValue, !next.isEmpty else { return tools }
            guard seen.insert(next).inserted else { throw MCPError.protocolError("The server's tool list pages loop.") }
            cursor = next
        }
        throw MCPError.protocolError("The server's tool list has too many pages.")
    }

    public func callTool(_ name: String, arguments: [String: JSONValue], timeout: Duration) async throws -> MCPCallResult {
        let params: JSONValue = .object(["name": .string(name), "arguments": .object(arguments)])
        let result = try await send("tools/call", params, timeout: timeout)
        var content: [MCPContent] = []
        for block in result["content"]?.arrayValue ?? [] {
            switch block["type"]?.stringValue {
            case "text":
                content.append(.text(block["text"]?.stringValue ?? ""))
            case "image":
                if let base64 = block["data"]?.stringValue, let data = Data(base64Encoded: base64) {
                    content.append(.image(data, mimeType: block["mimeType"]?.stringValue ?? "application/octet-stream"))
                } else {
                    content.append(.other(Self.jsonText(block)))
                }
            default:
                content.append(.other(Self.jsonText(block)))
            }
        }
        return MCPCallResult(content: content, structured: result["structuredContent"],
                             isError: result["isError"]?.boolValue ?? false)
    }

    private static func jsonText(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    // MARK: - Requests

    private func send(_ method: String, _ params: JSONValue?, timeout: Duration?) async throws -> JSONValue {
        do {
            return try await connection.request(method, params, timeout: timeout)
        } catch {
            throw await translate(error)
        }
    }

    /// Maps connection errors to `MCPError`. A closed connection is reported as the server's exit when the channel is a
    /// process that has ended (or ends within a moment).
    private func translate(_ error: Error) async -> Error {
        if error is CancellationError { return error }
        guard let rpc = error as? JSONRPCError else { return error }
        if rpc == JSONRPCError.timedOut { return MCPError.timedOut }
        if rpc.code == MCPHTTPChannel.httpErrorCode, let status = rpc.data?["status"]?.doubleValue {
            return MCPError.http(status: Int(status), body: rpc.data?["body"]?.stringValue ?? "")
        }
        if rpc == JSONRPCError.connectionClosed {
            if let failure = (channel as? MCPHTTPChannel)?.failure { return failure }
            // A broken stream closes the connection (and with it stdin, so the server may exit cleanly after): the
            // connection was lost, the server did not crash.
            if await lostConnection { return MCPError.connectionLost }
            if let process = channel as? ServerExitObserving, let code = await Self.exitCode(of: process) {
                return MCPError.serverExited(code: code, stderrTail: process.stderrTail)
            }
            return MCPError.connectionLost
        }
        return MCPError.protocolError("\(rpc.message) (\(rpc.code))")
    }

    /// The exit status, waiting up to `limit` for a process whose output ended just before it exited.
    private static func exitCode(of process: ServerExitObserving, within limit: Duration = .seconds(3)) async -> Int32? {
        await withTaskGroup(of: Int32?.self) { group in
            group.addTask { for await code in process.exited { return code }; return nil }
            group.addTask { try? await Task.sleep(for: limit); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
