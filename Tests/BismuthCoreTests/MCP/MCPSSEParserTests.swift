@testable import BismuthCore
import Foundation
import Testing

@Suite struct MCPSSEParserTests {
    private func parse(_ text: String, chunk: Int = .max) -> [MCPSSEEvent] {
        var parser = MCPSSEParser()
        var events: [MCPSSEEvent] = []
        let bytes = Array(text.utf8)
        var i = 0
        while i < bytes.count {
            events += parser.feed(bytes[i ..< min(i + chunk, bytes.count)])
            i += chunk
        }
        return events
    }

    @Test func singleEvent() {
        #expect(parse("data: hello\n\n") == [MCPSSEEvent(data: "hello")])
    }

    @Test func multiLineData() {
        #expect(parse("data: a\ndata: b\ndata:c\n\n") == [MCPSSEEvent(data: "a\nb\nc")])
    }

    @Test func crlfAndLoneCR() {
        #expect(parse("data: a\r\n\r\ndata: b\r\r") == [MCPSSEEvent(data: "a"), MCPSSEEvent(data: "b")])
    }

    @Test func commentsAndUnknownFieldsIgnored() {
        #expect(parse(": ping\nretry: 100\nfoo: bar\ndata: x\n\n") == [MCPSSEEvent(data: "x")])
    }

    @Test func eventNameAndIdPersist() {
        let events = parse("id: 7\nevent: message\ndata: a\n\ndata: b\n\n")
        #expect(events == [MCPSSEEvent(event: "message", data: "a", id: "7"), MCPSSEEvent(data: "b", id: "7")])
    }

    @Test func eventWithoutDataIsNotDispatched() {
        #expect(parse("event: x\n\nid: 1\n\n").isEmpty)
    }

    @Test func incompleteEventWaits() {
        var parser = MCPSSEParser()
        #expect(parser.feed(Array("data: par".utf8)).isEmpty)
        #expect(parser.feed(Array("tial\n".utf8)).isEmpty)
        #expect(parser.feed(Array("\n".utf8)) == [MCPSSEEvent(data: "partial")])
    }

    @Test func anyChunkingGivesTheSameEvents() {
        let text = "\u{FEFF}: c\r\nid: 1\r\ndata: {\"a\":1}\r\ndata: 2\r\n\r\ndata: z\n\n"
        let whole = parse(text)
        #expect(whole == [MCPSSEEvent(data: "{\"a\":1}\n2", id: "1"), MCPSSEEvent(data: "z", id: "1")])
        for size in 1 ... 5 { #expect(parse(text, chunk: size) == whole) }
    }
}
