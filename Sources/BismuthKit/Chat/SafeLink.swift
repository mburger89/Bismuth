import AppKit
import Foundation
import MetalUI
import MetalUIMarkdown

/// Which addresses a click may hand to the system: web pages and mail to somebody.
enum SafeLink {
    /// `url` when it is an `http` or `https` address with a host.
    static func page(_ url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host()?.isEmpty == false else { return nil }
        return url
    }

    /// `url` when a link in drawn Markdown may open it: a page, or a `mailto:` address with a recipient.
    static func opens(_ url: URL) -> URL? {
        if url.scheme?.lowercased() == "mailto" {
            return URLComponents(url: url, resolvingAgainstBaseURL: false)?.path.contains("@") == true ? url : nil
        }
        return page(url)
    }

    /// Whether MetalUI may draw a link somewhere in `block`. It may say yes for none, never no for one.
    static func mayHoldLink(_ block: MarkdownBlock) -> Bool {
        switch block.kind {
        case .paragraph(let text), .heading(_, let text): mayHoldLink(text)
        case .blockQuote(let blocks): blocks.contains(where: mayHoldLink)
        case .list(_, _, _, let items): items.contains { $0.contains(where: mayHoldLink) }
        case .table(_, let header, let rows): header.contains(where: mayHoldLink) || rows.contains { $0.contains(where: mayHoldLink) }
        case .codeBlock, .thematicBreak: false
        }
    }

    /// A bracket, `<`, `@`, `&` (a character written by name or number can make a mail address), `://` or `www.`.
    private static func mayHoldLink(_ text: String) -> Bool {
        var last3: (UInt8, UInt8, UInt8) = (0, 0, 0)
        for byte in text.utf8 {
            switch byte {
            case UInt8(ascii: "["), UInt8(ascii: "<"), UInt8(ascii: "@"), UInt8(ascii: "&"): return true
            case UInt8(ascii: "/") where last3.1 == UInt8(ascii: ":") && last3.2 == UInt8(ascii: "/"): return true
            // `| 0x20` lowers an ASCII letter.
            case UInt8(ascii: ".") where last3.0 | 0x20 == UInt8(ascii: "w") && last3.1 | 0x20 == UInt8(ascii: "w")
                && last3.2 | 0x20 == UInt8(ascii: "w"): return true
            default: break
            }
            last3 = (last3.1, last3.2, byte)
        }
        return false
    }
}

/// What a click on a link does: an allowed address is opened, any other only sounds the alert.
@MainActor
final class LinkOpener {
    /// Opens a page outside a drawn text (a button); tests replace it. Under the test runner the default does nothing.
    var openPage: @MainActor (URL) -> Void = { if !AppModel.runningUnderTests { NSWorkspace.shared.open($0) } }
    /// Says that an address was not opened; tests replace it. Under the test runner the default is silent.
    var refuse: @MainActor (URL) -> Void = { _ in if !AppModel.runningUnderTests { NSSound.beep() } }

    /// Which address a link opens, if any; tests replace it.
    var decide: @MainActor (URL) -> URL? = SafeLink.opens

    /// For Markdown that belongs to no chat.
    static let standard = LinkOpener()

    /// Opens a page; anything else is refused.
    func open(_ url: URL) {
        if let page = SafeLink.page(url) { openPage(page) } else { refuse(url) }
    }

    /// The `\.openURL` of drawn Markdown. The window opens what is allowed.
    var action: OpenURLAction {
        OpenURLAction { [self] url in
            guard let safe = decide(url) else {
                refuse(url)
                return .discarded
            }
            return .systemAction(safe)
        }
    }
}
