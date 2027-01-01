import Foundation
import Testing
@testable import BismuthCore

private let gib: Int64 = 1 << 30

private func info(layers: Int = 32, kv: [Int] = [8], fileSize: Int64 = 4 * gib,
                  experts: Int? = nil) -> GGUFInfo {
    GGUFInfo(architecture: "llama", blockCount: layers, contextLength: 8192, embeddingLength: 4096,
             headCount: 32, headCountKV: kv, expertCount: experts, fileSize: fileSize)
}

@Suite struct FitEstimatorTests {
    @Test func kvForUniformModel() {
        let e = FitEstimator.estimate(info(), contextLength: 8192, kvCache: .f16)
        #expect(e.kvBytes == UInt64(gib))
        #expect(e.weightsBytes == UInt64(4 * gib))
    }

    @Test func kvForPerLayerArrayMatchesUniform() {
        let e = FitEstimator.estimate(info(kv: Array(repeating: 8, count: 32)), contextLength: 8192, kvCache: .f16)
        #expect(e.kvBytes == UInt64(gib))
    }

    @Test func kvSkipsNonAttentionLayers() {
        let e = FitEstimator.estimate(info(layers: 4, kv: [0, 8, 0, 8]), contextLength: 8192, kvCache: .f16)
        // 2 layers × 8 heads × 256 × 2 bytes × 8192 = 64 MiB
        #expect(e.kvBytes == UInt64(64 << 20))
    }

    @Test func quantizedKVIsSmaller() {
        let f16 = FitEstimator.estimate(info(), contextLength: 8192, kvCache: .f16)
        let q8 = FitEstimator.estimate(info(), contextLength: 8192, kvCache: .q8_0)
        #expect(Double(q8.kvBytes) == Double(f16.kvBytes) * 0.53125)
    }

    @Test func mlxEstimateAddsTenPercentHeadroom() {
        let i = GGUFInfo(architecture: "qwen3_5", blockCount: 32, contextLength: 262_144, embeddingLength: 2560, headCount: 16,
                         headCountKV: (0..<32).map { ($0 + 1) % 4 == 0 ? 4 : 0 }, keyLength: 256, valueLength: 256,
                         fileSize: 3 * gib)
        let e = FitEstimator.estimateMLX(i, contextLength: 8192)
        let base = FitEstimator.estimate(i, contextLength: 8192, kvCache: .f16)
        #expect(e.slackBytes == base.slackBytes + (e.weightsBytes + e.kvBytes) / 10)
        #expect(e.kvBytes == UInt64(8 * 4 * (256 + 256) * 8192 * 2))
    }

    @Test func moeAddsComputeHeadroom() {
        let dense = FitEstimator.estimate(info(), contextLength: 4096, kvCache: .f16)
        let moe = FitEstimator.estimate(info(experts: 8), contextLength: 4096, kvCache: .f16)
        #expect(dense.computeBytes == UInt64(512 << 20))
        #expect(moe.computeBytes == UInt64(768 << 20))
        #expect(dense.slackBytes == UInt64(512 << 20))
    }

    private let budget = MemoryBudget(physicalBytes: UInt64(32 * gib),
                                      gpuWorkingSetBytes: UInt64(Double(gib) * 21.3))

    @Test func verdictFits() {
        let e = FitEstimator.estimate(info(fileSize: 4 * gib), contextLength: 4096, kvCache: .f16)
        #expect(FitEstimator.verdict(e, budget: budget) == .fits)
    }

    @Test func verdictNeedsRaisedLimit() {
        let e = FitEstimator.estimate(info(fileSize: 22 * gib), contextLength: 4096, kvCache: .f16)
        guard case .fitsIfLimitRaised(let mb) = FitEstimator.verdict(e, budget: budget) else {
            Issue.record("expected fitsIfLimitRaised"); return
        }
        #expect(mb == Int((e.totalBytes + (1 << 20) - 1) >> 20) + 1024)
    }

    @Test func verdictTooBig() {
        let e = FitEstimator.estimate(info(fileSize: 40 * gib), contextLength: 4096, kvCache: .f16)
        #expect(FitEstimator.verdict(e, budget: budget) == .tooBig)
    }

    @Test(arguments: [Int.max, Int.min, -1])
    func absurdCachedFieldsDoNotTrap(value: Int) {
        let i = GGUFInfo(architecture: "llama", blockCount: value, contextLength: value, embeddingLength: value,
                         headCount: value, headCountKV: [value], keyLength: value, valueLength: value,
                         fileSize: Int64(value), lazyBytes: Int64(value))
        var perLayer = i
        perLayer.headCountKV = [value, value, value]
        for info in [i, perLayer] {
            let e = FitEstimator.estimate(info, contextLength: value, kvCache: .f16)
            _ = FitEstimator.verdict(e, budget: budget)
            let mlx = FitEstimator.estimateMLX(info, contextLength: value)
            _ = FitEstimator.verdict(mlx, budget: budget)
            _ = FitEstimator.mtpParams(info, source: .builtIn, beside: e, contextLength: value, kvCache: .f16, budget: budget)
            _ = FitEstimator.dflashBytes(info, fileBytes: 1, contextLength: value)
        }
    }

    @Test func aHugeBlockCountCountsEveryLayerWithoutAnArray() {
        let e = FitEstimator.estimate(info(layers: Int.max), contextLength: 8192, kvCache: .f16)
        #expect(e.kvBytes == UInt64.max / 4)
        #expect(FitEstimator.verdict(e, budget: budget) == .tooBig)
    }

    @Test func absurdContextLengthDoesNotTrap() {
        let e = FitEstimator.estimate(info(), contextLength: Int.max, kvCache: .f16)
        #expect(e.kvBytes == UInt64.max / 4)
        #expect(FitEstimator.verdict(e, budget: budget) == .tooBig)
    }

    @Test func totalEqualToWorkingSetFits() {
        let e = MemoryEstimate(weightsBytes: 10 << 20, kvBytes: 0, computeBytes: 0, slackBytes: 0)
        let b = MemoryBudget(physicalBytes: 64 << 30, gpuWorkingSetBytes: 10 << 20)
        #expect(FitEstimator.verdict(e, budget: b) == .fits)
    }

    @Test func totalEqualToPhysicalMinusReservedFitsIfRaised() {
        let b = MemoryBudget(physicalBytes: 16 << 30, gpuWorkingSetBytes: 8 << 30, reservedForSystemBytes: 4 << 30)
        let e = MemoryEstimate(weightsBytes: 12 << 30, kvBytes: 0, computeBytes: 0, slackBytes: 0)
        #expect(FitEstimator.verdict(e, budget: b) == .fitsIfLimitRaised(requiredMB: 12 * 1024 + 1024))
        let over = MemoryEstimate(weightsBytes: (12 << 30) + 1, kvBytes: 0, computeBytes: 0, slackBytes: 0)
        #expect(FitEstimator.verdict(over, budget: b) == .tooBig)
    }

    @Test func reserveLargerThanPhysicalIsTooBig() {
        let b = MemoryBudget(physicalBytes: 4 << 30, gpuWorkingSetBytes: 1 << 30, reservedForSystemBytes: 8 << 30)
        let e = MemoryEstimate(weightsBytes: 2 << 30, kvBytes: 0, computeBytes: 0, slackBytes: 0)
        #expect(FitEstimator.verdict(e, budget: b) == .tooBig)
    }

    /// Qwen3.8 27B's cache shape: 4 KV heads a layer, 256 + 256 elements a head.
    private func qwen(kv: [Int] = [4]) -> GGUFInfo {
        GGUFInfo(architecture: "qwen35", blockCount: 64, contextLength: 262_144, embeddingLength: 3584, headCount: 16,
                 headCountKV: kv, keyLength: 256, valueLength: 256, fileSize: 17 * gib)
    }

    @Test func builtInMTPIsOneLayerOfCacheAndItsBuffers() {
        let bytes = FitEstimator.mtpBytes(qwen(), source: .builtIn, contextLength: 8192, kvCache: .f16)
        #expect(bytes == UInt64((256 << 20) + 8192 * 4 * 512 * 2))
    }

    @Test func mtpBesideTheModelAddsItsFile() {
        let file = MTPSource.file(URL(fileURLWithPath: "/models/mtp-q.gguf"), bytes: 900 << 20)
        let beside = FitEstimator.mtpBytes(qwen(), source: file, contextLength: 8192, kvCache: .q8_0)
        let expected: UInt64 = (900 << 20) + (256 << 20) + 8192 * 4 * 512 * 34 / 32
        #expect(beside == expected)
    }

    @Test func mtpGivesWayWhenTheProjectorTakesItsRoom() {
        let source = MTPSource.builtIn
        var estimate = FitEstimator.estimate(qwen(), contextLength: 8192, kvCache: .f16)
        estimate.addProjector(fileBytes: 900 << 20)
        let needed = estimate.totalBytes + FitEstimator.mtpBytes(qwen(), source: source, contextLength: 8192, kvCache: .f16)
        func params(gpu: UInt64) -> MTPParams? {
            FitEstimator.mtpParams(qwen(), source: source, beside: estimate, contextLength: 8192, kvCache: .f16,
                                   budget: MemoryBudget(physicalBytes: 64 << 30, gpuWorkingSetBytes: gpu))
        }
        #expect(params(gpu: needed) == MTPParams())
        #expect(params(gpu: needed - 1) == nil)
    }

    @Test func mtpLayerIsSizedLikeAnAttentionLayer() {
        let mixed = FitEstimator.mtpBytes(qwen(kv: [0, 4, 0, 4]), source: .builtIn, contextLength: 8192, kvCache: .f16)
        #expect(mixed == FitEstimator.mtpBytes(qwen(), source: .builtIn, contextLength: 8192, kvCache: .f16))
    }
}
