@testable import BismuthCore
import Foundation
import Testing

@Suite struct ChatLogPictureTests {
    private func logWithTool(snapshot: String?) -> (ChatLog, String) {
        var log = ChatLog()
        log.appendUser("go")
        let id = log.appendToolCall(ToolCall(id: "c1", name: "read_file", arguments: ["path": .string("/tmp/a.png")]))
        log.updateTool(id) { $0.status = .done; $0.snapshotFile = snapshot }
        return (log, id)
    }

    private func record(_ log: ChatLog, _ id: String) -> ToolBlockRecord? {
        for case .tool(let b, let r) in log.blocks where b == id { return r }
        return nil
    }

    @Test func setPictureHiddenFlipsAndJournals() {
        var (log, id) = logWithTool(snapshot: "a.jpg")
        log.journaling = true
        let hidChanged = log.setPictureHidden(id, true)
        #expect(hidChanged)
        #expect(record(log, id)?.pictureHidden == true)
        let changes = log.drainChanges()
        #expect(changes.count == 1)
        if case .updated(let block) = changes[0], case .tool(_, let r) = block { #expect(r.pictureHidden == true) } else { Issue.record("not an update") }
        let hidAgainChanged = log.setPictureHidden(id, true)
        #expect(!hidAgainChanged)
        #expect(log.drainChanges().isEmpty)
    }

    @Test func showingStoresNil() {
        var (log, id) = logWithTool(snapshot: "a.jpg")
        log.setPictureHidden(id, true)
        let shownChanged = log.setPictureHidden(id, false)
        #expect(shownChanged)
        #expect(record(log, id)?.pictureHidden == nil)
        let shownAgainChanged = log.setPictureHidden(id, false)
        #expect(!shownAgainChanged)
    }

    @Test func setPictureHiddenDoesNotBumpToolRevision() {
        var (log, id) = logWithTool(snapshot: "a.jpg")
        let before = log.toolRevision
        log.setPictureHidden(id, true)
        log.setPictureHidden(id, false)
        #expect(log.toolRevision == before)
    }

    @Test func setPictureHiddenIgnoresBlocksWithoutPicture() {
        var (log, id) = logWithTool(snapshot: nil)
        log.journaling = true
        let noPictureChanged = log.setPictureHidden(id, true)
        #expect(!noPictureChanged)
        let unknownIDChanged = log.setPictureHidden("nope", true)
        #expect(!unknownIDChanged)
        #expect(record(log, id)?.pictureHidden == nil)
        #expect(log.drainChanges().isEmpty)
    }
}
