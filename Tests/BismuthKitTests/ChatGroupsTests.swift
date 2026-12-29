import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

@MainActor
@Suite struct ChatGroupsTests {
    private func chat(_ title: String, _ seconds: TimeInterval) -> ChatSummary {
        ChatSummary(id: UUID(), title: title, updatedAt: Date(timeIntervalSince1970: seconds))
    }

    @Test func workingAndNeedsYouGoByWhenTheReplyStartedAndIdleStaysAsGiven() {
        let (a, b, c, d) = (chat("a", 9), chat("b", 8), chat("c", 2), chat("d", 1))
        let groups = ChatGroups.groups([a, b, c, d], states: [a.id: .running, b.id: .running],
                                       started: [a.id: Date(timeIntervalSince1970: 3), b.id: Date(timeIntervalSince1970: 4)])
        #expect(groups.map { $0.chats.map(\.title) } == [["b", "a"], ["c", "d"]])
    }

    @Test func groupsComeInOrderNewestFirst() {
        let (a, b, c, d, e) = (chat("a", 1), chat("b", 2), chat("c", 3), chat("d", 4), chat("e", 5))
        let groups = ChatGroups.groups([e, d, c, b, a], states: [a.id: .awaitingApproval, b.id: .running,
                                                                 c.id: .waiting(for: "b"), e.id: .awaitingApproval])
        #expect(groups.map(\.kind) == [.needsYou, .working, .idle])
        #expect(groups.map { $0.chats.map(\.title) } == [["e", "a"], ["c", "b"], ["d"]], "a waiting chat is working")
        #expect(groups.map(\.kind.title) == ["Needs you", "Working", "Idle"])
    }

    @Test func emptyGroupsAreLeftOut() {
        let a = chat("a", 1)
        #expect(ChatGroups.groups([a], states: [:]).map(\.kind) == [.idle])
        #expect(ChatGroups.groups([a], states: [a.id: .running]).map(\.kind) == [.working])
        #expect(ChatGroups.groups([], states: [:]).isEmpty)
    }

    @Test func aSearchListsWhatItFoundWithoutGroups() {
        let a = chat("a", 1), b = chat("b", 2)
        let found = SidebarView.items([b, a], searched: true, running: [a.id], awaiting: [])
        #expect(found.map(\.id) == ["found", b.id, a.id] as [AnyHashable])
        guard case .header(_, let words) = found[0] else { return #expect(Bool(false)) }
        #expect(words == "2 chats")
        let grouped = SidebarView.items([b, a], searched: false, running: [a.id], awaiting: [])
        #expect(grouped.map(\.id) == ["first", a.id, "idle", b.id] as [AnyHashable])
    }
}
