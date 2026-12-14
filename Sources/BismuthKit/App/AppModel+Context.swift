import BismuthCore
import Foundation

extension AppModel {
    /// True when twice the model's current context length (never past the length it was trained for) fits in memory.
    func longerContextFits(_ model: ModelEntry) -> Bool {
        guard let info = model.info, model.unavailableReason == nil else { return false }
        let settings = modelSettings(for: model)
        let longer = min(settings.contextLength * 2, info.contextLength)
        guard longer > settings.contextLength else { return false }
        let estimate = FitEstimator.estimate(info, contextLength: longer, kvCache: settings.kvCache)
        return FitEstimator.verdict(estimate, budget: budget) == .fits
    }
}
