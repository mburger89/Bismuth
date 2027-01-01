@testable import BismuthCore
import Darwin
import Foundation
import Testing
@testable import BismuthTerminal

@Suite struct LauncherTests {
    /// A short private directory (a Unix socket path must stay under 104 bytes), deleted by the caller.
    private func scratch() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bm-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }

    private func script(_ body: String, in directory: URL, name: String = "app.sh") throws -> URL {
        let url = directory.appendingPathComponent(name)
        try ("#!/bin/sh\n" + body).write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    /// Stands in for the app: after 300 ms a Python process listens on `$BM_DIR/s` and records its pid and arguments.
    private func fakeApp(in directory: URL) throws -> URL {
        try script("""
            exec python3 -I -c '
            import os, socket, sys, time
            time.sleep(0.3)
            d = os.environ["BM_DIR"]
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.bind(os.path.join(d, "s"))
            # The files first: the launcher returns as soon as it can connect.
            open(os.path.join(d, "args"), "w").write(" ".join(sys.argv[1:]))
            open(os.path.join(d, "pid"), "w").write(str(os.getpid()))
            s.listen(4)
            time.sleep(30)
            ' "$@"
            """, in: directory)
    }

    @Test func appExecutableInBundleAndBuildDir() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let helpers = root.appendingPathComponent("Bismuth.app/Contents/Helpers")
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        let cli = helpers.appendingPathComponent("bismuth-cli")
        FileManager.default.createFile(atPath: cli.path, contents: Data())
        let bundled = Launcher.appExecutable(cliPath: cli, environment: [:])
        #expect(bundled?.path.hasSuffix("/Bismuth.app/Contents/MacOS/Bismuth") == true)
        // Through the `~/.local/bin/bismuth` symlink.
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let link = bin.appendingPathComponent("bismuth")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: cli)
        #expect(Launcher.appExecutable(cliPath: link, environment: [:])?.path.hasSuffix("/Bismuth.app/Contents/MacOS/Bismuth") == true)
        // A build folder: the app is the sibling.
        let build = root.appendingPathComponent("debug")
        try FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
        let built = build.appendingPathComponent("bismuth-cli")
        FileManager.default.createFile(atPath: built.path, contents: Data())
        #expect(Launcher.appExecutable(cliPath: built, environment: [:])?.path.hasSuffix("/debug/Bismuth") == true)
    }

    @Test func appExecutableHonoursOverride() {
        let cli = URL(fileURLWithPath: "/x/Bismuth.app/Contents/Helpers/bismuth-cli")
        #expect(Launcher.appExecutable(cliPath: cli, environment: ["BISMUTH_APP": "/opt/Custom"])?.path == "/opt/Custom")
        #expect(Launcher.appExecutable(cliPath: cli, environment: ["BISMUTH_APP": ""])?.path.hasSuffix("/MacOS/Bismuth") == true)
    }

    @Test func bundleLaunchGoesThroughLaunchServicesWithOnlyTheBismuthVariables() {
        let app = URL(fileURLWithPath: "/Applications/Bismuth.app/Contents/MacOS/Bismuth")
        let environment = ["PATH": "/usr/bin", "HOME": "/Users/x", "BISMUTH_DATA_DIR": "/tmp/d e", "BISMUTH_APP": "/Applications/Bismuth.app/Contents/MacOS/Bismuth",
                           "SSH_AUTH_SOCK": "/tmp/agent"]
        let plan = Launcher.launchPlan(app: app, environment: environment, arguments: [])
        #expect(plan.viaLaunchServices)
        #expect(plan.executable == "/usr/bin/open")
        #expect(plan.arguments == ["open", "-g", "-a", "/Applications/Bismuth.app",
                                   "--env", "BISMUTH_APP=/Applications/Bismuth.app/Contents/MacOS/Bismuth",
                                   "--env", "BISMUTH_DATA_DIR=/tmp/d e"])
        #expect(!plan.arguments.joined().contains("SSH_AUTH_SOCK"))
    }

    @Test func bundleLaunchPassesAppArgumentsAfterArgs() {
        let app = URL(fileURLWithPath: "/Applications/Bismuth.app/Contents/MacOS/Bismuth")
        let plan = Launcher.launchPlan(app: app, environment: [:], arguments: ["--headless"])
        #expect(plan.arguments == ["open", "-g", "-a", "/Applications/Bismuth.app", "--args", "--headless"])
        let direct = Launcher.launchPlan(app: app.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent(),
                                         environment: [:], arguments: [])
        #expect(direct.viaLaunchServices && direct.arguments.contains("/Applications/Bismuth.app"))
        // The default arguments start the app headless.
        #expect(Launcher.appArguments == ["--headless"])
        let defaults = Launcher.launchPlan(app: app, environment: [:])
        #expect(Array(defaults.arguments.suffix(2)) == ["--args", "--headless"])
    }

    @Test func bareExecutableIsSpawnedDirectly() {
        let app = URL(fileURLWithPath: "/work/.build/debug/Bismuth")
        let plan = Launcher.launchPlan(app: app, environment: ["BISMUTH_DATA_DIR": "/d"], arguments: ["--headless"])
        #expect(!plan.viaLaunchServices)
        #expect(plan.executable == "/work/.build/debug/Bismuth")
        #expect(plan.arguments == ["/work/.build/debug/Bismuth", "--headless"])
        #expect(Launcher.bundle(containing: app) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func aPathThatGetsNoShorterEndsTheBundleSearch() throws {
        for text in ["bismuth:", "http://host"] {
            #expect(Launcher.bundle(containing: try #require(URL(string: text))) == nil, "\(text)")
        }
    }

    @Test func quitConnectWithNothingRunningReturnsAtOnce() async throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let started = ContinuousClock.now
        let client = await Launcher.connectToRunning(socket: directory.appendingPathComponent("s"))
        #expect(client == nil)
        #expect(ContinuousClock.now - started < .seconds(1))
    }

    @Test func quitConnectWaitsForAServerThatIsStillStarting() async throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("s")
        // Holds the liveness lock (the app is starting) but has no socket yet.
        let lock = open(socket.path + ".lock", O_CREAT | O_RDWR, 0o600)
        #expect(flock(lock, LOCK_EX | LOCK_NB) == 0)
        let server = SocketServer(path: socket)
        Task.detached {
            try? await Task.sleep(for: .milliseconds(400))
            flock(lock, LOCK_UN)
            Darwin.close(lock)
            try? server.start { _ in }
        }
        let client = await Launcher.connectToRunning(socket: socket, timeout: .seconds(10))
        #expect(client != nil)
        client?.close()
    }

    @Test func aFailingOpenEndsTheWaitWithWhatItSaid() async throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("s")
        let app = URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString.prefix(6))/Nope.app/Contents/MacOS/Bismuth")
        let started = ContinuousClock.now
        do {
            _ = try await Launcher.ensureRunning(socket: socket, app: app, timeout: .seconds(10)) { _ in }
            Issue.record("expected a failure")
        } catch Launcher.Failure.launchFailed(let said) {
            #expect(!said.isEmpty)
        }
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    @Test func launcherSpawnsAndWaits() async throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = try fakeApp(in: directory)
        var environment = ProcessInfo.processInfo.environment
        environment["BM_DIR"] = directory.path
        let socket = directory.appendingPathComponent("s")
        var said: [String] = []
        let client = try await Launcher.ensureRunning(socket: socket, app: app, timeout: .seconds(10), environment: environment) {
            said.append($0)
        }
        client.close()
        let pid = Int32(try String(contentsOf: directory.appendingPathComponent("pid"), encoding: .utf8)) ?? 0
        defer {
            if pid > 0 { kill(pid, SIGTERM) }
        }
        #expect(said == ["Starting Bismuth…"])
        #expect(try String(contentsOf: directory.appendingPathComponent("args"), encoding: .utf8) == Launcher.appArguments.joined(separator: " "))
        // Its own session: not in this process's session.
        #expect(pid > 0 && getsid(pid) == pid)
        // Reaped once it exits, so it does not linger as a zombie.
        kill(pid, SIGTERM)
        var gone = false
        for _ in 0..<100 where !gone {
            try await Task.sleep(for: .milliseconds(20))
            gone = kill(pid, 0) != 0 && errno == ESRCH
        }
        #expect(gone)
    }

    @Test func runningAppIsNotStartedAgain() async throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = try fakeApp(in: directory)
        var environment = ProcessInfo.processInfo.environment
        environment["BM_DIR"] = directory.path
        let socket = directory.appendingPathComponent("s")
        let first = try await Launcher.ensureRunning(socket: socket, app: app, timeout: .seconds(10), environment: environment) { _ in }
        first.close()
        let pid = Int32(try String(contentsOf: directory.appendingPathComponent("pid"), encoding: .utf8)) ?? 0
        defer { if pid > 0 { kill(pid, SIGTERM) } }
        var said: [String] = []
        let second = try await Launcher.ensureRunning(socket: socket, app: app, timeout: .seconds(2), environment: environment) {
            said.append($0)
        }
        second.close()
        #expect(said.isEmpty)
    }

    @Test func launcherTimesOut() async throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("s")
        var said: [String] = []
        await #expect(throws: Launcher.Failure.timedOut) {
            _ = try await Launcher.ensureRunning(socket: socket, app: URL(fileURLWithPath: "/usr/bin/true"), timeout: .seconds(1)) {
                said.append($0)
            }
        }
        #expect(said == ["Starting Bismuth…"])
    }

    @Test func aServedSocketIsRetriedNeverSpawned() async throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("s")
        let marker = directory.appendingPathComponent("spawned")
        let app = try script("touch '\(marker.path)'\n", in: directory)
        // The liveness lock a running server holds, with no listening socket (as when it is still starting).
        let lock = open(socket.path + ".lock", O_CREAT | O_RDWR, 0o600)
        #expect(lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) == 0)
        defer { close(lock) }
        var said: [String] = []
        await #expect(throws: Launcher.Failure.timedOut) {
            _ = try await Launcher.ensureRunning(socket: socket, app: app, timeout: .seconds(1)) { said.append($0) }
        }
        #expect(said.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    /// The app is quitting: it takes the connection and has closed it before the client has set its socket up.
    @Test func aServerThatHasAlreadyClosedStartsTheApp() async throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("s")
        let marker = directory.appendingPathComponent("spawned")
        let app = try script("touch '\(marker.path)'\n", in: directory)
        // A bare listener without the liveness lock, as when the app has let go of it.
        var address = try SocketAddress.make(socket.path)
        let listener = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(listener) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bound == 0 && listen(listener, 4) == 0)
        var tries = 0
        var said: [String] = []
        let client = try await Launcher.ensureRunning(socket: socket, app: app, timeout: .seconds(10), environment: [:], connect: {
            tries += 1
            let first = tries == 1
            return try SocketClient.connect(path: socket, timeout: .zero) { fd in
                guard first else { return }
                close(accept(listener, nil, nil))
                // The end of the stream is there to read: the close has arrived.
                var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                #expect(poll(&poller, 1, 60_000) == 1)
            }
        }) { said.append($0) }
        client.close()
        #expect(said == ["Starting Bismuth…"])
        #expect(tries == 2)
        let deadline = ContinuousClock.now + .seconds(60)
        while !FileManager.default.fileExists(atPath: marker.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: marker.path), "the app was not started")
    }
}
