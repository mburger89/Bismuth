import BismuthCore
import Foundation
import Testing
@testable import BismuthAgents

struct AgentLauncherTests {
    static let names = ["HOME", "LANG", "PATH", "TMPDIR", "USER", ProcessSweep.variable]

    @Test func locatesOnTheGivenPathOnly() async throws {
        let fixture = try AgentFixture()
        let claude = await fixture.launcher.locate(.claude)
        let codex = await fixture.launcher.locate(.codex)
        #expect(claude == fixture.bin.path + "/claude")
        #expect(codex == fixture.bin.path + "/codex")

        let empty = fixture.root.path + "/nothing"
        let elsewhere = AgentLauncher(dataDirectory: fixture.data, home: fixture.home, loginPath: { empty },
                                      extraFolders: [fixture.localBin])
        let none = await elsewhere.locate(.claude) // neither the PATH nor the extra folder has it
        #expect(none == nil)
    }

    @Test func locatesInTheExtraFoldersAfterThePath() async throws {
        let fixture = try AgentFixture()
        let extra = try install("claude", in: fixture.localBin)
        // Only the extra folder has it.
        let empty = fixture.root.path + "/nothing"
        let elsewhere = AgentLauncher(dataDirectory: fixture.data, home: fixture.home, loginPath: { empty },
                                      extraFolders: [fixture.localBin])
        #expect(await elsewhere.locate(.claude) == extra)
        // Both have it: the login PATH wins.
        #expect(await fixture.launcher.locate(.claude) == fixture.bin.path + "/claude")
    }

    @Test func theUsualInstallFoldersAreTheDefault() throws {
        let fixture = try AgentFixture()
        let launcher = AgentLauncher(dataDirectory: fixture.data, home: fixture.home)
        #expect(launcher.extraFolders == [fixture.localBin, "/opt/homebrew/bin", "/usr/local/bin"])
    }

    @Test func thePathGetsTheExtraFoldersItLacks() async throws {
        let fixture = try AgentFixture()
        let bin = fixture.bin.path, local = fixture.localBin, more = fixture.root.path + "/more"
        let launcher = AgentLauncher(dataDirectory: fixture.data, home: fixture.home, loginPath: { "\(local):\(bin)" },
                                     extraFolders: [local, more])
        #expect(await launcher.environment()["PATH"] == "\(local):\(bin):\(more)")
    }

    private func install(_ name: String, in folder: String) throws -> String {
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let path = folder + "/" + name
        try Data("#!/bin/sh\n".utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return path
    }

    @Test func environmentHoldsNothingElse() async throws {
        let fixture = try AgentFixture()
        // This process has variables of its own that a child must not get.
        #expect(ProcessInfo.processInfo.environment.keys.contains { !Self.names.contains($0) })
        let environment = await fixture.launcher.environment()
        #expect(environment.keys.sorted() == Self.names.sorted())
        #expect(environment["PATH"] == fixture.bin.path + ":" + fixture.localBin)
        #expect(environment["HOME"] == fixture.home.path)
        #expect(environment["USER"] == NSUserName())
        #expect(environment["TMPDIR"] == NSTemporaryDirectory())
        #expect(environment["LANG"] == "en_US.UTF-8")
        #expect(environment[ProcessSweep.variable]?.isEmpty == false)
    }

    @Test func workFolderIsPrivate() throws {
        let fixture = try AgentFixture()
        for kind in AgentKind.allCases {
            let folder = try fixture.launcher.workFolder(kind)
            #expect(folder.path == fixture.data.path + "/Agents/\(kind.rawValue)/work")
            #expect(try permissions(folder) == 0o700)
            // A folder that was opened up is closed again.
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            _ = try fixture.launcher.workFolder(kind)
            #expect(try permissions(folder) == 0o700)
        }
    }

    private func permissions(_ url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }

    @Test func failureLines() {
        let lines: [(AgentFailure, claude: String, codex: String)] = [
            (.notInstalled, "Claude Code isn't installed. See Settings.", "Codex isn't installed. See Settings."),
            (.notSignedIn, "Claude Code isn't signed in. Run `claude auth login` in Terminal.",
             "Codex isn't signed in. Run `codex login` in Terminal."),
            (.sessionGone, "Claude Code no longer has this chat. Send again to continue.",
             "Codex no longer has this chat. Send again to continue."),
            (.offline, "Couldn't reach Anthropic. Check your connection.", "Couldn't reach OpenAI. Check your connection."),
            (.notStarting, "Claude Code isn't starting. macOS may be waiting for you to allow it.",
             "Codex isn't starting. macOS may be waiting for you to allow it."),
            (.crashed, "Claude Code stopped unexpectedly. Send again to restart it.",
             "Codex stopped unexpectedly. Send again to restart it."),
            (.silent, "Claude sent nothing for 10 minutes, so the reply was stopped.",
             "Codex sent nothing for 10 minutes, so the reply was stopped."),
            (.limit("Limit reached, resets at 5pm."), "Limit reached, resets at 5pm.", "Limit reached, resets at 5pm."),
            (.forbiddenTool("Bash"), "Claude tried to use a tool that isn't allowed in chats, so the reply was stopped.",
             "Codex tried to use a tool that isn't allowed in chats, so the reply was stopped."),
            (.other("Something else."), "Something else.", "Something else."),
        ]
        for (failure, claude, codex) in lines {
            #expect(failure.line(.claude) == claude)
            #expect(failure.line(.codex) == codex)
        }
    }

    @Test func theFakeAgentPlaysItsScript() async throws {
        let fixture = try AgentFixture()
        try fixture.writeScript([
            #"{"expect":"hello"}"#,
            #"{"expectMethod":"ping"}"#,
            #"{"send":{"id":"$id","ok":true}}"#,
            #"{"stderr":"a warning"}"#,
            #"{"sleep":10}"#,
            #"{"raw":"half a li"}"#,
            #"{"raw":"ne"}"#,
            #"{"exit":7}"#,
        ])
        let launcher = fixture.launcher
        let path = try #require(await launcher.locate(.claude))
        let process = try ServerProcess(executable: path, arguments: ["--one", "two"],
                                        environment: await launcher.environment(),
                                        currentDirectory: try launcher.workFolder(.claude))
        try await process.send(Data("hello there\n{\"method\":\"other\"}\n{\"method\":\"ping\",\"id\":41}\n".utf8))
        var output = Data()
        for await piece in process.incoming { output.append(piece) }
        var status: Int32?
        for await code in process.exited { status = code }

        #expect(status == 7)
        let text = String(decoding: output, as: UTF8.self)
        let parts = text.split(separator: "\n", omittingEmptySubsequences: false)
        try #require(parts.count == 2)
        let reply = try JSONDecoder().decode([String: JSONValue].self, from: Data(parts[0].utf8))
        #expect(reply == ["id": .number(41), "ok": .bool(true)])
        #expect(parts[1] == "half a line")
        #expect(process.stderrTail == "a warning\n")
        #expect(fixture.received() == ["hello there", #"{"method":"other"}"#, #"{"method":"ping","id":41}"#])
        let start = try #require(fixture.starts().first)
        #expect(start.arguments == ["--one", "two"])
        // The child gets the launcher's names and the wrapper's two; macOS may add its own text encoding one.
        #expect(start.environment.filter { $0 != "__CF_USER_TEXT_ENCODING" }
            == (Self.names + ["BISMUTH_FAKE_LOG", "BISMUTH_FAKE_SCRIPT"]).sorted())
    }

    @Test func theFakeAgentLeavesWithItsParent() async throws {
        let fixture = try AgentFixture()
        try fixture.writeScript([#"{"ignoreSignals":true}"#, #"{"hang":true}"#])
        // A shell starts the fake, prints its pid and stays until its own stdin closes.
        let parent = Process()
        parent.executableURL = URL(fileURLWithPath: "/bin/sh")
        parent.arguments = ["-c", "\"$0\" </dev/null >/dev/null 2>&1 & echo $!; read line", fixture.bin.path + "/claude"]
        parent.environment = [:]
        let input = Pipe(), output = Pipe()
        parent.standardInput = input
        parent.standardOutput = output
        try parent.run()
        defer { try? input.fileHandleForWriting.close() }
        let printed = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        let pid = try #require(pid_t(printed.trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { if kill(pid, 0) == 0 { kill(pid, SIGKILL) } }

        #expect(try await holds { !fixture.starts().isEmpty })
        #expect(kill(pid, 0) == 0) // running, with its parent still there

        try input.fileHandleForWriting.close()
        parent.waitUntilExit()
        #expect(try await holds { kill(pid, 0) != 0 })
    }

    @Test func theFakeAgentFailsWithoutAnIDToSend() async throws {
        let fixture = try AgentFixture()
        // The second message has no id, so the first one's must not be sent again.
        try fixture.writeScript([
            #"{"expectMethod":"ping"}"#,
            #"{"expectMethod":"note"}"#,
            #"{"send":{"id":"$id"}}"#,
        ])
        let launcher = fixture.launcher
        let path = try #require(await launcher.locate(.claude))
        let process = try ServerProcess(executable: path, arguments: [], environment: await launcher.environment(),
                                        currentDirectory: try launcher.workFolder(.claude))
        try await process.send(Data("{\"method\":\"ping\",\"id\":7}\n{\"method\":\"note\"}\n".utf8))
        var output = Data()
        for await piece in process.incoming { output.append(piece) }
        var status: Int32?
        for await code in process.exited { status = code }

        #expect(status == 3)
        #expect(output.isEmpty)
        #expect(process.stderrTail == "no id to put for $id\n")
    }

    /// Checks `done` every 10 ms for up to 5 s; returns its last answer.
    private func holds(_ done: () -> Bool) async throws -> Bool {
        for _ in 0..<500 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        return done()
    }
}
