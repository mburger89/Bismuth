import Testing
@testable import BismuthEngine

/// What the drafter keeps, and which hidden state it goes on with, when a prompt is about to be read. No model needed.
struct DrafterAlignmentTests {
    private func plan(reused: Int, shared: Int, length: Int, checkpoint: Int? = nil) -> DrafterAlignment {
        .plan(reused: reused, shared: shared, length: length, checkpoint: checkpoint)
    }

    private let empty = DrafterAlignment(position: 0, state: .unknown, keepsCheckpoint: false)

    @Test func aReadFromNothingEmptiesIt() {
        #expect(plan(reused: 0, shared: 0, length: 500, checkpoint: 256) == empty)
        #expect(plan(reused: 0, shared: 40, length: 500) == empty)
    }

    @Test func aPromptThatExtendsTheCacheKeepsTheStateOfItsEnd() {
        #expect(plan(reused: 500, shared: 500, length: 500, checkpoint: 256)
            == DrafterAlignment(position: 500, state: .live, keepsCheckpoint: true))
    }

    @Test func aRestoreTakesTheCheckpointsState() {
        // Thinking stripped: the prompt shares more with the cache than the checkpoint covers.
        #expect(plan(reused: 256, shared: 300, length: 500, checkpoint: 256)
            == DrafterAlignment(position: 256, state: .checkpoint, keepsCheckpoint: true))
        // The model's cache was forgotten (a cancelled re-read, say): the checkpoint's mark still vouches for the drafter.
        #expect(plan(reused: 256, shared: 0, length: 500, checkpoint: 256)
            == DrafterAlignment(position: 256, state: .checkpoint, keepsCheckpoint: true))
        // Read-ahead stopped at the checkpoint.
        #expect(plan(reused: 256, shared: 256, length: 256, checkpoint: 256)
            == DrafterAlignment(position: 256, state: .checkpoint, keepsCheckpoint: true))
    }

    @Test func aRestoreWithoutAMarkKeepsOnlyWhatThePromptShares() {
        #expect(plan(reused: 256, shared: 300, length: 500) == DrafterAlignment(position: 256, state: .unknown, keepsCheckpoint: false))
        // Nothing says the drafter holds the checkpoint's tokens.
        #expect(plan(reused: 256, shared: 100, length: 500) == empty)
        #expect(plan(reused: 256, shared: 0, length: 500) == empty)
    }

    @Test func aCutBelowTheCheckpointForgetsItsMark() {
        #expect(plan(reused: 200, shared: 200, length: 500, checkpoint: 256)
            == DrafterAlignment(position: 200, state: .unknown, keepsCheckpoint: false))
    }

    @Test func aCutElsewhereHasNoSavedState() {
        #expect(plan(reused: 498, shared: 498, length: 500, checkpoint: 256)
            == DrafterAlignment(position: 498, state: .unknown, keepsCheckpoint: true))
    }

    /// The drafter fell behind (a failed follow): it keeps what it has and stays out until the cache is cut back to it.
    @Test func aShortDrafterIsLeftAlone() {
        #expect(plan(reused: 500, shared: 500, length: 300, checkpoint: 256)
            == DrafterAlignment(position: 500, state: .live, keepsCheckpoint: true))
    }

    /// With MTP, a prompt that parts before the cache's end goes to the checkpoint, as it has to without MTP.
    @Test func mtpCutsTheCacheNoShorterThanWithoutIt() {
        func restores(_ mtp: Bool, _ checkpoints: Bool, reused: Int) -> Bool {
            LlamaGeneration.restoresInsteadOfCutting(hasMTP: mtp, needsCheckpoints: checkpoints, reusedItems: reused,
                                                     cachedCount: 100)
        }
        for reused in [1, 96, 99] { #expect(restores(true, true, reused: reused)) }
        #expect(!restores(true, true, reused: 100))  // nothing to cut
        #expect(!restores(false, true, reused: 99))  // llama.cpp refuses by itself
        #expect(!restores(true, false, reused: 99))  // no checkpoint to go to
    }

    @Test func followRefusesAHoleAndABrokenCache() {
        #expect(MTPDrafter.canFollow(from: 0, length: 0, broken: false))
        #expect(MTPDrafter.canFollow(from: 10, length: 10, broken: false))
        // A later sub-batch of a picture starts where its chunk does, before the length the first one set.
        #expect(MTPDrafter.canFollow(from: 10, length: 40, broken: false))
        #expect(!MTPDrafter.canFollow(from: 11, length: 10, broken: false))
        #expect(!MTPDrafter.canFollow(from: 10, length: 10, broken: true))
    }
}
