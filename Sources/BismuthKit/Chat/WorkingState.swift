import Foundation

/// What a reply that has nothing to show yet is waiting for, and since when.
public struct WorkingState: Equatable, Sendable {
    public enum Wait: Equatable, Sendable {
        /// The model is loading.
        case loading(String)
        /// Another chat, or the local server, has the engine.
        case otherChat
        /// The model reads the prompt of the first step.
        case reading
        /// A later step, such as the one after a tool, until its first words.
        case working
    }
    public var wait: Wait
    /// When this wait began (not the reply): the seconds count from here.
    public var since: Date

    var words: String {
        switch wait {
        case .loading(let model): "Loading \(model)\u{2026}"
        case .otherChat: "Waiting for another chat\u{2026}"
        case .reading: "Reading your message\u{2026}"
        case .working: "Working\u{2026}"
        }
    }

    /// Whole seconds waited, from the third on; nil before, so a quick reply shows no counter.
    func seconds(at date: Date) -> Int? {
        // A hair of slack: a clock's tick may land just short of a whole second.
        let seconds = Int(date.timeIntervalSince(since) + 0.01)
        return seconds >= 3 ? seconds : nil
    }
}
