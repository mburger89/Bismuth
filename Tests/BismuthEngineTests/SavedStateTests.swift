import BismuthCore
import Foundation
import Testing
import llama
@testable import BismuthEngine

/// A saved state's bytes through the store and back, on made-up blobs; and the other parts of saving that need no model.
struct SavedStateTests {
    /// One layer, K rows of 3 bytes and V rows of 5.
    private static let layout = SeqState.Layout(ext: false, rotationsK: 0, rotationsV: 1,
                                                keys: [.init(type: 1, rowSize: 3)], values: [.init(type: 8, rowSize: 5)])

    /// The cells of `positions` in that order, as a state.
    @Test func theFreeSpaceIsReadAnewEachTime() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-free-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let before = EngineState.freeSpace(of: folder)
        try Data(repeating: 1, count: 64 << 20).write(to: folder.appendingPathComponent("big"))
        // A value kept from the first call would be the same to the byte; the write, or anything else on this Mac, moves it.
        #expect(EngineState.freeSpace(of: folder) != before)
        #expect(EngineState.freeSpace(of: folder.appendingPathComponent("not/there")) > 0)
    }

    @Test func theFreeSpaceOfAnEmptyPathReturns() throws {
        #expect(EngineState.freeSpace(of: try #require(URL(string: "data:"))) >= 0)
        #expect(EngineState.freeSpace(of: URL(fileURLWithPath: "")) >= 0)
    }

    /// MTP brings rows, DFlash 2 its whole cache.
    @Test func aPointWithoutItsDraftersPartIsNotSaved() {
        func keeps(drafting: Bool = true, marked: Bool = true, rows: Bool = false, whole: Bool = false) -> Bool {
            LlamaGeneration.keepsGuessing(drafting: drafting, marked: marked, rows: rows, whole: whole)
        }
        #expect(!keeps())
        #expect(keeps(rows: true))
        #expect(keeps(whole: true))
        // The drafter could not follow these at all, or there is none.
        #expect(keeps(marked: false))
        #expect(keeps(drafting: false))
    }

    /// What the process is charged for, as Activity Monitor shows it.
    private static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }

    /// Each turn's copies are a little larger than the last one's, which is what malloc can't reuse. Nine rounds of 40 to
    /// 100 MB a state: kept blocks come to many hundreds of MB. The footprint is the whole process's, so what other tests
    /// hold counts too: theirs goes again, and the check gives it time to.
    @Test func savingAndRestoringGivesItsMemoryBack() throws {
        let folder = try Folder()
        defer { folder.remove() }
        let store = SavedChatStore(folder: folder.url.appendingPathComponent("large"), limitBytes: 1 << 31,
                                   freeDisk: { 20_000_000_000 })
        let chat = UUID()
        let wide = SeqState.Layout(ext: false, rotationsK: 0, rotationsV: 1,
                                   keys: [.init(type: 1, rowSize: 10_000)], values: [.init(type: 8, rowSize: 10_000)])
        /// The state of `cells` positions, made as the engine's buffers are.
        func state(_ cells: Int, fixed: Int) throws -> SeqState {
            let cut = try Pages.data(cells * 20_012) { out in
                memset(out.baseAddress!, 1, out.count)
                for cell in 0..<cells {
                    for (i, value) in [Int32(cell), 1, 0].enumerated() {
                        out.storeBytes(of: value, toByteOffset: cell * 12 + i * 4, as: Int32.self)
                    }
                }
            }
            let rest = try Pages.data(fixed) { memset($0.baseAddress!, 2, $0.count) }
            return try SeqState(SeqState.join(layout: wide, cuts: [cut], fixed: rest), fixedBytes: fixed)
        }
        func round(_ number: Int) throws {
            let cells = 2_100 + number * 400
            // Other tokens each round, so that every piece is cut and written.
            let items = (0..<cells).map { SavedItem.token(Int32(number * 100_000 + $0)) }
            let model = try state(cells, fixed: cells * 4_000)
            let drafter = try state(cells, fixed: 1_000_000)
            let save = try SavedState.pendingSave(items: items, positions: cells, key: folder.key, model: model,
                                                  fixed: Data(count: 0), draft: .cut(drafter, fixed: Data([1])), hidden: [1])
            try store.save(save, chat: chat, key: folder.key)
            let found = try #require(store.find(items + [.token(0)], chat: chat, key: folder.key))
            let joined = try SavedState.joined(found, windowed: false)
            #expect(joined.model.count > cells * 20_000 && joined.drafter != nil)
        }
        try autoreleasepool { try round(0) }
        let before = Self.footprint()
        for number in 1...8 { try autoreleasepool { try round(number) } }
        var grown = Self.footprint() - before
        // What other tests of this process hold just now goes again; kept blocks stay.
        let deadline = ContinuousClock.now + .seconds(20)
        while grown >= 200_000_000, ContinuousClock.now < deadline {
            Thread.sleep(forTimeInterval: 0.1)
            grown = min(grown, Self.footprint() - before)
        }
        #expect(before > 0 && grown < 200_000_000, "grew by \(grown / 1_000_000) MB")
    }

    private static func blob(_ positions: Range<Int>, seed: Int = 0, fixed: Data) throws -> Data {
        var cut = Data()
        for position in positions {
            for value in [Int32(position), 1, 0] { withUnsafeBytes(of: value.littleEndian) { cut.append(contentsOf: $0) } }
        }
        for size in [3, 5] {
            for position in positions { cut.append(contentsOf: (0..<size).map { UInt8(truncatingIfNeeded: position &* 5 &+ $0 &+ seed) }) }
        }
        return try SeqState.join(layout: layout, cuts: [cut], fixed: fixed)
    }

    private struct Folder {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-saved-\(UUID().uuidString)")
        let store: SavedChatStore
        let key: SaveKey

        init() throws {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let model = url.appendingPathComponent("model")
            try Data([1]).write(to: model)
            store = SavedChatStore(folder: url.appendingPathComponent("saved"), limitBytes: 10_000_000,
                                   freeDisk: { 20_000_000_000 })
            key = try SaveKey.make(model: model, kvCache: .q8_0, build: "b", drafter: nil, projector: nil, contextLength: nil)
        }

        func remove() { try? FileManager.default.removeItem(at: url) }
    }

    private static let items = (0..<1100).map { SavedItem.token(Int32($0)) }
    private static let fixed = Data((0..<40).map { UInt8($0) })
    private static let drafterFixed = Data([9, 9, 9])

    /// Saves the point at the end of `items` of a state that has gone on past it, and reads it back.
    private func roundTrip(_ folder: Folder, fixed: Data, draft: SavedState.Draft, chat: UUID) throws -> FoundSave {
        let model = try SeqState(Self.blob(0..<1300, fixed: Data([1])), fixedBytes: 1)
        let save = try SavedState.pendingSave(items: Self.items, positions: 1100, key: folder.key, model: model, fixed: fixed,
                                              draft: draft, hidden: [1, 2])
        #expect(save.ranges == [0..<512, 512..<1024])
        try folder.store.save(save, chat: chat, key: folder.key)
        return try #require(folder.store.find(Self.items + [.token(0)], chat: chat, key: folder.key))
    }

    @Test(arguments: [false, true]) func aPointComesBackAsTheStateThatEndedThere(drafterHasAFixedPart: Bool) throws {
        let folder = try Folder()
        defer { folder.remove() }
        let part = drafterHasAFixedPart ? Self.drafterFixed : Data()
        let drafter = try SeqState(Self.blob(0..<1300, seed: 3, fixed: part), fixedBytes: part.count)
        let found = try roundTrip(folder, fixed: Self.fixed, draft: .cut(drafter, fixed: part), chat: UUID())
        #expect(found.point.drafterState == [1, 2])
        let joined = try SavedState.joined(found, windowed: false)
        #expect(joined.model == (try Self.blob(0..<1100, fixed: Self.fixed)))
        #expect(joined.drafter == (try Self.blob(0..<1100, seed: 3, fixed: part)))
    }

    @Test func aWindowedDraftersCacheComesBackWhole() throws {
        let folder = try Folder()
        defer { folder.remove() }
        let cache = Data([5, 6, 7])
        let found = try roundTrip(folder, fixed: Self.fixed, draft: .whole(cache), chat: UUID())
        #expect(try SavedState.joined(found, windowed: true).drafter == cache)
    }

    @Test func aSaveWithoutADrafterPartRestoresTheModel() throws {
        let folder = try Folder()
        defer { folder.remove() }
        let found = try roundTrip(folder, fixed: Self.fixed, draft: .none, chat: UUID())
        #expect(try SavedState.joined(found, windowed: false).drafter == nil)
        #expect(try SavedState.joined(found, windowed: true).drafter == nil)
    }

    /// A model without a fixed part goes on from pieces alone, with the drafter's rows kept beside them.
    @Test(arguments: [0, 3]) func aRunOfPiecesRestoresWhatItCan(drafterFixed: Int) throws {
        let folder = try Folder()
        defer { folder.remove() }
        let part = Data(Self.drafterFixed.prefix(drafterFixed))
        let drafter = try SeqState(Self.blob(0..<1100, seed: 3, fixed: part), fixedBytes: part.count)
        _ = try roundTrip(folder, fixed: Data(), draft: .cut(drafter, fixed: part), chat: UUID())
        // Another chat with the same beginning.
        let found = try #require(folder.store.find(Self.items.prefix(1024) + [.token(-1)], chat: UUID(), key: folder.key))
        #expect(found.point.positions == 1024 && found.drafterTail == nil)
        let joined = try SavedState.joined(found, windowed: false)
        #expect(joined.model == (try Self.blob(0..<1024, fixed: Data())))
        // A part that only the point brings is missing.
        #expect((joined.drafter == nil) == (drafterFixed > 0))
    }

    @Test func anUnreadableLayoutIsRefused() throws {
        let folder = try Folder()
        defer { folder.remove() }
        var found = try roundTrip(folder, fixed: Self.fixed, draft: .none, chat: UUID())
        found.point.layout = Data([1])
        #expect(throws: SeqState.Problem.self) { try SavedState.joined(found, windowed: false) }
    }

    /// The layout reader and the save key name the build; an update of llama.cpp has to check both.
    @Test func theShippedBuildIsTheOneWhoseStateIsRead() throws {
        let package = URL(fileURLWithPath: #filePath).appendingPathComponent("../../../Package.swift").standardized
        #expect(try String(contentsOf: package, encoding: .utf8).contains("/download/b\(SeqState.supportedBuild)/"))
    }

    @Test func switchingOnCarriesWhereToKeepChats() throws {
        let folder = SavedChatsParams(folder: "/f", limitBytes: 5)
        let asked = SavingParams(on: true, savedChats: folder)
        #expect(try JSONDecoder().decode(SavingParams.self, from: JSONEncoder().encode(asked)) == asked)
        #expect(try JSONDecoder().decode(SavingParams.self, from: Data(#"{"on":true}"#.utf8)) == SavingParams(on: true))
        #expect(EngineState.storeToOpen(asked) == folder)
        #expect(EngineState.storeToOpen(SavingParams(on: false, savedChats: folder)) == nil)
    }

    @Test func theProbeReplacesTheFirstUserMessage() throws {
        let messages = [WireMessage(role: "system", content: "s"), WireMessage(role: "user", content: "# a", imagePaths: ["p"]),
                        WireMessage(role: "assistant", content: "b"), WireMessage(role: "user", content: "c")]
        let probe = try #require(LlamaGeneration.startProbe(messages))
        #expect(probe.map(\.content) == ["s", "%", "b", "c"])
        #expect(probe[1].imagePaths == nil)
        #expect(LlamaGeneration.startProbe([WireMessage(role: "user", content: "a")])?.first?.content == "#")
        #expect(LlamaGeneration.startProbe([messages[0]]) == nil)
    }

    @Test func aReadThatBeginsPastTheStartRendersNothingExtra() {
        var ends = StartEnds()
        let chat = UUID()
        let items = (0..<2000).map { PromptItem.token(llama_token($0)) }
        var renders = 0
        func cut(_ reused: Int, chat: UUID, shared: Int = 1500) -> Int? {
            ends.cut(chat: chat, items: items, reused: reused) {
                renders += 1
                return (0..<shared).map { llama_token($0) } + [-1]
            }
        }
        #expect(cut(0, chat: chat) == 1484 && renders == 1)
        // A follow-up, from memory or from disk.
        #expect(cut(1900, chat: chat) == nil && cut(1484, chat: chat) == nil && renders == 1)
        // Read from before it again, and another chat.
        #expect(cut(100, chat: chat) == 1484 && renders == 2)
        #expect(cut(1900, chat: UUID()) == nil && renders == 3)
        // Nothing in common: only a read from the very start looks again.
        let bare = UUID()
        #expect(cut(0, chat: bare, shared: 3) == nil && cut(50, chat: bare, shared: 3) == nil && renders == 4)
    }

    @Test func theStartEndsAHeaderBeforeTheTwoPromptsPart() {
        let items = (0..<2000).map { PromptItem.token(llama_token($0)) }
        let probe = (0..<1500).map { llama_token($0) } + [-1]
        #expect(LlamaGeneration.startEnd(items: items, probe: probe, reused: 0) == 1484)
        #expect(LlamaGeneration.startEnd(items: items, probe: probe, reused: 1483) == 1484)
        // The read begins past it, or it is under 1,000 tokens.
        #expect(LlamaGeneration.startEnd(items: items, probe: probe, reused: 1484) == nil)
        #expect(LlamaGeneration.startEnd(items: items, probe: Array(probe.prefix(1015)), reused: 0) == nil)
        #expect(LlamaGeneration.startEnd(items: items, probe: Array(probe.prefix(1016)), reused: 0) == 1000)
    }
}
