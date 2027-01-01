import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

/// One reply is one bubble: its parts stay rows of the lazy stack, and each draws its own stretch of the fill.
@MainActor
@Suite struct OneBubbleTests {
    private func reply(_ text: String, id: String = "a") -> ChatBlock { .assistantText(id: id, text: text, modelName: "m") }

    private func places(_ blocks: [ChatBlock]) -> [RowPlace] {
        TranscriptRow.places(TranscriptRow.rows(blocks, cache: MarkdownCache()))
    }

    private static let mixed = "one\n\n```\nlet a = 1\n```\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\nfour"

    private func window(_ host: StubHost, scale: Float = 1) throws -> TestWindow {
        let window = try TestWindow(size: Size(width: Pixels(770), height: Pixels(690)), scaleFactor: scale) {
            VStack(spacing: 0) { ChatColumn(host: host).equatable() }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        for _ in 0..<4 { window.tick() }
        return window
    }

    private func frame(_ window: TestWindow, _ id: String) throws -> Bounds<Pixels> { try window.element(identifier: id).frame }

    /// The fills of a column's bubble parts, top first.
    private func fills(_ window: TestWindow, width: Float, scale: Float) -> [(top: Float, bottom: Float, radii: [Float])] {
        window.allRects.filter { abs($0.bounds.size.width - width * scale) < 1 && $0.bounds.size.height > 0 }
            .map { ($0.bounds.origin.y, $0.bounds.origin.y + $0.bounds.size.height,
                    [$0.cornerRadii.topLeft, $0.cornerRadii.topRight, $0.cornerRadii.bottomRight, $0.cornerRadii.bottomLeft]) }
            .sorted { $0.0 < $1.0 }
    }

    @Test func aSingleParagraphIsABubbleAsBefore() {
        let place = places([reply("hi")])[0]
        #expect(place == RowPlace(top: 0, lastOfRun: true))
        #expect(BubbleShape.radii(.reply, lastOfRun: true, joinedAbove: false, joinedBelow: false)
            == BubbleShape.radii(.reply, lastOfRun: true))
    }

    @Test func theFirstAMiddleAndTheLastPartMakeOneShape() {
        let places = places([.user(id: "u", text: "q"), reply(Self.mixed)])
        #expect(places.map(\.top) == [0, 12, 0, 0, 0])
        #expect(places.map(\.joinedAbove) == [false, false, true, true, true])
        #expect(places.map(\.joinedBelow) == [false, true, true, true, false])
        #expect(places.map(\.lastOfRun) == [true, false, false, false, true])
        func radii(_ p: RowPlace) -> RectangleCornerRadii {
            BubbleShape.radii(.reply, lastOfRun: p.lastOfRun, joinedAbove: p.joinedAbove, joinedBelow: p.joinedBelow)
        }
        func corners(_ tl: Float, _ bl: Float, _ br: Float, _ tr: Float) -> RectangleCornerRadii {
            RectangleCornerRadii(topLeading: Pixels(tl), bottomLeading: Pixels(bl), bottomTrailing: Pixels(br), topTrailing: Pixels(tr))
        }
        #expect(radii(places[1]) == corners(18, 0, 0, 18))
        #expect(radii(places[2]) == corners(0, 0, 0, 0))
        #expect(radii(places[4]) == corners(0, 5, 18, 0))
    }

    @Test func aStepBetweenTwoTextsMakesTwoBubbles() {
        let call = ToolCall(id: "c", name: "read_file", arguments: [:])
        let step = ChatBlock.tool(id: "t", record: ToolBlockRecord(call: call, status: .done, result: ""))
        let places = places([reply("one\n\ntwo"), step, reply("three", id: "b")])
        #expect(places.map(\.joinedAbove) == [false, true, false, false])
        #expect(places.map(\.joinedBelow) == [true, false, false, false])
        #expect(places.map(\.top) == [0, 0, 3, 3])
    }

    @Test func textsWithNothingBetweenAreOneBubble() {
        #expect(places([reply("one"), reply("two", id: "b")]).map(\.joinedBelow) == [true, false])
        // An empty reply's row draws nothing, so the bubble goes on past it.
        let past = places([reply("one"), reply("", id: "e"), reply("two", id: "b")])
        #expect(past.map(\.joinedAbove) == [false, false, true])
        #expect(past.map(\.joinedBelow) == [true, false, false])
    }

    @Test func aDrawnRowBetweenTwoTextsEndsTheBubble() {
        let blocks = [reply("one"), .notice(id: "n", kind: .error, text: "Stopped"), reply("two", id: "b")]
        #expect(places(blocks).map(\.joinedBelow) == [false, false, false])
        // A time never stands inside a reply, so a long wait between two texts does not split the bubble.
        let later = TranscriptRow.rows([reply("one"), reply("two", id: "b")], cache: MarkdownCache(),
                                       times: ["a": Date(timeIntervalSince1970: 0), "b": Date(timeIntervalSince1970: 3600)])
        #expect(later.map(\.id) == ["time-a", "a", "b"])
        #expect(TranscriptRow.places(later).map(\.joinedBelow) == [false, true, false])
    }

    /// The rows of a bubble reach into each other, which would show as a line with a see-through fill.
    @Test(arguments: [false, true])
    func theBubbleFillIsOpaque(dark: Bool) {
        var environment = EnvironmentValues()
        environment.colorScheme = dark ? .dark : .light
        #expect(Color.bubbleFill.resolve(in: environment).opacity == 1)
    }

    @Test(arguments: [Float(1), 1.25, 1.5, 2])
    func thePartsTouchHaveOneWidthAndLeaveNoSeam(scale: Float) async throws {
        let host = StubHost()
        host.log = ChatLog(blocks: [reply(Self.mixed)])
        let window = try window(host, scale: scale)
        try await window.runUntilIdle()
        let frames = try ["block-a", "block-a-md1", "block-a-md2", "block-a-md3"].map { try frame(window, $0) }
        for (above, below) in zip(frames, frames.dropFirst()) {
            #expect(abs(above.maxY.value - below.minY.value - BubbleMetrics.joinOverlap) < 0.01)
            #expect(above.origin.x == below.origin.x && above.size.width == below.size.width)
        }
        let fills = fills(window, width: frames[0].size.width.value, scale: scale)
        #expect(fills.count == 4, "\(fills) of \(window.allRects.map(\.bounds))")
        for (above, below) in zip(fills, fills.dropFirst()) { #expect(above.bottom - below.top >= 0.9 * scale) }
    }

    @Test func paragraphsStandAParagraphApart() async throws {
        let host = StubHost()
        host.log = ChatLog(blocks: [reply("one\n\ntwo")])
        let window = try window(host)
        try await window.runUntilIdle()
        let one = try window.element(label: "one").frame, two = try window.element(label: "two").frame
        #expect(abs(two.minY.value - one.maxY.value - Float(bismuthMarkdownTheme.blockSpacing.value)) < 0.5)
    }

    @Test func aSecondParagraphJoinsWhileItStreamsAndWordsRebuildOnePart() async throws {
        let host = StubHost()
        host.log.beginReply(modelName: "m")
        host.isGenerating = true
        host.log.applyPiece("first")
        let window = try window(host)
        let id = host.log.blocks[0].id
        let alone = try frame(window, "block-\(id)")
        var built = ReplyPiece.buildCount
        host.log.applyPiece("\n\nsecond")
        window.tick()
        #expect(ReplyPiece.buildCount - built == 2)
        let first = try frame(window, "block-\(id)"), second = try frame(window, "block-\(id)-md1")
        #expect(first.size.width == alone.size.width && second.size.width == alone.size.width)
        #expect(abs(first.maxY.value - second.minY.value - BubbleMetrics.joinOverlap) < 0.01)
        built = ReplyPiece.buildCount
        for i in 0..<5 {
            host.log.applyPiece(" w\(i)")
            window.tick()
        }
        #expect(ReplyPiece.buildCount - built == 5, "the finished part is not built again")
    }

    @Test func aPartIsBuiltAgainOnlyWhenItsPlaceChanges() {
        let piece = ReplyPiece(blockID: "a", block: nil)
        var above = piece, below = piece
        above.joinedAbove = true
        below.joinedBelow = true
        #expect(piece != above && piece != below && piece == ReplyPiece(blockID: "a", block: nil))
    }
}
