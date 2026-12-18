import BismuthCore
@testable import BismuthKit
import Testing

@Suite struct MessageQueueTests {
    private func image(_ n: Int) -> [ImageAttachment] {
        (0..<n).map { ImageAttachment(name: "i\($0).png", file: "i\($0).png", pixelWidth: 10, pixelHeight: 10, byteCount: 1) }
    }

    private func queue(_ texts: [String] = ["one", "two", "three"]) -> MessageQueue {
        var q = MessageQueue()
        for t in texts { q.add(text: t, images: [], holder: .window) }
        return q
    }

    @Test func addAssignsIncreasingIDs() {
        var q = MessageQueue()
        let a = q.add(text: "a", images: [], holder: .window)
        let b = q.add(text: "b", images: [], holder: .window)
        #expect(a == "q1")
        #expect(b == "q2")
    }

    @Test func joinUsesBlankLine() {
        let q = queue(["one", "two"])
        #expect(MessageQueue.join(q.items).text == "one\n\ntwo")
    }

    @Test func joinSkipsEmptyTexts() {
        let q = queue(["one", "", "two"])
        #expect(MessageQueue.join(q.items).text == "one\n\ntwo")
    }

    @Test func nextBatchSplitsAtEightImages() {
        var q = MessageQueue()
        q.add(text: "a", images: image(5), holder: .window)
        q.add(text: "b", images: image(4), holder: .window)
        let batch = q.nextBatch(maxImages: 8, fits: { _ in true })
        #expect(batch.map(\.id) == ["q1"])
        #expect(q.items.map(\.id) == ["q2"])
    }

    @Test func nextBatchJoinsWhatFits() {
        var q = queue()
        let batch = q.nextBatch(maxImages: 8, fits: { _ in true })
        #expect(batch.map(\.id) == ["q1", "q2", "q3"])
        #expect(q.isEmpty)
    }

    @Test func nextBatchSkipsTakenItems() {
        var q = queue()
        _ = q.markTaken("q1", by: .window, label: "x")
        let batch = q.nextBatch(maxImages: 8, fits: { _ in true })
        #expect(batch.map(\.id) == ["q2", "q3"])
        #expect(q.items.map(\.id) == ["q1"])
    }

    @Test func nextBatchAlwaysReturnsFirstEvenIfItDoesNotFit() {
        var q = MessageQueue()
        q.add(text: "a", images: image(9), holder: .window)
        q.add(text: "b", images: [], holder: .window)
        let batch = q.nextBatch(maxImages: 8, fits: { _ in false })
        #expect(batch.map(\.id) == ["q1"])
    }

    @Test func takeSteersInSteerOrder() {
        var q = queue()
        let r1 = q.markSteering("q2")
        #expect(r1)
        let r2 = q.markSteering("q1")
        #expect(r2)
        #expect(q.hasSteering)
        let steers = q.takeSteers()
        #expect(steers.map(\.id) == ["q2", "q1"])
        #expect(q.items.map(\.id) == ["q3"])
        #expect(!q.hasSteering)
    }

    @Test func returnSteersToFrontKeepsSteerOrder() {
        var q = queue()
        _ = q.markSteering("q3")
        _ = q.markSteering("q2")
        q.returnSteersToFront()
        #expect(q.items.map(\.id) == ["q3", "q2", "q1"])
        #expect(q.items.allSatisfy { $0.state == .queued })
    }

    @Test func markSteeringOnTakenIsRefused() {
        var q = queue()
        _ = q.markTaken("q1", by: .window, label: "x")
        let steered = q.markSteering("q1")
        #expect(!steered)
    }

    @Test func markTakenFromSteeringIsNoLongerSteering() {
        var q = queue()
        _ = q.markSteering("q1")
        let r3 = q.markTaken("q1", by: .window, label: "x")
        #expect(r3 != nil)
        #expect(!q.hasSteering)
        let r4 = q.takeSteers().isEmpty
        #expect(r4)
    }

    @Test func removeTakenIsRefused() {
        var q = queue()
        _ = q.markTaken("q1", by: .window, label: "x")
        let r5 = q.remove("q1")
        #expect(r5 == nil)
        #expect(q.items.count == 3)
    }

    @Test func confirmByOtherHolderIsRefused() {
        var q = queue()
        _ = q.markTaken("q1", by: .window, label: "x")
        let r6 = q.confirmTaken("q1", by: .connection(1))
        #expect(r6 == nil)
        let r7 = q.confirmTaken("q1", by: .window)?.id
        #expect(r7 == "q1")
        #expect(q.items.map(\.id) == ["q2", "q3"])
    }

    @Test func releaseTakenRestoresPlace() {
        var q = queue()
        _ = q.markTaken("q2", by: .connection(1), label: "x")
        q.releaseTaken(by: .window)
        #expect(q.items[1].state != .queued)
        q.releaseTaken(by: .connection(1))
        #expect(q.items.map(\.id) == ["q1", "q2", "q3"])
        #expect(q.items.allSatisfy { $0.state == .queued })
    }

    @Test func restoreToFrontPutsBatchFirst() {
        var q = queue()
        let batch = q.nextBatch(maxImages: 1, fits: { _ in true })
        q.restoreToFront(batch)
        #expect(q.items.first?.id == batch.first?.id)
    }

    @Test func secondActionOnSameItemIsNoOp() {
        var q = queue()
        let r8 = q.remove("q1")
        #expect(r8 != nil)
        let r9 = q.markSteering("q1")
        #expect(!r9)
        let r10 = q.markTaken("q1", by: .window, label: "x")
        #expect(r10 == nil)
        _ = q.markSteering("q2")
        let r11 = q.remove("q2")
        #expect(r11 != nil)
        let r12 = q.remove("q2")
        #expect(r12 == nil)
        let r13 = q.takeSteers().isEmpty
        #expect(r13)
    }
}
