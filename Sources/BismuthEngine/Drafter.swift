import Foundation
import llama

/// A point to `rewind` a drafter to: the length then, and the hidden state needed to go on from it (empty for a drafter that
/// needs none).
struct DraftMark {
    let position: Int
    let state: [Float]
}

/// What guesses the reply's next tokens, for the model's own context to check: MTP or DFlash 2. It keeps a cache of its own
/// over the model's positions, filled from what the model has just decoded.
protocol Drafter: AnyObject {
    /// Positions its cache covers.
    var length: Int { get }
    /// How many guesses every round asks for; nil when `DraftPlanner` picks.
    var fixedGuesses: Int? { get }
    /// The context that holds its cache.
    var context: OpaquePointer { get }
    /// True for a cache that only keeps a window of recent positions: it can't be cut by position.
    var isWindowed: Bool { get }

    func mark() -> DraftMark
    /// True when the cache covers exactly `position` positions, so guesses can go on from there.
    func covers(_ position: Int) -> Bool
    /// Reads tokens the model has just decoded, the first entries of its last batch, in order, from `position` on. False
    /// leaves the cache as it was.
    func follow(tokens: ArraySlice<llama_token>, from position: Int) -> Bool
    /// The same for a sub-batch of picture or video embeddings; after a false nothing more happens until a `rewind`.
    func follow(embeddings: mtmd_helper_embd_batch, chunkStart: Int, nextPosition: Int) -> Bool
    /// Up to `count` guesses for what follows `token`, which sits at `position` and has not been followed. The cache is as
    /// before afterwards.
    func draft(after token: llama_token, at position: Int, count: Int) -> [llama_token]
    /// Forgets everything from `position` on.
    func rewind(to position: Int, mark: DraftMark?)
    /// The cache was put back with `llama_state_seq_set_data` and now holds `position` positions; `mark` is the one taken
    /// there.
    func restored(to position: Int, mark: DraftMark?)
}

extension Drafter {
    /// What starts past `length` would leave a hole: the cache was cleared, or something before it was not followed.
    static func canFollow(from position: Int, length: Int, broken: Bool) -> Bool { !broken && position <= length }

    /// Its cache as a saved sequence: for one that can be cut, holding at least `position` positions; for a windowed one
    /// exactly them, since it can't be taken back to an earlier one.
    func copyState(upTo position: Int) -> Data? {
        guard isWindowed ? covers(position) : length >= position else { return nil }
        return ContextState.copy(context, sequence: 0)
    }

    /// Puts a saved cache of `position` positions back. False leaves it empty.
    func restore(_ data: Data, position: Int, mark: DraftMark?) -> Bool {
        guard ContextState.set(context, data, sequence: 0) else {
            rewind(to: 0, mark: nil)
            return false
        }
        restored(to: position, mark: mark)
        return true
    }
}
