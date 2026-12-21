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

    /// How many characters of a result show before `Show all`.
    static let resultLimit = 4_000

    /// Counts `content` runs, so tests can see that a finished block is not rebuilt.
    @MainActor static var buildCount = 0

    @MainActor private static func noteBuild() { buildCount += 1 }

    /// The record by value and the UI state by identity; the closures are functions of the host.
    static func == (l: ToolBlockView, r: ToolBlockView) -> Bool {
        l.id == r.id && l.record == r.record && l.ui === r.ui
            && (l.onApprove == nil) == (r.onApprove == nil) && (l.onDeny == nil) == (r.onDeny == nil)
            && (l.onPictureHidden == nil) == (r.onPictureHidden == nil) && l.waiting == r.waiting
    }

    var content: some ElementGroup {
        let _ = Self.noteBuild()
        let id = id, record = record, ui = ui, onApprove = onApprove, onDeny = onDeny, onPictureHidden = onPictureHidden
        let awaiting = record.status == .awaitingApproval
        // Read through `@Observable`: the user's toggle re-runs this body whatever `==` says.
        let userCollapsed = ui.overrides[id]
        let collapsed = Binding(get: { awaiting ? false : (ui.overrides[id] ?? true) },
                                set: { ui.overrides[id] = $0 })
        let expanded = !(userCollapsed ?? true) || awaiting
        let chip = Self.chip(record.status, result: record.result, waiting: waiting)
        BlockChrome(kind: .tool, title: Self.title(record), chip: chip.text, chipInk: chip.ink,
                    chipTint: chip.tint, unsandboxed: record.origin?.unsandboxed == true, collapsed: collapsed, id: id,
                    pinned: {
                        if let clip = record.clip {
                            ClipLinks(id: id, call: record.call, clip: clip, ui: ui, hidden: record.pictureHidden == true,
                                      onPictureHidden: onPictureHidden)
                        } else {
                            PageLinks(id: id, call: record.call, url: record.url, snapshotFile: record.snapshotFile, ui: ui,
                                      hidden: record.pictureHidden == true, onPictureHidden: onPictureHidden)
                        }
                    }) {
            if expanded {
                VStack(alignment: .leading, spacing: Pixels(6)) {
                    Text(verbatim: Self.prettyArguments(id: id, call: record.call, ui: ui))
                        .font(.system(size: 12, design: .monospaced)).foregroundColor(.mutedInk)
                        .accessibilityIdentifier("tool-arguments-\(id)")
                    if let result = record.result, !result.isEmpty {
                        ToolResultText(id: id, result: result, ui: ui).equatable()
                    }
                }
            }
            if awaiting {
                ApprovalRow(id: id, reason: Self.approvalReason(record), onApprove: onApprove, onDeny: onDeny)
            }
        }
    }

    // MARK: - Text

    /// The header title: the MCP step title when the record has one, else the built-in summary.
    static func title(_ record: ToolBlockRecord) -> String { record.mcpStepTitle ?? summary(record.call) }

    /// The approval prompt's reason: an MCP call names its server first.
    static func approvalReason(_ record: ToolBlockRecord) -> String? {
        guard let origin = record.origin else { return record.askReason }
        let from = "From the \(origin.server) MCP server."
        guard let ask = record.askReason, !ask.isEmpty else { return from }
        return from + " " + ask
    }

    /// The one-line summary of a call, as the header shows it.
    static func summary(_ call: ToolCall) -> String {
        func string(_ key: String) -> String {
            if case .string(let value)? = call.arguments[key] { return value }
            return ""
        }
        switch call.name {
        case "read_file": return "Read \(string("path"))"
        case "list_directory": return "Listed \(string("path"))"
        case "run_shell":
            let line = string("command").split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            return "Ran \(String(line.prefix(60)))"
        case "web_search": return "Searched the web: \(string("query"))"
        case "web_open", "web_follow": return "Opened \(host(string("url")))"
        case "web_read": return "Read \(host(string("url")))"
        case "web_back": return "Went back"
        case "watch_video": return watchedTitle(call)
        default: return call.name
        }
    }

    /// The file name of a `watch_video` call's `path`, not the whole path.
    static func watchedName(_ call: ToolCall) -> String? {
        guard case .string(let path)? = call.arguments["path"] else { return nil }
        return path.split(separator: "/").last.map(String.init) ?? path
    }

    /// `Watched demo.mp4`, with `, 1:00 to 1:30` when a range was given (`from 1:00` or `up to 1:30` when only one end was).
    /// The file's name, not its path; a time that can't be read is left out.
    static func watchedTitle(_ call: ToolCall) -> String {
        guard let name = watchedName(call) else { return "Watched a video" }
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

    /// The call's arguments as pretty JSON, made once per block (the cache lives in the UI state).
    @MainActor
    static func prettyArguments(id: String, call: ToolCall, ui: ChatUIState) -> String {
        if let cached = ui.prettyArguments[id] { return cached }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let text = (try? encoder.encode(call.arguments)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        ui.prettyArguments[id] = text
        return text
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
        let truncated = !all && cut != nil && cut != result.endIndex
        let shown = truncated ? String(result[..<cut!]) : result
        VStack(alignment: .leading, spacing: Pixels(4)) {
            Text(verbatim: shown).font(.system(size: 12, design: .monospaced))
                .accessibilityIdentifier("tool-result-\(id)")
            if truncated {
                Button { ui.fullResults.insert(id) } label: {
                    Text("Show all").font(size: 11).foregroundColor(.mutedInk)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("tool-show-all-\(id)")
            }
        }
    }
}

/// The approval prompt: why the user is asked, then `Allow once`, `Always allow` and `Deny`.
struct ApprovalRow: Component {
    let id: String
    let reason: String?
    var onApprove: ((String, Bool) -> Void)?
    var onDeny: ((String) -> Void)?

    var content: some ElementGroup {
        let id = id, onApprove = onApprove, onDeny = onDeny
        VStack(alignment: .leading, spacing: Pixels(6)) {
            if let reason, !reason.isEmpty {
                Text(verbatim: reason).font(size: 12).accessibilityIdentifier("tool-reason-\(id)")
            }
            HStack(spacing: Pixels(8)) {
                Button("Allow once") { onApprove?(id, false) }.accessibilityIdentifier("tool-allow-\(id)")
                Button("Always allow") { onApprove?(id, true) }.accessibilityIdentifier("tool-always-\(id)")
                Button("Deny") { onDeny?(id) }.accessibilityIdentifier("tool-deny-\(id)")
            }
        }
    }
}

/// The chat's permission level: a menu in the top bar, plus a red badge while the effective level is Full access.
struct PermissionLevelMenu: Component {
    let app: AppModel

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
        HStack(spacing: Pixels(8)) {
            if !app.permissionSettings.scopes.sandbox {
                Text(verbatim: "Sandbox off").font(size: 11).foregroundColor(.errorInk).padding(inset(6, 2))
                    .background(Color.errorTint).cornerRadius(Pixels(6))
                    .accessibilityIdentifier("sandbox.off")
            }
            if effective == .fullAccess {
                Text(verbatim: "Full access").font(size: 11).foregroundColor(.errorInk).padding(inset(6, 2))
                    .background(Color.errorTint).cornerRadius(Pixels(6))
                    .accessibilityIdentifier("full-access-badge")
            }
            Picker("Permission level", selection: choice) {
                Text(verbatim: "Use default (\(Self.name(global)))").tag(Choice.useDefault)
                ForEach([PermissionLevel.chatOnly, .askFirst, .trusted, .fullAccess], id: \.self) { level in
                    Text(verbatim: Self.name(level)).tag(Choice.level(level))
                }
            }
            .pickerStyle(.menu)
            .disabled(session == nil)
            .accessibilityIdentifier("permission-level")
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
                    Button { onPictureHidden?(id, false) } label: {
                        Text("Show").font(size: 11).foregroundColor(.mutedInk)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("snapshot-show-\(id)")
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
                    HStack(spacing: Pixels(12)) {
                        if file != nil, onPictureHidden != nil {
                            Button { onPictureHidden?(id, true) } label: {
                                Text("Hide").font(size: 11).foregroundColor(.mutedInk)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("snapshot-hide-\(id)")
                        }
                        if let page { Self.safariButton(id: id, page: page, ui: ui) }
                    }
                }
            }
        }
    }

    @ElementBuilder
    private static func safariButton(id: String, page: URL, ui: ChatUIState) -> some ElementGroup {
        Button { ui.openURL(page) } label: {
            Text("Open in Safari").font(size: 11).foregroundColor(.mutedInk)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("open-in-safari-\(id)")
    }
}

/// A `watch_video` step's frames: the strip with `Hide` under it, or when hidden one line with `Show`. A hidden strip is never
/// worked out or decoded.
struct ClipLinks: Component {
    let id: String
    let call: ToolCall
    let clip: VideoClip
    let ui: ChatUIState
    var hidden = false
    var onPictureHidden: ((String, Bool) -> Void)?

    var content: some ElementGroup {
        let id = id, ui = ui, clip = clip, hidden = hidden, onPictureHidden = onPictureHidden
        let name = ToolBlockView.watchedName(call) ?? "Video"
        VStack(alignment: .leading, spacing: Pixels(6)) {
            if hidden {
                HStack(spacing: Pixels(6)) {
                    Text("Frames hidden \u{00B7}").font(size: 11).foregroundColor(.mutedInk)
                    Button { onPictureHidden?(id, false) } label: {
                        Text("Show").font(size: 11).foregroundColor(.mutedInk)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("clip-show-\(id)")
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("clip-hidden-\(id)")
                .onAppear { ui.clips.drop(.call(call.id)) }
            } else {
                VideoStrip(key: .call(call.id), name: name, clip: clip, ui: ui).equatable()
                if onPictureHidden != nil {
                    Button { onPictureHidden?(id, true) } label: {
                        Text("Hide").font(size: 11).foregroundColor(.mutedInk)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("clip-hide-\(id)")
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
                Text(verbatim: url).font(size: 12).foregroundColor(.mutedInk).lineLimit(2)
                    .frame(width: Pixels(Self.width), alignment: .leading)
                    .accessibilityIdentifier("snapshot-url-\(id)")
            }
            HStack(spacing: Pixels(8)) {
                if let page {
                    Button("Open in Safari") { ui.openURL(page) }
                        .accessibilityIdentifier("sheet-open-in-safari-\(id)")
                }
                Button("Close") { ui.snapshotSheet = nil }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("snapshot-close-\(id)")
            }
        }
        .padding(inset(16, 16))
        .onAppear { if let file = record?.snapshotFile { ui.snapshots.loadFull(blockID: id, file: file) } }
        .onDisappear { ui.snapshots.dropFull() }
    }
}
