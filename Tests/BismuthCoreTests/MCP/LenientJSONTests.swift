@testable import BismuthCore
import Foundation
import Testing

@Suite struct LenientJSONTests {
    @Test func commentsAndTrailingCommas() throws {
        let text = "{\"a\": 1, // x\n /* y */ \"b\": [1,2,],}"
        let obj = try LenientJSON.object(Data(text.utf8))
        #expect(obj["a"] as? Int == 1)
        #expect(obj["b"] as? [Int] == [1, 2])
    }

    @Test func slashesInsideStringsKept() throws {
        let obj = try LenientJSON.object(Data(#"{"u":"http://x//y","c":"/* no */"}"#.utf8))
        #expect(obj["u"] as? String == "http://x//y")
        #expect(obj["c"] as? String == "/* no */")
    }

    @Test func escapedQuoteDoesNotEndString() throws {
        let obj = try LenientJSON.object(Data(#"{"u":"a\"//b",}"#.utf8))
        #expect(obj["u"] as? String == "a\"//b")
    }

    @Test func nonObjectRootThrows() {
        #expect(throws: (any Error).self) { try LenientJSON.object(Data("[1,2]".utf8)) }
        #expect(throws: (any Error).self) { try LenientJSON.object(Data("not json".utf8)) }
        #expect(throws: (any Error).self) { try LenientJSON.object(Data("{\"a\": /* open".utf8)) }
    }
}
