import BismuthCore
import Foundation
import Testing
@testable import BismuthEngine

struct DFlashWireTests {
    @Test func loadParamsCarryTheDrafter() throws {
        let params = LoadParams(path: "model", contextLength: 8192, kvCache: .f16, gpuLayers: -1, dflash: DFlashParams(path: "draft"))
        let back = try JSONDecoder().decode(LoadParams.self, from: JSONEncoder().encode(params))
        #expect(back == params)
    }

    /// An older app sends no `dflash`, and an app that asks for none sends the same bytes as before.
    @Test func loadParamsWithoutTheDrafter() throws {
        let old = Data(#"{"path":"model","contextLength":8192,"kvCache":"f16","gpuLayers":-1}"#.utf8)
        #expect(try JSONDecoder().decode(LoadParams.self, from: old).dflash == nil)
        let sent = try JSONEncoder().encode(LoadParams(path: "model", contextLength: 8192, kvCache: .f16, gpuLayers: -1))
        #expect(!String(decoding: sent, as: UTF8.self).contains("dflash"))
    }

    @Test func loadResultSaysWhichDrafterRuns() throws {
        let result = LoadResult(loadMilliseconds: 1, contextLength: 8192, chatTemplateFallback: false, mtpActive: false,
                                dflashActive: false, dflashFailure: "why")
        let back = try JSONDecoder().decode(LoadResult.self, from: JSONEncoder().encode(result))
        #expect(back.dflashActive == false)
        #expect(back.dflashFailure == "why")
    }

    /// An older engine says nothing about it.
    @Test func loadResultOfAnOlderEngine() throws {
        let old = Data(#"{"loadMilliseconds":1,"contextLength":8192,"chatTemplateFallback":false}"#.utf8)
        let result = try JSONDecoder().decode(LoadResult.self, from: old)
        #expect(result.dflashActive == nil)
        #expect(result.dflashFailure == nil)
    }
}

/// Which drafter a load ends up with, and what is loaded on the way. A "model" is the call that loaded it.
struct DFlashLoadTests {
    private struct Failed: Error, CustomStringConvertible {
        var description: String
    }

    private struct Loaded {
        var calls: [String] = []
        var made: [String] = []
        var outcome = ""
        var failure: String?
    }

    /// `failing` loads throw; `refused` is why a DFlash drafter does not start once its model is loaded.
    private func load(mtp: MTPParams?, dflash: String?, failing: Set<String> = [], refused: String? = nil) -> Loaded {
        var loaded = Loaded()
        do {
            let result = try EngineState.loadDrafting(path: "model", mtp: mtp, dflash: dflash, load: { path, loadMTP in
                let call = loadMTP ? "\(path)+mtp" : path
                loaded.calls.append(call)
                if failing.contains(call) { throw Failed(description: "no \(call)") }
                return call
            }, make: { model, setup in
                let name = switch setup {
                case .none: "plain"
                case .mtp(let file): "mtp(\(file ?? "built in"))"
                case .dflash(let draft): "dflash(\(draft))"
                }
                loaded.made.append("\(model) \(name)")
                if case .dflash = setup, let refused { return ("plain", refused) }
                return (name, nil)
            })
            loaded.outcome = "\(result.model) \(result.generation)"
            loaded.failure = result.dflashFailure
        } catch {
            loaded.outcome = "threw \(error)"
        }
        return loaded
    }

    @Test func dflashStartsBesideTheModelWithoutItsMTPLayer() {
        let loaded = load(mtp: MTPParams(), dflash: "draft")
        #expect(loaded.calls == ["draft", "model"])
        #expect(loaded.outcome == "model dflash(draft)")
        #expect(loaded.failure == nil)
    }

    @Test func drafterFileThatDoesNotLoadFallsBackToMTP() {
        let loaded = load(mtp: MTPParams(), dflash: "draft", failing: ["draft"])
        #expect(loaded.calls == ["draft", "model+mtp"])
        #expect(loaded.outcome == "model+mtp mtp(built in)")
        #expect(loaded.failure == "no draft")
    }

    /// The model was loaded without its MTP layer, so it is loaded again.
    @Test func drafterThatDoesNotStartFallsBackToMTP() {
        let loaded = load(mtp: MTPParams(), dflash: "draft", refused: "does not fit")
        #expect(loaded.calls == ["draft", "model", "model+mtp"])
        #expect(loaded.made == ["model dflash(draft)", "model+mtp mtp(built in)"])
        #expect(loaded.outcome == "model+mtp mtp(built in)")
        #expect(loaded.failure == "does not fit")
    }

    @Test func drafterThatDoesNotStartWithoutMTPKeepsTheLoadedModel() {
        let loaded = load(mtp: nil, dflash: "draft", refused: "does not fit")
        #expect(loaded.calls == ["draft", "model"])
        #expect(loaded.made == ["model dflash(draft)"])
        #expect(loaded.outcome == "model plain")
        #expect(loaded.failure == "does not fit")
    }

    @Test func withoutDFlashNothingChanges() {
        #expect(load(mtp: nil, dflash: nil).outcome == "model plain")
        let file = load(mtp: MTPParams(path: "file"), dflash: nil)
        #expect(file.calls == ["file+mtp", "model"])
        #expect(file.outcome == "model mtp(file+mtp)")
        #expect(file.failure == nil)
    }

    @Test func modelThatDoesNotLoadFailsTheLoad() {
        let loaded = load(mtp: MTPParams(), dflash: "draft", failing: ["model", "model+mtp"])
        #expect(loaded.outcome == "threw no model")
    }

    /// A model that lives as long as something holds it, as a loaded one does.
    private final class Model {
        let call: String
        init(_ call: String) { self.call = call }
    }

    private struct Held {
        weak var model: Model?
    }

    private enum Step { case modelBesideTheDrafter, context, refused }

    /// A first attempt with the drafter that throws at `step`, as when both together don't fit; `retryFails` breaks the
    /// attempt without it too. `held` is what of the first attempt still lives as the second one loads its first model.
    private func loadTwice(_ step: Step, mtp: MTPParams?, retryFails: Bool = false)
        -> (calls: [String], outcome: String, failure: String?, held: [String]) {
        var calls: [String] = [], first: [Held] = [], held: [String] = []
        var threw = false
        do {
            let result = try EngineState.loadDrafting(path: "model", mtp: mtp, dflash: "draft", load: { path, loadMTP in
                let call = loadMTP ? "\(path)+mtp" : path
                calls.append(call)
                if step == .modelBesideTheDrafter, call == "model", !threw {
                    threw = true
                    throw Failed(description: "no room beside the drafter")
                }
                if threw {
                    held += first.compactMap(\.model?.call)
                    first = []
                    if retryFails { throw Failed(description: "no room at all") }
                }
                let model = Model(call)
                if !threw { first.append(Held(model: model)) }
                return model
            }, make: { _, setup -> (String, String?) in
                if case .dflash = setup {
                    threw = true
                    if step == .refused { return ("plain", "refused") }
                    throw Failed(description: "no context beside the drafter")
                }
                if case .mtp = setup { return ("mtp", nil) }
                return ("plain", nil)
            })
            return (calls, "\(result.model.call) \(result.generation)", result.dflashFailure, held)
        } catch {
            return (calls, "threw \(error)", nil, held)
        }
    }

    @Test func modelThatDoesNotLoadBesideTheDrafterIsLoadedWithMTP() {
        let loaded = loadTwice(.modelBesideTheDrafter, mtp: MTPParams())
        #expect(loaded.calls == ["draft", "model", "model+mtp"])
        #expect(loaded.outcome == "model+mtp mtp")
        #expect(loaded.failure == "no room beside the drafter")
        #expect(loaded.held == [])
    }

    @Test func contextThatIsNotMadeBesideTheDrafterIsMadeWithMTP() {
        let loaded = loadTwice(.context, mtp: MTPParams())
        #expect(loaded.calls == ["draft", "model", "model+mtp"])
        #expect(loaded.outcome == "model+mtp mtp")
        #expect(loaded.failure == "no context beside the drafter")
        #expect(loaded.held == [])
    }

    @Test func nothingOfARefusedDrafterIsHeldWhileMTPLoads() {
        #expect(loadTwice(.refused, mtp: MTPParams()).held == [])
    }

    @Test func withoutMTPTheModelIsLoadedAloneAfterAFailedAttempt() {
        let loaded = loadTwice(.context, mtp: nil)
        #expect(loaded.calls == ["draft", "model", "model"])
        #expect(loaded.outcome == "model plain")
        #expect(loaded.failure == "no context beside the drafter")
        #expect(loaded.held == [])
    }

    @Test func whenTheSecondAttemptFailsTooItsErrorIsTheLoads() {
        #expect(loadTwice(.modelBesideTheDrafter, mtp: MTPParams(), retryFails: true).outcome == "threw no room at all")
        #expect(loadTwice(.context, mtp: nil, retryFails: true).outcome == "threw no room at all")
    }

    @Test func environmentTurnsDFlashOff() {
        let asked = DFlashParams(path: "draft")
        #expect(EngineState.dflashRequest(asked, environment: [:]).params == asked)
        #expect(EngineState.dflashRequest(asked, environment: ["BISMUTH_ENGINE_MTP": "3"]).params == asked)
        let off = EngineState.dflashRequest(asked, environment: ["BISMUTH_ENGINE_MTP": "0"])
        #expect(off.params == nil && off.reason != nil)
        #expect(EngineState.dflashRequest(nil, environment: ["BISMUTH_ENGINE_MTP": "0"]).reason == nil)
    }
}

struct DFlashDrafterRuleTests {
    @Test func sevenGuessesUnlessFixed() {
        #expect(DFlashDrafter.guesses(environment: [:]) == 7)
        #expect(DFlashDrafter.guesses(environment: ["BISMUTH_ENGINE_MTP": "3"]) == 3)
        #expect(DFlashDrafter.guesses(environment: ["BISMUTH_ENGINE_MTP": "12"]) == 7)
    }

    /// A round stops short of the reply limit and of the context.
    @Test func limitsStillHold() {
        #expect(DraftRound.allowed(planned: 7, generated: 98, limit: 100, position: 0, contextLength: 8192) == 1)
        #expect(DraftRound.allowed(planned: 7, generated: 99, limit: 100, position: 0, contextLength: 8192) == 0)
        #expect(DraftRound.allowed(planned: 7, generated: 0, limit: 100, position: 8188, contextLength: 8192) == 3)
    }

    /// Row i holds topK ids, then a topK x topK table of scores by predecessor. The path goes on from the candidate chosen.
    @Test func latticeWalkFollowsThePredecessor() {
        let topK = 2, width = 8
        var lattice = [Float](repeating: 0, count: width * 4)
        func row(_ i: Int, ids: [Float], scores: [[Float]]) {
            lattice.replaceSubrange(i * width..<i * width + 2 + 4, with: ids + scores[0] + scores[1])
        }
        row(1, ids: [10, 11], scores: [[0, 1], [0, 1]])
        row(2, ids: [20, 21], scores: [[5, 0], [0, 5]])   // after candidate 1: the second
        row(3, ids: [30, 31], scores: [[0, 9], [9, 0]])   // after candidate 1: the first
        let path = lattice.withUnsafeBufferPointer { walkLattice($0.baseAddress!, positions: 3, topK: topK, width: width) }
        #expect(path == [11, 21, 30])
        #expect(lattice.withUnsafeBufferPointer { walkLattice($0.baseAddress!, positions: 0, topK: topK, width: width) } == [])
    }

    /// The drafter takes one micro-batch a call, and a prompt's decode holds more rows.
    @Test func rowsAreFollowedInParts() {
        #expect(DFlashDrafter.parts(of: 600, atMost: 256) == [0..<256, 256..<512, 512..<600])
        #expect(DFlashDrafter.parts(of: 256, atMost: 256) == [0..<256])
        #expect(DFlashDrafter.parts(of: 0, atMost: 256) == [])
    }

    @Test func coverageIsWhatWasPutBack() {
        var coverage = DraftCoverage()
        coverage.followed(to: 40)
        coverage.lose()
        coverage.restored(to: 2000)
        #expect(coverage.covers(2000))
        coverage.restored(to: 7)
        #expect(coverage.covers(7) && !coverage.canFollow(from: 8))
        coverage.restored(to: -1)
        #expect(coverage.covers(0))
    }

    @Test func restoredHiddenStateHasTheLayersWidth() {
        #expect(MTPDrafter.hidden(DraftMark(position: 3, state: [1, 2]), width: 2) == [1, 2])
        // A saved one of another width, or none, is not handed to llama.cpp, which reads `width` floats.
        #expect(MTPDrafter.hidden(DraftMark(position: 3, state: [1]), width: 2) == [0, 0])
        #expect(MTPDrafter.hidden(nil, width: 2) == [0, 0])
    }

    @Test func coverageCutsAndRewinds() {
        var coverage = DraftCoverage()
        #expect(coverage.covers(0))
        #expect(coverage.canFollow(from: 0))
        #expect(!coverage.canFollow(from: 1))
        coverage.followed(to: 100)
        #expect(coverage.covers(100) && !coverage.covers(99))
        coverage.rewind(to: 40)
        #expect(coverage.covers(40))
        coverage.rewind(to: 90)  // nothing to get back
        #expect(coverage.length == 40)
        coverage.lose()
        #expect(!coverage.covers(40) && !coverage.canFollow(from: 40))
        coverage.rewind(to: 10)
        #expect(coverage.covers(10))
    }

    @Test func drafterOfAnotherModelIsRefused() {
        func why(variant: Bool = true, vocab: Int = 100, width: Int = 8, layers: [Int] = [0, 5], topK: Int = 16) -> String? {
            DFlashDrafter.mismatch(isDFlash2: variant, draftVocab: vocab, targetVocab: 100, draftWidth: width, targetWidth: 8,
                                   targetLayerIDs: layers, targetLayers: 6, selectorTopK: topK)
        }
        #expect(why() == nil)
        #expect(why(variant: false) != nil)
        #expect(why(vocab: 101) != nil)
        #expect(why(width: 16) != nil)
        #expect(why(layers: [0, 6]) != nil)
        #expect(why(layers: [-1]) != nil)
        #expect(why(layers: []) != nil)
        #expect(why(topK: 0) != nil)
    }
}
