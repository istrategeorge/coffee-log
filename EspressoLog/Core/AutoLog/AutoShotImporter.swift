import Foundation
import SwiftData

/// One finished shot as reported by the Strumento display (Core2) over Bluetooth.
///
/// Wire format (the device's `shots` characteristic):
/// `{"v":1,"pending":N,"shots":[{"id":7,"t":1764500000,"s":28.4,"y":36.2,"c":93.0}, …]}`
/// - `id`: device shot number, increasing, never reused
/// - `t`: shot start, UTC seconds; `0` when the device clock wasn't set
/// - `s`: shot time (s) from the machine; `y`: yield (g) from the scale, `-1` = no reading
/// - `c`: coffee boiler target (°C) at the time; `0` when the machine hadn't reported it
/// - `d`: dose (g) weighed on the scale before the shot, `-1` = none (firmware with dose capture)
/// - `g`: target yield (g) in force, `0` = none
/// - `k`: samples in the shot's curve, read separately before acknowledging; `0` = none
/// - `p`: pre-brew mode in force: `0` off, `1` pre-brewing, `2` pre-infusion, `-1` = unknown
/// - `pi` / `po`: pre-brew seconds In / Out (the machine's names), sent when `p` is 1 or 2
/// - `gs`: grind setting picked on the display for this shot; absent = not picked
/// - `b`: bag picked on the display (`CoffeeBean.displayKey`) that wasn't active in the app yet when
///   the shot was pulled; absent = the active bag
struct IncomingShot: Codable, Sendable, Equatable {
    var id: UInt32
    var t: UInt32
    var s: Double
    var y: Double
    var c: Double?
    var d: Double?
    var g: Double?
    var k: Int?
    var p: Int?
    var pi: Double?
    var po: Double?
    var gs: Double?
    var b: UInt32?

    var hasYield: Bool { y > 0 }
    var hasDose: Bool { (d ?? -1) > 0 }
    var hasCurve: Bool { (k ?? 0) > 0 }
    /// The machine's pre-brew as (pulse, pause) seconds — its In and Out — or (0, 0) when off;
    /// `nil` when the device didn't know it.
    var preBrew: (pulse: Double, pause: Double)? {
        func seconds(_ value: Double?) -> Double {
            (min(max(value ?? 0, 0), 30) * 10).rounded() / 10
        }
        switch p {
        case 0: return (0, 0)
        case 1, 2: return (seconds(pi), seconds(po))
        default: return nil
        }
    }

    /// The grind picked on the display for this shot, when one was.
    var pickedGrind: Double? {
        guard let gs, (0...16).contains(gs) else { return nil }
        return (gs * 10).rounded() / 10
    }

    /// The machine's brew temperature setting, when the device knew it.
    var brewTemperature: Double? {
        guard let c, (80...100).contains(c) else { return nil }
        return (c * 10).rounded() / 10
    }

    /// Stable across re-reads and app reinstalls of the same queue.
    var key: String { "\(id)@\(t)" }

    func startDate(fallback: Date) -> Date {
        t > 0 ? Date(timeIntervalSince1970: TimeInterval(t)) : fallback
    }
}

struct ShotQueuePayload: Codable, Sendable {
    var v: Int
    var pending: Int
    var shots: [IncomingShot]
}

/// Turns device shots into `ShotLog`s: time, yield, brew temperature, pre-brew (and dose and grind,
/// when weighed / picked on the display) from the device, everything else copied from the bag's previous
/// espresso (same template the logging sheet would pre-fill), except the feed: that is a habit, not part
/// of a coffee's recipe, so it follows the last espresso of any bag. Tasting fields are left
/// for the "taste after the cup" flow.
@MainActor
enum AutoShotImporter {
    enum Outcome: Equatable {
        /// Saved (or already present); safe to acknowledge up to `ackUpTo` on the device.
        case imported(count: Int, ackUpTo: UInt32?)
        /// No active coffee bag to attach shots to: keep them queued on the device.
        case noActiveBean
    }

    /// - Parameter curves: curve bytes per device shot id, fetched before importing.
    static func importShots(
        _ shots: [IncomingShot],
        curves: [UInt32: Data] = [:],
        into context: ModelContext,
        now: Date = .now
    ) throws -> Outcome {
        guard !shots.isEmpty else { return .imported(count: 0, ackUpTo: nil) }
        let active = activeBean(in: context)
        let bags = shots.map { shot in shot.b.flatMap { DisplayBags.bag(withKey: $0, in: context) } ?? active }
        let equipment = activeEquipment(in: context)
        // Before the loop: each new shot copies it, so it stays the last one used.
        let lastFeed = context.lastFeedMethod(for: .espresso)

        var created = 0
        for (incoming, bag) in zip(shots, bags).sorted(by: { $0.0.id < $1.0.id }) {
            // Shots before this one are saved but not acknowledged; the next read skips them.
            guard let bean = bag else {
                try context.save()
                return .noActiveBean
            }
            let key = incoming.key
            if try isImported(incoming, in: context) { continue }

            let timestamp = incoming.startDate(fallback: now)
            let template = templateShot(for: bean, in: context)?.snapshot
            let shot = ShotLog(
                timestamp: timestamp,
                brewMethod: .espresso,
                dose: incoming.hasDose ? ((incoming.d ?? 0) * 10).rounded() / 10 : (template?.dose ?? 18.0),
                yield: incoming.hasYield ? (incoming.y * 10).rounded() / 10 : (template?.yield ?? 36.0),
                totalTime: (incoming.s * 10).rounded() / 10,
                grindSetting: incoming.pickedGrind ?? template?.grindSetting ?? 1.0,
                grinderZeroOffset: template?.grinderZeroOffset ?? equipment?.grinderZeroOffset ?? 0,
                grinderRPM: template?.grinderRPM,
                feedMethod: lastFeed ?? .slowFeed,
                brewTemperature: incoming.brewTemperature ?? template?.brewTemperature ?? 93.0,
                preBrewPulse: incoming.preBrew?.pulse ?? template?.preBrewPulse ?? 0,
                preBrewPause: incoming.preBrew?.pause ?? template?.preBrewPause ?? 0,
                flowQuality: template?.flowQuality ?? .smoothCone,
                tasteBalance: template?.tasteBalance ?? .balancedSweet,
                restDaysAtBrew: bean.restDays(on: timestamp)
            )
            shot.autoShotKey = key
            shot.autoYieldMissing = !incoming.hasYield
            shot.autoDoseMeasured = incoming.hasDose
            if let g = incoming.g, g > 0 { shot.targetYield = g }
            shot.curveData = curves[incoming.id].flatMap { ShotCurve(data: $0) != nil ? $0 : nil }
            context.insert(shot)
            shot.bean = bean
            shot.equipment = equipment
            created += 1
        }
        try context.save()
        return .imported(count: created, ackUpTo: shots.map(\.id).max())
    }

    /// The grind the next auto-logged shot would copy: what the display offers its picks around.
    static func nextGrindBase(in context: ModelContext) -> Double? {
        guard let bean = activeBean(in: context),
              let template = templateShot(for: bean, in: context) else { return nil }
        return template.grindSetting
    }

    /// Already saved (de-duplication across re-reads of the device queue).
    static func isImported(_ incoming: IncomingShot, in context: ModelContext) throws -> Bool {
        let key = incoming.key
        var existing = FetchDescriptor<ShotLog>(predicate: #Predicate { $0.autoShotKey == key })
        existing.fetchLimit = 1
        return try context.fetchCount(existing) > 0
    }

    // MARK: Lookups

    static func activeBean(in context: ModelContext) -> CoffeeBean? {
        var descriptor = FetchDescriptor<CoffeeBean>(predicate: #Predicate { $0.isActive })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    static func activeEquipment(in context: ModelContext) -> EquipmentProfile? {
        var descriptor = FetchDescriptor<EquipmentProfile>(predicate: #Predicate { $0.isActive })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    /// This bag's last espresso → the same coffee's previous bag → any espresso.
    static func templateShot(for bean: CoffeeBean, in context: ModelContext) -> ShotLog? {
        if let latest = bean.latestShot(for: .espresso) { return latest }
        let beans = (try? context.fetch(FetchDescriptor<CoffeeBean>())) ?? []
        if let previousBag = beans
            .filter({ $0.isSameCoffee(as: bean) })
            .compactMap({ $0.latestShot(for: .espresso) })
            .max(by: { $0.timestamp < $1.timestamp }) {
            return previousBag
        }
        let espresso = BrewMethod.espresso.rawValue
        var any = FetchDescriptor<ShotLog>(
            predicate: #Predicate { $0.brewMethodRaw == espresso },
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
        )
        any.fetchLimit = 1
        return try? context.fetch(any).first
    }
}
