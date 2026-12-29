import BismuthCore
import Foundation
import MetalUI

/// A tool call in the transcript: one header line (icon, summary, status chip), and when expanded the arguments and the
/// result. Collapsed by default, except while it waits for approval, when the approval row shows under the header.
/// Equatable by record: a streaming token after a finished call never rebuilds it.
struct ToolBlockView: Component, @MainActor Equatable {
    let id: String
    let record: ToolBlockRecord
    /// Holds the collapse override, the "Show all" state and the pretty-printed arguments.
    let ui: ChatUIState
    var onApprove: ((String, Bool) -> Void)?
    var onDeny: ((String) -> Void)?
    /// Hides or shows the block's picture; nil where the host cannot (no Hide control then).
    var onPictureHidden: ((String, Bool) -> Void)?
    var waiting = false
    /// The user opened the step. The row reads it, so a toggle rebuilds only the step it is on.
    var open = false
    /// Its bubble ends a run.
    var lastOfRun = true

    /// How many characters of a result show before `Show all`.
    static let resultLimit = 4_000

    /// The key of a block of one chat in the tests' records: block ids repeat from chat to chat.
    @MainActor static func key(_ id: String, _ ui: ChatUIState) -> String { "\(ObjectIdentifier(ui).hashValue)/\(id)" }

    #if DEBUG
    /// What each block was last built with, for tests.
    @MainActor static var tails: [String: Bool] = [:]

    /// Counts `content` runs, so tests can see that a finished block is not rebuilt.
    @MainActor static var buildCounts: [String: Int] = [:]

    @MainActor private static func noteBuild(_ id: String, tail: Bool) {
        buildCounts[id, default: 0] += 1
        tails[id] = tail
    }
    #endif

    /// The record by value and the UI state by identity; the closures are functions of the host.
    static func == (l: ToolBlockView, r: ToolBlockView) -> Bool {
        l.id == r.id && l.record == r.record && l.ui === r.ui
            && (l.onApprove == nil) == (r.onApprove == nil) && (l.onDeny == nil) == (r.onDeny == nil)
            && (l.onPictureHidden == nil) == (r.onPictureHidden == nil) && l.waiting == r.waiting
            && l.open == r.open && l.lastOfRun == r.lastOfRun
    }

    var content: some ElementGroup {
        #if DEBUG
        let _ = Self.noteBuild(Self.key(id, ui), tail: lastOfRun)
        #endif
        let id = id, record = record, ui = ui, onApprove = onApprove, onDeny = onDeny, onPictureHidden = onPictureHidden
        let open = open
        if record.status == .awaitingApproval {
            ApprovalBubble(id: id, lastOfRun: lastOfRun, record: record, ui: ui, onApprove: onApprove, onDeny: onDeny,
                           onPictureHidden: onPictureHidden)
        } else if open {
            StepBubble(id: id, lastOfRun: lastOfRun, record: record, ui: ui, waiting: waiting, onPictureHidden: onPictureHidden)
        } else {
            // The step's pictures stand under its line (``StepPicturesSlot``).
            HStack(spacing: Pixels(6)) {
                StepHeader(id: id, record: record, waiting: waiting, open: false, ui: ui) { ui.overrides[id] = false }
                if record.origin?.unsandboxed == true { UnsandboxedTag() }
            }
        }
    }

    // MARK: - Text

    /// The header title: the MCP step title when the record has one, else the built-in summary.
    static func title(_ record: ToolBlockRecord) -> String {
        if let title = record.mcpStepTitle { return VisibleText.marked(title, oneLine: true) }
        // An agent's search is shown before what it looks for is known.
        if record.status == .running, ["web_search", "WebSearch"].contains(record.call.name),
           record.call.arguments["query"] == .string("") { return "Searching the web" }
        return summary(record.call)
    }

    /// The approval prompt's reason: an MCP call names its server first.
    static func approvalReason(_ record: ToolBlockRecord) -> String? {
        guard let origin = record.origin else { return record.askReason.map { VisibleText.spelledProse($0) } }
        let from = "From the \(quoted(origin.server)) MCP server."
        guard let ask = record.askReason, !ask.isEmpty else { return from }
        return from + " " + VisibleText.spelledProse(ask)
    }

    /// The one-line summary of a call, as the header shows it.
    static func summary(_ call: ToolCall) -> String {
        func string(_ key: String) -> String {
            if case .string(let value)? = call.arguments[key] { return VisibleText.marked(value, oneLine: true) }
            return ""
        }
        func address() -> String {
            guard case .string(let url)? = call.arguments["url"] else { return "" }
            return VisibleText.marked(host(url), oneLine: true)
        }
        switch call.name {
        case "read_file": return "Read \(string("path"))"
        case "list_directory": return "Listed \(string("path"))"
        case "run_shell":
            var line: Substring = ""
            if case .string(let command)? = call.arguments["command"] {
                line = command.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            }
            return "Ran \(VisibleText.marked(String(line), oneLine: true).prefix(60))"
        case "web_search": return searched(string("query"))
        case "web_open", "web_follow": return "Opened \(address())"
        case "web_read": return "Read \(address())"
        case "web_back": return "Went back"
        // Claude's own web tools. The address is shown whole: it is what left the Mac.
        case "WebSearch": return searched(string("query"))
        case "WebFetch": return "Read \(string("url"))"
        case "watch_video": return watchedTitle(call)
        default: return VisibleText.spelledLine(call.name)
        }
    }

    /// An agent may finish a search without ever saying what it looked for.
    private static func searched(_ query: String) -> String { query.isEmpty ? "Searched the web" : "Searched the web: \(query)" }

    /// The file name of a `watch_video` call's `path`, not the whole path.
    nonisolated static func watchedName(_ call: ToolCall) -> String? {
        guard case .string(let path)? = call.arguments["path"] else { return nil }
        return path.split(separator: "/").last.map(String.init) ?? path
    }

    /// `Watched demo.mp4`, with `, 1:00 to 1:30` when a range was given (`from 1:00` or `up to 1:30` when only one end was).
    /// The file's name, not its path; a time that can't be read is left out.
    static func watchedTitle(_ call: ToolCall) -> String {
        guard let file = watchedName(call) else { return "Watched a video" }
        let name = VisibleText.marked(file, oneLine: true)
        let start = (try? WatchVideoTool.seconds(call.arguments["start"], name: "start")) ?? nil
        let end = (try? WatchVideoTool.seconds(call.arguments["end"], name: "end")) ?? nil
        switch (start, end) {
        case let (start?, end?): return "Watched \(name), \(ClipPolicy.timeText(start)) to \(ClipPolicy.timeText(end))"
        case let (start?, nil): return "Watched \(name), from \(ClipPolicy.timeText(start))"
        case let (nil, end?): return "Watched \(name), up to \(ClipPolicy.timeText(end))"
        case (nil, nil): return "Watched \(name)"
        }
    }

    private static func host(_ url: String) -> String { URL(string: url)?.host ?? url }

    /// The status chip's text and colours; no text means no chip.
    /// `waiting`: the call is marked running but an earlier call of its reply has to finish first (`ToolSteps.waitingIDs`).
    static func chip(_ status: ToolStatus, result: String? = nil, waiting: Bool = false) -> (text: String, ink: Color, tint: Color?) {
        switch status {
        case .awaitingApproval: ("Needs approval", .warnInk, .warnTint)
        case .waitingForBrowser: ("Waiting for the browser", .mutedInk, nil)
        case .running: (waiting ? "Waiting\u{2026}" : "Running\u{2026}", .mutedInk, nil)
        case .done: ("", .mutedInk, nil)
        case .denied: ("Denied", .errorInk, .errorTint)
        case .failed: ("Failed", .errorInk, .errorTint)
        case .blocked: ("Blocked", .errorInk, .errorTint)
        case .stopped: ("Stopped", .mutedInk, nil)
        case .notRun:
            // A reopened chat's interrupted block says why.
            (result == "Not run (Bismuth was closed)" ? "Not run (Bismuth was closed)" : "Not run", .mutedInk, nil)
        }
    }

    /// The call's arguments as pretty JSON, spelled and marked, made once for each call a block has (the cache lives in the UI state).
    @MainActor
    static func prettyArguments(id: String, call: ToolCall, ui: ChatUIState) -> String {
        if let cached = ui.prettyArguments[id], cached.arguments == call.arguments { return cached.text }
        let text = VisibleText.marked(pretty(call.arguments))
        ui.prettyArguments[id] = (call.arguments, text)
        return text
    }

    static func pretty(_ arguments: [String: JSONValue]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(arguments)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// The longest name of a tool or server a question shows.
    static let nameLimit = 40

    /// A name from a server or the model, spelled. It cannot close the quotes it is shown between.
    private static func spelledName(_ name: String) -> String {
        // By scalar: a combining mark on a quote makes it one character with it, which still closes the quotes.
        var out = String.UnicodeScalarView()
        for scalar in VisibleText.marked(name, oneLine: true, doublingBackslashes: true).unicodeScalars {
            if scalar == "\u{201C}" || scalar == "\u{201D}" {
                out.append(contentsOf: VisibleText.unicodeForm(scalar).unicodeScalars)
            } else {
                out.append(scalar)
            }
        }
        return String(out)
    }

    private static func short(_ name: String) -> String {
        let spelled = spelledName(name)
        return spelled.count <= nameLimit ? spelled : spelled.prefix(nameLimit - 1) + "\u{2026}"
    }

    /// A name between quotes, so it cannot pass for the app's own words.
    private static func quoted(_ name: String) -> String { "\u{201C}\(short(name))\u{201D}" }

    /// The names a call's question holds: the server and the tool of an MCP call, or a tool the app has no words for.
    private static func names(_ record: ToolBlockRecord) -> [String] {
        if let origin = record.origin { return [origin.server, origin.tool] }
        return asked[record.call.name] == nil ? [record.call.name] : []
    }

    /// The names in full, for where the question had to cut one.
    static func fullName(_ record: ToolBlockRecord) -> String? {
        let names = names(record)
        guard names.contains(where: { spelledName($0).count > nameLimit }) else { return nil }
        return names.map { "\u{201C}\(spelledName($0))\u{201D}" }.joined(separator: " \u{00B7} ")
    }

    /// How long the names are that a question had to cut.
    static func nameLength(_ record: ToolBlockRecord) -> String {
        let names = names(record)
        // Scalars: one character can hold thousands of combining marks.
        let count = names.reduce(0) { $0 + $1.unicodeScalars.count }
        return "\(names.count > 1 ? "Names" : "Name"): \(count) characters"
    }

    /// The line of an opened step that says what its arguments don't: the server, or a name its chip cut.
    static func openedLine(_ record: ToolBlockRecord) -> String? {
        if record.origin != nil { return names(record).map { "\u{201C}\(spelledName($0))\u{201D}" }.joined(separator: " \u{00B7} ") }
        if let name = names(record).first {
            return spelledName(name).count > StepChip.wordLimit ? "\u{201C}\(spelledName(name))\u{201D}" : nil
        }
        return record.call.arguments.isEmpty ? title(record) : nil
    }

    private static let asked: [String: String] = [
        "run_shell": "Run this command?", "Bash": "Run this command?", "read_file": "Read this file?", "Read": "Read this file?",
        "list_directory": "List this folder?", "LS": "List this folder?", "Write": "Write this file?", "Edit": "Change this file?",
        "MultiEdit": "Change this file?", "NotebookEdit": "Change this file?", "web_open": "Open this page?",
        "web_follow": "Open this page?", "web_read": "Open this page?", "WebFetch": "Open this page?",
        "web_search": "Search the web for this?", "WebSearch": "Search the web for this?",
    ]

    /// What an approval asks, by tool.
    static func question(_ record: ToolBlockRecord) -> String {
        if let origin = record.origin { return "Use \(quoted(origin.server)) \u{00B7} \(quoted(origin.tool))?" }
        return asked[record.call.name] ?? "Allow \(quoted(record.call.name))?"
    }

    /// What `Always allow` covers: its rule is for the whole tool, in every chat.
    static func alwaysWords(_ record: ToolBlockRecord) -> String {
        if let origin = record.origin { return "Always allow \(quoted(origin.server)) \u{00B7} \(quoted(origin.tool))" }
        let what = switch record.call.name {
        case "run_shell", "Bash": "every shell command"
        case "read_file", "Read": "every file read"
        case "list_directory", "LS": "every folder listing"
        case "web_search", "WebSearch": "every web search"
        case "web_open": "every page opening"
        case "web_read": "every page read"
        case "web_follow": "every followed link"
        default: "every use of \(quoted(record.call.name))"
        }
        return "Always allow \(what)"
    }

    /// The command, path or address of a call, to show as it is, and the other arguments. No headline (everything stays
    /// in `rest`, as JSON) for an MCP tool. What would change or hide the reading is spelled out in the headline.
    static func approvalDetail(_ record: ToolBlockRecord) -> (headline: String?, rest: [String: JSONValue]) {
        var rest = record.call.arguments
        guard record.origin == nil else { return (nil, rest) }
        for key in ["command", "path", "file_path", "url", "query"] {
            guard case .string(let value)? = rest[key], !value.isEmpty else { continue }
            rest[key] = nil
            return (VisibleText.marked(value, doublingBackslashes: true), rest)
        }
        return (nil, rest)
    }

    /// `text` with the app's marks in their own style. Every `⟨` in it is one: a typed one is spelled out.
    static func styled(_ text: String) -> Text {
        guard text.unicodeScalars.contains("\u{27E8}") else { return Text(verbatim: text) }
        return Text(styledString(text))
    }

    static func styledString(_ text: String) -> AttributedString {
        var out = AttributedString(text)
        let scalars = out.unicodeScalars
        var marks: [Range<AttributedString.Index>] = []
        var from = scalars.startIndex
        // By scalar, so that nothing typed beside a bracket hides it.
        while let open = scalars[from...].firstIndex(of: "\u{27E8}"), let close = scalars[open...].firstIndex(of: "\u{27E9}") {
            from = scalars.index(after: close)
            marks.append(open..<from)
        }
        for mark in marks {
            out[mark].metalUI.foregroundColor = .mutedInk
            out[mark].metalUI.backgroundColor = .hoverFill
            out[mark].metalUI.font = .system(size: 12, design: .monospaced).italic()
        }
        return out
    }
}

/// The closed step, and the first line of the opened one: icon, words and status. A press opens or closes it.
struct StepHeader: Component {
    let id: String
    let record: ToolBlockRecord
    let waiting: Bool
    let open: Bool
    let ui: ChatUIState
    let toggle: @MainActor () -> Void
    @FocusState var focused: Bool

    var content: some ElementGroup {
        let id = id, toggle = toggle, open = open, ui = ui, focus = $focused
        let words = StepChip.words(record)
        let status = ToolBlockView.chip(record.status, result: record.result, waiting: waiting)
        let title = ToolBlockView.title(record)
        // The words of a failed step already say so.
        let shownStatus = record.status == .failed && words.text.hasPrefix("Couldn\u{2019}t") ? "" : status.text
        return Button {
            if focus.wrappedValue { ui.refocusStep = id }
            toggle()
        } label: {
            HStack(spacing: Pixels(6)) {
                Image(systemName: words.icon).font(.system(size: 12)).foregroundColor(words.kind.ink).accessibilityHidden(true)
                Text(verbatim: words.text).font(size: 12).foregroundColor(words.kind.ink).lineLimit(1)
                if !shownStatus.isEmpty {
                    Text(verbatim: shownStatus).font(size: 12).foregroundColor(words.kind == .failed ? .errorInk : .mutedInk)
                        .lineLimit(1)
                        // The status words stay whole; the name is what gives way.
                        .fixedSize()
                        .accessibilityIdentifier("block-chip-\(id)")
                }
                if open {
                    Spacer(minLength: Pixels(8))
                    Image(systemName: "chevron.down").font(.system(size: 10)).foregroundColor(.mutedInk).accessibilityHidden(true)
                }
            }
            .padding(inset(open ? 0 : 8, 0))
            .frame(minHeight: Pixels(22))
            // Closed it is a chip beside the thinking capsule, open a line in its bubble.
            .contentShape(.focusEffect, ringShape(open ? 7 : 11))
        }
        .buttonStyle(.plain)
        .focused($focused)
        .onAppear { if ui.takesKeyboard(id) { focus.wrappedValue = true } }
        .accessibilityLabel(status.text.isEmpty ? title : "\(title), \(status.text)")
        .accessibilityIdentifier("block-header-\(id)")
        .help(title)
    }
}

/// An opened step: everything the call was and returned.
struct StepBubble: Component {
    let id: String
    var lastOfRun = true
    let record: ToolBlockRecord
    let ui: ChatUIState
    let waiting: Bool
    var onPictureHidden: ((String, Bool) -> Void)?

    var content: some ElementGroup {
        let id = id, record = record, ui = ui, onPictureHidden = onPictureHidden, lastOfRun = lastOfRun
        let line = ToolBlockView.openedLine(record)
        // A command reads as it does when it is asked about.
        let isCommand = record.origin == nil && ["run_shell", "Bash"].contains(record.call.name)
        let detail = isCommand ? ToolBlockView.approvalDetail(record) : (headline: nil, rest: [:])
        let shown = detail.headline ?? ToolBlockView.prettyArguments(id: id, call: record.call, ui: ui)
        let more = detail.headline == nil || detail.rest.isEmpty ? nil : VisibleText.marked(ToolBlockView.pretty(detail.rest))
        let turned = [shown, more].compactMap { $0 }.contains(where: VisibleText.holdsRightToLeft)
        VStack(alignment: .leading, spacing: Pixels(8)) {
            HStack(spacing: Pixels(8)) {
                StepHeader(id: id, record: record, waiting: waiting, open: true, ui: ui) { ui.overrides[id] = true }
                if record.origin?.unsandboxed == true { UnsandboxedTag() }
            }
            if let line {
                Text(verbatim: line).font(size: 12).foregroundColor(.mutedInk).accessibilityIdentifier("tool-full-name-\(id)")
            }
            StepPictures(id: id, record: record, ui: ui, onPictureHidden: onPictureHidden)
            CodeBox {
                ToolBlockView.styled(shown).font(.system(size: 12, design: .monospaced))
                    .accessibilityIdentifier("tool-arguments-\(id)")
                if let more {
                    ToolBlockView.styled(more).font(.system(size: 12, design: .monospaced))
                        .foregroundColor(.mutedInk)
                        .accessibilityIdentifier("tool-more-arguments-\(id)")
                }
            }
            if turned {
                Text(verbatim: ApprovalBubble.rightToLeft).font(size: 12).foregroundColor(.warnInk)
                    .accessibilityIdentifier("tool-right-to-left-\(id)")
            }
            if let result = record.result, !result.isEmpty {
                CodeBox { ToolResultText(id: id, result: result, ui: ui).equatable() }
            }
        }
        .padding(inset(14, 10))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.bubbleFill)
        .clipShape(BubbleShape.shape(.reply, lastOfRun: lastOfRun))
        .bubbleWidth()
        .lineSpacing(TextSpacing.small)
    }
}

/// The box for code inside a bubble.
struct CodeBox<Content: ElementGroup>: Component {
    let inner: Content

    init(@ElementBuilder _ inner: () -> Content) { self.inner = inner() }

    var content: some ElementGroup {
        VStack(alignment: .leading, spacing: Pixels(4)) { inner }
            .padding(inset(12, 8))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.codeFill)
            .cornerRadius(Pixels(8))
            .lineSpacing(TextSpacing.code)
    }
}

struct UnsandboxedTag: Component {
    var content: some ElementGroup {
        Text(verbatim: "Unsandboxed").font(size: 11).foregroundColor(.errorInk).fixedSize().padding(inset(6, 2))
            .background(Color.errorTint).cornerRadius(Pixels(6))
            .accessibilityIdentifier("tool.unsandboxed")
    }
}

/// The frames or the page picture of a step, shown whether or not it is open.
struct StepPictures: Component {
    let id: String
    let record: ToolBlockRecord
    let ui: ChatUIState
    var onPictureHidden: ((String, Bool) -> Void)?
    /// Eight fit inside a bubble with its own text margins.
    var frameWidth: Float = VideoStrip.stepFrame
    /// The step is opened or asks: a page can be opened in Safari from there only.
    var opened = true

    static func any(_ record: ToolBlockRecord) -> Bool {
        record.clip != nil || record.snapshotFile != nil || record.url != nil && record.call.name.hasPrefix("web_")
    }

    /// Whether something stands under the closed step: its frames, its picture, or the line that brings them back.
    nonisolated static func underChip(_ record: ToolBlockRecord) -> Bool {
        record.clip != nil || record.snapshotFile != nil && !(StepItem.isPage(record) && record.pictureHidden == true)
    }

    var content: some ElementGroup {
        let id = id, record = record, ui = ui, onPictureHidden = onPictureHidden, frameWidth = frameWidth, opened = opened
        if let clip = record.clip {
            ClipLinks(id: id, call: record.call, clip: clip, ui: ui, hidden: record.pictureHidden == true,
                      onPictureHidden: onPictureHidden, frameWidth: frameWidth)
        } else if Self.any(record) {
            PageLinks(id: id, call: record.call, url: opened ? record.url : nil, snapshotFile: record.snapshotFile, ui: ui,
                      hidden: record.pictureHidden == true, onPictureHidden: onPictureHidden)
        }
    }
}

/// A tool result in monospace: the first 4,000 characters, then `Show all`.
struct ToolResultText: Component, @MainActor Equatable {
    let id: String
    let result: String
    let ui: ChatUIState

    static func == (l: ToolResultText, r: ToolResultText) -> Bool {
        l.id == r.id && l.result == r.result && l.ui === r.ui
    }

    var content: some ElementGroup {
        let id = id, ui = ui
        let all = ui.fullResults.contains(id)
        // The cut costs 4,000 steps at most, never a pass over a megabyte.
        let cut = result.index(result.startIndex, offsetBy: ToolBlockView.resultLimit, limitedBy: result.endIndex)
        let end = all ? result.endIndex : cut ?? result.endIndex
        let truncated = end != result.endIndex
        let shown = truncated ? String(result[..<end]) : result
        VStack(alignment: .leading, spacing: Pixels(4)) {
            Text(verbatim: shown).font(.system(size: 12, design: .monospaced)).lineSpacing(TextSpacing.output)
                .accessibilityIdentifier("tool-result-\(id)")
            if truncated {
                HStack(spacing: Pixels(6)) {
                    Text(verbatim: "Shortened \u{00B7}").font(size: 11).foregroundColor(.mutedInk)
                        .accessibilityIdentifier("tool-shortened-\(id)")
                    IconButton(.showAll, id: "tool-show-all-\(id)", size: 24) { ui.fullResults.insert(id) }
                }
            }
        }
    }
}

/// A call that waits for the user: the question, the whole command or path, and the three buttons.
struct ApprovalBubble: Component {
    let id: String
    var lastOfRun = true
    let record: ToolBlockRecord
    let ui: ChatUIState
    var onApprove: ((String, Bool) -> Void)?
    var onDeny: ((String) -> Void)?
    var onPictureHidden: ((String, Bool) -> Void)?
    /// The question is above the chat, so something of what is asked may be out of sight.
    @State var startsAbove = false
    /// The allow buttons have not stood still long enough to take a press.
    @State var dimmed = true

    /// How long an approval stays still before a press can allow it: a double click meant for another one, which has
    /// just gone, must not land on this.
    static let settleTime: TimeInterval = 0.5
    static let rightToLeft = "Contains right-to-left text; the order may look different."

    var content: some ElementGroup {
        let id = id, record = record, ui = ui, onApprove = onApprove, onDeny = onDeny, onPictureHidden = onPictureHidden
        let lastOfRun = lastOfRun
        let above = $startsAbove, dim = $dimmed
        // Keyboard and VoiceOver presses come through here too.
        let settled: @MainActor () -> Bool = {
            ui.approvalSettled[id].map { ui.now().timeIntervalSince($0) >= Self.settleTime } ?? false
        }
        let words = StepChip.words(record)
        let detail = ToolBlockView.approvalDetail(record)
        let reason = ToolBlockView.approvalReason(record)
        let shown = detail.headline ?? ToolBlockView.prettyArguments(id: id, call: record.call, ui: ui)
        let more = detail.headline == nil || detail.rest.isEmpty ? nil : VisibleText.marked(ToolBlockView.pretty(detail.rest))
        let lines = [shown, more].compactMap { $0 }.reduce(0) { $0 + $1.split(separator: "\n", omittingEmptySubsequences: false).count }
        let turned = ([shown, more, record.call.name, record.origin?.server, record.origin?.tool].compactMap { $0 })
            .contains(where: VisibleText.holdsRightToLeft)
        let full = ToolBlockView.fullName(record)
        let length = full == nil ? nil : ToolBlockView.nameLength(record)
        let always = ToolBlockView.alwaysWords(record)
        let startsAbove = startsAbove, dimmed = dimmed
        let start = "approval-start-\(id)"
        VStack(alignment: .leading, spacing: Pixels(4)) {
            ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: Pixels(10)) {
                HStack(spacing: Pixels(8)) {
                    Image(systemName: words.icon).font(.system(size: 14)).foregroundColor(words.kind.ink).accessibilityHidden(true)
                    Text(verbatim: ToolBlockView.question(record)).font(size: 14).lineSpacing(TextSpacing.prose)
                        .accessibilityIdentifier("block-header-\(id)")
                    if record.origin?.unsandboxed == true {
                        Spacer(minLength: Pixels(8))
                        UnsandboxedTag()
                    }
                }
                // Where the question is: all that is asked stands below it. Called when it moves.
                .onGeometryChange(for: Bool.self, of: { Double($0.frame(in: .global).minY.value) < ui.chatTop - 0.5 }) { new in
                    if above.wrappedValue != new { above.wrappedValue = new }
                }
                .id(start)
                if let full {
                    Text(verbatim: full).font(size: 12).foregroundColor(.mutedInk).lineLimit(3)
                        .accessibilityIdentifier("tool-full-name-\(id)")
                }
                if let length {
                    Text(verbatim: length).font(size: 12).foregroundColor(.mutedInk)
                }
                if let reason, !reason.isEmpty {
                    Text(verbatim: reason).font(size: 12).foregroundColor(.mutedInk).accessibilityIdentifier("tool-reason-\(id)")
                }
                StepPictures(id: id, record: record, ui: ui, onPictureHidden: onPictureHidden)
                CodeBox {
                    ToolBlockView.styled(shown).font(.system(size: 12, design: .monospaced))
                        .accessibilityIdentifier("tool-arguments-\(id)")
                    if let more {
                        ToolBlockView.styled(more).font(.system(size: 12, design: .monospaced))
                            .foregroundColor(.mutedInk)
                            .accessibilityIdentifier("tool-more-arguments-\(id)")
                    }
                }
                if turned {
                    Text(verbatim: Self.rightToLeft).font(size: 12).foregroundColor(.warnInk)
                        .accessibilityIdentifier("tool-right-to-left-\(id)")
                }
                FlowLayout(spacing: 8, lineSpacing: 4) {
                    ApprovalButton(title: "Allow once", prominent: true, id: "tool-allow-\(id)", dimmed: dimmed) {
                        if settled() { onApprove?(id, false) }
                    }
                    ApprovalButton(title: "Always allow", id: "tool-always-\(id)", words: always, dimmed: dimmed) {
                        if settled() { onApprove?(id, true) }
                    }
                    ApprovalButton(title: "Deny", id: "tool-deny-\(id)") { onDeny?(id) }
                    if startsAbove {
                        let note = lines > 1 ? "\(lines) lines, starts above" : "Starts above"
                        Button { proxy.scrollTo(start, anchor: .top) } label: {
                            Text(verbatim: note).font(size: 12).foregroundColor(.warnInk).lineLimit(1)
                                .frame(minHeight: Pixels(30))
                                .contentShape(.focusEffect, ringShape(8))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("tool-starts-above-\(id)")
                    }
                }
                // Called when it appears and each time it moves.
                .onGeometryChange(for: Bounds<Pixels>.self, of: { $0.frame(in: .global) }) { _ in
                    ui.approvalSettled[id] = ui.now()
                    if !dim.wrappedValue { dim.wrappedValue = true }
                }
                // One wait and one frame once the buttons stand still; a move during it only sets the time later.
                .task(id: dimmed) {
                    while dim.wrappedValue, !Task.isCancelled {
                        let stood = ui.approvalSettled[id].map { ui.now().timeIntervalSince($0) } ?? 0
                        if stood >= Self.settleTime { dim.wrappedValue = false; return }
                        try? await Task.sleep(for: .seconds(max(Self.settleTime - stood, 0.05)))
                    }
                }
            }
            }
            .padding(inset(14, 12))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.bubbleFill)
            .clipShape(BubbleShape.shape(.reply, lastOfRun: lastOfRun))
            .lineSpacing(TextSpacing.small)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("approval-\(id)")
            .bubbleWidth()
            HStack(spacing: Pixels(4)) {
                Image(systemName: "hand.raised.fill").font(.system(size: 11)).foregroundColor(.warnInk).accessibilityHidden(true)
                Text(verbatim: "Waiting for your OK").font(size: 11).foregroundColor(.warnInk)
                    .accessibilityIdentifier("block-chip-\(id)")
            }
            .padding(inset(14, 2))
        }
    }
}

struct ApprovalButton: Component {
    let title: String
    var prominent = false
    let id: String
    /// What the button says to VoiceOver and as help, where the drawn words say too little.
    var words: String?
    var dimmed = false
    let action: @MainActor () -> Void

    var content: some ElementGroup {
        let action = action
        var button = Button { action() } label: {
            Text(verbatim: title).font(size: 13).foregroundColor(prominent ? .onAccent : .primary)
                .padding(inset(18, 0))
                .frame(height: Pixels(30))
                .background(prominent ? Color.accentFill : Color.buttonFill)
                .cornerRadius(Pixels(8))
                .opacity(dimmed ? 0.45 : 1)
        }
        .buttonStyle(.plain)
        .cornerRadius(Pixels(8))
        .focusBorder(prominent ? .onAccent : .accentFill, width: Pixels(2))
        .accessibilityLabel(words ?? title)
        .accessibilityIdentifier(id)
        if let words { button = button.help(words) }
        return button
    }
}

/// The chat's permission level: a menu in the top bar, plus a red badge while the effective level is Full access.
struct PermissionLevelMenu: Component {
    let app: AppModel
    /// The badges as pictures with their words as help, where the words have no room.
    var iconBadges = false

    @ElementBuilder private func badge(_ words: String, symbol: String, id: String) -> some ElementGroup {
        if iconBadges {
            Image(systemName: symbol).font(.system(size: 13)).foregroundColor(.errorInk)
                .help(words)
                .accessibilityLabel(words)
                .accessibilityIdentifier(id)
        } else {
            Text(verbatim: words).font(size: 11).foregroundColor(.errorInk).padding(inset(6, 2))
                .background(Color.errorTint).cornerRadius(Pixels(6))
                .accessibilityIdentifier(id)
        }
    }

    /// The menu's choices: the global default, or one level for this chat.
    enum Choice: Hashable { case useDefault, level(PermissionLevel) }

    static func name(_ level: PermissionLevel) -> String {
        switch level {
        case .chatOnly: "Chat only"
        case .askFirst: "Ask first"
        case .trusted: "Trusted"
        case .fullAccess: "Full access"
        }
    }

    /// What the shield says when pointed at: the level and what it does.
    static func help(_ level: PermissionLevel) -> String {
        let does = switch level {
        case .chatOnly: "no tools run"
        case .askFirst: "asks before using tools you haven\u{2019}t always allowed"
        case .trusted: "usually reads without asking, asks before changes you haven\u{2019}t always allowed"
        case .fullAccess: "runs tools without asking"
        }
        return "\(name(level)): \(does)"
    }

    var content: some ElementGroup {
        let app = app
        let session = app.current
        let global = app.permissionSettings.level
        let effective = session?.permissionLevel ?? global
        let choice = Binding<Choice>(
            get: { session?.permissionLevel.map(Choice.level) ?? .useDefault },
            set: { new in
                switch new {
                case .useDefault: session?.permissionLevel = nil
                case .level(let level): session?.permissionLevel = level
                }
            })
        // The menu's items are toggles, so the chosen one is ticked.
        let pick = { (value: Choice) in
            Binding(get: { choice.wrappedValue == value }, set: { _ in choice.wrappedValue = value })
        }
        HStack(spacing: Pixels(8)) {
            if !app.permissionSettings.scopes.sandbox {
                badge("Sandbox off", symbol: "lock.open", id: "sandbox.off")
            }
            // An agent chat runs none of the app's tools, so a level says nothing there.
            if session?.agent == nil {
                if effective == .fullAccess {
                    badge("Full access", symbol: "bolt", id: "full-access-badge")
                }
                let words = "Permission level: \(Self.name(effective))"
                Menu {
                    Toggle(isOn: pick(.useDefault)) { Text(verbatim: "Use default (\(Self.name(global)))") }
                    Toggle(isOn: pick(.level(.chatOnly))) { Text(verbatim: Self.name(.chatOnly)) }
                    Toggle(isOn: pick(.level(.askFirst))) { Text(verbatim: Self.name(.askFirst)) }
                    Toggle(isOn: pick(.level(.trusted))) { Text(verbatim: Self.name(.trusted)) }
                    Toggle(isOn: pick(.level(.fullAccess))) { Text(verbatim: Self.name(.fullAccess)) }
                } label: {
                    Image(systemName: HelpIcon.permissions.symbol).font(.system(size: 14)).foregroundColor(.mutedInk)
                }
                .background(Color.clear)
                .border(Color.clear, width: Pixels(0))
                .disabled(session == nil)
                .help(Self.help(effective))
                .accessibilityLabel(words)
                .accessibilityHint(Self.help(effective))
                .accessibilityIdentifier("permission-level")
            }
        }
    }
}

/// A tool's picture: the snapshot thumbnail (a click opens the sheet) with `Hide` under it, or when hidden one line with
/// `Show`. A web tool's page also gets `Open in Safari`. A hidden picture is never decoded.
struct PageLinks: Component {
    let id: String
    let call: ToolCall
    let url: String?
    let snapshotFile: String?
    let ui: ChatUIState
    var hidden = false
    var onPictureHidden: ((String, Bool) -> Void)?

    var content: some ElementGroup {
        let id = id, ui = ui, file = snapshotFile, hidden = hidden, onPictureHidden = onPictureHidden
        let isWeb = call.name.hasPrefix("web_")
        let page = isWeb ? url.flatMap { URL(string: $0) } : nil
        VStack(alignment: .leading, spacing: Pixels(6)) {
            if let file, hidden {
                HStack(spacing: Pixels(6)) {
                    Text("Image hidden \u{00B7}").font(size: 11).foregroundColor(.mutedInk)
                    IconButton(.show, id: "snapshot-show-\(id)", size: 24) { onPictureHidden?(id, false) }
                    if let page { Self.safariButton(id: id, page: page, ui: ui) }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("snapshot-hidden-\(id)")
                .onAppear { ui.snapshots.drop(blockID: id) }
            } else {
                if let file {
                    SnapshotThumbnail(id: id, file: file, ui: ui, label: isWeb ? "Page snapshot" : "Picture")
                }
                if file != nil && onPictureHidden != nil || page != nil {
                    HStack(spacing: Pixels(4)) {
                        if file != nil, onPictureHidden != nil {
                            IconButton(.hide, id: "snapshot-hide-\(id)", size: 24) {
                                // A closed chip shows no "Image hidden" line, which would let go of it.
                                ui.snapshots.drop(blockID: id)
                                onPictureHidden?(id, true)
                            }
                        }
                        if let page { Self.safariButton(id: id, page: page, ui: ui) }
                    }
                }
            }
        }
    }

    @ElementBuilder
    private static func safariButton(id: String, page: URL, ui: ChatUIState) -> some ElementGroup {
        IconButton(.openInBrowser, id: "open-in-safari-\(id)", size: 24) { ui.openURL(page) }
    }
}

/// A `watch_video` step's frames: the strip with `Hide` at the end of its line of times, or when hidden one line with `Show`. A hidden strip is never
/// worked out or decoded.
struct ClipLinks: Component {
    let id: String
    let call: ToolCall
    let clip: VideoClip
    let ui: ChatUIState
    var hidden = false
    var onPictureHidden: ((String, Bool) -> Void)?
    var frameWidth = VideoStrip.stepFrame

    var content: some ElementGroup {
        let id = id, ui = ui, clip = clip, hidden = hidden, onPictureHidden = onPictureHidden, frameWidth = frameWidth
        let name = VisibleText.label(ToolBlockView.watchedName(call) ?? "Video")
        VStack(alignment: .leading, spacing: Pixels(6)) {
            if hidden {
                HStack(spacing: Pixels(6)) {
                    Text("Frames hidden \u{00B7}").font(size: 11).foregroundColor(.mutedInk)
                    IconButton(.show, id: "clip-show-\(id)", size: 24) { onPictureHidden?(id, false) }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("clip-hidden-\(id)")
                .onAppear { ui.clips.drop(.call(call.id)) }
            } else {
                VideoStrip(key: .call(call.id), name: name, clip: clip, ui: ui, width: frameWidth, spacing: 1, fits: true).equatable()
                    .overlay(alignment: .bottomTrailing) {
                        // As tall as the line of times with its gap, so it takes no room of its own.
                        if onPictureHidden != nil {
                            IconButton(.hide, id: "clip-hide-\(id)", size: Double(VideoStrip.captionHeight),
                                       fill: .bubbleFill) { onPictureHidden?(id, true) }
                        }
                    }
            }
        }
    }
}

/// The 240-point thumbnail of a tool's picture. A placeholder stands in until the decode lands.
struct SnapshotThumbnail: Component {
    let id: String
    let file: String
    let ui: ChatUIState
    var label = "Page snapshot"
    @Environment(\.displayScale) var displayScale

    var content: some ElementGroup {
        let id = id, file = file, ui = ui, scale = displayScale, label = label
        let bitmap = ui.snapshots.bitmaps[id]
        Button { ui.snapshotSheet = SnapshotSheetItem(id: id) } label: {
            if let bitmap {
                let width = SnapshotThumbnails.thumbnailWidth
                let shown = min(SnapshotThumbnails.maxThumbnailHeight, width * Float(bitmap.height) / Float(bitmap.width))
                Image(bitmap, scale: Float(bitmap.width) / width, label: Text(verbatim: label))
                    .frame(width: Pixels(width), height: Pixels(shown), alignment: .topLeading)
                    .clipped()
            } else {
                Color.markdownCodeFill.frame(width: Pixels(SnapshotThumbnails.thumbnailWidth), height: Pixels(150))
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("snapshot-\(id)")
        .onAppear { ui.snapshots.loadThumbnail(blockID: id, file: file, scale: scale) }
    }
}

/// The sheet over the chat: the page's snapshot at full size, its address and `Open in Safari`.
struct SnapshotSheet: Component {
    let id: String
    let record: ToolBlockRecord?
    let ui: ChatUIState

    static let width: Float = 480

    var content: some ElementGroup {
        let id = id, ui = ui, record = record
        let full = ui.snapshots.full?.blockID == id ? ui.snapshots.full?.bitmap : nil
        let page = record?.url.flatMap { URL(string: $0) }
        VStack(alignment: .leading, spacing: Pixels(10)) {
            if let full {
                Image(full, scale: Float(full.width) / Self.width, label: Text("Page snapshot"))
                    .accessibilityIdentifier("snapshot-full-\(id)")
            } else {
                Color.markdownCodeFill.frame(width: Pixels(Self.width), height: Pixels(300))
            }
            if let url = record?.url {
                Text(verbatim: url).font(size: 12).foregroundColor(.mutedInk).lineLimit(2).lineSpacing(TextSpacing.small)
                    .frame(width: Pixels(Self.width), alignment: .leading)
                    .accessibilityIdentifier("snapshot-url-\(id)")
            }
            HStack(spacing: Pixels(8)) {
                if let page {
                    IconButton(.openInBrowser, id: "sheet-open-in-safari-\(id)") { ui.openURL(page) }
                }
                Spacer()
                IconButton(.close, id: "snapshot-close-\(id)") { ui.snapshotSheet = nil }
            }
            .frame(width: Pixels(Self.width))
        }
        .padding(inset(16, 16))
        .onAppear { if let file = record?.snapshotFile { ui.snapshots.loadFull(blockID: id, file: file) } }
        .onDisappear { ui.snapshots.dropFull() }
    }
}
