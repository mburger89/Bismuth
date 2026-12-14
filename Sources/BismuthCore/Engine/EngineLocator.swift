import Foundation

public enum EngineLocator {
    /// Where the `bismuth-engine` helper lives. Order: env `BISMUTH_ENGINE_PATH`, `Contents/Helpers/bismuth-engine` in the
    /// bundle, then a sibling of the main executable (dev builds). Only an existing executable file is returned.
    public static func engineURL(bundle: Bundle = .main,
                                 environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        var candidates: [URL] = []
        if let path = environment["BISMUTH_ENGINE_PATH"], !path.isEmpty {
            candidates.append(URL(fileURLWithPath: path))
        }
        candidates.append(bundle.bundleURL.appendingPathComponent("Contents/Helpers/bismuth-engine"))
        if let executable = bundle.executableURL {
            candidates.append(executable.deletingLastPathComponent().appendingPathComponent("bismuth-engine"))
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
}
