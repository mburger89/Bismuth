import Foundation

/// Runs one shell command under `sandbox-exec`, with a profile generated from the chat's scopes. With
/// `scopes.sandbox` off it runs `/bin/zsh` directly and everything else stays the same.
///
/// The command runs in its own process group, with the chat's work folder as its current directory. A timeout or
/// a cancelled task kills the whole group: SIGTERM, then SIGKILL after two seconds.
public struct ShellTool: BismuthTool {
    /// How long a command may run.
    public let timeout: Duration
    /// Called with the pid (also the process group id) and the run's marker right after the command starts. For tests.
    let onSpawn: (@Sendable (Int32, String) -> Void)?

    public init(timeout: Duration = .seconds(120)) {
        self.init(timeout: timeout, onSpawn: nil)
    }

    init(timeout: Duration = .seconds(120), onSpawn: (@Sendable (Int32, String) -> Void)?) {
        self.timeout = timeout
        self.onSpawn = onSpawn
    }

    public var spec: ToolSpec {
        ToolSpec(
            name: "run_shell",
            description: "Run a shell command (zsh) in your work folder. It can read the folders the user allowed and "
                + "write only to the folders they allowed for writing and your work folder. Output and errors are "
                + "returned together, followed by the exit code.",
            parameters: .object([
                "type": .string("object"),
                "properties": .object([
                    "command": .object(["type": .string("string"), "description": .string("The command line")]),
                ]),
                "required": .array([.string("command")]),
            ]),
            isReadOnly: false, group: .shell)
    }

    public func run(_ call: ToolCall, context: ToolContext) async throws -> ToolOutput {
        guard case .string(let command)? = call.arguments["command"], !command.isEmpty else {
            return ToolOutput(text: "Missing argument: command.", isError: true)
        }
        guard context.scopes.shell else {
            return ToolOutput(text: "Shell commands are turned off for this chat.", isError: true)
        }
        let marker = UUID().uuidString
        let fm = FileManager.default
        try? fm.createDirectory(at: context.workDirectory, withIntermediateDirectories: true)
        // The command's own temp folder: the only place under /private/var/folders it may touch.
        var basePath = "/tmp"
        if let resolved = realpath(NSTemporaryDirectory(), nil) {
            basePath = String(cString: resolved)
            free(resolved)
        }
        let base = URL(fileURLWithPath: basePath)
        let temp = base.appendingPathComponent("bismuth-shell-\(UUID().uuidString)")
        do { try fm.createDirectory(at: temp, withIntermediateDirectories: true) } catch {
            return ToolOutput(text: "Could not create a temp folder: \(error.localizedDescription)", isError: true)
        }
        defer { try? fm.removeItem(at: temp) }
        // Every child inherits this descriptor, which is how ProcessSweep finds the ones that left the group.
        let markerFile = open(temp.appendingPathComponent(ProcessSweep.markerFileName(marker)).path,
                              O_CREAT | O_RDONLY, 0o600)
        guard markerFile >= 0 else { return ToolOutput(text: "Could not create a run marker.", isError: true) }
        defer { close(markerFile) }

        let profile: String? = context.scopes.sandbox
            ? SandboxProfile.make(scopes: context.scopes, workDirectory: context.workDirectory,
                                  home: context.home, dataDirectory: context.dataDirectory, tempDirectory: temp)
            : nil
        let env: [String: String] = [
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": context.home.path,
            "TMPDIR": temp.path + "/",
            // zsh makes here-document temp files at TMPPREFIX (default /tmp/zsh), not in TMPDIR, and the sandbox blocks /tmp.
            "TMPPREFIX": temp.path + "/zsh",
            "LANG": "en_US.UTF-8",
            "TERM": "dumb",
            "USER": NSUserName(),
            ProcessSweep.variable: marker,
        ]
        let maxChars = max(1, context.resultBudgetTokens * 4)
        // Stop may have landed while the profile was built; nothing async may sit between this check and the start.
        try Task.checkCancellation()
        let job = try Job.start(profile: profile, command: command, environment: env,
                                workDirectory: context.workDirectory, maxChars: maxChars, marker: marker,
                                markerFD: markerFile)
        onSpawn?(job.pid, marker)

        let timer = Task {
            try await Task.sleep(for: timeout)
            job.markTimedOut()
            await job.terminate()
        }
        let code = await withTaskCancellationHandler {
            await job.waitForExit()
        } onCancel: {
            Task { await job.terminate() }
        }
        timer.cancel()
        let output = await job.finish()
        // Stopped by the caller: everything is dead by now, and the partial output is not a result.
        if Task.isCancelled, !job.timedOut { throw CancellationError() }

        var text = output
        if !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
        let timedOut = job.timedOut
        if timedOut {
            text += "Timed out after \(Self.seconds(timeout)) seconds; the command was stopped.\n"
        }
        text += "Exit code: \(code)"
        return ToolOutput(text: text, isError: timedOut)
    }

    private static func seconds(_ d: Duration) -> String {
        let c = d.components
        let s = Double(c.seconds) + Double(c.attoseconds) / 1e18
        return s == s.rounded() ? String(Int(s)) : String(format: "%.1f", s)
    }
}

/// One running command: its process group, the merged output pipe and the exit.
private final class Job: @unchecked Sendable {
    let pid: pid_t
    let marker: String
    private let lock = NSLock()
    private var exitCode: Int32?
    private var exitWaiters: [CheckedContinuation<Int32, Never>] = []
    private var _timedOut = false
    private let collector: OutputCollector
    private let readerDone = DispatchSemaphore(value: 0)
    private let stopReading = ManagedFlag()

    var timedOut: Bool { lock.lock(); defer { lock.unlock() }; return _timedOut }
    var hasExited: Bool { lock.lock(); defer { lock.unlock() }; return exitCode != nil }
    func markTimedOut() { lock.lock(); _timedOut = true; lock.unlock() }

    private init(pid: pid_t, marker: String, readFD: Int32, maxChars: Int) {
        self.pid = pid
        self.marker = marker
        collector = OutputCollector(maxBytes: maxChars)
        let collector = collector, stop = stopReading, done = readerDone
        let reader = Thread {
            Self.drain(fd: readFD, into: collector, stop: stop)
            close(readFD)
            done.signal()
        }
        reader.start()
        GroupSpawn.reapLeader(pid) { [self] code in
            // Whatever the leader left running in the group is killed now: a command must not leave processes behind.
            if kill(-pid, 0) == 0 { killpg(pid, SIGKILL) }
            ProcessSweep.killAll(marker: marker)
            lock.lock()
            exitCode = code
            let waiters = exitWaiters
            exitWaiters = []
            lock.unlock()
            for w in waiters { w.resume(returning: code) }
        }
    }

    static func start(profile: String?, command: String, environment: [String: String], workDirectory: URL,
                      maxChars: Int, marker: String, markerFD: Int32) throws -> Job {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { throw ServerProcessError.launchFailed(String(cString: strerror(errno))) }
        let devNull = open("/dev/null", O_RDONLY)
        defer { close(fds[1]); if devNull >= 0 { close(devNull) } }
        let pid: pid_t
        do {
            let shell = ["/bin/zsh", "+o", "bgnice", "-c", command]
            pid = try GroupSpawn.spawn(executable: profile == nil ? "/bin/zsh" : "/usr/bin/sandbox-exec",
                                       arguments: profile.map { ["-p", $0] + shell } ?? Array(shell.dropFirst()),
                                       environment: environment, currentDirectory: workDirectory,
                                       stdinFD: devNull, stdoutFD: fds[1], stderrFD: fds[1],
                                       inheritFDs: [(markerFD, ProcessSweep.markerFD)])
        } catch {
            close(fds[0])
            throw error
        }
        return Job(pid: pid, marker: marker, readFD: fds[0], maxChars: maxChars)
    }

    /// Reads until every writer has closed the pipe, or until told to stop (a process that left the group may still
    /// hold the pipe open).
    private static func drain(fd: Int32, into collector: OutputCollector, stop: ManagedFlag) {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let r = poll(&p, 1, 100)
            if r < 0 { if errno == EINTR { continue }; return }
            if r == 0 { if stop.isSet { return }; continue }
            let n = read(fd, &buffer, buffer.count)
            if n > 0 { collector.append(buffer, count: n) } else if n == 0 || errno != EINTR { return }
        }
    }

    func waitForExit() async -> Int32 {
        await withCheckedContinuation { (c: CheckedContinuation<Int32, Never>) in
            lock.lock()
            if let code = exitCode { lock.unlock(); c.resume(returning: code) } else {
                exitWaiters.append(c)
                lock.unlock()
            }
        }
    }

    /// SIGTERM to the group, SIGKILL two seconds later if anything is still there.
    func terminate() async {
        killpg(pid, SIGTERM)
        // Processes that left the group with setsid are found by the marker in their environment.
        for h in ProcessSweep.find(marker: marker) { ProcessSweep.send(h, SIGTERM) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < deadline {
            if hasExited { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
        if kill(-pid, 0) == 0 { killpg(pid, SIGKILL) }
        ProcessSweep.killAll(marker: marker)
    }

    /// The collected output, once the pipe is drained.
    func finish() async -> String {
        // The leader is gone and the group swept; give the reader a moment to reach EOF, then stop it.
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let done = readerDone, stop = stopReading
            DispatchQueue.global().async {
                if done.wait(timeout: .now() + 2) == .timedOut {
                    stop.set()
                    done.wait()
                }
                c.resume()
            }
        }
        return collector.text()
    }
}

private final class ManagedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}

/// Keeps the first and last halves of the output budget and counts what lies between, so a huge output never sits
/// in memory.
private final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private let headLimit: Int
    private let tailLimit: Int
    private var head = Data()
    private var tail = Data()
    private var total = 0

    init(maxBytes: Int) {
        headLimit = max(1, maxBytes / 2)
        tailLimit = max(1, maxBytes - headLimit)
    }

    func append(_ bytes: [UInt8], count: Int) {
        lock.lock(); defer { lock.unlock() }
        total += count
        var rest = bytes[0..<count][...]
        if head.count < headLimit {
            let take = min(headLimit - head.count, rest.count)
            head.append(contentsOf: rest.prefix(take))
            rest = rest.dropFirst(take)
        }
        guard !rest.isEmpty else { return }
        tail.append(contentsOf: rest)
        if tail.count > tailLimit * 2 { tail = Data(tail.suffix(tailLimit)) }
    }

    func text() -> String {
        lock.lock(); defer { lock.unlock() }
        let keptTail = Data(tail.suffix(tailLimit))
        let cut = total - head.count - keptTail.count
        guard cut > 0 else { return String(decoding: head + keptTail, as: UTF8.self) }
        // Cut on line boundaries where there is one, so the numbers around the marker stay whole.
        var h = head
        if let nl = h.lastIndex(of: 10), nl < h.endIndex - 1 { h = h.prefix(through: nl) }
        var t = keptTail
        if let nl = t.firstIndex(of: 10), nl > t.startIndex { t = t.suffix(from: nl + 1) }
        let removed = total - h.count - t.count
        let marker = "\n[... cut \(removed) bytes from the middle of the output ...]\n"
        return String(decoding: h, as: UTF8.self) + marker + String(decoding: t, as: UTF8.self)
    }
}
