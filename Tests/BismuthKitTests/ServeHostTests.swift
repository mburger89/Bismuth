import BismuthCore
@testable import BismuthKit
import Darwin
import Foundation
import Testing

/// A raw-socket client. Its blocking reads run off the main actor, which the host needs to answer.
final class ServeTestClient: @unchecked Sendable {
    let fd: Int32
    private var buffer = Data()

    init?(port: UInt16) {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if rc != 0 { Darwin.close(fd); return nil }
    }

    deinit { Darwin.close(fd) }

    func send(_ s: String) {
        let bytes = Array(s.utf8)
        var off = 0
        while off < bytes.count {
            let n = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress! + off, bytes.count - off, 0) }
            if n <= 0 { return }
            off += n
        }
    }

    /// Closes the socket now (the host sees the client go).
    func hangUp() { shutdown(fd, SHUT_RDWR) }

    private func fill(timeoutMs: Int32) -> Bool {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&p, 1, timeoutMs) > 0 else { return false }
        var tmp = [UInt8](repeating: 0, count: 65_536)
        let n = recv(fd, &tmp, tmp.count, 0)
        if n <= 0 { return false }
        buffer.append(contentsOf: tmp[0..<n])
        return true
    }

    private func readBlocking(until marker: String, timeoutMs: Int32) -> String? {
        let m = Data(marker.utf8)
        while true {
            if let r = buffer.range(of: m) {
                let out = buffer[buffer.startIndex..<r.upperBound]
                buffer.removeSubrange(buffer.startIndex..<r.upperBound)
                return String(decoding: out, as: UTF8.self)
            }
            if !fill(timeoutMs: timeoutMs) { return nil }
        }
    }

    /// Everything up to and including `marker`, or nil on timeout or close.
    func read(until marker: String, timeoutMs: Int32 = 5000) async -> String? {
        await withCheckedContinuation { cont in
            DispatchQueue.global().async { cont.resume(returning: self.readBlocking(until: marker, timeoutMs: timeoutMs)) }
        }
    }

    struct Response { var status: Int; var head: String; var body: String }

    /// One response with a Content-Length body.
    func response(timeoutMs: Int32 = 5000) async -> Response? {
        await withCheckedContinuation { cont in
            DispatchQueue.global().async {
                guard let head = self.readBlocking(until: "\r\n\r\n", timeoutMs: timeoutMs) else { cont.resume(returning: nil); return }
                var length = 0
                for line in head.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("content-length:") {
                    length = Int(line.dropFirst(15).trimmingCharacters(in: .whitespaces)) ?? 0
                }
                while self.buffer.count < length { if !self.fill(timeoutMs: timeoutMs) { cont.resume(returning: nil); return } }
                let body = String(decoding: self.buffer.prefix(length), as: UTF8.self)
                self.buffer.removeFirst(length)
                let status = Int(head.split(separator: " ").dropFirst().first ?? "") ?? 0
                cont.resume(returning: Response(status: status, head: head, body: body))
            }
        }
    }

    static func http(_ method: String, _ path: String, port: UInt16, body: String? = nil, key: String? = nil,
                     userAgent: String = "codex_cli_rs/0.9 (test)") -> String {
        var s = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nUser-Agent: \(userAgent)\r\nConnection: close\r\n"
        if let key { s += "Authorization: Bearer \(key)\r\n" }
        if let body { s += "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)" } else { s += "\r\n" }
        return s
    }
}

private func json(_ text: String) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
}

private func chatBody(stream: Bool, text: String = "hi", model: String = "small-model", usage: Bool = false,
                      extra: String = "") -> String {
    let opts = usage ? #","stream_options":{"include_usage":true}"# : ""
    return #"{"model":"\#(model)","stream":\#(stream)\#(opts),"messages":[{"role":"user","content":"\#(text)"}]\#(extra)}"#
}

private func responsesBody(stream: Bool, model: String = "small-model", extra: String = "") -> String {
    #"{"model":"\#(model)","stream":\#(stream),"input":"hi"\#(extra)}"#
}

// Alternating pieces: 200 identical ones would be cut as a loop and pause the reply.
private var longScript: [String: Any] { ["tokens": (0..<200).map { $0 % 2 == 0 ? "x" : "y" }, "delayMs": 20] }
private let pngDataURL = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="

/// A fixture with the small model picked and a serve host on an ephemeral port.
@MainActor
private func withServe(script: [String: Any] = ["tokens": ["Hello", " world"], "delayMs": 1], key: String? = nil,
                       interval: Duration = .seconds(10), vision: Bool = false, mlxEngine: Bool = false,
                       budget: MemoryBudget = AppFixture.budget,
                       _ body: (AppFixture, ServeHost, UInt16) async throws -> Void) async throws {
    try await withFixture(script: script, budget: budget, mlxEngine: mlxEngine) { f in
        if vision { try Data().write(to: f.modelsDirectory.appendingPathComponent("mmproj-F16.gguf")) }
        await f.app.refreshModels()
        await f.app.select(model: try f.model(AppFixture.small))
        let host = ServeHost(app: f.app, port: 0, requiredKey: key)
        host.keepAliveInterval = interval
        let port = try await host.start()
        do { try await body(f, host, port) } catch { host.stop(); throw error }
        host.stop()
    }
}

/// Assistant replies in a chat, each with the text the fake engine streamed.
@MainActor private func replies(_ session: ChatSession) -> Int {
    session.log.blocks.filter { block in
        if case .assistantText(_, let text, _) = block { return text.contains("yyyy") }
        return false
    }.count
}

/// Holds a task until `open()`; waiting after it opened returns at once.
final class TestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { cont in
            let resume = lock.withLock { () -> Bool in
                if isOpen { return true }
                waiters.append(cont)
                return false
            }
            if resume { cont.resume() }
        }
    }

    func open() {
        let all = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            isOpen = true
            defer { waiters = [] }
            return waiters
        }
        for w in all { w.resume() }
    }
}

private let serveRoot = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-serve")
private func serveFolders() -> Set<String> {
    Set((try? FileManager.default.contentsOfDirectory(atPath: serveRoot.path)) ?? [])
}

extension ProcessSuites {
    @MainActor
    @Suite struct ServeHostTests {
        @Test func modelsListsFittingModelsAndCodexKey() async throws {
            try await withServe(key: "bismuth-abc") { _, host, port in
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("GET", "/v1/models", port: port, key: "bismuth-abc"))
                let r = try #require(await c.response())
                #expect(r.status == 200)
                let obj = json(r.body)
                let data = try #require(obj["data"] as? [[String: Any]])
                #expect(data.count == 1)
                #expect(data[0]["id"] as? String == "small-model")
                #expect(data[0]["object"] as? String == "model")
                #expect(data[0]["created"] as? Int == 0)
                #expect(data[0]["owned_by"] as? String == "bismuth")
                #expect((obj["models"] as? [Any])?.isEmpty == true)
                #expect(host.status == .serving(port: port))
                // Without the /v1 prefix, and the health path.
                let c2 = try #require(ServeTestClient(port: port))
                c2.send(ServeTestClient.http("GET", "/models", port: port, key: "bismuth-abc"))
                #expect(await c2.response()?.status == 200)
                let c3 = try #require(ServeTestClient(port: port))
                c3.send(ServeTestClient.http("GET", "/", port: port, key: "bismuth-abc"))
                #expect(await c3.response()?.body == #"{"ok":true,"name":"Bismuth"}"#)
                let c4 = try #require(ServeTestClient(port: port))
                c4.send(ServeTestClient.http("GET", "/v1/nothing", port: port, key: "bismuth-abc"))
                let missing = try #require(await c4.response())
                #expect(missing.status == 404 && missing.body.contains("not_found"))
            }
        }

        @Test func keyRequiredRejectsMissingBearer() async throws {
            try await withServe(key: "bismuth-abc") { _, _, port in
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("GET", "/v1/models", port: port))
                let r = try #require(await c.response())
                #expect(r.status == 401)
                #expect(r.body.contains("invalid_api_key"))
                let w = try #require(ServeTestClient(port: port))
                w.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: false), key: "wrong"))
                #expect(await w.response()?.status == 401)
            }
        }

        @Test func chatCompletionStreamsTextAndUsage() async throws {
            try await withServe { _, host, port in
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: true, usage: true)))
                let text = try #require(await c.read(until: "data: [DONE]"))
                #expect(text.hasPrefix("HTTP/1.1 200"))
                #expect(text.contains("text/event-stream"))
                #expect(text.contains("\"content\":\"Hello\""))
                #expect(text.contains("\"content\":\" world\""))
                #expect(text.contains("\"finish_reason\":\"stop\""))
                #expect(text.contains("\"usage\":{\"prompt_tokens\""))
                #expect(await waitUntil { host.activity.requests == 1 })
                let entry = try #require(host.activity.entries.first)
                #expect(entry.client == "Codex")
                #expect(entry.outcome == .done)
                #expect(entry.model == AppFixture.small)
                #expect(entry.outputTokens == 2)
            }
        }

        /// The sampling of the last generate the fake engine recorded.
        private func recordedSampling(_ file: URL) -> [String: Any]? {
            guard let text = try? String(contentsOf: file, encoding: .utf8), let line = text.split(separator: "\n").last else { return nil }
            return json(String(line))["sampling"] as? [String: Any]
        }

        private func withThinkingModel(_ body: @MainActor (AppFixture, UInt16, URL) async throws -> Void) async throws {
            let record = URL(fileURLWithPath: "/private" + NSTemporaryDirectory()).appendingPathComponent("serve-rec-\(UUID().uuidString).jsonl")
            FileManager.default.createFile(atPath: record.path, contents: nil)
            defer { try? FileManager.default.removeItem(at: record) }
            try await withServe(script: ["tokens": ["ok"], "delayMs": 1, "recordParamsTo": record.path]) { f, _, port in
                try GGUFWriter.write(to: f.modelsDirectory.appendingPathComponent("think.gguf"), name: "Qwen3.6 Think",
                                     architecture: "qwen35moe",
                                     chatTemplate: "{% if enable_thinking %}<think>{% endif %}{{ messages }}")
                await f.app.refreshModels()
                try await body(f, port, record)
            }
        }

        @Test func serveThinkingOffUsesThatSet() async throws {
            try await withThinkingModel { _, port, record in
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port,
                    body: chatBody(stream: false, model: "qwen3-6-think", extra: #","chat_template_kwargs":{"enable_thinking":false}"#)))
                _ = await c.response()
                let off = try #require(recordedSampling(record))
                #expect(off["temperature"] as? Double == 0.7 && off["topP"] as? Double == 0.8)
                #expect(off["presencePenalty"] as? Double == 1.5)
                let d = try #require(ServeTestClient(port: port))
                d.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port,
                    body: chatBody(stream: false, model: "qwen3-6-think")))
                _ = await d.response()
                let on = try #require(recordedSampling(record))
                #expect(on["temperature"] as? Double == 0.6 && on["topP"] as? Double == 0.95)
            }
        }

        @Test func servePresenceOverrides() async throws {
            try await withThinkingModel { _, port, record in
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port,
                    body: chatBody(stream: false, model: "qwen3-6-think", extra: #","presence_penalty":0.5,"temperature":0.2"#)))
                _ = await c.response()
                let s = try #require(recordedSampling(record))
                #expect(s["presencePenalty"] as? Double == 0.5 && s["temperature"] as? Double == 0.2)
                #expect(s["topP"] as? Double == 0.95)
            }
        }

        @Test func responsesStreamsAFunctionCall() async throws {
            let call = ["<tool_call>\n", #"{"name":"get_weather","arguments":{"city":"Paris"}}"#, "\n</tool_call>"]
            try await withServe(script: ["tokens": call, "delayMs": 1]) { _, _, port in
                let tools = #","tools":[{"type":"function","name":"get_weather","description":"w","parameters":{"type":"object","properties":{"city":{"type":"string"}}}}]"#
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("POST", "/v1/responses", port: port, body: responsesBody(stream: true, extra: tools)))
                let text = try #require(await c.read(until: "response.completed"))
                #expect(text.contains("event: response.created"))
                #expect(text.contains("\"type\":\"function_call\""))
                #expect(text.contains("get_weather"))
                #expect(text.contains("Paris"))
                #expect(text.contains("\"call_id\":\"call_"))
            }
        }

        @Test func nonStreamingBothAPIs() async throws {
            try await withServe { _, _, port in
                let a = try #require(ServeTestClient(port: port))
                a.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: false)))
                let chat = try #require(await a.response())
                #expect(chat.status == 200)
                #expect(chat.head.lowercased().contains("application/json"))
                let choices = try #require(json(chat.body)["choices"] as? [[String: Any]])
                #expect((choices[0]["message"] as? [String: Any])?["content"] as? String == "Hello world")
                let b = try #require(ServeTestClient(port: port))
                b.send(ServeTestClient.http("POST", "/v1/responses", port: port, body: responsesBody(stream: false)))
                let resp = try #require(await b.response())
                #expect(resp.status == 200)
                #expect(json(resp.body)["object"] as? String == "response")
                #expect(resp.body.contains("Hello world"))
            }
        }

        @Test func engineNeedsReloadIsAServerErrorAndTheNextRequestReloads() async throws {
            try await withServe(script: ["tokens": ["a"], "delayMs": 1, "needsReloadAtCall": 0]) { f, host, port in
                let a = try #require(ServeTestClient(port: port))
                a.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: false)))
                let failed = try #require(await a.response())
                #expect(failed.status >= 500)
                #expect(failed.body.contains("graphics memory"))
                #expect(!failed.body.contains("The model engine stopped"))
                #expect(f.app.loadedModelID == nil)
                let b = try #require(ServeTestClient(port: port))
                b.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: false)))
                let ok = try #require(await b.response(timeoutMs: 15000))
                #expect(ok.status == 200)
                #expect(ok.body.contains("a"))
                #expect(f.app.loadedModelID != nil)
            }
        }

        @Test func unknownModelIs404BeforeTheStream() async throws {
            try await withServe { _, host, port in
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: true, model: "nonsense-zzz")))
                let r = try #require(await c.response())
                #expect(r.status == 404)
                #expect(!r.head.lowercased().contains("chunked"))
                #expect(r.body.contains("model_not_found"))
                #expect(await waitUntil { host.activity.entries.first?.outcome == .error(code: "model_not_found") })
            }
        }

        @Test func imageToABlindModelIs400AndLeavesNoFolder() async throws {
            try await withServe { _, _, port in
                let before = serveFolders()
                let body = #"{"model":"small-model","messages":[{"role":"user","content":[{"type":"text","text":"look"},{"type":"image_url","image_url":{"url":"\#(pngDataURL)"}}]}]}"#
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: body))
                let r = try #require(await c.response())
                #expect(r.status == 400)
                #expect(r.body.contains("\(AppFixture.small) can't read images."))
                #expect(serveFolders() == before)
            }
        }

        @Test func imageToASightedMLXModelIsNotRefusedButATextOnlyOneIs() async throws {
            try await withServe(mlxEngine: true) { f, _, port in
                try MLXFolderWriter.writeSighted(to: f.modelsDirectory.appendingPathComponent("Eyes-MLX", isDirectory: true))
                try MLXFolderWriter.write(to: f.modelsDirectory.appendingPathComponent("Blind-MLX", isDirectory: true))
                await f.app.refreshModels()
                func body(_ model: String) -> String {
                    #"{"model":"\#(model)","messages":[{"role":"user","content":[{"type":"text","text":"look"},{"type":"image_url","image_url":{"url":"\#(pngDataURL)"}}]}]}"#
                }
                let blind = try #require(ServeTestClient(port: port))
                blind.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: body("Blind-MLX")))
                let refused = try #require(await blind.response())
                #expect(refused.status == 400 && refused.body.contains("Blind-MLX can't read images."))
                let sighted = try #require(ServeTestClient(port: port))
                sighted.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: body("Eyes-MLX")))
                let answer = try #require(await sighted.response())
                #expect(!answer.body.contains("can't read images"), "not refused for its eyes")
            }
        }

        @Test func contextFullIsReportedByName() async throws {
            try await withServe(script: ["tokens": ["a"], "delayMs": 1, "contextFullOverTokens": 1]) { f, host, port in
                let long = String(repeating: "word ", count: 40)
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: true, text: long)))
                let chat = try #require(await c.read(until: "data: [DONE]"))
                #expect(chat.hasPrefix("HTTP/1.1 200"))
                #expect(chat.contains("context_length_exceeded"))
                #expect(chat.contains(AppFixture.small))
                #expect(chat.contains("Context length"))
                let r = try #require(ServeTestClient(port: port))
                r.send(ServeTestClient.http("POST", "/v1/responses", port: port, body: responsesBody(stream: true, extra: #","instructions":"\#(long)""#)))
                let resp = try #require(await r.read(until: "response.failed"))
                #expect(resp.contains("response.failed"))
                // The finish event follows in the same stream.
                _ = await r.read(until: "context_length_exceeded")
                #expect(await waitUntil { host.activity.requests == 2 })
                #expect(host.activity.entries.first?.outcome == .error(code: "context_length_exceeded"))
                #expect(f.app.turnLine.current == nil)
            }
        }

        @Test func disconnectWhileGeneratingCancelsTheEngine() async throws {
            var script = longScript
            script["canSeeImages"] = true
            try await withServe(script: script, vision: true) { f, host, port in
                let before = serveFolders()
                let body = #"{"model":"small-model","stream":true,"messages":[{"role":"user","content":[{"type":"text","text":"look"},{"type":"image_url","image_url":{"url":"\#(pngDataURL)"}}]}]}"#
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: body))
                _ = try #require(await c.read(until: "\"content\":\"x\""))
                #expect(host.generatingClient == "Codex")
                #expect(serveFolders() != before)   // the image is on disk while the request runs
                let start = ContinuousClock.now
                c.hangUp()
                #expect(await waitUntil(timeout: .milliseconds(250)) { f.app.turnLine.current == nil && host.activity.requests == 1 })
                #expect(start.duration(to: .now) < .milliseconds(250))
                let entry = try #require(host.activity.entries.first)
                #expect(entry.outcome == .cancelledByClient)
                #expect((entry.outputTokens ?? 200) < 200)
                #expect(host.generatingClient == nil)
                #expect(serveFolders() == before)
            }
        }

        @Test func disconnectWhileWaitingLeavesTheLine() async throws {
            try await withServe(script: longScript) { f, host, port in
                let first = try #require(ServeTestClient(port: port))
                first.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: true)))
                _ = try #require(await first.read(until: "\"content\":\"x\""))
                let second = try #require(ServeTestClient(port: port))
                second.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: true)))
                #expect(await waitUntil { host.waitingCount == 1 })
                second.hangUp()
                #expect(await waitUntil(timeout: .milliseconds(250)) { host.waitingCount == 0 && host.activity.requests == 1 })
                #expect(host.activity.entries.first?.outcome == .cancelledByClient)
                // The first request still holds the turn and keeps streaming.
                #expect(f.app.turnLine.current != nil)
                _ = try #require(await first.read(until: "\"content\":\"x\""))
                host.stopCurrent()
                #expect(await waitUntil { f.app.turnLine.current == nil })
            }
        }

        @Test func ninthWaiterGets503() async throws {
            try await withServe(script: longScript) { f, host, port in
                var clients: [ServeTestClient] = []
                let first = try #require(ServeTestClient(port: port))
                first.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: true)))
                _ = try #require(await first.read(until: "\"content\":\"x\""))
                clients.append(first)
                for n in 1...8 {
                    let c = try #require(ServeTestClient(port: port))
                    c.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: true)))
                    clients.append(c)
                    #expect(await waitUntil { host.waitingCount == n })
                }
                let ninth = try #require(ServeTestClient(port: port))
                ninth.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: true)))
                let r = try #require(await ninth.response())
                #expect(r.status == 503)
                #expect(r.head.contains("Retry-After: 5"))
                #expect(r.body.contains("server_is_overloaded"))
                #expect(host.waitingCount == 8)
                for c in clients { c.hangUp() }
                #expect(await waitUntil(timeout: .seconds(5)) { f.app.turnLine.current == nil && host.waitingCount == 0 })
            }
        }

        // MARK: Window loads take the turn

        @Test func aWindowPickWaitsForAGeneratingAPIRequest() async throws {
            try await withServe(script: longScript, budget: Self.roomy) { f, host, port in
                let medium = try f.model(AppFixture.medium)
                let small = try f.model(AppFixture.small)
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: true)))
                _ = try #require(await c.read(until: "\"content\":\"x\""))
                let pick = Task { await f.app.choose(medium) }
                #expect(await waitUntil { f.app.turnLine.waiting.contains { $0.isChat } })
                #expect(f.app.selectedModelID == medium.id)       // the picker shows the choice at once
                #expect(f.app.loadedModelID == small.id)          // but nothing was unloaded under the request
                let text = try #require(await c.read(until: "data: [DONE]", timeoutMs: 15_000))
                #expect(text.contains("\"finish_reason\":\"stop\""))
                #expect(await waitUntil { host.activity.requests == 1 })
                #expect(host.activity.entries.first?.outcome == .done)
                await pick.value
                #expect(f.app.loadedModelID == medium.id)
                #expect(f.app.turnLine.current == nil && f.app.turnLine.waiting.isEmpty)
            }
        }

        @Test func aWindowPickDoesNotReplaceTheLoadOfALoadingAPIRequest() async throws {
            var script = ["tokens": ["ok"], "delayMs": 1, "loadDelayMs": 400] as [String: Any]
            script["loadDelayMs"] = 400
            try await withServe(script: script, budget: Self.roomy) { f, host, port in
                let medium = try f.model(AppFixture.medium)
                let small = try f.model(AppFixture.small)
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: false, model: "medium-model")))
                #expect(await waitUntil { host.loadingModel != nil })
                let pick = Task { await f.app.choose(small) }
                #expect(await waitUntil { f.app.turnLine.waiting.contains { $0.isChat } })
                let r = try #require(await c.response(timeoutMs: 15_000))
                #expect(r.status == 200)
                #expect(r.body.contains("ok"))
                #expect(host.activity.entries.first?.outcome == .done)
                await pick.value
                #expect(f.app.loadedModelID == small.id)
                _ = medium
                #expect(f.app.turnLine.current == nil)
            }
        }

        @Test func aStoppedPickWhileWaitingLeavesNoTurnBehind() async throws {
            try await withServe(script: longScript, budget: Self.roomy) { f, host, port in
                let medium = try f.model(AppFixture.medium)
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: true)))
                _ = try #require(await c.read(until: "\"content\":\"x\""))
                let pick = Task { await f.app.select(model: medium) }
                #expect(await waitUntil { f.app.turnLine.waiting.contains { $0.isChat } })
                pick.cancel()
                await pick.value
                #expect(f.app.turnLine.waiting.isEmpty)
                c.hangUp()
                try await expectLineWorks(f, host, port, chat: false)
            }
        }

        // MARK: Bounds

        @Test func requestBodiesAreDroppedAfterDecoding() async throws {
            try await withServe(script: longScript) { f, host, port in
                let gate = TestGate()
                host.testDecodeGate = { await gate.wait() }
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: true)))
                #expect(await waitUntil { host.activePhases.contains(.starting) })
                #expect(host.anyRunHoldsBody)
                host.testDecodeGate = nil
                gate.open()
                _ = try #require(await c.read(until: "\"content\":\"x\""))
                #expect(host.activePhases.contains(.generating))
                #expect(!host.anyRunHoldsBody)
                host.stopCurrent()
                _ = f
            }
        }

        @Test func thirtyThirdRequestIsRefusedBeforeDecoding() async throws {
            try await withServe(script: longScript) { f, host, port in
                let gate = TestGate()
                host.testDecodeGate = { await gate.wait() }
                var clients: [ServeTestClient] = []
                for _ in 0..<ServeHost.maxRuns {
                    let c = try #require(ServeTestClient(port: port))
                    c.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: true)))
                    clients.append(c)
                }
                #expect(await waitUntil(timeout: .seconds(10)) { host.activePhases.count == ServeHost.maxRuns })
                let extra = try #require(ServeTestClient(port: port))
                extra.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: true)))
                let r = try #require(await extra.response())
                #expect(r.status == 503)
                #expect(r.head.contains("Retry-After: 5"))
                #expect(r.body.contains("server_is_overloaded"))
                #expect(host.activePhases.count == ServeHost.maxRuns)
                host.testDecodeGate = nil
                gate.open()
                for c in clients { c.hangUp() }
                #expect(await waitUntil(timeout: .seconds(10)) { host.activePhases.isEmpty && f.app.turnLine.current == nil })
            }
        }

        @Test func keepAliveCommentsWhileWaiting() async throws {
            try await withServe(script: longScript, interval: .milliseconds(200)) { _, host, port in
                let first = try #require(ServeTestClient(port: port))
                first.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: true)))
                _ = try #require(await first.read(until: "\"content\":\"x\""))
                let second = try #require(ServeTestClient(port: port))
                second.send(ServeTestClient.http("POST", "/v1/responses", port: port, body: responsesBody(stream: true)))
                let seen = try #require(await second.read(until: ": waiting\n\n"))
                #expect(seen.contains("response.created"))   // the headers and the opening came at once
                _ = try #require(await second.read(until: ": waiting\n\n"))
                #expect(host.waitingCount == 1)
                host.stopCurrent()
            }
        }

        @Test func stopCurrentEndsWithInterrupted() async throws {
            try await withServe(script: longScript) { f, host, port in
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("POST", "/v1/responses", port: port, body: responsesBody(stream: true)))
                _ = try #require(await c.read(until: "response.output_text.delta"))
                host.stopCurrent()
                let rest = try #require(await c.read(until: "interrupted"))
                #expect(rest.contains("response.incomplete"))
                #expect(await waitUntil { host.activity.requests == 1 && f.app.turnLine.current == nil })
                #expect(host.activity.entries.first?.outcome == .stoppedInBismuth)
            }
        }

        @Test func chatAndAPITakeTurns() async throws {
            try await withServe(script: ["tokens": Array(repeating: "y", count: 20), "delayMs": 20]) { f, host, port in
                let session = try #require(f.app.current)
                session.send("a question")
                #expect(await waitUntil { f.app.turnLine.current?.isChat == true })
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: false)))
                #expect(await waitUntil { host.waitingCount == 1 })
                let r = try #require(await c.response(timeoutMs: 10_000))
                #expect(r.status == 200)
                #expect(r.body.contains("yyyy"))
                #expect(await waitUntil { session.isGenerating == false })
                #expect(replies(session) == 1)
                // The other way round: a chat sent while an API request runs waits and then completes.
                let d = try #require(ServeTestClient(port: port))
                d.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: true)))
                #expect(await waitUntil { f.app.turnLine.current?.isChat == false })
                session.send("another question")
                #expect(await waitUntil { f.app.turnLine.waiting.contains { $0.isChat } })
                #expect(session.waitingFor == "Codex")
                _ = try #require(await d.read(until: "data: [DONE]", timeoutMs: 10_000))
                #expect(await waitUntil(timeout: .seconds(10)) { session.isGenerating == false && f.app.turnLine.current == nil })
                #expect(replies(session) == 2)
            }
        }

        @Test func requestBodiesAreNotLogged() async throws {
            try await withServe { _, host, port in
                let secret = "SECRET-PROMPT-7731"
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: false, text: secret)))
                _ = try #require(await c.response())
                #expect(await waitUntil { host.activity.requests == 1 })
                let described = String(describing: host.activity.entries)
                #expect(!described.contains(secret))
                #expect(!described.contains("Hello"))
            }
            // There is no logging hook, so the sources are checked: nothing under Serve may write to a log.
            let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("Sources/BismuthKit/Serve")
            for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) where name.hasSuffix(".swift") {
                let text = try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
                for banned in ["Logger", "os_log", "print(", "NSLog", "BismuthLog", "log.error", "log.info", "log.debug"] {
                    #expect(!text.contains(banned), "\(name) uses \(banned)")
                }
            }
        }

        // MARK: The turn is always given back

        private static let roomy = MemoryBudget(physicalBytes: 64 << 30, gpuWorkingSetBytes: 32 << 30)

        /// The line is empty and a chat and then an API request both run to the end.
        private func expectLineWorks(_ f: AppFixture, _ host: ServeHost, _ port: UInt16, chat: Bool = true) async throws {
            #expect(await waitUntil(timeout: .seconds(5)) { f.app.turnLine.current == nil && host.waitingCount == 0 })
            #expect(f.app.turnLine.waiting.isEmpty)
            if chat {
                let session = try #require(f.app.current)
                session.send("after")
                #expect(await waitUntil(timeout: .seconds(15)) { session.isGenerating == false && f.app.turnLine.current == nil })
                #expect(session.log.blocks.contains { if case .assistantText = $0 { true } else { false } })
            }
        }

        @Test func aLoadFailureReleasesTheTurn() async throws {
            var script = ["tokens": ["ok"], "delayMs": 1] as [String: Any]
            script["failLoadPathContaining"] = "medium"
            try await withServe(script: script, budget: Self.roomy) { f, host, port in
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: false, model: "medium-model")))
                let r = try #require(await c.response())
                #expect(r.status == 500)
                #expect(r.body.contains("server_error"))
                #expect(await waitUntil { host.activity.entries.first?.outcome == .error(code: "server_error") })
                #expect(host.generatingClient == nil && host.loadingModel == nil)
                try await expectLineWorks(f, host, port, chat: false)
                let d = try #require(ServeTestClient(port: port))
                d.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: false)))
                #expect(await d.response()?.status == 200)
            }
        }

        @Test func aThrownEngineErrorReleasesTheTurn() async throws {
            var script = longScript
            script["crashAfter"] = 2
            try await withServe(script: script) { f, host, port in
                for _ in 0..<2 {
                    let c = try #require(ServeTestClient(port: port))
                    c.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: true)))
                    let text = try #require(await c.read(until: "data: [DONE]", timeoutMs: 15_000))
                    #expect(text.contains("server_error"))
                }
                #expect(await waitUntil { host.activity.requests == 2 })
                #expect(host.activity.entries.allSatisfy { $0.outcome == .error(code: "server_error") })
                #expect(await waitUntil(timeout: .seconds(5)) { f.app.turnLine.current == nil })
                #expect(host.generatingClient == nil)
            }
        }

        @Test func hangUpWhileLoadingReleasesTheTurn() async throws {
            var script = ["tokens": ["ok"], "delayMs": 1] as [String: Any]
            script["loadDelayMs"] = 500
            try await withServe(script: script, budget: Self.roomy) { f, host, port in
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: true, model: "medium-model")))
                #expect(await waitUntil { host.loadingModel != nil })
                #expect(host.generatingClient == nil)   // loading is not generating
                c.hangUp()
                #expect(await waitUntil(timeout: .seconds(5)) { host.activity.requests == 1 })
                #expect(host.activity.entries.first?.outcome == .cancelledByClient)
                #expect(host.activity.entries.first?.outputTokens == nil)
                try await expectLineWorks(f, host, port)
            }
        }

        @Test func stoppingTheHostWhileGeneratingReleasesTheTurn() async throws {
            try await withServe(script: longScript) { f, host, port in
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: true)))
                _ = try #require(await c.read(until: "\"content\":\"x\""))
                host.stop()
                #expect(await waitUntil(timeout: .seconds(5)) { host.activity.requests == 1 && f.app.turnLine.current == nil })
                let entry = try #require(host.activity.entries.first)
                #expect(entry.outcome == .stoppedInBismuth)   // not a client hang-up
                #expect((entry.outputTokens ?? 200) < 200)    // the engine saw the cancel
                #expect(host.status == .off)
                try await expectLineWorks(f, host, port)
            }
        }

        @Test func hangUpWhileStartingLeavesNoGhostWaiter() async throws {
            try await withServe(script: longScript) { f, host, port in
                let first = try #require(ServeTestClient(port: port))
                first.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: true)))
                _ = try #require(await first.read(until: "\"content\":\"x\""))
                // Hold the second request after it was accepted and before its decode ends.
                let gate = TestGate()
                host.testDecodeGate = { await gate.wait() }
                let second = try #require(ServeTestClient(port: port))
                second.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: true)))
                #expect(await waitUntil { host.activePhases.contains(.starting) })
                host.testDecodeGate = nil
                second.hangUp()
                // The hang-up reached the host while the run was still starting.
                #expect(await waitUntil { host.activeClientGone.contains(true) })
                #expect(host.activePhases.filter { $0 == .starting }.count == 1)
                gate.open()
                #expect(await waitUntil(timeout: .milliseconds(250)) { host.activity.requests == 1 })
                #expect(host.waitingCount == 0)
                #expect(f.app.turnLine.waiting.isEmpty)
                #expect(host.activity.entries.first?.outcome == .cancelledByClient)
                host.stopCurrent()
                try await expectLineWorks(f, host, port, chat: false)
                let third = try #require(ServeTestClient(port: port))
                third.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: false)))
                #expect(await third.response(timeoutMs: 15_000)?.status == 200)
            }
        }

        @Test func aRequestAcceptedAfterStopIsRefused() async throws {
            try await withServe { _, host, port in
                var refusals: [ServeError] = []
                host.testRefusal = { refusals.append($0) }
                let gate = TestGate()
                host.testAcceptGate = { await gate.wait() }
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: true)))
                try? await Task.sleep(for: .milliseconds(200))   // the handler ran; `accept` is held
                host.stop()
                host.testAcceptGate = nil
                gate.open()
                try? await Task.sleep(for: .milliseconds(200))
                #expect(refusals.count == 1)
                #expect(refusals.first?.status == 503)
                #expect(refusals.first?.code == "server_stopping")
                #expect(refusals.first?.message == "Bismuth stopped serving.")
                #expect(host.activePhases.isEmpty)   // no run was made for it
                #expect(host.activity.requests == 0)
            }
        }

        @Test func launchSweepKeepsFreshImageFolders() throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-sweep-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let old = root.appendingPathComponent("old"), fresh = root.appendingPathComponent("fresh")
            for dir in [old, fresh] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-7200)], ofItemAtPath: old.path)
            AppModel.sweepServeImages(root: root)
            #expect(!FileManager.default.fileExists(atPath: old.path))
            #expect(FileManager.default.fileExists(atPath: fresh.path))
        }

        @Test func appOwnsTheHost() async throws {
            try await withFixture { f in
                await f.app.refreshModels()
                let port = try await f.app.startServing(port: 0, requiredKey: nil)
                #expect(f.app.serveHost?.status == .serving(port: port))
                let c = try #require(ServeTestClient(port: port))
                c.send(ServeTestClient.http("GET", "/v1", port: port))
                #expect(await c.response()?.status == 200)
                f.app.stopServing()
                #expect(f.app.serveHost == nil)
                let gone = ServeTestClient(port: port)
                if let gone {
                    gone.send(ServeTestClient.http("GET", "/v1", port: port))
                    #expect(await gone.response(timeoutMs: 1000) == nil)
                }
            }
        }
    }
}

/// Measurements for the report. Run with BISMUTH_PERF=1.
extension ProcessSuites {
    @MainActor
    @Suite(.enabled(if: ProcessInfo.processInfo.environment["BISMUTH_PERF"] == "1")) struct ServeHostPerfTests {
        @Test func requestToGenerateAndDisconnectToIdle() async throws {
            try await withServe(script: ["tokens": ["ok"], "delayMs": 0]) { _, host, port in
                var latencies: [Double] = []
                host.onGenerateCalled = { elapsed in
                    let d = elapsed.components
                    latencies.append(Double(d.seconds) * 1000 + Double(d.attoseconds) / 1e15)
                }
                for _ in 0..<100 {
                    let c = try #require(ServeTestClient(port: port))
                    c.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: false)))
                    _ = try #require(await c.response())
                }
                host.onGenerateCalled = nil
                latencies.sort()
                print("PERF request->generate median \(latencies[latencies.count / 2]) ms, p95 \(latencies[Int(Double(latencies.count) * 0.95)]) ms, max \(latencies.last ?? 0) ms (n=\(latencies.count))")
            }
            try await withServe(script: longScript) { f, _, port in
                var idle: [Double] = []
                for _ in 0..<20 {
                    let c = try #require(ServeTestClient(port: port))
                    c.send(ServeTestClient.http("POST", "/v1/chat/completions", port: port, body: chatBody(stream: true)))
                    _ = try #require(await c.read(until: "\"content\":\"x\""))
                    let start = ContinuousClock.now
                    c.hangUp()
                    _ = await waitUntil(timeout: .seconds(2)) { f.app.turnLine.current == nil }
                    let d = start.duration(to: .now).components
                    idle.append(Double(d.seconds) * 1000 + Double(d.attoseconds) / 1e15)
                }
                idle.sort()
                print("PERF disconnect->idle median \(idle[idle.count / 2]) ms, max \(idle.last ?? 0) ms (n=\(idle.count))")
            }
        }
    }
}
