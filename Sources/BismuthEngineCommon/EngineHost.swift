import BismuthCore
import Darwin
import Foundation

/// A gate one task waits on and another opens; safe whichever happens first, and resumes the waiter exactly once.
package final class OneShotGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiter: CheckedContinuation<Void, Never>?

    package init() {}

    package func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if isOpen {
                lock.unlock()
                continuation.resume()
            } else {
                waiter = continuation
                lock.unlock()
            }
        }
    }

    package func open() {
        lock.lock()
        isOpen = true
        let pending = waiter
        waiter = nil
        lock.unlock()
        pending?.resume()
    }
}

/// Cancel requests, readable from the generation thread without an await. Ids of generations that are pending or
/// running are tracked. The RPC layer runs a request in a Task but handles the notification behind it inline, so a
/// `chat.cancel` can arrive before its generate registers; cancels for unknown ids are therefore remembered in a small
/// bounded window (the last 16) and applied when the id registers. Request ids are unique, so a remembered cancel never
/// hits a later, unrelated generation.
package final class CancelFlags: @unchecked Sendable {
    private static let earlyWindow = 16
    private let lock = NSLock()
    private var active: Set<String> = []
    private var cancelled: Set<String> = []
    private var early: [String] = []

    package init() {}

    package func register(_ id: String) {
        lock.lock()
        active.insert(id)
        if let index = early.firstIndex(of: id) {
            early.remove(at: index)
            cancelled.insert(id)
        }
        lock.unlock()
    }
    package func cancel(_ id: String) {
        lock.lock()
        if active.contains(id) {
            cancelled.insert(id)
        } else if !early.contains(id) {
            early.append(id)
            if early.count > Self.earlyWindow { early.removeFirst() }
        }
        lock.unlock()
    }
    package func finish(_ id: String) { lock.lock(); active.remove(id); cancelled.remove(id); lock.unlock() }
    package func isCancelled(_ id: String) -> Bool { lock.lock(); defer { lock.unlock() }; return cancelled.contains(id) }
}

extension Duration {
    package var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}

/// What a helper process serves: the engine-specific half of the JSON-RPC server.
package protocol EngineBackend: Actor {
    nonisolated func requestCancel(_ id: String)
    /// Called before the generate request is handed to the actor, so a cancel that follows right behind it is not lost.
    nonisolated func registerPending(_ id: String)
    func handle(_ method: String, _ params: JSONValue?, connection: JSONRPCConnection) async -> Result<JSONValue, JSONRPCError>
    func shutdown() async
}

/// The helper process's JSON-RPC server loop, shared by both engines. stdout carries only RPC frames; diagnostics go to
/// stderr and never include prompts or replies.
package enum EngineHost {
    /// Serves stdin/stdout until stdin closes, then exits.
    package static func run(_ backend: some EngineBackend) async -> Never {
        // Keep stdout for RPC: anything a library prints to fd 1 goes to stderr instead.
        let rpcOut = FileHandle(fileDescriptor: dup(STDOUT_FILENO), closeOnDealloc: false)
        dup2(STDERR_FILENO, STDOUT_FILENO)
        // Parked here until stdin closes; resumed exactly once by the EOF handler (never dropped unresumed).
        let eof = OneShotGate()
        let channel = StdioChannel(output: rpcOut, onEOF: {
            Task {
                await backend.shutdown()
                eof.open()
            }
        })
        let connection = JSONRPCConnection(channel: channel, requestTimeout: .seconds(10))
        await connection.onNotification { method, params in
            if method == EngineMethod.cancel, let id = params?["requestID"]?.stringValue { backend.requestCancel(id) }
        }
        await connection.onRequest { method, params in
            if method == EngineMethod.generate, let id = params?["requestID"]?.stringValue { backend.registerPending(id) }
            return await backend.handle(method, params, connection: connection)
        }
        await connection.start()
        await eof.wait()
        _exit(0)
    }
}

/// Streams generated pieces to the app as `chat.token` notifications.
package enum TokenForwarder {
    /// The sink the generation thread yields pieces into, and the task that sends each as a `chat.token` notification,
    /// in order. Finish the sink, then await `done` before replying.
    package static func start(requestID: String, connection: JSONRPCConnection)
        -> (sink: AsyncStream<String>.Continuation, done: Task<Void, Never>) {
        // Pieces go through a stream so the decode thread never waits on the connection.
        let (pieces, sink) = AsyncStream<String>.makeStream(bufferingPolicy: .unbounded)
        let done = Task {
            let encoder = JSONEncoder()
            for await text in pieces {
                guard let params = try? encoder.encode(TokenNote(requestID: requestID, text: text)) else { continue }
                var body = Data("{\"jsonrpc\":\"2.0\",\"method\":\"\(EngineMethod.token)\",\"params\":".utf8)
                body.append(params)
                body.append(UInt8(ascii: "}"))
                try? await connection.notify(encodedBody: body)
            }
        }
        return (sink, done)
    }
}

/// Reply and request helpers both engines use.
package enum EngineReply {
    package static let badParams = JSONRPCError(code: -32602, message: "bad params")

    package static func encode(_ value: some Encodable) -> JSONValue {
        guard let data = try? JSONEncoder().encode(value), let json = JSONValue.parse(data) else { return .null }
        return json
    }

    package static func decode<T: Decodable>(_ value: JSONValue?) -> T? {
        guard let value, let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    package static func residentBytes() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? UInt64(info.resident_size) : 0
    }

    /// Every image path in the messages, in prompt order.
    package static func imagePaths(in messages: [WireMessage]) -> [String] {
        messages.flatMap { $0.imagePaths ?? [] }
    }

    /// One thing the model is shown, in prompt order: a picture, or a video moment whose frames merge into one chunk (a
    /// moment with a single frame sends it twice) or, for a model that does not merge, just its first frame as a picture.
    package enum MediaInput: Equatable, Sendable {
        case picture(String)
        case moment(frames: [String], merged: Bool)

        /// The files this input reads, in marker order.
        package var paths: [String] {
            switch self {
            case .picture(let path): [path]
            case .moment(let frames, _): frames
            }
        }
    }

    /// Every picture and moment of the messages in the order their markers are inserted: per message all pictures, then
    /// its clips' moments in order. A moment with no frame is left out, as `PromptRenderer.insertingMarkers` leaves it out.
    /// `merging` is true where the engine merges a moment's two frames.
    package static func mediaInputs(in messages: [WireMessage], merging: Bool) -> [MediaInput] {
        messages.flatMap { message -> [MediaInput] in
            let pictures = (message.imagePaths ?? []).map { MediaInput.picture($0) }
            let moments = PromptRenderer.moments(of: message).map { moment -> MediaInput in
                let first = moment.paths[0]
                return merging ? .moment(frames: [first, moment.paths.count > 1 ? moment.paths[1] : first], merged: true)
                               : .moment(frames: [first], merged: false)
            }
            return pictures + moments
        }
    }

    /// The error for a request that carries images or videos when the model cannot see them; nil when the request can go ahead.
    package static func imageError(for messages: [WireMessage], canSeeImages: Bool) -> String? {
        guard !canSeeImages else { return nil }
        let hasClips = messages.contains { !PromptRenderer.moments(of: $0).isEmpty }
        return !imagePaths(in: messages).isEmpty || hasClips ? "This model can't see images." : nil
    }

    /// Writes `<prefix>: <line>` to stderr.
    package static func diagnostic(_ line: String, prefix: String) {
        FileHandle.standardError.write(Data("\(prefix): \(line)\n".utf8))
    }
}
