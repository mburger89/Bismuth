import BismuthCore
import Foundation

/// The perf/smoke autopilot, a dev hook that is off unless both BISMUTH_AUTOPILOT_MODEL (a model entry id, or an absolute GGUF
/// path) and BISMUTH_AUTOPILOT_PROMPT are set. BISMUTH_AUTOPILOT_QUIT=1 makes the app quit when the reply is done.
public struct AutopilotConfig: Equatable, Sendable {
    public var model: String
    public var prompt: String
    public var quit: Bool
    /// BISMUTH_AUTOPILOT_IMAGE: an image file pasted into the composer two seconds into the reply (dev hook for the paste-while-streaming frame run).
    public var image: String?

    public init?(environment: [String: String]) {
        guard let model = environment["BISMUTH_AUTOPILOT_MODEL"], !model.isEmpty,
              let prompt = environment["BISMUTH_AUTOPILOT_PROMPT"], !prompt.isEmpty else { return nil }
        self.model = model
        self.prompt = prompt
        quit = environment["BISMUTH_AUTOPILOT_QUIT"] == "1"
        image = environment["BISMUTH_AUTOPILOT_IMAGE"].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The catalog entry whose id is the setting, else whose file is the setting's path (symlinks resolved).
    public func pick(from models: [ModelEntry]) -> ModelEntry? {
        if let byID = models.first(where: { $0.id == model }) { return byID }
        guard model.hasPrefix("/") else { return nil }
        let wanted = URL(fileURLWithPath: model).resolvingSymlinksInPath().path
        return models.first { $0.fileURL.resolvingSymlinksInPath().path == wanted }
    }
}
