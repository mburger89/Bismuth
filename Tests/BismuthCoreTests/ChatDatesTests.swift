import BismuthWire
import Foundation
import Testing

@Suite struct ChatDatesTests {
    private struct Saved: Codable { var date: Date }

    private func read(_ text: String) -> Date? {
        (try? ChatDates.decoder().decode(Saved.self, from: Data(#"{"date":"\#(text)"}"#.utf8)))?.date
    }

    /// The fast reading of a written date gives the formatter's value to the last bit, so nothing drifts when a chat is saved again.
    @Test func aWrittenDateReadsAsTheFormatterReadsIt() throws {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for i in 0..<2000 {
            let text = formatter.string(from: Date(timeIntervalSince1970: -5e8 + Double(i) * 2_345_678.917))
            #expect(read(text) == formatter.date(from: text), "\(text)")
        }
    }

    @Test func otherFormsStillRead() {
        let tenOClock = Date(timeIntervalSince1970: 1_767_261_600)
        #expect(read("2026-01-01T10:00:00Z") == tenOClock)
        #expect(read("2026-01-01T12:00:00.000+02:00") == tenOClock)
        #expect(read("2026-01-01 10:00:00.000Z") == nil)
        #expect(read("yesterday") == nil)
    }
}
