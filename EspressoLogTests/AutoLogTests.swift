import Foundation
import CoreData
import Testing
import SwiftData
@testable import EspressoLog

@Suite("Auto-logged shots from the Strumento display")
@MainActor
struct AutoLogTests {

    /// Active bag with one hand-logged espresso to act as the template.
    private func makeStore() throws -> (ModelContainer, CoffeeBean, ShotLog) {
        let container = try ModelContainerFactory.make(inMemory: true)
        let context = container.mainContext
        let profile = EquipmentProfile.makeDefault()
        profile.isActive = true
        context.insert(profile)
        let bean = CoffeeBean(name: "Kenya AA", roaster: "Meron", variety: "SL28", process: "Washed",
                              roastDate: .now.addingTimeInterval(-14 * 86_400), isActive: true)
        context.insert(bean)
        let previous = ShotLog(
            timestamp: .now.addingTimeInterval(-3_600), dose: 18.5, yield: 40, totalTime: 30,
            grindSetting: 1.4, grinderZeroOffset: -1, grinderRPM: 1100, feedMethod: .slowFeed,
            brewTemperature: 94, preBrewPulse: 3, preBrewPause: 5, flowQuality: .smoothCone,
            tasteBalance: .underExtractedSour, flavorNotes: ["Peach"], actionableNextTweak: "Go finer"
        )
        context.insert(previous)
        previous.bean = bean
        previous.equipment = profile
        try context.save()
        return (container, bean, previous)
    }

    private func autoShots(in context: ModelContext) throws -> [ShotLog] {
        try context.fetch(FetchDescriptor<ShotLog>()).filter(\.isAutoLogged)
    }

    @Test("The device's queue JSON decodes, including a missing weight and unset clock")
    func decodesWireFormat() throws {
        let json = #"{"v":1,"pending":3,"shots":[{"id":7,"t":1764500000,"s":28.4,"y":36.2,"c":93.0},{"id":8,"t":0,"s":31,"y":-1,"c":93.5}]}"#
        let payload = try JSONDecoder().decode(ShotQueuePayload.self, from: Data(json.utf8))
        #expect(payload.pending == 3)
        #expect(payload.shots.count == 2)
        #expect(payload.shots[0].hasYield && payload.shots[0].key == "7@1764500000")
        #expect(!payload.shots[1].hasYield)
        let fallback = Date(timeIntervalSince1970: 42)
        #expect(payload.shots[1].startDate(fallback: fallback) == fallback)
        #expect(payload.shots[0].startDate(fallback: fallback) == Date(timeIntervalSince1970: 1_764_500_000))
    }

    @Test("Time, yield and temperature come from the device; everything else from the previous espresso")
    func importsWithTemplate() throws {
        let (container, bean, previous) = try makeStore()
        let context = container.mainContext
        let start = Date.now.addingTimeInterval(-60)
        let incoming = IncomingShot(id: 1, t: UInt32(start.timeIntervalSince1970), s: 27.46, y: 38.04, c: 93)

        let outcome = try AutoShotImporter.importShots([incoming], into: context)
        #expect(outcome == .imported(count: 1, ackUpTo: 1))

        let shot = try #require(try autoShots(in: context).first)
        #expect(shot.totalTime == 27.5)
        #expect(shot.yield == 38.0)
        #expect(shot.autoShotKey == incoming.key)
        #expect(!shot.autoYieldMissing)
        #expect(abs(shot.timestamp.timeIntervalSince(start)) < 1)
        #expect(shot.bean === bean)
        #expect(shot.equipment === previous.equipment)
        // copied from the previous espresso
        #expect(shot.dose == 18.5 && shot.grindSetting == 1.4 && shot.grinderZeroOffset == -1)
        #expect(shot.grinderRPM == 1100)
        #expect(shot.brewTemperature == 93)              // the machine's setting, not the previous 94
        #expect(shot.preBrewPulse == 3 && shot.preBrewPause == 5)
        #expect(shot.tasteBalance == .underExtractedSour)
        // tasting notes belong to the cup they were written for
        #expect(shot.flavorNotes.isEmpty && shot.actionableNextTweak == nil)
        #expect(shot.restDaysAtBrew == bean.restDays(on: start))
    }

    @Test("Re-reading the same queue never duplicates; ack covers the highest id")
    func deduplicates() throws {
        let (container, _, _) = try makeStore()
        let context = container.mainContext
        let batch = [
            IncomingShot(id: 4, t: 1_764_500_000, s: 28, y: 36, c: 93),
            IncomingShot(id: 5, t: 1_764_500_600, s: 29, y: 37, c: 93),
        ]
        #expect(try AutoShotImporter.importShots(batch, into: context) == .imported(count: 2, ackUpTo: 5))
        #expect(try AutoShotImporter.importShots(batch, into: context) == .imported(count: 0, ackUpTo: 5))
        #expect(try autoShots(in: context).count == 2)
    }

    @Test("No scale reading: the previous yield is kept and the shot is flagged")
    func missingWeight() throws {
        let (container, _, _) = try makeStore()
        let context = container.mainContext
        _ = try AutoShotImporter.importShots([IncomingShot(id: 1, t: 0, s: 25, y: -1, c: nil)], into: context)
        let shot = try #require(try autoShots(in: context).first)
        #expect(shot.yield == 40)
        #expect(shot.autoYieldMissing)
    }

    @Test("Without an active bag nothing is imported, so the device keeps the shots")
    func needsActiveBean() throws {
        let (container, bean, _) = try makeStore()
        let context = container.mainContext
        bean.isActive = false
        try context.save()
        let outcome = try AutoShotImporter.importShots([IncomingShot(id: 1, t: 0, s: 25, y: 36, c: nil)], into: context)
        #expect(outcome == .noActiveBean)
        #expect(try autoShots(in: context).isEmpty)
    }

    @Test("Editing an auto-logged shot updates it in place and clears the no-weight flag")
    func editShot() throws {
        let (container, bean, _) = try makeStore()
        let context = container.mainContext
        _ = try AutoShotImporter.importShots([IncomingShot(id: 1, t: 0, s: 25, y: -1, c: nil)], into: context)
        let shot = try #require(try autoShots(in: context).first)

        let model = ShotLoggingViewModel(editing: shot, bean: bean)
        #expect(model.isEditing && model.yield == 40 && model.totalTime == 25)
        model.yield = 41.3
        model.setBrewMethod(.pourOver)                     // ignored while editing
        #expect(model.brewMethod == .espresso)
        let saved = try #require(model.save(in: context))

        #expect(saved === shot)
        #expect(shot.yield == 41.3)
        #expect(!shot.autoYieldMissing)
        #expect(shot.isAutoLogged)                         // the Auto tag stays
        #expect(try context.fetchCount(FetchDescriptor<ShotLog>()) == 2)
    }

    @Test("Backups keep the auto-log tag")
    func backupRoundTrip() throws {
        let (container, _, _) = try makeStore()
        _ = try AutoShotImporter.importShots([IncomingShot(id: 9, t: 1_764_500_000, s: 25, y: -1, c: nil)],
                                             into: container.mainContext)
        let file = try BackupService.decode(try BackupService.exportData(from: container.mainContext))

        let fresh = try ModelContainerFactory.make(inMemory: true)
        try BackupService.restore(file, into: fresh.mainContext)
        let restored = try fresh.mainContext.fetch(FetchDescriptor<ShotLog>()).filter(\.isAutoLogged)
        #expect(restored.count == 1)
        #expect(restored.first?.autoShotKey == "9@1764500000")
        #expect(restored.first?.autoYieldMissing == true)
    }

    // MARK: - Migration

    @Test("Frozen V2 copies hash like V3 except ShotLog, which gained the auto-log fields")
    func frozenV2Matches() throws {
        let v2 = try #require(NSManagedObjectModel.makeManagedObjectModel(for: EspressoSchemaV2.models))
        let v3 = try #require(NSManagedObjectModel.makeManagedObjectModel(for: EspressoSchemaV3.models))
        let old = v2.entityVersionHashesByName
        let new = v3.entityVersionHashesByName
        #expect(old["CoffeeBean"] == new["CoffeeBean"])
        #expect(old["EquipmentProfile"] == new["EquipmentProfile"])
        #expect(old["ShotLog"] != new["ShotLog"])
    }

    @Test("A store written by v1.7 opens in v1.8 with every brew intact and marked hand-logged")
    func migratesV2Store() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("migration-v2-\(UUID().uuidString).store")
        defer {
            for suffix in ["", "-shm", "-wal"] {
                try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + suffix))
            }
        }

        do {
            let schema = Schema(versionedSchema: EspressoSchemaV2.self)
            let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url))
            let context = container.mainContext
            let bean = EspressoSchemaV2.CoffeeBean()
            bean.name = "Kenya AA"
            bean.rating = 8
            context.insert(bean)
            let shot = EspressoSchemaV2.ShotLog()
            shot.yield = 38.5
            context.insert(shot)
            shot.bean = bean
            try context.save()
        }

        let container = try ModelContainerFactory.make(url: url)
        let bean = try #require(try container.mainContext.fetch(FetchDescriptor<CoffeeBean>()).first)
        #expect(bean.rating == 8)
        let shot = try #require(bean.shots.first)
        #expect(shot.yield == 38.5)
        #expect(!shot.isAutoLogged && !shot.autoYieldMissing)
    }
}
