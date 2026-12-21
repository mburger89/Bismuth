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

    public var totalBytes: UInt64 { weightsBytes + kvBytes + computeBytes + slackBytes }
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

    public static func estimate(_ info: GGUFInfo, contextLength: Int, kvCache: KVCacheType) -> MemoryEstimate {
        let headDim = info.headCount > 0 ? info.embeddingLength / info.headCount : 0
        let perHeadElements = (info.keyLength ?? headDim) + (info.valueLength ?? headDim)
        // A scalar head_count_kv is stored as `[n]` and applies to every layer.
        let kvHeadsPerLayer: [Int] = info.headCountKV.count == 1 && info.blockCount > 1
            ? Array(repeating: info.headCountKV[0], count: info.blockCount)
            : info.headCountKV
        let totalKVHeads = kvHeadsPerLayer.filter { $0 > 0 }.reduce(0, +)
        let elements = Double(max(contextLength, 0)) * Double(totalKVHeads) * Double(perHeadElements)
        let kv = (elements * kvCache.bytesPerElement).rounded(.up)
        // Clamp so an absurd context length cannot trap the Double to UInt64 conversion, nor overflow the total.
        let kvBytes = kv.isFinite && kv < Double(maxComponent) ? UInt64(kv) : maxComponent
        let compute = 512 * mebibyte + (info.expertCount != nil ? 256 * mebibyte : 0)
        return MemoryEstimate(weightsBytes: UInt64(max(info.fileSize - (info.lazyBytes ?? 0), 0)), kvBytes: kvBytes,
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
