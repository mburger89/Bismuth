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

    @Test func bundleHasHelperAndFramework() throws {
        let root = Self.packageRoot()
        // `swift test` holds the lock on .build, so the nested release build uses its own scratch path (inside build/).
        let scratchURL = root.appendingPathComponent("build/bundle-scratch")
        let scratch = scratchURL.path
        defer { try? FileManager.default.removeItem(at: scratchURL) }
        let build = try Self.run("/usr/bin/env", ["BISMUTH_BUILD_PATH=\(scratch)", "/bin/bash", "scripts/bundle-macos.sh"], in: root)
        #expect(build.status == 0, "bundle script failed:\n\(build.output)")

        let app = root.appendingPathComponent("build/Bismuth.app")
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

        let verify = try Self.run("/usr/bin/codesign", ["--verify", "--strict", app.path], in: root)
        #expect(verify.status == 0, "codesign: \(verify.output)")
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
