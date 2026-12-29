// Adapted from Alloy MarkdownText.swift at ff5563e
import Foundation
import MetalUI
import MetalUIMarkdown

/// One parsed `MarkdownDocument` per block id, owned by `TranscriptView` (in `@State`, so a render does not rebuild
/// it) and handed to the lazy rows. A reply that streams in grows by suffix: when `text` extends the cached text only
/// the new bytes are appended (O(token)); any other change parses the text again.
@MainActor
public final class MarkdownCache {
    private struct Entry {
        var text: String
        var document: MarkdownDocument
    }

    private var entries: [String: Entry] = [:]

    public init() {}
    /// How many times a whole text was parsed (a first sight or a non-extending change). Streaming appends do not count.
    private(set) var parseCount = 0
    /// How many times a suffix was appended to a cached document.
    private(set) var appendCount = 0

    /// The document of `text` for `blockID`. The same text answers the cached document; an extension of the cached text
    /// appends the suffix; anything else parses `text` anew.
    func document(for blockID: String, text: String) -> MarkdownDocument {
        if var entry = entries[blockID] {
            if entry.text == text { return entry.document }
            if text.utf8.count > entry.text.utf8.count, text.utf8.starts(with: entry.text.utf8) {
                entries[blockID] = nil   // let the document be the only holder, so it appends in place
                entry.document.append(String(decoding: text.utf8.dropFirst(entry.text.utf8.count), as: UTF8.self))
                entry.text = text
                entries[blockID] = entry
                appendCount += 1
                return entry.document
            }
        }
        parseCount += 1
        let document = MarkdownDocument(parsing: text)
        entries[blockID] = Entry(text: text, document: document)
        return document
    }
}

/// The transcript's Markdown look. Colours are `ThemeColorKey` tokens. Code lines stay whole inside a horizontal
/// scroller and tables scroll sideways; a vertical wheel over either reaches the transcript (MetalUI 7523f587).
@MainActor
let bismuthMarkdownTheme: MarkdownTheme = {
    var theme = MarkdownTheme()
    theme.bodyFont = .system(size: 14)
    theme.headingFonts = [Font.system(size: 20).bold(), Font.system(size: 17).bold(), Font.system(size: 15).bold(),
                          Font.system(size: 14).bold(), Font.system(size: 13).bold(), Font.system(size: 13).bold()]
    theme.codeFont = .system(size: 12, design: .monospaced)
    theme.codeCaptionFont = .system(size: 11)
    theme.inlineCodeBackground = .markdownCodeFill
    theme.codeBlockBackground = .markdownCodeFill
    theme.quoteBar = .markdownQuoteBar
    theme.tableRule = .markdownRule
    theme.codeWraps = false
    theme.tableScrolls = true
    theme.showsCodeCopyButton = true   // MetalUI's own button; also covers fences nested in lists and quotes
    return theme
}()

/// A reply's Markdown as blocks, inside one row of the transcript's lazy stack. Code blocks carry MetalUI's built-in
/// Copy button (`MarkdownTheme.showsCodeCopyButton`, an icon labelled "Copy code", identified `copy-code-<blockID>-<top-level block id>-<n>`). Fences are coloured by
/// `bismuthCodeHighlighter`; an unknown or missing language stays plain monospace.
struct MarkdownText: Component, @MainActor Equatable {
    let blockID: String
    let text: String
    let cache: MarkdownCache
    var opener = LinkOpener.standard

    static func == (l: MarkdownText, r: MarkdownText) -> Bool {
        l.blockID == r.blockID && l.text == r.text && l.cache === r.cache && l.opener === r.opener
    }

    var content: some ElementGroup {
        let document = cache.document(for: blockID, text: text)
        let blockID = blockID, opener = opener
        VStack(alignment: .leading, spacing: bismuthMarkdownTheme.blockSpacing) {
            ForEach(document.blocks, id: \.id) { block in
                MarkdownTopBlock(blockID: blockID, block: block, opener: opener).equatable()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// MetalUI's built-in fence highlighter with its default light/dark palette. One shared instance: highlighters are
/// compared by identity, so a new one per render would defeat the equatable fast path.
let bismuthCodeHighlighter = BasicCodeHighlighter()

/// One top-level block; equatable so a streaming token rebuilds only the last one.
struct MarkdownTopBlock: Component, @MainActor Equatable {
    let blockID: String
    let block: MarkdownBlock
    /// The chat's picture drawer, for assistant answers only; `nil` draws pictures as alt text.
    var imageProvider: AnswerImageProvider?
    /// Decides what a click on a link does.
    var opener = LinkOpener.standard

    var content: some ElementGroup {
        let view = MarkdownBlockView(block).codeHighlighter(bismuthCodeHighlighter)
            .markdownImageProvider(imageProvider)
            .markdownTheme(theme)
            .equatable()
        // The action cannot be compared, so all below it is built again every frame: only where a link may be.
        if SafeLink.mayHoldLink(block) {
            view.environment(\.openURL, opener.action).lineSpacing(lineSpacing)
        } else {
            view.lineSpacing(lineSpacing)
        }
    }

    /// A table's rows stay as they are: none of two lines is drawn. A fence inside a list or a quote takes the words'.
    private var lineSpacing: Double {
        switch block.kind {
        case .codeBlock: TextSpacing.code
        case .table: 0
        default: TextSpacing.prose
        }
    }

    private var theme: MarkdownTheme {
        var theme = Self.theme(blockID: blockID, blockNumber: block.id)
        if case .table = block.kind { theme.bodyFont = .system(size: 13) }
        return theme
    }

    /// MetalUI numbers Copy buttons from 0 within each `MarkdownBlockView`, so the prefix carries the reply's block id
    /// and the top-level block's own id (assigned once by the document and stable while the reply streams):
    /// `copy-code-<blockID>-<block.id>-<n>` is unique in the transcript. The prefix is a function of the stored
    /// values `==` compares, so the equatable fast path is unchanged.
    static func theme(blockID: String, blockNumber: Int) -> MarkdownTheme {
        var theme = bismuthMarkdownTheme
        theme.codeCopyButtonIdentifierPrefix = "copy-code-\(blockID)-\(blockNumber)-"
        return theme
    }

    static func == (l: MarkdownTopBlock, r: MarkdownTopBlock) -> Bool {
        l.blockID == r.blockID && l.block == r.block && l.imageProvider === r.imageProvider && l.opener === r.opener
    }
}
