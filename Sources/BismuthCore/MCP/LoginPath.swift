import Foundation

/// The `PATH` of the user's login shell, which is what finds `node`, `npx`, `uv` and `python` for a local MCP server.
/// An app launched from the Dock has only the system `PATH`.
public enum LoginPath {
    /// Used when the login shell fails, prints nothing useful or takes longer than `timeout`.
    public static let fallback = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
    static let timeout: TimeInterval = 5

    private actor Cache {
        var value: String?
        var task: Task<String, Never>?

        func get() async -> String {
            if let value { return value }
            if let task { return await task.value }
            let task = Task { await LoginPath.readOffThread(arguments: LoginPath.defaultArguments, timeout: LoginPath.timeout) }
            self.task = task
            let result = await task.value
            value = result // a timeout yields the fallback, which is cached like any answer
            self.task = nil
            return result
        }
    }

    private static let cache = Cache()
    static let defaultArguments = ["-l", "-c", "printf %s \"$PATH\""]
    private static let queue = DispatchQueue(label: "bismuth.mcp.loginpath", qos: .userInitiated)

    /// Runs `/bin/zsh -l -c 'printf %s "$PATH"'` once and remembers the answer. Never throws; falls back instead.
    public static func current() async -> String { await cache.get() }

    static func readOffThread(arguments: [String], timeout: TimeInterval) async -> String {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: read(arguments: arguments, timeout: timeout)) }
        }
    }

    /// The blocking read, bounded by `timeout` as a whole. The shell runs as leader of its own process group; when it
    /// is still holding the pipe at the deadline (a background child inherited stdout) the whole group is killed.
    /// Rc files may print before the `printf`, so only the last line counts.
    static func read(arguments: [String], timeout: TimeInterval) -> String {
        let out = Pipe()
        guard let null = FileHandle(forUpdatingAtPath: "/dev/null") else { return fallback }
        defer { try? null.close() }
        let pid: pid_t
        do {
            pid = try GroupSpawn.spawn(executable: "/bin/zsh", arguments: arguments, environment: ProcessInfo.processInfo.environment,
                                       currentDirectory: URL(fileURLWithPath: NSHomeDirectory()),
                                       stdinFD: null.fileDescriptor, stdoutFD: out.fileHandleForWriting.fileDescriptor,
                                       stderrFD: null.fileDescriptor,
                                       parentFDs: [out.fileHandleForReading.fileDescriptor])
        } catch { return fallback }
        try? out.fileHandleForWriting.close()
        let fd = out.fileHandleForReading.fileDescriptor
        defer { try? out.fileHandleForReading.close() }

        var data = Data()
        var timedOut = false
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { timedOut = true; break }
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, Int32(min(remaining * 1000, 1000)))
            if ready < 0, errno == EINTR { continue }
            if ready <= 0 { continue }
            let n = Foundation.read(fd, &buffer, buffer.count)
            if n <= 0 { break } // end of file
            data.append(contentsOf: buffer[0 ..< n])
        }
        // Signal the group before reaping: the unreaped leader keeps the group id from being reused.
        kill(-pid, SIGKILL)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        guard !timedOut, status == 0 else { return fallback }
        let last = String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline).last.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        return last.contains("/") ? last : fallback
    }
}
