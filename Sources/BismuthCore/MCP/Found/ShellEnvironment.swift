import Foundation

/// Reads environment variables from the user's login shell, which is where other apps get the values for their
/// `${NAME}` references. An app launched from the Dock doesn't have the shell's variables.
public actor ShellEnvironment {
    private let shell: String
    private let timeout: Duration
    private var known: [String: String?] = [:]
    private var inFlight: Task<Void, Never>?
    private static let queue = DispatchQueue(label: "bismuth.mcp.shellenvironment", qos: .userInitiated, attributes: .concurrent)

    public init(shell: String = "/bin/zsh", timeout: Duration = .seconds(5)) {
        self.shell = shell
        self.timeout = timeout
    }

    /// Values of `names` from `zsh -l -i -c`, read once per name per run; unset or timed out → absent; set but empty → "". Never logged.
    public func values(_ names: Set<String>) async -> [String: String] {
        let valid = names.filter(Self.isValid)
        while let pending = inFlight { await pending.value } // one shell at a time; later callers then hit the cache
        let missing = valid.filter { known[$0] == nil }.sorted()
        if !missing.isEmpty {
            let shell = shell
            let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
            let task = Task { [missing] in
                let read = await Self.readOffThread(shell: shell, names: missing, timeout: seconds)
                self.finish(missing, read)
            }
            inFlight = task
            await task.value
        }
        var result: [String: String] = [:]
        for name in valid { if let value = known[name] ?? nil { result[name] = value } }
        return result
    }

    /// Remembers the answer and clears `inFlight` in one actor hop, so no waiter sees a finished task still in place.
    private func finish(_ names: [String], _ read: [String: String]) {
        for name in names { known[name] = .some(read[name]) } // an unset name is remembered too
        inFlight = nil
    }

    static func isValid(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, first == "_" || (first.isASCII && CharacterSet.letters.contains(first)) else { return false }
        return name.unicodeScalars.allSatisfy { $0 == "_" || ($0.isASCII && CharacterSet.alphanumerics.contains($0)) }
    }

    private static func readOffThread(shell: String, names: [String], timeout: TimeInterval) async -> [String: String] {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: read(shell: shell, names: names, timeout: timeout)) }
        }
    }

    /// Blocking read bounded by `timeout`; the shell leads its own process group, which is killed afterwards.
    /// Rc files may print before our output, so only the last `3 × names.count` NUL-separated fields count (name, `+1` if set, value).
    /// Reading stops as soon as that many NULs have arrived, so a background child holding stdout open costs nothing.
    static func read(shell: String, names: [String], timeout: TimeInterval) -> [String: String] {
        let script = "printf '\\0'; " + names.map { "printf '%s\\0%s\\0%s\\0' \($0) \"${\($0)+1}\" \"${\($0)-}\"" }.joined(separator: "; ")
        let out = Pipe()
        guard let null = FileHandle(forUpdatingAtPath: "/dev/null") else { return [:] }
        defer { try? null.close() }
        let pid: pid_t
        do {
            pid = try GroupSpawn.spawn(executable: shell, arguments: ["-l", "-i", "-c", script],
                                       environment: ProcessInfo.processInfo.environment,
                                       currentDirectory: URL(fileURLWithPath: NSHomeDirectory()),
                                       stdinFD: null.fileDescriptor, stdoutFD: out.fileHandleForWriting.fileDescriptor,
                                       stderrFD: null.fileDescriptor,
                                       parentFDs: [out.fileHandleForReading.fileDescriptor])
        } catch { return [:] }
        try? out.fileHandleForWriting.close()
        let fd = out.fileHandleForReading.fileDescriptor
        defer { try? out.fileHandleForReading.close() }

        var data = Data()
        let needed = names.count * 3 + 1 // the leading marker plus three terminated fields per name
        var nulls = 0
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, Int32(min(remaining * 1000, 1000)))
            if ready < 0, errno == EINTR { continue }
            if ready <= 0 { continue }
            let n = Foundation.read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            data.append(contentsOf: buffer[0 ..< n])
            nulls += buffer[0 ..< n].filter { $0 == 0 }.count
            if nulls >= needed { break }
        }
        kill(-pid, SIGKILL)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        guard nulls >= needed else { return [:] } // a partial answer is no answer

        var fields = data.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        fields.removeLast() // whatever follows the last NUL
        let tail = Array(fields.suffix(names.count * 3))
        var result: [String: String] = [:]
        for index in stride(from: 0, to: tail.count, by: 3) {
            let name = tail[index]
            if names.contains(name), tail[index + 1] == "1" { result[name] = tail[index + 2] }
        }
        return result
    }
}
