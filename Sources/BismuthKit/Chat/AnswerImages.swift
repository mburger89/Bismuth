import BismuthCore
import Foundation
import MetalUI
import Observation

/// The pictures in one chat's answers: what each address is showing (a card, loading, the picture, a failure). It is
/// kept here, not in the view, so a streaming answer that rebuilds its views never loses a loaded picture or restarts
/// a fetch. Decoding and fetching run off the main actor; nothing loads while a view renders.
@MainActor @Observable
public final class AnswerImages {
    /// Longest side a decoded picture is kept at, in pixels.
    nonisolated static let decodePixels = 1600

    public enum Phase {
        /// A web picture waiting for a click.
        case card
        case loading
        case loaded(Loaded)
        case failed(AnswerImageError)
    }

    public struct Loaded {
        public let bitmap: ImageBitmap
        public let file: URL
        public let mime: String
        /// The web address the picture came from; nil for a local or inline one.
        public let webURL: URL?
    }

    private(set) var phases: [String: Phase] = [:]
    @ObservationIgnored private var loader: (any AnswerImageFetching)?
    @ObservationIgnored private var settings: @MainActor () -> PermissionSettings = { PermissionSettings.defaults(home: FileManager.default.homeDirectoryForCurrentUser) }
    @ObservationIgnored private var inFlight: Set<String> = []
    /// Fetch and decode requests made, for tests.
    @ObservationIgnored private(set) var loadsStarted = 0

    public init() {}

    public convenience init(loader: any AnswerImageFetching, settings: @escaping @MainActor () -> PermissionSettings) {
        self.init()
        configure(loader: loader, settings: settings)
    }

    /// Gives the model its loader and a way to read the current permissions (the setting, the network switch, the
    /// readable folders), read when a load starts so a change in Settings applies at once.
    func configure(loader: any AnswerImageFetching, settings: @escaping @MainActor () -> PermissionSettings) {
        self.loader = loader
        self.settings = settings
    }

    /// What `raw` shows now. Safe to read from a body.
    public func phase(_ raw: String) -> Phase { phases[raw] ?? .card }

    /// Called when a picture's view appears: local and inline pictures and ones this chat already saved show at once;
    /// a web picture loads by itself only when the setting and the network switch are both on; otherwise it stays a card.
    public func appeared(_ raw: String, chatID: UUID) {
        if phases[raw] != nil { return }
        switch AnswerImageAddress.classify(raw) {
        case .local, .inline:
            start(raw, chatID: chatID)
        case .web(let url):
            let current = settings()
            if loader?.cached(url, chatID: chatID) != nil || (current.autoLoadImages && current.scopes.network) {
                start(raw, chatID: chatID)
            }
        case .unsupported:
            phases[raw] = .failed(.unsupported)
        }
    }

    /// The user's click on "Load image" or "Try again": always loads, whatever the setting says.
    public func load(_ raw: String, chatID: UUID) { start(raw, chatID: chatID) }

    private func start(_ raw: String, chatID: UUID) {
        guard let loader, inFlight.insert(raw).inserted else { return }
        loadsStarted += 1
        phases[raw] = .loading
        let address = AnswerImageAddress.classify(raw)
        let scopes = settings().scopes
        Task { [weak self] in
            let outcome: Phase
            do {
                let image = try await loader.load(address, chatID: chatID, scopes: scopes)
                let file = image.file
                let bitmap = await Task.detached(priority: .userInitiated) {
                    SnapshotThumbnails.decode(file, maxPixels: Self.decodePixels)
                }.value
                if let bitmap {
                    var web: URL?
                    if case .web(let url) = address { web = url }
                    outcome = .loaded(Loaded(bitmap: bitmap, file: file, mime: image.mime, webURL: web))
                } else {
                    outcome = .failed(.notAPicture)
                }
            } catch let error as AnswerImageError {
                outcome = .failed(error)
            } catch {
                outcome = .failed(.failed)
            }
            self?.finished(raw, outcome)
        }
    }

    private func finished(_ raw: String, _ outcome: Phase) {
        inFlight.remove(raw)
        phases[raw] = outcome
    }
}
