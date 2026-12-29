import BismuthCore
import Testing

struct BenchDFlashTests {
    @Test func flagTakesAPath() throws {
        let options = try BenchOptions.parse(["run", "--model", "/m.gguf", "--dflash", "/d.gguf", "--mtp", "auto"])
        #expect(options.dflash == "/d.gguf")
        #expect(options.mtp)
        #expect(throws: (any Error).self) { try BenchOptions.parse(["run", "--model", "/m.gguf", "--dflash", "/d.gguf", "--followup"]) }
    }

    @Test func aRunWithoutDFlashIsNotReportedAsOne() {
        let off = BenchMTP.verdict(active: true, reason: nil, drafted: [5], genTokens: 100,
                                   stderr: "bismuth-engine: DFlash is off: no\n", offPrefix: BenchDFlash.offPrefix)
        #expect(off != .fine)
        #expect(BenchMTP.verdict(active: true, reason: nil, drafted: [5], genTokens: 100, stderr: "",
                                 offPrefix: BenchDFlash.offPrefix) == .fine)
    }
}
