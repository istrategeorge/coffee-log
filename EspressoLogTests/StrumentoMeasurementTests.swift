import Foundation
import CoreData
import Testing
import SwiftData
@testable import EspressoLog

@Suite("Dose, target and curve from the Strumento")
@MainActor
struct StrumentoMeasurementTests {

    private func makeStore() throws -> (ModelContainer, CoffeeBean) {
        let container = try ModelContainerFactory.make(inMemory: true)
        let context = container.mainContext
        let profile = EquipmentProfile.makeDefault()
        profile.isActive = true
        context.insert(profile)
        let bean = CoffeeBean(name: "Kenya AA", roaster: "Meron", variety: "SL28", process: "Washed",
                              roastDate: .now.addingTimeInterval(-14 * 86_400), isActive: true)
        context.insert(bean)
        let previous = ShotLog(dose: 18.5, yield: 40, totalTime: 30, grindSetting: 1.4,
                               brewTemperature: 94, tasteBalance: .balancedSweet)
        context.insert(previous)
        previous.bean = bean
        previous.equipment = profile
        try context.save()
        return (container, bean)
    }

    /// Device curve bytes: {u16 n, u16 ms} + n × {i16 g×10, i16 g/s×100}, little-endian.
    private func curveBytes(_ samples: [(Double, Double)], intervalMs: UInt16 = 250) -> Data {
        var d = Data()
        func put16(_ v: UInt16) { d.append(UInt8(v & 0xFF)); d.append(UInt8(v >> 8)) }
        put16(UInt16(samples.count)); put16(intervalMs)
        for (w, f) in samples {
            put16(UInt16(bitPattern: Int16((w * 10).rounded())))
            put16(UInt16(bitPattern: Int16((f * 100).rounded())))
        }
        return d
    }

    private func autoShots(in context: ModelContext) throws -> [ShotLog] {
        try context.fetch(FetchDescriptor<ShotLog>()).filter(\.isAutoLogged)
    }

    @Test("New fields decode, and older firmware without them still does")
    func decodesDoseTargetCurve() throws {
        let json = #"{"v":1,"pending":2,"shots":[{"id":7,"t":1764500000,"s":28.4,"y":36.2,"c":93.0,"d":20.1,"g":45,"k":120},{"id":8,"t":0,"s":31,"y":-1,"c":93.5}]}"#
        let payload = try JSONDecoder().decode(ShotQueuePayload.self, from: Data(json.utf8))
        let new = payload.shots[0], old = payload.shots[1]
        #expect(new.hasDose && new.d == 20.1 && new.g == 45 && new.hasCurve)
        #expect(!old.hasDose && !old.hasCurve && old.g == nil)
        let none = try JSONDecoder().decode(IncomingShot.self, from: Data(#"{"id":1,"t":0,"s":25,"y":36,"d":-1,"g":0,"k":0}"#.utf8))
        #expect(!none.hasDose && !none.hasCurve)
    }

    @Test("The curve parses: weight, flow, timing and first drip")
    func parsesCurve() throws {
        let data = curveBytes([(0, 0), (0, 0), (0.6, 0.4), (2.0, 1.25), (-0.3, -0.1)])
        let curve = try #require(ShotCurve(data: data))
        #expect(curve.samples.count == 5)
        #expect(curve.interval == 0.25 && curve.duration == 1.0)
        #expect(curve.samples[3].weight == 2.0 && curve.samples[3].flow == 1.25)
        #expect(curve.samples[4].weight == -0.3)
        #expect(curve.firstDrip == 0.5)
        #expect(curve.peakFlow == 1.25)
        #expect(ShotCurve(data: Data([1, 0])) == nil)                       // too short
        #expect(ShotCurve(data: data.prefix(10)) == nil)                    // truncated samples
    }

    @Test("Measured dose, target and curve land on the shot")
    func importsMeasurements() throws {
        let (container, _) = try makeStore()
        let context = container.mainContext
        let incoming = IncomingShot(id: 3, t: 1_764_500_000, s: 27, y: 44.6, c: 93, d: 20.04, g: 45, k: 3)
        let curve = curveBytes([(0, 0), (10, 2), (44.6, 0.5)])
        _ = try AutoShotImporter.importShots([incoming], curves: [3: curve], into: context)

        let shot = try #require(try autoShots(in: context).first)
        #expect(shot.dose == 20.0)
        #expect(shot.autoDoseMeasured)
        #expect(shot.targetYield == 45)
        #expect(shot.curve?.samples.count == 3)
        #expect(abs(shot.ratio - 44.6 / 20.0) < 0.001)
    }

    @Test("Without a dose reading the previous dose is used, with no target or curve")
    func importsWithoutMeasurements() throws {
        let (container, _) = try makeStore()
        let context = container.mainContext
        let incoming = IncomingShot(id: 4, t: 0, s: 27, y: 40, c: 93, d: -1, g: 0, k: 0)
        _ = try AutoShotImporter.importShots([incoming], curves: [4: Data([9, 9])], into: context)
        let shot = try #require(try autoShots(in: context).first)
        #expect(shot.dose == 18.5)
        #expect(!shot.autoDoseMeasured)
        #expect(shot.targetYield == nil)
        #expect(shot.curveData == nil)                // unparseable bytes are not kept
    }

    @Test("Brew temperature comes from the machine when it was reported, else the previous shot")
    func importsBrewTemperature() throws {
        let (container, _) = try makeStore()
        let context = container.mainContext
        _ = try AutoShotImporter.importShots([
            IncomingShot(id: 1, t: 1_764_500_000, s: 27, y: 40, c: 92.5),
            IncomingShot(id: 2, t: 1_764_500_100, s: 27, y: 40, c: 0),      // not reported
            IncomingShot(id: 3, t: 1_764_500_200, s: 27, y: 40, c: nil),    // older firmware
        ], into: context)
        let byKey = Dictionary(uniqueKeysWithValues: try autoShots(in: context).map { ($0.autoShotKey ?? "", $0) })
        #expect(byKey["1@1764500000"]?.brewTemperature == 92.5)
        // Unreported: copied from the latest espresso (the store's 94 °C one), as the logging sheet would.
        #expect(byKey["2@1764500100"]?.brewTemperature == 94)
        #expect(byKey["3@1764500200"]?.brewTemperature == 94)
    }

    @Test("Pre-brew comes from the machine: In/Out when on, zero when off, previous shot when unknown")
    func importsPreBrew() throws {
        let json = #"{"v":1,"pending":4,"shots":[{"id":1,"t":1764500000,"s":30,"y":40,"c":93,"p":1,"pi":2.5,"po":4},{"id":2,"t":1764500100,"s":30,"y":40,"c":93,"p":0},{"id":3,"t":1764500200,"s":30,"y":40,"c":93,"p":-1},{"id":4,"t":1764500300,"s":30,"y":40,"c":93}]}"#
        let payload = try JSONDecoder().decode(ShotQueuePayload.self, from: Data(json.utf8))
        let (container, _) = try makeStore()
        let context = container.mainContext
        let previous = try #require(try context.fetch(FetchDescriptor<ShotLog>()).first)
        previous.preBrewPulse = 1.5
        previous.preBrewPause = 3
        _ = try AutoShotImporter.importShots(payload.shots, into: context)

        let byKey = Dictionary(uniqueKeysWithValues: try autoShots(in: context).map { ($0.autoShotKey ?? "", $0) })
        let on = try #require(byKey["1@1764500000"])
        #expect(on.preBrewPulse == 2.5 && on.preBrewPause == 4)
        let off = try #require(byKey["2@1764500100"])
        #expect(off.preBrewPulse == 0 && off.preBrewPause == 0)
        // Unknown (offline since boot) and older firmware: copied from the previous espresso.
        for key in ["3@1764500200", "4@1764500300"] {
            let shot = try #require(byKey[key])
            #expect(shot.preBrewPulse == 1.5 && shot.preBrewPause == 3)
        }
    }

    @Test("A grind picked on the display is used; otherwise the previous shot's")
    func importsPickedGrind() throws {
        let json = #"{"v":1,"pending":2,"shots":[{"id":1,"t":1764500000,"s":30,"y":40,"c":93,"gs":1.24},{"id":2,"t":1764500100,"s":30,"y":40,"c":93}]}"#
        let payload = try JSONDecoder().decode(ShotQueuePayload.self, from: Data(json.utf8))
        let (container, _) = try makeStore()
        let context = container.mainContext
        #expect(AutoShotImporter.nextGrindBase(in: context) == 1.4)   // the store's previous shot

        _ = try AutoShotImporter.importShots(payload.shots, into: context)
        let byKey = Dictionary(uniqueKeysWithValues: try autoShots(in: context).map { ($0.autoShotKey ?? "", $0) })
        #expect(byKey["1@1764500000"]?.grindSetting == 1.2)
        #expect(byKey["2@1764500100"]?.grindSetting == 1.4)
        #expect(IncomingShot(id: 3, t: 0, s: 30, y: 40, gs: 40).pickedGrind == nil)   // out of range
    }

    @Test("Editing the dose drops the 'weighed' mark; editing other fields keeps it")
    func editClearsMeasuredDose() throws {
        let (container, bean) = try makeStore()
        let context = container.mainContext
        _ = try AutoShotImporter.importShots(
            [IncomingShot(id: 5, t: 0, s: 27, y: 44, c: 93, d: 20, g: 45, k: 0)], into: context)
        let shot = try #require(try autoShots(in: context).first)

        let keepDose = ShotLoggingViewModel(editing: shot, bean: bean)
        keepDose.yield = 45
        _ = keepDose.save(in: context)
        #expect(shot.autoDoseMeasured)

        let changeDose = ShotLoggingViewModel(editing: shot, bean: bean)
        changeDose.dose = 19.5
        _ = changeDose.save(in: context)
        #expect(!shot.autoDoseMeasured && shot.dose == 19.5)
    }

    @Test("Backups keep dose, target and curve")
    func backupRoundTrip() throws {
        let (container, _) = try makeStore()
        let curve = curveBytes([(0, 0), (36, 1.8)])
        _ = try AutoShotImporter.importShots(
            [IncomingShot(id: 6, t: 1_764_500_000, s: 27, y: 36, c: 93, d: 18, g: 36, k: 2)],
            curves: [6: curve], into: container.mainContext)
        let file = try BackupService.decode(try BackupService.exportData(from: container.mainContext))

        let fresh = try ModelContainerFactory.make(inMemory: true)
        try BackupService.restore(file, into: fresh.mainContext)
        let restored = try #require(try fresh.mainContext.fetch(FetchDescriptor<ShotLog>()).first(where: \.isAutoLogged))
        #expect(restored.autoDoseMeasured)
        #expect(restored.targetYield == 36)
        #expect(restored.curveData == curve)
    }

    @Test("The tasting target is only marked changed when moved, and only for espresso")
    func tastingTarget() throws {
        let (container, _) = try makeStore()
        let context = container.mainContext
        let shot = try #require(try context.fetch(FetchDescriptor<ShotLog>()).first)
        shot.tasteBalance = .balancedSweet

        let model = ShotTastingViewModel(shot: shot, sync: nil)
        #expect(model.offersTarget)
        #expect(model.nextTarget == 40)                // starts at this shot's yield
        #expect(!model.nextTargetEdited && !model.hasChanges)
        model.nextTarget = 42
        #expect(model.nextTargetEdited && model.hasChanges && model.canSave)
        #expect(model.save(in: context))
    }

    @Test("The first target is sent as shown; later ones only when moved")
    func firstTargetIsSent() throws {
        let (container, _) = try makeStore()
        let context = container.mainContext
        let shot = try #require(try context.fetch(FetchDescriptor<ShotLog>()).first)
        shot.tasteBalance = .balancedSweet
        let sent = SentTargets()

        // Nothing sent yet: the suggestion (this shot's yield) goes on save, untouched.
        let first = ShotTastingViewModel(shot: shot, savedTarget: nil, sendTarget: { sent.values.append($0) })
        #expect(!first.hasChanges && first.sendsTarget && first.canSave)
        #expect(first.save(in: context))
        #expect(sent.values == [40])

        // A target is already on the device: re-saving leaves it alone…
        let again = ShotTastingViewModel(shot: shot, savedTarget: 45, sendTarget: { sent.values.append($0) })
        #expect(again.nextTarget == 45 && !again.sendsTarget && !again.canSave)
        again.flavorNotes.append("Lime")
        #expect(again.save(in: context))
        #expect(sent.values == [40])

        // …until it's moved.
        let moved = ShotTastingViewModel(shot: shot, savedTarget: 45, sendTarget: { sent.values.append($0) })
        moved.nextTarget = 48
        #expect(moved.save(in: context))
        #expect(sent.values == [40, 48])
    }

    // MARK: - Migration

    @Test("Frozen V3 copies hash like V4 except ShotLog, which gained dose/target/curve")
    func frozenV3Matches() throws {
        let v3 = try #require(NSManagedObjectModel.makeManagedObjectModel(for: EspressoSchemaV3.models))
        let v4 = try #require(NSManagedObjectModel.makeManagedObjectModel(for: EspressoSchemaV4.models))
        let old = v3.entityVersionHashesByName
        let new = v4.entityVersionHashesByName
        #expect(old["CoffeeBean"] == new["CoffeeBean"])
        #expect(old["EquipmentProfile"] == new["EquipmentProfile"])
        #expect(old["ShotLog"] != new["ShotLog"])
    }

    @Test("A store written by v1.9 opens in v1.10 with auto-log data intact")
    func migratesV3Store() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("migration-v3-\(UUID().uuidString).store")
        defer {
            for suffix in ["", "-shm", "-wal"] {
                try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + suffix))
            }
        }

        do {
            let schema = Schema(versionedSchema: EspressoSchemaV3.self)
            let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url))
            let context = container.mainContext
            let bean = EspressoSchemaV3.CoffeeBean()
            bean.name = "Kenya AA"
            context.insert(bean)
            let shot = EspressoSchemaV3.ShotLog()
            shot.yield = 38.5
            shot.autoShotKey = "9@1764500000"
            shot.autoYieldMissing = true
            context.insert(shot)
            shot.bean = bean
            try context.save()
        }

        let container = try ModelContainerFactory.make(url: url)
        let shot = try #require(try container.mainContext.fetch(FetchDescriptor<ShotLog>()).first)
        #expect(shot.yield == 38.5)
        #expect(shot.autoShotKey == "9@1764500000" && shot.autoYieldMissing)
        #expect(!shot.autoDoseMeasured && shot.targetYield == nil && shot.curveData == nil)
    }
}

/// Records the targets a tasting sends to the Strumento.
@MainActor
private final class SentTargets {
    var values: [Double] = []
}
