@testable import BismuthCore
import Foundation
import Testing

extension ProcessSuites {
    /// The launch plan for local MCP servers, run for real through `sandbox-exec` against `BismuthFakeMCP`.
    /// Build the fake first: `swift build --product BismuthFakeMCP`.
    @Suite struct MCPLaunchTests {
        /// A temp home and data folder, deleted by `cleanup()`. Paths are real (`/private/var/...`).
        struct Env {
            let root: URL, home: URL, data: URL
            init() throws {
                var base = NSTemporaryDirectory()
                if let r = realpath(base, nil) { base = String(cString: r); free(r) }
                root = URL(fileURLWithPath: base).appendingPathComponent("mcp-launch-\(UUID().uuidString)")
                home = root.appendingPathComponent("home")
                data = root.appendingPathComponent("data")
                try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
            }
            func cleanup() { try? FileManager.default.removeItem(at: root) }
            func scopes(network: Bool = true) -> Scopes { Scopes(readable: [], writable: [], network: network, shell: true) }
        }

        static func server(_ flags: [String], sandbox: MCPSandbox = MCPSandbox(),
                           environment: [String: MCPValue] = [:], workingDirectory: String? = nil)
            throws -> (MCPServerConfig, MCPStdio) {
            let stdio = MCPStdio(command: try FakeMCPSmokeTests.fakeMCPURL().path, arguments: flags,
                                 environment: environment, workingDirectory: workingDirectory)
            return (MCPServerConfig(name: "fake", transport: .stdio(stdio), sandbox: sandbox), stdio)
        }

        /// Plans, launches the fake through `ServerProcess`, calls `echo` and returns its text blocks.
        static func runEcho(_ env: Env, flags: [String], sandbox: MCPSandbox = MCPSandbox(), network: Bool = true,
                            environment: [String: String] = [:], scopes: Scopes? = nil,
                            workingDirectory: String? = nil) async throws -> [String] {
            let (config, stdio) = try server(flags, sandbox: sandbox, workingDirectory: workingDirectory)
            let plan = try MCPLaunch.plan(config, stdio: stdio, environment: environment,
                                          scopes: scopes ?? env.scopes(network: network),
                                          home: env.home, dataDirectory: env.data, loginPath: LoginPath.fallback)
            let process = try ServerProcess(executable: plan.executable, arguments: plan.arguments,
                                            environment: plan.environment, currentDirectory: plan.workingDirectory)
            let client = MCPClient(channel: process, framing: .newlineDelimited)
            do {
                _ = try await client.connect()
                let result = try await client.callTool("echo", arguments: ["text": .string("hi")], timeout: .seconds(20))
                await client.close()
                await process.stop(grace: .seconds(1))
                return result.content.compactMap { if case .text(let s) = $0 { s } else { nil } }
            } catch {
                await client.close()
                await process.stop(grace: .seconds(1))
                throw error
            }
        }

        @Test func sandboxedCannotWriteOutsideFolders() async throws {
            let env = try Env(); defer { env.cleanup() }
            let probe = env.home.appendingPathComponent("bismuth-mcp-probe-\(UUID().uuidString)")
            let denied = try await Self.runEcho(env, flags: ["--write-test", probe.path])
            #expect(denied.first == "hi")
            #expect(denied.dropFirst().first?.hasPrefix("denied") == true)
            #expect(!FileManager.default.fileExists(atPath: probe.path))

            let state = env.data.appendingPathComponent("MCP/fake")
            let allowed = try await Self.runEcho(env, flags: ["--write-test", state.appendingPathComponent("probe").path])
            #expect(allowed.dropFirst().first == "wrote")
            #expect(FileManager.default.fileExists(atPath: state.appendingPathComponent("probe").path))
        }

        @Test func mcpPlanUnsandboxedWhenOff() throws {
            let env = try Env(); defer { env.cleanup() }
            let (config, stdio) = try Self.server([], sandbox: MCPSandbox())
            var scopes = env.scopes()
            let on = try MCPLaunch.plan(config, stdio: stdio, environment: [:], scopes: scopes, home: env.home,
                                        dataDirectory: env.data, loginPath: LoginPath.fallback)
            #expect(on.sandboxed)
            #expect(on.executable == "/usr/bin/sandbox-exec")
            scopes.sandbox = false
            let off = try MCPLaunch.plan(config, stdio: stdio, environment: [:], scopes: scopes, home: env.home,
                                         dataDirectory: env.data, loginPath: LoginPath.fallback)
            #expect(!off.sandboxed)
            #expect(off.executable != "/usr/bin/sandbox-exec")
            #expect(!off.arguments.contains("-p"))
        }

        @Test func globalScopesApply() async throws {
            let env = try Env(); defer { env.cleanup() }
            let readDir = env.root.appendingPathComponent("globalRead"), writeDir = env.root.appendingPathComponent("globalWrite")
            for d in [readDir, writeDir] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
            let file = readDir.appendingPathComponent("f")
            try Data("x".utf8).write(to: file)
            // Not in the scopes: denied.
            let without = try await Self.runEcho(env, flags: ["--read-test", file.path])
            #expect(without.dropFirst().first?.hasPrefix("denied") == true)
            let scopes = Scopes(readable: [readDir.path], writable: [writeDir.path], network: true, shell: true)
            let read = try await Self.runEcho(env, flags: ["--read-test", file.path], scopes: scopes)
            #expect(read.dropFirst().first == "read")
            let wrote = try await Self.runEcho(env, flags: ["--write-test", writeDir.appendingPathComponent("p").path], scopes: scopes)
            #expect(wrote.dropFirst().first == "wrote")
            let notWritable = try await Self.runEcho(env, flags: ["--write-test", readDir.appendingPathComponent("p").path], scopes: scopes)
            #expect(notWritable.dropFirst().first?.hasPrefix("denied") == true)
        }

        @Test func workingDirectoryIsReadableNotWritable() async throws {
            let env = try Env(); defer { env.cleanup() }
            let cwd = env.root.appendingPathComponent("proj")
            try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
            let file = cwd.appendingPathComponent("f")
            try Data("x".utf8).write(to: file)
            let read = try await Self.runEcho(env, flags: ["--read-test", file.path], workingDirectory: cwd.path)
            #expect(read.dropFirst().first == "read")
            let write = try await Self.runEcho(env, flags: ["--write-test", cwd.appendingPathComponent("p").path],
                                               workingDirectory: cwd.path)
            #expect(write.dropFirst().first?.hasPrefix("denied") == true)
        }

        @Test func tempFolderIsWritable() async throws {
            let env = try Env(); defer { env.cleanup() }
            let temp = env.data.appendingPathComponent("MCP/fake/tmp/probe")
            let out = try await Self.runEcho(env, flags: ["--write-test", temp.path])
            #expect(out.dropFirst().first == "wrote")
        }

        @Test func extraWritableAllows() async throws {
            let env = try Env(); defer { env.cleanup() }
            let extra = env.root.appendingPathComponent("extra")
            try FileManager.default.createDirectory(at: extra, withIntermediateDirectories: true)
            let probe = extra.appendingPathComponent("probe")
            let out = try await Self.runEcho(env, flags: ["--write-test", probe.path],
                                             sandbox: MCPSandbox(writable: [extra.path]))
            #expect(out.dropFirst().first == "wrote")
        }

        @Test func denyListWins() async throws {
            let env = try Env(); defer { env.cleanup() }
            let ssh = env.home.appendingPathComponent(".ssh")
            try FileManager.default.createDirectory(at: ssh, withIntermediateDirectories: true)
            let secret = ssh.appendingPathComponent("x")
            try Data("secret".utf8).write(to: secret)
            let visible = env.home.appendingPathComponent("visible")
            try Data("ok".utf8).write(to: visible)
            // The whole home is readable, yet .ssh inside it stays denied.
            let sandbox = MCPSandbox(readable: [env.home.path])
            let denied = try await Self.runEcho(env, flags: ["--read-test", secret.path], sandbox: sandbox)
            #expect(denied.dropFirst().first?.hasPrefix("denied") == true)
            let allowed = try await Self.runEcho(env, flags: ["--read-test", visible.path], sandbox: sandbox)
            #expect(allowed.dropFirst().first == "read")
            // Writable folders do not beat it either.
            let writableSsh = try await Self.runEcho(env, flags: ["--write-test", ssh.appendingPathComponent("y").path],
                                                     sandbox: MCPSandbox(writable: [env.home.path]))
            #expect(writableSsh.dropFirst().first?.hasPrefix("denied") == true)
            // And the profile text puts the deny-list last.
            let (config, stdio) = try Self.server([], sandbox: sandbox)
            let plan = try MCPLaunch.plan(config, stdio: stdio, environment: [:], scopes: env.scopes(), home: env.home,
                                          dataDirectory: env.data, loginPath: LoginPath.fallback)
            let profile = plan.arguments[1]
            let lastAllow = try #require(profile.range(of: "(allow ", options: .backwards))
            let firstDeny = try #require(profile.range(of: "(deny file-read*"))
            #expect(firstDeny.lowerBound > lastAllow.lowerBound)
        }

        @Test func dataDirectoryIsDeniedExceptOwnState() async throws {
            let env = try Env(); defer { env.cleanup() }
            let other = env.data.appendingPathComponent("MCP/other")
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            let out = try await Self.runEcho(env, flags: ["--write-test", other.appendingPathComponent("probe").path],
                                             sandbox: MCPSandbox(writable: [env.data.path]))
            #expect(out.dropFirst().first?.hasPrefix("denied") == true)
        }

        /// A listening socket on 127.0.0.1 with a free port; connections wait in its backlog.
        final class Listener {
            let fd: Int32
            let port: UInt16
            init() throws {
                let sock = socket(AF_INET, SOCK_STREAM, 0)
                var addr = sockaddr_in()
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_addr.s_addr = inet_addr("127.0.0.1")
                addr.sin_port = 0
                let bound = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
                }
                guard bound == 0, listen(sock, 8) == 0 else { close(sock); throw POSIXError(.EADDRNOTAVAIL) }
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                _ = withUnsafeMutablePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &len) }
                }
                fd = sock
                port = UInt16(bigEndian: addr.sin_port)
            }
            deinit { close(fd) }
        }

        @Test func networkOffDenies() async throws {
            let env = try Env(); defer { env.cleanup() }
            let listener = try Listener()
            let flags = ["--net-test", "127.0.0.1:\(listener.port)"]
            let both = try await Self.runEcho(env, flags: flags, sandbox: MCPSandbox(network: true), network: true)
            #expect(both.dropFirst().first == "connected")
            let globalOff = try await Self.runEcho(env, flags: flags, sandbox: MCPSandbox(network: true), network: false)
            #expect(globalOff.dropFirst().first == "denied")
            let serverOff = try await Self.runEcho(env, flags: flags, sandbox: MCPSandbox(network: false), network: true)
            #expect(serverOff.dropFirst().first == "denied")
        }

        @Test func unsandboxedPlanHasNoSandboxExec() throws {
            let env = try Env(); defer { env.cleanup() }
            let (config, stdio) = try Self.server(["--tools", "2"], sandbox: MCPSandbox(unsandboxed: true))
            let plan = try MCPLaunch.plan(config, stdio: stdio, environment: [:], scopes: env.scopes(network: false),
                                          home: env.home, dataDirectory: env.data, loginPath: LoginPath.fallback)
            #expect(!plan.sandboxed)
            #expect(plan.executable == stdio.command)
            #expect(plan.arguments == ["--tools", "2"])
            #expect(!plan.arguments.contains("-p"))
        }

        @Test func missingCommandMessage() throws {
            let env = try Env(); defer { env.cleanup() }
            let stdio = MCPStdio(command: "definitely-not-installed-xyz")
            let config = MCPServerConfig(name: "ghost", transport: .stdio(stdio))
            #expect(throws: MCPError.protocolError("Can't find definitely-not-installed-xyz on your PATH.")) {
                _ = try MCPLaunch.plan(config, stdio: stdio, environment: [:], scopes: env.scopes(), home: env.home,
                                       dataDirectory: env.data, loginPath: LoginPath.fallback)
            }
        }

        @Test func secretsInEnvironment() async throws {
            let env = try Env(); defer { env.cleanup() }
            let out = try await Self.runEcho(env, flags: ["--env-echo", "MY_TOKEN"], environment: ["MY_TOKEN": "s3cret"])
            #expect(out.dropFirst().first == "MY_TOKEN=s3cret")
        }

        @Test func planEnvironmentAndFolders() throws {
            let env = try Env(); defer { env.cleanup() }
            let (config, stdio) = try Self.server([], workingDirectory: nil)
            let plan = try MCPLaunch.plan(config, stdio: stdio, environment: ["PATH": "/custom", "EXTRA": "1"],
                                          scopes: env.scopes(), home: env.home, dataDirectory: env.data,
                                          loginPath: "/opt/homebrew/bin:/usr/bin")
            #expect(plan.stateDirectory == env.data.appendingPathComponent("MCP/fake", isDirectory: true))
            #expect(plan.tempDirectory == plan.stateDirectory.appendingPathComponent("tmp", isDirectory: true))
            #expect(plan.workingDirectory == plan.stateDirectory)
            var isDir: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: plan.tempDirectory.path, isDirectory: &isDir) && isDir.boolValue)
            let e = plan.environment
            #expect(e["PATH"] == "/custom") // the server's own value wins
            #expect(e["EXTRA"] == "1")
            #expect(e["HOME"] == env.home.path)
            #expect(e["TMPDIR"] == plan.tempDirectory.path + "/")
            #expect(e["LANG"] == "en_US.UTF-8")
            #expect(e["XDG_CACHE_HOME"] == plan.stateDirectory.path + "/cache")
            #expect(e["npm_config_cache"] == plan.stateDirectory.path + "/npm")
            #expect(e[ProcessSweep.variable] != nil)
        }

        @Test func workingDirectoryFromConfig() throws {
            let env = try Env(); defer { env.cleanup() }
            let (config, stdio) = try Self.server([], workingDirectory: "~/proj")
            let plan = try MCPLaunch.plan(config, stdio: stdio, environment: [:], scopes: env.scopes(), home: env.home,
                                          dataDirectory: env.data, loginPath: LoginPath.fallback)
            #expect(plan.workingDirectory.path == env.home.appendingPathComponent("proj").path)
        }

        @Test func executableFoldersFollowSymlinks() throws {
            let env = try Env(); defer { env.cleanup() }
            let real = env.root.appendingPathComponent("Cellar/node/1/bin")
            let link = env.root.appendingPathComponent("brew/bin")
            try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: link, withIntermediateDirectories: true)
            try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: real.appendingPathComponent("node").path)
            try FileManager.default.createSymbolicLink(at: link.appendingPathComponent("node"),
                                                       withDestinationURL: real.appendingPathComponent("node"))
            let folders = MCPLaunch.executableFolders(link.appendingPathComponent("node").path, home: env.home)
            #expect(Set(folders) == [link.path, link.deletingLastPathComponent().path,
                                     real.path, real.deletingLastPathComponent().path])
        }

        @Test func executableFoldersNeverExposeHome() throws {
            let env = try Env(); defer { env.cleanup() }
            let fm = FileManager.default
            func broad(_ folders: [String]) -> Bool {
                folders.contains { $0 == "/" || $0 == env.home.path || env.home.path.hasPrefix($0 + "/") }
            }
            for rel in ["bin/x", "x", ".cargo/bin/x", ".local/bin/x"] {
                let url = env.home.appendingPathComponent(rel)
                let folders = MCPLaunch.executableFolders(url.path, home: env.home)
                #expect(!broad(folders), "\(rel): \(folders)")
            }
            let cargo = MCPLaunch.executableFolders(env.home.appendingPathComponent(".cargo/bin/x").path, home: env.home)
            #expect(cargo == [env.home.appendingPathComponent(".cargo/bin").path])
            let direct = MCPLaunch.executableFolders(env.home.appendingPathComponent("bin/x").path, home: env.home)
            #expect(direct == [env.home.appendingPathComponent("bin").path])
            // A venv inside a project: the parent (.venv) is two levels below home and is allowed.
            let venv = MCPLaunch.executableFolders(env.home.appendingPathComponent("proj/.venv/bin/python").path, home: env.home)
            #expect(venv.contains(env.home.appendingPathComponent("proj/.venv").path))
            // A symlink outside home that points to ~/bin/x.
            let bin = env.home.appendingPathComponent("bin")
            try fm.createDirectory(at: bin, withIntermediateDirectories: true)
            try fm.copyItem(atPath: "/usr/bin/true", toPath: bin.appendingPathComponent("x").path)
            let links = env.root.appendingPathComponent("links")
            try fm.createDirectory(at: links, withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: links.appendingPathComponent("x"), withDestinationURL: bin.appendingPathComponent("x"))
            let viaLink = MCPLaunch.executableFolders(links.appendingPathComponent("x").path, home: env.home)
            #expect(!broad(viaLink), "\(viaLink)")
            #expect(viaLink.contains(bin.path))
        }

        @Test(.timeLimit(.minutes(1))) func homeUnderAnotherSpellingIsNotExposed() throws {
            let env = try Env(); defer { env.cleanup() }
            let tool = env.home.appendingPathComponent("tool")
            try Data("x".utf8).write(to: tool)
            let real = try #require(realpath(tool.path, nil))
            defer { free(real) }
            let folders = MCPLaunch.executableFolders("/System/Volumes/Data" + String(cString: real), home: env.home)
            #expect(folders.isEmpty, "\(folders)")
        }

        @Test func symlinkedFoldersAreJudgedByTheirTarget() throws {
            let env = try Env(); defer { env.cleanup() }
            let fm = FileManager.default
            func broad(_ folders: [String]) -> Bool {
                folders.contains { $0 == "/" || $0 == env.home.path || env.home.path.hasPrefix($0 + "/") }
            }
            // <link> is a symlink to home; the executable sits at <link>/bin/x.
            try fm.createDirectory(at: env.home.appendingPathComponent("bin"), withIntermediateDirectories: true)
            let link = env.root.appendingPathComponent("link")
            try fm.createSymbolicLink(at: link, withDestinationURL: env.home)
            let folders = MCPLaunch.executableFolders(link.appendingPathComponent("bin/x").path, home: env.home)
            #expect(!broad(folders), "\(folders)")
            #expect(!folders.contains(link.path))
            #expect(folders.contains(env.home.appendingPathComponent("bin").path))
            // Links to / and to /Users.
            for (name, target) in [("toRoot", "/"), ("toUsers", "/Users")] {
                let l = env.root.appendingPathComponent(name)
                try fm.createSymbolicLink(at: l, withDestinationURL: URL(fileURLWithPath: target))
                let f = MCPLaunch.executableFolders(l.appendingPathComponent("x").path, home: URL(fileURLWithPath: "/Users/someone"))
                #expect(!f.contains("/") && !f.contains("/Users") && !f.contains(l.path), "\(name): \(f)")
            }
        }

        @Test func broadWorkingDirectoryIsNotGranted() throws {
            let env = try Env(); defer { env.cleanup() }
            for cwd in ["/", env.home.path, env.home.deletingLastPathComponent().path] {
                let (config, stdio) = try Self.server([], workingDirectory: cwd)
                let plan = try MCPLaunch.plan(config, stdio: stdio, environment: [:], scopes: env.scopes(), home: env.home,
                                              dataDirectory: env.data, loginPath: LoginPath.fallback)
                let profile = plan.arguments[1]
                #expect(!profile.contains("(subpath \(SandboxProfile.quote(plan.workingDirectory.path)))"), "\(cwd)")
            }
            // A narrow one is granted, read-only.
            let proj = env.home.appendingPathComponent("proj").path
            let (config, stdio) = try Self.server([], workingDirectory: proj)
            let plan = try MCPLaunch.plan(config, stdio: stdio, environment: [:], scopes: env.scopes(), home: env.home,
                                          dataDirectory: env.data, loginPath: LoginPath.fallback)
            #expect(plan.arguments[1].contains("(subpath \(SandboxProfile.quote(proj)))"))
            #expect(MCPLaunch.isBroad("/Users", home: URL(fileURLWithPath: "/Users/someone")))
            #expect(!MCPLaunch.isBroad("/Users/someone/proj", home: URL(fileURLWithPath: "/Users/someone")))
        }

        @Test func invalidServerNameIsRejected() throws {
            let env = try Env(); defer { env.cleanup() }
            let stdio = MCPStdio(command: try FakeMCPSmokeTests.fakeMCPURL().path)
            var config = MCPServerConfig(name: "ok", transport: .stdio(stdio))
            config.name = ".."
            #expect(throws: MCPError.protocolError("The server name isn't valid.")) {
                _ = try MCPLaunch.plan(config, stdio: stdio, environment: [:], scopes: env.scopes(), home: env.home,
                                       dataDirectory: env.data, loginPath: LoginPath.fallback)
            }
        }

        @Test func configCannotOverrideSweepMarker() throws {
            let env = try Env(); defer { env.cleanup() }
            let (config, stdio) = try Self.server([])
            let plan = try MCPLaunch.plan(config, stdio: stdio, environment: [ProcessSweep.variable: "mine"],
                                          scopes: env.scopes(), home: env.home, dataDirectory: env.data,
                                          loginPath: LoginPath.fallback)
            #expect(plan.environment[ProcessSweep.variable] != "mine")
            #expect(plan.environment[ProcessSweep.variable]?.isEmpty == false)
        }

        @Test func loginPathTimeoutFallsBackAndKillsGroup() throws {
            let env = try Env(); defer { env.cleanup() }
            let pidFile = env.root.appendingPathComponent("bg.pid")
            let started = Date()
            let path = LoginPath.read(arguments: ["-c", "sleep 29 & echo $! > \(pidFile.path); printf /x"], timeout: 1.5)
            #expect(path == LoginPath.fallback)
            #expect(Date().timeIntervalSince(started) < 6)
            let pid = pid_t(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            #expect(pid > 0)
            var gone = false
            for _ in 0 ..< 50 where !gone {
                if kill(pid, 0) != 0, errno == ESRCH { gone = true } else { Thread.sleep(forTimeInterval: 0.1) }
            }
            #expect(gone)
        }

        @Test func sandboxedPlanShape() throws {
            let env = try Env(); defer { env.cleanup() }
            let (config, stdio) = try Self.server(["--tools", "2"])
            let plan = try MCPLaunch.plan(config, stdio: stdio, environment: [:], scopes: env.scopes(), home: env.home,
                                          dataDirectory: env.data, loginPath: LoginPath.fallback)
            #expect(plan.sandboxed)
            #expect(plan.executable == "/usr/bin/sandbox-exec")
            #expect(plan.arguments.first == "-p")
            #expect(plan.arguments.suffix(3) == [stdio.command, "--tools", "2"])
            #expect(plan.arguments[1].hasPrefix("(version 1)\n(deny default)"))
        }

        @Test func loginPathFallbackIsWellFormed() {
            #expect(LoginPath.fallback == "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin")
        }

        /// The one test that runs the real login shell (asked for here, never by `plan`).
        @Test func loginPathReadsLoginShell() async {
            let path = await LoginPath.current()
            #expect(path.contains("/usr/bin"))
            #expect(await LoginPath.current() == path) // cached
        }

        // MARK: - The shell tool's profile must not change

        static let home = URL(fileURLWithPath: "/Users/golden")
        static func shellProfile(network: Bool) -> String {
            SandboxProfile.make(scopes: Scopes(readable: ["/Users/golden/Docs"], writable: ["/Users/golden/Out"],
                                               network: network, shell: true),
                                workDirectory: URL(fileURLWithPath: "/Users/golden/data/Work/chat1"), home: home,
                                dataDirectory: URL(fileURLWithPath: "/Users/golden/data"),
                                tempDirectory: URL(fileURLWithPath: "/private/tmp/golden-tmp"))
        }

        @Test func shellProfileUnchangedNetworkOn() { #expect(Self.shellProfile(network: true) == Self.goldenOn) }
        @Test func shellProfileUnchangedNetworkOff() { #expect(Self.shellProfile(network: false) == Self.goldenOff) }

        /// Captured from `SandboxProfile.make` before `makeForServer` was added.
        static let goldenOn = """
            (version 1)
            (deny default)
            (allow process-exec*)
            (allow process-fork)
            (allow signal (target same-sandbox))
            (allow sysctl-read)
            (allow mach-lookup
                (global-name "com.apple.system.opendirectoryd.libinfo")
                (global-name "com.apple.system.opendirectoryd.membership"))
            (allow file-read-metadata
                (literal "/")
                (literal "/Library")
                (literal "/System")
                (literal "/Users")
                (literal "/Users/golden")
                (literal "/Users/golden/Docs")
                (literal "/Users/golden/Out")
                (literal "/Users/golden/data")
                (literal "/Users/golden/data/Work")
                (literal "/Users/golden/data/Work/chat1")
                (literal "/bin")
                (literal "/dev")
                (literal "/etc")
                (literal "/opt")
                (literal "/opt/homebrew")
                (literal "/private")
                (literal "/private/etc")
                (literal "/private/tmp")
                (literal "/private/tmp/golden-tmp")
                (literal "/private/var")
                (literal "/private/var/db")
                (literal "/private/var/db/timezone")
                (literal "/sbin")
                (literal "/tmp")
                (literal "/usr")
                (literal "/var"))
            (allow file-read-data (literal "/"))
            (allow file-read*
                (subpath "/usr")
                (subpath "/bin")
                (subpath "/sbin")
                (subpath "/System")
                (subpath "/Library")
                (subpath "/private/etc")
                (subpath "/private/var/db/timezone")
                (subpath "/dev")
                (subpath "/opt/homebrew")
                (subpath "/Users/golden/Docs")
                (subpath "/Users/golden/Out")
                (subpath "/Users/golden/data/Work/chat1")
                (subpath "/private/tmp/golden-tmp"))
            (allow file-write*
                (subpath "/Users/golden/Out")
                (subpath "/Users/golden/data/Work/chat1")
                (subpath "/private/tmp/golden-tmp")
                (literal "/dev/null")
                (literal "/dev/tty"))
            (allow network-outbound (remote ip) (literal "/private/var/run/mDNSResponder"))
            (allow mach-lookup
                (global-name "com.apple.TrustEvaluationAgent")
                (global-name "com.apple.dnssd.service"))
            (deny file-read* file-write* (subpath "/Users/golden/.ssh"))
            (deny file-read* file-write* (subpath "/Users/golden/.gnupg"))
            (deny file-read* file-write* (subpath "/Users/golden/.aws"))
            (deny file-read* file-write* (subpath "/Users/golden/.config/gh"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Keychains"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Cookies"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Safari"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Messages"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Mail"))
            (deny file-read* file-write* (subpath "/Users/golden/.netrc"))
            (deny file-read* file-write* (subpath "/Users/golden/.npmrc"))
            (deny file-read* file-write* (subpath "/Users/golden/.pypirc"))
            (deny file-read* file-write* (subpath "/Users/golden/.git-credentials"))
            (deny file-read* file-write* (subpath "/Users/golden/.docker"))
            (deny file-read* file-write* (subpath "/Users/golden/.kube"))
            (deny file-read* file-write* (subpath "/Users/golden/.config/gcloud"))
            (deny file-read* file-write* (subpath "/Users/golden/.password-store"))
            (deny file-read* file-write* (subpath "/Users/golden/.zsh_history"))
            (deny file-read* file-write* (subpath "/Users/golden/.bash_history"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Containers"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Group Containers"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Accounts"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Application Support/Google/Chrome"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Application Support/Firefox"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Application Support/BraveSoftware"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Application Support/Microsoft Edge"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Application Support/Arc"))
            (deny file-read* file-write* (subpath "/Users/golden/.claude.json"))
            (deny file-read* file-write* (subpath "/Users/golden/.claude/.credentials.json"))
            (deny file-read* file-write* (subpath "/Users/golden/.codex/auth.json"))
            (deny file-read* file-write* (subpath "/Users/golden/.gemini/oauth_creds.json"))
            (deny file-read* file-write* (subpath "/Users/golden/.cargo/credentials"))
            (deny file-read* file-write* (subpath "/Users/golden/.cargo/credentials.toml"))
            (deny file-read* file-write* (subpath "/Users/golden/.gem/credentials"))
            (deny file-read* file-write* (subpath "/Users/golden/.m2/settings.xml"))
            (deny file-read* file-write* (subpath "/Users/golden/.gradle/gradle.properties"))
            (deny file-read* file-write* (subpath "/Users/golden/.azure"))
            (deny file-read* file-write* (subpath "/Users/golden/.config/op"))
            (deny file-read* file-write* (subpath "/Users/golden/.vault-token"))
            (deny file-read* file-write* (subpath "/Users/golden/.terraform.d/credentials.tfrc.json"))
            (deny file-read* file-write* (subpath "/Users/golden/.config/hub"))
            (deny file-read* file-write* (subpath "/Users/golden/.cache/huggingface/token"))
            (deny file-read* file-write* (subpath "/Users/golden/.config/git/credentials"))
            (deny file-read* file-write* (subpath "/Users/golden/.pgpass"))
            (deny file-read* file-write* (subpath "/Users/golden/.my.cnf"))
            (deny file-read* file-write* (subpath "/Users/golden/.python_history"))
            (deny file-read* file-write* (subpath "/Users/golden/.node_repl_history"))
            (deny file-read* file-write* (subpath "/Users/golden/.psql_history"))
            (deny file-read* file-write* (subpath "/Users/golden/.mysql_history"))
            (deny file-read* file-write* (subpath "/Users/golden/.zsh_sessions"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Application Support/Chromium"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Application Support/Vivaldi"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Application Support/com.operasoftware.Opera"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Application Support/Google/Chrome Beta"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Application Support/Google/Chrome Canary"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Application Support/zen"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Application Support/Claude/claude_desktop_config.json"))
            (deny file-read* file-write* (subpath "/Users/golden/.cursor/mcp.json"))
            (deny file-read* file-write* (require-all (subpath "/Users/golden/data") (require-not (subpath "/Users/golden/data/Work/chat1"))))

            """

        static let goldenOff = """
            (version 1)
            (deny default)
            (allow process-exec*)
            (allow process-fork)
            (allow signal (target same-sandbox))
            (allow sysctl-read)
            (allow mach-lookup
                (global-name "com.apple.system.opendirectoryd.libinfo")
                (global-name "com.apple.system.opendirectoryd.membership"))
            (allow file-read-metadata
                (literal "/")
                (literal "/Library")
                (literal "/System")
                (literal "/Users")
                (literal "/Users/golden")
                (literal "/Users/golden/Docs")
                (literal "/Users/golden/Out")
                (literal "/Users/golden/data")
                (literal "/Users/golden/data/Work")
                (literal "/Users/golden/data/Work/chat1")
                (literal "/bin")
                (literal "/dev")
                (literal "/etc")
                (literal "/opt")
                (literal "/opt/homebrew")
                (literal "/private")
                (literal "/private/etc")
                (literal "/private/tmp")
                (literal "/private/tmp/golden-tmp")
                (literal "/private/var")
                (literal "/private/var/db")
                (literal "/private/var/db/timezone")
                (literal "/sbin")
                (literal "/tmp")
                (literal "/usr"))
            (allow file-read-data (literal "/"))
            (allow file-read*
                (subpath "/usr")
                (subpath "/bin")
                (subpath "/sbin")
                (subpath "/System")
                (subpath "/Library")
                (subpath "/private/etc")
                (subpath "/private/var/db/timezone")
                (subpath "/dev")
                (subpath "/opt/homebrew")
                (subpath "/Users/golden/Docs")
                (subpath "/Users/golden/Out")
                (subpath "/Users/golden/data/Work/chat1")
                (subpath "/private/tmp/golden-tmp"))
            (allow file-write*
                (subpath "/Users/golden/Out")
                (subpath "/Users/golden/data/Work/chat1")
                (subpath "/private/tmp/golden-tmp")
                (literal "/dev/null")
                (literal "/dev/tty"))
            (deny file-read* file-write* (subpath "/Users/golden/.ssh"))
            (deny file-read* file-write* (subpath "/Users/golden/.gnupg"))
            (deny file-read* file-write* (subpath "/Users/golden/.aws"))
            (deny file-read* file-write* (subpath "/Users/golden/.config/gh"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Keychains"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Cookies"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Safari"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Messages"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Mail"))
            (deny file-read* file-write* (subpath "/Users/golden/.netrc"))
            (deny file-read* file-write* (subpath "/Users/golden/.npmrc"))
            (deny file-read* file-write* (subpath "/Users/golden/.pypirc"))
            (deny file-read* file-write* (subpath "/Users/golden/.git-credentials"))
            (deny file-read* file-write* (subpath "/Users/golden/.docker"))
            (deny file-read* file-write* (subpath "/Users/golden/.kube"))
            (deny file-read* file-write* (subpath "/Users/golden/.config/gcloud"))
            (deny file-read* file-write* (subpath "/Users/golden/.password-store"))
            (deny file-read* file-write* (subpath "/Users/golden/.zsh_history"))
            (deny file-read* file-write* (subpath "/Users/golden/.bash_history"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Containers"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Group Containers"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Accounts"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Application Support/Google/Chrome"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Application Support/Firefox"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Application Support/BraveSoftware"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Application Support/Microsoft Edge"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Application Support/Arc"))
            (deny file-read* file-write* (subpath "/Users/golden/.claude.json"))
            (deny file-read* file-write* (subpath "/Users/golden/.claude/.credentials.json"))
            (deny file-read* file-write* (subpath "/Users/golden/.codex/auth.json"))
            (deny file-read* file-write* (subpath "/Users/golden/.gemini/oauth_creds.json"))
            (deny file-read* file-write* (subpath "/Users/golden/.cargo/credentials"))
            (deny file-read* file-write* (subpath "/Users/golden/.cargo/credentials.toml"))
            (deny file-read* file-write* (subpath "/Users/golden/.gem/credentials"))
            (deny file-read* file-write* (subpath "/Users/golden/.m2/settings.xml"))
            (deny file-read* file-write* (subpath "/Users/golden/.gradle/gradle.properties"))
            (deny file-read* file-write* (subpath "/Users/golden/.azure"))
            (deny file-read* file-write* (subpath "/Users/golden/.config/op"))
            (deny file-read* file-write* (subpath "/Users/golden/.vault-token"))
            (deny file-read* file-write* (subpath "/Users/golden/.terraform.d/credentials.tfrc.json"))
            (deny file-read* file-write* (subpath "/Users/golden/.config/hub"))
            (deny file-read* file-write* (subpath "/Users/golden/.cache/huggingface/token"))
            (deny file-read* file-write* (subpath "/Users/golden/.config/git/credentials"))
            (deny file-read* file-write* (subpath "/Users/golden/.pgpass"))
            (deny file-read* file-write* (subpath "/Users/golden/.my.cnf"))
            (deny file-read* file-write* (subpath "/Users/golden/.python_history"))
            (deny file-read* file-write* (subpath "/Users/golden/.node_repl_history"))
            (deny file-read* file-write* (subpath "/Users/golden/.psql_history"))
            (deny file-read* file-write* (subpath "/Users/golden/.mysql_history"))
            (deny file-read* file-write* (subpath "/Users/golden/.zsh_sessions"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Application Support/Chromium"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Application Support/Vivaldi"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Application Support/com.operasoftware.Opera"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Application Support/Google/Chrome Beta"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Application Support/Google/Chrome Canary"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Application Support/zen"))
            (deny file-read* file-write* (subpath "/Users/golden/Library/Application Support/Claude/claude_desktop_config.json"))
            (deny file-read* file-write* (subpath "/Users/golden/.cursor/mcp.json"))
            (deny file-read* file-write* (require-all (subpath "/Users/golden/data") (require-not (subpath "/Users/golden/data/Work/chat1"))))

            """
    }
}
