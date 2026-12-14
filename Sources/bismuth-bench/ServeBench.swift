import BismuthCore
import Darwin
import Foundation

/// Measurements for the local model server, with no model and no GPU.
///
/// `bismuth-bench serve [--requests 200] [--hangups 20] [--deltas 20000] [--run <label>] [--out <history file>]`
///
/// It builds a small host from the same parts the app uses: `HTTPServer`, `ServeRequestDecoder`, `ServeOutputParser`, the
/// Chat Completions encoder and an `EngineClient` talking to `BismuthFakeEngine` (no delay). It measures three things:
/// - request to `generate`: from the handler being called to the engine receiving `generate` (decode and set-up included);
/// - encode cost per delta: parser plus encoder, per streamed text piece (CPU only);
/// - client close to engine idle: from the client closing its socket during a stream to the engine's stream ending.
/// The in-app numbers (turn line, model resolution) are in the `BISMUTH_PERF=1` test `ServeHostPerfTests`; this bench has
/// no access to the app's internal types. Build the fake engine first: `swift build -c release --product BismuthFakeEngine`.
enum ServeBench {
    static func run(_ arguments: [String]) async throws {
        var options: [String: String] = [:]
        var index = 2
        while index + 1 < arguments.count {
            guard arguments[index].hasPrefix("--") else { throw BenchRunError("unknown argument \(arguments[index])") }
            options[String(arguments[index].dropFirst(2))] = arguments[index + 1]
            index += 2
        }
        let requests = Int(options["requests"] ?? "") ?? 200
        let hangups = Int(options["hangups"] ?? "") ?? 20
        let deltas = Int(options["deltas"] ?? "") ?? 20_000
        let out = options["out"] ?? "Bench/results/perf-history.jsonl"
        let label = options["run"] ?? "serve"
        let load = BenchRunner.currentLoad()

        let encode = encodeCost(deltas: deltas)
        print(String(format: "serve.encodePerDelta: median %.2f us [min %.2f, max %.2f] per delta over %d batches", encode.median, encode.min, encode.max, 20))

        guard let engineURL = fakeEngineURL() else { throw BenchRunError("BismuthFakeEngine not found; build it or set BISMUTH_FAKE_ENGINE_PATH") }
        let bench = try await Rig.start(engine: engineURL)
        let (latencies, idles) = try await bench.measure(requests: requests, hangups: hangups)
        let toGenerate = BenchFormat.stats(latencies), closeToIdle = BenchFormat.stats(idles)
        let tail = p95(latencies)
        await bench.stop()
        print(String(format: "serve.requestToGenerate: median %.3f ms, p95 %.3f ms, max %.3f ms over %d requests", toGenerate.median, tail, toGenerate.max, requests))
        print(String(format: "serve.closeToIdle: median %.1f ms, max %.1f ms over %d hang-ups", closeToIdle.median, closeToIdle.max, hangups))

        try BenchRunner.appendHistory(
            out: out, scenario: "serve.fakeEngine", run: label, load: load,
            metrics: [("requestToGenerateMs", toGenerate), ("encodePerDeltaUs", encode), ("closeToIdleMs", closeToIdle)],
            note: "release; fake engine, no delay; in-process host built from HTTPServer + decoder + encoder + EngineClient; requests=\(requests), hangups=\(hangups); p95 of request->generate \(String(format: "%.3f", tail)) ms")
    }

    static func fakeEngineURL() -> URL? {
        if let path = ProcessInfo.processInfo.environment["BISMUTH_FAKE_ENGINE_PATH"], !path.isEmpty { return URL(fileURLWithPath: path) }
        let me = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        let beside = me.appendingPathComponent("BismuthFakeEngine")
        return FileManager.default.isExecutableFile(atPath: beside.path) ? beside : nil
    }

    static func p95(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        return sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
    }

    /// Parser plus encoder over `deltas` one-word pieces, in 20 batches. Microseconds per delta.
    static func encodeCost(deltas: Int) -> BenchStats {
        var samples: [Double] = []
        let pieces = ["The ", "quick ", "brown ", "fox ", "jumps ", "over ", "the ", "lazy ", "dog", ". "]
        var sink = 0
        let batch = max(1, deltas / 20)
        for _ in 0..<21 {
            var parser = ServeOutputParser(format: .hermesJSON, tools: [], startsInThinking: false)
            var encoder = ServeChatCompletionsEncoder(model: "bench", stream: true, includeUsage: false, toolNames: [:], created: 0)
            let start = DispatchTime.now().uptimeNanoseconds
            for i in 0..<batch {
                for delta in parser.feed(pieces[i % pieces.count]) { sink &+= encoder.encode(delta).count }
            }
            let ns = Double(DispatchTime.now().uptimeNanoseconds - start)
            samples.append(ns / 1000 / Double(batch))
        }
        if sink == 0 { print("(no output)") }
        // The first batch warms up.
        return BenchFormat.stats(Array(samples.dropFirst()))
    }

    // MARK: - The rig

    final class Rig: @unchecked Sendable {
        let client: EngineClient
        var server: HTTPServer?
        var port: UInt16 = 0
        let lock = NSLock()
        var marks: [Double] = []
        var generating = 0

        init(client: EngineClient) { self.client = client }

        static func start(engine: URL) async throws -> Rig {
            // Fast replies for the latency runs; the hang-up runs ask for a long one through the model name.
            let script = #"{"tokens":["ok"],"delayMs":0}"#
            let client = EngineClient(executable: engine, environment: ProcessInfo.processInfo.environment.merging(["BISMUTH_FAKE_SCRIPT": script]) { $1 })
            _ = try await client.start()
            _ = try await client.load(LoadParams(path: "/dev/null/fake.gguf", contextLength: 8192, kvCache: .f16, gpuLayers: -1))
            let rig = Rig(client: client)
            let server = HTTPServer(port: 0) { [rig] request, writer in rig.handle(request, writer) }
            rig.port = try await server.start()
            rig.server = server
            return rig
        }

        func stop() async {
            server?.stop()
            server = nil
            await client.stop()
        }

        func handle(_ request: HTTPRequest, _ writer: HTTPResponseWriter) {
            let t0 = DispatchTime.now().uptimeNanoseconds
            Task {
                do {
                    let root = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-serve-bench")
                    let decoded = try ServeRequestDecoder.decode(request.body, api: .chatCompletions, imageRoot: root)
                    let id = UUID().uuidString
                    let params = GenerateParams(requestID: id, messages: decoded.messages,
                                                sampling: Sampling(temperature: 0.7, topP: 0.95, topK: 40, minP: 0.05, maxTokens: decoded.maxTokens),
                                                thinking: false, tools: decoded.tools.isEmpty ? nil : decoded.tools)
                    let stream = await client.generate(params)
                    let t1 = DispatchTime.now().uptimeNanoseconds
                    lock.withLock { marks.append(Double(t1 - t0) / 1e6) }
                    var encoder = ServeChatCompletionsEncoder(model: decoded.model, stream: decoded.stream, includeUsage: false,
                                                              toolNames: decoded.toolNames, created: 0)
                    var parser = ServeOutputParser(format: .hermesJSON, tools: [], startsInThinking: false)
                    if decoded.stream {
                        writer.startStream(status: 200, headers: [("Content-Type", "text/event-stream")])
                        _ = writer.write(encoder.opening())
                        writer.onClientGone = { [client] in Task { await client.cancel(requestID: id) } }
                    }
                    var finished: GenerateResult?
                    for try await event in stream {
                        switch event {
                        case .text(let piece):
                            for delta in parser.feed(piece) {
                                let data = encoder.encode(delta)
                                if decoded.stream { _ = writer.write(data) }
                            }
                        case .finished(let result): finished = result
                        }
                    }
                    for delta in parser.finish() { _ = encoder.encode(delta) }
                    let end = finished.map(ServeFinish.completed) ?? .stoppedInBismuth(nil)
                    if decoded.stream { _ = writer.write(encoder.finish(end)); writer.finish() }
                    else { writer.respond(status: 200, headers: [("Content-Type", "application/json")], body: encoder.finish(end)) }
                } catch {
                    writer.respond(status: 500, body: Data("{}".utf8))
                }
            }
        }

        func measure(requests: Int, hangups: Int) async throws -> ([Double], [Double]) {
            let body = Data(#"{"model":"bench","messages":[{"role":"user","content":"hi"}],"stream":false}"#.utf8)
            for _ in 0..<10 { _ = try await Self.exchange(port: port, body: body) }
            lock.withLock { marks.removeAll() }
            for _ in 0..<requests { _ = try await Self.exchange(port: port, body: body) }
            let latencies = lock.withLock { marks }
            guard latencies.count == requests else { throw BenchRunError("saw \(latencies.count) generate calls for \(requests) requests") }
            return (latencies, try await closeToIdle(hangups))
        }

        /// A second engine with a long reply, so a stream is still running when the client leaves.
        func closeToIdle(_ count: Int) async throws -> [Double] {
            await client.stop()
            guard let engine = ServeBench.fakeEngineURL() else { throw BenchRunError("fake engine missing") }
            let long = Self.longScript()
            let slow = EngineClient(executable: engine, environment: ProcessInfo.processInfo.environment.merging(["BISMUTH_FAKE_SCRIPT": long]) { $1 })
            _ = try await slow.start()
            _ = try await slow.load(LoadParams(path: "/dev/null/fake.gguf", contextLength: 8192, kvCache: .f16, gpuLayers: -1))
            defer { Task { await slow.stop() } }
            var samples: [Double] = []
            for _ in 0..<count {
                let id = UUID().uuidString
                let params = GenerateParams(requestID: id, messages: [], sampling: Sampling(temperature: 0.7, topP: 0.95, topK: 40, minP: 0.05), thinking: false)
                let stream = await slow.generate(params)
                var started = false
                var closedAt: UInt64 = 0
                for try await event in stream {
                    if case .text = event, !started {
                        started = true
                        // The client closing: what the host does on `onClientGone` is a cancel to the engine.
                        closedAt = DispatchTime.now().uptimeNanoseconds
                        await slow.cancel(requestID: id)
                    }
                    if case .finished = event {
                        samples.append(Double(DispatchTime.now().uptimeNanoseconds - closedAt) / 1e6)
                    }
                }
            }
            return samples
        }

        static func longScript() -> String {
            let tokens = (0..<4000).map { _ in "\"x\"" }.joined(separator: ",")
            return "{\"tokens\":[\(tokens)],\"delayMs\":2}"
        }

        /// One request on a new connection, read to the end of the response.
        static func exchange(port: UInt16, body: Data) async throws -> Int {
            try await Task.detached {
                let fd = socket(AF_INET, SOCK_STREAM, 0)
                defer { close(fd) }
                var addr = sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = port.bigEndian
                addr.sin_addr.s_addr = inet_addr("127.0.0.1")
                let connected = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
                guard connected == 0 else { throw BenchRunError("connect failed") }
                var tv = timeval(tv_sec: 10, tv_usec: 0)
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                let head = "POST /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                let payload = Data(head.utf8) + body
                _ = payload.withUnsafeBytes { send(fd, $0.baseAddress, payload.count, 0) }
                var received = Data()
                var buffer = [UInt8](repeating: 0, count: 8192)
                while true {
                    let n = recv(fd, &buffer, buffer.count, 0)
                    if n <= 0 { break }
                    received.append(buffer, count: n)
                }
                guard received.starts(with: Data("HTTP/1.1 200".utf8)) else { throw BenchRunError("bad response: \(String(decoding: received.prefix(80), as: UTF8.self))") }
                return received.count
            }.value
        }
    }
}
