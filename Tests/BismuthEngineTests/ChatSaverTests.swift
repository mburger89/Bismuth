import BismuthCore
import Foundation
import Testing
@testable import BismuthEngine

/// The rules for when and what to save, with a fake clock, writer, model and store.
struct ChatSaverTests {
    /// Runs the generation queue's work at once; the writer and the clock wait to be told.
    private final class World: @unchecked Sendable {
        var jobs: [@Sendable () -> Void] = []
        var timers: [(delay: Duration, action: @Sendable () -> Void, cancelled: Bool)] = []
        var enoughMemory = true
        var size = 100, copyBytes = 100
        /// What the model holds; nil is nothing to save.
        var mark: String? = "a"
        var hasStart = false
        /// The chat the model's state is, when a test says; and whether its save is still on disk.
        var owner: UUID?
        var kept = true
        var asked: [KeptPoint] = []
        var copies = 0, drops = 0
        var saved: [UUID?] = []
        /// Set to hold back what is put on the generation queue.
        var queued: [@Sendable () -> Void]?
        var buildFails: (any Error)?
        lazy var saver = ChatSaver(ChatSaver.Environment(
            onGeneration: { [weak self] work in
                guard Self.alive(self) != nil, let self else { return }
                if queued == nil { work() } else { queued?.append(work) }
            },
            background: { [weak self] in Self.alive(self)?.jobs.append($0) },
            after: { [weak self] delay, action in
                guard Self.alive(self) != nil, let self else { return {} }
                let index = timers.count
                timers.append((delay, action, false))
                return { [weak self] in Self.alive(self)?.timers[index].cancelled = true }
            },
            hasMemory: { [weak self] _ in Self.alive(self)?.enoughMemory ?? false }))

        private let checkpoints: Bool, limit: Int
        lazy var source = makeSource()

        init(checkpoints: Bool = true, limit: Int = 1000) {
            self.checkpoints = checkpoints
            self.limit = limit
            saver.load(source)
        }

        /// The test fails if the world is gone while the saver still calls into it.
        private static func alive(_ world: World?) -> World? {
            if world == nil { Issue.record("the world is gone") }
            return world
        }

        private func makeSource() -> ChatSaver.Source {
            ChatSaver.Source(
                checkpoints: checkpoints, limitBytes: limit,
                offer: { [weak self] kept, chat in
                    guard Self.alive(self) != nil, let self else { return nil }
                    asked.append(kept)
                    guard let mark, owner == nil || owner == chat else { return nil }
                    return SaveOffer(mark: mark, size: size, copyBytes: copyBytes) { [weak self] in
                        guard Self.alive(self) != nil, let self else { return { [] } }
                        copies += 1
                        let start = hasStart, failure = buildFails
                        return {
                            if let failure { throw failure }
                            return (start ? [(Self.pending, true)] : []) + [(Self.pending, false)]
                        }
                    }
                },
                drop: { [weak self] in Self.alive(self)?.drops += 1 },
                store: { [weak self] _, chat in Self.alive(self)?.saved.append(chat) },
                onDisk: { [weak self] _ in Self.alive(self)?.kept ?? false })
        }

        static var pending: PendingSave {
            PendingSave(point: SavedPoint(itemsHash: "h", positions: 1, pieces: [], layout: Data(), drafterState: []),
                        ranges: [], tail: Data(), fixed: Data(), drafterTail: nil, cut: { _ in (Data(), nil) })
        }

        /// Lets the newest wait run out, if it is still on.
        func wait() {
            guard let timer = timers.last, !timer.cancelled else { return }
            timers[timers.count - 1].cancelled = true
            timer.action()
        }

        func write() {
            while !jobs.isEmpty { jobs.removeFirst()() }
        }

        /// One request of `chat`, run to its end.
        @discardableResult func request(_ chat: UUID?, _ prompt: ChatSaver.Prompt = .first, finished: Bool = true,
                                        failed: Bool = false) -> Bool {
            let keep = saver.starts(chat, prompt)
            saver.ends(prompt, finished: finished, failed: failed)
            return keep
        }

        /// A turn of one prompt, ended.
        func turn(_ chat: UUID) {
            request(chat)
            saver.turnEnded(chat)
        }
    }

    private let a = UUID(), b = UUID()

    @Test func savesTwentySecondsAfterTheTurn() {
        let world = World()
        world.turn(a)
        #expect(world.copies == 0 && world.timers.map(\.delay) == [.seconds(20)])
        world.wait()
        #expect(world.copies == 1 && world.saved.isEmpty)
        world.write()
        #expect(world.saved == [a])
    }

    @Test func aNewRequestRestartsTheWait() {
        let world = World()
        world.turn(a)
        _ = world.saver.starts(a, .first)
        #expect(world.timers.allSatisfy { $0.cancelled })
        world.saver.ends(.first, finished: true, failed: false)
        #expect(world.timers.count == 1)   // the new turn is not over yet
        world.saver.turnEnded(a)
        world.wait()
        #expect(world.copies == 1)
    }

    @Test func aToolCallAloneStartsNoWait() {
        let world = World()
        world.request(a)
        world.request(a, .later)
        #expect(world.timers.isEmpty)
    }

    @Test func aTurnEndingWhileItsReadAheadRunsWaitsForTheEnd() {
        let world = World()
        world.request(a)
        _ = world.saver.starts(a, .readAhead)
        world.saver.turnEnded(a)
        #expect(world.timers.isEmpty)
        world.saver.ends(.readAhead, finished: true, failed: false)
        #expect(world.timers.count == 1)
    }

    /// The turn before's `turnEnded` can be handled after the next prompt has begun.
    @Test(arguments: [ChatSaver.Prompt.first, .later]) func aLateTurnEndedLeavesTheNewTurnOpen(prompt: ChatSaver.Prompt) {
        let world = World()
        world.turn(a)
        _ = world.saver.starts(a, prompt)
        world.saver.turnEnded(a)
        world.saver.ends(prompt, finished: true, failed: false)
        #expect(world.timers.count == 1 && world.timers[0].cancelled)
        // Nor is the turn over for a request that follows.
        world.request(a, .later)
        #expect(world.timers.count == 1)
    }

    @Test func aStoppedReplysTurnEndedCountsThoughItComesEarly() {
        let world = World()
        _ = world.saver.starts(a, .first)
        world.saver.turnEnded(a)
        world.saver.ends(.first, finished: false, failed: false)
        world.wait()
        #expect(world.copies == 1)
    }

    /// The request can still be on its way when its chat is deleted.
    @Test func aChatForgottenBeforeItsPromptStaysForgotten() {
        let world = World()
        world.saver.forget(a)
        world.turn(a)
        world.saver.flush {}
        world.request(b)
        #expect(world.copies == 0 && world.timers.isEmpty)
        world.saver.load(ChatSaver.Source(checkpoints: true, limitBytes: 1000, offer: { _, _ in nil }, drop: {}, store: { _, _ in }))
        #expect(!world.request(a))
        #expect(!world.request(a, .later))
    }

    /// Switched on for a model loaded without a folder.
    @Test func aSourceGivenLaterSavesWhatIsReadFromThenOn() {
        let world = World()
        let source = world.source
        world.saver.load(nil)
        world.turn(a)
        world.wait()
        #expect(world.copies == 0 && !world.saver.isOn)
        world.saver.load(source)
        world.turn(a)
        world.wait()
        #expect(world.copies == 1)
    }

    /// A prompt refused before it was read leaves the state the chat before's: nothing of it may go under the new chat's id.
    @Test func nothingIsWrittenForAChatWhoseStateItIsNot() {
        let world = World()
        world.turn(a)
        world.request(b)
        world.write()
        world.owner = a
        world.saver.flush {}
        world.write()
        #expect(world.saved == [a])
    }

    @Test func aPointTooLargeToCopyIsSkipped() {
        let world = World()
        world.size = 100
        world.copyBytes = 501
        world.turn(a)
        world.wait()
        #expect(world.copies == 0 && world.drops == 1)
    }

    @Test func noMemoryOrNothingNewDropsTheCopies() {
        let world = World()
        world.enoughMemory = false
        world.turn(a)
        world.wait()
        #expect(world.copies == 0 && world.drops == 1)
        world.enoughMemory = true
        world.turn(a)
        world.wait()
        world.write()
        world.turn(a)
        world.wait()
        #expect(world.copies == 1 && world.drops == 2)
    }

    @Test func aChatWhoseSaveIsGoneIsWrittenAgain() {
        let world = World()
        world.turn(a)
        world.wait()
        world.write()
        world.kept = false
        world.turn(a)
        world.wait()
        #expect(world.copies == 2)
    }

    @Test func aWriteThatOutlivesItsLoadLeavesTheNextOneAlone() {
        let world = World()
        world.turn(a)
        world.wait()
        world.saver.load(world.source)
        world.write()
        #expect(world.saved.isEmpty)
        // Nor does it count as written for the new load.
        world.turn(a)
        world.wait()
        #expect(world.copies == 2)
    }

    @Test func aRefusedLayoutOfAnEarlierLoadDoesNotTurnSavingOff() {
        let world = World()
        world.buildFails = SeqState.Problem.layout("x")
        world.turn(a)
        world.wait()
        world.saver.load(world.source)
        world.write()
        #expect(world.saver.isOn)
    }

    @Test func aLoadDoesNotSwitchSavingBackOn() {
        let world = World()
        world.saver.setOn(false)
        world.saver.load(world.source)
        #expect(!world.saver.isOn)
        world.saver.setOn(true)
        #expect(world.saver.isOn)
        // With no model, and again after its load.
        world.saver.load(nil)
        world.saver.setOn(true)
        world.saver.load(world.source)
        world.saver.setOn(true)
        world.turn(a)
        world.wait()
        #expect(world.copies == 1)
    }

    @Test func onlyDroppablePagesCountAsFree() {
        #expect(ChatSaver.droppablePages(free: 100, speculative: 30, purgeable: 10, external: 200) == 280)
        #expect(ChatSaver.droppablePages(free: 10, speculative: 30, purgeable: 0, external: 40) == 40)
    }

    @Test func readAheadResetsTheWait() {
        let world = World()
        world.turn(a)
        world.request(a, .readAhead)
        #expect(world.timers.count == 2 && world.timers[0].cancelled && !world.timers[1].cancelled)
        world.wait()
        world.write()
        #expect(world.saved == [a])
    }

    @Test func anotherChatSavesFirst() {
        let world = World()
        world.request(a)   // its turn is not even over
        _ = world.saver.starts(b, .first)
        #expect(world.copies == 1 && world.drops >= 1)
        world.write()
        #expect(world.saved == [a])
    }

    /// Dropped later, they would take what the new chat's own read has noted.
    @Test func theCopiesOfTheChatBeforeGoBeforeTheNextOneReads() {
        let world = World()
        world.request(a)
        world.queued = []
        _ = world.saver.starts(b, .first)
        #expect(world.drops == 1 && world.queued?.isEmpty == true)
        world.saver.ends(.first, finished: false, failed: true)
        #expect(world.drops == 2 && world.queued?.isEmpty == true)
    }

    @Test func aRequestWithoutAChatSavesTheOneBefore() {
        let world = World()
        world.turn(a)
        world.request(nil)
        world.write()
        #expect(world.saved == [a])
    }

    @Test func noSaveWithoutAChatID() {
        let world = World()
        world.request(nil)
        world.request(a)
        world.write()
        #expect(world.copies == 0 && world.timers.isEmpty)
    }

    @Test func unloadSavesFirst() {
        let world = World()
        world.turn(a)
        nonisolated(unsafe) var done = false
        world.saver.flush { done = true }
        #expect(world.copies == 1 && !done)
        world.write()
        #expect(world.saved == [a] && done)
        world.saver.load(nil)
    }

    @Test func flushAnswersWhenWritten() {
        let world = World()
        world.turn(a)
        nonisolated(unsafe) var answers = 0
        world.saver.flush { answers += 1 }
        #expect(answers == 0 && world.copies == 1 && world.timers.allSatisfy { $0.cancelled })
        world.write()
        #expect(answers == 1)
        // Nothing is due: it answers at once.
        world.saver.flush { answers += 1 }
        #expect(answers == 2 && world.copies == 1)
    }

    @Test func anUnchangedPointIsNotWrittenAgain() {
        let world = World()
        world.turn(a)
        world.wait()
        world.write()
        world.request(a, .readAhead)
        world.wait()
        #expect(world.copies == 1)
        world.mark = "b"
        world.request(a, .readAhead)
        world.wait()
        #expect(world.copies == 2)
    }

    @Test func aFailedWriteIsTriedAgain() {
        struct Failed: Error {}
        let world = World()
        world.buildFails = Failed()
        world.turn(a)
        world.wait()
        world.write()
        world.buildFails = nil
        world.request(a, .readAhead)
        world.wait()
        world.write()
        #expect(world.saved == [a])
    }

    @Test func aSecondSaveWaitsForTheFirst() {
        let world = World()
        world.turn(a)
        world.wait()
        world.mark = "b"
        world.request(a, .readAhead)
        world.wait()
        #expect(world.copies == 1 && world.jobs.count == 1)
        world.write()
        #expect(world.copies == 2 && world.saved == [a, a])
    }

    @Test func aRequestDoesNotWaitForAWriteSoThatPointIsDropped() {
        let world = World()
        world.turn(a)
        world.wait()                  // a is being written
        world.mark = "b"
        world.request(b)
        world.request(UUID())         // b's state goes: no second copy
        #expect(world.copies == 1)
    }

    @Test func aForgottenChatIsNeverWritten() {
        let world = World()
        world.turn(a)
        world.saver.forget(a)
        world.wait()
        world.request(b)
        world.turn(a)   // saves b, and keeps nothing of a
        world.wait()
        world.write()
        world.saver.flush {}
        #expect(world.saved == [b])

        // Forgotten while its write waits.
        let c = UUID()
        world.turn(c)
        world.wait()
        #expect(world.copies == 2)
        world.saver.forget(c)
        world.write()
        #expect(!world.saved.contains(c))
    }

    @Test func noSaveWhenMemoryIsShort() {
        let world = World()
        world.enoughMemory = false
        world.turn(a)
        world.wait()
        #expect(world.copies == 0)
    }

    @Test func memoryIsShortAbovePressureLevelNormalOrWithoutRoomForTwoCopies() {
        #expect(ChatSaver.enoughMemory(pressure: 1, free: 200, copy: 100))
        #expect(!ChatSaver.enoughMemory(pressure: 2, free: 1000, copy: 100))
        #expect(!ChatSaver.enoughMemory(pressure: 4, free: 1000, copy: 100))
        #expect(!ChatSaver.enoughMemory(pressure: 1, free: 199, copy: 100))
    }

    @Test func aChatOverHalfTheLimitIsNotCopied() {
        let world = World()
        world.size = 501
        world.turn(a)
        world.wait()
        #expect(world.copies == 0)
        world.size = 500
        world.request(a, .readAhead)
        world.wait()
        #expect(world.copies == 1)
    }

    @Test func theStartIsWrittenForNoChat() {
        let world = World()
        world.hasStart = true
        world.turn(a)
        world.wait()
        world.write()
        #expect(world.saved == [nil, a])
    }

    @Test func turningSavingOffDropsWhatWaits() {
        let world = World()
        world.turn(a)
        world.saver.setOn(false)
        world.wait()
        world.saver.flush {}
        #expect(world.copies == 0 && world.drops >= 1 && !world.saver.isOn)
        world.saver.setOn(true)
        world.turn(a)
        world.wait()
        #expect(world.copies == 1)
    }

    /// A quit's flush can come before the `turnEnded` of the read-ahead it cancelled.
    @Test func flushSavesATurnNobodySaidWasOver() {
        let afterAReply = World()
        afterAReply.request(a)
        afterAReply.saver.flush {}
        #expect(afterAReply.asked == [.checkpoint] && afterAReply.copies == 1)

        // In the middle of a tool turn: its start, not where it happens to be.
        let midTurn = World()
        midTurn.request(a)
        midTurn.request(a, .later)
        midTurn.saver.flush {}
        #expect(midTurn.asked == [.turnStart] && midTurn.copies == 1)

        let cancelledReadAhead = World()
        cancelledReadAhead.request(a)
        cancelledReadAhead.request(a, .later)
        cancelledReadAhead.request(a, .readAhead, finished: false)
        cancelledReadAhead.saver.flush {}
        cancelledReadAhead.write()
        #expect(cancelledReadAhead.asked == [.turnStart] && cancelledReadAhead.saved == [a])
        // Its `turnEnded`, coming late, writes nothing more.
        cancelledReadAhead.saver.turnEnded(a)
        cancelledReadAhead.wait()
        #expect(cancelledReadAhead.copies == 1)
    }

    @Test func savingOffAnswersOnceNoWriteIsUnderWay() {
        let world = World()
        nonisolated(unsafe) var answers = 0
        world.saver.setOn(false) { answers += 1 }
        #expect(answers == 1)
        world.saver.setOn(true)
        world.hasStart = true
        world.turn(a)
        world.wait()
        world.saver.setOn(false) { answers += 1 }
        #expect(answers == 1)
        world.write()
        #expect(answers == 2 && world.saved.isEmpty)
    }

    @Test func aRefusedLayoutTurnsSavingOffUntilTheNextLoad() {
        let world = World()
        world.buildFails = SeqState.Problem.layout("odd")
        world.turn(a)
        world.wait()
        world.write()
        #expect(!world.saver.isOn && world.saved.isEmpty)
        world.saver.setOn(true)
        #expect(!world.saver.isOn)
        world.saver.load(ChatSaver.Source(checkpoints: true, limitBytes: 1, offer: { _, _ in nil }, drop: {}, store: { _, _ in }))
        #expect(world.saver.isOn)
    }

    // MARK: - Which point a chat keeps

    private func keptAfter(_ world: World, _ requests: () -> Void) -> KeptPoint? {
        requests()
        world.saver.turnEnded(a)
        world.asked = []
        world.wait()
        return world.asked.last
    }

    @Test func noToolsKeepsTheCheckpoint() {
        let world = World()
        #expect(keptAfter(world) { world.request(a) } == .checkpoint)
    }

    @Test func toolsWithAFinishedReadAheadKeepItsCheckpoint() {
        let world = World()
        world.request(a)
        world.request(a, .later)
        world.saver.turnEnded(a)
        world.request(a, .readAhead)
        world.asked = []
        world.wait()
        #expect(world.asked == [.checkpoint])
    }

    @Test func toolsWithoutAReadAheadKeepTheTurnsStart() {
        let world = World()
        #expect(keptAfter(world) { world.request(a); world.request(a, .later) } == .turnStart)
        world.write()
        // A read-ahead cut short is not a finished one.
        world.request(a, .readAhead, finished: false)
        world.asked = []
        world.wait()
        #expect(world.asked == [.turnStart])
    }

    @Test func aModelWithoutCheckpointsKeepsEverything() {
        let world = World(checkpoints: false)
        #expect(keptAfter(world) { world.request(a); world.request(a, .later) } == .everything)
    }

    @Test func aCancelledReplyKeepsItsPoint() {
        let world = World()
        #expect(keptAfter(world) { world.request(a, finished: false) } == .checkpoint)
    }

    @Test func aFailedReplyKeepsNothing() {
        let world = World()
        world.request(a, failed: true)
        world.saver.turnEnded(a)
        world.wait()
        world.request(b)
        #expect(world.copies == 0 && world.timers.isEmpty)
    }

    @Test func theTurnsStartIsKeptBeforeItsSecondPromptOnly() {
        let world = World()
        #expect(!world.request(a))
        #expect(world.request(a, .later))
        #expect(!world.request(a, .later))
        #expect(!world.request(a))
        // Not for a turn whose first prompt this chat's state no longer holds.
        world.request(b)
        #expect(!world.request(a, .later))
        #expect(!world.request(a, .later))
    }
}
