import Foundation
import Testing
@testable import BismuthCore

@Suite struct ServeActivityTests {
    private func entry(_ n: Int, tokensIn: Int? = 10, tokensOut: Int? = 5) -> ServeActivityEntry {
        ServeActivityEntry(date: Date(timeIntervalSince1970: Double(n)), client: "Codex", model: "m\(n)",
                           promptTokens: tokensIn, outputTokens: tokensOut, durationMs: n, outcome: .done,
                           loadSeconds: nil, rereadTokens: nil, skipped: [])
    }

    @Test func keepsNewestFiftyNewestFirst() {
        var activity = ServeActivity()
        for n in 1...60 { activity.record(entry(n)) }
        #expect(activity.entries.count == 50)
        #expect(activity.entries.first?.model == "m60")
        #expect(activity.entries.last?.model == "m11")
    }

    @Test func totalsCountEveryRequestEvenPastTheCap() {
        var activity = ServeActivity()
        for n in 1...60 { activity.record(entry(n)) }
        activity.record(entry(61, tokensIn: nil, tokensOut: nil))
        #expect(activity.requests == 61)
        #expect(activity.tokensIn == 600)
        #expect(activity.tokensOut == 300)
    }

    @Test func clientNames() {
        func name(_ ua: String?, _ origin: String? = nil) -> String { ServeClientName.from(userAgent: ua, originator: origin) }
        #expect(name("codex_cli_rs/0.5.1 (Mac OS)") == "Codex")
        #expect(name("Mozilla", "Codex_Desktop") == "Codex")
        #expect(name("opencode/1.2.3") == "OpenCode")
        #expect(name("Goose/1.0") == "Goose")
        #expect(name("curl/8.4.0") == "curl")
        #expect(name("python-requests") == "python-requests")
        #expect(name(nil) == "An app")
        #expect(name("") == "An app")
        #expect(name("   ") == "An app")
    }
}

@Suite struct ServeClientNameSafetyTests {
    @Test func aClientsOwnNameIsSpelledAndCut() {
        #expect(ServeClientName.from(userAgent: "ev\u{202E}il/1.0", originator: nil) == "ev\\u{202E}il")
        #expect(ServeClientName.from(userAgent: String(repeating: "x", count: 4_000), originator: nil).count == 40)
    }
}
