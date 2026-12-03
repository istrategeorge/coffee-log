import Foundation
import SwiftData
import OSLog

/// Edits the "after the cup" half of a saved brew: flow / bed read, balance, flavor notes and the
/// next tweak. Changes stay in the draft until `save(in:)`, so Cancel leaves the brew untouched.
@MainActor
@Observable
final class ShotTastingViewModel {
    private static let logger = Logger(subsystem: "EspressoLog", category: "Tasting")

    let shot: ShotLog
    let flavorSuggestions: [String]

    var flowQuality: FlowQuality
    var tasteBalance: TasteBalance?
    var flavorNotes: [String]
    var nextTweak: String
    /// Next espresso's target yield (g), sent to the Strumento on save. Once a target has been
    /// sent, it only goes again when changed here, so saving a tasting never moves it.
    var nextTarget: Double
    private let initialTarget: Double
    /// The target last sent to the Strumento; `nil` while none ever was.
    private let savedTarget: Double?
    private let sendTarget: (@MainActor (Double) -> Void)?

    var nextTargetEdited: Bool { nextTarget != initialTarget }

    /// Saving sends the target when it was moved here, or when the Strumento has never been
    /// given one: the suggestion shown (this shot's yield) would otherwise never reach it.
    var sendsTarget: Bool {
        offersTarget && sendTarget != nil && (nextTargetEdited || savedTarget == nil)
    }

    static let targetRange: ClosedRange<Double> = 10...100

    /// - Parameter sync: where the target goes; `nil` in tests that don't need it.
    convenience init(shot: ShotLog, sync: ShotSyncService? = .shared) {
        self.init(shot: shot, savedTarget: sync?.target,
                  sendTarget: sync.map { $0.setTarget })
    }

    init(shot: ShotLog, savedTarget: Double?, sendTarget: (@MainActor (Double) -> Void)?) {
        self.shot = shot
        self.savedTarget = savedTarget
        self.sendTarget = sendTarget
        self.flowQuality = shot.flowQuality
        self.tasteBalance = shot.tasteBalance
        self.flavorNotes = shot.flavorNotes
        self.nextTweak = shot.actionableNextTweak ?? ""
        let start = savedTarget ?? shot.targetYield ?? shot.yield
        let clamped = min(max(start.rounded(), Self.targetRange.lowerBound), Self.targetRange.upperBound)
        self.nextTarget = clamped
        self.initialTarget = clamped
        self.flavorSuggestions = ShotLoggingViewModel.makeFlavorSuggestions(from: shot.bean?.shotsNewestFirst ?? [shot])
    }

    var method: BrewMethod { shot.brewMethod }

    /// The saved brew with the edited tasting applied, for insights and tweak suggestions.
    var draft: ShotSnapshot {
        var snapshot = shot.snapshot
        snapshot.flowQuality = flowQuality
        snapshot.tasteBalance = tasteBalance
        return snapshot
    }

    /// Feed-switch hints only make sense while dialing in the next pull, so they are left out here.
    var insights: [ExtractionInsight] {
        ExtractionInsightsEngine.insights(for: draft, baselineFeed: nil)
            .filter { !$0.rule.isFeedHint }
    }

    var suggestedTweaks: [String] {
        ExtractionInsightsEngine.suggestedTweaks(for: draft)
    }

    private var trimmedTweak: String {
        nextTweak.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var hasChanges: Bool {
        flowQuality != shot.flowQuality
            || tasteBalance != shot.tasteBalance
            || flavorNotes != shot.flavorNotes
            || trimmedTweak != (shot.actionableNextTweak ?? "")
            || nextTargetEdited
    }

    /// The target applies to espresso pulled on the Strumento.
    var offersTarget: Bool { method == .espresso }

    var canSave: Bool { tasteBalance != nil && (hasChanges || sendsTarget) }

    // MARK: Flavor & tweak

    func toggleTag(_ tag: String) {
        if let index = flavorNotes.firstIndex(of: tag) {
            flavorNotes.remove(at: index)
        } else {
            flavorNotes.append(tag)
        }
    }

    func addTag(_ raw: String) {
        let tag = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tag.isEmpty,
              !flavorNotes.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame })
        else { return }
        flavorNotes.append(tag)
    }

    func applyTweak(_ tweak: String) {
        let current = nextTweak.trimmingCharacters(in: .whitespaces)
        guard !current.contains(tweak) else { return }
        nextTweak = current.isEmpty ? tweak : "\(current) · \(tweak)"
    }

    // MARK: Persist

    /// Writes the tasting back onto the brew. Returns `false` when there is nothing valid to save.
    @discardableResult
    func save(in context: ModelContext) -> Bool {
        guard let tasteBalance else { return false }
        shot.flowQuality = flowQuality
        shot.tasteBalance = tasteBalance
        shot.flavorNotes = flavorNotes
        shot.actionableNextTweak = trimmedTweak.isEmpty ? nil : trimmedTweak
        if sendsTarget { sendTarget?(nextTarget) }

        do {
            try context.save()
        } catch {
            Self.logger.error("Failed to save tasting: \(error.localizedDescription, privacy: .public)")
        }
        return true
    }
}
