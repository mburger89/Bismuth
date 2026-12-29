@testable import BismuthCore
import Foundation
import Testing
@testable import BismuthKit

extension ProcessSuites {
    /// The server manager against real `BismuthFakeMCP` processes. Build the fake first:
    /// `swift build --product BismuthFakeMCP`. Serialized: each test counts the children of the test process.
    @Suite(.serialized) @MainActor struct MCPServerManagerTests {
        final class Env {
            let root: URL, home: URL, data: URL
            var cleanup: [@Sendable () -> Void] = []
            init() throws {
                var base = NSTemporaryDirectory()
                if let real = realpath(base, nil) { base = String(cString: real); free(real) }
                root = URL(fileURLWithPath: base).appendingPathComponent("mcp-manager-\(UUID().uuidString)")
                home = root.appendingPathComponent("home")
                data = root.appendingPathComponent("data")
                try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
            }
            func finish() {
                for action in cleanup { action() }
                try? FileManager.default.removeItem(at: root)
            }
        }

        static func fakePath() throws -> String {
            let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent()
            let url = root.appendingPathComponent(".build/debug/BismuthFakeMCP")
            guard FileManager.default.isExecutableFile(atPath: url.path) else {
                throw Missing(description: "BismuthFakeMCP not built: run `swift build --product BismuthFakeMCP`")
            }
            return url.path
        }

        struct Missing: Error, CustomStringConvertible { var description: String }

        static func stdio(_ name: String, _ flags: [String] = [], unsandboxed: Bool = true,
                          timeout: Int = 30) throws -> MCPServerConfig {
            MCPServerConfig(name: name, transport: .stdio(MCPStdio(command: try fakePath(), arguments: flags + ["--tag", Self.tag])),
                            sandbox: MCPSandbox(unsandboxed: unsandboxed), timeoutSeconds: timeout)
        }

        static func manager(_ env: Env, _ servers: [MCPServerConfig], idle: Duration = .seconds(600),
                            network: Bool = true, sandbox: Bool = true) -> MCPServerManager {
            MCPServerManager(settings: MCPSettings(servers: servers), secrets: MemorySecretStore(), dataDirectory: env.data,
                             home: env.home, idleTimeout: idle,
                             scopes: Scopes(readable: [], writable: [], network: network, shell: true, sandbox: sandbox),
                             loginPath: { LoginPath.fallback })
        }

        static func handle(_ config: MCPServerConfig, _ tool: String = "echo") -> MCPToolHandle {
            MCPToolHandle(serverID: config.id, server: config.name,
                          descriptor: MCPToolDescriptor(name: tool, description: "", inputSchema: .object([:])),
                          outsideContent: true, unsandboxed: config.sandbox.unsandboxed, safe: false)
        }

        static func writeCache(_ env: Env, _ config: MCPServerConfig, tools: [String]) throws {
            let dir = env.data.appendingPathComponent("MCP/\(config.name)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let cache = MCPToolCache(instructions: "use me", tools: tools.map {
                MCPToolDescriptor(name: $0, description: "d", inputSchema: .object(["type": .string("object")]))
            })
            try JSONEncoder().encode(cache).write(to: dir.appendingPathComponent("tools.json"))
        }

        /// Passed to every fake this suite starts (the fake ignores it): `fakeChildren` counts only processes that carry it, so
        /// the fakes other suites start in parallel never count here.
        static let tag = "manager-suite"

        /// Direct children of the test process that are fakes started by this suite. Asks the kernel directly (no `pgrep`
        /// process), so a check inside `wait` costs microseconds and never holds the main actor up.
        static func fakeChildren(except: Int32 = 0) -> [Int32] {
            let me = getpid()
            let estimate = proc_listchildpids(me, nil, 0)
            guard estimate > 0 else { return [] }
            var pids = [pid_t](repeating: 0, count: Int(estimate) + 32)
            let count = proc_listchildpids(me, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
            guard count > 0 else { return [] }
            return pids.prefix(Int(count)).filter { pid in
                guard pid > 0, pid != except, let args = arguments(of: pid) else { return false }
                return args.contains { $0.hasSuffix("BismuthFakeMCP") }
                    && zip(args, args.dropFirst()).contains { $0 == "--tag" && $1 == tag }
            }
        }

        /// A process's argv through `KERN_PROCARGS2`; nil once it has exited (a zombie has none).
        static func arguments(of pid: pid_t) -> [String]? {
            var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
            var size = 0
            guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
            var buffer = [UInt8](repeating: 0, count: size)
            guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
            let argc = buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
            // argc, the executable path, padding NULs, then argv as NUL-terminated strings.
            var index = MemoryLayout<Int32>.size
            while index < size, buffer[index] != 0 { index += 1 }
            while index < size, buffer[index] == 0 { index += 1 }
            var args: [String] = []
            while args.count < argc, index < size {
                let end = buffer[index..<size].firstIndex(of: 0) ?? size
                args.append(String(decoding: buffer[index..<end], as: UTF8.self))
                index = end + 1
            }
            return args
        }

        /// Waits until `condition` holds, up to `limit`.
        static func wait(_ limit: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: limit)
            while !condition(), clock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
            return condition()
        }

        /// Starts `BismuthFakeMCP --http 0` with `args`; returns its URL and pid. The env's cleanup ends it.
        static func startHTTPFake(_ env: Env, _ args: [String] = []) throws -> (url: String, pid: Int32) {
            let http = Process()
            http.executableURL = URL(fileURLWithPath: try fakePath())
            http.arguments = ["--http", "0"] + args
            let stdin = Pipe(), stdout = Pipe()
            http.standardInput = stdin
            http.standardOutput = stdout
            try http.run()
            let pid = http.processIdentifier
            env.cleanup.append { try? stdin.fileHandleForWriting.close(); kill(pid, SIGKILL); http.waitUntilExit() }
            var line = Data()
            while let byte = try stdout.fileHandleForReading.read(upToCount: 1), !byte.isEmpty, byte != Data("\n".utf8) {
                line.append(byte)
            }
            let port = String(decoding: line, as: UTF8.self).replacingOccurrences(of: "listening on ", with: "")
            return ("http://127.0.0.1:\(port)/mcp", pid)
        }

        /// The methods a `--record` file holds, in order.
        static func recorded(_ file: URL) -> [String] {
            let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            return text.split(separator: "\n").compactMap { JSONValue.parse(Data($0.utf8))?["method"]?.stringValue }
        }

        /// Stops a manager and removes the temp folders, so no test leaks a child.
        static func tearDown(_ manager: MCPServerManager, _ env: Env) async {
            await manager.stopAll()
            env.finish()
        }

        // MARK: - Tests

        @Test func launchStartsNothing() async throws {
            let env = try Env()
            let servers = try ["a", "b", "c"].map { try Self.stdio($0) }
            let manager = Self.manager(env, servers)
            for server in servers { #expect(manager.status[server.id] == .notStarted) }
            try await Task.sleep(for: .milliseconds(200))
            #expect(Self.fakeChildren().isEmpty)
            await Self.tearDown(manager, env)
        }

        @Test func toolsFromCacheWithoutStarting() async throws {
            let env = try Env()
            var server = try Self.stdio("files")
            server.disabledTools = ["add"]
            server.safeTools = ["echo"]
            try Self.writeCache(env, server, tools: ["echo", "add", "picture"])
            let off = try Self.stdio("off")
            var disabled = off
            disabled.enabled = false
            try Self.writeCache(env, disabled, tools: ["x"])
            let manager = Self.manager(env, [server, disabled])
            #expect(manager.tools().isEmpty) // nothing is read from disk until the preload lands
            await manager.preloadCaches()
            let tools = manager.tools()
            #expect(tools.map(\.descriptor.name) == ["echo", "picture"])
            #expect(tools.first?.server == "files")
            #expect(tools.first?.safe == true)
            #expect(tools.last?.safe == false)
            #expect(tools.first?.unsandboxed == true)
            #expect(manager.instructions(server.id) == "use me")
            #expect(Self.fakeChildren().isEmpty)
            await Self.tearDown(manager, env)
        }

        @Test func callStartsLazilyAndIdleStops() async throws {
            let env = try Env()
            let server = try Self.stdio("lazy")
            let manager = Self.manager(env, [server], idle: .seconds(1))
            let handle = Self.handle(server)
            // Two calls at once share one start.
            async let first = manager.call(handle, arguments: ["text": .string("one")])
            async let second = manager.call(handle, arguments: ["text": .string("two")])
            let results = try await [first, second]
            #expect(results.contains { $0.content == [.text("one")] } && results.contains { $0.content == [.text("two")] })
            #expect(manager.status[server.id] == .connected(tools: 0))
            #expect(Self.fakeChildren().count == 1)
            #expect(await Self.wait(.seconds(2)) { manager.status[server.id] == .notStarted })
            #expect(await Self.wait { Self.fakeChildren().isEmpty })
            // The next call starts it again.
            let again = try await manager.call(handle, arguments: ["text": .string("three")])
            #expect(again.content == [.text("three")])
            await Self.tearDown(manager, env)
            #expect(Self.fakeChildren().isEmpty)
        }

        @Test func crashRestartsThenGivesUp() async throws {
            let env = try Env()
            let server = try Self.stdio("crashy", ["--crash", "echo"])
            let manager = Self.manager(env, [server])
            let handle = Self.handle(server)
            for _ in 0..<3 {
                do {
                    _ = try await manager.call(handle, arguments: ["text": .string("x")])
                    Issue.record("the call should have failed")
                } catch let error as MCPError {
                    guard case .serverExited(let code, _) = error else { Issue.record("wrong error \(error)"); continue }
                    #expect(code == 3)
                }
            }
            #expect(manager.status[server.id] == .failed("Stopped after crashing 3 times in a minute."))
            await #expect(throws: MCPError.protocolError("Stopped after crashing 3 times in a minute.")) {
                _ = try await manager.call(handle, arguments: [:])
            }
            #expect(await Self.wait { Self.fakeChildren().isEmpty })
            // The user restarts it: the block is lifted.
            await manager.restart(server.id)
            #expect(manager.status[server.id] == .connected(tools: 3))
            await Self.tearDown(manager, env)
            #expect(Self.fakeChildren().isEmpty)
        }

        @Test func disableDuringCallFails() async throws {
            let env = try Env()
            var server = try Self.stdio("hangs", ["--hang", "echo"])
            try Self.writeCache(env, server, tools: ["echo"])
            let manager = Self.manager(env, [server])
            await manager.preloadCaches()
            #expect(manager.tools().count == 1)
            let handle = Self.handle(server)
            let call = Task { @MainActor in
                do { _ = try await manager.call(handle, arguments: ["text": .string("x")]); return "returned" }
                catch { return error.localizedDescription }
            }
            #expect(await Self.wait { manager.status[server.id] == .connected(tools: 1) })
            try await Task.sleep(for: .milliseconds(200))
            let started = ContinuousClock.now
            server.enabled = false
            manager.apply(MCPSettings(servers: [server]), scopes: Scopes(readable: [], writable: [], network: true, shell: true))
            let message = await call.value
            #expect(message == "The hangs server was turned off.")
            #expect(ContinuousClock.now - started < .seconds(1))
            #expect(manager.tools().isEmpty)
            #expect(manager.status[server.id] == .notStarted)
            #expect(await Self.wait(.seconds(8)) { Self.fakeChildren().isEmpty })
            await Self.tearDown(manager, env)
        }

        @Test func removeDuringCallFails() async throws {
            let env = try Env()
            let server = try Self.stdio("gone", ["--hang", "echo"])
            let manager = Self.manager(env, [server])
            let handle = Self.handle(server)
            let call = Task { @MainActor in
                do { _ = try await manager.call(handle, arguments: [:]); return "returned" }
                catch { return error.localizedDescription }
            }
            #expect(await Self.wait { manager.status[server.id] == .connected(tools: 0) })
            try await Task.sleep(for: .milliseconds(200))
            manager.apply(MCPSettings(), scopes: Scopes(readable: [], writable: [], network: true, shell: true))
            #expect(await call.value == "The gone server was turned off.")
            #expect(manager.status[server.id] == nil)
            await Self.tearDown(manager, env)
            #expect(Self.fakeChildren().isEmpty)
        }

        @Test func networkOffRules() async throws {
            let env = try Env()
            // An HTTP fake on a free port; it exits when its stdin closes.
            let (url, httpPID) = try Self.startHTTPFake(env)
            let remote = MCPServerConfig(name: "remote", transport: .http(MCPHTTP(url: url)))
            let loose = try Self.stdio("loose")
            let boxed = try Self.stdio("boxed", unsandboxed: false)
            let manager = Self.manager(env, [remote, loose, boxed])
            for config in [remote, loose, boxed] {
                let result = try await manager.call(Self.handle(config), arguments: ["text": .string("hi")])
                #expect(result.content == [.text("hi")])
            }
            let plain = try #require(manager.lastLaunchPlan(boxed.id))
            #expect(plain.sandboxed)
            #expect(plain.arguments[1].contains("network-outbound"))
            #expect(Self.fakeChildren(except: httpPID).count == 2)

            manager.apply(MCPSettings(servers: [remote, loose, boxed]),
                          scopes: Scopes(readable: [], writable: [], network: false, shell: true))
            #expect(manager.status[remote.id] == .disconnected("Network is off."))
            #expect(manager.status[loose.id] == .disconnected("Network is off."))
            #expect(manager.status[boxed.id] == .notStarted)
            #expect(await Self.wait { Self.fakeChildren(except: httpPID).isEmpty })
            await #expect(throws: MCPError.protocolError("Network is off.")) {
                _ = try await manager.call(Self.handle(loose), arguments: [:])
            }
            // The sandboxed one starts again on its next use, without network.
            let result = try await manager.call(Self.handle(boxed), arguments: ["text": .string("again")])
            #expect(result.content == [.text("again")])
            let offline = try #require(manager.lastLaunchPlan(boxed.id))
            #expect(!offline.arguments[1].contains("network-outbound"))

            manager.apply(MCPSettings(servers: [remote, loose, boxed]),
                          scopes: Scopes(readable: [], writable: [], network: true, shell: true))
            #expect(manager.status[remote.id] == .notStarted)
            #expect(manager.status[loose.id] == .notStarted)
            await Self.tearDown(manager, env)
            #expect(Self.fakeChildren().isEmpty)
        }

        @Test func managerMarksToolsUnsandboxedWhenOff() async throws {
            let env = try Env()
            let boxed = try Self.stdio("boxed", unsandboxed: false)
            try Self.writeCache(env, boxed, tools: ["echo"])
            let manager = Self.manager(env, [boxed])
            await manager.preloadCaches()
            #expect(manager.tools().first?.unsandboxed == false)
            let before = manager.revision
            manager.apply(MCPSettings(servers: [boxed]),
                          scopes: Scopes(readable: [], writable: [], network: true, shell: true, sandbox: false))
            #expect(manager.tools().first?.unsandboxed == true)
            #expect(manager.revision > before, "the chip must redraw")
            manager.apply(MCPSettings(servers: [boxed]),
                          scopes: Scopes(readable: [], writable: [], network: true, shell: true))
            #expect(manager.tools().first?.unsandboxed == false)
            await Self.tearDown(manager, env)
        }

        @Test func networkOffDoesNotStopServersWhenSandboxOff() async throws {
            let env = try Env()
            let loose = try Self.stdio("loose")
            let boxed = try Self.stdio("boxed", unsandboxed: false)
            let manager = Self.manager(env, [loose, boxed], network: true, sandbox: false)
            for config in [loose, boxed] {
                let result = try await manager.call(Self.handle(config), arguments: ["text": .string("hi")])
                #expect(result.content == [.text("hi")])
                #expect(try #require(manager.lastLaunchPlan(config.id)).sandboxed == false)
            }
            manager.apply(MCPSettings(servers: [loose, boxed]),
                          scopes: Scopes(readable: [], writable: [], network: false, shell: true, sandbox: false))
            #expect(manager.status[loose.id] != .disconnected("Network is off."))
            #expect(manager.status[boxed.id] != .disconnected("Network is off."))
            #expect(Self.fakeChildren().count == 2, "both keep running")
            for config in [loose, boxed] {
                let result = try await manager.call(Self.handle(config), arguments: ["text": .string("again")])
                #expect(result.content == [.text("again")])
            }
            // Back on, the unsandboxed server stops again and the sandboxed one runs in its sandbox.
            manager.apply(MCPSettings(servers: [loose, boxed]),
                          scopes: Scopes(readable: [], writable: [], network: false, shell: true))
            #expect(manager.status[loose.id] == .disconnected("Network is off."))
            await Self.tearDown(manager, env)
            #expect(Self.fakeChildren().isEmpty)
        }

        @Test func masterSwitchOff() async throws {
            let env = try Env()
            let a = try Self.stdio("a"), b = try Self.stdio("b")
            try Self.writeCache(env, a, tools: ["echo"])
            try Self.writeCache(env, b, tools: ["echo"])
            let manager = Self.manager(env, [a, b])
            await manager.preloadCaches()
            #expect(manager.tools().count == 2)
            for config in [a, b] { _ = try await manager.call(Self.handle(config), arguments: ["text": .string("x")]) }
            #expect(Self.fakeChildren().count == 2)
            let before = manager.revision
            manager.apply(MCPSettings(enabled: false, servers: [a, b]),
                          scopes: Scopes(readable: [], writable: [], network: true, shell: true))
            #expect(manager.tools().isEmpty)
            #expect(manager.revision > before)
            #expect(await Self.wait { Self.fakeChildren().isEmpty })
            await #expect(throws: MCPServerStopped(server: "a")) { _ = try await manager.call(Self.handle(a), arguments: [:]) }
            await Self.tearDown(manager, env)
        }

        @Test func listChangedBumpsRevision() async throws {
            let env = try Env()
            let server = try Self.stdio("changing", ["--list-changed-after", "echo"])
            let manager = Self.manager(env, [server])
            await manager.refresh(server.id)
            #expect(manager.revision == 1)
            #expect(manager.tools().map(\.descriptor.name) == ["echo", "add", "picture"])
            let file = env.data.appendingPathComponent("MCP/changing/tools.json")
            #expect(FileManager.default.fileExists(atPath: file.path))
            _ = try await manager.call(Self.handle(server), arguments: ["text": .string("x")])
            #expect(await Self.wait { manager.revision == 2 })
            #expect(manager.tools().count == 4)
            await Self.tearDown(manager, env)
        }

        /// The largest gap the main actor shows while `work` runs: a ticker sleeps 5 ms at a time and records how much
        /// later than that it comes back.
        static func worstGap(_ work: () async -> Void) async -> Duration {
            var worst = Duration.zero
            let ticker = Task { @MainActor in
                var last = ContinuousClock.now
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(5))
                    let now = ContinuousClock.now
                    worst = max(worst, now - last - .milliseconds(5))
                    last = now
                }
            }
            await work()
            ticker.cancel()
            _ = await ticker.value
            return worst
        }

        /// 500 tools with about 2 MB of schemas, listed live and then read back cold from the cache. One attempt each.
        /// Gated on BISMUTH_PERF=1 like the other timing tests: in a full-target run other suites hold the main actor and
        /// the gap is theirs. Run `BISMUTH_PERF=1 swift test --filter MCPServerManagerTests` to judge it.
        @Test(.enabled(if: ProcessInfo.processInfo.environment["BISMUTH_PERF"] == "1")) func bigListStaysResponsive() async throws {
            let env = try Env()
            let server = try Self.stdio("big", ["--tools", "500", "--schema-bytes", "4000"])
            let manager = Self.manager(env, [server])
            let listGap = await Self.worstGap { await manager.refresh(server.id) }
            #expect(manager.tools().count == 500)
            let file = env.data.appendingPathComponent("MCP/big/tools.json")
            #expect(((try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0) > 1_800_000)
            await manager.stopAll()

            let cold = Self.manager(env, [server])
            let coldGap = await Self.worstGap {
                await cold.preloadCaches()
                _ = cold.tools()
            }
            #expect(cold.tools().count == 500)
            env.finish()
            #expect(listGap < .milliseconds(16), "refresh stalled the main actor for \(listGap)")
            #expect(coldGap < .milliseconds(16), "the cold cache load stalled the main actor for \(coldGap)")
        }

        @Test func stopDuringStartFailsTheWaitingCall() async throws {
            let env = try Env()
            var server = try Self.stdio("slow", ["--hang", "initialize"])
            let manager = Self.manager(env, [server])
            let handle = Self.handle(server)
            let call = Task { @MainActor in
                do { _ = try await manager.call(handle, arguments: [:]); return "returned" }
                catch { return error.localizedDescription }
            }
            #expect(await Self.wait { manager.status[server.id] == .starting })
            try await Task.sleep(for: .milliseconds(300))
            let started = ContinuousClock.now
            server.enabled = false
            manager.apply(MCPSettings(servers: [server]), scopes: Scopes(readable: [], writable: [], network: true, shell: true))
            #expect(await call.value == "The slow server was turned off.")
            #expect(ContinuousClock.now - started < .seconds(1))
            #expect(await Self.wait(.seconds(8)) { Self.fakeChildren().isEmpty })
            await Self.tearDown(manager, env)
        }

        @Test func staleRefreshLeavesTheNewRunAlone() async throws {
            let env = try Env()
            var server = try Self.stdio("stale", ["--hang", "list"])
            let scopes = Scopes(readable: [], writable: [], network: true, shell: true)
            let manager = Self.manager(env, [server])
            let first = Task { @MainActor in await manager.refresh(server.id) }
            #expect(await Self.wait { manager.status[server.id] == .connected(tools: 0) })
            try await Task.sleep(for: .milliseconds(200))
            // Run A is stopped; run B starts (its own refresh hangs on the list, which is fine).
            server.enabled = false
            manager.apply(MCPSettings(servers: [server]), scopes: scopes)
            server.enabled = true
            manager.apply(MCPSettings(servers: [server]), scopes: scopes)
            #expect(await Self.wait { manager.status[server.id] == .connected(tools: 0) })
            await first.value
            #expect(manager.crashCount(server.id) == 0)
            #expect(manager.status[server.id] == .connected(tools: 0))
            #expect(Self.fakeChildren().count == 1)
            #expect(!FileManager.default.fileExists(atPath: env.data.appendingPathComponent("MCP/stale/tools.json").path))
            await Self.tearDown(manager, env)
            #expect(Self.fakeChildren().isEmpty)
        }

        @Test func switchedOffToolNeverRuns() async throws {
            let env = try Env()
            var server = try Self.stdio("picky")
            let handle = Self.handle(server)
            server.disabledTools = ["echo"]
            let manager = Self.manager(env, [server])
            await #expect(throws: MCPServerStopped(server: "picky")) {
                _ = try await manager.call(handle, arguments: ["text": .string("x")])
            }
            #expect(Self.fakeChildren().isEmpty)
            await Self.tearDown(manager, env)
        }

        @Test func removedServerLeavesNoCacheFolder() async throws {
            let env = try Env()
            let server = try Self.stdio("vanish", ["--hang", "list"])
            let manager = Self.manager(env, [server])
            let refresh = Task { @MainActor in await manager.refresh(server.id) }
            #expect(await Self.wait { manager.status[server.id] == .connected(tools: 0) })
            try await Task.sleep(for: .milliseconds(200))
            manager.apply(MCPSettings(), scopes: Scopes(readable: [], writable: [], network: true, shell: true))
            try? FileManager.default.removeItem(at: env.data.appendingPathComponent("MCP/vanish"))
            await refresh.value
            #expect(!FileManager.default.fileExists(atPath: env.data.appendingPathComponent("MCP/vanish").path))
            await Self.tearDown(manager, env)
        }

        @Test func quitLeavesNoProcess() async throws {
            let env = try Env()
            let servers = try ["a", "b"].map { try Self.stdio($0) }
            let manager = Self.manager(env, servers)
            for server in servers { _ = try await manager.call(Self.handle(server), arguments: ["text": .string("x")]) }
            #expect(Self.fakeChildren().count == 2)
            await manager.stopAll()
            #expect(Self.fakeChildren().isEmpty)
            env.finish()
        }

        // MARK: - Final review fixes

        /// An HTTP server forgets the session: that call fails (no automatic retry, which could run a tool twice), the run
        /// is dropped without counting a crash, and the next call starts a fresh session.
        @Test func expiredHTTPSessionFailsOnceThenReconnects() async throws {
            let env = try Env()
            let (url, _) = try Self.startHTTPFake(env, ["--expire-after", "2"])
            let remote = MCPServerConfig(name: "remote", transport: .http(MCPHTTP(url: url)))
            let manager = Self.manager(env, [remote])
            let first = try await manager.call(Self.handle(remote), arguments: ["text": .string("one")])
            #expect(first.content == [.text("one")])
            await #expect(throws: MCPError.http(status: 404, body: "session expired")) {
                _ = try await manager.call(Self.handle(remote), arguments: ["text": .string("two")])
            }
            #expect(!manager.isRunning(remote.id))
            #expect(manager.status[remote.id] == .disconnected("The connection closed."))
            #expect(manager.crashCount(remote.id) == 0)
            let third = try await manager.call(Self.handle(remote), arguments: ["text": .string("three")])
            #expect(third.content == [.text("three")])
            #expect(manager.status[remote.id] == .connected(tools: 0))
            await Self.tearDown(manager, env)
        }

        /// Two calls in flight when the session expires: one POST gets the 404 and the channel ends, so both calls fail,
        /// but neither is sent again. Each runs on the server at most once.
        @Test func expiredSessionRunsNoCallTwice() async throws {
            let env = try Env()
            let record = env.root.appendingPathComponent("record.jsonl")
            let (url, _) = try Self.startHTTPFake(env, ["--expire-after", "2", "--hang", "echo", "--record", record.path])
            let remote = MCPServerConfig(name: "remote", transport: .http(MCPHTTP(url: url)), timeoutSeconds: 5)
            let manager = Self.manager(env, [remote])
            let started = ContinuousClock.now
            let slow = Task { @MainActor in
                do { _ = try await manager.call(Self.handle(remote), arguments: ["text": .string("slow")]); return "returned" }
                catch { return error.localizedDescription }
            }
            // The first call is with the server (it never answers echo) before the second one's POST meets the 404.
            #expect(await Self.wait { Self.recorded(record).contains("tools/call") })
            await #expect(throws: MCPError.http(status: 404, body: "session expired")) {
                _ = try await manager.call(Self.handle(remote, "add"), arguments: ["a": .number(1), "b": .number(2)])
            }
            #expect(await slow.value == "The server answered with HTTP 404.")
            #expect(ContinuousClock.now - started < .seconds(4), "the slow call failed with the session, not by timing out")
            try await Task.sleep(for: .milliseconds(300))
            #expect(Self.recorded(record).filter { $0 == "tools/call" }.count == 1, "the server ran one call, once")
            #expect(manager.status[remote.id] == .disconnected("The connection closed."))
            let sum = try await manager.call(Self.handle(remote, "add"), arguments: ["a": .number(1), "b": .number(2)])
            #expect(sum.content == [.text("3")])
            await Self.tearDown(manager, env)
        }

        /// The stdout stream breaks (a line past the limit) while the process lives: the run is dropped at once, not kept as
        /// connected, and no crash is counted.
        @Test func framingCloseLeavesNoStaleRun() async throws {
            let env = try Env()
            let server = try Self.stdio("broken", ["--oversized-line", "echo"])
            let manager = Self.manager(env, [server])
            await #expect(throws: MCPError.connectionLost) {
                _ = try await manager.call(Self.handle(server), arguments: [:])
            }
            #expect(!manager.isRunning(server.id))
            #expect(manager.status[server.id] == .disconnected("The connection closed."))
            #expect(manager.crashCount(server.id) == 0)
            #expect(await Self.wait { Self.fakeChildren().isEmpty })
            let sum = try await manager.call(Self.handle(server, "add"), arguments: ["a": .number(1), "b": .number(2)])
            #expect(sum.content == [.text("3")])
            #expect(manager.status[server.id] == .connected(tools: 0))
            await Self.tearDown(manager, env)
            #expect(Self.fakeChildren().isEmpty)
        }

        /// Quit with a server that ignores SIGTERM and stdin closing: the stop is bounded and leaves nothing behind.
        @Test func quitIsBoundedForAHangingServer() async throws {
            #expect(MCPClient.stopGrace <= .milliseconds(1200))
            let env = try Env()
            let servers = try ["stuck-a", "stuck-b"].map { try Self.stdio($0, ["--ignore-term"]) }
            let manager = Self.manager(env, servers)
            for server in servers { _ = try await manager.call(Self.handle(server), arguments: ["text": .string("x")]) }
            let children = Self.fakeChildren()
            #expect(children.count == 2)
            let exits = ExitTimes(children)
            let started = ContinuousClock.now
            await manager.stopAll()
            // Judged by when the servers die, not by when a busy main actor hears of it. SIGKILL comes about a second
            // after the SIGTERM these ignore. It can still be late when the main actor is held for over about 1.2 s right
            // after `stopAll`.
            let died = exits.wait()
            #expect(died.count == 2)
            if let last = died.last {
                print("quitIsBoundedForAHangingServer last exit after \(last - started)")
                #expect(last - started < .milliseconds(2200), "the last server died after \(last - started)")
            }
            // Stopped one after the other, the second would die a whole second after the first.
            if died.count == 2 { #expect(died[1] - died[0] < .milliseconds(700), "one by one: \(died[1] - died[0])") }
            #expect(Self.fakeChildren().isEmpty)
            env.finish()
        }

        /// A burst of 20 `list_changed` notifications lists the tools at most twice more.
        @Test func listChangedBurstIsCoalesced() async throws {
            let env = try Env()
            let record = env.root.appendingPathComponent("record.jsonl")
            let server = try Self.stdio("bursty", ["--list-changed-after", "echo", "--list-changed-burst", "20",
                                                   "--record", record.path])
            let manager = Self.manager(env, [server])
            await manager.refresh(server.id)
            #expect(Self.recorded(record).filter { $0 == "tools/list" }.count == 1)
            _ = try await manager.call(Self.handle(server), arguments: ["text": .string("x")])
            #expect(await Self.wait { manager.tools().count == 4 })
            try await Task.sleep(for: .milliseconds(500))
            let listings = Self.recorded(record).filter { $0 == "tools/list" }.count - 1
            #expect(listings >= 1 && listings <= 2, "\(listings) listings after 20 notifications")
            await Self.tearDown(manager, env)
        }

        /// While the network is off, servers that need it list no tools and no catalogue line; the sandboxed local one does.
        @Test func networkOffHidesServersThatNeedIt() async throws {
            let env = try Env()
            let remote = MCPServerConfig(name: "remote", transport: .http(MCPHTTP(url: "http://127.0.0.1:9/mcp")))
            let loose = try Self.stdio("loose")
            let boxed = try Self.stdio("boxed", unsandboxed: false)
            for config in [remote, loose, boxed] { try Self.writeCache(env, config, tools: ["\(config.name)_tool"]) }
            let manager = Self.manager(env, [remote, loose, boxed])
            await manager.preloadCaches()
            #expect(manager.tools().map(\.server) == ["remote", "loose", "boxed"])
            let before = manager.revision
            let servers = MCPSettings(servers: [remote, loose, boxed])
            manager.apply(servers, scopes: Scopes(readable: [], writable: [], network: false, shell: true))
            #expect(manager.tools().map(\.server) == ["boxed"])
            #expect(manager.listings().map(\.name) == ["boxed"])
            #expect(manager.revision > before)
            // With the sandbox off the switch governs HTTP servers only.
            manager.apply(servers, scopes: Scopes(readable: [], writable: [], network: false, shell: true, sandbox: false))
            #expect(manager.tools().map(\.server) == ["loose", "boxed"])
            #expect(manager.listings().map(\.name) == ["loose", "boxed"])
            manager.apply(servers, scopes: Scopes(readable: [], writable: [], network: true, shell: true))
            #expect(manager.tools().map(\.server) == ["remote", "loose", "boxed"])
            #expect(Self.fakeChildren().isEmpty)
            await Self.tearDown(manager, env)
        }
    }
}

/// When processes exit, seen from a thread of its own, so a busy main actor does not blur the times.
private final class ExitTimes: @unchecked Sendable {
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    private var times: [ContinuousClock.Instant] = []

    init(_ pids: [pid_t]) {
        let queue = kqueue()
        var changes = pids.map {
            kevent(ident: UInt($0), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT), fflags: NOTE_EXIT,
                   data: 0, udata: nil)
        }
        _ = kevent(queue, &changes, Int32(changes.count), nil, 0, nil)
        let thread = Thread { [self] in
            var left = pids.count
            var limit = timespec(tv_sec: 30, tv_nsec: 0)
            var event = Darwin.kevent()
            while left > 0, kevent(queue, nil, 0, &event, 1, &limit) == 1 {
                lock.withLock { times.append(.now) }
                left -= 1
            }
            close(queue)
            done.signal()
        }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// The exit times, oldest first.
    func wait() -> [ContinuousClock.Instant] {
        done.wait()
        return lock.withLock { times }
    }
}
