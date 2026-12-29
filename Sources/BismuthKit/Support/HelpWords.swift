/// Every icon that stands in for words, with its SF Symbol and what it says on hover and to VoiceOver.
enum HelpIcon: CaseIterable {
    // Title bar, chat list and chat.
    case search, newChat, settings, modelSettings, permissions, addFile, send, stop, edit, steer, remove
    case copy, answerAgain, showSummary, close, leavesThisMac, queued
    // Settings and lists.
    case add, pasteJSON, again, save, details, chooseFile, copyPairingLink, donePairing, unpair, showAll, markSafe, keepSecret
    // Settings tabs.
    case modelsTab, permissionsTab, mcpTab, agentsTab, picturesTab, serveTab, phoneTab, appearanceTab, updatesTab
    // Picture and clip sheets.
    case previous, next, openInBrowser
    // The task card.
    case editTask
    // A step's pictures and frames.
    case show, hide
    // Off a list, with nothing deleted.
    case takeOff

    var symbol: String {
        switch self {
        case .search: "magnifyingglass"
        case .newChat: "square.and.pencil"
        case .settings: "gear"
        case .modelSettings: "slider.horizontal.3"
        case .permissions, .markSafe, .permissionsTab: "checkmark.shield"
        case .addFile, .add: "plus"
        case .send: "arrow.up"
        case .stop: "stop.fill"
        case .edit: "pencil"
        case .steer: "arrow.turn.up.right"
        case .remove: "trash"
        case .copy: "doc.on.doc"
        case .answerAgain, .again: "arrow.clockwise"
        case .showSummary: "text.alignleft"
        case .close: "xmark"
        case .leavesThisMac, .agentsTab: "cloud"
        case .queued: "clock"
        case .pasteJSON: "doc.on.clipboard"
        case .save: "arrow.down.to.line"
        case .details: "info.circle"
        case .chooseFile: "folder"
        case .copyPairingLink: "link"
        case .donePairing: "checkmark"
        case .unpair: "iphone.slash"
        case .showAll: "list.bullet"
        case .keepSecret: "lock"
        case .modelsTab: "shippingbox"
        case .mcpTab: "puzzlepiece.extension"
        case .picturesTab: "photo"
        case .serveTab: "antenna.radiowaves.left.and.right"
        case .phoneTab: "iphone"
        case .appearanceTab: "paintbrush"
        case .updatesTab: "arrow.triangle.2.circlepath"
        case .previous: "chevron.left"
        case .next: "chevron.right"
        case .openInBrowser: "safari"
        case .editTask: "square.and.pencil"
        case .show: "eye"
        case .hide: "eye.slash"
        case .takeOff: "trash"
        }
    }

    var words: String {
        switch self {
        case .search: "Search chats"
        case .newChat: "New chat"
        case .settings: "Settings"
        case .modelSettings: "Model settings"
        case .permissions: "Permission level"
        case .addFile: "Add a file"
        case .send: "Send"
        case .stop: "Stop"
        case .edit: "Edit"
        case .steer: "Steer"
        case .remove: "Remove"
        case .copy: "Copy"
        case .answerAgain: "Answer again"
        case .showSummary: "Show the summary"
        case .close: "Close"
        case .leavesThisMac: "Leaves this Mac"
        case .queued: "Queued"
        case .add: "Add"
        case .pasteJSON: "Paste a server\u{2019}s JSON"
        case .again: "Try again"
        case .save: "Download or save"
        case .details: "Details"
        case .chooseFile: "Choose a file"
        case .copyPairingLink: "Copy the pairing link"
        case .donePairing: "Done pairing"
        case .unpair: "Unpair this phone"
        case .showAll: "Show all"
        case .markSafe: "Mark as safe"
        case .keepSecret: "Keep secret"
        case .modelsTab: "Models"
        case .permissionsTab: "Permissions"
        case .mcpTab: "MCP servers"
        case .agentsTab: "Claude and Codex"
        case .picturesTab: "Pictures"
        case .serveTab: "Serve"
        case .phoneTab: "Phone"
        case .appearanceTab: "Appearance"
        case .updatesTab: "Updates"
        case .previous: "Previous"
        case .next: "Next"
        case .openInBrowser: "Open in Safari"
        case .editTask: "Edit the task"
        case .show: "Show"
        case .hide: "Hide"
        case .takeOff: "Take off this list"
        }
    }
}
