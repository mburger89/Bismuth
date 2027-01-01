@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

private func callText(_ name: String, _ arguments: [String: Any] = [:]) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: ["name": name, "arguments": arguments])) ?? Data()
    return "<tool_call>\n\(String(decoding: data, as: UTF8.self))\n</tool_call>"
}

extension ProcessSuites {
    /// MCP tools in real chat turns: the fake engine scripts the model, a real `BismuthFakeMCP` is the server. Build the
    /// fake first: `swift build --product BismuthFakeMCP`.
    @MainActor
    @Suite(.serialized) struct MCPToolTurnTests {
        @MainActor private struct Rig {
            let f: AppFixture
            let session: ChatSession
            let params: URL
            let shell: StubTool

            var records: [ToolBlockRecord] {
                session.log.blocks.compactMap { if case .tool(_, let r) = $0 { r } else { nil } }
            }
            var toolIDs: [String] {
                session.log.blocks.compactMap { if case .tool(let id, _) = $0 { id } else { nil } }
            }
            var sent: [GenerateParams] {
                guard let text = try? String(contentsOf: params, encoding: .utf8) else { return [] }
                return text.split(separator: "\n").compactMap { try? JSONDecoder().decode(GenerateParams.self, from: Data($0.utf8)) }
            }
            func finish() async {
                await f.tearDown()
                try? FileManager.default.removeItem(at: params.deletingLastPathComponent())
            }
        }

        private func rig(flags: [String] = [], outsideContent: Bool = true, safe: Set<String> = ["echo"],
                         replies: [[String]], canSeeImages: Bool = false, rules: [String: ToolRule] = ["run_shell": .always],
                         level: PermissionLevel = .trusted, tools: Int = 3) async throws -> Rig {
            let folder = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("bismuth-mcpt-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let record = folder.appendingPathComponent("params.jsonl")
            let shell = StubTool(name: "run_shell", group: .shell, readOnly: false)
            let f = try AppFixture(script: ["replies": replies, "delayMs": 1, "recordParamsTo": record.path,
                                            "canSeeImages": canSeeImages],
                                   tools: ToolRegistry(tools: [shell]))
            do {
                let fake = try MCPServerManagerTests.fakePath()
                let config = MCPServerConfig(name: "fake", transport: .stdio(MCPStdio(command: fake, arguments: ["--tools", "\(tools)"] + flags)),
                                             outsideContent: outsideContent, sandbox: MCPSandbox(unsandboxed: true), safeTools: safe)
                await f.app.refreshModels()
                await f.app.select(model: try f.model(AppFixture.small))
                var settings = await f.permissions.settings
                settings.rules = rules
                try await f.permissions.update(settings)
                await f.app.reloadPermissions()
                f.app.mcp.apply(MCPSettings(servers: [config]), scopes: settings.scopes)
                guard await waitUntil({ f.app.mcp.tools().count >= min(tools, 3) }) else { throw Timeout() }
                let session = try #require(f.app.current)
                session.permissionLevel = level
                return Rig(f: f, session: session, params: record, shell: shell)
            } catch {
                await f.tearDown()
                try? FileManager.default.removeItem(at: folder)
                throw error
            }
        }

        struct Timeout: Error {}

        @Test func toolsJoinTheRegistryAndFollowSettings() async throws {
            let r = try await rig(replies: [["hi"]])
            defer { await r.finish() }
            #expect(r.f.app.tools.specs.map(\.name) == ["run_shell", "echo", "add", "picture"])
            let echo = try #require(r.f.app.tools.specs.first { $0.name == "echo" })
            #expect(echo.group == .mcp && echo.isReadOnly && echo.ruleKey == "mcp:fake/echo" && !echo.choosesTarget)
            #expect(r.f.app.tools.specs.first { $0.name == "add" }?.isReadOnly == false)
            var settings = r.f.app.mcp.currentSettings
            settings.servers[0].disabledTools = ["add"]
            r.f.app.mcp.apply(settings, scopes: await r.f.permissions.settings.scopes)
            #expect(r.f.app.tools.specs.map(\.name) == ["run_shell", "echo", "picture"])
            settings.enabled = false
            r.f.app.mcp.apply(settings, scopes: await r.f.permissions.settings.scopes)
            #expect(r.f.app.tools.specs.map(\.name) == ["run_shell"])
        }

        @Test func outsideContentTaints() async throws {
            let r = try await rig(replies: [[callText("echo", ["text": "hello"])], [callText("run_shell")], ["done"]])
            defer { await r.finish() }
            r.session.send("go")
            #expect(await waitUntil { r.records.count == 2 && r.records[1].status == .awaitingApproval })
            #expect(r.records[0].status == .done && r.records[0].result == "hello")
            #expect(r.records[0].origin == ToolOrigin(server: "fake", tool: "echo", outsideContent: true, unsandboxed: true))
            #expect(r.records[1].askReason == "Asking because this reply read outside content.")
            #expect(r.shell.calls.isEmpty)
            r.session.deny(r.toolIDs[1])
            #expect(await waitUntil { !r.session.isGenerating })
        }

        @Test func ownDataDoesNotTaint() async throws {
            let r = try await rig(outsideContent: false, replies: [[callText("echo", ["text": "hello"])], [callText("run_shell")], ["done"]])
            defer { await r.finish() }
            r.session.send("go")
            // No taint; the "always" shell rule asks once because the server's answer counts as local data.
            #expect(await waitUntil { r.records.count == 2 && r.records[1].status == .awaitingApproval })
            #expect(r.records[1].askReason == PermissionPolicy.shellReason)
            r.session.approve(r.toolIDs[1], always: false)
            #expect(await waitUntil { !r.session.isGenerating })
            #expect(r.records.map(\.status) == [.done, .done])
            #expect(r.shell.calls.count == 1)
        }

        @Test(arguments: [true, false]) func anOutsideServerAsksAfterALocalRead(always: Bool) async throws {
            // The first shell command reads nothing yet and runs; then the server's safe or "always" tool asks.
            let r = try await rig(safe: always ? [] : ["echo"],
                                  replies: [[callText("run_shell")], [callText("echo", ["text": "x"])], ["done"]],
                                  rules: always ? ["run_shell": .always, "mcp:fake/echo": .always] : ["run_shell": .always])
            defer { await r.finish() }
            r.session.send("go")
            #expect(await waitUntil { r.records.count == 2 && r.records[1].status == .awaitingApproval })
            #expect(r.records[1].askReason == PermissionPolicy.outsideServerReason)
            r.session.deny(r.toolIDs[1])
            #expect(await waitUntil { !r.session.isGenerating })
        }

        @Test func historySeedsTaint() async throws {
            for (outside, reason) in [(true, "Asking because this reply read outside content."), (false, PermissionPolicy.shellReason)] {
                let r = try await rig(replies: [[callText("run_shell")], ["done"]])
                let id = r.session.log.appendToolCall(ToolCall(id: "old", name: "renamed_since", arguments: [:]))
                r.session.log.updateTool(id) {
                    $0.status = .done
                    $0.result = "from an earlier chat"
                    $0.origin = ToolOrigin(server: "gone", tool: "x", outsideContent: outside, unsandboxed: false)
                }
                r.session.send("go")
                #expect(await waitUntil { r.records.count == 2 && r.records[1].status == .awaitingApproval })
                #expect(r.records[1].askReason == reason)
                r.session.deny(r.toolIDs[1])
                #expect(await waitUntil { !r.session.isGenerating })
                #expect(r.shell.calls.isEmpty)
                await r.finish()
            }
        }

        @Test func bigResultClipped() async throws {
            let r = try await rig(flags: ["--big-result", "echo"], replies: [[callText("echo", ["text": "x"])], ["done"]])
            defer { await r.finish() }
            await r.f.send("go")
            let budget = toolResultBudgetTokens(contextLength: r.f.app.loadedContextLength)
            let result = try #require(r.records.first?.result)
            #expect(r.records.first?.status == .done)
            #expect(result.count <= budget * 4 + 100)
            #expect(result.contains("characters from the end of the result"))
        }

        @Test func imageResultToVisionModel() async throws {
            let r = try await rig(replies: [[callText("picture")], ["I see a pixel."]], canSeeImages: true,
                                  rules: ["mcp:fake/picture": .always, "run_shell": .always])
            defer { await r.finish() }
            await r.f.send("look")
            let record = try #require(r.records.first)
            #expect(record.status == .done)
            #expect(record.result?.contains("A 1x1 pixel") == true)
            #expect(record.snapshotFile?.hasPrefix("mcp-") == true)
            let tool = try #require(r.sent.last?.messages.first { $0.role == "tool" })
            #expect(tool.imagePaths?.count == 1)
            if let path = tool.imagePaths?.first { #expect(FileManager.default.fileExists(atPath: path)) }
        }

        @Test func imageResultToTextOnlyModel() async throws {
            let r = try await rig(replies: [[callText("picture")], ["no image."]], canSeeImages: false,
                                  rules: ["mcp:fake/picture": .always])
            defer { await r.finish() }
            await r.f.send("look")
            let record = try #require(r.records.first)
            #expect(record.snapshotFile == nil)
            #expect(record.result?.contains("[image omitted: the model can't see images]") == true)
            #expect(record.result?.contains("A 1x1 pixel") == true)
            #expect(r.sent.last?.messages.first { $0.role == "tool" }?.imagePaths == nil)
        }

        @Test func errorResult() async throws {
            let r = try await rig(flags: ["--error", "echo"], replies: [[callText("echo", ["text": "x"])], ["done"]])
            defer { await r.finish() }
            await r.f.send("go")
            #expect(r.records.first?.status == .failed)
            #expect(r.records.first?.result?.contains("failed on purpose") == true)
        }

        @Test func serverFailureIsNamed() async throws {
            let r = try await rig(flags: ["--crash", "echo"], replies: [[callText("echo", ["text": "x"])], ["done"]])
            defer { await r.finish() }
            await r.f.send("go")
            #expect(r.records.first?.status == .failed)
            #expect(r.records.first?.result?.hasPrefix("The fake server isn't working: ") == true)
        }

        @Test func stoppedServerIsShownAsIs() async throws {
            let record = URL(fileURLWithPath: "/private" + NSTemporaryDirectory()).appendingPathComponent("bismuth-mcpt-\(UUID().uuidString).jsonl")
            defer { try? FileManager.default.removeItem(at: record) }
            let r = try await rig(flags: ["--hang", "echo", "--record", record.path],
                                  replies: [[callText("echo", ["text": "x"])], ["done"]])
            defer { await r.finish() }
            r.session.send("go")
            // "Running" comes before the call is sent: wait until the server has it, so the stop meets a call in
            // flight. Real processes and two replies lie between these steps, so the limits are wide.
            #expect(await waitUntil(timeout: .seconds(60)) { MCPServerManagerTests.recorded(record).contains("tools/call") })
            var settings = r.f.app.mcp.currentSettings
            settings.servers[0].enabled = false
            r.f.app.mcp.apply(settings, scopes: await r.f.permissions.settings.scopes)
            #expect(await waitUntil(timeout: .seconds(60)) { !r.session.isGenerating })
            #expect(r.records.first?.status == .failed)
            #expect(r.records.first?.result == "The fake server was turned off.")
        }

        @Test func allowAlwaysWritesTheToolRule() async throws {
            let r = try await rig(replies: [[callText("add", ["a": 1, "b": 2])], ["three"]], rules: [:], level: .askFirst)
            defer { await r.finish() }
            r.session.send("go")
            #expect(await waitUntil { r.records.first?.status == .awaitingApproval })
            r.session.approve(r.toolIDs[0], always: true)
            #expect(await waitUntil { !r.session.isGenerating })
            #expect(r.records.first?.result == "3")
            #expect(await r.f.permissions.settings.rules["mcp:fake/add"] == .always)
            #expect(await r.f.permissions.settings.rules["add"] == nil)
        }

        @Test func rebuildingFiveHundredToolsIsCheap() async throws {
            let r = try await rig(replies: [["hi"]])
            defer { await r.finish() }
            let server = UUID()
            let handles = (0..<500).map {
                MCPToolHandle(serverID: server, server: "big", descriptor: MCPToolDescriptor(
                    name: "tool_\($0)", description: "d", inputSchema: .object(["type": .string("object")])),
                              outsideContent: true, unsandboxed: false, safe: false)
            }
            let builtins = ToolRegistry(tools: [r.shell])
            let clock = ContinuousClock()
            var best = Duration.seconds(10)
            for _ in 0..<5 {
                let elapsed = clock.measure {
                    let tools = MCPTool.tools(handles, reserved: ["run_shell"], manager: r.f.app.mcp, snapshots: nil,
                                              canSeeImages: { false })
                    _ = builtins.adding(tools)
                }
                best = min(best, elapsed)
            }
            #expect(best < .milliseconds(50))
        }
    }
}
