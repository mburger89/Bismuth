import BismuthCore
import Foundation
import Testing
@testable import BismuthKit

extension ProcessSuites {
    /// `mcp.launch`: what six configured MCP servers add to the app's start, against none. The servers use the fake as their
    /// command, so any server that starts at launch shows up as a child process and fails the test. Gated on BISMUTH_PERF=1;
    /// appends one line to `Bench/results/perf-history.jsonl` (git-ignored). Build the fake first:
    /// `swift build --product BismuthFakeMCP`.
    @Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_PERF"] == "1")) @MainActor struct MCPLaunchPerfTests {
        nonisolated static let tag = "launch-perf"

        /// Fakes this test started that are still running (any parent: a launch must start none).
        nonisolated static func fakes() -> [Int32] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
            process.arguments = ["-f", "BismuthFakeMCP .*--tag \(tag)"]
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return [] }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { Int32($0) }
        }

        private func millis(_ body: () async -> Void) async -> Double {
            let clock = ContinuousClock()
            let start = clock.now
            await body()
            let parts = (clock.now - start).components
            return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
        }

        @Test func sixServersStartNothingAndCostNothing() async throws {
            let fake = try MCPServerManagerTests.fakePath()
            let reps = 9
            try await withFixture { fixture in
                let data = fixture.root.appendingPathComponent("data", isDirectory: true)
                let file = BismuthPaths.mcpFile(environment: ["BISMUTH_DATA_DIR": data.path])
                let servers = ["github", "files", "calendar", "mail", "notes", "browser"].map {
                    MCPServerConfig(name: $0, transport: .stdio(MCPStdio(command: fake, arguments: ["--tools", "100", "--tag", Self.tag])),
                                    sandbox: MCPSandbox(unsandboxed: true), timeoutSeconds: 30)
                }
                // Each server has a cached list of 100 tools, as after its first use.
                for server in servers {
                    let dir = data.appendingPathComponent("MCP/\(server.name)")
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let tools = (0..<100).map { MCPToolDescriptor(name: "tool_\($0)", description: "Does thing \($0) to records.",
                                                                  inputSchema: .object(["type": .string("object")])) }
                    try JSONEncoder().encode(MCPToolCache(instructions: "Tools for \(server.name).", tools: tools))
                        .write(to: dir.appendingPathComponent("tools.json"))
                }
                let with = MCPSettings(servers: servers), without = MCPSettings()
                @MainActor func launch(_ settings: MCPSettings) async throws -> Double {
                    try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
                    try JSONEncoder().encode(settings).write(to: file)
                    let model = fixture.relaunch()
                    let ms = await millis { await model.start() }
                    // Let a stray start show itself before the check.
                    try await Task.sleep(for: .milliseconds(100))
                    #expect(Self.fakes().isEmpty, "no MCP server may start at launch")
                    await model.shutdown()
                    return ms
                }
                _ = try await launch(with)
                var sixMs: [Double] = [], zeroMs: [Double] = []
                for rep in 0..<reps {
                    if rep % 2 == 0 {
                        sixMs.append(try await launch(with)); zeroMs.append(try await launch(without))
                    } else {
                        zeroMs.append(try await launch(without)); sixMs.append(try await launch(with))
                    }
                }
                let six = BenchFormat.stats(sixMs), zero = BenchFormat.stats(zeroMs)
                let diff = six.median - zero.median
                print(String(format: "PERF mcp.launch start with 6 servers median %.2f ms [%.2f, %.2f]; with 0 median %.2f ms [%.2f, %.2f]; diff %+.2f ms",
                             six.median, six.min, six.max, zero.median, zero.min, zero.max, diff))
                let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                let line = BenchFormat.historyLine(
                    date: String(ISO8601DateFormatter().string(from: Date()).prefix(10)), scenario: "mcp.launch", run: "mcp-t13",
                    bismuth: Self.sha(root), metalui: "n/a", load: nil,
                    metrics: [("startWith6ServersMs", six), ("startWith0ServersMs", zero), ("diffMs", BenchStats(median: diff, min: diff, max: diff))],
                    note: "debug test build, AppModel.start after a relaunch over the same stores, \(reps) interleaved reps; 6 servers = fake with --tools 100 and a cached list each; no child process may exist after start")
                let history = root.appendingPathComponent("Bench/results/perf-history.jsonl")
                try FileManager.default.createDirectory(at: history.deletingLastPathComponent(), withIntermediateDirectories: true)
                #expect(abs(diff) <= max(10, zero.max - zero.min), "six configured servers must not change the start beyond noise: \(diff) ms")
                if let existing = try? FileHandle(forWritingTo: history) {
                    defer { try? existing.close() }
                    try existing.seekToEnd()
                    try existing.write(contentsOf: Data((line + "\n").utf8))
                } else {
                    try Data((line + "\n").utf8).write(to: history)
                }
            }
        }

        private static func sha(_ root: URL) -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", root.path, "rev-parse", "--short", "HEAD"]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return "unknown" }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}
