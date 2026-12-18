import Foundation
import Testing
@testable import BismuthCore

@Suite struct AddedLocationScanTests {
    private let fm = FileManager.default
    private let llama: [String: Any] = ["model_type": "llama", "num_hidden_layers": 4, "num_key_value_heads": 8,
                                        "hidden_size": 4096, "num_attention_heads": 32]

    private func makeTemp() throws -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent("addedscan-\(UUID().uuidString)")
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func catalog(_ roots: ModelRoots = ModelRoots(), in temp: URL) -> ModelCatalog {
        ModelCatalog(roots: roots, cacheFile: temp.appendingPathComponent("cache/catalog.json"))
    }

    /// A GGUF; `template: false` leaves out `tokenizer.chat_template`, `template: nil` removes the architecture too.
    private func writeGGUF(_ url: URL, name: String? = nil, template: Bool = true, padding: Int = 0) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var kv = GGUFFixture.qwenKV()
        if let name { kv[1] = ("general.name", .string(name)) }
        if !template { kv.removeAll { $0.0 == "tokenizer.chat_template" } }
        try GGUFFixture.write(to: url, kv: kv, padding: padding)
    }

    private func link(_ at: URL, to target: URL) throws {
        try fm.createDirectory(at: at.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: at.path, withDestinationPath: target.path)
    }

    private func folder(_ url: URL) -> ModelLocation { ModelLocation(path: url.path, kind: .folder) }
    private func file(_ url: URL) -> ModelLocation { ModelLocation(path: url.path, kind: .file) }

    // MARK: Linked files and folders

    @Test func linkedFileIsMeasuredByItsTarget() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let real = temp.appendingPathComponent("blobs/b1")
        try writeGGUF(real, padding: 5000)
        let lm = temp.appendingPathComponent("lm")
        let linked = lm.appendingPathComponent("pub/repo/a.gguf")
        try link(linked, to: real)
        let entries = catalog(ModelRoots(lmStudio: lm), in: temp).scan()
        let entry = try #require(entries.first)
        #expect(entry.id == "lmStudio:pub/repo/a.gguf")
        #expect(entry.fileURL.lastPathComponent == "a.gguf")
        let size = try #require(fm.attributesOfItem(atPath: real.path)[.size] as? NSNumber).int64Value
        #expect(size > 5000)
        #expect(entry.info?.fileSize == size)
        let date = try #require(real.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        #expect(entry.modifiedAt == date)
    }

    @Test func linkedShardsAreSummedByTheirTargets() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let one = temp.appendingPathComponent("blobs/b1"), two = temp.appendingPathComponent("blobs/b2")
        try writeGGUF(one, padding: 3000)
        try writeGGUF(two, padding: 4000)
        let lm = temp.appendingPathComponent("lm")
        try link(lm.appendingPathComponent("m-00001-of-00002.gguf"), to: one)
        try link(lm.appendingPathComponent("m-00002-of-00002.gguf"), to: two)
        let entry = try #require(catalog(ModelRoots(lmStudio: lm), in: temp).scan().first)
        var total: Int64 = 0
        for url in [one, two] { total += try #require(fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber).int64Value }
        #expect(entry.info?.fileSize == total)
        #expect(entry.unavailableReason == nil)
    }

    @Test func linkedFoldersAreFollowedAndACycleEnds() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let real = temp.appendingPathComponent("elsewhere")
        try writeGGUF(real.appendingPathComponent("deep/a.gguf"))
        let lm = temp.appendingPathComponent("lm")
        try link(lm.appendingPathComponent("linked"), to: real)
        try link(lm.appendingPathComponent("linked/deep/up"), to: lm)  // points at its own ancestor
        try link(lm.appendingPathComponent("self"), to: lm)
        let entries = catalog(ModelRoots(lmStudio: lm), in: temp).scan()
        #expect(entries.map(\.id) == ["lmStudio:linked/deep/a.gguf"])
    }

    @Test func eachRealFolderIsListedOncePerRoot() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm")
        try writeGGUF(lm.appendingPathComponent("real/a.gguf"))
        try link(lm.appendingPathComponent("alias"), to: lm.appendingPathComponent("real"))
        #expect(catalog(ModelRoots(lmStudio: lm), in: temp).scan().count == 1)
    }

    @Test func aLinkNeverClaimsAFolderARealPathReaches() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm")
        try writeGGUF(lm.appendingPathComponent("b/m.gguf"))
        try fm.createDirectory(at: lm.appendingPathComponent("a"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: lm.appendingPathComponent("a/link").path, withDestinationPath: "../b")
        let catalog = catalog(ModelRoots(lmStudio: lm), in: temp)
        #expect(catalog.scan().map(\.id) == ["lmStudio:b/m.gguf"])
        let scan = catalog.scan(added: [folder(lm)])
        #expect(scan.entries.map(\.id) == ["lmStudio:b/m.gguf"])
        // Alone as an added folder, the real path wins too.
        let alone = self.catalog(in: temp).scan(added: [folder(lm)])
        #expect(alone.entries.map(\.id) == ["folder:" + lm.path + "/b/m.gguf"])
    }

    @Test func aLinkToAFolderOutsideTheRootIsStillFollowed() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let outside = temp.appendingPathComponent("outside")
        try writeGGUF(outside.appendingPathComponent("x/m.gguf"))
        let mine = temp.appendingPathComponent("mine")
        try link(mine.appendingPathComponent("a/out"), to: outside)
        let alone = catalog(in: temp).scan(added: [folder(mine)])
        #expect(alone.entries.map(\.id) == ["folder:" + mine.path + "/a/out/x/m.gguf"])
    }

    @Test func danglingLinkIsSkippedAndDoesNotKeepOldEntriesOffline() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm")
        let real = temp.appendingPathComponent("blobs/gone")
        try writeGGUF(real)
        try link(lm.appendingPathComponent("a.gguf"), to: real)
        try writeGGUF(lm.appendingPathComponent("b.gguf"))
        let catalog = catalog(ModelRoots(lmStudio: lm), in: temp)
        #expect(catalog.scan().count == 2)
        try fm.removeItem(at: real)
        try link(lm.appendingPathComponent("folder-link"), to: temp.appendingPathComponent("nowhere"))
        let entries = catalog.scan()
        #expect(entries.map(\.id) == ["lmStudio:b.gguf"])
    }

    @Test func oldCacheInfoOfALinkedFileIsReread() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let real = temp.appendingPathComponent("blobs/b1")
        try writeGGUF(real, name: "Qwen3 Real", padding: 5000)
        let lm = temp.appendingPathComponent("lm")
        let linked = lm.appendingPathComponent("a.gguf")
        try link(linked, to: real)
        let catalog = catalog(ModelRoots(lmStudio: lm), in: temp)
        var entry = try #require(catalog.scan().first)
        // What the previous release wrote: the link's own size and date.
        var values = stat()
        #expect(lstat(linked.path, &values) == 0)
        entry.info?.name = "Qwen3 Stale"
        entry.info?.fileSize = Int64(values.st_size)
        entry.modifiedAt = Date(timeIntervalSince1970: TimeInterval(values.st_mtimespec.tv_sec))
        try JSONEncoder().encode([entry]).write(to: temp.appendingPathComponent("cache/catalog.json"))
        #expect(catalog.scan().first?.info?.name == "Qwen3 Real")
    }

    @Test func unchangedFilesStillUseTheirCachedInfo() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm")
        try writeGGUF(lm.appendingPathComponent("a.gguf"), name: "Qwen3 Real")
        let catalog = catalog(ModelRoots(lmStudio: lm), in: temp)
        var entry = try #require(catalog.scan().first)
        entry.info?.name = "Qwen3 Cached"
        try JSONEncoder().encode([entry]).write(to: temp.appendingPathComponent("cache/catalog.json"))
        #expect(catalog.scan().first?.info?.name == "Qwen3 Cached")
    }

    @Test func scanWithoutAddedEqualsScanWithNone() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm")
        try writeGGUF(lm.appendingPathComponent("a.gguf"))
        let catalog = catalog(ModelRoots(lmStudio: lm), in: temp)
        let result = catalog.scan(added: [])
        #expect(result.entries == catalog.scan())
        #expect(result.locations.isEmpty)
    }

    // MARK: Hugging Face GGUF

    private func writeHFGGUF(_ hub: URL, repo: String, name: String, template: Bool = true, garbage: Bool = false,
                             hash: String = "h1") throws {
        let dir = hub.appendingPathComponent("models--\(repo)")
        let blob = dir.appendingPathComponent("blobs/\(UUID().uuidString)")
        try fm.createDirectory(at: blob.deletingLastPathComponent(), withIntermediateDirectories: true)
        if garbage { try Data("garbage".utf8).write(to: blob) } else { try writeGGUF(blob, template: template, padding: 2000) }
        let snap = dir.appendingPathComponent("snapshots/\(hash)")
        let at = snap.appendingPathComponent(name)
        try fm.createDirectory(at: at.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: at.path, withDestinationPath: blob.path)
        try fm.createDirectory(at: dir.appendingPathComponent("refs"), withIntermediateDirectories: true)
        try Data(hash.utf8).write(to: dir.appendingPathComponent("refs/main"))
    }

    @Test func huggingFaceListsChatGGUFsOnly() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let hub = temp.appendingPathComponent("hub")
        try writeHFGGUF(hub, repo: "org--chat", name: "sub/Chat-Q4_K_M.gguf")
        try writeHFGGUF(hub, repo: "org--video", name: "Video-Q4.gguf", template: false)
        try writeHFGGUF(hub, repo: "org--junk", name: "Junk.gguf", garbage: true)
        // A projector beside a chat model, and a second chat file in another repo with a projector.
        let chatSnap = hub.appendingPathComponent("models--org--chat/snapshots/h1")
        let projBlob = hub.appendingPathComponent("models--org--chat/blobs/proj")
        try writeGGUF(projBlob, template: false)
        try fm.createSymbolicLink(atPath: chatSnap.appendingPathComponent("sub/mmproj-F16.gguf").path, withDestinationPath: projBlob.path)
        try MLXFixture.writeHFRepo(root: hub, org: "mlx", repo: "m", snapshots: ["s"], main: "s", config: llama)
        let entries = catalog(ModelRoots(huggingFace: hub), in: temp).scan()
        #expect(entries.map(\.id).sorted() == ["hf:mlx/m", "hf:org/chat/sub/Chat-Q4_K_M.gguf"])
        let gguf = try #require(entries.first { $0.format == .gguf })
        #expect(gguf.source == .huggingFace)
        #expect(gguf.displayName == "Qwen3 Test")
        #expect(gguf.fileURL.path.contains("/snapshots/h1/sub/"))
        #expect(gguf.projectorURL?.lastPathComponent == "mmproj-F16.gguf")
        #expect((gguf.info?.fileSize ?? 0) > 2000)
        #expect(entries.first { $0.format == .mlx }?.id == "hf:mlx/m")
    }

    // MARK: Added places

    @Test func addedFolderListsChatModelsAndCountsTheRest() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let dir = temp.appendingPathComponent("mine")
        try writeGGUF(dir.appendingPathComponent("a/chat.gguf"))
        try writeGGUF(dir.appendingPathComponent("a/video.gguf"), template: false)
        try Data("garbage".utf8).write(to: dir.appendingPathComponent("bad.gguf"))
        try writeGGUF(dir.appendingPathComponent("a/mmproj-x.gguf"), template: false)
        let scan = catalog(in: temp).scan(added: [folder(dir)])
        #expect(scan.entries.map(\.id) == ["folder:" + dir.path + "/a/chat.gguf"])
        #expect(scan.entries[0].source == .folder)
        #expect(scan.locations[dir.path] == .found(models: 1, leftOut: 2))
    }

    @Test func addedFileIsListedWithoutAChatTemplate() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let url = temp.appendingPathComponent("x/plain.gguf")
        try writeGGUF(url, template: false)
        let scan = catalog(in: temp).scan(added: [file(url)])
        #expect(scan.entries.map(\.id) == ["folder:" + url.path])
        #expect(scan.locations[url.path] == .found(models: 1, leftOut: 0))
    }

    @Test func addedLinkedFileKeepsItsPathAndTargetSize() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let real = temp.appendingPathComponent("blobs/b")
        try writeGGUF(real, padding: 4000)
        let linked = temp.appendingPathComponent("l/model.gguf")
        try link(linked, to: real)
        let scan = catalog(in: temp).scan(added: [file(linked)])
        let entry = try #require(scan.entries.first)
        #expect(entry.id == "folder:" + linked.path)
        #expect((entry.info?.fileSize ?? 0) > 4000)
    }

    @Test func addedMLXFolderThatIsTheModelItself() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let dir = temp.appendingPathComponent("mlx-model")
        try MLXFixture.writeFolder(dir, config: llama)
        let scan = catalog(in: temp).scan(added: [folder(dir)])
        #expect(scan.entries.map(\.id) == ["folder:" + dir.path])
        #expect(scan.entries[0].format == .mlx)
        #expect(scan.locations[dir.path] == .found(models: 1, leftOut: 0))
    }

    @Test func addedFolderWithACycleEnds() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let dir = temp.appendingPathComponent("mine")
        try writeGGUF(dir.appendingPathComponent("a.gguf"))
        try link(dir.appendingPathComponent("up"), to: temp)
        let scan = catalog(in: temp).scan(added: [folder(dir)])
        #expect(scan.entries.count == 1)
    }

    @Test func problemsSaySpecificThings() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let unsupported = temp.appendingPathComponent("unsupported")
        try MLXFixture.writeFolder(unsupported, config: ["model_type": "future_arch", "num_hidden_layers": 4])
        let empty = temp.appendingPathComponent("empty")
        try fm.createDirectory(at: empty, withIntermediateDirectories: true)
        let one = temp.appendingPathComponent("one")
        try writeGGUF(one.appendingPathComponent("v.gguf"), template: false)
        let two = temp.appendingPathComponent("two")
        try writeGGUF(two.appendingPathComponent("v.gguf"), template: false)
        try writeGGUF(two.appendingPathComponent("w.gguf"), template: false)
        let badFile = temp.appendingPathComponent("bad.gguf")
        try Data("garbage".utf8).write(to: badFile)
        let locked = temp.appendingPathComponent("locked")
        try fm.createDirectory(at: locked, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        let gone = temp.appendingPathComponent("gone")
        let scan = catalog(in: temp).scan(added: [folder(unsupported), folder(empty), folder(one), folder(two),
                                                  file(badFile), folder(locked), folder(gone)])
        #expect(scan.entries.isEmpty)
        #expect(scan.locations[unsupported.path] == .problem("This MLX model type isn\u{2019}t supported yet: future_arch."))
        #expect(scan.locations[empty.path] == .problem("No models in this folder."))
        #expect(scan.locations[one.path]
                == .problem("No chat models in this folder. 1 other GGUF file left out; add one directly to use it."))
        #expect(scan.locations[two.path]
                == .problem("No chat models in this folder. 2 other GGUF files left out; add one directly to use it."))
        #expect(scan.locations[badFile.path] == .problem("Bismuth can\u{2019}t read this file as a GGUF model."))
        #expect(scan.locations[locked.path] == .problem("Bismuth couldn\u{2019}t read this folder."))
        #expect(scan.locations[gone.path] == .missing)
    }

    @Test func aFolderThatContainsABuiltInPlaceListsNoModelTwice() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let outer = temp.appendingPathComponent("outer")
        let lm = outer.appendingPathComponent("lm")
        try writeGGUF(lm.appendingPathComponent("a.gguf"), name: "Alpha")
        try writeGGUF(outer.appendingPathComponent("b.gguf"), name: "Beta")
        let catalog = catalog(ModelRoots(lmStudio: lm), in: temp)
        let scan = catalog.scan(added: [folder(outer)])
        #expect(scan.entries.map(\.id).sorted() == ["folder:" + outer.path + "/b.gguf", "lmStudio:a.gguf"])
        #expect(scan.locations[outer.path] == .found(models: 2, leftOut: 0))
        // An added folder inside a built-in place, and a file in it.
        let inside = lm.appendingPathComponent("sub")
        try writeGGUF(inside.appendingPathComponent("c.gguf"))
        let scan2 = catalog.scan(added: [folder(inside), file(inside.appendingPathComponent("c.gguf"))])
        #expect(scan2.entries.filter { $0.source == .folder }.isEmpty)
        #expect(scan2.locations[inside.path] == .found(models: 1, leftOut: 0))
    }

    @Test func twoAddedPlacesListAFileOnce() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let dir = temp.appendingPathComponent("mine")
        try writeGGUF(dir.appendingPathComponent("a.gguf"))
        let scan = catalog(in: temp).scan(added: [folder(dir), file(dir.appendingPathComponent("a.gguf"))])
        #expect(scan.entries.count == 1)
        #expect(scan.locations.count == 2)
        #expect(scan.locations[dir.appendingPathComponent("a.gguf").path] == .found(models: 1, leftOut: 0))
    }

    @Test func aRealHuggingFaceFileAddedDirectlyIsDroppedWhenListed() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let hub = temp.appendingPathComponent("hub")
        try writeHFGGUF(hub, repo: "org--chat", name: "Chat-Q4.gguf")
        try writeHFGGUF(hub, repo: "org--video", name: "Video.gguf", template: false)
        let chat = hub.appendingPathComponent("models--org--chat/snapshots/h1/Chat-Q4.gguf")
        let video = hub.appendingPathComponent("models--org--video/snapshots/h1/Video.gguf")
        let scan = catalog(ModelRoots(huggingFace: hub), in: temp).scan(added: [file(chat), file(video)])
        #expect(scan.locations[chat.path] == .found(models: 1, leftOut: 0))
        #expect(scan.locations[video.path] == .found(models: 1, leftOut: 0))
        #expect(scan.entries.map(\.id).sorted() == ["folder:" + video.path, "hf:org/chat/Chat-Q4.gguf"])
    }

    @Test func missingPlaceKeepsItsModelsOfflineAndRemovedPlaceDropsThem() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let dir = temp.appendingPathComponent("drive/models")
        let single = temp.appendingPathComponent("drive/single.gguf")
        try writeGGUF(dir.appendingPathComponent("a.gguf"))
        try writeGGUF(single)
        let catalog = catalog(in: temp)
        let places = [folder(dir), file(single)]
        #expect(catalog.scan(added: places).entries.count == 2)
        try fm.removeItem(at: temp.appendingPathComponent("drive"))
        let gone = catalog.scan(added: places)
        #expect(gone.entries.count == 2)
        #expect(gone.entries.allSatisfy { $0.isOffline })
        #expect(gone.locations[dir.path] == .missing)
        #expect(gone.locations[single.path] == .missing)
        // Back again: online.
        try writeGGUF(dir.appendingPathComponent("a.gguf"))
        try writeGGUF(single)
        #expect(catalog.scan(added: places).entries.allSatisfy { !$0.isOffline })
        // Forgotten: gone, also while offline.
        try fm.removeItem(at: temp.appendingPathComponent("drive"))
        #expect(catalog.scan(added: [file(single)]).entries.map(\.id) == ["folder:" + single.path])
        #expect(catalog.scan(added: []).entries.isEmpty)
    }

    @Test func aFailedPlaceKeepsItsModelsOffline() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let dir = temp.appendingPathComponent("mine")
        try writeGGUF(dir.appendingPathComponent("a.gguf"))
        let catalog = catalog(in: temp)
        #expect(catalog.scan(added: [folder(dir)]).entries.count == 1)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: dir.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        let scan = catalog.scan(added: [folder(dir)])
        #expect(scan.entries.count == 1)
        #expect(scan.entries[0].isOffline)
    }

    @Test func extraFoldersStillListEveryGGUF() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let dir = temp.appendingPathComponent("extra")
        try writeGGUF(dir.appendingPathComponent("a.gguf"), template: false)
        let entries = catalog(ModelRoots(extraFolders: [dir]), in: temp).scan()
        #expect(entries.count == 1)
    }

    @Test func unsupportedModelTypeNeedsWeights() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let dir = temp.appendingPathComponent("m")
        try MLXFixture.writeFolder(dir, config: ["model_type": "future_arch"], weights: [:])
        #expect(MLXFolder.unsupportedModelType(dir) == nil)
        try MLXFixture.writeFolder(dir, config: ["model_type": "future_arch"])
        #expect(MLXFolder.unsupportedModelType(dir) == "future_arch")
        try MLXFixture.writeFolder(dir, config: llama)
        #expect(MLXFolder.unsupportedModelType(dir) == nil)
    }

    // MARK: Links that would pull in the disk, stale offline rows, deleted models

    @Test func theBroadFolderRule() {
        func broad(_ target: String, root: String = "/Volumes/drive/models") -> Bool {
            ModelCatalog.isTooBroadToFollow(realTarget: target, realRoot: root, home: "/Users/me")
        }
        for target in ["/", "/Users", "/Volumes", "/Users/me", "/Users/me/Desktop", "/Users/me/Documents", "/Users/me/Downloads",
                       "/Users/me/Library", "/Users/me/Movies", "/Users/me/Music", "/Users/me/Pictures", "/Volumes/drive"] {
            #expect(broad(target), "\(target)")
        }
        for target in ["/Users/me/Documents/Models", "/Users/me/models", "/Users/you", "/Volumes/other", "/Volumes/drive/models2",
                       "/Volumes/drive/models/sub", "/opt/models"] {
            #expect(!broad(target), "\(target)")
        }
        #expect(broad("/Users/me/proj", root: "/Users/me/proj/models"))
    }

    @Test func linksToBroadFoldersAreSkippedButDeeperAndExternalOnesAreFollowed() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let home = temp.appendingPathComponent("home")
        try writeGGUF(home.appendingPathComponent("top.gguf"))
        try writeGGUF(home.appendingPathComponent("Documents/doc.gguf"))
        try writeGGUF(home.appendingPathComponent("Documents/Models/deep.gguf"))
        let drive = temp.appendingPathComponent("drive")
        try writeGGUF(drive.appendingPathComponent("ext.gguf"))
        let mine = home.appendingPathComponent("proj/models")
        try writeGGUF(mine.appendingPathComponent("own.gguf"))
        try link(mine.appendingPathComponent("home"), to: home)
        try link(mine.appendingPathComponent("docs"), to: home.appendingPathComponent("Documents"))
        try link(mine.appendingPathComponent("parent"), to: home.appendingPathComponent("proj"))
        try link(mine.appendingPathComponent("deep"), to: home.appendingPathComponent("Documents/Models"))
        try link(mine.appendingPathComponent("drive"), to: drive)
        let catalog = ModelCatalog(roots: ModelRoots(), cacheFile: temp.appendingPathComponent("cache/c.json"), home: home)
        let scan = catalog.scan(added: [folder(mine)])
        let names = scan.entries.map { $0.fileURL.lastPathComponent }.sorted()
        #expect(names == ["deep.gguf", "ext.gguf", "own.gguf"])
        #expect(scan.locations[mine.path] == .found(models: 3, leftOut: 0))
        // The same rule holds for a built-in root.
        let lm = ModelCatalog(roots: ModelRoots(lmStudio: mine), cacheFile: temp.appendingPathComponent("cache/d.json"), home: home)
        #expect(lm.scan().map { $0.fileURL.lastPathComponent }.sorted() == ["deep.gguf", "ext.gguf", "own.gguf"])
    }

    @Test func aSkippedLinkDoesNotMarkThePlaceFailed() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let home = temp.appendingPathComponent("home")
        let mine = home.appendingPathComponent("models")
        try writeGGUF(mine.appendingPathComponent("a.gguf"))
        try link(mine.appendingPathComponent("home"), to: home)
        let catalog = ModelCatalog(roots: ModelRoots(), cacheFile: temp.appendingPathComponent("cache/c.json"), home: home)
        #expect(catalog.scan(added: [folder(mine)]).entries.count == 1)
        try fm.removeItem(at: mine.appendingPathComponent("a.gguf"))
        #expect(catalog.scan(added: [folder(mine)]).entries.isEmpty)
    }

    @Test func anOldOfflineRowIsNotKeptBesideItsOnlineCopy() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let base = ModelCatalog.realURL(temp)
        let drive = base.appendingPathComponent("drive/models")
        try writeGGUF(drive.appendingPathComponent("a.gguf"))
        let lmLink = base.appendingPathComponent("lm")
        try link(lmLink, to: drive)
        let catalog = catalog(ModelRoots(lmStudio: lmLink), in: base)
        let first = catalog.scan(added: [folder(drive)])
        #expect(first.entries.map(\.id) == ["lmStudio:a.gguf"])
        // The cached row now holds the resolved path. The link goes away.
        try fm.removeItem(at: lmLink)
        let second = catalog.scan(added: [folder(drive)])
        #expect(second.entries.map(\.id) == ["folder:" + drive.path + "/a.gguf"])
        #expect(second.entries.allSatisfy { !$0.isOffline })
    }

    @Test func deletedModelsGoFromAPlaceWithAnUnreadableSubfolder() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let lm = temp.appendingPathComponent("lm")
        let mine = temp.appendingPathComponent("mine")
        for root in [lm, mine] {
            try writeGGUF(root.appendingPathComponent("a.gguf"))
            try writeGGUF(root.appendingPathComponent("gone/b.gguf"))
            try writeGGUF(root.appendingPathComponent("locked/c.gguf"))
        }
        let catalog = catalog(ModelRoots(lmStudio: lm), in: temp)
        #expect(catalog.scan(added: [folder(mine)]).entries.count == 6)
        for root in [lm, mine] { try fm.removeItem(at: root.appendingPathComponent("gone")) }
        let locked = [lm, mine].map { $0.appendingPathComponent("locked") }
        for url in locked { try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path) }
        defer { for url in locked { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path) } }
        let scan = catalog.scan(added: [folder(mine)])
        let names = scan.entries.map { "\($0.fileURL.lastPathComponent)\($0.isOffline ? ":offline" : "")" }.sorted()
        #expect(names == ["a.gguf", "a.gguf", "c.gguf:offline", "c.gguf:offline"])
    }

    @Test func deletedHuggingFaceModelsGoWhileAnUnreadableSnapshotKeepsItsOwn() throws {
        let temp = try makeTemp()
        defer { try? fm.removeItem(at: temp) }
        let hub = temp.appendingPathComponent("hub")
        try writeHFGGUF(hub, repo: "org--keep", name: "Keep.gguf")
        try writeHFGGUF(hub, repo: "org--gone", name: "Gone.gguf")
        try writeHFGGUF(hub, repo: "org--locked", name: "Locked.gguf")
        let catalog = catalog(ModelRoots(huggingFace: hub), in: temp)
        #expect(catalog.scan().count == 3)
        try fm.removeItem(at: hub.appendingPathComponent("models--org--gone"))
        let locked = hub.appendingPathComponent("models--org--locked/snapshots/h1")
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        let entries = catalog.scan()
        #expect(entries.map(\.id).sorted() == ["hf:org/keep/Keep.gguf", "hf:org/locked/Locked.gguf"])
        #expect(entries.first { $0.id.contains("locked") }?.isOffline == true)
    }
}
