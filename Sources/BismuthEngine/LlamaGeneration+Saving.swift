import BismuthCore
import BismuthEngineCommon
import Foundation
import llama

/// What one request can restore from and keep copies for. Nil while nothing is saved.
struct SaveTarget {
    var store: SavedChatStore
    var key: SaveKey
    /// Nil for a request without a chat: only a start may be used, and nothing is kept.
    var chat: UUID?
    var limitBytes: Int
    /// Renders the prompt with a different first message, to find where the start ends; nil when no start is noted.
    var startProbe: (@Sendable () -> String)?
    /// The cut mark of the request's prompts (ControlTokenGuard).
    var mark: Unicode.Scalar?
}

/// A point noted before the state moved past it; its rows are cut from the state at the next save.
struct HeldPoint {
    var chat: UUID
    var items: [PromptItem]
    /// The part that only fits this position.
    var fixed: Data
    var mark: DraftMark?
    /// The whole cache of a drafter that can't be cut.
    var draft: Data?
    /// What the point takes on disk.
    var size: Int
}

/// Where each chat's start ended when it was last looked for: a read that begins past it needs no second render.
struct StartEnds {
    private var ends: [UUID: Int] = [:]

    /// Where to split the read to note the start; `probe` is only asked when the start may lie ahead.
    mutating func cut(chat: UUID, items: [PromptItem], reused: Int, probe: () throws -> [llama_token]) rethrows -> Int? {
        if let known = ends[chat], reused >= known { return nil }
        let other = try probe()
        ends[chat] = max(1, LlamaGeneration.sharedEnd(items: items, probe: other))
        return LlamaGeneration.startEnd(items: items, probe: other, reused: reused)
    }
}

/// llama.cpp's saved state of one sequence, as bytes.
enum ContextState {
    static let fixedOnly = llama_state_seq_flags(LLAMA_STATE_SEQ_FLAGS_PARTIAL_ONLY)

    static func size(_ context: OpaquePointer, sequence: llama_seq_id, flags: llama_state_seq_flags = 0) -> Int {
        llama_state_seq_get_size_ext(context, sequence, flags)
    }

    /// The bytes of the part that only fits one position, without the 8 bytes in front of it.
    static func fixedBytes(_ context: OpaquePointer, sequence: llama_seq_id) -> Int {
        max(0, size(context, sequence: sequence, flags: fixedOnly) - 8)
    }

    static func copy(_ context: OpaquePointer, sequence: llama_seq_id, flags: llama_state_seq_flags = 0) -> Data? {
        let count = size(context, sequence: sequence, flags: flags)
        guard count > 0 else { return nil }
        return try? Pages.data(count) {
            let bytes = $0.bindMemory(to: UInt8.self).baseAddress
            guard llama_state_seq_get_data_ext(context, bytes, count, sequence, flags) == count else { throw Pages.Failed() }
        }
    }

    static func set(_ context: OpaquePointer, _ data: Data, sequence: llama_seq_id) -> Bool {
        data.withUnsafeBytes {
            llama_state_seq_set_data_ext(context, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, sequence, 0)
        } == data.count && !data.isEmpty
    }
}

/// How a point of a saved state becomes the store's files and back.
enum SavedState {
    /// `SavedPoint.layout`.
    struct Layout: Codable {
        var model: SeqState.Layout
        /// The layout of a drafter's cache that can be cut.
        var drafter: SeqState.Layout?
        /// The size of that cache's part that can't be cut, which a run of pieces does not bring.
        var drafterFixed = 0
    }

    /// A drafter's part of a point.
    enum Draft {
        case none
        case cut(SeqState, fixed: Data)
        /// A cache that only keeps a window of recent positions.
        case whole(Data)
    }

    /// The save of `items`, the first `positions` positions of `model`.
    static func pendingSave(items: [SavedItem], positions: Int, key: SaveKey, model: SeqState, fixed: Data, draft: Draft,
                            hidden: [Float]) throws -> PendingSave {
        let pieces = PieceHash.pieces(items, key: key)
        let end = pieces.last?.positions.upperBound ?? 0
        guard let hash = PieceHash.prefix(items, positions: positions), end <= positions else {
            throw SeqState.Problem.layout("the items do not end at the point")
        }
        var layout = Layout(model: model.layout)
        var drafter: SeqState?
        var drafterTail: Data?
        switch draft {
        case .none: break
        case .whole(let data): drafterTail = data
        case .cut(let state, let stateFixed):
            drafter = state
            (layout.drafter, layout.drafterFixed) = (state.layout, stateFixed.count)
            // The length of the cells, the cells, then what can't be cut.
            let cells = try state.cut(end..<positions)
            let length = withUnsafeBytes(of: UInt32(cells.count).littleEndian) { Data($0) }
            drafterTail = try Pages.joined([length, cells, stateFixed])
        }
        let point = SavedPoint(itemsHash: hash, positions: positions, pieces: pieces.map(\.hash),
                               layout: try JSONEncoder().encode(layout), drafterState: hidden)
        let cutting = drafter
        return PendingSave(point: point, ranges: pieces.map(\.positions), tail: try model.cut(end..<positions), fixed: fixed,
                           drafterTail: drafterTail, hasDrafterRows: cutting != nil,
                           cut: { (try model.cut($0), try cutting?.cut($0)) })
    }

    /// The blobs `llama_state_seq_set_data` takes. No drafter blob when the save holds none that fits.
    static func joined(_ found: FoundSave, windowed: Bool) throws -> (model: Data, drafter: Data?) {
        guard let layout = try? JSONDecoder().decode(Layout.self, from: found.point.layout) else {
            throw SeqState.Problem.layout("unreadable layout")
        }
        let model = try SeqState.join(layout: layout.model,
                                      cuts: found.pieces.map(\.model) + (found.tail.isEmpty ? [] : [found.tail]),
                                      fixed: found.fixed)
        if windowed { return (model, found.drafterTail) }
        var cuts = found.pieces.compactMap(\.drafter)
        guard let drafter = layout.drafter, cuts.count == found.pieces.count else { return (model, nil) }
        var fixed = Data()
        if let tail = found.drafterTail {
            guard tail.count >= 4 else { throw SeqState.Problem.layout("short drafter part") }
            let count = Int(UInt32(littleEndian: tail.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }))
            guard count <= tail.count - 4 else { throw SeqState.Problem.layout("short drafter part") }
            if count > 0 { cuts.append(tail.dropFirst(4).prefix(count)) }
            fixed = tail.dropFirst(4 + count)
        } else if !found.tail.isEmpty || layout.drafterFixed > 0 {
            return (model, nil)
        }
        guard !cuts.isEmpty else { return (model, nil) }
        return (model, try SeqState.join(layout: drafter, cuts: cuts, fixed: fixed))
    }
}

extension LlamaGeneration {
    /// The fewest positions a restore has to win, and a start has to have.
    static let restoreMinimum = 1000

    static func savedItems(_ items: ArraySlice<PromptItem>) -> [SavedItem] {
        items.map {
            switch $0 {
            case .token(let token): .token(token)
            case .image(let id, let positions): .picture(id: id, positions: positions)
            }
        }
    }

    /// The messages with the first user message replaced by a different one: the two prompts part where it begins.
    static func startProbe(_ messages: [WireMessage]) -> [WireMessage]? {
        guard let index = messages.firstIndex(where: { $0.role == "user" }) else { return nil }
        var other = messages
        other[index].content = messages[index].content.hasPrefix("#") ? "%" : "#"
        other[index].imagePaths = nil
        other[index].clips = nil
        return other
    }

    /// Where the start of `items` ends, when it is long enough to keep and the read begins before it.
    static func startEnd(items: [PromptItem], probe: [llama_token], reused: Int) -> Int? {
        let end = sharedEnd(items: items, probe: probe)
        return end >= restoreMinimum && end > reused ? end : nil
    }

    /// Where the part `items` has in common with the probe ends, less the margin for tokenizer merges.
    static func sharedEnd(items: [PromptItem], probe: [llama_token]) -> Int {
        var common = 0
        while common < min(items.count, probe.count), items[common] == .token(probe[common]) { common += 1 }
        // Only tokens so far, so items and positions are the same count.
        return common - cardHeaderMargin
    }

    /// Where to split this prompt's read to note the start; nil when there is nothing to note.
    func startCut(_ items: [PromptItem], reused: Int) throws -> Int? {
        guard let target = saving, let chat = target.chat, let render = target.startProbe,
              Self.positionCount(of: items[...]) > Self.restoreMinimum + Self.cardHeaderMargin,
              let end = try startEnds.cut(chat: chat, items: items, reused: reused, probe: { try tokenize(render(), mark: target.mark) }),
              let hash = PieceHash.prefix(Self.savedItems(items[0..<end]), positions: end),
              !target.store.hasStart(hash, key: target.key, drafter: drafter != nil, rows: drafter?.isWindowed == false)
        else { return nil }
        return end
    }

    /// How long a step of saving or restoring took, on the debug lines.
    static func timed<T>(_ what: @autoclosure () -> String, _ work: () throws -> T) rethrows -> T {
        guard debug else { return try work() }
        let started = ContinuousClock.now
        let result = try work()
        diagnostic("saved chats: \(what()) in \(String(format: "%.1f", started.duration(to: .now).seconds * 1000)) ms")
        return result
    }

    // MARK: - Noting points

    /// What the drafter's part of a point takes, and its copy when it can't be cut.
    private func draftPart(at positions: Int) -> (size: Int, copy: Data?) {
        guard let drafter, drafter.covers(positions) else { return (0, nil) }
        guard drafter.isWindowed else { return (ContextState.size(drafter.context, sequence: 0), nil) }
        let copy = drafter.copyState(upTo: positions)
        return (copy?.count ?? 0, copy)
    }

    /// The point at the end of `items`, which `sequence` holds exactly; nil when it is not worth or not safe to copy.
    private func held(_ items: [PromptItem], sequence: llama_seq_id, mark: DraftMark?, draft: (size: Int, copy: Data?)) -> HeldPoint? {
        guard let target = saving, let chat = target.chat else { return nil }
        let size = ContextState.size(context, sequence: sequence) + draft.size
        guard size <= target.limitBytes / 2,
              ChatSaver.hasMemory(ContextState.fixedBytes(context, sequence: sequence)),
              let fixed = Self.timed("noted a point of \(items.count) items", {
                  ContextState.copy(context, sequence: sequence, flags: ContextState.fixedOnly)
              }) else { return nil }
        return HeldPoint(chat: chat, items: items, fixed: fixed.dropFirst(8), mark: mark, draft: draft.copy, size: size)
    }

    /// Notes the checkpoint of a turn's first prompt, before the second replaces it.
    func keepTurnStart() {
        guard owner == saving?.chat, let items = checkpointItems else { return }
        // The drafter has moved on: a cache that can be cut is at least as large now as it will be cut to.
        let live = drafter.flatMap { !$0.isWindowed && checkpointMark != nil ? ContextState.size($0.context, sequence: 0) : nil }
        turnStart = held(items, sequence: Self.checkpointSeq, mark: checkpointMark,
                         draft: (checkpointDraft?.count ?? live ?? 0, checkpointDraft))
    }

    /// Notes the start as the read passes it: sequence 0 holds exactly `items`.
    func keepStart(_ items: ArraySlice<PromptItem>, positions: Int) {
        let mark = drafter.flatMap { $0.covers(positions) ? $0.mark() : nil }
        start = held(Array(items), sequence: 0, mark: mark, draft: draftPart(at: positions))
    }

    func dropHeldPoints() {
        (turnStart, start) = (nil, nil)
    }

    // MARK: - Copying out

    /// Whether a point is worth saving. While a drafter runs, one without its part (the rows, or the whole cache) would be
    /// put back with the drafter empty, which then follows nothing, so no later save would hold the part either. Without a
    /// mark the drafter could not follow anyway.
    static func keepsGuessing(drafting: Bool, marked: Bool, rows: Bool, whole: Bool) -> Bool {
        !drafting || !marked || rows || whole
    }

    /// What a save of `chat` would write; nil when there is nothing to, or the state is not its. A checkpoint that can't be
    /// saved gives way to the turn's start.
    func saveOffer(_ kept: KeptPoint, chat: UUID, key: SaveKey) -> SaveOffer? {
        offer(kept, chat: chat, key: key) ?? (kept == .checkpoint ? offer(.turnStart, chat: chat, key: key) : nil)
    }

    private func offer(_ kept: KeptPoint, chat: UUID, key: SaveKey) -> SaveOffer? {
        guard owner == chat else { return nil }
        let items: [PromptItem]
        let sequence: llama_seq_id
        var fixed: Data?
        let mark: DraftMark?
        var whole: Data?
        var size: Int?
        switch kept {
        case .everything:
            guard !cachedItems.isEmpty else { return nil }
            (items, sequence) = (cachedItems, 0)
            let positions = Self.positionCount(of: items[...])
            mark = drafter.flatMap { $0.covers(positions) ? $0.mark() : nil }
            if drafter?.isWindowed == true { whole = drafter?.copyState(upTo: positions) }
        case .checkpoint:
            // A prefix of what was read last.
            guard let checkpointItems, cachedItems.starts(with: checkpointItems) else { return nil }
            (items, sequence) = (checkpointItems, Self.checkpointSeq)
            (mark, whole) = (checkpointMark, checkpointDraft)
        case .turnStart:
            guard let point = turnStart, point.chat == chat else { return nil }
            if checkpointItems?.starts(with: point.items) == true {
                sequence = Self.checkpointSeq
            } else if cachedItems.starts(with: point.items) {
                sequence = 0
            } else {
                turnStart = nil
                return nil
            }
            (items, fixed, mark, whole, size) = (point.items, point.fixed, point.mark, point.draft, point.size)
        }
        let positions = Self.positionCount(of: items[...])
        let stateBytes = ContextState.size(context, sequence: sequence)
        // A start is written only beside a point that begins with it.
        let begin = start.flatMap { $0.chat == chat && items.starts(with: $0.items) ? $0 : nil }
        // A drafter's cache that can be cut goes along with what it holds the positions of: the point, the start or both.
        let cuttable = drafter.flatMap { $0.isWindowed ? nil : $0 }
        let pointRows = mark != nil && cuttable.map { $0.length >= positions } == true
        guard Self.keepsGuessing(drafting: drafter != nil, marked: mark != nil, rows: pointRows, whole: whole != nil) else {
            return nil
        }
        let startRows = begin.map { begin in begin.mark != nil && cuttable.map { $0.length >= begin.items.count } == true } == true
        let cutting = pointRows || startRows ? cuttable : nil
        let drafterBytes = cutting.map { ContextState.size($0.context, sequence: 0) } ?? whole?.count ?? 0
        // While a drafter runs, a start without its part would take guessing from every chat that begins with it.
        let drafting = drafter != nil
        let saved = Self.savedItems(items[...])
        guard stateBytes > 0, let hash = PieceHash.prefix(saved, positions: positions) else { return nil }
        let hidden = pointRows ? mark?.state ?? [] : []
        let (wholeCopy, ownFixed) = (whole, fixed)
        return SaveOffer(mark: "\(hash) \(pointRows || whole != nil) \(begin?.items.count ?? 0)",
                         size: size ?? stateBytes + drafterBytes, copyBytes: stateBytes + drafterBytes) { [self] in
            let (copied, drafterBlob) = Self.timed("copied \(stateBytes + drafterBytes) bytes") {
                (ContextState.copy(context, sequence: sequence),
                 cutting?.copyState(upTo: pointRows ? positions : begin?.items.count ?? positions))
            }
            // A drafter's copy that failed would leave the save without its part.
            guard let blob = copied, cutting == nil || drafterBlob != nil else {
                throw LlamaEngineError(description: "could not copy the state")
            }
            let fixedBytes = ContextState.fixedBytes(context, sequence: sequence)
            let drafterFixed = cutting.map { ContextState.fixedBytes($0.context, sequence: 0) } ?? 0
            dropHeldPoints()
            return {
                let model = try SeqState(blob, fixedBytes: fixedBytes)
                var rows = SavedState.Draft.none
                if let drafterBlob {
                    let state = try SeqState(drafterBlob, fixedBytes: drafterFixed)
                    rows = .cut(state, fixed: drafterBlob[state.fixed])
                }
                let draft = wholeCopy.map { SavedState.Draft.whole($0) } ?? (pointRows ? rows : SavedState.Draft.none)
                var out: [(save: PendingSave, isStart: Bool)] = []
                if let begin {
                    var part = SavedState.Draft.none
                    if let data = begin.draft {
                        part = .whole(data)
                    } else if startRows {
                        part = rows
                    }
                    if !drafting || begin.draft != nil || startRows {
                        out.append((try SavedState.pendingSave(
                            items: Array(saved.prefix(begin.items.count)), positions: begin.items.count, key: key, model: model,
                            fixed: begin.fixed, draft: part, hidden: begin.mark?.state ?? []), true))
                    }
                }
                out.append((try SavedState.pendingSave(items: saved, positions: positions, key: key, model: model,
                                                       fixed: ownFixed ?? blob[model.fixed], draft: draft, hidden: hidden), false))
                return out
            }
        }
    }

    // MARK: - Putting back

    /// What a restore did: the items and positions sequence 0 now holds (none after one that failed, with everything cleared),
    /// and whether the drafter's cache came with them.
    struct Restore {
        var items = 0
        var positions = 0
        var drafter = false
    }

    /// Puts back from disk what it has of `items` past the `reused` positions memory has. Nil when nothing was touched.
    func restoreSaved(_ items: [PromptItem], reused: Int) -> Restore? {
        guard let target = saving, Self.positionCount(of: items[...]) - reused >= Self.restoreMinimum else { return nil }
        // A save is large to read: not while memory is short already. The exact need is checked below.
        guard ChatSaver.hasMemory(0) else { return nil }
        let least = reused + Self.restoreMinimum
        let search = Self.timed("looked for a save") {
            target.store.find(Self.savedItems(items[...]), chat: target.chat, key: target.key, atLeast: least)
        }
        guard let found = search, found.point.positions >= least else { return nil }
        let positions = found.point.positions
        var count = 0, reached = 0
        while count < items.count, reached < positions {
            reached += Self.positionCount(of: items[count...count])
            count += 1
        }
        // At least one item is left to read, for the logits. The state is put together in memory first.
        let bytes = found.pieces.reduce(found.tail.count + found.fixed.count + (found.drafterTail?.count ?? 0)) {
            $0 + $1.model.count + ($1.drafter?.count ?? 0)
        }
        guard reached == positions, count < items.count, ChatSaver.hasMemory(bytes) else { return nil }
        let memory = llama_get_memory(context)
        let started = ContinuousClock.now
        defer {
            if Self.debug {
                let ms = String(format: "%.1f", started.duration(to: .now).seconds * 1000)
                Self.diagnostic("saved chats: put back \(positions) positions in \(ms) ms")
            }
        }
        do {
            let joined = try SavedState.joined(found, windowed: drafter?.isWindowed ?? false)
            llama_memory_clear(memory, true)
            dropCheckpoint()
            guard ContextState.set(context, joined.model, sequence: 0) else { throw RestoreFailed() }
            if case .token = items[count - 1], llama_memory_seq_pos_max(memory, 0) != llama_pos(positions - 1) {
                throw RestoreFailed()
            }
            var restored = Restore(items: count, positions: positions)
            if let drafter {
                if let data = joined.drafter {
                    let hidden = found.point.drafterState
                    let mark = hidden.isEmpty ? nil : DraftMark(position: positions, state: hidden)
                    guard drafter.restore(data, position: positions, mark: mark) else { throw RestoreFailed() }
                    restored.drafter = true
                } else {
                    drafter.rewind(to: 0, mark: nil)
                }
            }
            if needsCheckpoints {
                takeCheckpoint(items[0..<count], positions: positions)
                guard checkpointItems != nil else { throw RestoreFailed() }
            }
            return restored
        } catch {
            // It passed its checksum and still can't be put back, so it never will be. A lack of memory says nothing about it.
            if !(error is Pages.Failed) { target.store.discard(found) }
            llama_memory_clear(memory, true)
            dropCheckpoint()
            drafter?.rewind(to: 0, mark: nil)
            return Restore()
        }
    }

    private struct RestoreFailed: Error {}
}
