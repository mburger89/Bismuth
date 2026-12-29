import BismuthCore
import BismuthEngineCommon
import Darwin
import Foundation

/// The place a chat keeps, after what its last turn did.
enum KeptPoint: Equatable {
    /// The checkpoint in sequence 1: the only prompt's, or the finished read-ahead's.
    case checkpoint
    /// The checkpoint of the turn's first prompt, copied before the second replaced it.
    case turnStart
    /// All that is in memory: a model without checkpoints.
    case everything
}

/// What a save of the held chat would write.
struct SaveOffer {
    /// Names what it would write, so that the same is not written twice.
    var mark: String
    /// What the chat takes on disk, and what copying it out takes in memory.
    var size: Int, copyBytes: Int
    /// On the generation queue: copies the state out. What it returns cuts and hashes the copy, in the background.
    var copy: () throws -> (@Sendable () throws -> [(save: PendingSave, isStart: Bool)])
}

/// When the chat whose state is in memory is saved, and which point of it: 20 s after its turn, or at once when the state is
/// about to go. One copy at a time, and no request ever waits for a write.
///
/// `starts` and `ends` are called on the generation queue, the rest from anywhere.
final class ChatSaver: @unchecked Sendable {
    /// What a request reads: a turn's first prompt (the user's message), a later one, or the next prompt ahead of time.
    enum Prompt { case first, later, readAhead }

    struct Environment {
        var onGeneration: @Sendable (@escaping @Sendable () -> Void) -> Void
        var background: @Sendable (@escaping @Sendable () -> Void) -> Void
        /// Runs the action after the delay, unless what it returns is called first.
        var after: @Sendable (Duration, @escaping @Sendable () -> Void) -> (@Sendable () -> Void)
        /// Whether there is memory for a copy of that many bytes.
        var hasMemory: @Sendable (Int) -> Bool
    }

    /// The loaded model. `offer` and `drop` run on the generation queue.
    struct Source {
        var checkpoints: Bool
        var limitBytes: Int
        var offer: (KeptPoint, UUID) -> SaveOffer?
        /// Forgets the copies held for a later save.
        var drop: () -> Void
        var store: @Sendable (PendingSave, UUID?) throws -> Void
        /// Whether the chat still has its save: the app's Clear and eviction take them away.
        var onDisk: (UUID) -> Bool = { _ in true }
    }

    static let delay = Duration.seconds(20)

    private struct Held {
        var chat: UUID
        /// Prompts since the turn's first; nil when the first was not read into this state.
        var later: Int?
        var readAhead = false
        var turnOver = false
    }

    private let environment: Environment
    private let lock = NSRecursiveLock()
    private var source: Source?
    /// Counts the loads, so that a write which outlives its own leaves the next one alone.
    private var loads = 0
    /// The app's last word, which a load does not change.
    private var on = true
    private var refused = false
    /// The chat the model's state belongs to.
    private var held: Held?
    /// What is being read now; nil between requests.
    private var running: Prompt?
    /// The turn was said to be over while one of its prompts was being read.
    private var endedWhileReading = false
    private var writing = false
    /// What waits for the write in progress.
    private var waiting: [@Sendable () -> Void] = []
    /// Stops the wait in progress; `epoch` tells a wait that ran out late.
    private var cancelWait: (@Sendable () -> Void)?
    private var epoch = 0
    private var written: [UUID: String] = [:]
    private var forgotten: Set<UUID> = []

    init(_ environment: Environment) {
        self.environment = environment
    }

    var isOn: Bool { lock.withLock { source != nil && on && !refused } }

    /// A model was loaded, or with nil unloaded or one that keeps no chats.
    func load(_ source: Source?) {
        lock.withLock {
            stopWait()
            (self.source, refused, held, running) = (source, false, nil, nil)
            loads += 1
            written = [:]
        }
    }

    /// Off drops what waits; `done` is called once no write is under way.
    func setOn(_ on: Bool, done: @escaping @Sendable () -> Void = {}) {
        lock.withLock {
            self.on = on
            guard !on else { return done() }
            release()
            written = [:]  // the app deletes every save
            if writing { waiting.append(done) } else { done() }
        }
    }

    /// The state's layout is not one this build can cut: no more saves or restores with this load.
    func refuse() {
        lock.withLock {
            guard !refused else { return }
            refused = true
            release()
            EngineState.diagnostic("saved chats are off for this model: its saved state has a layout this build doesn't know")
        }
    }

    /// A request is about to read into the model's state. True when the turn's first checkpoint has to be copied now, before
    /// this prompt replaces it.
    func starts(_ chat: UUID?, _ prompt: Prompt) -> Bool {
        lock.withLock {
            stopWait()
            if held?.chat != chat {
                if held != nil {
                    // The state is about to go. A write in progress keeps this point from being copied.
                    saveDue()
                    release(onGeneration: true)
                }
                held = chat.flatMap { forgotten.contains($0) ? nil : Held(chat: $0) }
            }
            (running, endedWhileReading) = (prompt, false)
            held?.readAhead = false
            switch prompt {
            case .first: held?.later = 0
            case .later: if let later = held?.later { held?.later = later + 1 }
            case .readAhead: break
            }
            // A read-ahead follows the turn, so it leaves it over.
            if prompt != .readAhead { held?.turnOver = false }
            return prompt == .later && held?.later == 1 && isOn
        }
    }

    /// The request is done: `finished` unless cancelled, `failed` when the state went with it.
    func ends(_ prompt: Prompt, finished: Bool, failed: Bool) {
        lock.withLock {
            running = nil
            if failed { return release(onGeneration: true) }
            if prompt == .readAhead { held?.readAhead = finished }
            // A stopped reply's end can be told before it is done here.
            if endedWhileReading, !finished { held?.turnOver = true }
            if held?.turnOver == true { startWait() }
        }
    }

    /// Requests are handled in any order, so this can be the turn before's, arriving while the next one is read: the app
    /// says it only once a reply is done, so it is set aside unless that reply turns out to have been stopped.
    func turnEnded(_ chat: UUID) {
        lock.withLock {
            guard held?.chat == chat else { return }
            switch running {
            case .first, .later: endedWhileReading = true
            case .readAhead: held?.turnOver = true
            case nil:
                held?.turnOver = true
                startWait()
            }
        }
    }

    /// The chat is deleted: nothing of it is written from now on.
    func forget(_ chat: UUID) {
        lock.withLock {
            forgotten.insert(chat)
            if held?.chat == chat { release() }
        }
    }

    /// Saves what is due now, whether or not the turn was said to be over (in the middle of a tool turn that is the turn's
    /// start); `done` is called once it is on disk.
    func flush(_ done: @escaping @Sendable () -> Void) {
        environment.onGeneration { [self] in
            lock.lock()
            defer { lock.unlock() }
            if writing {
                waiting.append { self.flush(done) }
                return
            }
            stopWait()
            saveDue()
            if writing { waiting.append(done) } else { done() }
        }
    }

    // MARK: - Saving

    /// On the generation queue the copies go at once: put in its queue, they would take the next request's with them.
    private func release(onGeneration: Bool = false) {
        stopWait()
        held = nil
        guard let drop = source?.drop else { return }
        if onGeneration { return drop() }
        // Sendable in fact: it is only ever run on the generation queue.
        nonisolated(unsafe) let later = drop
        environment.onGeneration { later() }
    }

    private func stopWait() {
        epoch += 1
        cancelWait?()
        cancelWait = nil
    }

    private func startWait() {
        stopWait()
        let started = epoch
        cancelWait = environment.after(Self.delay) { [weak self] in self?.ranOut(started) }
    }

    private func ranOut(_ started: Int) {
        environment.onGeneration { [weak self] in self?.saveAfterWait(started) }
    }

    private func saveAfterWait(_ started: Int) {
        lock.withLock {
            guard started == epoch, running == nil else { return }
            if writing {
                waiting.append { [weak self] in self?.ranOut(started) }
            } else {
                saveDue()
            }
        }
    }

    /// Copies the held chat's point and hands it to the writer. Called on the generation queue, with the lock held.
    private func saveDue() {
        guard let source, on, !refused, !writing, let held else { return }
        let kept: KeptPoint = !source.checkpoints ? .everything : held.later == 0 || held.readAhead ? .checkpoint : .turnStart
        let chat = held.chat
        let half = source.limitBytes / 2
        guard let offer = source.offer(kept, chat), offer.mark != written[chat] || !source.onDisk(chat),
              offer.size <= half, offer.copyBytes <= half, environment.hasMemory(offer.copyBytes) else {
            // Nothing is written of this state, and the copies noted for it are large.
            return source.drop()
        }
        let build: @Sendable () throws -> [(save: PendingSave, isStart: Bool)]
        do {
            build = try offer.copy()
        } catch {
            if error is SeqState.Problem { refuse() }
            return
        }
        writing = true
        let store = source.store, mark = offer.mark, load = loads
        environment.background { [self] in
            let started = ContinuousClock.now
            var done = false
            do {
                for entry in try build() {
                    if lock.withLock({ loads != load || !on || forgotten.contains(chat) }) { break }
                    try store(entry.save, entry.isStart ? nil : chat)
                }
                done = lock.withLock { on }
            } catch is SeqState.Problem {
                lock.withLock { if loads == load { refuse() } }
            } catch {
                // Nothing is logged: the store's errors can carry paths. The older save stays.
            }
            if LlamaGeneration.debug {
                let ms = Int(started.duration(to: .now).seconds * 1000)
                EngineState.diagnostic("saved chats: wrote \(done ? "a save" : "nothing") in \(ms) ms")
            }
            let next = lock.withLock {
                writing = false
                if done, loads == load { written[chat] = mark }
                defer { waiting = [] }
                return waiting
            }
            for action in next { action() }
        }
    }

    // MARK: - Memory

    static func enoughMemory(pressure: Int32, free: Int, copy: Int) -> Bool {
        pressure == 1 && free / 2 >= copy
    }

    /// The pages that can be had without compressing or swapping: the unused, the purgeable and those a file backs. Speculative
    /// pages are among both the unused and the file's.
    static func droppablePages(free: Int, speculative: Int, purgeable: Int, external: Int) -> Int {
        max(0, free - speculative) + purgeable + external
    }

    /// The memory pressure is normal and twice the copy is free.
    static func hasMemory(_ bytes: Int) -> Bool {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return false }
        var statistics = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &statistics) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { return false }
        let pages = droppablePages(free: Int(statistics.free_count), speculative: Int(statistics.speculative_count),
                                   purgeable: Int(statistics.purgeable_count), external: Int(statistics.external_page_count))
        return enoughMemory(pressure: level, free: pages * Int(getpagesize()), copy: bytes)
    }
}
