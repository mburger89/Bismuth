import BismuthCore
import Darwin
import Foundation

/// Finds the Bismuth app and, when it is not running, starts it: through LaunchServices for a bundle (see `launchPlan`),
/// as a detached child for a bare executable.
public struct Launcher {
    public enum Failure: Error, Equatable {
        case timedOut
        case spawnFailed(Int32)
        /// `open` could not start the app; the text is what it said.
        case launchFailed(String)
    }

    /// Where the app executable is: `BISMUTH_APP`, else next to the CLI (`Contents/Helpers/bismuth-cli` in the bundle
    /// maps to `Contents/MacOS/Bismuth`; in a build folder the app is the sibling `Bismuth`).
    public static func appExecutable(cliPath: URL, environment: [String: String]) -> URL? {
        if let override = environment["BISMUTH_APP"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        let resolved = cliPath.resolvingSymlinksInPath()
        let folder = resolved.deletingLastPathComponent()
        if folder.lastPathComponent == "Helpers", folder.deletingLastPathComponent().lastPathComponent == "Contents" {
            return folder.deletingLastPathComponent().appendingPathComponent("MacOS/Bismuth")
        }
        return folder.appendingPathComponent("Bismuth")
    }

    /// Connects to the app's socket, starting the app first when it is not running.
    ///
    /// A failed connect while the app holds the socket's liveness lock means it is busy or still starting: keep
    /// trying and never start a second one. Only a socket nobody serves starts the app.
    public static func ensureRunning(socket: URL, app: URL, timeout: Duration = .seconds(15),
                                     environment: [String: String] = ProcessInfo.processInfo.environment,
                                     say: (String) -> Void) async throws -> SocketClient {
        try await ensureRunning(socket: socket, app: app, timeout: timeout, environment: environment,
                                connect: { try SocketClient.connect(path: socket, timeout: timeout) }, say: say)
    }

    /// `connect` is replaced by a test.
    static func ensureRunning(socket: URL, app: URL, timeout: Duration, environment: [String: String],
                              connect: () throws -> SocketClient,
                              say: (String) -> Void) async throws -> SocketClient {
        if let client = try? connect() { return client }
        if !SocketServer.isServed(path: socket) {
            say("Starting Bismuth…")
            let plan = launchPlan(app: app, environment: environment)
            if plan.viaLaunchServices {
                try await runOpen(plan, environment: environment)
            } else {
                try spawn(plan.executable, arguments: plan.arguments, environment: environment)
            }
        }
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
            if let client = try? connect() { return client }
        }
        throw Failure.timedOut
    }

    /// Connects for `quit`, which never starts the app. Nothing serving the socket returns nil at once. A server that holds
    /// the liveness lock but does not accept yet (still starting) is retried until `timeout`, since a connect never waits.
    public static func connectToRunning(socket: URL, timeout: Duration = .seconds(10)) async -> SocketClient? {
        let deadline = ContinuousClock.now + timeout
        while true {
            if let client = try? SocketClient.connect(path: socket, timeout: .zero) { return client }
            guard SocketServer.isServed(path: socket), ContinuousClock.now < deadline else { return nil }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// The arguments the app is started with: `--headless` opens no window and shows no Dock icon until the user opens
    /// Bismuth normally (`main.swift` parses it).
    static let appArguments: [String] = ["--headless"]

    /// How the app is started: what to run and with which arguments.
    struct LaunchPlan: Equatable {
        var executable: String
        var arguments: [String]
        var viaLaunchServices: Bool
    }

    /// The `.app` bundle `app` is in (or is), if any.
    static func bundle(containing app: URL) -> URL? {
        var url = app.standardizedFileURL
        var length = Int.max
        // An empty or relative path never reaches "/": it only grows.
        while url.path != "/", url.path.count < length {
            length = url.path.count
            if url.pathExtension == "app" { return url }
            url = url.deletingLastPathComponent()
        }
        return nil
    }

    /// A bundle goes through LaunchServices (`/usr/bin/open -g -a <bundle> --env NAME=VALUE ...`). Run straight from an
    /// ssh or mosh session, the app would live in sshd's session and could not reach the window server; `open` starts
    /// it in the console user's GUI session, and it carries the environment across with `--env` (only the `BISMUTH_*`
    /// variables: they say where the data and the app are). `open` returns at once and the caller waits for the socket.
    /// A bare executable (the swift build folder, a test's fake app) is spawned directly.
    static func launchPlan(app: URL, environment: [String: String], arguments: [String] = appArguments) -> LaunchPlan {
        guard let bundle = bundle(containing: app) else {
            return LaunchPlan(executable: app.path, arguments: [app.path] + arguments, viaLaunchServices: false)
        }
        var open = ["open", "-g", "-a", bundle.path]
        for name in environment.keys.sorted() where name.hasPrefix("BISMUTH_") {
            open += ["--env", "\(name)=\(environment[name] ?? "")"]
        }
        if !arguments.isEmpty { open += ["--args"] + arguments }
        return LaunchPlan(executable: "/usr/bin/open", arguments: open, viaLaunchServices: true)
    }

    /// Runs `open` and waits for it, which is at once: the app starts on its own, in the GUI session. A failure ends the
    /// wait here with what `open` said, instead of the 15 s timeout.
    static func runOpen(_ plan: LaunchPlan, environment: [String: String]) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: plan.executable)
        process.arguments = Array(plan.arguments.dropFirst())
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        do {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                process.terminationHandler = { _ in done.resume() }
                do { try process.run() } catch {
                    process.terminationHandler = nil
                    done.resume(throwing: error)
                }
            }
        } catch {
            throw Failure.launchFailed(error.localizedDescription)
        }
        guard process.terminationStatus != 0 else { return }
        let said = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        throw Failure.launchFailed(said.isEmpty ? "open exited with status \(process.terminationStatus)." : said)
    }

    /// Starts `executable` in its own session with no stdio, so the app outlives the terminal.
    private static func spawn(_ executable: String, arguments: [String], environment: [String: String]) throws {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // A clean signal state: this command ignores SIGINT (it handles it itself) and that must not reach the app.
        var everything = sigset_t()
        sigfillset(&everything)
        var nothing = sigset_t()
        sigemptyset(&nothing)
        posix_spawnattr_setsigdefault(&attributes, &everything)
        posix_spawnattr_setsigmask(&attributes, &nothing)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        // The app starts in `/` so it never pins the volume the terminal was in; only 0, 1 and 2 are open.
        posix_spawn_file_actions_addchdir_np(&actions, "/")
        for descriptor in 0...2 {
            posix_spawn_file_actions_addopen(&actions, Int32(descriptor), "/dev/null", descriptor == 0 ? O_RDONLY : O_WRONLY, 0)
        }
        let variables = environment.map { "\($0.key)=\($0.value)" }
        var pid: pid_t = 0
        let status = withCStrings(arguments) { argv in
            withCStrings(variables) { envp in
                posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
            }
        }
        guard status == 0 else { throw Failure.spawnFailed(status) }
        // Reap the child when it exits so it never lingers as a zombie while this command runs.
        let child = pid
        DispatchQueue.global(qos: .utility).async {
            var result: Int32 = 0
            while waitpid(child, &result, 0) < 0 && errno == EINTR {}
        }
    }

    private static func withCStrings<R>(_ strings: [String],
                                        _ body: ([UnsafeMutablePointer<CChar>?]) -> R) -> R {
        var pointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
        pointers.append(nil)
        defer { for pointer in pointers { free(pointer) } }
        return body(pointers)
    }
}
