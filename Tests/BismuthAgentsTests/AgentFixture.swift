import BismuthCore
import Foundation
@testable import BismuthAgents

/// A temp folder for one test, removed with the fixture. Its launcher's `PATH` is one folder, where `claude` and `codex`
/// are small wrappers around the built `BismuthFakeAgent`; its only other folder is the temp home's `.local/bin`, so a test
/// never finds a program installed on this Mac. The wrappers hand it the script and log paths, so the environment
/// the launcher gives a child stays exactly what it is in the app.
final class AgentFixture: Sendable {
    let root: URL, home: URL, data: URL, bin: URL
    let script: URL, log: URL
    let mcpList: URL, listLog: URL, loginStatus: URL, features: URL, claudeVersion: URL

    /// One start of the fake: what it was given.
    struct Start: Decodable {
        var arguments: [String]
        var environment: [String]
    }

    struct Missing: Error, CustomStringConvertible { var description: String }

    init() throws {
        var base = NSTemporaryDirectory()
        if let real = realpath(base, nil) { base = String(cString: real); free(real) }
        root = URL(fileURLWithPath: base).appendingPathComponent("agents-\(UUID().uuidString)", isDirectory: true)
        home = root.appendingPathComponent("home", isDirectory: true)
        data = root.appendingPathComponent("data", isDirectory: true)
        bin = root.appendingPathComponent("bin", isDirectory: true)
        script = root.appendingPathComponent("script.jsonl")
        log = root.appendingPathComponent("received.log")
        mcpList = root.appendingPathComponent("mcp-list.sh")
        listLog = root.appendingPathComponent("list.log")
        loginStatus = root.appendingPathComponent("login-status.sh")
        features = root.appendingPathComponent("features.sh")
        claudeVersion = root.appendingPathComponent("claude-version.sh")
        for folder in [home, data, bin] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let fake = try Self.fakePath()
        // `-u` drops what /bin/sh adds by itself.
        let wrapper = """
        #!/bin/sh
        exec /usr/bin/env -u PWD -u SHLVL -u _ BISMUTH_FAKE_SCRIPT='\(script.path)' BISMUTH_FAKE_LOG='\(log.path)' '\(fake)' "$@"
        """
        // `codex`'s one-shot commands run a small shell script each, so a test can say what they answer.
        let codex = wrapper.replacingOccurrences(of: "#!/bin/sh\n", with: """
        #!/bin/sh
        case "$*" in
          *"mcp list --json") printf '%s\\n' "$*" >> '\(listLog.path)'; . '\(mcpList.path)'; exit 0;;
          "login status") . '\(loginStatus.path)'; exit 0;;
          "features list") . '\(features.path)'; exit 0;;
        esac

        """)
        // And `claude --version`, which a check of the limits asks first.
        let claude = wrapper.replacingOccurrences(of: "#!/bin/sh\n", with: """
        #!/bin/sh
        case "$*" in
          "--version") . '\(claudeVersion.path)'; exit 0;;
        esac

        """)
        for (name, text) in [("claude", claude), ("codex", codex)] {
            let url = bin.appendingPathComponent(name)
            try Data(text.utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        try writeMCPList("echo '[]'")
        try writeFeatures(Self.knownFeatures)
        try Data("exit 0\n".utf8).write(to: loginStatus)
        try writeVersion("2.1.358 (Claude Code)")
    }

    /// Every feature Codex is asked about, and one it isn't.
    static let knownFeatures = CodexLimits.featuresOff + ["code_mode_host", "other_feature"]

    /// What `codex features list` prints: a name, a stage and whether it is on.
    func writeFeatures(_ names: [String], removed: Set<String> = []) throws {
        let lines = names.map { "\($0)  \(removed.contains($0) ? "removed" : "under development")  false\n" }.joined()
        try writeFeaturesShell("printf '%s' '\(lines)'")
    }

    func writeFeaturesShell(_ shell: String) throws { try Data((shell + "\n").utf8).write(to: features) }

    /// The shell lines `codex mcp list --json` runs.
    func writeMCPList(_ shell: String) throws { try Data((shell + "\n").utf8).write(to: mcpList) }

    /// What `claude --version` prints.
    func writeVersion(_ text: String) throws { try Data("echo '\(text)'\n".utf8).write(to: claudeVersion) }

    /// The arguments of every `codex mcp list --json`, one line per call.
    func listCalls() -> [String] { lines(listLog) }

    deinit { try? FileManager.default.removeItem(at: root) }

    var launcher: AgentLauncher {
        let path = bin.path
        return AgentLauncher(dataDirectory: data, home: home, loginPath: { path }, extraFolders: [localBin])
    }

    var localBin: String { home.path + "/.local/bin" }

    /// One JSON step per element; see `BismuthFakeAgent`.
    func writeScript(_ steps: [String]) throws {
        try Data((steps.joined(separator: "\n") + "\n").utf8).write(to: script)
    }

    /// Every line the fake has read, over all its starts.
    func received() -> [String] { lines(log) }

    func starts() -> [Start] {
        lines(URL(fileURLWithPath: log.path + ".args")).compactMap { try? JSONDecoder().decode(Start.self, from: Data($0.utf8)) }
    }

    private func lines(_ url: URL) -> [String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }

    static func fakePath() throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let url = root.appendingPathComponent(".build/debug/BismuthFakeAgent")
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            throw Missing(description: "BismuthFakeAgent not built: run `swift build --product BismuthFakeAgent`")
        }
        return url.path
    }
}
