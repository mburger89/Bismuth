import BismuthCore
import Foundation
import MetalUI

/// What a step is, for its colour.
enum StepKind: Equatable {
    case shell, web, video, files, other, failed, quiet

    var ink: Color {
        switch self {
        case .shell: .stepGreen
        case .web: .stepCyan
        case .video: .stepYellow
        case .files: .stepOrange
        case .other: .stepYellow
        case .failed: .stepRed
        case .quiet: .mutedInk
        }
    }
}

/// The icon and one or two words a tool step shows while closed.
enum StepChip {
    static let wordLimit = 28

    static func words(_ record: ToolBlockRecord) -> (icon: String, text: String, kind: StepKind) {
        let call = record.call
        var (icon, text, kind) = plain(record)
        switch record.status {
        case .failed, .blocked, .denied:
            kind = .failed
            icon = "exclamationmark.triangle"
            if record.status != .denied {
                if ["web_open", "web_follow", "web_read", "WebFetch"].contains(call.name) { text = "Couldn\u{2019}t open the page" }
                if ["read_file", "Read"].contains(call.name), let file = fileName(call) { text = short("Couldn\u{2019}t read \(file)") }
            }
        case .stopped, .notRun:
            kind = .quiet
        case .awaitingApproval, .waitingForBrowser, .running, .done:
            break
        }
        return (icon, text, kind)
    }

    private static func plain(_ record: ToolBlockRecord) -> (String, String, StepKind) {
        let call = record.call
        func string(_ key: String) -> String {
            if case .string(let value)? = call.arguments[key] { return value }
            return ""
        }
        func named(_ verb: String, _ name: String?, or bare: String) -> String { short(name.map { "\(verb) \($0)" } ?? bare) }
        if let origin = record.origin { return ("puzzlepiece.extension", short("\(origin.server) \(origin.tool)"), .other) }
        // Claude's MCP tools are named `mcp__<server>__<tool>`.
        if call.name.hasPrefix("mcp__") {
            let parts = call.name.dropFirst(5).components(separatedBy: "__")
            return ("puzzlepiece.extension", short(parts.joined(separator: " ")), .other)
        }
        let web = "globe", file = "doc.text"
        let done = record.status == .done
        switch call.name {
        case "run_shell", "Bash": return ("terminal", command(string("command")), .shell)
        case "read_file", "Read": return (file, named("Read", fileName(call), or: "Read a file"), .files)
        case "list_directory", "LS": return ("folder", named("Listed", fileName(call), or: "Listed a folder"), .files)
        // A change is named as done only once it is.
        case "Write": return (file, named(done ? "Wrote" : "Write", fileName(call), or: done ? "Wrote a file" : "Write a file"), .files)
        case "Edit", "MultiEdit", "NotebookEdit": return ("pencil", named(done ? "Edited" : "Edit", fileName(call), or: "Edit"), .files)
        case TaskUpdate.spec.name: return ("checklist", "Updated the task", .other)
        case Recall.spec.name: return ("clock.arrow.circlepath", "Looked back in the chat", .other)
        case "Grep", "Glob": return ("magnifyingglass", "Searched files", .files)
        case "web_search", "WebSearch":
            return (web, record.status == .running && string("query").isEmpty ? "Searching" : "Web search", .web)
        case "web_open", "web_follow", "web_read", "WebFetch":
            return (web, short(URL(string: string("url"))?.host ?? "Web page"), .web)
        case "web_back": return (web, "Went back", .web)
        case "web_look": return (web, "Looked at page", .web)
        case "watch_video":
            let frames = record.clip?.moments.count ?? 0
            return ("film", frames > 0 ? "\(frames) \(frames == 1 ? "frame" : "frames")" : short(ToolBlockView.watchedName(call) ?? "Video"), .video)
        case MCPToolsInUse.findTools: return ("magnifyingglass", "Looked up tools", .other)
        case ChatLog.unreadableCallName: return ("wrench.and.screwdriver", "Unreadable call", .other)
        default: return ("wrench.and.screwdriver", short(call.name), .other)
        }
    }

    /// The tools above in words that say they go on, for the chat list.
    static func doing(_ record: ToolBlockRecord) -> String {
        switch record.call.name {
        case _ where record.origin != nil || record.call.name.hasPrefix("mcp__"): "Using \(name(record))"
        case "read_file", "Read": "Reading a file"
        case "list_directory", "LS": "Listing files"
        case "run_shell", "Bash": "Running a command"
        case "Write": "Writing a file"
        case "Edit", "MultiEdit", "NotebookEdit": "Changing a file"
        case "Grep", "Glob": "Searching files"
        case "web_search", "WebSearch": "Searching the web"
        case "web_open", "web_follow", "web_read", "web_back", "web_look", "WebFetch": "Reading pages"
        case "watch_video": "Watching a video"
        case TaskUpdate.spec.name: "Updating the task"
        case Recall.spec.name: "Looking back in the chat"
        case MCPToolsInUse.findTools: "Looking up tools"
        default: "Using \(name(record))"
        }
    }

    /// An MCP tool's chip words, or a tool the app has no words for by its own name, spelled and cut.
    static func name(_ record: ToolBlockRecord) -> String {
        if record.origin != nil || record.call.name.hasPrefix("mcp__") { return words(record).text }
        return cut(VisibleText.spelledLine(record.call.name))
    }

    static func fileName(_ call: ToolCall) -> String? {
        for key in ["path", "file_path", "notebook_path"] {
            if case .string(let path)? = call.arguments[key], !path.isEmpty {
                return path.split(separator: "/").last.map(String.init) ?? path
            }
        }
        return nil
    }

    /// Programs whose first word says what they do.
    private static let withSubcommand: Set<String> = [
        "brew", "cargo", "docker", "gh", "git", "go", "kubectl", "make", "npm", "pip", "pnpm", "swift", "uv", "xcodebuild", "yarn",
    ]

    /// The program a shell line runs, with its subcommand: `swift build`, `ffmpeg`.
    private static func command(_ line: String) -> String {
        var text = Substring(line.prefix(400))
        if text.hasPrefix("cd "), let then = text.range(of: "&&") { text = text[then.upperBound...] }
        var tokens = text.split(whereSeparator: \.isWhitespace).drop { $0.contains("=") && !$0.hasPrefix("=") }
        guard let first = tokens.popFirst() else { return "Command" }
        // An operator written against the program is not part of its name.
        let program = first.prefix { !";|&".contains($0) }
        var words = String(program.split(separator: "/").last ?? program)
        if withSubcommand.contains(words) || words == "sudo", let next = tokens.first,
           next.first?.isLetter == true, next.allSatisfy({ $0.isLetter || $0 == "-" }) {
            words += " " + next
        }
        return short(words) + (moreFollows(text) ? " \u{2026}" : "")
    }

    /// Whether the line runs something after its first command: an operator or a new line outside quotes with more
    /// after it. `2>&1` and `&>` are redirections.
    private static func moreFollows(_ line: Substring) -> Bool {
        var quote: Unicode.Scalar?
        var escaped = false
        var previous: Unicode.Scalar = " "
        var separated = false
        for character in line.unicodeScalars {
            defer { previous = character }
            if separated, !character.properties.isWhitespace, !"&|;".unicodeScalars.contains(character) { return true }
            if escaped { escaped = false; continue }
            if character == "\\", quote != "'" { escaped = true; continue }
            if let open = quote {
                if character == open { quote = nil }
                continue
            }
            switch character {
            case "\"", "'": quote = character
            case ";", "\n": separated = true
            case "|": if previous != ">" { separated = true }
            case "&": if previous != ">" && previous != "<" { separated = true }
            case ">": if previous == "&" { separated = false }
            default: break
            }
        }
        return false
    }

    private static func short(_ text: String) -> String {
        cut(VisibleText.marked(text, oneLine: true))
    }

    static func cut(_ line: String) -> String {
        line.count <= wordLimit ? line : head(line, wordLimit - 1) + "\u{2026}"
    }

    /// The first `limit` characters at most, never part of a spelled one.
    static func head(_ line: String, _ limit: Int) -> String {
        let characters = Array(line)
        guard characters.count > limit else { return line }
        return String(characters.prefix(VisibleText.cut(characters, at: limit)))
    }

    /// `2 s`, `1 min 5 s`; nil without a duration.
    static func duration(_ seconds: Double?) -> String? {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return nil }
        if seconds < 0.5 { return "<1 s" }
        let whole = Int(seconds.rounded())
        return whole < 60 ? "\(whole) s" : "\(whole / 60) min \(whole % 60) s"
    }
}

/// One thing in a row of steps: a step's chip, the chip that stands for several pages, or a step's pictures.
enum StepItem: Identifiable {
    case chip(ChatBlock)
    /// Finished pages that follow each other. Their own chips follow while it is open.
    case pages([ChatBlock], open: Bool)
    /// What stands under the line of the step's chip.
    case pictures(ChatBlock)
    /// Ends the line, before and after an opened group of pages.
    case lineEnd(String)

    var id: String {
        switch self {
        case .chip(let block): "chip-\(block.id)"
        case .pages(let blocks, _): "pages-\(blocks.first?.id ?? "")"
        case .pictures(let block): "pictures-\(block.id)"
        case .lineEnd(let id): "end-\(id)"
        }
    }

    var isGroup: Bool { if case .pages = self { true } else { false } }

    /// An opened group of pages starts a line, and what follows it starts another.
    static func lined(_ items: [StepItem]) -> [StepItem] {
        var out: [StepItem] = [], group: Set<String> = []
        for item in items {
            if !group.isEmpty, item.blockID.map({ group.contains($0) }) != true {
                out.append(.lineEnd("after-\(out.last?.id ?? "")"))
                group = []
            }
            if case .pages(let pages, open: true) = item {
                out.append(.lineEnd("before-\(item.id)"))
                group = Set(pages.map(\.id))
            }
            out.append(item)
        }
        if !group.isEmpty { out.append(.lineEnd("after-\(out.last?.id ?? "")")) }
        return out
    }

    /// The step a chip or its pictures belong to.
    private var blockID: String? {
        switch self {
        case .chip(let block), .pictures(let block): block.id
        case .pages, .lineEnd: nil
        }
    }

    static func isPage(_ record: ToolBlockRecord) -> Bool {
        record.origin == nil && ["web_open", "web_follow", "web_read", "WebFetch"].contains(record.call.name)
    }

    /// A finished page. Its picture goes into the group with it.
    private static func folds(_ block: ChatBlock) -> Bool {
        guard case .tool(_, let record) = block else { return false }
        return isPage(record) && record.status == .done && record.clip == nil
    }

    /// `groupOpen`: the user opened the group that holds this page. `stepOpen`: the user opened this step, which then stands
    /// under a closed group by itself.
    static func items(_ blocks: [ChatBlock], groupOpen: (String) -> Bool, stepOpen: (String) -> Bool) -> [StepItem] {
        var out: [StepItem] = [], run: [ChatBlock] = []
        func single(_ block: ChatBlock) {
            out.append(.chip(block))
            if case .tool(_, let record) = block, StepPictures.underChip(record) { out.append(.pictures(block)) }
        }
        func endRun() {
            if run.count > 1 {
                let open = run.contains { groupOpen($0.id) }
                out.append(.pages(run, open: open))
                run.filter { open || stepOpen($0.id) }.forEach(single)
            } else {
                run.forEach(single)
            }
            run = []
        }
        for block in blocks {
            if folds(block) {
                run.append(block)
            } else {
                endRun()
                single(block)
            }
        }
        endRun()
        return out
    }
}

/// The one chip of several pages: how many, and a press shows or folds them.
struct PagesChip: Component {
    let blocks: [ChatBlock]
    let open: Bool
    let ui: ChatUIState

    var content: some ElementGroup {
        let ids = blocks.map(\.id), ui = ui, open = open
        let words = "\(ids.count) pages"
        Button {
            if open {
                for id in ids {
                    ui.openPageGroups.remove(id)
                    if ui.overrides[id] == false { ui.overrides[id] = true }
                }
            } else if let first = ids.first {
                ui.openPageGroups.insert(first)
            }
        } label: {
            HStack(spacing: Pixels(6)) {
                Image(systemName: "globe").font(.system(size: 12)).foregroundColor(StepKind.web.ink).accessibilityHidden(true)
                Text(verbatim: words).font(size: 12).foregroundColor(StepKind.web.ink).lineLimit(1)
                if open {
                    Image(systemName: "chevron.down").font(.system(size: 10)).foregroundColor(.mutedInk).accessibilityHidden(true)
                }
            }
            .padding(inset(8, 0))
            .frame(minHeight: Pixels(22))
            .contentShape(.focusEffect, Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(words), \(open ? "open" : "closed")")
        .accessibilityIdentifier("pages-\(ids.first ?? "")")
        .help(words)
    }
}

/// A closed step's frames or picture, on a line of their own at the column's edge. Nothing while the step is opened or
/// asks: its bubble holds them.
struct StepPicturesSlot: Component {
    let id: String
    let record: ToolBlockRecord
    let lastOfRun: Bool
    let ui: ChatUIState
    var onPictureHidden: ((String, Bool) -> Void)?

    var content: some ElementGroup {
        let id = id, record = record, ui = ui, onPictureHidden = onPictureHidden, lastOfRun = lastOfRun
        if record.status != .awaitingApproval, ui.overrides[id] ?? true {
            if record.clip != nil && record.pictureHidden != true {
                // The frames have a bubble of their own.
                VStack(alignment: .leading, spacing: Pixels(0)) {
                    StepPictures(id: id, record: record, ui: ui, onPictureHidden: onPictureHidden,
                                 frameWidth: VideoStrip.widestStepFrame, opened: false)
                }
                .padding(inset(8, 8))
                .background(Color.bubbleFill)
                .clipShape(BubbleShape.shape(.reply, lastOfRun: lastOfRun))
                .bubbleWidth()
            } else {
                // A line of words stands as the chips' words do.
                let left: Float = record.pictureHidden == true ? 8 : 0
                VStack(alignment: .leading, spacing: Pixels(0)) {
                    StepPictures(id: id, record: record, ui: ui, onPictureHidden: onPictureHidden, opened: false)
                }
                .padding(Edges(top: Pixels(0), right: Pixels(0), bottom: Pixels(0), left: Pixels(left)))
            }
        }
    }
}

/// Items side by side from the leading edge, on as many lines as they need. An item may take the whole width. One with
/// a priority below zero stands on a line of its own, under the line it would have been in. One with a priority above
/// zero has its line to itself; one without any size there ends the line.
struct FlowLayout: ProposalLayout {
    var spacing: Double
    var lineSpacing: Double

    /// Where each item of the given sizes goes in `width`, and how tall the lines are together.
    private func arrange(_ sizes: [SizeD], priorities: [Double], width: Double)
        -> (origins: [(x: Double, y: Double)], height: Double, width: Double) {
        var origins = [(x: Double, y: Double)](repeating: (0, 0), count: sizes.count)
        var x = 0.0, y = 0.0, line = 0.0, widest = 0.0
        var waiting: [Int] = []
        /// The lines that waited for this one to end.
        func drop() {
            for i in waiting {
                y += line + lineSpacing
                origins[i] = (0, y)
                line = sizes[i].height
                widest = max(widest, sizes[i].width)
                x = .infinity
            }
            waiting = []
        }
        for (i, size) in sizes.enumerated() {
            if priorities[i] < 0 {
                if size.height > 0 { waiting.append(i) }
                continue
            }
            let alone = priorities[i] > 0
            if alone, size.width == 0 {
                if x > 0 { x = .infinity }
                continue
            }
            if x > 0, alone || x + size.width > width + 0.5 {
                drop()
                x = 0
                y += line + lineSpacing
                line = 0
            }
            origins[i] = (x, y)
            widest = max(widest, x + size.width)
            x += alone ? .infinity : size.width + spacing
            line = max(line, size.height)
        }
        drop()
        return (origins, y + line, widest)
    }

    func sizeThatFits(proposal: ProposedSize, subviews: MeasurementSubviews) -> LayoutMeasurement {
        let offer = ProposedSize(width: proposal.width, height: nil)
        let laid = arrange(subviews.map { $0.sizeThatFits(offer).size }, priorities: subviews.map(\.priority),
                           width: proposal.width ?? .infinity)
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? laid.width
        return LayoutMeasurement(size: SizeD(width: width, height: laid.height))
    }

    func placeSubviews(in bounds: LayoutRect, proposal: ProposedSize, subviews: PlacementSubviews) {
        let offer = ProposedSize(width: bounds.width, height: nil)
        let laid = arrange(subviews.map { $0.sizeThatFits(offer).size }, priorities: subviews.map(\.priority),
                           width: bounds.width)
        for (subview, origin) in zip(subviews, laid.origins) {
            subview.place(at: Point(x: bounds.x + origin.x, y: bounds.y + origin.y), anchor: .topLeading, proposal: offer)
        }
    }
}

/// Neighbouring thinking and tool blocks: chips on a line, an opened one as a bubble on a line of its own. Each step is
/// equatable by itself, so a change rebuilds that step alone.
struct StepsRow: Component, @MainActor Equatable {
    let blocks: [ChatBlock]
    /// The default collapse of its thinking blocks.
    let defaults: [String: Bool]
    /// Thinking durations, which change without the block changing.
    let seconds: [String: Double]
    let waiting: Set<String>
    /// The thinking block still being written, and when it began, where that is known.
    let live: String?
    var since: Date?
    /// The bubble of this row that ends a run.
    var tail: String?
    /// The space above the row. Its own, as a wrapper around the row would rebuild it with any step in it.
    var top: Float = 0
    let ui: ChatUIState
    var onApprove: ((String, Bool) -> Void)?
    var onDeny: ((String) -> Void)?
    var onPictureHidden: ((String, Bool) -> Void)?

    #if DEBUG
    /// Counts body runs by the row's first block, for tests.
    @MainActor static var buildCounts: [String: Int] = [:]

    @MainActor private static func noteBuild(_ id: String) { buildCounts[id, default: 0] += 1 }
    #endif

    static func == (l: StepsRow, r: StepsRow) -> Bool {
        l.blocks == r.blocks && l.defaults == r.defaults && l.seconds == r.seconds && l.waiting == r.waiting && l.live == r.live && l.since == r.since && l.tail == r.tail && l.top == r.top
            && l.ui === r.ui && (l.onApprove == nil) == (r.onApprove == nil) && (l.onDeny == nil) == (r.onDeny == nil)
            && (l.onPictureHidden == nil) == (r.onPictureHidden == nil)
    }

    var content: some ElementGroup {
        #if DEBUG
        let _ = Self.noteBuild(ToolBlockView.key(blocks.first?.id ?? "", ui))
        #endif
        let row = self, ui = ui
        let items = StepItem.lined(StepItem.items(blocks, groupOpen: { ui.openPageGroups.contains($0) },
                                                  stepOpen: { !(ui.overrides[$0] ?? true) }))
        VStack(alignment: .leading, spacing: 0) {
            FlowLayout(spacing: 4, lineSpacing: 6) {
                ForEach(items) { item in
                    row.view(item)
                }
            }
        }
        .padding(Edges(top: Pixels(top), right: Pixels(0), bottom: Pixels(0), left: Pixels(0)))
    }

    @ElementBuilder
    private func view(_ item: StepItem) -> some ElementGroup {
        switch item {
        case .chip(let block): slot(block)
        case .pages(let pages, let open): PagesChip(blocks: pages, open: open, ui: ui)
        case .pictures(let block):
            if case .tool(let id, let record) = block {
                // The stack is one thing to lay out even while the slot shows nothing.
                VStack(alignment: .leading, spacing: 0) {
                    StepPicturesSlot(id: id, record: record, lastOfRun: tail == id, ui: ui, onPictureHidden: onPictureHidden)
                }
                .layoutPriority(-1)
            }
        case .lineEnd:
            VStack(spacing: 0) {}.layoutPriority(1)
        }
    }

    private func slot(_ block: ChatBlock) -> StepSlot {
        let isLive: Bool = live == block.id
        return StepSlot(block: block, defaultClosed: defaults[block.id], seconds: seconds[block.id],
                        waiting: waiting.contains(block.id), live: isLive, since: isLive ? since : nil,
                        lastOfRun: tail == block.id, ui: ui,
                        onApprove: onApprove, onDeny: onDeny, onPictureHidden: onPictureHidden)
    }
}

/// One step of a row. It alone reads whether the user opened it, so a toggle leaves the row as it is.
struct StepSlot: Component {
    let block: ChatBlock
    let defaultClosed: Bool?
    let seconds: Double?
    let waiting: Bool
    let live: Bool
    let since: Date?
    let lastOfRun: Bool
    let ui: ChatUIState
    var onApprove: ((String, Bool) -> Void)?
    var onDeny: ((String) -> Void)?
    var onPictureHidden: ((String, Bool) -> Void)?

    var content: some ElementGroup {
        // A bubble has its line to itself (``FlowLayout``). Only a bubble is wrapped for it: a chip is built with every
        // streamed word.
        if isBubble {
            slot.layoutPriority(1)
        } else {
            slot
        }
    }

    private var slot: some Element {
        VStack(alignment: .leading, spacing: 0) {
            switch block {
            case .thinking(let id, let text): thinking(id, text)
            case .tool(let id, let record): tool(id, record)
            default: EmptyGroup()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("block-\(block.id)")
    }

    private var isBubble: Bool {
        switch block {
        case .thinking(let id, _): !(ui.overrides[id] ?? defaultClosed ?? true)
        case .tool(let id, let record): record.status == .awaitingApproval || !(ui.overrides[id] ?? true)
        default: false
        }
    }

    private func thinking(_ id: String, _ text: String) -> some ElementGroup {
        let ui = ui
        let closed: Bool = ui.overrides[id] ?? defaultClosed ?? true
        let setClosed: @MainActor (Bool) -> Void = { ui.overrides[id] = $0 }
        return ThinkingRow(id: id, text: text, closed: closed, setClosed: setClosed, seconds: seconds, live: live,
                           since: since, lastOfRun: lastOfRun, ui: ui).equatable()
    }

    private func tool(_ id: String, _ record: ToolBlockRecord) -> some ElementGroup {
        let open: Bool = !(ui.overrides[id] ?? true)
        return ToolBlockView(id: id, record: record, ui: ui, onApprove: onApprove, onDeny: onDeny,
                             onPictureHidden: onPictureHidden, waiting: waiting, open: open,
                             lastOfRun: lastOfRun).equatable()
    }
}
