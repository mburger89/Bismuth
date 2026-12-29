import Foundation

/// Quitting while a chat can't be saved: try once more, then ask.
extension AppModel {
    static func quitWarning(_ count: Int) -> String {
        count == 1 ? "1 chat couldn\u{2019}t be saved. Quitting loses its newest messages."
            : "\(count) chats couldn\u{2019}t be saved. Quitting loses their newest messages."
    }

    /// Whether the quit may go on: at once when everything is saved or the last try works, else by the person's answer.
    /// The window shows the question (`quitQuestion`); `presentQuitQuestion` brings it where it can be seen first.
    /// With no window to show it, nothing is lost: the app stays.
    public func mayQuit() async -> Bool {
        if quitQuestion == nil {
            let unsaved = await saveFailedChatsAgain()
            guard unsaved > 0 else { return true }
            // Another caller may have asked during the wait.
            guard presentQuitQuestion?(quitQuestion == nil) ?? true else { return false }
            quitQuestion = Self.quitWarning(unsaved)
        } else {
            _ = presentQuitQuestion?(false)
        }
        return await withCheckedContinuation { quitAnswers.append($0) }
    }

    public func answerQuit(_ quit: Bool) {
        guard quitQuestion != nil else { return }
        quitQuestion = nil
        let waiting = quitAnswers
        quitAnswers = []
        for answer in waiting { answer.resume(returning: quit) }
    }
}
