import Foundation
import Testing

/// Builds the app bundle (slow: a release build) and checks its layout. Gated on `BISMUTH_BUNDLE=1`.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BISMUTH_BUNDLE"] == "1"))
struct BundleScriptTests {
    private static func packageRoot() -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private static func run(_ tool: String, _ arguments: [String], in directory: URL) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private static func rpaths(of binary: URL, in root: URL) throws -> [String] {
        let otool = try run("/usr/bin/otool", ["-l", binary.path], in: root)
        var rpaths: [String] = []
        var inRpath = false
        for line in otool.output.split(separator: "\n") {
            let words = line.split(separator: " ")
            if words.count >= 2, words[0] == "cmd" { inRpath = words[1] == "LC_RPATH" }
            if inRpath, words.count >= 2, words[0] == "path" { rpaths.append(String(words[1])); inRpath = false }
        }
        return rpaths
    }

    private static func isMachO(_ file: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        let magic = (try? handle.read(upToCount: 4)).map { Array($0) }
        // Thin 64-bit (little endian) or universal.
        return magic == [0xCF, 0xFA, 0xED, 0xFE] || magic == [0xCA, 0xFE, 0xBA, 0xBE]
    }

    /// The libraries a Mach-O file cannot start without: every load command except the weak ones.
    private static func strongLibraries(of binary: URL, in root: URL) throws -> [String] {
        let otool = try run("/usr/bin/otool", ["-l", binary.path], in: root)
        let loads: Set<Substring> = ["LC_LOAD_DYLIB", "LC_REEXPORT_DYLIB", "LC_LOAD_UPWARD_DYLIB", "LC_LAZY_LOAD_DYLIB"]
        var names: Set<String> = []
        var inLoad = false
        for line in otool.output.split(separator: "\n") {
            let words = line.split(separator: " ")
            if words.count >= 2, words[0] == "cmd" { inLoad = loads.contains(words[1]) }
            if inLoad, words.count >= 2, words[0] == "name" { names.insert(String(words[1])); inLoad = false }
        }
        return names.sorted()
    }

    /// The app must carry everything it links that macOS does not: an `@rpath` library has to be found through an rpath
    /// that leads into the bundle. `/usr/lib/swift` alone is not enough, older systems lack the newer Swift libraries.
    private static func expectLibrariesResolve(in app: URL, root: URL) throws {
        let bundle = app.resolvingSymlinksInPath().path + "/"
        let keys: [URLResourceKey] = [.isRegularFileKey]
        let files = FileManager.default.enumerator(at: app, includingPropertiesForKeys: keys)?.compactMap { $0 as? URL } ?? []
        let binaries = try files.filter { try $0.resourceValues(forKeys: Set(keys)).isRegularFile == true && isMachO($0) }
        #expect(binaries.count >= 6, "found only \(binaries.map(\.lastPathComponent))")
        for binary in binaries {
            let here = binary.resolvingSymlinksInPath().deletingLastPathComponent().path
            // For the executables @executable_path is their own folder; no library in the bundle links through it.
            func expand(_ path: String) -> String {
                path.replacingOccurrences(of: "@loader_path", with: here).replacingOccurrences(of: "@executable_path", with: here)
            }
            func isInBundle(_ path: String) -> Bool {
                let resolved = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
                return resolved.hasPrefix(bundle) && FileManager.default.fileExists(atPath: resolved)
            }
            let rpaths = try rpaths(of: binary, in: root)
            let name = String(binary.path.dropFirst(app.path.count + 1))
            for library in try strongLibraries(of: binary, in: root) {
                if library.hasPrefix("/usr/lib/") || library.hasPrefix("/System/") { continue }
                if library.hasPrefix("@rpath/") {
                    let rest = library.dropFirst("@rpath".count)
                    let found = rpaths.contains { $0.hasPrefix("@") && isInBundle(expand($0) + rest) }
                    #expect(found, "\(name): \(library) is not in the bundle (rpaths \(rpaths))")
                    // Newer systems keep using their own copy of a Swift library.
                    if library.hasPrefix("@rpath/libswift") {
                        #expect(rpaths.first == "/usr/lib/swift", "\(name) rpaths: \(rpaths)")
                    }
                } else {
                    #expect(library.hasPrefix("@") && isInBundle(expand(library)), "\(name): \(library) is outside the bundle")
                }
            }
        }
    }

    @Test func bundleHasHelperAndFramework() throws {
        let root = Self.packageRoot()
        // `swift test` holds the lock on .build, so the nested release build uses its own scratch path (inside build/).
        let scratchURL = root.appendingPathComponent("build/bundle-scratch")
        let scratch = scratchURL.path
        defer { try? FileManager.default.removeItem(at: scratchURL) }
        let build = try Self.run("/usr/bin/env", ["BISMUTH_BUILD_PATH=\(scratch)", "/bin/bash", "scripts/bundle-macos.sh"], in: root)
        #expect(build.status == 0, "bundle script failed:\n\(build.output)")

        let app = root.appendingPathComponent("build/Bismuth.app")
        try Self.expectLibrariesResolve(in: app, root: root)
        let fm = FileManager.default
        #expect(fm.isExecutableFile(atPath: app.appendingPathComponent("Contents/MacOS/Bismuth").path))
        let helper = app.appendingPathComponent("Contents/Helpers/bismuth-engine")
        #expect(fm.isExecutableFile(atPath: helper.path))
        #expect(fm.fileExists(atPath: app.appendingPathComponent("Contents/Frameworks/llama.framework").path))
        let cli = app.appendingPathComponent("Contents/Helpers/bismuth-cli")
        #expect(fm.isExecutableFile(atPath: cli.path))
        let cliLinked = try Self.run("/usr/bin/otool", ["-L", cli.path], in: root)
        #expect(!cliLinked.output.contains("llama") && !cliLinked.output.contains("MetalUI"), "the CLI links:\n\(cliLinked.output)")
        let cliVerify = try Self.run("/usr/bin/codesign", ["--verify", "--strict", cli.path], in: root)
        #expect(cliVerify.status == 0, "codesign: \(cliVerify.output)")

        #expect(fm.fileExists(atPath: app.appendingPathComponent("Contents/Resources/MetalUI_MetalUIRender.bundle").path))

        // The MLX helper: runs its self-test from the bundle (proves it finds default.metallib), is signed, and nothing else links MLX.
        let mlxHelper = app.appendingPathComponent("Contents/Helpers/bismuth-engine-mlx")
        #expect(fm.isExecutableFile(atPath: mlxHelper.path))
        let selfTest = try Self.run(mlxHelper.path, ["--self-test"], in: root)
        #expect(selfTest.status == 0, "self-test: \(selfTest.output)")
        // swift-transformers' Bundle.module looks beside the executable (Contents/Helpers); without it the helper fatalErrors.
        #expect(fm.fileExists(atPath: app.appendingPathComponent("Contents/Helpers/swift-transformers_Hub.bundle").path))
        let mlxVerify = try Self.run("/usr/bin/codesign", ["--verify", "--strict", mlxHelper.path], in: root)
        #expect(mlxVerify.status == 0, "codesign: \(mlxVerify.output)")
        for other in [app.appendingPathComponent("Contents/MacOS/Bismuth"), helper] {
            let symbols = try Self.run("/usr/bin/nm", ["-j", other.path], in: root)
            #expect(!symbols.output.contains("3mlx4core") && !symbols.output.contains("MLXLMCommon"), "\(other.lastPathComponent) links MLX")
        }

        let helperRpaths = try Self.rpaths(of: helper, in: root)
        #expect(helperRpaths.contains("@executable_path/../Frameworks"), "rpaths: \(helperRpaths)")
        let ui = app.appendingPathComponent("Contents/MacOS/Bismuth")
        for (name, found) in [("helper", helperRpaths), ("ui", try Self.rpaths(of: ui, in: root))] {
            #expect(!found.contains { $0.hasPrefix("/Users") }, "\(name) rpaths: \(found)")
        }
        let linked = try Self.run("/usr/bin/otool", ["-L", ui.path], in: root)
        #expect(!linked.output.contains("llama"), "the UI binary links llama:\n\(linked.output)")

        let verify = try Self.run("/usr/bin/codesign", ["--verify", "--strict", "--deep", app.path], in: root)
        #expect(verify.status == 0, "codesign: \(verify.output)")

        // Sparkle is embedded and linked by the UI executable alone; the UI finds it through Contents/Frameworks.
        #expect(fm.fileExists(atPath: app.appendingPathComponent("Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle").path))
        #expect(linked.output.contains("Sparkle.framework"), "the UI binary does not link Sparkle:\n\(linked.output)")
        #expect(try Self.rpaths(of: ui, in: root).contains("@executable_path/../Frameworks"))
        for other in [helper, cli, mlxHelper] {
            let otherLinked = try Self.run("/usr/bin/otool", ["-L", other.path], in: root)
            #expect(!otherLinked.output.contains("Sparkle"), "\(other.lastPathComponent) links Sparkle")
        }
        // An ad hoc build ships no key and is not a release build, so the updater stays off.
        let info = app.appendingPathComponent("Contents/Info.plist").path
        #expect(try Self.run("/usr/bin/plutil", ["-extract", "SUPublicEDKey", "raw", info], in: root).status != 0)
        #expect(try Self.run("/usr/bin/plutil", ["-extract", "BismuthReleaseBuild", "raw", info], in: root).status != 0)
        let feed = try Self.run("/usr/bin/plutil", ["-extract", "SUFeedURL", "raw", info], in: root)
        #expect(feed.output.trimmingCharacters(in: .whitespacesAndNewlines) == "https://mburger89.github.io/Bismuth/appcast.xml")
    }

    /// The key from BISMUTH_SPARKLE_PUBLIC_KEY replaces the placeholder (the second run reuses the first one's build).
    @Test func bundleWritesTheSparkleKey() throws {
        let root = Self.packageRoot()
        let scratchURL = root.appendingPathComponent("build/bundle-scratch")
        defer { try? FileManager.default.removeItem(at: scratchURL) }
        let key = Data(repeating: 9, count: 32).base64EncodedString()
        let build = try Self.run("/usr/bin/env", ["BISMUTH_BUILD_PATH=\(scratchURL.path)", "BISMUTH_SPARKLE_PUBLIC_KEY=\(key)",
                                                  "/bin/bash", "scripts/bundle-macos.sh"], in: root)
        #expect(build.status == 0, "bundle script failed:\n\(build.output)")
        let app = root.appendingPathComponent("build/Bismuth.app")
        defer { try? FileManager.default.removeItem(at: app) }
        let info = app.appendingPathComponent("Contents/Info.plist").path
        let written = try Self.run("/usr/bin/plutil", ["-extract", "SUPublicEDKey", "raw", info], in: root)
        #expect(written.output.trimmingCharacters(in: .whitespacesAndNewlines) == key)
        // Still ad hoc (no identity), so still not a release build.
        #expect(try Self.run("/usr/bin/plutil", ["-extract", "BismuthReleaseBuild", "raw", info], in: root).status != 0)
    }

    @Test func bundleIncludesBrowseResources() throws {
        let root = Self.packageRoot()
        let scratchURL = root.appendingPathComponent("build/bundle-scratch")
        defer { try? FileManager.default.removeItem(at: scratchURL) }
        let build = try Self.run("/usr/bin/env", ["BISMUTH_BUILD_PATH=\(scratchURL.path)", "/bin/bash", "scripts/bundle-macos.sh"], in: root)
        #expect(build.status == 0, "bundle script failed:\n\(build.output)")
        let app = root.appendingPathComponent("build/Bismuth.app")
        defer { try? FileManager.default.removeItem(at: app) }
        // Bundle.module finds the scripts through Bundle.main.resourceURL, which is Contents/Resources in an app.
        let scripts = app.appendingPathComponent("Contents/Resources/Bismuth_BismuthBrowse.bundle/Contents/Resources/Scripts")
        #expect(FileManager.default.fileExists(atPath: scripts.appendingPathComponent("Readability.js").path))
        #expect(FileManager.default.fileExists(atPath: scripts.appendingPathComponent("extract.js").path))
    }
}

/// A release build (an identity) without the Sparkle key stops before building anything.
struct BundleScriptSparkleKeyTests {
    @Test func identityWithoutKeyFails() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["-u", "BISMUTH_SPARKLE_PUBLIC_KEY", "BISMUTH_SIGN_IDENTITY=Fake Identity", "/bin/bash", "scripts/bundle-macos.sh"]
        process.currentDirectoryURL = root
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(process.terminationStatus != 0)
        #expect(output.contains("error: BISMUTH_SPARKLE_PUBLIC_KEY is not set"), "\(output)")
    }
}
