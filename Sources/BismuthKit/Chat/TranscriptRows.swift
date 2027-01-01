// Adapted from Alloy TranscriptRows.swift at ff5563e
import BismuthCore
import Foundation
import MetalUI
import MetalUIMarkdown

/// One row of the transcript's lazy stack. Every block is one row, except an assistant reply: it becomes one row per
/// top-level Markdown block, so the lazy stack builds and paints only the pieces on screen.
enum TranscriptRow: Identifiable {
    case block(ChatBlock)
    /// Neighbouring thinking and tool blocks, which share lines.
    case steps([ChatBlock])
    /// A piece of the reply `blockID`. The block is nil only for an empty reply, which keeps its piece-0 row.
    case replyPiece(blockID: String, block: MarkdownBlock?)
    /// The time above block `id`; `withDay` on the first one of a day.
    case time(id: String, date: Date, withDay: Bool)
    /// The Answer again action under the last assistant reply `blockID`.
    case rerun(blockID: String?)
    /// The notice that paused a reply, with Continue and Stop; it stands in the notice's place.
    case loopPause(noticeID: String, text: String)
    /// The notice of a reached limit, with its time; it stands in the notice's place.
    case limit(LimitNotice)
    /// The task card or its closed chip, after the last sent message, so above the reply to it.
    case taskCard
    /// What the reply waits for, after the last block.
    case working(WorkingState)
    /// A message waiting behind the reply, then the one line under the waiting ones.
    case queued(QueuedMessage)
    case queueLabel(Int)

    /// The block's id; the reply's id for piece 0; `<blockID>-md<id>` for later pieces.
    var id: String {
        switch self {
        case .block(let block): block.id
        case .steps(let blocks): "steps-\(blocks.first?.id ?? "")"
        case .replyPiece(let blockID, let block):
            if let block, block.id != 0 { "\(blockID)-md\(block.id)" } else { blockID }
        case .time(let id, _, _): "time-\(id)"
        case .rerun: "rerun"
        case .loopPause(let noticeID, _): "loop-pause-\(noticeID)"
        case .limit(let notice): notice.noticeID
        case .taskCard: "task-card"
        case .working: "working"
        case .queued(let item): "queued-\(item.id)"
        case .queueLabel: "queue-label"
        }
    }

    /// The transcript's rows. A reply's document comes from the shared `cache`, which appends while a reply streams.
    /// While `replying`, the place of Answer again stands at the end already, so the reply's end moves nothing.
    @MainActor
    static func rows(_ blocks: [ChatBlock], cache: MarkdownCache, rerunAfter: String? = nil,
                     replying: Bool = false, pauseAfter: String? = nil, taskCard: Bool = false,
                     working: WorkingState? = nil, times: [String: Date] = [:],
                     queued: [QueuedMessage] = [], limit: LimitNotice? = nil) -> [TranscriptRow] {
        var out: [TranscriptRow] = []
        out.reserveCapacity(blocks.count)
        let marks = times.isEmpty ? [] : TimeMarks.rows(blocks, times: times)
        var marked: Date?
        // A compaction after the reply stands below Answer again, which repeats the reply and not the compaction.
        let cut = working == nil ? compactionAfterReply(blocks) : nil
        var cutRow: Int?
        for block in blocks {
            if block.id == cut { cutRow = out.count }
            if marks.contains(block.id), let date = times[block.id] {
                let withDay = marked.map { !Calendar.current.isDate(date, inSameDayAs: $0) } ?? true
                out.append(.time(id: block.id, date: date, withDay: withDay))
                marked = date
            }
            if let pauseAfter, case .notice(let id, _, let text) = block, id == pauseAfter {
                out.append(.loopPause(noticeID: id, text: text))
                continue
            }
            if let limit, block.id == limit.noticeID {
                out.append(.limit(limit))
                continue
            }
            guard case .assistantText(let id, let text, _) = block else {
                out.append(.block(block))
                continue
            }
            let pieces = cache.document(for: id, text: text).blocks
            if pieces.isEmpty { out.append(.replyPiece(blockID: id, block: nil)) }
            for piece in pieces { out.append(.replyPiece(blockID: id, block: piece)) }
        }
        // Messages waiting behind a running reply are sent when it ends, so it keeps no place for "Answer again". An idle
        // chat can hold a queue too, and there the icon is wanted.
        let rerun = replying ? queued.isEmpty : rerunAfter != nil
        var cutAt = rerun ? cutRow : nil
        if taskCard {
            let place = cardPlace(out)
            if let cut = cutAt, place <= cut { cutAt = cut + 1 }
            out.insert(.taskCard, at: place)
        }
        if let working { out.append(.working(working)) }
        if rerun { out.insert(.rerun(blockID: rerunAfter), at: cutAt ?? out.count) }
        if !queued.isEmpty {
            out += queued.map(TranscriptRow.queued)
            out.append(.queueLabel(queued.count))
        }
        return joiningSteps(out)
    }

    /// Where the task card stands: directly after the last sent message, so it keeps its place while the reply to it
    /// comes. With none in view (after a compaction), before the first block of the last reply.
    private static func cardPlace(_ rows: [TranscriptRow]) -> Int {
        var sent: Int?
        for (i, row) in rows.enumerated() {
            if case .block(.user) = row { sent = i }
        }
        if let sent { return sent + 1 }
        func replies(_ row: TranscriptRow) -> Bool {
            switch row {
            case .time, .block(.compaction), .block(.notice): false
            default: true
            }
        }
        guard var first = rows.lastIndex(where: replies) else { return rows.count }
        while first > 0, replies(rows[first - 1]) { first -= 1 }
        return first
    }

    /// The most steps one row holds, so a long run of tool calls stays lazy.
    static let stepsPerRow = 24

    private static func joiningSteps(_ rows: [TranscriptRow]) -> [TranscriptRow] {
        var out: [TranscriptRow] = []
        out.reserveCapacity(rows.count)
        for row in rows {
            guard case .block(let block) = row, isStep(block) else {
                out.append(row)
                continue
            }
            if case .steps(var blocks)? = out.last, blocks.count < stepsPerRow {
                out.removeLast()
                blocks.append(block)
                out.append(.steps(blocks))
            } else {
                out.append(.steps([block]))
            }
        }
        return out
    }

    private static func isStep(_ block: ChatBlock) -> Bool {
        switch block {
        case .thinking, .tool: true
        default: false
        }
    }

    /// The first compaction after the last reply's words, when only compactions and notices follow them.
    private static func compactionAfterReply(_ blocks: [ChatBlock]) -> String? {
        var first: String?
        for block in blocks.reversed() {
            switch block {
            case .compaction(let id, _): first = id
            case .notice: continue
            case .assistantText: return first
            default: return nil
            }
        }
        return nil
    }
}

/// Where a row stands among its neighbours.
struct RowPlace: Equatable {
    /// The space above the row.
    var top: Float = 0
    /// The last bubble of one side's run: its corner nearest the sender is small.
    var lastOfRun = false
    /// A part of a reply's bubble that the bubble goes on above or below.
    var joinedAbove = false
    var joinedBelow = false
}

extension TranscriptRow {
    /// The side a row is on; nil for a line across the chat, which ends a run.
    private var side: BubbleSide? {
        switch self {
        case .block(.user): .sent
        case .block(.compaction), .time, .queued, .queueLabel: nil
        default: .reply
        }
    }

    /// A step that is drawn as a bubble: it asks for an OK, shows frames, or is opened.
    static func isBubble(step: ChatBlock, opened: (ChatBlock) -> Bool) -> Bool {
        if case .tool(_, let record) = step, drawsBubble(record) { return true }
        return opened(step)
    }

    /// Whether a closed step has a bubble of its own: the question, or its frames.
    private static func drawsBubble(_ record: ToolBlockRecord) -> Bool {
        record.status == .awaitingApproval || record.clip != nil && record.pictureHidden != true
    }

    private func isBubble(opened: (ChatBlock) -> Bool) -> Bool {
        switch self {
        case .block(.user), .loopPause, .limit, .working: true
        case .steps(let steps): steps.contains { Self.isBubble(step: $0, opened: opened) }
        case .replyPiece(_, let block):
            if let block { block.kind != .thematicBreak } else { false }
        default: false
        }
    }

    /// A step or thinking chip.
    private func isChip(opened: (ChatBlock) -> Bool) -> Bool {
        switch self {
        case .steps: !isBubble(opened: opened)
        case .block(.notice): true
        default: false
        }
    }

    /// A piece of a reply with something to draw.
    private var isReplyPart: Bool { if case .replyPiece(_, .some) = self { true } else { false } }

    private var isEmpty: Bool { if case .replyPiece(_, nil) = self { true } else { false } }

    /// Each row's place, in `rows`' order.
    static func places(_ rows: [TranscriptRow], opened: (ChatBlock) -> Bool = { _ in false }) -> [RowPlace] {
        var places = [RowPlace](repeating: RowPlace(), count: rows.count)
        var previous: TranscriptRow?
        var previousIndex = 0
        for (i, row) in rows.enumerated() where !row.isEmpty {
            if let previous, previous.isReplyPart, row.isReplyPart {
                // Neighbouring parts are one bubble; the room between them is inside it.
                places[previousIndex].joinedBelow = true
                places[i].joinedAbove = true
            } else if let previous {
                places[i].top = switch (previous, row) {
                case (_, .queueLabel): 6
                case (.queued, .queued): 3
                case (.rerun, .queued): 3
                case (_, .queued): 8
                case (_, .time): 20
                case (.time, _): 10
                case (_, .rerun): 3
                case (.block(.compaction), _), (_, .block(.compaction)): 12
                default:
                    if previous.side != row.side { 12 } else if previous.isChip(opened: opened) && row.isChip(opened: opened) { 6 } else { 3 }
                }
            }
            previous = row
            previousIndex = i
        }
        var run: BubbleSide?
        var tailTaken = false
        for i in rows.indices.reversed() {
            let side = rows[i].side
            if side != run { run = side; tailTaken = false }
            let joined = places[i].joinedAbove || places[i].joinedBelow
            if side != nil, !tailTaken, joined || rows[i].isBubble(opened: opened) {
                places[i].lastOfRun = true
                tailTaken = true
            }
        }
        return places
    }
}

/// One top-level Markdown block of a reply: a bubble, or the part of one that neighbouring blocks draw together. Each
/// draws its own stretch of the fill, so the lazy stack still builds only what is on screen. Piece 0 is identified `block-<reply id>`, the others
/// `block-<reply id>-md<block id>`. Equatable on the stored values, so a streaming token re-runs only the last piece.
/// The space above it is its own, without a wrapper: this is the row that is built for every word.
struct ReplyPiece: Component, @MainActor Equatable {
    let blockID: String
    let block: MarkdownBlock?
    var imageProvider: AnswerImageProvider?
    var opener = LinkOpener.standard
    var lastOfRun = false
    var top: Float = 0
    var joinedAbove = false
    var joinedBelow = false

    /// Counts `content` builds, for the streaming tests.
    @MainActor static var buildCount = 0
    @MainActor private static func noteBuild() { buildCount += 1 }

    static func == (l: ReplyPiece, r: ReplyPiece) -> Bool {
        l.blockID == r.blockID && l.block == r.block && l.imageProvider === r.imageProvider && l.opener === r.opener
            && l.lastOfRun == r.lastOfRun && l.top == r.top && l.joinedAbove == r.joinedAbove && l.joinedBelow == r.joinedBelow
    }

    var content: some ElementGroup {
        let _ = Self.noteBuild()
        let identifier = "block-\(TranscriptRow.replyPiece(blockID: blockID, block: block).id)"
        let blockID = blockID, lastOfRun = lastOfRun, opener = opener
        let joinedAbove = joinedAbove, joinedBelow = joinedBelow
        // A joined part starts inside the one above; see ``BubbleMetrics/joinPadding``.
        let above = Edges(top: Pixels(joinedAbove ? -BubbleMetrics.joinOverlap : top), right: Pixels(0), bottom: Pixels(0),
                          left: Pixels(0))
        if let block {
            // A rule alone has no bubble; among other parts it lies inside theirs.
            if block.kind == .thematicBreak, !joinedAbove, !joinedBelow {
                VStack(alignment: .leading, spacing: 0) { MarkdownTopBlock(blockID: blockID, block: block, opener: opener).equatable() }
                    .padding(inset(0, 4))
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier(identifier)
                    // As wide as a bubble at most, not the column.
                    .bubbleWidth()
                    .padding(above)
            } else {
                // Code has its own box in the bubble (with Copy in its corner), so it needs less room around it.
                let (side, edge): (Float, Float) = if case .codeBlock = block.kind { (8, 8) } else {
                    (BubbleMetrics.paddingH, BubbleMetrics.paddingV)
                }
                let padding = Edges(top: Pixels(joinedAbove ? BubbleMetrics.joinPadding : edge), right: Pixels(side),
                                    bottom: Pixels(joinedBelow ? BubbleMetrics.joinPadding : edge), left: Pixels(side))
                VStack(alignment: .leading, spacing: 0) {
                    MarkdownTopBlock(blockID: blockID, block: block, imageProvider: imageProvider, opener: opener).equatable()
                }
                .padding(padding)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(alignment: .center) {
                    BubbleShape.shape(.reply, lastOfRun: lastOfRun, joinedAbove: joinedAbove, joinedBelow: joinedBelow)
                        .fill(Color.bubbleFill)
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(identifier)
                .bubbleWidth()
                .padding(above)
            }
        } else {
            // An empty reply keeps its identifier.
            VStack(spacing: 0) {}
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(identifier)
        }
    }
}

/// The time above a message.
struct TimeRow: Component, @MainActor Equatable {
    let id: String
    let date: Date
    let withDay: Bool
    /// The host's day count, so "Today" is written again after midnight or a change of time zone or locale.
    var day = 0

    /// Counts `content` builds, for the streaming tests.
    @MainActor static var buildCount = 0
    @MainActor private static func noteBuild() { buildCount += 1 }

    var content: some ElementGroup {
        let _ = Self.noteBuild()
        VStack(spacing: 0) {
            Text(verbatim: TimeMarks.label(date, withDay: withDay)).font(size: 11).foregroundColor(.mutedInk)
                .accessibilityIdentifier("time-\(id)")
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }
}
