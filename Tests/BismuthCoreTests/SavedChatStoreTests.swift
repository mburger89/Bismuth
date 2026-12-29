import Foundation
import os
import Testing
@testable import BismuthCore

/// A temp folder with a model file, a clock that moves one second a reading, and small made-up pieces.
private final class Fixture: @unchecked Sendable {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-saved-\(UUID().uuidString)")
    var folder: URL { root.appendingPathComponent("SavedChats") }
    let key: SaveKey
    private let lock = NSLock()
    private var time = Date(timeIntervalSince1970: 1_000_000)
    private(set) var cuts = 0

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let model = root.appendingPathComponent("model.gguf")
        try Data([1]).write(to: model)
        key = try SaveKey.make(model: model, kvCache: .q8_0, build: "b", drafter: nil, projector: nil, contextLength: nil)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func now() -> Date { lock.withLock { time += 1; return time } }
    func wait(_ seconds: TimeInterval) { lock.withLock { time += seconds } }

    func store(_ folder: URL? = nil, limit: Int64 = 1 << 30, free: Int64 = 1 << 40,
               onStage: (@Sendable (SavedChatStore.Stage) -> Void)? = nil) -> SavedChatStore {
        SavedChatStore(folder: folder ?? self.folder, limitBytes: limit, freeDisk: { free }, now: { self.now() }, onStage: onStage)
    }

    func pending(_ items: [SavedItem], fixed: Int = 10, pieceBytes: Int = 100, drafter: Bool = true,
                 during: (@Sendable () -> Void)? = nil) -> PendingSave {
        let pieces = PieceHash.pieces(items, key: key)
        let positions = items.count
        let point = SavedPoint(itemsHash: PieceHash.prefix(items, positions: positions)!, positions: positions,
                               pieces: pieces.map(\.hash), layout: Data("layout".utf8), drafterState: [1.5, .nan])
        return PendingSave(point: point, ranges: pieces.map(\.positions), tail: Data(repeating: 7, count: 30),
                           fixed: Data(repeating: 8, count: fixed), drafterTail: drafter ? Data(repeating: 9, count: 5) : nil,
                           hasDrafterRows: drafter, cut: { range in
            self.lock.withLock { self.cuts += 1 }
            during?()
            return (Data(repeating: UInt8(range.lowerBound / 512), count: pieceBytes),
                    drafter ? Data(repeating: 3, count: 20) : nil)
        })
    }

    /// Every file under the folder, as paths from it.
    func files(_ folder: URL? = nil) -> [String] {
        let base = folder ?? self.folder
        return (FileManager.default.enumerator(atPath: base.path)?.allObjects as? [String] ?? []).filter {
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: base.appendingPathComponent($0).path, isDirectory: &isDirectory)
                && !isDirectory.boolValue
        }
    }

    func count(_ suffix: String, in folder: URL? = nil) -> Int { files(folder).filter { $0.hasSuffix(suffix) }.count }
    func url(_ file: String) -> URL { folder.appendingPathComponent(file) }
}

/// `count` pieces of tokens that no other `seed` has, after `shared` pieces that all have, and 3 tokens more.
private func chatItems(shared: Int = 0, own: Int = 1, seed: Int32) -> [SavedItem] {
    (0..<(shared * 512)).map { .token(Int32($0)) } + (0..<(own * 512 + 3)).map { .token(seed * 100_000 + Int32($0)) }
}

@Suite struct SavedChatStoreTests {
    @Test func aPieceWithoutADraftersRowsIsWrittenAgainWithThem() throws {
        let f = try Fixture(), store = f.store(), (a, b) = (UUID(), UUID())
        let items = chatItems(own: 2, seed: 1)
        try store.save(f.pending(items, drafter: false), chat: a, key: f.key)
        try store.save(f.pending(items), chat: b, key: f.key)
        #expect(f.cuts == 4)
        for chat in [a, b] {
            let found = try #require(store.find(items + [.token(5)], chat: chat, key: f.key))
            #expect(found.pieces.map(\.drafter) == [Data(repeating: 3, count: 20), Data(repeating: 3, count: 20)])
        }
    }

    @Test func aPieceWithADraftersRowsIsNeverReplacedByOneWithout() throws {
        let f = try Fixture(), store = f.store(), (a, b) = (UUID(), UUID())
        let items = chatItems(own: 2, seed: 1)
        try store.save(f.pending(items), chat: a, key: f.key)
        try store.save(f.pending(items, drafter: false), chat: b, key: f.key)
        #expect(f.cuts == 2)
        #expect(store.find(items, chat: b, key: f.key)?.pieces.map(\.drafter?.count) == [20, 20])
    }

    @Test func aStartWithoutTheDraftersPartDoesNotCountWhileOneRuns() throws {
        let f = try Fixture(), store = f.store()
        let items = chatItems(own: 2, seed: 1)
        let hash = try #require(PieceHash.prefix(items, positions: items.count))
        try store.save(f.pending(items, drafter: false), chat: nil, key: f.key)
        #expect(store.hasStart(hash, key: f.key))
        #expect(!store.hasStart(hash, key: f.key, drafter: true))
        try store.save(f.pending(items), chat: nil, key: f.key)
        #expect(store.hasStart(hash, key: f.key, drafter: true, rows: true))
    }

    @Test func aChatsSaveIsSeenUntilItIsGone() throws {
        let f = try Fixture(), store = f.store(), chat = UUID()
        #expect(!store.hasSave(chat: chat, key: f.key))
        try store.save(f.pending(chatItems(seed: 1)), chat: chat, key: f.key)
        #expect(store.hasSave(chat: chat, key: f.key))
        store.clear()
        #expect(!store.hasSave(chat: chat, key: f.key))
    }

    @Test func aSaveComesBackAsItWas() throws {
        let f = try Fixture(), store = f.store(), chat = UUID()
        let items = chatItems(own: 2, seed: 1)
        try store.save(f.pending(items), chat: chat, key: f.key)
        let found = try #require(store.find(items + [.token(5)], chat: chat, key: f.key))
        #expect(found.point.positions == items.count)
        #expect(found.point.layout == Data("layout".utf8))
        #expect(found.point.drafterState.first == 1.5 && found.point.drafterState.last?.isNaN == true)
        #expect(found.pieces.map(\.model) == [Data(repeating: 0, count: 100), Data(repeating: 1, count: 100)])
        #expect(found.pieces.map(\.drafter) == [Data(repeating: 3, count: 20), Data(repeating: 3, count: 20)])
        #expect(found.tail == Data(repeating: 7, count: 30))
        #expect(found.fixed == Data(repeating: 8, count: 10))
        #expect(found.drafterTail == Data(repeating: 9, count: 5))
        #expect(!found.isStart)
        // Readers may index from 0.
        #expect(found.fixed.startIndex == 0 && found.pieces[1].model.startIndex == 0)
        // Another chat, a changed prompt and a shorter one get nothing.
        #expect(store.find(items, chat: UUID(), key: f.key) == nil)
        var changed = items
        changed[items.count - 1] = .token(-1)
        #expect(store.find(changed, chat: chat, key: f.key) == nil)
        #expect(store.find(Array(items.dropLast()), chat: chat, key: f.key) == nil)
    }

    /// Pieces are read side by side, so one that takes longer must not change its place.
    @Test func manyPiecesComeBackInTheirOrder() throws {
        let f = try Fixture(), store = f.store(), chat = UUID()
        let items = chatItems(own: 12, seed: 1)
        var save = f.pending(items)
        // Every third piece is much larger, and so is checked later than the ones after it.
        save.cut = { range in
            let i = range.lowerBound / 512
            return (Data(repeating: UInt8(i), count: i % 3 == 0 ? 2_000_000 : 100), Data([UInt8(i)]))
        }
        try store.save(save, chat: chat, key: f.key)
        let found = try #require(store.find(items, chat: chat, key: f.key))
        #expect(found.pieces.map(\.model.first) == (0..<12).map { UInt8($0) })
        #expect(found.pieces.map(\.drafter?.first) == (0..<12).map { UInt8($0) })
    }

    @Test(arguments: [10, 0])
    func aDamagedPieceAmongSeveralGivesNoPointAndAShorterRun(fixed: Int) throws {
        let f = try Fixture(), store = f.store(), chat = UUID()
        let items = chatItems(own: 9, seed: 1)
        try store.save(f.pending(items, fixed: fixed), chat: chat, key: f.key)
        let pieces = PieceHash.pieces(items, key: f.key)
        let url = f.url("\(f.key.name)/\(pieces[5].hash).piece")
        var data = try Data(contentsOf: url)
        data[data.count - 1] ^= 1
        try data.write(to: url)
        // A changed prompt leaves only the pieces to go by.
        let found = store.find(fixed == 0 ? items + [.token(1)] : items, chat: chat, key: f.key)
        if fixed > 0 {
            #expect(found == nil)
        } else {
            // The chat's point lists the damaged piece too; the run before it is what is left.
            #expect(found?.point.pieces == pieces.prefix(5).map(\.hash))
            #expect(found?.pieces.map(\.model) == (0..<5).map { Data(repeating: UInt8($0), count: 100) })
        }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func aStartServesAnyChatAndTheLongerPointWins() throws {
        let f = try Fixture(), store = f.store(), chat = UUID()
        let items = chatItems(shared: 2, seed: 1)
        try store.save(f.pending(Array(items.prefix(1024))), chat: nil, key: f.key)
        let start = try #require(store.find(items, chat: UUID(), key: f.key))
        #expect(start.isStart && start.point.positions == 1024)
        #expect(store.find(items, chat: nil, key: f.key)?.isStart == true)
        try store.save(f.pending(items), chat: chat, key: f.key)
        let own = try #require(store.find(items, chat: chat, key: f.key))
        #expect(!own.isStart && own.point.positions == items.count)
    }

    @Test func withoutAFixedPartTheLongestRunOfPiecesIsUsable() throws {
        let f = try Fixture(), store = f.store(), chat = UUID()
        let items = chatItems(own: 3, seed: 1)
        try store.save(f.pending(items, fixed: 0), chat: chat, key: f.key)
        // The third piece and the chat's point no longer match.
        var changed = items
        changed[1100] = .token(-1)
        for asking in [chat, UUID()] {
            let found = try #require(store.find(changed, chat: asking, key: f.key))
            #expect(found.point.positions == 1024 && found.pieces.count == 2 && !found.isStart)
            #expect(found.point.layout == Data("layout".utf8))
            #expect(found.point.itemsHash == PieceHash.prefix(changed, positions: 1024))
            #expect(found.point.pieces == PieceHash.pieces(Array(changed.prefix(1024)), key: f.key).map(\.hash))
            #expect(found.tail.isEmpty && found.fixed.isEmpty && found.drafterTail == nil && found.point.drafterState.isEmpty)
        }
    }

    @Test func aRequestWithoutAChatNeverUsesAChatsPieces() throws {
        let f = try Fixture(), store = f.store()
        let items = chatItems(shared: 2, own: 2, seed: 1)
        try store.save(f.pending(items, fixed: 0), chat: UUID(), key: f.key)
        #expect(store.find(items, chat: nil, key: f.key) == nil)
        // A start still serves it, though the run of pieces would be longer.
        try store.save(f.pending(Array(items.prefix(1024)), fixed: 0), chat: nil, key: f.key)
        let found = try #require(store.find(items, chat: nil, key: f.key))
        #expect(found.isStart && found.point.positions == 1024)
    }

    @Test func aDiscardedSaveTakesOnlyWhatNoOtherLists() throws {
        let f = try Fixture(), store = f.store(), (a, b) = (UUID(), UUID())
        let itemsA = chatItems(shared: 3, seed: 1), itemsB = chatItems(shared: 3, seed: 2)
        try store.save(f.pending(itemsA), chat: a, key: f.key)
        try store.save(f.pending(itemsB), chat: b, key: f.key)
        store.discard(try #require(store.find(itemsA, chat: a, key: f.key)))
        #expect(!store.hasSave(chat: a, key: f.key))
        #expect(f.count(".piece") == 4 && f.count(".point") == 1)
        #expect(store.find(itemsB, chat: b, key: f.key)?.pieces.count == 4)
        // The chat is not deleted: it is saved again.
        try store.save(f.pending(itemsA), chat: a, key: f.key)
        #expect(store.hasSave(chat: a, key: f.key))
    }

    @Test func aSaveReplacedMeanwhileIsNotDiscarded() throws {
        let f = try Fixture(), store = f.store(), chat = UUID()
        let items = chatItems(seed: 1), longer = items + (0..<512).map { .token(Int32(-$0)) }
        try store.save(f.pending(items), chat: chat, key: f.key)
        let old = try #require(store.find(items, chat: chat, key: f.key))
        try store.save(f.pending(longer), chat: chat, key: f.key)
        store.discard(old)
        #expect(store.find(longer, chat: chat, key: f.key)?.point.positions == longer.count)
    }

    @Test func aDiscardedRunOfPiecesIsWrittenAnew() throws {
        let f = try Fixture(), store = f.store(), chat = UUID()
        let items = chatItems(own: 3, seed: 1)
        try store.save(f.pending(items, fixed: 0), chat: chat, key: f.key)
        var changed = items
        changed[1100] = .token(-1)
        store.discard(try #require(store.find(changed, chat: chat, key: f.key)))
        #expect(store.find(changed, chat: chat, key: f.key) == nil)
        #expect(!f.files().contains { $0.hasSuffix("/layout") })
        let cuts = f.cuts
        try store.save(f.pending(items, fixed: 0), chat: chat, key: f.key)
        #expect(f.cuts == cuts + 2)
    }

    @Test func aSweepDropsOldSavesOfChatsNotKept() throws {
        let f = try Fixture(), store = f.store(), (kept, gone, late) = (UUID(), UUID(), UUID())
        try store.save(f.pending(chatItems(shared: 1, seed: 1)), chat: kept, key: f.key)
        try store.save(f.pending(chatItems(shared: 1, seed: 2)), chat: gone, key: f.key)
        try store.save(f.pending(chatItems(seed: 4)), chat: nil, key: f.key)
        let listed = f.now()
        try store.save(f.pending(chatItems(shared: 1, seed: 3)), chat: late, key: f.key)
        try Data([1]).write(to: f.url("\(f.key.name)/tmp-killed"))
        store.sweep(keeping: [kept], usedBefore: listed)
        #expect(store.hasSave(chat: kept, key: f.key) && store.hasSave(chat: late, key: f.key))
        #expect(!store.hasSave(chat: gone, key: f.key))
        #expect(f.count(".start") == 1 && f.count(".piece") == 4 && f.count(".point") == 3)
        #expect(!f.files().contains { $0.contains("tmp-") })
    }

    @Test func aSweepLeavesASaveBeingWritten() throws {
        let f = try Fixture(), store = f.store(), sweeping = f.store(), (gone, chat) = (UUID(), UUID())
        try store.save(f.pending(chatItems(shared: 1, seed: 1)), chat: gone, key: f.key)
        // The other chat and the piece both list go while the new one's own pieces are being written.
        let items = chatItems(shared: 1, own: 2, seed: 2)
        // Once only: the piece is cut again with the folder locked, where the store must not be called.
        let swept = OSAllocatedUnfairLock(initialState: false)
        try store.save(f.pending(items, during: {
            if swept.withLock({ done in defer { done = true }; return !done }) {
                sweeping.sweep(keeping: [], usedBefore: .distantFuture)
            }
        }), chat: chat, key: f.key)
        #expect(!store.hasSave(chat: gone, key: f.key))
        #expect(store.find(items, chat: chat, key: f.key)?.pieces.count == 3)
    }

    @Test func aSweepMakesNoFolder() throws {
        let f = try Fixture()
        f.store().sweep(keeping: [])
        #expect(!FileManager.default.fileExists(atPath: f.folder.path))
    }

    @Test func aFixedPartMakesPiecesAloneUseless() throws {
        let f = try Fixture(), store = f.store()
        let items = chatItems(own: 3, seed: 1)
        try store.save(f.pending(items), chat: UUID(), key: f.key)
        #expect(store.find(items, chat: UUID(), key: f.key) == nil)
    }

    @Test func sharedBeginningIsStoredOnce() throws {
        let f = try Fixture(), store = f.store()
        try store.save(f.pending(chatItems(shared: 3, seed: 1)), chat: UUID(), key: f.key)
        try store.save(f.pending(chatItems(shared: 3, seed: 2)), chat: UUID(), key: f.key)
        #expect(f.count(".piece") == 5)
        #expect(f.cuts == 5)
    }

    @Test func deletingAChatKeepsWhatAnotherUses() throws {
        let f = try Fixture(), store = f.store(), a = UUID(), b = UUID()
        let itemsB = chatItems(shared: 3, seed: 2)
        try store.save(f.pending(chatItems(shared: 3, seed: 1)), chat: a, key: f.key)
        try store.save(f.pending(itemsB), chat: b, key: f.key)
        store.delete(chat: a)
        #expect(f.count(".piece") == 4)
        #expect(f.count(".point") == 1)
        #expect(store.find(itemsB, chat: b, key: f.key)?.pieces.count == 4)
    }

    @Test func deletingTheLastUserRemovesThePieces() throws {
        let f = try Fixture(), store = f.store(), a = UUID(), b = UUID()
        try store.save(f.pending(chatItems(shared: 3, seed: 1)), chat: a, key: f.key)
        try store.save(f.pending(chatItems(shared: 3, seed: 2)), chat: b, key: f.key)
        store.delete(chat: a)
        store.delete(chat: b)
        #expect(f.count(".piece") == 0 && f.count(".point") == 0)
        // The key's folder goes too; what is left are empty markers.
        #expect(!FileManager.default.fileExists(atPath: f.url(f.key.name).path))
        #expect(store.bytesUsed() == 0)
    }

    @Test func aDeletedChatIsNotSavedAgain() throws {
        let f = try Fixture(), store = f.store(), chat = UUID()
        store.delete(chat: chat)
        #expect(throws: SavedChatStore.Refusal.forgotten) {
            try store.save(f.pending(chatItems(seed: 1)), chat: chat, key: f.key)
        }
        #expect(f.cuts == 0)
        // The marker is swept after a day, at the next change.
        f.wait(2 * 86_400)
        store.delete(chat: UUID())
        #expect(!f.files().contains("forgotten/\(chat.uuidString)"))
    }

    @Test func overTheLimitTheOldestChatGoesFirstThenStarts() throws {
        let f = try Fixture()
        // Each save takes a little over 100 KB: room for three.
        let store = f.store(limit: 330_000)
        let items = (1...5).map { chatItems(seed: Int32($0)) }
        let chats = (1...5).map { _ in UUID() }
        try store.save(f.pending(items[0], pieceBytes: 100_000), chat: nil, key: f.key)
        try store.save(f.pending(items[1], pieceBytes: 100_000), chat: chats[1], key: f.key)
        try store.save(f.pending(items[2], pieceBytes: 100_000), chat: chats[2], key: f.key)
        // Reading the older chat makes it the newer one.
        #expect(store.find(items[1], chat: chats[1], key: f.key) != nil)
        try store.save(f.pending(items[3], pieceBytes: 100_000), chat: chats[3], key: f.key)
        #expect(store.find(items[2], chat: chats[2], key: f.key) == nil)
        #expect(store.find(items[1], chat: chats[1], key: f.key) != nil)
        #expect(store.find(items[0], chat: nil, key: f.key) != nil)
        #expect(store.bytesUsed() <= 330_000)
        // With no other chat left to take, the start goes.
        let small = f.store(limit: 210_000)
        try small.save(f.pending(items[4], pieceBytes: 100_000), chat: chats[4], key: f.key)
        #expect(small.find(items[1], chat: chats[1], key: f.key) == nil)
        #expect(small.find(items[3], chat: chats[3], key: f.key) == nil)
        #expect(small.find(items[4], chat: chats[4], key: f.key) != nil)
        #expect(small.find(items[0], chat: nil, key: f.key) != nil)
        try small.save(f.pending(items[1], pieceBytes: 100_000), chat: chats[1], key: f.key)
        try f.store(limit: 90_000).save(f.pending(items[2]), chat: chats[2], key: f.key)
        #expect(small.find(items[0], chat: nil, key: f.key) == nil)
    }

    @Test func theLimitCountsEverySaveKey() throws {
        let f = try Fixture(), store = f.store(limit: 220_000), a = UUID()
        let other = try SaveKey.make(model: f.root.appendingPathComponent("model.gguf"), kvCache: .f16, build: "b",
                                     drafter: nil, projector: nil, contextLength: nil)
        try store.save(f.pending(chatItems(seed: 1), pieceBytes: 100_000), chat: a, key: other)
        try store.save(f.pending(chatItems(seed: 2), pieceBytes: 100_000), chat: UUID(), key: f.key)
        try store.save(f.pending(chatItems(seed: 3), pieceBytes: 100_000), chat: UUID(), key: f.key)
        #expect(!FileManager.default.fileExists(atPath: f.url(other.name).path))
        #expect(f.count(".piece") == 2)
    }

    @Test func theChatBeingSavedStays() throws {
        let f = try Fixture()
        let chat = UUID(), items = chatItems(own: 1, seed: 1)
        try f.store().save(f.pending(chatItems(seed: 2), pieceBytes: 100_000), chat: UUID(), key: f.key)
        // Under half of the limit by itself, over the limit with the other.
        let store = f.store(limit: 201_000)
        try store.save(f.pending(items, pieceBytes: 100_000), chat: chat, key: f.key)
        #expect(store.find(items, chat: chat, key: f.key) != nil)
        #expect(f.count(".chat") + f.count(".piece") == 2)
    }

    @Test func aChatOverHalfTheLimitIsNotSaved() throws {
        let f = try Fixture(), store = f.store(limit: 300_000), chat = UUID()
        let items = chatItems(seed: 1)
        try store.save(f.pending(items, pieceBytes: 100_000), chat: chat, key: f.key)
        let before = f.files().sorted()
        let longer = items + (0..<1024).map { .token(Int32(-$0)) }
        #expect(throws: SavedChatStore.Refusal.tooLarge) {
            try store.save(f.pending(longer, pieceBytes: 100_000), chat: chat, key: f.key)
        }
        #expect(f.files().sorted() == before)
        #expect(store.find(items, chat: chat, key: f.key) != nil)
        // A fixed part that is too large by itself: nothing is cut.
        let cuts = f.cuts
        #expect(throws: SavedChatStore.Refusal.tooLarge) {
            try store.save(f.pending(longer, fixed: 200_000), chat: chat, key: f.key)
        }
        #expect(f.cuts == cuts)
    }

    @Test func aSaveTooShortToHelpIsNotRead() throws {
        let f = try Fixture(), store = f.store(), chat = UUID()
        let items = chatItems(own: 2, seed: 1)
        try store.save(f.pending(items, fixed: 0), chat: chat, key: f.key)
        #expect(store.find(items, chat: chat, key: f.key, atLeast: items.count)?.point.positions == items.count)
        // A damaged piece would be removed by being read.
        let piece = f.url(try #require(f.files().first { $0.hasSuffix(".piece") }))
        try Data([1]).write(to: piece)
        #expect(store.find(items, chat: chat, key: f.key, atLeast: items.count + 1) == nil)
        #expect(FileManager.default.fileExists(atPath: piece.path))
    }

    @Test func aStartIsSeenWithoutReadingIt() throws {
        let f = try Fixture(), store = f.store()
        let items = chatItems(own: 2, seed: 1)
        let hash = try #require(PieceHash.prefix(items, positions: items.count))
        #expect(!store.hasStart(hash, key: f.key))
        try store.save(f.pending(items), chat: nil, key: f.key)
        #expect(store.hasStart(hash, key: f.key))
    }

    @Test func underTenGigabytesFreeNothingIsWritten() throws {
        let f = try Fixture()
        #expect(throws: SavedChatStore.Refusal.diskFull) {
            try f.store(free: 9_999_999_999).save(f.pending(chatItems(seed: 1)), chat: UUID(), key: f.key)
        }
        #expect(f.cuts == 0)
        #expect(!f.files().contains { $0.contains("/") })
        try f.store(free: 10_000_000_000).save(f.pending(chatItems(seed: 1)), chat: UUID(), key: f.key)
    }

    enum Damage: CaseIterable { case truncated, changed }

    @Test(arguments: [".chat", ".point", ".piece"], Damage.allCases)
    func aTruncatedOrChangedFileIsNoSave(suffix: String, damage: Damage) throws {
        let f = try Fixture(), store = f.store(), chat = UUID()
        let items = chatItems(seed: 1)
        try store.save(f.pending(items), chat: chat, key: f.key)
        let name = try #require(f.files().first { $0.hasSuffix(suffix) })
        var data = try Data(contentsOf: f.url(name))
        if damage == .truncated { data.removeLast() } else { data[data.count - 1] ^= 1 }
        try data.write(to: f.url(name))
        #expect(store.find(items, chat: chat, key: f.key) == nil)
        #expect(!FileManager.default.fileExists(atPath: f.url(name).path))
        // The next save writes it again.
        try store.save(f.pending(items), chat: chat, key: f.key)
        #expect(store.find(items, chat: chat, key: f.key) != nil)
    }

    @Test(arguments: [SavedChatStore.Stage.piecesWritten, .pointWritten])
    func aWriteCutShortLeavesTheOldSave(stage: SavedChatStore.Stage) throws {
        let f = try Fixture(), chat = UUID()
        let items = chatItems(seed: 1), longer = chatItems(seed: 1) + (0..<512).map { .token(Int32(-$0)) }
        try f.store().save(f.pending(items), chat: chat, key: f.key)
        // What a helper killed at this moment would leave behind.
        let killed = f.root.appendingPathComponent("killed")
        let store = f.store(onStage: { if $0 == stage { try? FileManager.default.copyItem(at: f.folder, to: killed) } })
        try store.save(f.pending(longer), chat: chat, key: f.key)
        #expect(f.count(".piece", in: killed) == 2)

        let next = f.store(killed)
        #expect(next.find(longer, chat: chat, key: f.key)?.point.positions == items.count)
        #expect(f.count(".piece", in: killed) == 1)
        #expect(f.count(".point", in: killed) == 1)
        #expect(!f.files(killed).contains { $0.contains("tmp-") })
    }

    @Test func deletingWorksWhenTheMarkCantBeMade() throws {
        let f = try Fixture(), store = f.store(), chat = UUID()
        try store.save(f.pending(chatItems(seed: 1)), chat: chat, key: f.key)
        try Data().write(to: f.url("forgotten"))
        store.delete(chat: chat)
        #expect(f.count(".chat") == 0 && f.count(".piece") == 0 && f.count(".point") == 0)
    }

    /// Also: a damaged index met with the folder locked must not wait for that lock again.
    @Test func deletingRemovesADamagedIndexAndItsFiles() throws {
        let f = try Fixture(), store = f.store(), chat = UUID()
        try store.save(f.pending(chatItems(seed: 1)), chat: chat, key: f.key)
        let name = try #require(f.files().first { $0.hasSuffix(".chat") })
        try Data([1, 2, 3]).write(to: f.url(name))
        store.delete(chat: chat)
        #expect(f.count(".chat") == 0 && f.count(".piece") == 0 && f.count(".point") == 0)
    }

    @Test func aChatRestoredByItsPiecesCountsAsUsed() throws {
        let f = try Fixture(), store = f.store(limit: 330_000)
        let items = (1...4).map { chatItems(seed: Int32($0)) }, chats = (1...4).map { _ in UUID() }
        for i in 0..<3 { try store.save(f.pending(items[i], fixed: 0, pieceBytes: 100_000), chat: chats[i], key: f.key) }
        var changed = items[0]
        changed[changed.count - 1] = .token(-1)
        #expect(store.find(changed, chat: chats[0], key: f.key)?.pieces.count == 1)
        try store.save(f.pending(items[3], fixed: 0, pieceBytes: 100_000), chat: chats[3], key: f.key)
        // Not looked for with `find`, which would itself count as use.
        #expect(f.files().contains { $0.hasSuffix("\(chats[0].uuidString).chat") })
        #expect(!f.files().contains { $0.hasSuffix("\(chats[1].uuidString).chat") })
    }

    @Test func aGoodFileRenamedOverADamagedOneIsKept() throws {
        let f = try Fixture(), chat = UUID()
        let items = chatItems(seed: 1)
        try f.store().save(f.pending(items), chat: chat, key: f.key)
        let url = f.url(try #require(f.files().first { $0.hasSuffix(".chat") }))
        let good = try Data(contentsOf: url)
        try Data([1, 2, 3]).write(to: url)
        // The other process writes the file anew between the read and the removal.
        let store = f.store(onStage: { if $0 == .damaged { try? good.write(to: url, options: .atomic) } })
        #expect(store.find(items, chat: chat, key: f.key) == nil)
        #expect(store.find(items, chat: chat, key: f.key) != nil)
    }

    @Test func aRunCutShortByADamagedPieceGivesWayToALongerStart() throws {
        let f = try Fixture(), store = f.store()
        let items = chatItems(own: 3, seed: 1)
        try store.save(f.pending(Array(items.prefix(1500)), fixed: 0), chat: nil, key: f.key)
        try store.save(f.pending(items, fixed: 0), chat: UUID(), key: f.key)
        let third = PieceHash.pieces(items, key: f.key)[2].hash
        let url = f.url("\(f.key.name)/\(third).piece")
        var data = try Data(contentsOf: url)
        data[data.count - 1] ^= 1
        try data.write(to: url)
        let found = try #require(store.find(items, chat: UUID(), key: f.key))
        #expect(found.isStart && found.point.positions == 1500)
    }

    @Test func filesAboutToBeSweptDoNotEvictSaves() throws {
        let f = try Fixture(), store = f.store(limit: 330_000), a = UUID()
        try store.save(f.pending(chatItems(seed: 1), pieceBytes: 100_000), chat: a, key: f.key)
        // Another saver is at work, so nothing is swept.
        let fd = open(f.url("saving").path, O_RDWR)
        defer { close(fd) }
        #expect(flock(fd, LOCK_SH) == 0)
        try Data(count: 500_000).write(to: f.url("\(f.key.name)/tmp-other"))
        try store.save(f.pending(chatItems(seed: 2), pieceBytes: 100_000), chat: UUID(), key: f.key)
        #expect(store.find(chatItems(seed: 1), chat: a, key: f.key) != nil)
        #expect(store.bytesUsed() > 700_000)
    }

    @Test func aFifthStartReplacesTheOldest() throws {
        let f = try Fixture(), store = f.store()
        let starts = (1...5).map { chatItems(seed: Int32($0)) }
        for items in starts.prefix(4) { try store.save(f.pending(items), chat: nil, key: f.key) }
        // Saved again, the same start takes no new place.
        try store.save(f.pending(starts[0]), chat: nil, key: f.key)
        #expect(f.count(".start") == 4)
        try store.save(f.pending(starts[4]), chat: nil, key: f.key)
        #expect(f.count(".start") == 4 && f.count(".piece") == 4)
        #expect(store.find(starts[1], chat: nil, key: f.key) == nil)
        #expect(store.find(starts[0], chat: nil, key: f.key) != nil)
        #expect(store.find(starts[4], chat: nil, key: f.key) != nil)
    }

    @Test func filesArePrivateAndOutOfBackups() throws {
        let f = try Fixture(), store = f.store()
        try store.save(f.pending(chatItems(seed: 1), fixed: 0), chat: UUID(), key: f.key)
        store.delete(chat: UUID())
        let all = [""] + (FileManager.default.enumerator(atPath: f.folder.path)?.allObjects as? [String] ?? [])
        #expect(all.count > 6)
        for name in all {
            let attributes = try FileManager.default.attributesOfItem(atPath: f.url(name).path)
            let expected = attributes[.type] as? FileAttributeType == .typeDirectory ? 0o700 : 0o600
            #expect(attributes[.posixPermissions] as? Int == expected, "\(name)")
        }
        var folder = f.folder
        folder.removeAllCachedResourceValues()
        #expect(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }

    @Test func twoStoresOnOneFolder() throws {
        let f = try Fixture(), saving = f.store(), deleting = f.store(), chat = UUID(), other = UUID()
        let shared = chatItems(shared: 1, seed: 2)
        try saving.save(f.pending(shared), chat: other, key: f.key)
        #expect(throws: SavedChatStore.Refusal.forgotten) {
            try saving.save(f.pending(chatItems(shared: 1, own: 3, seed: 1), during: { deleting.delete(chat: chat) }),
                            chat: chat, key: f.key)
        }
        #expect(f.count(".chat") == 1 && f.count(".piece") == 2 && f.count(".point") == 1)
        #expect(!f.files().contains { $0.contains("tmp-") })
        #expect(deleting.find(shared, chat: other, key: f.key) != nil)
    }

    @Test func aPieceRemovedWhileSavingIsWrittenAgain() throws {
        let f = try Fixture(), saving = f.store(), deleting = f.store(), a = UUID(), b = UUID()
        try saving.save(f.pending(chatItems(shared: 1, seed: 1)), chat: a, key: f.key)
        // The shared piece is there when the save begins, and its only user is deleted before the save ends.
        let items = chatItems(shared: 1, seed: 2)
        // Only the first cut: the second is made with the folder locked, where the store must not be called.
        try saving.save(f.pending(items, during: { if f.cuts == 3 { deleting.delete(chat: a) } }), chat: b, key: f.key)
        #expect(f.cuts == 4)
        #expect(saving.find(items, chat: b, key: f.key)?.pieces.count == 2)
        #expect(f.count(".piece") == 2)
    }

    @Test func clearingDuringASaveLeavesNothing() throws {
        let f = try Fixture(), saving = f.store(), clearing = f.store()
        try saving.save(f.pending(chatItems(seed: 2)), chat: UUID(), key: f.key)
        #expect(throws: SavedChatStore.Refusal.cleared) {
            try saving.save(f.pending(chatItems(own: 3, seed: 1), during: { clearing.clear() }), chat: UUID(), key: f.key)
        }
        #expect(clearing.bytesUsed() == 0)
        #expect(f.count(".piece") == 0 && f.count(".point") == 0 && f.count(".chat") == 0)
        try saving.save(f.pending(chatItems(seed: 2)), chat: UUID(), key: f.key)
        #expect(clearing.bytesUsed() > 0)
    }

    @Test func clearLeavesWhatIsNotItsOwn() throws {
        let f = try Fixture(), store = f.store()
        try store.save(f.pending(chatItems(seed: 1)), chat: UUID(), key: f.key)
        try Data([1]).write(to: f.url("notes.txt"))
        store.clear()
        #expect(f.files().contains("notes.txt"))
        #expect(f.count(".piece") == 0)
    }
}

@Suite struct SavedChatWireTests {
    private func json<T: Encodable>(_ value: T) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    }

    private func decode<T: Decodable>(_ type: T.Type, _ text: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(text.utf8))
    }

    @Test func oldMessagesDecodeAndNilFieldsAreNotWritten() throws {
        let load = try decode(LoadParams.self, #"{"path":"m","contextLength":1,"kvCache":"f16","gpuLayers":-1}"#)
        #expect(load.savedChats == nil)
        #expect(try json(load)["savedChats"] == nil)
        let generate = try decode(GenerateParams.self, #"{"requestID":"r","messages":[],"thinking":false,"sampling":{"temperature":0,"topP":1,"topK":0,"minP":0}}"#)
        #expect(generate.chatID == nil)
        #expect(try json(generate)["chatID"] == nil)
        let result = try decode(GenerateResult.self, #"{"stopReason":"endOfText","promptTokens":1,"generatedTokens":1,"timeToFirstTokenMs":1,"tokensPerSecond":1,"promptTokensPerSecond":1}"#)
        #expect(result.restoredTokens == nil)
        #expect(try json(result)["restoredTokens"] == nil)
    }

    @Test func theNewFieldsAndMessagesRoundTrip() throws {
        var load = LoadParams(path: "m", contextLength: 1, kvCache: .f16, gpuLayers: -1)
        load.savedChats = SavedChatsParams(folder: "f", limitBytes: 5_000_000_000)
        #expect(try JSONDecoder().decode(LoadParams.self, from: JSONEncoder().encode(load)) == load)
        let chat = UUID()
        #expect(try decode(ChatNote.self, #"{"chatID":"\#(chat.uuidString)"}"#) == ChatNote(chatID: chat))
        #expect(try decode(SavingParams.self, #"{"on":false}"#) == SavingParams(on: false))
        #expect([EngineMethod.turnEnded, EngineMethod.forget, EngineMethod.flush, EngineMethod.saving]
            == ["chat.turnEnded", "chat.forget", "chats.flush", "chats.saving"])
    }

    @Test func savedChatsLiveInTheDataFolderAndAreNotMadeByAsking() {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-paths-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let url = BismuthPaths.savedChatsDirectory(environment: ["BISMUTH_DATA_DIR": base.path])
        #expect(url.path == base.appendingPathComponent("SavedChats").path)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}
