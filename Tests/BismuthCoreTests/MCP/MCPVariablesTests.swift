import Foundation
import Testing
@testable import BismuthCore

@Suite("MCP variables")
struct MCPVariablesTests {
    private func stdio(_ command: String, args: [String] = [], env: [String: MCPValue] = [:], cwd: String? = nil) -> MCPTransport {
        .stdio(MCPStdio(command: command, arguments: args, environment: env, workingDirectory: cwd))
    }

    @Test func expandFillsAndDefaults() throws {
        let transport = stdio("${A}", args: ["${B:-x}", "pre-${A}-post"], env: ["K": .plain("${B:-y}"), "S": .secret(account: "${A}")], cwd: "${A}/w")
        let result = try MCPVariables.expand(transport, environment: ["A": "1"]).get()
        #expect(result == stdio("1", args: ["x", "pre-1-post"], env: ["K": .plain("y"), "S": .secret(account: "${A}")], cwd: "1/w"))
        let http = MCPTransport.http(MCPHTTP(url: "https://${A}.example/${B:-p}", headers: ["Authorization": .plain("Bearer ${A}")]))
        #expect(try MCPVariables.expand(http, environment: ["A": "1"]).get()
            == .http(MCPHTTP(url: "https://1.example/p", headers: ["Authorization": .plain("Bearer 1")])))
    }

    @Test func unsetWithoutDefaultFails() {
        let result = MCPVariables.expand(stdio("run", args: ["${TOKEN}"]), environment: [:])
        #expect(result == .failure(MCPFoundProblem(message: "Needs TOKEN set in your shell")))
    }

    @Test func literalDollarTextKept() throws {
        let transport = stdio("echo", args: ["$5 off", "$HOME", "${1x}", "${A", "${A:-x", "${}"])
        #expect(try MCPVariables.expand(transport, environment: ["A": "1", "HOME": "h"]).get() == transport)
        #expect(MCPVariables.names(in: transport).isEmpty)
    }

    @Test func namesFindsEveryPlainReference() {
        let http = MCPTransport.http(MCPHTTP(url: "https://${H}/x", headers: ["A": .plain("${T:-d}"), "B": .secret(account: "${S}")]))
        #expect(MCPVariables.names(in: http) == ["H", "T"])
        let transport = stdio("${C}", args: ["${D}"], env: ["E": .plain("${F}")], cwd: "${G}")
        #expect(MCPVariables.names(in: transport) == ["C", "D", "F", "G"])
    }

    private func candidate(_ transport: MCPTransport, problem: String? = nil) -> MCPFoundCandidate {
        MCPFoundCandidate(key: MCPFoundKey(app: .cursor, scope: .user, sourceName: "s"), transport: transport, file: "f", problem: problem)
    }
    private let home = URL(fileURLWithPath: "/Users/fake")

    @Test func claudeStyleUnchanged() {
        let c = candidate(stdio("${A}", args: ["${B:-x}", "$C", "{env:D}", "${env:E}"], env: ["K": .plain("${A}")]))
        #expect(MCPVariables.canonicalize(c, app: .claudeCode, home: home) == c)
    }

    @Test func geminiDollarName() {
        let c = candidate(stdio("run", args: ["$TOKEN", "a-$HOME_X/b", "${KEEP}", "$5"], env: ["K": .plain("$V")]))
        let out = MCPVariables.canonicalize(c, app: .gemini, home: home)
        #expect(out.transport == stdio("run", args: ["${TOKEN}", "a-${HOME_X}/b", "${KEEP}", "$5"], env: ["K": .plain("${V}")]))
        #expect(out.problem == nil)
    }

    @Test func openCodeEnvBrace() {
        let http = MCPTransport.http(MCPHTTP(url: "https://x/{env:H}", headers: ["A": .plain("Bearer {env:T}")]))
        let out = MCPVariables.canonicalize(candidate(http), app: .openCode, home: home)
        #expect(out.transport == .http(MCPHTTP(url: "https://x/${H}", headers: ["A": .plain("Bearer ${T}")])))
        let file = MCPVariables.canonicalize(candidate(stdio("run", args: ["{file:~/k}"])), app: .openCode, home: home)
        #expect(file.problem == "Needs a value only OpenCode knows")
    }

    @Test func envPrefixBecomesPlain() {
        for app in [MCPFoundApp.cursor, .vsCode, .windsurf, .devin] {
            let out = MCPVariables.canonicalize(candidate(stdio("${env:A}", args: ["${env:B}"])), app: app, home: home)
            #expect(out.transport == stdio("${A}", args: ["${B}"]))
        }
    }

    @Test func vsCodeInputIsProblem() {
        let c = candidate(stdio("run", args: ["${input:api-key}"]))
        #expect(MCPVariables.canonicalize(c, app: .vsCode, home: home).problem == "Needs a value VS Code asks for when it starts")
        #expect(MCPVariables.canonicalize(c, app: .vsCodeInsiders, home: home).problem == "Needs a value VS Code Insiders asks for when it starts")
        let kept = MCPVariables.canonicalize(candidate(c.transport, problem: "Earlier"), app: .vsCode, home: home)
        #expect(kept.problem == "Earlier")
    }

    @Test func cursorWorkspaceIsProblem() {
        let c = candidate(stdio("run", cwd: "${workspaceFolder}/x"))
        #expect(MCPVariables.canonicalize(c, app: .cursor, home: home).problem == "Needs a value only Cursor knows")
        let base = candidate(stdio("run", args: ["${workspaceFolderBasename}"]))
        #expect(MCPVariables.canonicalize(base, app: .vsCode, home: home).problem == "Needs a value only VS Code knows")
    }

    @Test func userHomeFilled() {
        let c = candidate(stdio("${userHome}/bin/run", args: ["${userHome}/x"], env: ["K": .plain("${userHome}"), "S": .secret(account: "a")], cwd: "${userHome}"))
        let out = MCPVariables.canonicalize(c, app: .claudeCode, home: home)
        #expect(out.transport == stdio("/Users/fake/bin/run", args: ["/Users/fake/x"], env: ["K": .plain("/Users/fake"), "S": .secret(account: "a")], cwd: "/Users/fake"))
    }

    @Test func emptyValueIsSetButDefaultStillApplies() throws {
        let t = stdio("run", args: ["[${A}]", "${A:-x}", "${B:-}"])
        #expect(try MCPVariables.expand(t, environment: ["A": ""]).get() == stdio("run", args: ["[]", "x", ""]))
        #expect(MCPVariables.expand(stdio("run", args: ["${A}"]), environment: [:])
            == .failure(MCPFoundProblem(message: "Needs A set in your shell")))
    }

    @Test func editorBuiltIns() {
        for app in [MCPFoundApp.cursor, .vsCode, .vsCodeInsiders] {
            let sep = MCPVariables.canonicalize(candidate(stdio("a${pathSeparator}b", args: ["x${/}y"])), app: app, home: home)
            #expect(sep.transport == stdio("a/b", args: ["x/y"]))
            #expect(sep.problem == nil)
            for ref in ["${cwd}", "${execPath}", "${fileWorkspaceFolder}", "${config:foo.bar}", "${command:x.y}"] {
                let out = MCPVariables.canonicalize(candidate(stdio("run", args: [ref])), app: app, home: home)
                #expect(out.problem == "Needs a value only \(app.displayName) knows")
            }
        }
    }

    // MARK: Make a copy fills

    @Test func copyFillsOneReferenceAtATime() {
        let t = stdio("run", args: ["--port", "${PORT:-8080}", "${SET}", "${UNSET}", "${workspaceFolder}/x", "${E:-d}"])
        let fill = MCPVariables.fillForCopy(t, shell: ["SET": "v", "E": ""])
        #expect(fill.transport == stdio("run", args: ["--port", "8080", "v", "${UNSET}", "${workspaceFolder}/x", "d"]))
        #expect(!fill.keptSecretReferences)
        // an unset reference with a default keeps its default part when it cannot be filled
        let kept = MCPVariables.fillForCopy(stdio("run", args: ["${TOKEN_X:-fallback}"]), shell: [:])
        #expect(kept.transport == stdio("run", args: ["${TOKEN_X:-fallback}"]))
    }

    @Test func copyKeepsKeyLookingReferencesInArgsAndUrl() {
        let fill = MCPVariables.fillForCopy(
            stdio("run", args: ["--header", "Authorization: Bearer ${TOKEN}", "${PORT}"]), shell: ["TOKEN": "s3", "PORT": "99"])
        #expect(fill.transport == stdio("run", args: ["--header", "Authorization: Bearer ${TOKEN}", "99"]))
        #expect(fill.keptSecretReferences)
        let web = MCPVariables.fillForCopy(.http(MCPHTTP(url: "https://h/x?api_key=${KEY}&p=${PORT}")), shell: ["KEY": "k", "PORT": "1"])
        #expect(web.transport == .http(MCPHTTP(url: "https://h/x?api_key=${KEY}&p=1")))
        #expect(web.keptSecretReferences)
    }

    @Test func copyMarksShellFilledEnvAndHeaderValues() {
        let fill = MCPVariables.fillForCopy(
            stdio("run", env: ["GH_PAT": .plain("${GH_PAT}"), "DATABASE_URL": .plain("${DB}"), "LITERAL": .plain("x"),
                               "GONE": .plain("${NOPE}"), "DEF": .plain("${NOPE2:-d}")]),
            shell: ["GH_PAT": "pat1", "DB": "postgres://u"])
        #expect(fill.secretEnvKeys == ["GH_PAT", "DATABASE_URL"])
        #expect(fill.transport == stdio("run", env: ["GH_PAT": .plain("pat1"), "DATABASE_URL": .plain("postgres://u"),
                                                     "LITERAL": .plain("x"), "GONE": .plain("${NOPE}"), "DEF": .plain("d")]))
        let http = MCPVariables.fillForCopy(.http(MCPHTTP(url: "https://h", headers: ["X-Org": .plain("${ORG}")])), shell: ["ORG": "o"])
        #expect(http.secretHeaderKeys == ["X-Org"])
    }
}
