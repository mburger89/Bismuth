@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// Drives the real `bismuth-engine` and a real model through a long read-only run that has to compact, using the app's own
/// turn loop. The fixture is 12 text files of about 5,000 characters, each holding one code word and a serial number the task
/// does not ask for, made at test time in a temp folder and deleted afterwards. Nothing touches the network. Gated by `BISMUTH_LIVE=1`; run one suite at a time:
/// `swift build -c release -Xswiftc -enable-testing --product bismuth-engine &&
///  BISMUTH_LIVE=1 swift test -c release -Xswiftc -enable-testing --filter LiveCompactionTests`.
/// `BISMUTH_ENGINE_PATH` overrides the engine. `BISMUTH_LIVE_SKIP` is a comma list of `nemotron`, `qwen36` to leave out;
/// Qwen3.6 (about 22 GB) runs only when `BISMUTH_LIVE_QWEN36=1` is also set.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_LIVE"] == "1"))
struct LiveCompactionTests {
    static let contextLength = 8_192
    static let words = ["cobaltfern", "tangerinemoth", "velvetanchor", "juniperlark", "opalharbor",
                        "saffronkite", "marblewren", "indigoquay", "thistleborne", "copperlynx", "violetmarsh", "pewterdune"]

    nonisolated private static func skipped(_ key: String) -> Bool {
        (ProcessInfo.processInfo.environment["BISMUTH_LIVE_SKIP"] ?? "").split(separator: ",").contains { $0 == key }
    }

    nonisolated private static var qwenWanted: Bool { ProcessInfo.processInfo.environment["BISMUTH_LIVE_QWEN36"] == "1" }

    private static func engineURL(filePath: String = #filePath) -> URL {
        if let path = ProcessInfo.processInfo.environment["BISMUTH_ENGINE_PATH"], !path.isEmpty { return URL(fileURLWithPath: path) }
        let root = URL(fileURLWithPath: filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for flavour in ["release", "debug"] {
            let url = root.appendingPathComponent(".build/\(flavour)/bismuth-engine")
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return root.appendingPathComponent(".build/release/bismuth-engine")
    }

    private struct Skip: Error, CustomStringConvertible { var description: String; init(_ d: String) { description = d } }

    /// The card as it was sent on the first step after a compaction appeared: the rendered `taskCard` param, and the
    /// card it was rendered from.
    private struct CardSample { var rendered: String?; var card: TaskCard }

    private struct Outcome {
        var seconds = 0.0
        var tools: [String] = []
        var finished = false
        var notices: [String] = []
        var compactions = 0
        var samples: [CardSample] = []
        var replies: [String] = []
        var finalAnswer = ""
        var listed = 0
        /// What the first request alone did, before the follow-up.
        var firstTools: [String] = []
        var firstAnswer = ""
        var firstCompactions = 0
        var serial = ""
    }

    @MainActor private struct Rig {
        let root: URL
        let folder: URL
        let app: AppModel
        let model: ModelEntry
        let serials: [String]

        func finish() async {
            await app.shutdown()
            try? FileManager.default.removeItem(at: root)
        }
    }

    /// One file: the code word near the top, then plain filler with no other code word, about 5,000 characters.
    private static func fileText(_ number: Int, word: String, serial: String) -> String {
        var text = "File \(number) of \(words.count). The code word in file \(number) is \(word).\n\n"
        let filler = "This paragraph is filler so the file is long. It says nothing about code words and can be skipped. "
        var paragraph = 0
        while text.count < 5_000 {
            paragraph += 1
            text += "Paragraph \(paragraph). " + String(repeating: filler, count: 3) + "\n"
            if paragraph == 3 { text += "Serial: \(serial)\n" }
        }
        return text
    }

    private func makeRig(modelMatch: String) async throws -> Rig {
        let root = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("bismuth-live-cmp-\(UUID().uuidString)", isDirectory: true)
        let folder = root.appendingPathComponent("notes", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let serials = Self.words.indices.map { _ in String(Int.random(in: 100_000...999_999)) }
        for (index, word) in Self.words.enumerated() {
            let name = String(format: "file-%02d.txt", index + 1)
            try Self.fileText(index + 1, word: word, serial: serials[index]).write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let tools = ToolRegistry(tools: [ReadFileTool(), ListDirectoryTool()])
        let home = FileManager.default.homeDirectoryForCurrentUser
        let catalog = ModelCatalog(roots: .standard(home: home), cacheFile: root.appendingPathComponent("catalog.json"))
        let app = AppModel(
            engine: EngineClient(executable: Self.engineURL()), catalog: catalog,
            chats: ChatStore(directory: root.appendingPathComponent("chats", isDirectory: true)),
            settings: SettingsStore(file: root.appendingPathComponent("settings.json")),
            budget: makeMemoryBudget(),
            permissions: PermissionsStore(file: root.appendingPathComponent("permissions.json"), home: root),
            tools: tools, dataDirectory: root.appendingPathComponent("data", isDirectory: true), toolHome: root)
        await app.refreshModels()
        guard let model = app.models.first(where: { $0.id.lowercased().contains(modelMatch) || $0.displayName.lowercased().contains(modelMatch) }),
              !model.isOffline else {
            await app.shutdown()
            try? FileManager.default.removeItem(at: root)
            throw Skip("model \(modelMatch) not found or offline")
        }
        var settings = app.modelSettings(for: model)
        settings.contextLength = Self.contextLength
        app.updateSettings(settings, for: model)
        return Rig(root: root, folder: folder, app: app, model: model, serials: serials)
    }

    private func toolNames(_ session: ChatSession) -> [String] {
        session.log.blocks.compactMap { if case .tool(_, let record) = $0 { record.call.name } else { nil } }
    }

    /// Sends `text` and waits for the run to end, sampling the card each time a new compaction block appears.
    private func run(_ session: ChatSession, _ text: String, into outcome: inout Outcome, timeout: Duration = .seconds(1_500)) async {
        let started = ContinuousClock.now
        var seen = outcome.compactions
        session.send(text)
        _ = await waitUntil(timeout: timeout) {
            let count = session.log.blocks.filter { if case .compaction = $0 { true } else { false } }.count
            while seen < count {
                seen += 1
                outcome.samples.append(CardSample(
                    rendered: session.liveCardText(contextLength: Self.contextLength),
                    card: session.cardState.current))
            }
            return !session.isGenerating
        }
        if session.isGenerating { await session.stopAndWait() }
        outcome.finished = !session.isGenerating
        let elapsed = ContinuousClock.now - started
        outcome.seconds += Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        outcome.compactions = session.log.blocks.filter { if case .compaction = $0 { true } else { false } }.count
        outcome.tools = toolNames(session)
        outcome.notices = session.log.blocks.compactMap { if case .notice(_, _, let t) = $0 { t } else { nil } }
        // Nemotron ends each tool call with a whitespace-only block; the answer is the last block with words in it.
        outcome.replies = session.log.blocks.compactMap {
            if case .assistantText(_, let t, _) = $0, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { t } else { nil }
        }
        outcome.finalAnswer = outcome.replies.last ?? ""
    }

    private func report(_ label: String, attempt: Int, _ o: Outcome) {
        print("LIVE_CMP \(label) attempt \(attempt) took \(String(format: "%.1f", o.seconds)) s, \(o.compactions) compactions, finished=\(o.finished)")
        print("LIVE_CMP   serial asked for: \(o.serial)")
        print("LIVE_CMP   first request: \(o.firstCompactions) compactions, \(o.listed)/\(Self.words.count) code words in its answer")
        print("LIVE_CMP   model wrote a plan: \(o.samples.contains { !$0.card.plan.isEmpty }), task_update calls: \(o.firstTools.filter { $0 == "task_update" }.count)")
        print("LIVE_CMP   first request calls: \(o.firstTools.joined(separator: ","))")
        print("LIVE_CMP   first request answer: \(o.firstAnswer.prefix(300).replacingOccurrences(of: "\n", with: " | "))")
        print("LIVE_CMP   follow-up path: recall=\(o.tools.contains("recall")), read_file calls=\(o.tools.filter { $0 == "read_file" }.count)")
        print("LIVE_CMP   follow-up calls: \(o.tools.joined(separator: ","))")
        for (index, sample) in o.samples.enumerated() {
            print("LIVE_CMP   card after compaction \(index + 1): goal=\(sample.card.goal?.text ?? "none") by=\(sample.card.goal?.by.rawValue ?? "-") open=\(sample.card.plan.filter { $0.status != .done }.count)/\(sample.card.plan.count)")
        }
        for notice in o.notices { print("LIVE_CMP   notice: \(notice)") }
        print("LIVE_CMP   answer: \(o.finalAnswer.prefix(400).replacingOccurrences(of: "\n", with: " | "))")
    }

    /// Whether a reply opens by answering the task card instead of the user.
    nonisolated static func acknowledgesCard(_ reply: String) -> Bool {
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let openers = ["task card", "[task card", "the task card", "thanks", "thank you", "got it", "understood", "noted",
                       "i see the task", "i've noted", "i have noted", "acknowledged"]
        return openers.contains { text.hasPrefix($0) }
    }

    /// The whole run: ask, compact, follow up. Both live tests read what this returns.
    private func researchRun(modelMatch: String, followUp: Bool) async throws -> Outcome {
        let rig = try await makeRig(modelMatch: modelMatch)
        var outcome = Outcome()
        do {
            await rig.app.select(model: rig.model)
            #expect(rig.app.loadedModelID == rig.model.id, "the model should be loaded")
            outcome.serial = rig.serials[0]
            rig.app.newChat()
            let session = try #require(rig.app.current)
            session.permissionLevel = .trusted
            await run(session, "Read every file in \(rig.folder.path) and list each file's code word.", into: &outcome)
            outcome.listed = Self.words.filter { outcome.finalAnswer.lowercased().contains($0) }.count
            outcome.firstTools = outcome.tools
            outcome.firstAnswer = outcome.finalAnswer
            outcome.firstCompactions = outcome.compactions
            if followUp, outcome.finished {
                let before = outcome.tools.count
                await run(session, "What is the serial number in file 1?", into: &outcome)
                outcome.tools = Array(outcome.tools[before...])
            }
        } catch {
            await rig.finish()
            throw error
        }
        await rig.finish()
        return outcome
    }

    private func attempts(label: String, modelMatch: String, followUp: Bool, passes: (Outcome) -> Bool) async throws {
        var passedOn: Int?
        for attempt in 1...2 where passedOn == nil {
            let outcome = try await researchRun(modelMatch: modelMatch, followUp: followUp)
            report(label, attempt: attempt, outcome)
            if passes(outcome) { passedOn = attempt }
        }
        print("LIVE_CMP \(label) passedOnAttempt=\(passedOn.map(String.init) ?? "none")")
        #expect(passedOn != nil, "\(label) did not pass in 2 attempts")
    }

    private func researchPasses(_ o: Outcome) -> Bool {
        guard o.finished, o.firstCompactions >= 2, !o.notices.contains(where: { $0.hasPrefix("This step doesn't fit") }) else { return false }
        // The goal is on the card after every compaction (the app sets it from the request). The plan, once written, stays; how many code words the answer lists is reported, not gated.
        guard o.samples.count >= 2, o.samples.allSatisfy({ sample in
            sample.card.goal != nil && sample.rendered?.contains("Goal") == true
        }) else { return false }
        // Once the model has written a plan it stays on the card; open items are not required.
        if let first = o.samples.firstIndex(where: { !$0.card.plan.isEmpty }),
           o.samples[first...].contains(where: { $0.card.plan.isEmpty }) { return false }
        // The serial may come from the summary, `recall` or a re-read; which one is reported.
        return o.finalAnswer.contains(o.serial)
    }

    private func notAnswered(_ o: Outcome) -> Bool {
        o.finished && o.compactions >= 1 && !o.replies.contains { Self.acknowledgesCard($0) }
    }

    @Test(.enabled(if: !LiveCompactionTests.skipped("nemotron")))
    func liveResearchRunCompactsAndRecalls() async throws {
        try await attempts(label: "nemotron-4b research", modelMatch: "nemotron-3-nano-4b", followUp: true, passes: researchPasses)
    }

    @Test(.enabled(if: !LiveCompactionTests.skipped("nemotron")))
    func liveCardNotAnswered() async throws {
        try await attempts(label: "nemotron-4b card", modelMatch: "nemotron-3-nano-4b", followUp: false, passes: notAnswered)
    }

    @Test(.enabled(if: !LiveCompactionTests.skipped("qwen36") && LiveCompactionTests.qwenWanted))
    func liveQwen36Compaction() async throws {
        try await attempts(label: "qwen3.6-35b research", modelMatch: "qwen3.6-35b", followUp: true, passes: researchPasses)
    }
}
