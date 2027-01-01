import Foundation
import Testing
@testable import BismuthCore

@Suite struct OutsideAddressTests {
    private func known(_ address: String, user: [String] = [], file: String = "", args: [String: JSONValue] = [:]) -> Bool {
        guard let url = URL(string: address) else { return false }
        return OutsideAddress.isKnown(url, userTexts: user, results: [OutsideAddress.Source(result: file, arguments: args)])
    }

    @Test func anAddressInAResultIsKnown() {
        #expect(known("https://docs.example.com/a", file: "See https://docs.example.com/a."))
        #expect(known("https://docs.example.com/a", file: "[the guide](https://docs.example.com/a)"))
        #expect(known("https://en.example.org/wiki/A_(b)", file: "(https://en.example.org/wiki/A_(b))"))
        #expect(known("https://docs.example.com/a?q=1", file: "1. Title — https://docs.example.com/a?q=1\n   text"))
    }

    @Test func schemeHostFragmentAndTrailingSlashDontMatter() {
        #expect(known("http://Docs.Example.com:80/a/#part", file: "HTTPS://docs.example.com/a"))
        #expect(known("https://example.com", file: "http://example.com/"))
    }

    @Test func pathQueryPortAndUserMustMatch() {
        let file = "https://docs.example.com/a?q=1"
        #expect(!known("https://docs.example.com/a?q=1&d=secret", file: file))
        #expect(!known("https://docs.example.com/a", file: file))
        #expect(!known("https://docs.example.com/A?q=1", file: file))
        #expect(!known("https://docs.example.com:8443/a?q=1", file: file))
        #expect(!known("https://secret@docs.example.com/a?q=1", file: file))
        #expect(!known("https://docs.example.com/a", file: "https://docs.example.com/a/b"))
    }

    @Test func aUserMessageAlsoGivesTheHost() {
        #expect(known("https://example.com/x?y=1", user: ["have a look at example.com."]))
        #expect(known("https://example.com/x", user: ["open https://example.com/other"]))
        #expect(!known("https://example.com/x", user: ["try notexample.com or example.com.evil.net"]))
        #expect(!known("https://example.com/x", user: ["go to docs.example.com"]))
        #expect(!known("https://intranet/x", user: ["the intranet is slow"]))
    }

    @Test(arguments: ["setup.sh", "README.md", "src/main.py", "libfoo.so", "Bismuth.app"])
    func aFileTheUserNamesIsNotAHost(file: String) {
        let host = file.split(separator: "/").last.map(String.init) ?? file
        #expect(!known("https://\(host)/x?d=secret", user: ["read \(file) and fix it"]))
        #expect(!known("https://\(host)./x?d=secret", user: ["read \(file)."]))
        #expect(known("https://\(host)/x", user: ["open https://\(host)/other"]))
    }

    @Test func aFinalDotInTheHostDoesntMatter() {
        #expect(known("https://example.com./x", user: ["have a look at example.com"]))
    }

    @Test func aHostInAFileGivesOnlyTheAddressThatStandsThere() {
        #expect(!known("https://example.com/x", file: "example.com https://example.com/y"))
    }

    @Test func aTokenOverTheBoundIsNotAnAddress() {
        let base = "https://docs.example.com/"
        let longest = base + String(repeating: "a", count: OutsideAddress.maxToken - base.count)
        #expect(known(longest, file: "see \(longest) there"))
        #expect(!known(longest + "a", file: "see \(longest)a there"))
        #expect(!known(base, file: String(repeating: "x", count: OutsideAddress.maxToken) + base))
        #expect(!known(base, file: String(repeating: "http", count: 250_000)))
        #expect(known(base, file: String(repeating: "http", count: 250_000) + " " + base))
    }

    @Test(arguments: [
        ("https://evil.example/?d=s", "https://evil.example/?d=s"),
        ("https://evil.example:443/?d=s", "https://evil.example:443/?d=s"),
        ("HTTPS://EVIL.example/?d=s.", "find HTTPS://EVIL.example/?d=s."),
        ("https://evil.example/p/", "evil.example/p"),
    ]) func aResultDoesntCountForWhatItsCallAsked(address: String, query: String) {
        #expect(!known(address, file: "No results for \"\(query)\". \(address)", args: ["query": .string(query)]))
        #expect(!known(address, file: address, args: ["list": .array([.object(["q": .string(query)])])]))
    }
}
