import Foundation
import Testing
@testable import BismuthCore

@Suite struct ModelLocationStoreTests {
    private let fm = FileManager.default

    private func makeTemp() throws -> URL {
        let url = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("locstore-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func touch(_ url: URL) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url)
    }

    private func problem(_ result: Result<ModelLocation, ModelLocationProblem>) -> String? {
        if case .failure(let p) = result { return p.message }
        return nil
    }

    // MARK: store

    @Test func savesAndLoadsInOrder() async throws {
        let temp = try makeTemp(); defer { try? fm.removeItem(at: temp) }
        let file = temp.appendingPathComponent("data/model-locations.json")
        let list = [ModelLocation(path: "/b/m.gguf", kind: .file), ModelLocation(path: "/a", kind: .folder)]
        try await ModelLocationStore(file: file).save(list)
        #expect(await ModelLocationStore(file: file).load() == list)
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.contains("\"locations\"") && text.contains("\"kind\":\"file\""))
    }

    @Test func noFileIsEmpty() async throws {
        let temp = try makeTemp(); defer { try? fm.removeItem(at: temp) }
        #expect(await ModelLocationStore(file: temp.appendingPathComponent("none.json")).load().isEmpty)
    }

    @Test func damagedFileIsSetAsideAndNeverOverwritten() async throws {
        let temp = try makeTemp(); defer { try? fm.removeItem(at: temp) }
        let file = temp.appendingPathComponent("model-locations.json")
        try Data("{ not json".utf8).write(to: file)
        let store = ModelLocationStore(file: file)
        #expect(await store.load().isEmpty)
        let aside = try fm.contentsOfDirectory(atPath: temp.path).filter { $0.hasPrefix("model-locations.json.corrupt-") }
        #expect(aside.count == 1)
        #expect(try String(contentsOf: temp.appendingPathComponent(aside[0]), encoding: .utf8) == "{ not json")
        try await store.save([ModelLocation(path: "/x", kind: .folder)])
        #expect(await ModelLocationStore(file: file).load().count == 1)
    }

    @Test func newerBuildFileIsSetAside() async throws {
        let temp = try makeTemp(); defer { try? fm.removeItem(at: temp) }
        let file = temp.appendingPathComponent("model-locations.json")
        let newer = #"{"locations":[{"path":"/a","kind":"bundle"}]}"#
        try Data(newer.utf8).write(to: file)
        #expect(await ModelLocationStore(file: file).load().isEmpty)
        let aside = try fm.contentsOfDirectory(atPath: temp.path).filter { $0.contains(".corrupt-") }
        #expect(aside.count == 1)
        #expect(try String(contentsOf: temp.appendingPathComponent(aside[0]), encoding: .utf8) == newer)
        let extra = #"{"locations":[{"path":"/a","kind":"file","tag":1}],"version":2}"#
        let file2 = temp.appendingPathComponent("second/model-locations.json")
        try fm.createDirectory(at: file2.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(extra.utf8).write(to: file2)
        #expect(await ModelLocationStore(file: file2).load().isEmpty)
    }

    @Test func unsetAsideableFileBlocksWrites() async throws {
        let temp = try makeTemp(); defer { try? fm.removeItem(at: temp); chmod(temp.path, 0o755) }
        let file = temp.appendingPathComponent("model-locations.json")
        try Data("garbage".utf8).write(to: file)
        chmod(temp.path, 0o555)   // the rename fails
        let store = ModelLocationStore(file: file)
        #expect(await store.load().isEmpty)
        await #expect(throws: ModelLocationStore.StoreError.self) { try await store.save([ModelLocation(path: "/x", kind: .file)]) }
        chmod(temp.path, 0o755)
        #expect(try String(contentsOf: file, encoding: .utf8) == "garbage")
    }

    // MARK: check

    @Test func acceptsFileAndFolder() throws {
        let temp = try makeTemp(); defer { try? fm.removeItem(at: temp) }
        try touch(temp.appendingPathComponent("a/m.gguf"))
        let file = ModelLocationStore.check(temp.appendingPathComponent("a/m.gguf"), existing: [], home: temp)
        #expect((try? file.get()) == ModelLocation(path: temp.appendingPathComponent("a/m.gguf").path, kind: .file))
        let folder = ModelLocationStore.check(temp.appendingPathComponent("a"), existing: [], home: temp)
        #expect((try? folder.get())?.kind == .folder)
    }

    @Test func refusesProjectorAndNonGGUF() throws {
        let temp = try makeTemp(); defer { try? fm.removeItem(at: temp) }
        try touch(temp.appendingPathComponent("mmproj-F16.gguf"))
        try touch(temp.appendingPathComponent("notes.txt"))
        #expect(problem(ModelLocationStore.check(temp.appendingPathComponent("mmproj-F16.gguf"), existing: [], home: temp))
            == "\u{201C}mmproj-F16.gguf\u{201D} only adds image support to another model. Add the model file it belongs to.")
        #expect(problem(ModelLocationStore.check(temp.appendingPathComponent("notes.txt"), existing: [], home: temp))
            == "\u{201C}notes.txt\u{201D} isn\u{2019}t a GGUF file. For an MLX model, add its folder.")
    }

    @Test func refusesTooBroadFolders() throws {
        let temp = try makeTemp(); defer { try? fm.removeItem(at: temp) }
        let broad = "is too broad to search. Choose the folder your models are in."
        #expect(problem(ModelLocationStore.check(URL(fileURLWithPath: "/"), existing: [], home: temp)) == "\u{201C}/\u{201D} \(broad)")
        #expect(problem(ModelLocationStore.check(URL(fileURLWithPath: "/Users"), existing: [], home: temp)) == "\u{201C}Users\u{201D} \(broad)")
        #expect(problem(ModelLocationStore.check(URL(fileURLWithPath: "/Volumes"), existing: [], home: temp)) == "\u{201C}Volumes\u{201D} \(broad)")
        #expect(problem(ModelLocationStore.check(temp, existing: [], home: temp)) == "\u{201C}\(temp.lastPathComponent)\u{201D} \(broad)")
        // Through a link too.
        let link = temp.deletingLastPathComponent().appendingPathComponent("homelink-\(UUID().uuidString)")
        try fm.createSymbolicLink(at: link, withDestinationURL: temp)
        defer { try? fm.removeItem(at: link) }
        #expect(problem(ModelLocationStore.check(link, existing: [], home: temp))?.hasSuffix(broad) == true)
    }

    @Test func refusesAlreadyAddedByRealPath() throws {
        let temp = try makeTemp(); defer { try? fm.removeItem(at: temp) }
        try touch(temp.appendingPathComponent("a/m.gguf"))
        let existing = [ModelLocation(path: temp.appendingPathComponent("a/m.gguf").path, kind: .file)]
        let link = temp.appendingPathComponent("link.gguf")
        try fm.createSymbolicLink(at: link, withDestinationURL: temp.appendingPathComponent("a/m.gguf"))
        #expect(problem(ModelLocationStore.check(link, existing: existing, home: temp)) == "\u{201C}link.gguf\u{201D} is already added.")
        #expect(problem(ModelLocationStore.check(temp.appendingPathComponent("a/m.gguf"), existing: existing, home: temp))
            == "\u{201C}m.gguf\u{201D} is already added.")
    }

    @Test func refusesMissing() throws {
        let temp = try makeTemp(); defer { try? fm.removeItem(at: temp) }
        #expect(problem(ModelLocationStore.check(temp.appendingPathComponent("gone.gguf"), existing: [], home: temp))
            == "\u{201C}gone.gguf\u{201D} isn\u{2019}t there any more.")
    }

    @Test func aPartOfASplitModelBecomesTheFirstPart() throws {
        let temp = try makeTemp(); defer { try? fm.removeItem(at: temp) }
        for n in 1...3 { try touch(temp.appendingPathComponent("big-0000\(n)-of-00003.gguf")) }
        let result = ModelLocationStore.check(temp.appendingPathComponent("big-00002-of-00003.gguf"), existing: [], home: temp)
        #expect((try? result.get())?.path == temp.appendingPathComponent("big-00001-of-00003.gguf").path)
        // Already added through the first part.
        let existing = [ModelLocation(path: temp.appendingPathComponent("big-00001-of-00003.gguf").path, kind: .file)]
        #expect(problem(ModelLocationStore.check(temp.appendingPathComponent("big-00003-of-00003.gguf"), existing: existing, home: temp))
            == "\u{201C}big-00003-of-00003.gguf\u{201D} is already added.")
    }

    @Test func aSplitModelWithoutItsFirstPartIsRefused() throws {
        let temp = try makeTemp(); defer { try? fm.removeItem(at: temp) }
        try touch(temp.appendingPathComponent("big-00002-of-00003.gguf"))
        #expect(problem(ModelLocationStore.check(temp.appendingPathComponent("big-00002-of-00003.gguf"), existing: [], home: temp))
            == "The first part of \u{201C}big-00002-of-00003.gguf\u{201D} is missing.")
    }
}
