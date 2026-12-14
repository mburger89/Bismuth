import BismuthCore
import Foundation

extension AppModel {
    /// True when twice the model's current context length (never past the length it was trained for) fits in memory.
    func longerContextFits(_ model: ModelEntry) -> Bool {
        guard let info = model.info, model.unavailableReason == nil else { return false }
        let settings = modelSettings(for: model)
        let longer = min(settings.contextLength * 2, info.contextLength)
        guard longer > settings.contextLength else { return false }
        return Self.fits(info, format: model.format, contextLength: longer, kvCache: settings.kvCache, budget: budget)
    }

    /// The fit check behind `longerContextFits`: MLX entries use the MLX estimate, as the picker's verdict does.
    static func fits(_ info: GGUFInfo, format: ModelFormat, contextLength: Int, kvCache: KVCacheType,
                     budget: MemoryBudget) -> Bool {
        let estimate = format == .mlx ? FitEstimator.estimateMLX(info, contextLength: contextLength)
            : FitEstimator.estimate(info, contextLength: contextLength, kvCache: kvCache)
        return FitEstimator.verdict(estimate, budget: budget) == .fits
    }
}
