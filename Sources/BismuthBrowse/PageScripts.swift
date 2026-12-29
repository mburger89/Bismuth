import BismuthCore
import Foundation

/// A page as the model reads it: its readable text, its headings and its numbered links.
public struct PageContent: Sendable, Equatable {
    public var title: String
    public var url: String
    public var text: String
    public var headings: [String]
    public var links: [PageLink]

    public init(title: String, url: String, text: String, headings: [String], links: [PageLink]) {
        self.title = title
        self.url = url
        self.text = text
        self.headings = headings
        self.links = links
    }
}

/// One link on a page. Numbers start at 1 so the model can open a link by its number.
public struct PageLink: Sendable, Equatable {
    public var number: Int
    public var text: String
    public var url: String

    public init(number: Int, text: String, url: String) {
        self.number = number
        self.text = text
        self.url = url
    }
}

/// One search hit.
public struct SearchResult: Sendable, Equatable {
    public var number: Int
    public var title: String
    public var url: String
    public var snippet: String

    public init(number: Int, title: String, url: String, snippet: String) {
        self.number = number
        self.title = title
        self.url = url
        self.snippet = snippet
    }
}

extension SearchEngine {
    /// The page that lists results for `query`. The query is percent-encoded as a query-string value.
    public func resultsURL(query: String) -> URL {
        let base: String
        switch self {
        case .duckDuckGo: base = "https://html.duckduckgo.com/html/?q="
        case .brave: base = "https://search.brave.com/search?q="
        case .bing: base = "https://www.bing.com/search?q="
        case .google: base = "https://www.google.com/search?q="
        }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let encoded = query.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        guard let url = URL(string: base + encoded) else { preconditionFailure("a fixed address and an encoded query make a URL") }
        return url
    }
}

/// Reads pages through `BrowserSurface.evaluate`. The scripts only read; none of them changes the DOM.
///
/// Every script runs in the browser's isolated content world, so the page cannot see, replace or fake any of it (not
/// `window.__bismuth`, nor `Array.prototype` or `querySelectorAll`). Readability (about 90 KB) is sent once per page:
/// a tiny check asks whether `window.__bismuth` is an own property of that world's window, and the
/// library is installed only when it does not. A navigation clears the page's globals, so each new page gets it once.
/// The small scripts (a few KB) are sent with each call.
@MainActor
public enum PageScripts {
    /// The text and links of the current page.
    public static func readPage(on browser: BrowserSurface) async throws -> PageContent {
        await load(["Readability", "extract"])
        try await installLibrary(on: browser)
        let value = try await browser.evaluate("(\(source("extract")))('full')")
        return PageContent(
            title: value["title"]?.stringValue ?? "",
            url: value["url"]?.stringValue ?? "",
            text: value["text"]?.stringValue ?? "",
            headings: (value["headings"]?.arrayValue ?? []).compactMap(\.stringValue),
            links: numberedLinks(value["links"])
        )
    }

    /// Up to 10 results from the current page, read with the markup of `engine`. When that finds nothing the first
    /// links of the page stand in.
    public static func searchResults(on browser: BrowserSurface, engine: SearchEngine) async throws -> [SearchResult] {
        let name: String
        switch engine {
        case .duckDuckGo: name = "search-duckduckgo"
        case .brave: name = "search-brave"
        case .bing: name = "search-bing"
        case .google: name = "search-google"
        }
        await load([name, "extract"])
        let hits = try await browser.evaluate(source(name)).arrayValue ?? []
        var results: [SearchResult] = []
        for hit in hits {
            guard let url = hit["url"]?.stringValue, !url.isEmpty else { continue }
            results.append(SearchResult(
                number: results.count + 1, title: hit["title"]?.stringValue ?? url, url: url,
                snippet: hit["snippet"]?.stringValue ?? ""
            ))
            if results.count == 10 { break }
        }
        if !results.isEmpty { return results }
        let fallback = try await browser.evaluate("(\(source("extract")))('links')")
        return numberedLinks(fallback["links"]).prefix(10).map {
            SearchResult(number: $0.number, title: $0.text, url: $0.url, snippet: "")
        }
    }

    /// `captcha`, `login required`, `consent wall`, or nil when the page looks like ordinary content (or cannot be read).
    public static func blockedReason(on browser: BrowserSurface) async -> String? {
        await load(["blocked"])
        return try? await browser.evaluate(source("blocked")).stringValue
    }

    // MARK: Loading

    private static func installLibrary(on browser: BrowserSurface) async throws {
        let present = try await browser.evaluate("Object.prototype.hasOwnProperty.call(window, '__bismuth')")
        if present.boolValue == true { return }
        let library = source("Readability")
        _ = try await browser.evaluate("""
        (function () {
        \(library)
        Object.defineProperty(window, '__bismuth', { value: { Readability: Readability }, configurable: true });
        })()
        """)
    }

    private static func numberedLinks(_ value: JSONValue?) -> [PageLink] {
        (value?.arrayValue ?? []).compactMap { item -> (String, String)? in
            guard let url = item["url"]?.stringValue else { return nil }
            return (item["text"]?.stringValue ?? "", url)
        }
        .enumerated().map { PageLink(number: $0.offset + 1, text: $0.element.0, url: $0.element.1) }
    }

    private static var cache: [String: String] = [:]

    /// Reads the scripts off the main actor (Readability is about 90 KB) the first time they are needed, then caches them.
    private static func load(_ names: [String]) async {
        let missing = names.filter { cache[$0] == nil }
        guard !missing.isEmpty else { return }
        let loaded = await Task.detached { () -> [String: String] in
            var out: [String: String] = [:]
            for name in missing {
                if let url = Bundle.module.url(forResource: name, withExtension: "js", subdirectory: "Scripts"),
                   let text = try? String(contentsOf: url, encoding: .utf8) { out[name] = text }
            }
            return out
        }.value
        for name in missing { cache[name] = loaded[name] ?? "null" }
    }

    /// Cached text of a script; `load` has run for it by now.
    private static func source(_ name: String) -> String { cache[name] ?? "null" }
}
