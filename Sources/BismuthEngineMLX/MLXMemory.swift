import Foundation
import Metal
import MLX

/// The helper's GPU memory policy: a hard limit at the working set macOS recommends and a small buffer cache.
enum MLXMemory {
    static let cacheLimitBytes = 256 << 20

    /// Memory.memoryLimit = MTLCreateSystemDefaultDevice()?.recommendedMaxWorkingSetSize (else physical/2), the same figure
    /// as the app's MemoryBudget.gpuWorkingSetBytes; Memory.cacheLimit = cacheLimitBytes.
    static func configure() {
        let recommended = MTLCreateSystemDefaultDevice()?.recommendedMaxWorkingSetSize ?? 0
        let limit = recommended > 0 ? UInt64(recommended) : ProcessInfo.processInfo.physicalMemory / 2
        Memory.memoryLimit = Int(clamping: limit)
        Memory.cacheLimit = cacheLimitBytes
    }

    static func release() { Memory.clearCache() }
}
