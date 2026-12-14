import Foundation
import Testing
@testable import BismuthCore

@Suite("HTTPRequestParser")
struct HTTPRequestParserTests {
    private static let request = "POST /v1/chat/completions?x=1 HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 5\r\nX-A: b\r\n\r\nhello"

    private func parse(_ pieces: [Data]) throws -> [HTTPRequest] {
        var parser = HTTPRequestParser(limits: .standard)
        var out: [HTTPRequest] = []
        for piece in pieces {
            parser.append(piece)
            while let r = try parser.next() { out.append(r) }
        }
        return out
    }

    private func check(_ r: HTTPRequest) {
        #expect(r.method == "POST" && r.path == "/v1/chat/completions" && r.query == "x=1")
        #expect(r.header("x-a") == "b" && r.header("host") == "127.0.0.1")
        #expect(String(decoding: r.body, as: UTF8.self) == "hello")
    }

    @Test func oneByteAtATimeParsesLikeWhole() throws {
        let bytes = Array(Self.request.utf8)
        let slow = try parse(bytes.map { Data([$0]) })
        let whole = try parse([Data(bytes)])
        #expect(slow.count == 1 && whole.count == 1)
        check(slow[0])
        #expect(slow[0].headers == whole[0].headers && slow[0].body == whole[0].body)
    }

    @Test func headEndSplitAtEveryBoundaryIsFound() throws {
        let bytes = Array(Self.request.utf8)
        for cut in 1..<bytes.count {
            let r = try parse([Data(bytes[..<cut]), Data(bytes[cut...])])
            #expect(r.count == 1, "cut at \(cut)")
            if let first = r.first { check(first) }
        }
    }

    @Test func pipelinedRequestsStillParse() throws {
        let two = Self.request + Self.request
        let whole = try parse([Data(two.utf8)])
        #expect(whole.count == 2)
        whole.forEach(check)
        let slow = try parse(two.utf8.map { Data([$0]) })
        #expect(slow.count == 2)
        slow.forEach(check)
        // The second head arrives in two reads after the first request was consumed (the scan offset was reset).
        let bytes = Array(two.utf8), cut = Self.request.utf8.count + 20
        let split = try parse([Data(bytes[..<cut]), Data(bytes[cut...])])
        #expect(split.count == 2)
    }

    @Test func oversizedHeadStillRejectedWhenSlow() throws {
        var parser = HTTPRequestParser(limits: HTTPLimits(maxHeaderBytes: 100))
        parser.append(Data("GET / HTTP/1.1\r\nX: ".utf8))
        #expect(try parser.next() == nil)
        #expect(throws: ServeError.self) {
            for _ in 0..<200 { parser.append(Data("a".utf8)); _ = try parser.next() }
        }
    }

    /// `BISMUTH_PERF=1 swift test -c release --filter slowHeadTiming`: a ~60 KB head in 1-byte appends.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BISMUTH_PERF"] == "1"))
    func slowHeadTiming() throws {
        let head = "GET / HTTP/1.1\r\nX-Pad: " + String(repeating: "a", count: 60_000) + "\r\n\r\n"
        let bytes = Array(head.utf8).map { Data([$0]) }
        var samples: [Double] = []
        for _ in 0..<7 {
            var parser = HTTPRequestParser(limits: .standard)
            let start = ContinuousClock.now
            var got = 0
            for b in bytes { parser.append(b); while try parser.next() != nil { got += 1 } }
            let d = ContinuousClock.now - start
            #expect(got == 1)
            samples.append(Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
        }
        samples.sort()
        print("PARSER-TIMING median_ms=\(samples[3]) all=\(samples)")
    }
}
