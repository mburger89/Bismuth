@testable import BismuthCore
import Darwin
import Foundation
import Testing

/// The real app, started with `--headless`, on a fresh data folder (so no model is reloaded and no GPU is used).
/// Gated by `BISMUTH_LIVE=1` because it launches the built executables:
/// `swift build --product Bismuth --product bismuth-cli && BISMUTH_LIVE=1 swift test --filter HeadlessLaunchTests`.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1"))
struct HeadlessLaunchTests {
    private static let build = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(".build/debug")

    private static func run(_ executable: URL, _ arguments: [String], environment: [String: String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private static func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        guard bound == 0, named == 0 else { throw CocoaError(.fileReadUnknown) }
        return Int(UInt16(bigEndian: addr.sin_port))
    }

    private static func children(of pid: Int32) throws -> String {
        try run(URL(fileURLWithPath: "/usr/bin/pgrep"), ["-P", String(pid)], environment: [:]).output
    }

    private static func wait(until condition: () -> Bool, timeout: Duration = .seconds(15)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return condition()
    }

    @Test func headlessStartsListsAndQuits() async throws {
        let data = FileManager.default.temporaryDirectory.appendingPathComponent("bm-headless-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: data) }
        let app = Self.build.appendingPathComponent("Bismuth")
        let cli = Self.build.appendingPathComponent("bismuth-cli")
        var environment = ProcessInfo.processInfo.environment
        environment["BISMUTH_DATA_DIR"] = data.path
        environment["BISMUTH_APP"] = app.path
        environment["BISMUTH_DIAG"] = "1"
        for name in environment.keys where name.hasPrefix("BISMUTH_AUTOPILOT") { environment[name] = nil }

        // The app, started headless, with its stderr read for the window-count diagnostic.
        let process = Process()
        process.executableURL = app
        process.arguments = ["--headless"]
        process.environment = environment
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let pid = process.processIdentifier
        defer {
            if process.isRunning {
                // Its children first (a `bismuth-engine`), then the app.
                for child in ((try? Self.children(of: pid)) ?? "").split(separator: "\n").compactMap({ Int32($0) }) { kill(child, SIGTERM) }
                kill(pid, SIGTERM)
            }
        }

        let collected = LockedText()
        errors.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil; return }   // EOF
            collected.append(String(decoding: chunk, as: UTF8.self))
        }
        defer { errors.fileHandleForReading.readabilityHandler = nil }
        #expect(await Self.wait { collected.text.contains("bismuth: headless, windows=0") })

        // The diagnostic comes first; the socket is served a moment later. Wait for it, or `chats` would start a second app.
        #expect(await Self.wait { FileManager.default.fileExists(atPath: RemoteSocketPath.url(dataDirectory: data, temporaryDirectory: FileManager.default.temporaryDirectory).path) })

        // It serves the terminal client: `chats` connects to this app instead of starting another.
        let chats = try Self.run(cli, ["chats"], environment: environment)
        #expect(chats.status == 0, "\(chats.output)")

        // Quitting ends it, and no `bismuth-engine` is left of it.
        let quit = try Self.run(cli, ["quit"], environment: environment)
        #expect(quit.status == 0, "\(quit.output)")
        #expect(quit.output.contains("quitting"), "\(quit.output)")
        #expect(await Self.wait { !process.isRunning })
        #expect(try Self.children(of: pid).isEmpty)
        #expect(collected.text.contains("windows=0") && !collected.text.contains("windows=1"))
    }

    /// `--headless` with serving switched on in `serve.json`: the health route answers, and no window opens.
    @Test func headlessLaunchServesWhenEnabled() async throws {
        let data = FileManager.default.temporaryDirectory.appendingPathComponent("bm-headless-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: data) }
        let port = try Self.freePort()
        var environment = ProcessInfo.processInfo.environment
        environment["BISMUTH_DATA_DIR"] = data.path
        environment["BISMUTH_DIAG"] = "1"
        for name in environment.keys where name.hasPrefix("BISMUTH_AUTOPILOT") { environment[name] = nil }
        try Data(#"{"enabled":true,"port":\#(port)}"#.utf8).write(to: BismuthPaths.serveFile(environment: environment))

        let app = Self.build.appendingPathComponent("Bismuth")
        let process = Process()
        process.executableURL = app
        process.arguments = ["--headless"]
        process.environment = environment
        process.standardError = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let pid = process.processIdentifier
        defer {
            if process.isRunning {
                for child in ((try? Self.children(of: pid)) ?? "").split(separator: "\n").compactMap({ Int32($0) }) { kill(child, SIGTERM) }
                kill(pid, SIGTERM)
            }
        }
        var health = ""
        let url = try #require(URL(string: "http://127.0.0.1:\(port)/v1"))
        let answered = await Self.wait(until: {
            // A blocking read off the main actor is fine here: the app is another process.
            if let reply = try? String(contentsOf: url, encoding: .utf8) { health = reply; return true }
            return false
        })
        #expect(answered)
        #expect(health.contains(#""name":"Bismuth""#), "\(health)")
        #expect(process.isRunning)
    }

    /// The window count a launch reports on stderr (BISMUTH_DIAG), then the app is killed. Only the PID started here.
    private static func launchDiag(_ arguments: [String], expecting line: String) async throws -> Bool {
        let data = FileManager.default.temporaryDirectory.appendingPathComponent("bm-launch-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: data) }
        var environment = ProcessInfo.processInfo.environment
        environment["BISMUTH_DATA_DIR"] = data.path
        environment["BISMUTH_DIAG"] = "1"
        for name in environment.keys where name.hasPrefix("BISMUTH_AUTOPILOT") { environment[name] = nil }
        let process = Process()
        process.executableURL = Self.build.appendingPathComponent("Bismuth")
        process.arguments = arguments
        process.environment = environment
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let pid = process.processIdentifier
        defer {
            errors.fileHandleForReading.readabilityHandler = nil
            if process.isRunning {
                for child in ((try? Self.children(of: pid)) ?? "").split(separator: "\n").compactMap({ Int32($0) }) { kill(child, SIGTERM) }
                kill(pid, SIGTERM)
            }
        }
        let collected = LockedText()
        errors.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil; return }
            collected.append(String(decoding: chunk, as: UTF8.self))
        }
        return await Self.wait { collected.text.contains(line) }
    }

    /// A login launch (`--login`) opens no window.
    @Test func loginLaunchOpensNoWindow() async throws {
        #expect(try await Self.launchDiag(["--login"], expecting: "bismuth: login, windows=0"))
    }

    /// A normal launch opens the window, so this one shows it briefly: it runs only with BISMUTH_LIVE_WINDOWS=1.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE_WINDOWS"] == "1"))
    func normalLaunchOpensTheWindow() async throws {
        #expect(try await Self.launchDiag([], expecting: "bismuth: normal, windows=1"))
    }

    @Test func cliStartsTheAppHeadless() async throws {
        let data = FileManager.default.temporaryDirectory.appendingPathComponent("bm-headless-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: data) }
        var environment = ProcessInfo.processInfo.environment
        environment["BISMUTH_DATA_DIR"] = data.path
        environment["BISMUTH_APP"] = Self.build.appendingPathComponent("Bismuth").path
        for name in environment.keys where name.hasPrefix("BISMUTH_AUTOPILOT") { environment[name] = nil }
        let cli = Self.build.appendingPathComponent("bismuth-cli")
        defer { _ = try? Self.run(cli, ["quit"], environment: environment) }
        let chats = try Self.run(cli, ["chats"], environment: environment)
        #expect(chats.status == 0, "\(chats.output)")
        let quit = try Self.run(cli, ["quit"], environment: environment)
        #expect(quit.status == 0, "\(quit.output)")
        #expect(quit.output.contains("quitting"), "\(quit.output)")
    }
}

private final class LockedText: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ""
    var text: String { lock.withLock { value } }
    func append(_ more: String) { lock.withLock { value += more } }
}
