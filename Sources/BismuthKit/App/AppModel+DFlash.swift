import BismuthCore
import Foundation

/// Where the drafter's download stands (nil when none is running or failed).
public enum DFlashFetchState: Equatable, Sendable {
    case downloading(Double)
    case failed
    case noSpace
}

/// Fetches the drafter and returns the file; the app uses `VerifiedDownload`, tests a stub.
public typealias DFlashFetcher = @Sendable (KnownDrafter, @escaping @Sendable (Double) -> Void) async throws -> URL

/// What the loaded model was given and what the engine made of it.
struct LoadedDrafting: Equatable {
    var givenDFlash: Bool
    /// nil when it wasn't asked for.
    var dflashActive: Bool?
    var mtpActive: Bool?
}

/// DFlash 2: when a load asks for it, the drafter's download and delete, and what the settings panel says about it. Only one
/// drafter exists (Qwen3.8 27B), so its state belongs to the file: every model it fits shows the same.
extension AppModel {
    /// The fetcher the app runs with.
    static func dflashDownload(into folder: URL) -> DFlashFetcher {
        { known, progress in
            let file = folder.appendingPathComponent(known.fileName)
            try await VerifiedDownload().fetch(known.url, bytes: known.bytes, sha256: known.sha256, to: file, progress: progress)
            return file
        }
    }

    var dflashFile: URL { draftersDirectory.appendingPathComponent(KnownDrafter.qwen38_27B.fileName) }

    /// Looks at the disk: at a model refresh (so at launch), after a download or a delete, and before load params are built.
    func refreshDFlashFile() {
        let present = ModelCatalog.fileBytes(at: dflashFile) == UInt64(KnownDrafter.qwen38_27B.bytes)
        if present != dflashFilePresent { dflashFilePresent = present }
    }

    // MARK: - Loading

    /// Whether the model still fits with the drafter beside it, at the context already chosen (the projector counted).
    private func dflashFits(_ model: ModelEntry, _ settings: ModelSettings) -> Bool {
        guard let known = KnownDrafter.matching(model), let info = model.info else { return false }
        var estimate = fitEstimate(info, model, settings)
        estimate.computeBytes += FitEstimator.dflashBytes(info, fileBytes: UInt64(known.bytes),
                                                          contextLength: settings.contextLength)
        return FitEstimator.verdict(estimate, budget: budget) == .fits
    }

    /// DFlash 2 is asked for when both switches are on, the file is there and it fits. MTP is worked out without it, and is
    /// the engine's fallback: only one of them is ever loaded.
    func dflashParams(for model: ModelEntry, _ settings: ModelSettings) -> DFlashParams? {
        guard settings.mtp, settings.dflash, KnownDrafter.matching(model) != nil else { return nil }
        refreshDFlashFile()
        guard dflashFilePresent, dflashFits(model, settings) else { return nil }
        return DFlashParams(path: dflashFile.path)
    }

    /// The loaded or loading model was given the file, so it can't be deleted.
    var dflashFileInUse: Bool { loadingWithDFlash || loadedDrafting?.givenDFlash == true }

    /// The line under the switch when it is on and DFlash 2 isn't in use; nil when there is nothing to say.
    func dflashStatus(for model: ModelEntry) -> String? {
        let settings = modelSettings(for: model)
        guard settings.mtp, settings.dflash, dflashFilePresent, KnownDrafter.matching(model) != nil else { return nil }
        if !dflashFits(model, settings) {
            return "Not enough memory at this context length." + (mtpParams(for: model, settings) != nil ? " Using MTP." : "")
        }
        guard loadedModelID == model.id, let loaded = loadedDrafting, loaded.dflashActive == false else { return nil }
        return "Couldn\u{2019}t start DFlash 2." + (loaded.mtpActive == true ? " Using MTP." : "")
    }

    // MARK: - The file

    /// Downloads the drafter. When it is there, the switch of `model`, which asked for it, goes on.
    func getDFlashDrafter(for model: ModelEntry) {
        guard let known = KnownDrafter.matching(model), dflashTask == nil else { return }
        dflashState = .downloading(0)
        let token = UUID()
        dflashToken = token
        let fetch = dflashFetcher
        let throttle = ProgressThrottle()
        let report: @Sendable (Double) -> Void = { [weak self] fraction in
            guard throttle.admit(fraction) else { return }
            Task { @MainActor in
                guard let self, self.dflashToken == token else { return }
                self.dflashState = .downloading(fraction)
            }
        }
        dflashTask = Task { [weak self] in
            do {
                _ = try await fetch(known, report)
                try Task.checkCancellation()
                self?.dflashEnded(token, failure: nil, askedBy: model)
            } catch {
                let cancelled = error is CancellationError || Task.isCancelled
                let why: DFlashFetchState = error as? VerifiedDownloadError == .notEnoughSpace ? .noSpace : .failed
                self?.dflashEnded(token, failure: cancelled ? nil : why, askedBy: nil)
            }
        }
    }

    /// Stops a running download (its partial file is removed by the download).
    func cancelDFlashDrafter() {
        dflashTask?.cancel()
        dflashTask = nil
        dflashToken = nil
        dflashState = nil
    }

    private func dflashEnded(_ token: UUID, failure: DFlashFetchState?, askedBy model: ModelEntry?) {
        // A cancelled download can still have finished its file, so look either way.
        refreshDFlashFile()
        guard dflashToken == token else { return }
        dflashToken = nil
        dflashTask = nil
        dflashState = failure
        guard let model, dflashFilePresent else { return }
        var settings = modelSettings(for: model)
        settings.dflash = true
        updateSettings(settings, for: model)
    }

    /// Deletes the file and turns the switch off for every model it fits.
    func deleteDFlashDrafter() {
        guard !dflashFileInUse else { return }
        do {
            try FileManager.default.removeItem(at: dflashFile)
        } catch {
            Self.log.error("drafter delete failed")
        }
        refreshDFlashFile()
        guard !dflashFilePresent else { return }
        for model in models where KnownDrafter.matching(model) != nil {
            var settings = modelSettings(for: model)
            guard settings.dflash else { continue }
            settings.dflash = false
            updateSettings(settings, for: model)
        }
    }
}
