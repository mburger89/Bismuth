import BismuthCore
import Foundation

/// Splits a program's output into lines, none longer than the limit.
struct AgentLines {
    private var decoder = NDJSONLineDecoder()
    private let lineLimit: Int
    /// Bytes of the line that hasn't ended yet.
    private var pending = 0

    init(lineLimit: Int = NDJSONLineDecoder.maxLineBytes) { self.lineLimit = lineLimit }

    /// Throws on a line longer than the limit.
    mutating func append(_ data: Data) throws -> [Data] {
        let lines = try decoder.append(data)
        pending = data.lastIndex(of: UInt8(ascii: "\n")).map { data.endIndex - $0 - 1 } ?? pending + data.count
        if pending > lineLimit || lines.contains(where: { $0.count > lineLimit }) { throw RPCFramingError.bodyTooLarge }
        return lines
    }
}

/// What every agent's program needs: ending it and what it started, and one-off runs.
enum AgentProgram {
    /// Returns once the program and what it started are gone. `gently` leaves it half a second to leave by itself once its
    /// input is closed.
    static func end(_ process: ServerProcess, marker: String, gently: Bool) async {
        if gently {
            // Not awaited: closing waits for a write in progress, which only the program's end may free.
            Task { await process.close() }
            await exit(of: process, within: .milliseconds(500))
        }
        await process.stop(grace: gently ? .milliseconds(1500) : .zero)
        if let group = process.processGroupID, kill(-group, 0) == 0 { kill(-group, SIGKILL) }
        if !marker.isEmpty { ProcessSweep.killAll(marker: marker) }
        await process.close()
    }

    /// Kills the program's group at once, without waiting.
    static func killGroup(of process: ServerProcess?) {
        if let process, process.isRunning, let group = process.processGroupID { kill(-group, SIGKILL) }
    }

    static func exit(of process: ServerProcess, within limit: Duration) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { for await _ in process.exited {} }
            group.addTask { try? await Task.sleep(for: limit) }
            await group.next()
            group.cancelAll()
        }
    }

    /// Runs a command with no input to its end and returns what it wrote (up to 1 MiB) and its exit status. Nil when it
    /// can't be started, at the deadline, or when the task is cancelled. It and what it started are gone on return.
    static func run(_ path: String, arguments: [String], environment: [String: String], currentDirectory: URL,
                    deadline: ContinuousClock.Instant) async -> (output: Data, status: Int32)? {
        guard !Task.isCancelled,
              let process = try? ServerProcess(executable: path, arguments: arguments, environment: environment,
                                               currentDirectory: currentDirectory, processGroup: true) else { return nil }
        await process.close()
        let result = await first(by: deadline) {
            var all = Data()
            for await data in process.incoming where all.count < 1 << 20 { all.append(data) }
            var status: Int32 = -1
            for await code in process.exited { status = code }
            return (output: all, status: status)
        }
        await end(process, marker: environment[ProcessSweep.variable] ?? "", gently: false)
        return result
    }

    /// The work's value, or nil at the deadline or on cancellation. Not a task group, which would wait for work that can't be
    /// cancelled, like the login shell's `PATH` lookup.
    static func first<T: Sendable>(by deadline: ContinuousClock.Instant,
                                   _ work: @escaping @Sendable () async -> T) async -> T? {
        let (values, value) = AsyncStream<T?>.makeStream()
        let working = Task {
            value.yield(await work())
            value.finish()
        }
        let timer = Task {
            try? await Task.sleep(until: deadline, clock: .continuous)
            value.yield(nil)
            value.finish()
        }
        defer {
            working.cancel()
            timer.cancel()
        }
        for await first in values { return first }
        return nil
    }
}
