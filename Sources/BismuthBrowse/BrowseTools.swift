import BismuthCore
import Foundation

/// Whether a lease request had to queue; set by the lease actor, read after the request returns.
private final class QueuedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var queued = false
    func set() { lock.withLock { queued = true } }
    var value: Bool { lock.withLock { queued } }
}

/// The browser the web tools share, one per app. It makes the hidden browser on first use, hands it to one chat at a
/// time, and remembers what the model needs to continue: the numbered links of the last search or read, and the parts
/// of the page that was read. When the browser lets go of its page (idle release), that memory goes with it.
@MainActor
public final class BrowseSession {
    /// Makes the browser. It must call `onRelease` whenever the browser drops its page by itself.
    public typealias Factory = @MainActor (_ onRelease: @escaping @MainActor () -> Void) -> BrowserSurface

    /// Called with the chat's ID when a tool has to queue behind another chat's use of the browser. It is per chat, not
    /// per block: tool calls in one chat run one at a time, so the app can map the chat to the block it is running.
    public var onWait: (@Sendable (UUID) -> Void)?

    /// Called with the chat's ID when a tool that had to queue (`onWait` fired for it) gets the browser at last.
    public var onGranted: (@Sendable (UUID) -> Void)?

    let lease = BrowserLease()
    private let makeSurface: Factory
    private var surface: BrowserSurface?
    private var links: [PageLink] = []
    private var parts: [String] = []
    private var partsURL: String?
    private var readSnapshotTaken = false
    private var activeToken: LeaseToken?
    /// The chat whose page is in the browser. Only that chat may read, follow or go back; another chat must open its own.
    private var ownerChatID: UUID?
    /// The link lists of the pages behind the current one, mirroring the browser's back list.
    private var linkHistory: [(url: String?, links: [PageLink])] = []
    /// The page `links` came from, without its fragment. Links are used only while the browser still shows that page.
    private var linksURL: String?
    /// The page the owner last loaded or went back to. If the browser shows another page, it is not the owner's.
    private var ownedPageURL: String?

    public init(makeSurface: @escaping Factory) {
        self.makeSurface = makeSurface
    }

    /// A session on a real `HiddenBrowser` that keeps its website data under `dataStoreID`.
    public convenience init(dataStoreID: UUID, readiness: PageReadiness.Config = .standard,
                            idleTimeout: Duration = .seconds(300)) {
        self.init { onRelease in
            let browser = HiddenBrowser(dataStoreID: dataStoreID, readiness: readiness, idleTimeout: idleTimeout)
            browser.onRelease = onRelease
            return browser
        }
    }

    /// Drops the browser's page and everything remembered about it. Call it when the app quits.
    public func release() {
        forgetPage()
        (surface as? HiddenBrowser)?.release()
    }

    // MARK: Tools

    /// Runs `body` once this chat has the browser. A cancelled caller stops the load and gets `CancellationError`.
    func exclusive(chatID: UUID, _ body: @MainActor @Sendable () async throws -> ToolOutput) async throws -> ToolOutput {
        let notify = onWait
        let queued = QueuedFlag()
        let token = try await lease.acquire(chatID: chatID, onWait: { queued.set(); notify?(chatID) })
        if queued.value { onGranted?(chatID) }
        activeToken = token
        do {
            let output = try await withTaskCancellationHandler {
                try await body()
            } onCancel: {
                Task { @MainActor [weak self] in self?.stopLoad(for: token) }
            }
            try Task.checkCancellation()
            activeToken = nil
            await lease.release(token)
            return output
        } catch {
            activeToken = nil
            await lease.release(token)
            throw error
        }
    }

    /// Stops the load, but only while `token` still holds the browser.
    private func stopLoad(for token: LeaseToken) {
        if activeToken == token { surface?.stop() }
    }

    private func browser() -> BrowserSurface {
        if let surface { return surface }
        let made = makeSurface { [weak self] in self?.forgetPage() }
        surface = made
        return made
    }

    private func forgetPage() {
        ownerChatID = nil
        linkHistory = []
        linksURL = nil
        ownedPageURL = nil
        links = []
        parts = []
        partsURL = nil
        readSnapshotTaken = false
    }

    static func wrapper(_ url: String) -> String {
        webContentWrapper(url: url)
    }

    private static func failure(_ message: String) -> ToolOutput {
        ToolOutput(text: message, isError: true)
    }

    private static func notOwner() -> ToolOutput {
        failure("No page is open in this chat. Call web_search or web_open first.")
    }

    /// Opens `url` for `chatID` and waits for the page, unless the caller was cancelled first. The page the chat was on
    /// keeps its links for `back`; a page that belonged to another chat is dropped. A load that fails or is refused
    /// leaves the browser on the page it showed, so everything remembered about that page, and who owns it, stays.
    private func load(_ url: URL, chatID: UUID, approvedLocal: Bool = false) async throws -> LoadOutcome {
        try Task.checkCancellation()
        let saved = (owner: ownerChatID, links: links, linksURL: linksURL, parts: parts, partsURL: partsURL,
                     snapshot: readSnapshotTaken, history: linkHistory, page: ownedPageURL)
        let behind = ownerChatID == chatID ? linkHistory + [(url: linksURL, links: links)] : []
        forgetPage()
        let outcome = await browser().load(url, approvedLocal: approvedLocal)
        try Task.checkCancellation()
        switch outcome {
        case .loaded, .timedOut:
            ownerChatID = chatID
            linkHistory = behind
            ownedPageURL = Self.pageKey(browser().currentURL)
        case .failed, .refused:
            // Restore only if nothing committed: the page showing must still be the page the state describes.
            guard saved.page != nil, saved.page == Self.pageKey(browser().currentURL) else { break }
            ownerChatID = saved.owner
            links = saved.links
            linksURL = saved.linksURL
            parts = saved.parts
            partsURL = saved.partsURL
            readSnapshotTaken = saved.snapshot
            linkHistory = saved.history
            ownedPageURL = saved.page
        }
        return outcome
    }

    /// `url` without its fragment, so a page and its anchors count as one page.
    private static func pageKey(_ url: URL?) -> String? {
        guard let url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.fragment = nil
        return parts.string
    }

    func search(query: String, url: URL, engine: SearchEngine, chatID: UUID) async throws -> ToolOutput {
        let page = browser()
        // The app builds this address, not the model or a page: a results page written as local (the tests') needs no yes.
        switch try await load(url, chatID: chatID, approvedLocal: NetworkTarget.isLocalLiteral(url)) {
        case .refused(let message): return Self.failure(message)
        case .failed(let message):
            return ToolOutput(text: Self.wrapper(url.absoluteString) + "failed: \(message)", url: url.absoluteString, isError: true)
        case .loaded, .timedOut: break
        }
        let finalURL = page.currentURL?.absoluteString ?? url.absoluteString
        if let reason = await PageScripts.blockedReason(on: page) {
            return ToolOutput(text: Self.wrapper(finalURL) + "blocked: \(reason) (\(finalURL))", url: finalURL, blockedReason: reason)
        }
        let results = try await PageScripts.searchResults(on: page, engine: engine)
        try Task.checkCancellation()
        links = results.map { PageLink(number: $0.number, text: $0.title, url: $0.url) }
        linksURL = Self.pageKey(page.currentURL)
        guard !results.isEmpty else {
            return ToolOutput(text: Self.wrapper(finalURL) + "No results for \"\(query)\".", url: finalURL)
        }
        let lines = results.map { result in
            "\(result.number). \(result.title) — \(result.url)" + (result.snippet.isEmpty ? "" : "\n   \(result.snippet)")
        }
        return ToolOutput(text: Self.wrapper(finalURL) + lines.joined(separator: "\n"), url: finalURL)
    }

    func open(_ url: URL, chatID: UUID, approvedLocal: Bool) async throws -> ToolOutput {
        try await report(await load(url, chatID: chatID, approvedLocal: approvedLocal), requested: url)
    }

    /// The address of numbered link `number` from the last search or read, for the permission check.
    func linkURL(_ number: Int) -> URL? {
        links.first { $0.number == number }.flatMap { URL(string: $0.url) }
    }

    func follow(link number: Int, chatID: UUID, approvedLocal: Bool) async throws -> ToolOutput {
        guard ownerChatID == chatID else { return Self.notOwner() }
        guard !links.isEmpty, linksURL == Self.pageKey(surface?.currentURL) else {
            return Self.failure("There are no numbered links yet. Call web_search or web_read first.")
        }
        guard let link = links.first(where: { $0.number == number }), let url = URL(string: link.url) else {
            return Self.failure("There is no link \(number). Valid links are 1 to \(links.count).")
        }
        return try await open(url, chatID: chatID, approvedLocal: approvedLocal)
    }

    func back(chatID: UUID) async throws -> ToolOutput {
        guard ownerChatID == chatID else { return Self.notOwner() }
        try Task.checkCancellation()
        let outcome = await browser().goBack()
        try Task.checkCancellation()
        if case .failed(let message) = outcome, message == HiddenBrowser.noPreviousPage { return Self.failure(message) }
        switch outcome {
        case .loaded, .timedOut:
            let entry = linkHistory.popLast()
            let showing = Self.pageKey(surface?.currentURL)
            // The state is valid only while the page showing is the page it describes; otherwise forget it all.
            if let entry, let url = entry.url, url == showing {
                links = entry.links
                linksURL = url
                ownedPageURL = url
                parts = []
                partsURL = nil
                readSnapshotTaken = false
            } else {
                forgetPage()
            }
        default: break
        }
        return try await report(outcome, requested: surface?.currentURL)
    }

    func read(part: Int?, budgetTokens: Int, chatID: UUID) async throws -> ToolOutput {
        guard ownerChatID == chatID, ownedPageURL == Self.pageKey(surface?.currentURL) else { return Self.notOwner() }
        guard let page = surface, let url = page.currentURL?.absoluteString else {
            return Self.failure("No page is open. Call web_search or web_open first.")
        }
        if parts.isEmpty || partsURL != url {
            let content = try await PageScripts.readPage(on: page)
            try Task.checkCancellation()
            // The wrapper and the continuation line share a part's budget, so the part itself gets a little less.
            let partBudget = max(100, budgetTokens - 60)
            let computed = await Task.detached(priority: .userInitiated) {
                PageText.parts(content, budgetTokens: partBudget)
            }.value
            parts = computed.isEmpty ? ["The page has no readable text."] : computed
            partsURL = url
            links = content.links
            linksURL = Self.pageKey(page.currentURL)
        }
        var snapshot: Data?
        if !readSnapshotTaken {
            readSnapshotTaken = true
            snapshot = await page.snapshot(width: 800)
        }
        let number = part ?? 1
        guard (1...parts.count).contains(number) else {
            return Self.failure("There is no part \(number). This page has \(parts.count) part\(parts.count == 1 ? "" : "s").")
        }
        var text = Self.wrapper(url) + parts[number - 1]
        if number < parts.count {
            text += "\n\nPart \(number) of \(parts.count). Call web_read with part \(number + 1) for more."
        }
        return ToolOutput(text: text, url: url, snapshot: snapshot)
    }

    /// The page as a picture for a model that can see. `store` saves it where the user's snapshots live, so the tool
    /// block shows the same image; without a store the picture is only returned as the snapshot. The ownership rules
    /// are `read`'s.
    func look(chatID: UUID, store: SnapshotStore?) async throws -> ToolOutput {
        guard let page = surface, let url = page.currentURL?.absoluteString else {
            return Self.failure("No page is open. Call web_search or web_open first.")
        }
        guard ownerChatID == chatID, ownedPageURL == Self.pageKey(page.currentURL) else { return Self.notOwner() }
        let title = page.title ?? ""
        guard let jpeg = await page.snapshot(width: 800) else {
            return Self.failure("Couldn't take a picture of the page.")
        }
        try Task.checkCancellation()
        // The page may have moved on while the picture was taken; the picture then does not show `url`.
        guard Self.pageKey(page.currentURL) == ownedPageURL else { return Self.notOwner() }
        let text = Self.wrapper(url) + "Page: \(title)\nURL: \(url)"
        guard let store else { return ToolOutput(text: text, url: url, snapshot: jpeg) }
        let saved = await Task.detached { try? store.save(jpeg, chatID: chatID, blockID: "look-\(UUID().uuidString)") }.value
        try Task.checkCancellation()
        guard let saved else { return ToolOutput(text: text, url: url, snapshot: jpeg) }
        return ToolOutput(text: text, url: url, imageForModel: store.url(chatID: chatID, file: saved))
    }

    /// The result of opening a page: title, final URL and status, with a snapshot.
    private func report(_ outcome: LoadOutcome, requested: URL?) async throws -> ToolOutput {
        let asked = requested?.absoluteString ?? ""
        let status: String
        switch outcome {
        case .refused(let message): return Self.failure(message)
        case .failed(let message):
            return ToolOutput(text: Self.wrapper(asked) + "Status: failed: \(message)", url: asked, isError: true)
        case .loaded: status = "loaded"
        case .timedOut: status = "timed out (read what loaded)"
        }
        guard let page = surface else { return Self.failure("No page is open.") }
        let url = page.currentURL?.absoluteString ?? asked
        let snapshot = await page.snapshot(width: 800)
        let reason = await PageScripts.blockedReason(on: page)
        try Task.checkCancellation()
        if let reason {
            return ToolOutput(text: Self.wrapper(url) + "blocked: \(reason) (\(url))", url: url, snapshot: snapshot, blockedReason: reason)
        }
        let text = Self.wrapper(url) + "Title: \(page.title ?? "")\nURL: \(url)\nStatus: \(status)"
        return ToolOutput(text: text, url: url, snapshot: snapshot)
    }
}

/// The web tools: `web_search`, `web_open`, `web_read`, `web_follow`, `web_back` and `web_look`. All are read-only and
/// never cached.
///
/// Wrapper rule: a result about a page (content, status, `blocked:` line or a failed load, which has a page URL) starts
/// with the web-content wrapper. Argument, URL, link and no-page errors carry no web content and are not wrapped.
public enum BrowseTools {
    /// `engine` is read on each search. `resultsURL` builds the page a search opens; tests point it at a local page.
    public static func all(
        session: BrowseSession,
        engine: @escaping @Sendable () -> SearchEngine,
        resultsURL: @escaping @Sendable (SearchEngine, String) -> URL = { $0.resultsURL(query: $1) },
        snapshots: SnapshotStore? = nil
    ) -> [any BismuthTool] {
        [
            WebTool(
                session: session, name: "web_search",
                description: "Search the web. Returns up to 10 numbered results with title, URL and snippet. Open one with web_follow.",
                properties: ["query": ("string", "What to search for.")], required: ["query"]
            ) { session, call, context in
                guard let query = call.arguments["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !query.isEmpty else { return missing("query") }
                let selected = engine()
                return try await session.search(query: query, url: resultsURL(selected, query), engine: selected, chatID: context.chatID)
            },
            WebTool(
                session: session, name: "web_open",
                description: "Open a web page by URL (http or https). Returns its title, final URL and load status. Call web_read to read it.",
                properties: ["url": ("string", "The page address.")], required: ["url"]
            ) { session, call, context in
                guard let text = call.arguments["url"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !text.isEmpty else { return missing("url") }
                guard let url = URL(string: text), url.scheme != nil else {
                    return ToolOutput(text: "\"\(text)\" is not a valid URL. Give a full http or https address.", isError: true)
                }
                return try await session.open(url, chatID: context.chatID, approvedLocal: context.approvedLocal)
            },
            WebTool(
                session: session, name: "web_read",
                description: "Read the open page as text with its numbered links. Long pages come in parts; pass part to get a later one.",
                properties: ["part": ("integer", "Which part to read, starting at 1.")], required: []
            ) { session, call, context in
                let part = call.arguments["part"].flatMap { $0.intValue ?? $0.stringValue.flatMap(Int.init) }
                return try await session.read(part: part, budgetTokens: context.resultBudgetTokens, chatID: context.chatID)
            },
            WebTool(
                session: session, name: "web_follow",
                description: "Open a numbered link from the last web_search or web_read.",
                properties: ["link": ("integer", "The link number.")], required: ["link"]
            ) { session, call, context in
                guard let number = call.arguments["link"].flatMap({ $0.intValue ?? $0.stringValue.flatMap(Int.init) }) else {
                    return missing("link")
                }
                return try await session.follow(link: number, chatID: context.chatID, approvedLocal: context.approvedLocal)
            },
            WebTool(
                session: session, name: "web_back",
                description: "Go back to the previous page.", properties: [:], required: []
            ) { session, _, context in
                try await session.back(chatID: context.chatID)
            },
            WebTool(
                session: session, name: "web_look",
                description: "Look at the open page as a picture. Only for models that can see.",
                properties: [:], required: []
            ) { session, _, context in
                try await session.look(chatID: context.chatID, store: snapshots)
            },
        ]
    }

    private static func missing(_ name: String) -> ToolOutput {
        ToolOutput(text: "The argument \"\(name)\" is missing or has the wrong type.", isError: true)
    }
}

private struct WebTool: BismuthTool {
    typealias Body = @MainActor @Sendable (BrowseSession, ToolCall, ToolContext) async throws -> ToolOutput

    let session: BrowseSession
    let spec: ToolSpec
    let body: Body

    init(session: BrowseSession, name: String, description: String,
         properties: [String: (type: String, description: String)], required: [String], body: @escaping Body) {
        self.session = session
        self.body = body
        spec = ToolSpec(
            name: name, description: description,
            parameters: .object([
                "type": .string("object"),
                "properties": .object(properties.mapValues {
                    .object(["type": .string($0.type), "description": .string($0.description)])
                }),
                "required": .array(required.map(JSONValue.string)),
            ]),
            isReadOnly: true, group: .web,
            choosesTarget: name == "web_search" || name == "web_open", needsVision: name == "web_look"
        )
    }

    func targetURL(for call: ToolCall) async -> URL? {
        switch call.name {
        case "web_open":
            guard let text = call.arguments["url"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
            return URL(string: text)
        case "web_follow":
            guard let number = call.arguments["link"].flatMap({ $0.intValue ?? $0.stringValue.flatMap(Int.init) }) else { return nil }
            return await session.linkURL(number)
        default: return nil
        }
    }

    func run(_ call: ToolCall, context: ToolContext) async throws -> ToolOutput {
        let session = session
        let body = body
        return try await session.exclusive(chatID: context.chatID) { try await body(session, call, context) }
    }
}
