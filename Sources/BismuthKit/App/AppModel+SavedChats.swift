import BismuthCore
import Foundation
import os

/// The app's side of the saved chats that is under way: what the helper was last told, what is still to delete, and the tasks.
struct SavedChatsWork {
    /// Whether the helper saves, as far as it was last told (by a load or `chats.saving`); nil before either.
    var helperTold: Bool?
    /// Times the switch went off, and how many of those are followed by a clear: an off is never lost to a later on.
    var offs = 0
    var offsCleared = 0
    /// Brings the helper and the files to where the switch stands now; nil once they are there.
    var syncing: Task<Void, Never>?
    /// Deletes of chats whose saves are still being removed.
    var forgets: [UUID: Task<Void, Never>] = [:]
}

/// What models have read of each chat, kept on disk by the GGUF helper. The app has the switch and Clear, and deletes a chat's
/// saves with the chat. The store locks and reads files, so it is only used off the main actor.
extension AppModel {
    static let savedChatsLimitBytes: Int64 = 5_000_000_000

    private var savedChatsDirectory: URL {
        BismuthPaths.savedChatsDirectory(environment: ["BISMUTH_DATA_DIR": dataDirectory.path])
    }

    /// For deleting and measuring; the app never saves, so the free disk is never asked for.
    private var savedChatStore: SavedChatStore {
        SavedChatStore(folder: savedChatsDirectory, limitBytes: Self.savedChatsLimitBytes, freeDisk: { 0 })
    }

    private var savedChatsFolderParams: SavedChatsParams {
        SavedChatsParams(folder: savedChatsDirectory.path, limitBytes: Self.savedChatsLimitBytes)
    }

    /// What a load of `model` is told: nil while the switch is off, and for the MLX engine.
    func savedChatsParams(for model: ModelEntry) -> SavedChatsParams? {
        keepReadChats && model.format == .gguf ? savedChatsFolderParams : nil
    }

    /// The switch moves at once. Off: the helper stops saving, then every save is deleted. On: the helper saves with the loaded
    /// model, also one that was loaded while off (the message names the folder). No reload either way.
    @discardableResult
    public func setKeepReadChats(_ on: Bool) -> Task<Void, Never> {
        keepReadChats = on
        if !on { savedChats.offs += 1 }
        let written = saveKeepReadChats(on)
        let synced = syncSavedChats()
        return Task {
            await written.value
            await synced.value
        }
    }

    /// One task works towards the latest position of the switch, so flips made while the helper is slow to answer do not each
    /// wait for it. It is apart from the settings writes: neither they nor a quit ever wait on the helper through it.
    @discardableResult
    func syncSavedChats() -> Task<Void, Never> {
        if let task = savedChats.syncing { return task }
        let task = Task { @MainActor in
            while true {
                if savedChats.offs > savedChats.offsCleared {
                    // Also for an off that has been switched on again: its files go before saving is allowed again.
                    if savedChats.helperTold != false {
                        savedChats.helperTold = false
                        await engine.setSaving(false)
                    }
                    let offs = savedChats.offs
                    await clearSavedChats()
                    savedChats.offsCleared = offs
                } else if savedChats.helperTold != keepReadChats {
                    let on = keepReadChats
                    savedChats.helperTold = on
                    await engine.setSaving(on, savedChats: on ? savedChatsFolderParams : nil)
                } else {
                    break
                }
            }
            savedChats.syncing = nil
        }
        savedChats.syncing = task
        return task
    }

    /// A load of a GGUF model told the helper `params`; a switch flipped while it ran is sent again, since the helper may have
    /// had that message before the load was done.
    func savedChatsLoaded(_ params: LoadParams) async {
        savedChats.helperTold = params.savedChats != nil
        await syncSavedChats().value
    }

    /// Quit: the helper is told where the switch stands and writes what is due, both within `limit`, then ends. Returns what
    /// is left of `limit`.
    func stopSavingHelper(within limit: Duration) async -> Duration {
        let start = ContinuousClock.now
        func left() -> Duration { max(.zero, limit - start.duration(to: .now)) }
        while savedChats.syncing != nil, left() > .zero { try? await Task.sleep(for: .milliseconds(10)) }
        await engine.stop(savingFor: left())
        return left()
    }

    /// Quit, after the helper has gone: the deletes under way, and the files of a switch that is off, or else what a write
    /// the helper did not finish left. Only file work is left here, since a message to the helper fails at once now.
    func finishSavedChats() async {
        for task in savedChats.forgets.values { await task.value }
        if !keepReadChats || savedChats.offs > savedChats.offsCleared { return await clearSavedChats() }
        // Another process may hold the folder; the next launch sweeps what this one does not get to.
        let store = savedChatStore
        let swept = OSAllocatedUnfairLock(initialState: false)
        Task.detached {
            store.sweep()
            swept.withLock { $0 = true }
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while !swept.withLock({ $0 }), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }

    /// Launch: removes what a helper killed in a write left, and the saves of chats that are neither saved nor open any
    /// more, as `sweepOrphanAttachments` does for attachments. A save used within `recentWindow` stays.
    func sweepSavedChats(recentWindow: TimeInterval = 60) async {
        let started = Date()
        let keep = await savedOrOpenChatIDs()
        let store = savedChatStore
        await Task.detached(priority: .utility) {
            store.sweep(keeping: keep, usedBefore: started - recentWindow)
        }.value
    }

    /// Deletes every save; the switch stays as it is.
    public func clearSavedChats() async {
        let store = savedChatStore
        await Task.detached { store.clear() }.value
        await refreshSavedChatsBytes()
    }

    public func refreshSavedChatsBytes() async {
        let store = savedChatStore
        let bytes = await Task.detached { store.bytesUsed() }.value
        if savedChatsBytes != bytes { savedChatsBytes = bytes }
    }

    /// Deletes what was saved of a chat, in a task a quit waits for.
    func startForgetting(_ id: UUID) -> Task<Void, Never> {
        let task = Task { @MainActor in
            await forgetSavedChat(id)
            savedChats.forgets[id] = nil
        }
        savedChats.forgets[id] = task
        return task
    }

    /// The helper first, so nothing it was about to write is missed, then the files. A helper that does not answer only
    /// delays this: the store refuses later saves of the chat by itself.
    private func forgetSavedChat(_ id: UUID) async {
        await engine.forget(chatID: id)
        let store = savedChatStore
        await Task.detached { store.delete(chat: id) }.value
    }
}
