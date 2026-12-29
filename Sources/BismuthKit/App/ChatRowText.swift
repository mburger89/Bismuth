import BismuthCore
import BismuthWire
import Foundation

/// What a running chat is at, for its row in the list. All of it is words that change rarely, never per token.
struct ChatActivity: Equatable, Sendable {
    /// What it asks, while it waits for the user.
    var asks: String?
    /// The task card's current step, and how far its plan is ("3 of 4"); both nil without a plan.
    var step: String?
    var progress: String?
    /// What it does, for a chat with no plan.
    var doing: String?
    /// It waits for its turn, and for whom (a chat's title or an API client).
    var waits = false
    var waitsFor: String?
}

/// The words of a row in the chat list.
enum ChatRowText {
    struct Line: Equatable {
        enum Kind: Equatable { case preview, match, working, asks, failed, limit }
        var kind: Kind
        var text: String
        /// The characters of `text` a search found.
        var bold: Range<Int>?
    }

    /// The most characters shown before what a search found, so a narrow row still shows it.
    private static let leadIn = 18

    /// The second line. `limitReached` is what an idle agent's chat says until its limit starts again.
    static func line(state: ChatRowState, activity: ChatActivity?, preview: String, match: SearchMatch?,
                     saveFailed: Bool, limitReached: String? = nil) -> Line {
        if state == .awaitingApproval { return Line(kind: .asks, text: activity?.asks ?? "Needs your OK") }
        if saveFailed { return Line(kind: .failed, text: "Couldn\u{2019}t be saved") }
        if let match { return snippet(match) }
        switch state {
        case .waiting(let name):
            return Line(kind: .working, text: name.map { "Starts after \($0)" } ?? "Waiting for its turn")
        case .running:
            return Line(kind: .working, text: activity?.step ?? activity?.doing ?? "Working\u{2026}")
        case .idle, .awaitingApproval:
            if let limitReached { return Line(kind: .limit, text: limitReached) }
            return Line(kind: .preview, text: preview)
        }
    }

    /// "Claude limit reached until 14:30", with the day as the chat says it when that is not today.
    static func limitReached(_ agent: AgentKind, until date: Date?, now: Date, calendar: Calendar, locale: Locale) -> String {
        let words = "\(agent.name) limit reached"
        guard let date else { return words }
        return "\(words) until \(LimitFigures.when(date, now: now, calendar: calendar, locale: locale))"
    }

    private static func snippet(_ match: SearchMatch) -> Line {
        var text = Array(match.text)
        var range = match.range.clamped(to: 0..<text.count)
        if range.lowerBound > leadIn {
            var cut = range.lowerBound - leadIn
            // Start at a word, when one starts before the match.
            if let space = text[cut..<range.lowerBound].firstIndex(of: " ") { cut = space + 1 }
            cut = VisibleText.cut(text, at: cut)
            if cut > 0 {
                text.replaceSubrange(0..<cut, with: "\u{2026}")
                range = (range.lowerBound - cut + 1)..<(range.upperBound - cut + 1)
            }
        }
        return Line(kind: .match, text: String(text), bold: range)
    }

    /// "10:46" today, "Sun" within a week, then "15 Dec", with the year in another year.
    static func time(_ date: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
        var style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date),
                                           to: calendar.startOfDay(for: now)).day ?? 0
        if days == 0 {
            style = style.hour().minute()
        } else if days > 0, days < 7 {
            style = style.weekday(.abbreviated)
        } else if calendar.isDate(date, equalTo: now, toGranularity: .year) {
            style = style.day().month(.abbreviated)
        } else {
            style = style.day().month(.abbreviated).year()
        }
        return date.formatted(style)
    }
}

/// The list's safe titles and previews, each worked out once and kept until the chat's own words change. A search
/// match is new with every key, so it is spelled each time.
@MainActor
final class ShownChats {
    private struct Words {
        var raw: String
        var shown: String
    }
    private var titles: [UUID: Words] = [:]
    private var previews: [UUID: Words] = [:]
    /// Deleted chats: a list read before the delete may still name them.
    private var forgotten: Set<UUID> = []
    /// How often a title or a preview was worked out.
    private(set) var computations = 0
    /// The chats whose titles are kept.
    var kept: Int { titles.count }

    func shown(_ chat: ChatSummary) -> ChatSummary {
        var shown = chat
        shown.title = words(chat.title, of: chat.id, in: &titles)
        shown.preview = words(chat.preview, of: chat.id, in: &previews)
        shown.match = chat.match.map(Self.shown)
        return shown
    }

    func forget(_ id: UUID) {
        forgotten.insert(id)
        titles[id] = nil
        previews[id] = nil
    }

    private func words(_ raw: String, of id: UUID, in kept: inout [UUID: Words]) -> String {
        if let words = kept[id], words.raw == raw { return words.shown }
        computations += 1
        let shown = VisibleText.label(raw)
        if !forgotten.contains(id) { kept[id] = Words(raw: raw, shown: shown) }
        return shown
    }

    /// Spelled in three parts, so that the range stays on what was found.
    private static func shown(_ match: SearchMatch) -> SearchMatch {
        let text = Array(match.text)
        let range = match.range.clamped(to: 0..<text.count)
        let parts = VisibleText.label(parts: [0..<range.lowerBound, range, range.upperBound..<text.count].map { String(text[$0]) })
        let through = parts[0] + parts[1]
        return SearchMatch(text: through + parts[2], range: parts[0].count..<through.count)
    }
}
