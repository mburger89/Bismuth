@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

private func callText(_ name: String, _ arguments: [String: Any] = [:]) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: ["name": name, "arguments": arguments])) ?? Data()
    return "<tool_call>\n\(String(decoding: data, as: UTF8.self))\n</tool_call>"
}

/// A tool only a model that can see should be offered.
private final class VisionOnlyTool: BismuthTool, @unchecked Sendable {
    let spec = ToolSpec(name: "web_look", description: "look", parameters: .object(["type": .string("object")]),
                        isReadOnly: true, group: .web, needsVision: true)
    private let lock = NSLock()
    private var count = 0
    var calls: Int { lock.withLock { count } }
    func run(_ call: ToolCall, context: ToolContext) async throws -> ToolOutput {
        lock.withLock { count += 1 }
        return ToolOutput(text: "saw it")
    }
}

extension ProcessSuites {
    /// `find_tools`, the catalogue and the direct shortcut in real chat turns. Build the fake first:
    /// `swift build --product BismuthFakeMCP`.
    @MainActor
    @Suite(.serialized) struct FindToolsTurnTests {
        @MainActor private struct Rig {
            let f: AppFixture
            let session: ChatSession
            let params: URL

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

        private func rig(tools: Int = 100, safe: Set<String> = ["add", "echo"], replies: [[String]], alwaysLookUp: Bool = false,
                         delayMs: Int = 1, extraTools: [any BismuthTool] = [], fakeArguments: [String] = []) async throws -> Rig {
            let folder = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("bismuth-find-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let record = folder.appendingPathComponent("params.jsonl")
            let shell = StubTool(name: "run_shell", group: .shell, readOnly: false)
            let f = try AppFixture(script: ["replies": replies, "delayMs": delayMs, "recordParamsTo": record.path],
                                   tools: ToolRegistry(tools: [shell] + extraTools))
            do {
                let fake = try MCPServerManagerTests.fakePath()
                let config = MCPServerConfig(name: "fake", transport: .stdio(MCPStdio(command: fake,
                                                                                      arguments: ["--tools", "\(tools)"] + fakeArguments)),
                                             outsideContent: true, sandbox: MCPSandbox(unsandboxed: true), safeTools: safe)
                await f.app.refreshModels()
                await f.app.select(model: try f.model(AppFixture.small))
                var settings = await f.permissions.settings
                settings.rules = ["run_shell": .always]
                try await f.permissions.update(settings)
                await f.app.reloadPermissions()
                f.app.mcp.apply(MCPSettings(alwaysLookUp: alwaysLookUp, servers: [config]), scopes: settings.scopes)
                guard await waitUntil({ f.app.mcp.tools().count >= tools }) else { throw Timeout() }
                let session = try #require(f.app.current)
                session.permissionLevel = .trusted
                return Rig(f: f, session: session, params: record)
            } catch {
                await f.tearDown()
                try? FileManager.default.removeItem(at: folder)
                throw error
            }
        }

        struct Timeout: Error {}

        @Test func lookupThenCall() async throws {
            let r = try await rig(replies: [[callText("find_tools", ["query": "add two numbers"])],
                                            [callText("add", ["a": 1, "b": 2])], ["three"]])
            defer { await r.finish() }
            await r.f.send("go")
            #expect(r.records.map(\.status) == [.done, .done])
            let found = try #require(r.records[0].result)
            #expect(found.hasPrefix("add (fake): Adds two numbers\n  parameters: "))
            #expect(r.records[1].result == "3")
            #expect(r.records[1].origin?.server == "fake")
            #expect(r.records[0].origin == nil)
            for params in r.sent {
                #expect(params.tools?.map(\.name) == ["run_shell", "find_tools", "task_update"])
            }
            #expect(r.sent.count == 3)
        }

        @Test func unfoundButRealNameRuns() async throws {
            let r = try await rig(safe: [], replies: [[callText("tool_42", ["number": 1])], ["done"]])
            defer { await r.finish() }
            r.session.send("go")
            #expect(await waitUntil { r.records.first?.status == .awaitingApproval })
            r.session.approve(r.toolIDs[0], always: false)
            #expect(await waitUntil { !r.session.isGenerating })
            #expect(r.records.first?.status == .done)
            #expect(r.records.first?.origin?.tool == "tool_42")
            // The grammar lets the model name any switched-on tool; the offered list stays short.
            let first = try #require(r.sent.first)
            #expect(first.grammarToolNames?.count == 100 && first.grammarToolNames?.contains("tool_42") == true)
            #expect(first.tools?.count == 3)
        }

        @Test func unknownNameSuggests() async throws {
            let r = try await rig(replies: [[callText("search_issue", [:])], ["done"]])
            defer { await r.finish() }
            await r.f.send("go")
            let result = try #require(r.records.first?.result)
            #expect(r.records.first?.status == .failed)
            #expect(result.hasPrefix(ChatLog.noSuchToolPrefix + "search_issue. Closest matches: search_issues"), "\(result)")
            #expect(result.hasSuffix("."))
        }

        @Test func noMatchLine() async throws {
            let r = try await rig(replies: [[callText("find_tools", ["query": "zzzz qqqq"])], ["done"]])
            defer { await r.finish() }
            await r.f.send("go")
            #expect(r.records.first?.result == "No tools matched \"zzzz qqqq\". Servers: fake.")
            #expect(r.records.first?.status == .done)
        }

        @Test func missingQueryFails() async throws {
            let r = try await rig(replies: [[callText("find_tools", [:])], ["done"]])
            defer { await r.finish() }
            await r.f.send("go")
            #expect(r.records.first?.status == .failed)
        }

        @Test func modeHeldForRun() async throws {
            let r = try await rig(replies: [[callText("find_tools", ["query": "issue"])], ["done"], ["again"]], delayMs: 40)
            defer { await r.finish() }
            r.session.send("go")
            #expect(await waitUntil { r.records.count == 1 })
            // A second server comes on mid-run.
            let fake = try MCPServerManagerTests.fakePath()
            var settings = r.f.app.mcp.currentSettings
            settings.servers.append(MCPServerConfig(name: "extra", transport: .stdio(MCPStdio(command: fake, arguments: ["--tools", "3"])),
                                                    outsideContent: true, sandbox: MCPSandbox(unsandboxed: true)))
            r.f.app.mcp.apply(settings, scopes: await r.f.permissions.settings.scopes)
            #expect(await waitUntil { !r.session.isGenerating })
            #expect(await waitUntil { r.f.app.mcp.tools().count >= 103 })
            let firstRun = r.sent
            #expect(firstRun.count == 2)
            #expect(firstRun.allSatisfy { $0.tools?.map(\.name) == ["run_shell", "find_tools", "task_update"] })
            #expect(firstRun.allSatisfy { $0.grammarToolNames?.count == 100 })
            #expect(firstRun.allSatisfy { !($0.messages.first?.content ?? "").contains("- extra:") })
            await r.f.send("next")
            let last = try #require(r.sent.last)
            #expect(last.grammarToolNames?.count == 103)
            #expect(last.messages.first?.content.contains("- extra:") == true)
        }

        @Test func smallSetStaysDirect() async throws {
            let r = try await rig(tools: 3, replies: [["hi"]])
            defer { await r.finish() }
            await r.f.send("go")
            let params = try #require(r.sent.first)
            #expect(params.tools?.map(\.name) == ["run_shell", "echo", "add", "picture", "task_update"])
            #expect(params.grammarToolNames == nil)
            #expect(params.messages.first?.role != "system")
        }

        @Test func alwaysLookUpForcesLookupForASmallSet() async throws {
            let r = try await rig(tools: 3, replies: [["hi"]], alwaysLookUp: true)
            defer { await r.finish() }
            await r.f.send("go")
            let params = try #require(r.sent.first)
            #expect(params.tools?.map(\.name) == ["run_shell", "find_tools", "task_update"])
            #expect(params.messages.first?.content.contains("- fake: ") == true)
        }

        @Test func catalogueInSystemPrompt() async throws {
            let r = try await rig(replies: [["hi"]])
            defer { await r.finish() }
            await r.f.send("go")
            let system = try #require(r.sent.first?.messages.first)
            #expect(system.role == "system")
            #expect(system.content.contains(MCPCatalogue.header))
            #expect(system.content.contains("- fake: A fake server for tests. (100 tools)"), "\(system.content)")
        }

        @Test func catalogueIsMarkedAsPlainText() async throws {
            let lookup = try await rig(replies: [["hi"]])
            defer { await lookup.finish() }
            await lookup.f.send("go")
            let system = try #require(lookup.sent.first?.messages.first)
            let start = try #require(system.plainTextFrom)
            #expect(system.content.utf8.dropFirst(start).starts(with: MCPCatalogue.header.utf8))
            // Behind the user's own prompt it begins after that text and the blank line.
            let session = lookup.session
            session.currentOffer = session.makeOffer(app: lookup.f.app, settings: await lookup.f.permissions.settings, level: .trusted)
            #expect(session.catalogueStart(in: session.effectiveSystemPrompt("Be brief, é.")) == "Be brief, é.\n\n".utf8.count)
            session.currentOffer = nil
            #expect(session.catalogueStart(in: "Be brief.") == nil)

            let direct = try await rig(tools: 3, replies: [["hi"]])
            defer { await direct.finish() }
            await direct.f.send("go")
            #expect(try #require(direct.sent.first).messages.allSatisfy { $0.plainTextFrom == nil })
        }

        @Test func toolsInUseOnCard() async throws {
            let r = try await rig(replies: [["hi"], ["ok"]])
            defer { await r.finish() }
            let add = ToolBlockRecord(call: ToolCall(id: "c1", name: "add", arguments: [:]), status: .done, result: "3",
                                      origin: ToolOrigin(server: "fake", tool: "add", outsideContent: true, unsandboxed: true))
            r.session.log = ChatLog(blocks: [.user(id: "u1", text: "start"), .tool(id: "k2", record: add)])
            r.session.log.appendCompaction(CompactionRecord(summary: "SUM", summarySkipped: false,
                                                            covered: [BlockRange(first: "u1", last: "k2")], clipped: [], coveredSteps: 1,
                                                            trigger: .auto, modelName: "m", at: Date(timeIntervalSince1970: 0)))
            await r.f.send("go on")
            let summary = try #require(r.sent.first?.messages.first { $0.content.hasPrefix("[Summary of earlier work") })
            #expect(summary.content.contains("Tools in use: add"))
            // The live card does not repeat what the summary already carries.
            #expect(r.sent.first?.taskCard?.contains("Tools in use") != true)
        }

        @Test func liveCardNamesFoundTools() async throws {
            let r = try await rig(replies: [[callText("find_tools", ["query": "add two numbers"])], ["done"]])
            defer { await r.finish() }
            await r.f.send("go")
            let sent = r.sent
            #expect(sent[0].taskCard?.contains("Tools in use") != true)
            #expect(sent[1].taskCard?.contains("Tools in use: add") == true)
        }

        @Test func lookupDoesNotRunWhatWasNotOffered() async throws {
            let look = VisionOnlyTool()
            let r = try await rig(replies: [[callText("web_look", [:])], ["done"]], extraTools: [look])
            defer { await r.finish() }
            await r.f.send("go")
            #expect(look.calls == 0)
            #expect(r.records.first?.status == .failed)
            #expect(r.records.first?.result?.hasPrefix(ChatLog.noSuchToolPrefix + "web_look") == true)
        }

        @Test func catalogueCountsAsFixedTokensAndFingerprint() async throws {
            let r = try await rig(replies: [["hi"]])
            defer { await r.finish() }
            let session = r.session
            let app = r.f.app
            let permissions = await r.f.permissions.settings
            let model = try r.f.model(AppFixture.small)
            func measure() -> (tokens: Int, fingerprint: Int) {
                session.currentOffer = session.makeOffer(app: app, settings: permissions, level: .trusted)
                let tools = [FindTools.spec]
                let tokens = session.fixedPromptTokens(tools: tools, systemPrompt: "Be brief.", contextLength: 8_192)
                let toolsChars = PromptEstimate.toolsChars(tools)
                return (tokens, session.promptFingerprint(tools: tools, toolsChars: toolsChars, model: model))
            }
            let before = measure()
            #expect(session.currentOffer?.mode == .lookup)
            var settings = app.mcp.currentSettings
            settings.servers[0].note = "A much longer note about what this server is for and when to reach for it."
            app.mcp.apply(settings, scopes: permissions.scopes)
            let after = measure()
            #expect(after.tokens > before.tokens)
            #expect(after.fingerprint != before.fingerprint)
            session.currentOffer = nil
        }

        /// A tool switched off mid-run is gone from the next step, though the run holds its specs.
        @Test func toolSwitchedOffMidRunLeavesTheNextStep() async throws {
            let r = try await rig(tools: 3, safe: [], replies: [[callText("echo", ["text": "x"])], ["done"]])
            defer { await r.finish() }
            r.session.send("go")
            #expect(await waitUntil { r.records.first?.status == .awaitingApproval })
            var settings = r.f.app.mcp.currentSettings
            settings.servers[0].disabledTools = ["add"]
            r.f.app.mcp.apply(settings, scopes: await r.f.permissions.settings.scopes)
            r.session.approve(r.toolIDs[0], always: false)
            #expect(await waitUntil { !r.session.isGenerating })
            let sent = r.sent
            #expect(sent.count == 2)
            #expect(sent.first?.tools?.map(\.name) == ["run_shell", "echo", "add", "picture", "task_update"])
            #expect(sent.last?.tools?.map(\.name) == ["run_shell", "echo", "picture", "task_update"])
            #expect(r.session.currentOffer?.mcpNames.contains("add") != true)
        }

        /// The shortcut check for 500 tools with about 2 MB of schemas, once the registry's spec sizes are known. Gated on
        /// BISMUTH_PERF=1 like the other timing tests.
        @Test(.enabled(if: ProcessInfo.processInfo.environment["BISMUTH_PERF"] == "1")) func offerForABigListIsCheap() async throws {
            let r = try await rig(tools: 500, replies: [["hi"]], fakeArguments: ["--schema-bytes", "4000"])
            defer { await r.finish() }
            let app = r.f.app, session = r.session
            let permissions = await r.f.permissions.settings
            let specs = app.tools.specs.filter { $0.group == .mcp }
            #expect(specs.count == 500)
            #expect(PromptEstimate.toolsChars(specs) > 1_900_000)
            _ = session.makeOffer(app: app, settings: permissions, level: .trusted)   // measures the specs once
            let clock = ContinuousClock()
            var checks: [Duration] = [], offers: [Duration] = [], encodes: [Duration] = []
            for _ in 0..<9 {
                var start = clock.now
                _ = PromptEstimate.toolsTokens(specs: specs)   // what the check cost before: every spec encoded
                encodes.append(clock.now - start)
                start = clock.now
                let tokens = app.mcpToolsTokens(specs)
                _ = MCPOfferMode.choose(mcpSpecs: specs, toolsTokens: tokens, contextLength: app.imageContextLength, alwaysLookUp: false)
                checks.append(clock.now - start)
                start = clock.now
                _ = session.makeOffer(app: app, settings: permissions, level: .trusted)
                offers.append(clock.now - start)
            }
            let check = checks.sorted()[4], offer = offers.sorted()[4], encode = encodes.sorted()[4]
            print("PERF mcp.offer 500 tools ~2 MB: shortcut check median \(check) (encoding every spec: \(encode)); "
                  + "whole offer with the find_tools index median \(offer)")
            #expect(check <= .milliseconds(2), "the shortcut check took \(check)")
        }
    }
}
