import Foundation
import SwiftData

/// Moves brews logged on the wrong bag (e.g. a new bag opened but not yet made active) to the bag
/// they were really pulled from.
///
/// A bag's remaining grams and shots are computed from the brews on it, so both bags follow the
/// move on their own: the old bag gets the doses back, the new one has them taken off.
@MainActor
enum ShotTransfer {
    /// Reassigns `shots` to `bean`, recounting each brew's rest day for its new bag.
    /// Brews already on `bean` are left as they are.
    static func move(_ shots: [ShotLog], to bean: CoffeeBean) {
        for shot in shots where shot.bean?.persistentModelID != bean.persistentModelID {
            shot.bean = bean
            shot.restDaysAtBrew = bean.restDays(on: shot.timestamp)
        }
    }
}

extension CoffeeBean {
    /// Grams and whole pulls left if `grams` more coffee were logged from this bag (negative: taken
    /// off it). A finished bag stays at zero.
    func remaining(adding grams: Double, fallbackDose: Double = 20.0) -> (grams: Double, shots: Int) {
        guard !isFinished else { return (0, 0) }
        let left = max(0, bagWeightGrams - usedGrams - grams)
        let dose = usualDose(fallback: fallbackDose)
        return (left, dose > 0 ? Int((left / dose).rounded(.down)) : 0)
    }
}
