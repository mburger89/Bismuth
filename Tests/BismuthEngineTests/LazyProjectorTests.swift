import BismuthCore
import Foundation
import Testing
@testable import BismuthEngine

@Suite struct LazyProjectorTests {
    /// A GGUF with only a `general.architecture` string (no tensors).
    private static func writeGGUF(architecture: String?, in directory: URL, name: String) throws -> String {
        func le<T: FixedWidthInteger>(_ v: T) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        func str(_ s: String) -> Data { le(UInt64(s.utf8.count)) + Data(s.utf8) }
        var data = Data("GGUF".utf8)
        data.append(le(UInt32(3)))
        data.append(le(UInt64(0)))
        data.append(le(UInt64(architecture == nil ? 0 : 1)))
        if let architecture {
            data.append(str("general.architecture"))
            data.append(le(UInt32(8)))
            data.append(str(architecture))
        }
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return url.path
    }

    private func withDirectory<T>(_ body: (URL) throws -> T) throws -> T {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-proj-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        return try body(directory)
    }

    @Test func headerCheckAcceptsAProjectorAndRejectsTheRest() throws {
        try withDirectory { dir in
            let clip = try Self.writeGGUF(architecture: "clip", in: dir, name: "mmproj.gguf")
            let text = try Self.writeGGUF(architecture: "qwen3", in: dir, name: "model.gguf")
            let none = try Self.writeGGUF(architecture: nil, in: dir, name: "empty.gguf")
            let garbage = dir.appendingPathComponent("garbage.gguf")
            try Data("not a gguf file at all".utf8).write(to: garbage)
            #expect(ProjectorCheck.isProjector(path: clip))
            #expect(!ProjectorCheck.isProjector(path: text))
            #expect(!ProjectorCheck.isProjector(path: none))
            #expect(!ProjectorCheck.isProjector(path: garbage.path))
            #expect(!ProjectorCheck.isProjector(path: dir.appendingPathComponent("missing.gguf").path))
        }
    }

    @Test func lazyLoadRunsOnceAndAFailureIsRemembered() {
        var calls = 0
        let failing = LazyLoad<NSObject> { calls += 1; return nil }
        #expect(!failing.hasFailed)
        #expect(failing.get() == nil)
        #expect(failing.hasFailed)
        #expect(failing.get() == nil)
        #expect(calls == 1)

        var loads = 0
        let working = LazyLoad<NSObject> { loads += 1; return NSObject() }
        let first = working.get()
        #expect(first != nil)
        #expect(working.get() === first)
        #expect(loads == 1)
        #expect(!working.hasFailed)
    }

    @Test func projectorFailureHasItsOwnErrorCode() {
        #expect(EngineErrorCode.projectorLoadFailed == -32004)
        #expect(EngineErrorCode.projectorLoadFailed != -32003)
    }
}
