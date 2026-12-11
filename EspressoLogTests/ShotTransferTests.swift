import Foundation
import Testing
import SwiftData
@testable import EspressoLog

@Suite("Moving brews between bags")
@MainActor
struct ShotTransferTests {

    private let day: TimeInterval = 86_400
    /// Held for the whole test: once the container goes, its models are destroyed.
    private let container: ModelContainer

    init() throws {
        container = try ModelContainerFactory.make(inMemory: true)
    }

    /// An old bag with five 20 g pulls (the last three really from the new bag) and a new,
    /// untouched bag roasted later.
    private func makeStore() throws -> (old: CoffeeBean, new: CoffeeBean, shots: [ShotLog]) {
        let context = container.mainContext
        let now = Date.now
        let old = CoffeeBean(name: "Kenya AA", roaster: "Meron", variety: "SL28", process: "Washed",
                             roastDate: now.addingTimeInterval(-30 * day), bagWeightGrams: 250)
        let new = CoffeeBean(name: "Bombon", roaster: "Meron", variety: "Bourbon", process: "Natural",
                             roastDate: now.addingTimeInterval(-10 * day), bagWeightGrams: 250, isActive: true)
        context.insert(old)
        context.insert(new)
        var shots: [ShotLog] = []
        for i in 0..<5 {
            let at = now.addingTimeInterval(Double(i - 5) * 3600)
            let shot = ShotLog(timestamp: at, dose: 20, yield: 45, totalTime: 28, grindSetting: 1.2,
                               brewTemperature: 93, tasteBalance: .balancedSweet,
                               restDaysAtBrew: old.restDays(on: at))
            context.insert(shot)
            shot.bean = old
            shots.append(shot)
        }
        try context.save()
        return (old, new, shots)
    }

    @Test("Moved brews count against the new bag and come back to the old one")
    func remainingFollows() throws {
        let (old, new, shots) = try makeStore()
        #expect(old.remainingGrams == 150 && new.remainingGrams == 250)

        ShotTransfer.move(Array(shots.suffix(3)), to: new)
        try container.mainContext.save()

        #expect(old.shots.count == 2 && new.shots.count == 3)
        #expect(old.remainingGrams == 210)
        #expect(new.remainingGrams == 190)
        #expect(new.estimatedShotsRemaining() == 9)
        #expect(old.estimatedShotsRemaining() == 10)
    }

    @Test("Rest days are recounted from the new bag's roast date")
    func restDaysRecounted() throws {
        let (old, new, shots) = try makeStore()
        let shot = try #require(shots.last)
        #expect(shot.restDaysAtBrew == old.restDays(on: shot.timestamp))

        ShotTransfer.move([shot], to: new)
        #expect(shot.restDaysAtBrew == new.restDays(on: shot.timestamp))
        #expect(shot.restDaysAtBrew != old.restDays(on: shot.timestamp))
    }

    @Test("Brews already on the bag are left alone")
    func sameBagIsNoOp() throws {
        let (old, _, shots) = try makeStore()
        let shot = try #require(shots.first)
        shot.restDaysAtBrew = 99
        ShotTransfer.move([shot], to: old)
        #expect(shot.bean === old && shot.restDaysAtBrew == 99)
    }

    @Test("The preview matches what the move does, and finished bags stay at zero")
    func remainingPreview() throws {
        let (old, new, shots) = try makeStore()
        let moving = Array(shots.suffix(3))
        let grams = moving.reduce(0) { $0 + $1.dose }
        let oldAfter = old.remaining(adding: -grams)
        let newAfter = new.remaining(adding: grams)
        #expect(oldAfter.grams == 210 && oldAfter.shots == 10)
        #expect(newAfter.grams == 190 && newAfter.shots == 9)
        #expect(old.remaining(adding: 0).grams == old.remainingGrams)

        old.markFinished()
        let finished = old.remaining(adding: -grams)
        #expect(finished.grams == 0 && finished.shots == 0)
    }
}
