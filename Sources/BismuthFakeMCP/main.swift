// A scripted stand-in for an MCP server, used by every MCP test. Speaks newline-delimited JSON-RPC on stdio.
// Flags (all optional):
//   --tools N               N tools (default 3): echo, add, picture, then generated ones (issue- and file-themed).
//   --protocol V            answer initialize with V (default: echo the client's requested version)
//   --banner                print `fake-mcp starting…` to stdout before anything else
//   --hang initialize|TOOL  never answer that request
//   --crash TOOL            exit with code 3 when TOOL is called
//   --big-result TOOL       TOOL returns 10 MB of text
//   --list-changed-after T  after T is called, add a tool and send notifications/tools/list_changed
//   --error TOOL            TOOL returns isError with `failed on purpose`
//   --structured TOOL       TOOL returns only structuredContent {"ok": true}
//   --schema-bytes N        every tool's inputSchema gets a `padding` property with N bytes of text
//   --page-size K           page tools/list K at a time with nextCursor
//   --record FILE           append every received message as {"method":…,"params":…} JSON lines (in HTTP mode
//                           each line also has "headers": the request headers, names lowercased)
//   --http PORT             serve Streamable HTTP on 127.0.0.1 (POST/GET/DELETE /mcp) instead of stdio. PORT 0 picks a free
//                           port; the first stdout line is then `listening on <port>`. Exits when stdin closes.
//   --sse-calls             (HTTP) answer tools/call as an event stream instead of JSON
//   --require-token         (HTTP) answer 401 unless `Authorization: Bearer test-token` is sent
//   --write-test PATH       echo also tries to write PATH and reports `wrote` or `denied: <errno>`
//   --net-test HOST:PORT    echo also tries a TCP connect (2 s timeout) and reports `connected` or `denied`
//   --read-test PATH        echo also tries to open PATH for reading and reports `read` or `denied: <errno>`
//   --env-echo NAME         echo also reports the value of environment variable NAME (`NAME=<value>`, or `NAME unset`)
//   --list-changed-burst N  with --list-changed-after, send N notifications instead of one
//   --oversized-line TOOL   calling TOOL writes one 65 MB line to stdout (past the client's line limit) and stays up
//   --ignore-term           ignore SIGTERM and stay up after stdin closes (only SIGKILL ends it)
//   --expire-after N        (HTTP) the session expires after N POSTs that carry it; later requests get 404
//   --ping-during TOOL      (HTTP) a call to TOOL first sends a server ping with the call's own id on the GET stream and
//                           answers the call only once the ping's response has arrived
//   --reject-responses      (HTTP) answer the client's responses (POSTs without a method) with 400 instead of 202
// It exits when stdin closes. `Server.handle` is transport-free so a second transport can reuse it.
import BismuthCore
import Foundation
import Network

struct Options {
    var toolCount = 3
    var schemaBytes = 0
    var protocolVersion: String?
    var banner = false
    var hang: String?
    var crash: String?
    var bigResult: String?
    var listChangedAfter: String?
    var errorTool: String?
    var structured: String?
    var pageSize: Int?
    var record: String?
    var writeTest: String?
    var netTest: String?
    var readTest: String?
    var envEcho: String?
    var http: UInt16?
    var sseCalls = false
    var requireToken = false
    var listChangedBurst = 1
    var oversizedLine: String?
    var ignoreTerm = false
    var expireAfter: Int?
    var pingDuring: String?
    var rejectResponses = false

    init(_ args: [String]) {
        var i = 0
        func next() -> String? { i += 1; return i < args.count ? args[i] : nil }
        while i < args.count {
            switch args[i] {
            case "--schema-bytes": schemaBytes = Int(next() ?? "") ?? 0
            case "--tools": toolCount = Int(next() ?? "") ?? 3
            case "--protocol": protocolVersion = next()
            case "--banner": banner = true
            case "--hang": hang = next()
            case "--crash": crash = next()
            case "--big-result": bigResult = next()
            case "--list-changed-after": listChangedAfter = next()
            case "--error": errorTool = next()
            case "--structured": structured = next()
            case "--page-size": pageSize = Int(next() ?? "")
            case "--record": record = next()
            case "--write-test": writeTest = next()
            case "--net-test": netTest = next()
            case "--read-test": readTest = next()
            case "--env-echo": envEcho = next()
            case "--http": http = UInt16(next() ?? "")
            case "--sse-calls": sseCalls = true
            case "--require-token": requireToken = true
            case "--list-changed-burst": listChangedBurst = max(1, Int(next() ?? "") ?? 1)
            case "--oversized-line": oversizedLine = next()
            case "--ignore-term": ignoreTerm = true
            case "--expire-after": expireAfter = Int(next() ?? "")
            case "--ping-during": pingDuring = next()
            case "--reject-responses": rejectResponses = true
            default: break
            }
            i += 1
        }
    }
}

let onePixelPNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="

/// Deterministic generated tools: the first four are the named ones, then `tool_<i>` from a fixed word list.
let namedTools: [(name: String, summary: String)] = [
    ("create_issue", "Create a new issue in a repository with a title and body"),
    ("search_issues", "Search issues by keyword, label or state"),
    ("list_pull_requests", "List open pull requests for a repository"),
    ("get_file_contents", "Read the contents of a file at a path and branch"),
]
let verbs = ["Find", "Update", "Close", "Comment on", "Label", "Assign", "Read", "Diff"]
let objects = ["issue", "file", "branch", "commit", "review", "milestone", "directory", "release"]
let propertyKinds = ["string", "integer", "boolean"]

func schema(index: Int) -> JSONValue {
    let names = ["repo", "path", "number", "query", "flag"]
    var properties: [String: JSONValue] = [:]
    var required: [JSONValue] = []
    for k in 0 ..< (index % 3) + 1 {
        let name = names[(index + k) % names.count]
        properties[name] = .object(["type": .string(propertyKinds[(index + k) % propertyKinds.count]),
                                    "description": .string("The \(name) to use")])
        required.append(.string(name))
    }
    return .object(["type": .string("object"), "properties": .object(properties), "required": .array(required)])
}

func tool(_ name: String, _ description: String, _ inputSchema: JSONValue) -> JSONValue {
    .object(["name": .string(name), "description": .string(description), "inputSchema": inputSchema])
}

func text(_ s: String) -> JSONValue { .object(["type": .string("text"), "text": .string(s)]) }

func rpcError(_ id: JSONValue?, _ code: Int, _ message: String) -> JSONValue {
    .object(["jsonrpc": .string("2.0"), "id": id ?? .null,
             "error": .object(["code": .number(Double(code)), "message": .string(message)])])
}

func rpcResult(_ id: JSONValue?, _ result: JSONValue) -> JSONValue {
    .object(["jsonrpc": .string("2.0"), "id": id ?? .null, "result": result])
}

final class Server {
    let options: Options
    private(set) var tools: [JSONValue] = []
    /// Headers of the HTTP request being handled, recorded with it.
    var currentHeaders: [String: String]?

    init(_ options: Options) {
        self.options = options
        tools = [
            tool("echo", "Returns the text it is given", .object([
                "type": .string("object"),
                "properties": .object(["text": .object(["type": .string("string")])]),
                "required": .array([.string("text")]),
            ])),
            tool("add", "Adds two numbers", .object([
                "type": .string("object"),
                "properties": .object(["a": .object(["type": .string("number")]), "b": .object(["type": .string("number")])]),
                "required": .array([.string("a"), .string("b")]),
            ])),
            tool("picture", "Returns a 1x1 image and a caption",
                 .object(["type": .string("object"), "properties": .object([:])])),
        ]
        if options.toolCount < 3 { tools = Array(tools.prefix(max(options.toolCount, 0))) }
        var i = 3
        while tools.count < options.toolCount {
            if i - 3 < namedTools.count {
                let t = namedTools[i - 3]
                tools.append(tool(t.name, t.summary, schema(index: i)))
            } else {
                let description = "\(verbs[i % verbs.count]) a \(objects[(i / verbs.count + i) % objects.count]) in the repository"
                tools.append(tool("tool_\(i)", description, schema(index: i)))
            }
            i += 1
        }
        if options.schemaBytes > 0 {
            let padding = String(repeating: "x", count: options.schemaBytes)
            tools = tools.map { item in
                guard case .object(var fields) = item, case .object(var schema)? = fields["inputSchema"] else { return item }
                var properties: [String: JSONValue] = [:]
                if case .object(let existing)? = schema["properties"] { properties = existing }
                properties["padding"] = .object(["type": .string("string"), "description": .string(padding)])
                schema["properties"] = .object(properties)
                fields["inputSchema"] = .object(schema)
                return .object(fields)
            }
        }
    }

    /// Handles one parsed message. Returns the lines to send, in order. Notifications and hung requests return none.
    func handle(_ message: JSONValue) -> [JSONValue] {
        record(message)
        guard let method = message["method"]?.stringValue else { return [] }
        let id = message["id"]
        let params = message["params"]
        guard id != nil else { return [] } // a notification
        switch method {
        case "initialize":
            if options.hang == "initialize" { return [] }
            let version = options.protocolVersion ?? params?["protocolVersion"]?.stringValue ?? "2025-11-25"
            return [rpcResult(id, .object([
                "protocolVersion": .string(version),
                "capabilities": .object(["tools": .object(["listChanged": .bool(true)])]),
                "serverInfo": .object(["name": .string("fake"), "version": .string("1.0")]),
                "instructions": .string("A fake server for tests."),
            ]))]
        case "ping":
            return [rpcResult(id, .object([:]))]
        case "tools/list":
            if options.hang == "list" { return [] }
            return [rpcResult(id, list(cursor: params?["cursor"]?.stringValue))]
        case "tools/call":
            return call(id: id, params: params)
        default:
            return [rpcError(id, -32601, "Method not found: \(method)")]
        }
    }

    private func list(cursor: String?) -> JSONValue {
        guard let size = options.pageSize, size > 0 else { return .object(["tools": .array(tools)]) }
        let start = min(Int(cursor ?? "") ?? 0, tools.count)
        let end = min(start + size, tools.count)
        var result: [String: JSONValue] = ["tools": .array(Array(tools[start ..< end]))]
        if end < tools.count { result["nextCursor"] = .string(String(end)) }
        return .object(result)
    }

    private func call(id: JSONValue?, params: JSONValue?) -> [JSONValue] {
        let name = params?["name"]?.stringValue ?? ""
        let args = params?["arguments"]
        guard tools.contains(where: { $0["name"]?.stringValue == name }) else {
            return [rpcError(id, -32602, "Unknown tool: \(name)")]
        }
        if options.hang == name { return [] }
        if options.crash == name { exit(3) }
        if options.oversizedLine == name {
            // One line longer than the client accepts; the process itself carries on.
            let chunk = Data(repeating: UInt8(ascii: "x"), count: 1 << 20)
            for _ in 0 ..< 65 { stdoutHandle.write(chunk) }
            stdoutHandle.write(Data("\n".utf8))
            return []
        }
        var out: [JSONValue]
        if options.bigResult == name {
            out = [rpcResult(id, .object(["content": .array([text(String(repeating: "x", count: 10 * 1024 * 1024))])]))]
        } else if options.errorTool == name {
            out = [rpcResult(id, .object(["content": .array([text("failed on purpose")]), "isError": .bool(true)]))]
        } else if options.structured == name {
            out = [rpcResult(id, .object(["structuredContent": .object(["ok": .bool(true)])]))]
        } else {
            out = [rpcResult(id, .object(["content": .array(content(name: name, args: args))]))]
        }
        if options.listChangedAfter == name {
            tools.append(tool("added_tool", "Added after \(name) was called", .object(["type": .string("object"), "properties": .object([:])])))
            for _ in 0 ..< options.listChangedBurst {
                out.append(.object(["jsonrpc": .string("2.0"), "method": .string("notifications/tools/list_changed")]))
            }
        }
        return out
    }

    private func content(name: String, args: JSONValue?) -> [JSONValue] {
        switch name {
        case "echo":
            var items = [text(args?["text"]?.stringValue ?? "")]
            if let path = options.writeTest { items.append(text(Self.tryWrite(path))) }
            if let target = options.netTest { items.append(text(Self.tryConnect(target))) }
            if let path = options.readTest { items.append(text(Self.tryRead(path))) }
            if let name = options.envEcho {
                items.append(text(ProcessInfo.processInfo.environment[name].map { "\(name)=\($0)" } ?? "\(name) unset"))
            }
            return items
        case "add":
            let sum = (args?["a"]?.doubleValue ?? 0) + (args?["b"]?.doubleValue ?? 0)
            return [text(sum == sum.rounded() && abs(sum) < 1e15 ? String(Int(sum)) : String(sum))]
        case "picture":
            return [.object(["type": .string("image"), "data": .string(onePixelPNG), "mimeType": .string("image/png")]),
                    text("A 1x1 pixel")]
        default:
            return [text("ok \(name)")]
        }
    }

    private func record(_ message: JSONValue) {
        guard let path = options.record, let method = message["method"]?.stringValue else { return }
        var entry: [String: JSONValue] = ["method": .string(method)]
        if let params = message["params"] { entry["params"] = params }
        if let headers = currentHeaders { entry["headers"] = .object(headers.mapValues { .string($0) }) }
        guard var data = try? JSONEncoder().encode(JSONValue.object(entry)) else { return }
        data.append(0x0A)
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            FileManager.default.createFile(atPath: path, contents: data)
        }
    }

    static func tryWrite(_ path: String) -> String {
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        if fd < 0 { return "denied: \(errno)" }
        close(fd)
        return "wrote"
    }

    static func tryRead(_ path: String) -> String {
        let fd = open(path, O_RDONLY)
        if fd < 0 { return "denied: \(errno)" }
        close(fd)
        return "read"
    }

    static func tryConnect(_ target: String) -> String {
        guard let colon = target.lastIndex(of: ":") else { return "denied" }
        let host = String(target[..<colon]), port = String(target[target.index(after: colon)...])
        var hints = addrinfo(), res: UnsafeMutablePointer<addrinfo>?
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        guard getaddrinfo(host, port, &hints, &res) == 0, let first = res else { return "denied" }
        defer { freeaddrinfo(res) }
        let fd = socket(first.pointee.ai_family, first.pointee.ai_socktype, first.pointee.ai_protocol)
        if fd < 0 { return "denied" }
        defer { close(fd) }
        // Non-blocking connect with a 2 s limit, so a dropped packet cannot stall the test.
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var rc = connect(fd, first.pointee.ai_addr, first.pointee.ai_addrlen)
        if rc != 0, errno == EINPROGRESS {
            var poller = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            if poll(&poller, 1, 2000) == 1 {
                var err: Int32 = 0
                var len = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
                rc = err == 0 ? 0 : -1
            }
        }
        return rc == 0 ? "connected" : "denied"
    }
}

// MARK: - HTTP transport

/// A minimal HTTP/1.1 front for `Server`: one request per connection, 127.0.0.1 only. Everything runs on one serial queue.
final class HTTPFront: @unchecked Sendable {
    static let token = "test-token"
    let server: Server
    let options: Options
    let queue = DispatchQueue(label: "fake-mcp-http")
    var listener: NWListener?
    var streams: [NWConnection] = []
    var sessionID: String?
    /// POSTs that carried the current session (`--expire-after`).
    var sessionUses = 0
    /// Calls held until the client answers the ping sent with their id (`--ping-during`), by id.
    var held: [String: (connection: NWConnection, headers: [String: String], body: Data)] = [:]

    init(server: Server, options: Options) { self.server = server; self.options = options }

    func start(port: UInt16) {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        guard let listener = try? NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port) ?? .any) else {
            FileHandle.standardError.write(Data("cannot listen on \(port)\n".utf8))
            exit(2)
        }
        self.listener = listener
        listener.newConnectionHandler = { [self] connection in
            connection.start(queue: queue)
            receive(connection, buffer: Data())
        }
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                send(Data("listening on \(listener.port?.rawValue ?? 0)".utf8))
            case .failed:
                exit(2)
            default: break
            }
        }
        listener.start(queue: queue)
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [self] data, _, isComplete, error in
            var buffer = buffer
            if let data { buffer.append(data) }
            if let request = Self.parse(buffer) {
                handle(request, on: connection)
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                receive(connection, buffer: buffer)
            }
        }
    }

    struct Request { var method: String; var path: String; var headers: [String: String]; var body: Data }

    /// Nil until the whole request (headers and `Content-Length` body) has arrived.
    static func parse(_ buffer: Data) -> Request? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "") ?? 0
        let body = buffer[end.upperBound...]
        guard body.count >= length else { return nil }
        return Request(method: String(first[0]), path: String(first[1]), headers: headers, body: Data(body.prefix(length)))
    }

    private func respond(_ connection: NWConnection, status: Int, headers: [String: String] = [:], body: Data = Data()) {
        let reasons = [200: "OK", 202: "Accepted", 400: "Bad Request", 401: "Unauthorized", 404: "Not Found"]
        var head = "HTTP/1.1 \(status) \(reasons[status] ?? "Status")\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        var payload = Data((head + "\r\n").utf8)
        payload.append(body)
        connection.send(content: payload, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in connection.cancel() })
    }

    private static func event(_ message: JSONValue, id: Int? = nil) -> Data {
        var text = id.map { "id: \($0)\r\n" } ?? ""
        text += ": fake\r\n"
        text += "data: " + String(decoding: (try? JSONEncoder().encode(message)) ?? Data(), as: UTF8.self) + "\r\n\r\n"
        return Data(text.utf8)
    }

    private func handle(_ request: Request, on connection: NWConnection) {
        guard request.path == "/mcp" else { return respond(connection, status: 404, body: Data("not found".utf8)) }
        if options.requireToken, request.headers["authorization"] != "Bearer \(Self.token)" {
            return respond(connection, status: 401, body: Data("unauthorized".utf8))
        }
        if let limit = options.expireAfter, let sid = request.headers["mcp-session-id"] {
            if request.method == "POST" { sessionUses += 1 }
            if sid != sessionID || sessionUses > limit {
                sessionID = nil
                return respond(connection, status: 404, body: Data("session expired".utf8))
            }
        }
        switch request.method {
        case "DELETE":
            sessionID = nil
            respond(connection, status: 200)
        case "GET":
            let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n: open\r\n\r\n"
            connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
            streams.append(connection)
        case "POST":
            post(request, on: connection)
        default:
            respond(connection, status: 400)
        }
    }

    private func post(_ request: Request, on connection: NWConnection) {
        guard let message = JSONValue.parse(request.body) else { return respond(connection, status: 400, body: Data("bad json".utf8)) }
        server.currentHeaders = request.headers
        let replies = server.handle(message)
        server.currentHeaders = nil
        let method = message["method"]?.stringValue
        if method == nil, let id = message["id"] {
            // The client's response to a server request (a ping).
            respond(connection, status: options.rejectResponses ? 400 : 202,
                    body: options.rejectResponses ? Data("unexpected response".utf8) : Data())
            if let call = held.removeValue(forKey: Self.key(id)) {
                respond(call.connection, status: 200, headers: call.headers, body: call.body)
            }
            return
        }
        guard message["id"] != nil, message["method"] != nil else { return respond(connection, status: 202) }
        var extra: [String: String] = [:]
        if method == "initialize" {
            let id = UUID().uuidString
            sessionID = id
            sessionUses = 0
            extra["Mcp-Session-Id"] = id
        }
        guard !replies.isEmpty else { return } // a request the fake never answers: hold the connection open
        let answers = replies.filter { $0["id"] != nil }
        let notifications = replies.filter { $0["id"] == nil }
        if let tool = options.pingDuring, method == "tools/call", message["params"]?["name"]?.stringValue == tool,
           let id = message["id"] {
            // A server ping that reuses the call's id; the call is answered once the ping's response is in.
            extra["Content-Type"] = "application/json"
            held[Self.key(id)] = (connection, extra, answers.first.flatMap { try? JSONEncoder().encode($0) } ?? Data())
            push(.object(["jsonrpc": .string("2.0"), "id": id, "method": .string("ping")]))
            return
        }
        if options.sseCalls, method == "tools/call" {
            var body = Data()
            for (n, reply) in (notifications + answers).enumerated() { body.append(Self.event(reply, id: n + 1)) }
            extra["Content-Type"] = "text/event-stream"
            respond(connection, status: 200, headers: extra, body: body)
        } else {
            extra["Content-Type"] = "application/json"
            let body = answers.first.flatMap { try? JSONEncoder().encode($0) } ?? Data()
            respond(connection, status: 200, headers: extra, body: body)
            for note in notifications { push(note) }
        }
    }

    private static func key(_ id: JSONValue) -> String {
        String(decoding: (try? JSONEncoder().encode(id)) ?? Data(), as: UTF8.self)
    }

    /// Server-initiated messages go out on every open GET stream.
    private func push(_ message: JSONValue) {
        for stream in streams { stream.send(content: Self.event(message), completion: .contentProcessed { _ in }) }
    }
}

// MARK: - Stdio transport

setvbuf(stdout, nil, _IOLBF, 0)
let options = Options(Array(CommandLine.arguments.dropFirst()))
if options.ignoreTerm { signal(SIGTERM, SIG_IGN) }
let server = Server(options)
let stdoutHandle = FileHandle.standardOutput

func send(_ line: Data) {
    var data = line
    data.append(0x0A)
    stdoutHandle.write(data) // unbuffered write(2): flushed on every line
}

if options.banner { send(Data("fake-mcp starting…".utf8)) }

if let port = options.http {
    let front = HTTPFront(server: server, options: options)
    front.start(port: port)
    // Like the stdio fake, leave when stdin closes, so a test that forgets to stop it leaks nothing.
    Thread.detachNewThread {
        while readLine() != nil {}
        if options.ignoreTerm { while true { sleep(60) } }
        exit(0)
    }
    dispatchMain()
}

while let line = readLine(strippingNewline: true) {
    guard !line.isEmpty, let message = JSONValue.parse(Data(line.utf8)) else { continue }
    for reply in server.handle(message) {
        if let data = try? JSONEncoder().encode(reply) { send(data) }
    }
}
if options.ignoreTerm { while true { sleep(60) } }
