import Foundation
import Metal

public struct MemoryBudget: Sendable, Equatable {
    public var physicalBytes: UInt64
    public var gpuWorkingSetBytes: UInt64
    public var reservedForSystemBytes: UInt64

    public init(physicalBytes: UInt64, gpuWorkingSetBytes: UInt64, reservedForSystemBytes: UInt64 = 6 << 30) {
        self.physicalBytes = physicalBytes
        self.gpuWorkingSetBytes = gpuWorkingSetBytes
        self.reservedForSystemBytes = reservedForSystemBytes
    }
}

extension MemoryBudget {
    /// This Mac's memory limits, read from the system. The GPU working-set figure follows `iogpu.wired_limit_mb`.
    public static func current() -> MemoryBudget {
        let physical = ProcessInfo.processInfo.physicalMemory
        let gpu = MTLCreateSystemDefaultDevice().map { UInt64($0.recommendedMaxWorkingSetSize) } ?? physical / 2
        return MemoryBudget(physicalBytes: physical, gpuWorkingSetBytes: gpu)
    }
}

public struct MemoryEstimate: Sendable, Equatable {
    public var weightsBytes: UInt64
    public var kvBytes: UInt64
    public var computeBytes: UInt64
    public var slackBytes: UInt64

    public init(weightsBytes: UInt64, kvBytes: UInt64, computeBytes: UInt64, slackBytes: UInt64) {
        self.weightsBytes = weightsBytes
        self.kvBytes = kvBytes
        self.computeBytes = computeBytes
        self.slackBytes = slackBytes
    }

    /// Stops at the largest number: a damaged header must not trap the sum.
    public var totalBytes: UInt64 {
        [kvBytes, computeBytes, slackBytes].reduce(weightsBytes) { total, part in
            let (sum, overflow) = total.addingReportingOverflow(part)
            return overflow ? .max : sum
        }
    }

    /// Counts the vision projector, when the model has one (0 adds nothing).
    public mutating func addProjector(fileBytes: UInt64) {
        if fileBytes > 0 { computeBytes += FitEstimator.projectorBytes(fileBytes: fileBytes) }
    }
}

public enum FitVerdict: Sendable, Equatable {
    case fits
    case fitsIfLimitRaised(requiredMB: Int)
    case tooBig
}

public enum FitEstimator {
    private static let mebibyte: UInt64 = 1 << 20
    private static let maxComponent = UInt64.max / 4

    /// Memory the vision projector's compute buffer takes for a 1,024-token picture, on top of its weights.
    public static let projectorComputeBytes: UInt64 = 512 * mebibyte

    /// What a loaded projector adds: its file (the weights, loaded when the first picture comes) and its compute buffer.
    public static func projectorBytes(fileBytes: UInt64) -> UInt64 { fileBytes + projectorComputeBytes }

    /// What MTP adds: its file (none when the layer is in the model file), one more layer of KV cache and 256 MiB of buffers.
    public static func mtpBytes(_ info: GGUFInfo, source: MTPSource, contextLength: Int, kvCache: KVCacheType) -> UInt64 {
        var fileBytes: UInt64 = 0
        if case .file(_, let bytes) = source { fileBytes = bytes }
        // The layer is sized like the model's largest attention layer.
        let layer = cacheBytes(info, kvHeads: info.headCountKV.max() ?? 0, contextLength: contextLength, kvCache: kvCache)
        return fileBytes + layer + 256 * mebibyte
    }

    /// What DFlash 2 adds: its file, five layers of KV cache at f16 (the drafter's own cache, sized like MTP's layer) and
    /// 512 MiB of buffers. For Qwen3.8 27B that is 1.8 GB at 8K and 2.3 GB at 32K; 1.7 and 2.3 GB were measured.
    public static func dflashBytes(_ info: GGUFInfo, fileBytes: UInt64, contextLength: Int) -> UInt64 {
        let layer = cacheBytes(info, kvHeads: info.headCountKV.max() ?? 0, contextLength: contextLength, kvCache: .f16)
        // `cacheBytes` clamps to a quarter of the range, so five of them must be added with care.
        let (cache, overflow) = layer.multipliedReportingOverflow(by: 5)
        return fileBytes + (overflow ? maxComponent : min(cache, maxComponent)) + 512 * mebibyte
    }

    /// What `model.load` asks for: MTP when it fits beside `estimate`, everything already chosen without it; else nil. MTP
    /// gives way to context, never the other way round.
    public static func mtpParams(_ info: GGUFInfo, source: MTPSource, beside estimate: MemoryEstimate, contextLength: Int,
                                 kvCache: KVCacheType, budget: MemoryBudget) -> MTPParams? {
        var estimate = estimate
        estimate.computeBytes += mtpBytes(info, source: source, contextLength: contextLength, kvCache: kvCache)
        guard verdict(estimate, budget: budget) == .fits else { return nil }
        if case .file(let url, _) = source { return MTPParams(path: url.path) }
        return MTPParams()
    }

    private static func cacheBytes(_ info: GGUFInfo, kvHeads: Int, contextLength: Int, kvCache: KVCacheType) -> UInt64 {
        let headDim = info.headCount > 0 ? info.embeddingLength / info.headCount : 0
        let perHeadElements = Double(max(info.keyLength ?? headDim, 0)) + Double(max(info.valueLength ?? headDim, 0))
        let elements = Double(max(contextLength, 0)) * Double(max(kvHeads, 0)) * perHeadElements
        let kv = (elements * kvCache.bytesPerElement).rounded(.up)
        // Clamp so an absurd context length cannot trap the Double to UInt64 conversion, nor overflow the total.
        return kv.isFinite && kv < Double(maxComponent) ? UInt64(kv) : maxComponent
    }

    public static func estimate(_ info: GGUFInfo, contextLength: Int, kvCache: KVCacheType) -> MemoryEstimate {
        // A scalar head_count_kv is stored as `[n]` and applies to every layer. Multiplied and added with care: cached
        // entries never passed the reader's range checks.
        let totalKVHeads: Int
        if info.headCountKV.count == 1 && info.blockCount > 1 {
            let (product, overflow) = max(info.headCountKV[0], 0).multipliedReportingOverflow(by: info.blockCount)
            totalKVHeads = overflow ? .max : product
        } else {
            totalKVHeads = info.headCountKV.reduce(0) { total, heads in
                let (sum, overflow) = total.addingReportingOverflow(max(heads, 0))
                return overflow ? .max : sum
            }
        }
        let kvBytes = cacheBytes(info, kvHeads: totalKVHeads, contextLength: contextLength, kvCache: kvCache)
        let compute = 512 * mebibyte + (info.expertCount != nil ? 256 * mebibyte : 0)
        let (loaded, overflow) = info.fileSize.subtractingReportingOverflow(info.lazyBytes ?? 0)
        return MemoryEstimate(weightsBytes: overflow ? 0 : UInt64(max(loaded, 0)), kvBytes: kvBytes,
                              computeBytes: compute, slackBytes: 512 * mebibyte)
    }

    /// The estimate for an MLX folder: f16 KV cache, plus 10 % of weights and KV for the recurrent state and allocator headroom.
    public static func estimateMLX(_ info: GGUFInfo, contextLength: Int) -> MemoryEstimate {
        var e = estimate(info, contextLength: contextLength, kvCache: .f16)
        e.slackBytes += (e.weightsBytes + e.kvBytes) / 10
        return e
    }

    public static func verdict(_ estimate: MemoryEstimate, budget: MemoryBudget) -> FitVerdict {
        let total = estimate.totalBytes
        if total <= budget.gpuWorkingSetBytes { return .fits }
        let ceiling = budget.physicalBytes > budget.reservedForSystemBytes
            ? budget.physicalBytes - budget.reservedForSystemBytes : 0
        if total <= ceiling {
            return .fitsIfLimitRaised(requiredMB: Int((total + mebibyte - 1) / mebibyte) + 1024)
        }
        return .tooBig
    }
}
