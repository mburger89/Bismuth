import BismuthCore
import Foundation

/// A model the local server offers: its API name, the catalogue entry, and the context length saved in its settings.
struct ServeModel: Equatable {
    var slug: String
    var entry: ModelEntry
    var contextLength: Int
}

extension AppModel {
    static let serveNeedsLimitReason = "it needs the memory limit raised in Bismuth"
    static let loginApprovalText = "Waiting for approval in System Settings \u{203A} Login Items"
    static let serveReplacedMessage = "Another load replaced this one. Try again."

    /// The API name of every catalogue model, in catalogue order.
    func serveSlugs() -> [String: String] {
        ServeModelNames.slugs(models.map { ($0.id, $0.displayName, $0.source) })
    }

    /// The models the server lists: those whose fit badge is `.fits`.
    func serveModels() -> [ServeModel] {
        let slugs = serveSlugs()
        return models.compactMap { model in
            guard row(for: model).badge == .fits, let slug = slugs[model.id] else { return nil }
            return ServeModel(slug: slug, entry: model, contextLength: modelSettings(for: model).contextLength)
        }
    }

    /// The model a request names: `current` (the loaded model, else the picked one), an exact slug, an exact catalogue id,
    /// then the closest name. One that doesn't fit is `model_not_available`, not loaded.
    func resolveServeModel(_ name: String) -> Result<ModelEntry, ServeError> {
        let found: ModelEntry?
        if name == "current" {
            let loaded = loadedModelID.flatMap { id in models.first { $0.id == id } }
            guard let model = loaded ?? currentModel else {
                return .failure(ServeError(status: 404, type: "invalid_request_error", code: "model_not_found",
                                           message: "No model is loaded or picked in Bismuth."))
            }
            found = model
        } else {
            let slugs = serveSlugs()
            found = models.first { slugs[$0.id] == name } ?? models.first { $0.id == name } ?? bestModelMatch(name, includeUnusable: true)
        }
        guard let model = found else { return .failure(.modelNotFound(name)) }
        let row = row(for: model)
        guard row.badge == .fits else {
            return .failure(.modelNotAvailable(model.displayName, reason: row.disabledReason ?? Self.serveNeedsLimitReason))
        }
        return .success(model)
    }

    /// Loads exactly `model` for an API client through the load queue, leaving the window's pick, its chat and the saved
    /// last model alone. Nil on success, else the message. A load that a newer request replaced answers with a message too.
    func loadForServe(_ model: ModelEntry, client: String) async -> String? {
        if let reason = row(for: model).disabledReason { return reason }
        if await isLoadedWithCurrentSettings(model) { return nil }
        if let failure = await runLoad(model, notify: nil, remember: false, client: client) { return failure }
        // A nil can also mean a newer request dropped this one from the queue.
        return loadedModelID == model.id ? nil : Self.serveReplacedMessage
    }
}

extension AppModel {
    /// Starts the local server on `port` (0 picks a free one) and returns the bound port. A failure leaves the host in
    /// `serveHost` with its status saying why.
    func startServing(port: UInt16, requiredKey: String?) async throws -> UInt16 {
        serveHost?.stop()
        let host = ServeHost(app: self, port: port, requiredKey: requiredKey)
        serveHost = host
        return try await host.start()
    }

    func stopServing() {
        let had = serveHost != nil
        serveHost?.stop()
        serveHost = nil
        // With phone access still on the app keeps running, so there is nothing to bring back.
        if had && !isPhoneOn { onServingStopped?() }
    }
}

extension AppModel {
    /// Deletes image folders under `root` last changed more than `age` ago (a crash left them). The root is shared by every
    /// Bismuth of this user, so a younger folder may belong to a request another instance is serving.
    nonisolated static func sweepServeImages(root: URL, olderThan age: TimeInterval = 3600, now: Date = Date()) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return }
        for name in names {
            let url = root.appendingPathComponent(name)
            guard let changed = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
                  now.timeIntervalSince(changed) > age else { continue }
            try? fm.removeItem(at: url)
        }
    }
}

/// A model the Serve tab warns about: its context is under what coding agents need.
struct ServeContextWarning: Equatable {
    var modelID: String
    var text: String
}

extension AppModel {
    static let serveKeyAccount = "api-key"
    static let serveMinimumContext = 32_768

    // MARK: Settings

    /// Changes the Serve settings now (the Serve tab reads them at once), then writes `serve.json` and starts, stops or
    /// restarts the host behind. An out-of-range port is not kept. Turning the switch off turns `openAtLogin` off.
    public func updateServe(_ change: @escaping (inout ServeSettings) -> Void) {
        var next = serveSettings
        change(&next)
        if !ServeSettings.portRange.contains(next.port) { next.port = serveSettings.port }
        if !next.enabled { next.openAtLogin = false }
        guard next != serveSettings else { return }
        // Turning serving off also unregisters the login item.
        if serveSettings.openAtLogin && !next.openAtLogin {
            do { try loginItem.unregister() } catch { loginItemError = error.localizedDescription }
        }
        serveSettings = next
        guard serveLoaded else {
            serveQueuedEdits.append(change)
            return
        }
        scheduleServe(save: next)
    }

    /// The "Open at login" row: registers or unregisters the login item, then saves the flag. A refusal leaves the flag off
    /// (or as it was when turning off) and keeps the error text for the row.
    public func setOpenAtLogin(_ on: Bool) {
        do {
            if on { try loginItem.register() } else { try loginItem.unregister() }
            loginItemError = on && loginItem.needsApproval ? Self.loginApprovalText : nil
        } catch {
            loginItemError = error.localizedDescription
            if on { return }
        }
        updateServe { $0.openAtLogin = on }
    }

    /// Waits until every Serve edit so far is written and the host follows it.
    public func flushServe() async {
        await serveLoad?.value
        await serveChain?.value
    }

    /// Whether serving is switched on in the saved settings, read once they have loaded (for the login-launch decision).
    public func savedServeEnabled() async -> Bool {
        await serveLoad?.value
        return serveSettings.enabled
    }

    func loadServeSettings() async {
        let stored = await serveStore.load()
        var next = stored
        for edit in serveQueuedEdits { edit(&next) }
        if !ServeSettings.portRange.contains(next.port) { next.port = stored.port }
        if !next.enabled { next.openAtLogin = false }
        serveQueuedEdits = []
        serveLoaded = true
        serveSettings = next
        if next != stored { scheduleServe(save: next) }
    }

    func scheduleServeReconcile() { scheduleServe(save: nil) }

    private func scheduleServe(save settings: ServeSettings?) {
        let previous = serveChain
        serveChain = Task { [weak self] in
            await previous?.value
            await self?.runServe(save: settings)
        }
    }

    private func runServe(save settings: ServeSettings?) async {
        if let settings {
            do {
                try await serveStore.save(settings)
                serveSaveError = nil
            } catch {
                serveSaveError = "Couldn\u{2019}t save these settings: \(error.localizedDescription)"
            }
        }
        await reconcileServe()
    }

    /// Makes the host match the settings: off stops it; on starts it, and restarts it when the port or key changed.
    private func reconcileServe() async {
        // An edit saved on the way out, as a typed port is, must not start the server again.
        guard !isShuttingDown else { return }
        let wanted = serveSettings
        guard wanted.enabled else {
            if serveHost != nil { stopServing() }
            serveRunning = nil
            return
        }
        var key: String?
        if wanted.requireKey {
            key = serveKey()
            if key == nil {
                if serveSecrets.contains(Self.serveKeyAccount) {
                    // Apps may be using it, so it is never replaced unasked.
                    serveSaveError = Self.unreadableKeyReason
                } else {
                    key = makeServeKey()
                }
            }
            guard key != nil else {
                // Never serve without the key the user asked for.
                stopServing()
                serveRunning = nil
                return
            }
        }
        if let running = serveRunning, serveHost != nil, running.port == wanted.port, running.key == key { return }
        serveRunning = (wanted.port, key)
        _ = try? await startServing(port: servePortOverride ?? UInt16(wanted.port), requiredKey: key)
    }

    // MARK: Key

    static let unreadableKeyReason = "The key couldn\u{2019}t be read from the Keychain. Turn serving off and on to try again."

    /// The key for the clipboard. Nil, with the reason shown, when it can't be read.
    func serveKeyToCopy() -> String? {
        if let key = serveKey() { return key }
        serveSaveError = Self.unreadableKeyReason
        return nil
    }

    /// The stored API key, if one was made.
    public func serveKey() -> String? { serveSecrets.value(for: Self.serveKeyAccount) }

    /// A new key replaces the stored one; a running host that requires a key restarts with it.
    public func regenerateServeKey() {
        guard makeServeKey() != nil else { return }
        serveSaveError = nil
        serveKeyRevision += 1
        scheduleServe(save: nil)
    }

    /// `bismuth-` plus 32 random letters and digits, stored in the Keychain. Nil when the store refuses.
    @discardableResult
    private func makeServeKey() -> String? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        var generator = SystemRandomNumberGenerator()
        let key = "bismuth-" + String((0..<32).compactMap { _ in alphabet.randomElement(using: &generator) })
        do {
            try serveSecrets.set(key, for: Self.serveKeyAccount)
            return key
        } catch {
            serveSaveError = "Couldn\u{2019}t store the key: \(error.localizedDescription)"
            return nil
        }
    }

    // MARK: Context warning

    /// One warning for the picked model and one for the loaded model (if different) whose saved context is under 32K.
    func serveContextWarnings() -> [ServeContextWarning] {
        var candidates: [ModelEntry] = []
        if let picked = currentModel { candidates.append(picked) }
        if let loaded = loadedModelID.flatMap({ id in models.first { $0.id == id } }), loaded.id != currentModel?.id {
            candidates.append(loaded)
        }
        return candidates.compactMap { model in
            let context = modelSettings(for: model).contextLength
            guard context < Self.serveMinimumContext else { return nil }
            return ServeContextWarning(modelID: model.id,
                                       text: "\(model.shownName) is set to \(context / 1024)K context. Coding agents need 32K or more.")
        }
    }
}
