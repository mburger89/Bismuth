import Foundation
import Testing
@testable import BismuthCore

@Suite("Shell environment")
struct ShellEnvironmentTests {
    /// A fake login shell: `fake -l -i -c <script>` runs the script with a few variables set and logs each spawn.
    private func fakeShell(in dir: URL, body: String? = nil) throws -> URL {
        let file = dir.appendingPathComponent("fakeshell")
        let counter = dir.appendingPathComponent("spawns").path
        let text = body ?? "#!/bin/sh\necho x >> '\(counter)'\nexport ALPHA=one BETA=two\necho noise before\nexec /bin/sh -c \"$4\"\n"
        try text.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return file
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("shellenv-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func readsOnlyAskedNames() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let env = ShellEnvironment(shell: try fakeShell(in: dir).path, timeout: .seconds(5))
        let values = await env.values(["ALPHA", "MISSING", "bad name; rm -rf /"])
        #expect(values == ["ALPHA": "one"])
    }

    @Test func timeoutGivesEmpty() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let shell = try fakeShell(in: dir, body: "#!/bin/sh\nsleep 10\n")
        let env = ShellEnvironment(shell: shell.path, timeout: .milliseconds(500))
        let start = Date()
        #expect(await env.values(["ALPHA"]).isEmpty)
        #expect(Date().timeIntervalSince(start) < 5)
    }

    @Test func cachesPerName() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let env = ShellEnvironment(shell: try fakeShell(in: dir).path, timeout: .seconds(5))
        func spawns() throws -> Int {
            let text = try String(contentsOf: dir.appendingPathComponent("spawns"), encoding: .utf8)
            return text.split(separator: "\n").count
        }
        _ = await env.values(["ALPHA"])
        #expect(await env.values(["ALPHA"]) == ["ALPHA": "one"])
        #expect(try spawns() == 1)
        _ = await env.values(["ALPHA", "NOPE"]) // only the new name is asked
        #expect(try spawns() == 2)
        _ = await env.values(["ALPHA", "NOPE"]) // an unset name is remembered too
        #expect(try spawns() == 2)
    }

    @Test func concurrentCallersShareOneSpawn() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let env = ShellEnvironment(shell: try fakeShell(in: dir).path, timeout: .seconds(5))
        // Unstructured tasks: a hung caller can't be cancelled, so a regression must fail here, not stall the suite.
        let collector = Collector()
        for _ in 0 ..< 10 { Task { await collector.add(await env.values(["ALPHA"])) } }
        let deadline = Date().addingTimeInterval(8)
        while await collector.results.count < 10, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let results = await collector.results
        guard results.count == 10 else {
            Issue.record("only \(results.count) of 10 concurrent callers returned within 8 s")
            return
        }
        #expect(results.allSatisfy { $0 == ["ALPHA": "one"] })
        let spawns = try String(contentsOf: dir.appendingPathComponent("spawns"), encoding: .utf8)
        #expect(spawns.split(separator: "\n").count == 1)
    }

    @Test func answerSurvivesBackgroundChildHoldingStdout() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let shell = try fakeShell(in: dir, body: "#!/bin/sh\nexport ALPHA=one\n/bin/sh -c \"$4\"\nsleep 10\n")
        let env = ShellEnvironment(shell: shell.path, timeout: .seconds(5))
        let start = Date()
        #expect(await env.values(["ALPHA"]) == ["ALPHA": "one"])
        #expect(Date().timeIntervalSince(start) < 2)
    }

    @Test func emptyIsSetAndUnsetIsAbsent() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let shell = try fakeShell(in: dir, body: "#!/bin/sh\nexport EMPTY=\nexec /bin/sh -c \"$4\"\n")
        let env = ShellEnvironment(shell: shell.path, timeout: .seconds(5))
        #expect(await env.values(["EMPTY", "UNSET_ONE"]) == ["EMPTY": ""])
    }

    private actor Collector {
        var results: [[String: String]] = []
        func add(_ value: [String: String]) { results.append(value) }
    }
}
