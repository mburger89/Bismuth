import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Observation
import Testing

@MainActor @Observable
private final class Words {
    var doing = "one"
}

/// The sleeping robot of an idle chat's row.
@MainActor
@Suite struct RobotIconTests {
    /// Rows in a list, the first one selected.
    private func shown(_ chats: [ChatSummary], scheme: ColorScheme = .dark,
                       row: @escaping @MainActor (ChatSummary) -> ChatRow) throws -> TestWindow {
        var picked: UUID? = chats[0].id
        let selection = Binding<UUID?>(get: { picked }, set: { picked = $0 })
        let window = try TestWindow(size: Size(width: Pixels(300), height: Pixels(400)), colorScheme: scheme) {
            ScrollView {
                List(selection: selection) {
                    ForEach(chats) { chat in Column { row(chat).equatable() }.tag(chat.id) }
                }
            }
        }
        window.tick()
        window.tick()
        return window
    }

    private func chats(_ titles: [String]) -> [ChatSummary] {
        titles.map { ChatSummary(id: UUID(), title: $0, updatedAt: Date()) }
    }

    private func mark(_ window: TestWindow, _ chat: ChatSummary) throws -> TestElement {
        try window.element(identifier: "chat-state-\(chat.id.uuidString)")
    }

    private func row(_ window: TestWindow, _ chat: ChatSummary) throws -> TestElement {
        try window.element(identifier: "chat-row-\(chat.id.uuidString)")
    }

    // MARK: - The drawing

    @Test func theOutlineHasTheDrawingsBounds() {
        let box = RobotIcon.art.boundingRect
        #expect(abs(box.minX.value) < 0.02 && abs(box.minY.value) < 0.02)
        #expect(abs(box.size.width.value - 153.26) < 0.02)
        #expect(abs(box.size.height.value - 131.75) < 0.02)
    }

    @Test func theIconIsOneEvenOddLayerWithTheOutlineInTheMiddle() throws {
        let icon = RobotIcon.sleeping
        #expect(icon.layers.count == 1)
        let layer = try #require(icon.layers.first)
        #expect(layer.paint == .fill(FillStyle(eoFill: true)))
        let side = icon.viewBox.width.value
        #expect(icon.viewBox.height.value == side)
        let box = layer.path.boundingRect
        #expect(abs(box.size.width.value - 153.26) < 0.02 && abs(box.size.height.value - 131.75) < 0.02)
        #expect(abs(box.minX.value - (side - box.maxX.value)) < 0.02)
        #expect(abs(box.minY.value - (side - box.maxY.value)) < 0.02)
        // 14.5 high and 16.9 wide in the square it is laid out in.
        let scale = RobotIcon.side / side
        #expect(abs(box.size.height.value * scale - 14.5) < 0.01)
        #expect(abs(box.size.width.value * scale - 16.87) < 0.01)
    }

    @Test func theEyesAreHoles() {
        func filled(_ x: Float, _ y: Float) -> Bool {
            RobotIcon.art.contains(Point(x: Pixels(x), y: Pixels(y)), eoFill: true)
        }
        #expect(filled(50, 70), "the head")
        #expect(!filled(72, 95), "an eye")
        #expect(!filled(28.5, 95), "the other eye")
    }

    // MARK: - In the row

    @Test func theTitleStartsAtTheSameXInEveryState() throws {
        let chats = chats(["t idle", "t waiting", "t running", "t asking"])
        let states: [ChatRowState] = [.idle, .waiting(for: nil), .running, .awaitingApproval]
        let window = try shown(chats) { chat in
            ChatRow(chat: chat, state: states[chats.firstIndex { $0.id == chat.id } ?? 0], time: "10:46")
        }
        let starts = try chats.map { chat in
            try window.element(label: chat.title).frame.minX.value - row(window, chat).frame.minX.value
        }
        // One point left of the row's edge, the 14 point box, then 7.
        #expect(starts == [20, 20, 20, 20])
    }

    @Test func theRobotIsCentredWhereTheRingIs() throws {
        let chats = chats(["idle", "running"])
        let window = try shown(chats) { chat in
            ChatRow(chat: chat, state: chat.title == "idle" ? .idle : .running, time: "10:46")
        }
        func centre(_ chat: ChatSummary) throws -> (x: Float, y: Float) {
            let mark = try mark(window, chat).frame, row = try row(window, chat).frame
            return ((mark.minX.value + mark.maxX.value) / 2 - row.minX.value,
                    (mark.minY.value + mark.maxY.value) / 2 - row.minY.value)
        }
        let idle = try mark(window, chats[0]).frame
        #expect(idle.size.width.value == 18 && idle.size.height.value == 18)
        #expect(try mark(window, chats[1]).frame.size.width.value == 14)
        let robot = try centre(chats[0]), ring = try centre(chats[1])
        #expect(robot.x == ring.x && robot.y == ring.y)

        // The picture itself: the whole device pixels that 16.87 by 14.5 points about that centre touch.
        let images = try window.images(in: mark(window, chats[0]))
        #expect(images.count == 1)
        let image = try #require(images.first)
        let scale = window.platformWindow.scaleFactor
        #expect(scale == 1)
        let x = (idle.minX.value + idle.maxX.value) / 2, y = (idle.minY.value + idle.maxY.value) / 2
        #expect(image.bounds.origin.x == (x - 16.867 / 2).rounded(.down))
        #expect(image.bounds.origin.y == (y - 14.5 / 2).rounded(.down))
        #expect(image.bounds.origin.x + image.bounds.size.width == (x + 16.867 / 2).rounded(.up))
        #expect(image.bounds.origin.y + image.bounds.size.height == (y + 14.5 / 2).rounded(.up))
    }

    @Test func anIdleMarkSaysIdleOnce() throws {
        let chats = chats(["a", "b"])
        let window = try shown(chats) { ChatRow(chat: $0, time: "10:46") }
        for chat in chats {
            let mark = try mark(window, chat)
            #expect(mark.label == "Idle")
            #expect(mark.children.isEmpty)
        }
        #expect(try window.elements { $0.label == "Idle" || $0.value == "Idle" }.count == 2)
    }

    @Test(arguments: [ColorScheme.light, .dark])
    func theRobotTakesTheTimesInk(scheme: ColorScheme) throws {
        let chats = chats(["selected", "plain"])
        let window = try shown(chats, scheme: scheme) { ChatRow(chat: $0, time: "10:46") }
        var inks: [Rgba] = []
        for chat in chats {
            let image = try #require(try window.images(in: mark(window, chat)).first)
            let pixels = window.scene.textures[Int(image.texture)].pixels
            let at = try #require(stride(from: 0, to: pixels.count, by: 4).max { pixels[$0 + 3] < pixels[$1 + 3] })
            let alpha = Float(pixels[at + 3])
            #expect(alpha > 0)
            let ink = Rgba(r: Float(pixels[at]) / alpha, g: Float(pixels[at + 1]) / alpha, b: Float(pixels[at + 2]) / alpha, a: 1)
            let time = try window.element(identifier: "chat-time-\(chat.id.uuidString)")
            let text = try #require(window.drawnTextColors(in: time).first).toRgba()
            #expect(abs(ink.r - text.r) < 0.04 && abs(ink.g - text.g) < 0.04 && abs(ink.b - text.b) < 0.04, "\(chat.title)")
            inks.append(ink)
        }
        let onAccent = Rgba(hex: scheme == .dark ? 0x21222C : 0xFFFFFF)
        #expect(abs(inks[0].r - onAccent.r) < 0.04 && abs(inks[0].g - onAccent.g) < 0.04 && abs(inks[0].b - onAccent.b) < 0.04)
        #expect(inks[0] != inks[1])
    }

    @Test func anIdleChatThatFailedToSaveOrReachedALimitKeepsTheRobot() throws {
        let chats = chats(["not saved", "limit"])
        let window = try shown(chats) { chat in
            chat.title == "limit" ? ChatRow(chat: chat, limitReached: "Claude limit reached") : ChatRow(chat: chat, saveFailed: true)
        }
        for chat in chats {
            #expect(try window.images(in: mark(window, chat)).count == 1, "\(chat.title)")
            #expect(try mark(window, chat).label == "Idle")
        }
    }

    @Test func aSearchResultHasNoRobot() throws {
        #expect(ChatRow.showsRobot(.idle, searched: false))
        #expect(!ChatRow.showsRobot(.idle, searched: true))
        #expect(!ChatRow.showsRobot(.running, searched: false))
        #expect(!ChatRow.showsRobot(.waiting(for: nil), searched: false))
        #expect(!ChatRow.showsRobot(.awaitingApproval, searched: false))
        let chats = chats(["found"])
        let window = try shown(chats) { ChatRow(chat: $0, time: "10:46", searched: true) }
        #expect(try window.images(in: row(window, chats[0])).isEmpty)
        #expect(try mark(window, chats[0]).label == "Idle")
    }

    // MARK: - The clock of a chat that waits for its turn

    @Test func aWaitingChatShowsAClockWhereTheRingIs() throws {
        let chats = chats(["waiting", "running"])
        let window = try shown(chats) { chat in
            ChatRow(chat: chat, state: chat.title == "waiting" ? .waiting(for: "Receipts") : .running, time: "10:46")
        }
        #expect(try window.images(in: mark(window, chats[0])).count == 1)
        #expect(try mark(window, chats[0]).label == "Waiting")
        let clock = try mark(window, chats[0]).frame, row = try row(window, chats[0]).frame
        let ring = try mark(window, chats[1]).frame, ringRow = try self.row(window, chats[1]).frame
        #expect(clock.size.width.value > 0)
        let x = (clock.minX.value + clock.maxX.value) / 2 - row.minX.value
        let ringX = (ring.minX.value + ring.maxX.value) / 2 - ringRow.minX.value
        #expect(abs(x - ringX) <= 1)
    }

    @Test func onlyAWaitingChatShowsTheClockAndNeverInASearch() throws {
        #expect(ChatRow.showsClock(.waiting(for: nil), searched: false))
        #expect(!ChatRow.showsClock(.waiting(for: nil), searched: true))
        #expect(!ChatRow.showsClock(.idle, searched: false))
        #expect(!ChatRow.showsClock(.running, searched: false))
        let chats = chats(["found"])
        let window = try shown(chats) { ChatRow(chat: $0, state: .waiting(for: nil), time: "10:46", searched: true) }
        #expect(try window.images(in: row(window, chats[0])).isEmpty)
        #expect(try mark(window, chats[0]).label == "Waiting")
    }

    /// Idle rows cost nothing while another row's words change.
    @Test func aRunningChatsChangeDrawsNoRobotAgain() throws {
        final class Count { var reads = 0 }
        let words = Words(), count = Count()
        let chats = chats(["running", "idle a", "idle b"])
        let window = try shown(chats) { chat in
            guard chat.title == "running" else { return ChatRow(chat: chat) }
            return ChatRow(chat: chat, state: .running, live: { count.reads += 1; return ChatActivity(doing: words.doing) })
        }
        let reads = count.reads
        window.resetFrameWork()
        words.doing = "two"
        window.tick()
        window.tick()
        #expect(count.reads > reads)
        #expect(!window.frameWork.isEmpty)
        #expect(window.frameWork.allSatisfy { $0.rasterizedPixels == 0 })
    }
}
