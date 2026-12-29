import BismuthCore
import BismuthWire

/// Names from files and other programs, spelled where they are shown. What is kept, sent and saved stays as it is.
extension ModelEntry {
    var shownName: String { VisibleText.label(displayName) }
}

extension ImageAttachment {
    var shownName: String { VisibleText.label(name) }
}

extension ChatAgent {
    var shownTitle: String { VisibleText.label(title) }
}
