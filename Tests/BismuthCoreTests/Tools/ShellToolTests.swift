import Testing
import Foundation
@testable import BismuthCore

/// Runs real commands under the real `sandbox-exec`, in temp folders with a fake home.
@Suite struct ShellToolTests {
    let root: URL
    let home: URL
    let data: URL
    let work: URL
    let readable: URL
    let writable: URL
    let outside: URL

    init() throws {
        let tmp = URL(fileURLWithPath: String(cString: realpath(NSTemporaryDirectory(), nil)!))
        root = tmp.appendingPathComponent("shelltool-\(UUID().uuidString)")
        home = root.appendingPathComponent("home")
        data = home.appendingPathComponent("Library/Application Support/Bismuth")
        work = data.appendingPathComponent("Work/chat")
        readable = home.appendingPathComponent("readable")
        writable = home.appendingPathComponent("writable")
        outside = root.appendingPathComponent("outside")
        for d in [home, data, work, readable, writable, outside, home.appendingPathComponent(".ssh")] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func context(readable: [String]? = nil, writable: [String]? = nil, network: Bool = true,
                 budget: Int = 1_000) -> ToolContext {
        ToolContext(chatID: UUID(), resultBudgetTokens: budget,
                    scopes: Scopes(readable: readable ?? [self.readable.path], writable: writable ?? [self.writable.path],
                                   network: network, shell: true),
                    home: home, workDirectory: work, dataDirectory: data)
    }

    func run(_ command: String, _ ctx: ToolContext, tool: ShellTool = ShellTool()) async throws -> ToolOutput {
        try await tool.run(ToolCall(id: "1", name: "run_shell", arguments: ["command": .string(command)]), context: ctx)
    }

    func exitCode(_ out: ToolOutput) -> Int? {
        guard let line = out.text.split(separator: "\n").last, line.hasPrefix("Exit code: ") else { return nil }
        return Int(line.dropFirst("Exit code: ".count))
    }

    @Test func echoRuns() async throws {
        defer { cleanup() }
        let out = try await run("echo hi", context())
        #expect(out.text.contains("hi"))
        #expect(out.text.hasSuffix("Exit code: 0"))
        #expect(!out.isError)
    }

    @Test func runsInWorkDirectoryAndReadsReadable() async throws {
        defer { cleanup() }
        try "data".write(to: readable.appendingPathComponent("f"), atomically: true, encoding: .utf8)
        let out = try await run("pwd; cat \(readable.path)/f; ls \(readable.path)", context())
        #expect(out.text.contains(work.path))
        #expect(out.text.contains("data"))
        #expect(exitCode(out) == 0)
    }

    @Test func cannotReadOutsideReadable() async throws {
        defer { cleanup() }
        try "secret".write(to: outside.appendingPathComponent("f"), atomically: true, encoding: .utf8)
        let out = try await run("cat \(outside.path)/f", context())
        #expect(exitCode(out) != 0)
        #expect(!out.text.contains("secret"))
    }

    @Test func cannotReadDenyList() async throws {
        defer { cleanup() }
        try "secret".write(to: home.appendingPathComponent(".ssh/id"), atomically: true, encoding: .utf8)
        try "secret".write(to: data.appendingPathComponent("permissions.json"), atomically: true, encoding: .utf8)
        let ctx = context(readable: [home.path])
        let ssh = try await run("cat \(home.path)/.ssh/id", ctx)
        #expect(exitCode(ssh) != 0)
        #expect(!ssh.text.contains("secret"))
        let own = try await run("cat '\(data.path)/permissions.json'", ctx)
        #expect(exitCode(own) != 0)
        #expect(!own.text.contains("secret"))
        // Writing into the deny-list fails too.
        let write = try await run("echo x > \(home.path)/.ssh/new", context(readable: [home.path], writable: [home.path]))
        #expect(exitCode(write) != 0)
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent(".ssh/new").path))
    }

    @Test func cannotReadThroughSymlinkIntoDenyList() async throws {
        defer { cleanup() }
        try "secret".write(to: home.appendingPathComponent(".ssh/id"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: readable.appendingPathComponent("link"),
                                                   withDestinationURL: home.appendingPathComponent(".ssh/id"))
        let out = try await run("cat \(readable.path)/link", context())
        #expect(exitCode(out) != 0)
        #expect(!out.text.contains("secret"))
    }

    @Test func cannotReadDenyListCaseVariant() async throws {
        defer { cleanup() }
        try "secret".write(to: home.appendingPathComponent(".ssh/id"), atomically: true, encoding: .utf8)
        let out = try await run("cat \(home.path)/.SSH/id", context(readable: [home.path]))
        #expect(exitCode(out) != 0)
        #expect(!out.text.contains("secret"))
    }

    @Test func cannotWriteOutsideWritable() async throws {
        defer { cleanup() }
        let ctx = context()
        let denied = try await run("touch \(readable.path)/x", ctx)
        #expect(exitCode(denied) != 0)
        #expect(!FileManager.default.fileExists(atPath: readable.appendingPathComponent("x").path))
        let inWork = try await run("touch ./x", ctx)
        #expect(exitCode(inWork) == 0)
        #expect(FileManager.default.fileExists(atPath: work.appendingPathComponent("x").path))
        let inWritable = try await run("touch \(writable.path)/y", ctx)
        #expect(exitCode(inWritable) == 0)
        let temp = try await run("t=$(mktemp -p \"$TMPDIR\") && echo ok > $t && cat $t", ctx)
        #expect(exitCode(temp) == 0)
        #expect(temp.text.contains("ok"))
    }

    @Test func networkOnRefusesUnixSocket() async throws {
        defer { cleanup() }
        // Unix socket paths are limited to about 100 bytes, so the folder is a short one.
        let short = URL(fileURLWithPath: "/private/tmp/bs-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: short, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: short) }
        let socketPath = short.appendingPathComponent("s.sock").path
        let listener = try UnixListener(path: socketPath)
        defer { listener.close() }
        let on = try await run("/usr/bin/nc -U -w 2 \(socketPath) </dev/null", context(readable: [short.path], network: true))
        #expect(exitCode(on) != 0)
        // Control: without the sandbox the same socket accepts a connection.
        #expect(listener.canConnect())
    }

    @Test func networkOnResolvesNames() async throws {
        defer { cleanup() }
        let on = try await run("/usr/bin/dscacheutil -q host -a name localhost", context(network: true))
        #expect(on.text.contains("127.0.0.1"))
        #expect(exitCode(on) == 0)
    }

    @Test func cannotReadMoreCredentials() async throws {
        defer { cleanup() }
        try "machine x password y".write(to: home.appendingPathComponent(".netrc"), atomically: true, encoding: .utf8)
        let ctx = context(readable: [home.path])
        let out = try await run("cat \(home.path)/.netrc", ctx)
        #expect(exitCode(out) != 0)
        #expect(!out.text.contains("password"))
        let read = try await ReadFileTool().run(
            ToolCall(id: "1", name: "read_file", arguments: ["path": .string(home.path + "/.netrc")]), context: ctx)
        #expect(read.isError)
        #expect(!read.text.contains("password"))
    }

    @Test func networkOffBlocksSockets() async throws {
        defer { cleanup() }
        let listener = try LocalListener()
        defer { listener.close() }
        let off = try await run("/usr/bin/nc -z -w 2 127.0.0.1 \(listener.port)", context(network: false))
        #expect(exitCode(off) != 0)
        let on = try await run("/usr/bin/nc -z -w 2 127.0.0.1 \(listener.port)", context(network: true))
        #expect(exitCode(on) == 0)
    }

    @Test func cancelledBeforeStartNeverSpawns() async throws {
        defer { cleanup() }
        let spawned = PIDBox()
        let tool = ShellTool(onSpawn: { pid, _ in spawned.set(pid) })
        let ctx = context()
        // The task runs the tool only once it is already cancelled, as when Stop lands during setup.
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            return try await run("echo hi", ctx, tool: tool)
        }
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("expected CancellationError")
        } catch is CancellationError {}
        #expect(spawned.value == nil)
    }

    @Test func timeoutKillsGroup() async throws {
        defer { cleanup() }
        let spawned = PIDBox()
        let tool = ShellTool(timeout: .seconds(1), onSpawn: { pid, _ in spawned.set(pid) })
        let start = ContinuousClock.now
        let out = try await run("sleep 100 & sleep 100; wait", context(), tool: tool)
        #expect(ContinuousClock.now - start < .seconds(4))
        #expect(out.text.contains("Timed out"))
        let pgid = try #require(spawned.value)
        #expect(groupMembers(pgid).isEmpty)
    }

    @Test func setsidChildIsKilled() async throws {
        defer { cleanup() }
        let spawned = PIDBox()
        let marker = MarkerBox()
        let tool = ShellTool(timeout: .seconds(1), onSpawn: { pid, m in spawned.set(pid); marker.set(m) })
        let ctx = context()
        let task = Task {
            try await run(#"/usr/bin/perl -e 'use POSIX; if(fork()==0){setsid(); exec("/bin/sleep","100")}'; sleep 100"#,
                          ctx, tool: tool)
        }
        // Wait until the escaped child exists: it carries the marker but is in another process group.
        var escaped: [ProcessSweep.Handle] = []
        for _ in 0..<40 where escaped.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
            guard let pgid = spawned.value, let m = marker.value else { continue }
            escaped = ProcessSweep.find(marker: m).filter { getpgid($0.pid) != pgid && getpgid($0.pid) > 0 }
        }
        #expect(!escaped.isEmpty, "\(String(describing: marker.value)) \(ProcessSweep.find(marker: marker.value ?? ""))")
        let start = ContinuousClock.now
        let out = try await task.value
        #expect(ContinuousClock.now - start < .seconds(4))
        #expect(out.text.contains("Timed out"))
        #expect(ProcessSweep.find(marker: try #require(marker.value)).isEmpty)
        for h in escaped { #expect(ProcessSweep.handle(h.pid) != h) }
        #expect(groupMembers(try #require(spawned.value)).isEmpty)
    }

    @Test func cancelKillsBackgroundChildren() async throws {
        defer { cleanup() }
        let spawned = PIDBox()
        let tool = ShellTool(onSpawn: { pid, _ in spawned.set(pid) })
        let ctx = context()
        let task = Task { try await run("sleep 100 & sleep 100; wait", ctx, tool: tool) }
        for _ in 0..<100 where spawned.value == nil { try await Task.sleep(for: .milliseconds(20)) }
        let pgid = try #require(spawned.value)
        try await Task.sleep(for: .milliseconds(300))
        #expect(!groupMembers(pgid).isEmpty)
        task.cancel()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !groupMembers(pgid).isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(groupMembers(pgid).isEmpty)
        do { _ = try await task.value; Issue.record("cancelled run returned") } catch is CancellationError {}
    }

    @Test func backgroundChildrenDieWhenCommandEnds() async throws {
        defer { cleanup() }
        let spawned = PIDBox()
        let tool = ShellTool(onSpawn: { pid, _ in spawned.set(pid) })
        let out = try await run("sleep 100 & echo done", context(), tool: tool)
        #expect(out.text.contains("done"))
        #expect(groupMembers(try #require(spawned.value)).isEmpty)
    }

    @Test func outputKeepsHeadAndTail() async throws {
        defer { cleanup() }
        let out = try await run("seq 1 200000", context(budget: 1_000))
        let lines = out.text.split(separator: "\n")
        #expect(lines.first == "1")
        #expect(lines.contains("200000"))
        #expect(out.text.contains("cut"))
        #expect(out.text.utf8.count < 1_000 * 4 + 200)
        #expect(exitCode(out) == 0)
    }

    @Test func profileEscapesPathsAndPutsDenyRulesLast() throws {
        defer { cleanup() }
        let odd = home.appendingPathComponent("we\"ird\\dir")
        try FileManager.default.createDirectory(at: odd, withIntermediateDirectories: true)
        let profile = SandboxProfile.make(scopes: Scopes(readable: [odd.path], writable: [], network: false, shell: true),
                                          workDirectory: work, home: home, dataDirectory: data)
        #expect(profile.contains("we\\\"ird\\\\dir"))
        let lines = profile.split(separator: "\n").map(String.init)
        let lastAllow = try #require(lines.lastIndex { $0.hasPrefix("(allow") || $0.hasPrefix("    (") })
        let firstDeny = try #require(lines.dropFirst().firstIndex { $0.hasPrefix("(deny file") })
        #expect(firstDeny > lastAllow)
        #expect(!profile.contains("(allow network"))
        #expect(profile.contains("/private/") || !home.path.hasPrefix("/var"))
    }

    @Test func commandTempFolderIsRemovedAfterwards() async throws {
        defer { cleanup() }
        let out = try await run("echo $TMPDIR", context())
        let tmp = out.text.split(separator: "\n").first.map(String.init) ?? ""
        #expect(tmp.contains("bismuth-shell-"))
        #expect(!FileManager.default.fileExists(atPath: tmp))
    }

    @Test func shellRunsUnsandboxedWhenOff() async throws {
        defer { cleanup() }
        let probe = home.appendingPathComponent("probe")
        let denied = try await run("touch \(probe.path)", context())
        #expect(exitCode(denied) != 0)
        #expect(!FileManager.default.fileExists(atPath: probe.path))

        var ctx = context()
        ctx.scopes.sandbox = false
        let allowed = try await run("touch \(probe.path) && echo $TMPDIR", ctx)
        #expect(exitCode(allowed) == 0)
        #expect(FileManager.default.fileExists(atPath: probe.path))
        // Everything else stays: the per-run TMPDIR is made and removed.
        let tmp = allowed.text.split(separator: "\n").first.map(String.init) ?? ""
        #expect(tmp.contains("bismuth-shell-"))
        #expect(!FileManager.default.fileExists(atPath: tmp))
        try? FileManager.default.removeItem(at: probe)
    }

    @Test func hereDocumentWritesAMultiLineFile() async throws {
        defer { cleanup() }
        let command = "cat > f.txt << 'EOF'\nline one\n  line $two\nEOF\ncat f.txt"
        let out = try await run(command, context())
        #expect(exitCode(out) == 0, Comment(rawValue: out.text))
        #expect(try String(contentsOf: work.appendingPathComponent("f.txt"), encoding: .utf8) == "line one\n  line $two\n")
    }

    @Test func hereStringWorks() async throws {
        defer { cleanup() }
        let out = try await run("cat <<< hello", context())
        #expect(exitCode(out) == 0, Comment(rawValue: out.text))
        #expect(out.text.contains("hello"))
    }

    @Test func slashTmpStaysUnwritable() async throws {
        defer { cleanup() }
        let name = "bismuth-probe-\(UUID().uuidString)"
        let out = try await run("touch /tmp/\(name)", context())
        defer { try? FileManager.default.removeItem(atPath: "/tmp/" + name) }
        #expect(exitCode(out) != 0)
        #expect(!FileManager.default.fileExists(atPath: "/tmp/" + name))
    }

    @Test func nonZeroExitIsReported() async throws {
        defer { cleanup() }
        let out = try await run("echo oops >&2; exit 3", context())
        #expect(out.text.contains("oops"))
        #expect(exitCode(out) == 3)
    }
}

final class MarkerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var m: String?
    func set(_ v: String) { lock.lock(); m = v; lock.unlock() }
    var value: String? { lock.lock(); defer { lock.unlock() }; return m }
}

/// A listening unix-domain socket, in this process.
final class UnixListener: @unchecked Sendable {
    private var fd: Int32
    private let path: String

    init(path: String) throws {
        self.path = path
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        _ = withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            path.withCString { strlcpy(raw.baseAddress!.assumingMemoryBound(to: CChar.self), $0, raw.count) }
        }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(s, 16) == 0 else { Darwin.close(s); throw POSIXError(.EADDRNOTAVAIL) }
        fd = s
    }

    func canConnect() -> Bool {
        let c = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { Darwin.close(c) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        _ = withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            path.withCString { strlcpy(raw.baseAddress!.assumingMemoryBound(to: CChar.self), $0, raw.count) }
        }
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(c, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        } == 0
    }

    func close() {
        if fd >= 0 { Darwin.close(fd); fd = -1; unlink(path) }
    }
}

/// Holds the pid of the command a test started.
final class PIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: Int32?
    func set(_ p: Int32) { lock.lock(); pid = p; lock.unlock() }
    var value: Int32? { lock.lock(); defer { lock.unlock() }; return pid }
}

/// The pids still in process group `pgid`, from `ps -o pid,pgid`.
func groupMembers(_ pgid: Int32) -> [Int32] {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/ps")
    p.arguments = ["-axo", "pid=,pgid=,stat="]
    let pipe = Pipe()
    p.standardOutput = pipe
    try? p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line in
        let f = line.split(separator: " ")
        guard f.count >= 3, Int32(f[1]) == pgid, !f[2].hasPrefix("Z") else { return nil }
        return Int32(f[0])
    }
}

/// A listening TCP socket on 127.0.0.1, in this process, so no external `nc` listener is left behind.
final class LocalListener: @unchecked Sendable {
    private var fd: Int32
    let port: UInt16

    init() throws {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(s, 16) == 0 else { Darwin.close(s); throw POSIXError(.EADDRNOTAVAIL) }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(s, $0, &len) }
        }
        fd = s
        port = UInt16(bigEndian: addr.sin_port)
    }

    func close() {
        if fd >= 0 { Darwin.close(fd); fd = -1 }
    }
}
