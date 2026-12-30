import Foundation
import Testing
import SwiftData
@testable import EspressoLog

@Suite("Feed default and bags picked on the Strumento")
@MainActor
final class DisplayBagsTests {
    private let container: ModelContainer      // held for the whole test
    private var context: ModelContext { container.mainContext }
    private let kenya: CoffeeBean
    private let bombon: CoffeeBean
    private let t0 = Date(timeIntervalSince1970: 1_764_000_000)

    /// Two open bags. Kenya is active and was last brewed (slow feed, grind 1.4) before
    /// Bombón (fast dump, grind 2.9).
    init() throws {
        container = try ModelContainerFactory.make(inMemory: true)
        kenya = CoffeeBean(name: "Kenya AA", roaster: "Meron", variety: "", process: "Washed", roastDate: .now)
        bombon = CoffeeBean(name: "Finca Peñón Bombón Especial", roaster: "Meron", variety: "", process: "Natural",
                            roastDate: .now)
        kenya.createdAt = t0
        bombon.createdAt = t0.addingTimeInterval(1_000)
        bombon.bagNumber = 2
        let context = container.mainContext
        context.insert(kenya)
        context.insert(bombon)
        context.activate(kenya)
        for (bean, offset, grind, feed) in [(kenya, 2_000.0, 1.4, FeedMethod.slowFeed), (bombon, 3_000.0, 2.9, FeedMethod.fastDump)] {
            let shot = ShotLog(timestamp: t0.addingTimeInterval(offset), dose: 20, yield: 40, totalTime: 30,
                               grindSetting: grind, feedMethod: feed, brewTemperature: 93, tasteBalance: .balancedSweet)
            context.insert(shot)
            shot.bean = bean
        }
        try context.save()
    }

    private func autoShot(_ id: UInt32) throws -> ShotLog? {
        try context.fetch(FetchDescriptor<ShotLog>()).first { $0.autoShotKey?.hasPrefix("\(id)@") == true }
    }

    @Test("An auto-logged shot takes the last shot's feed, even from another bag; the grind stays the bag's")
    func autoShotFeed() throws {
        _ = try AutoShotImporter.importShots(
            [IncomingShot(id: 1, t: 1_764_010_000, s: 30, y: 40), IncomingShot(id: 2, t: 1_764_010_600, s: 30, y: 40)],
            into: context)
        for id in [UInt32(1), 2] {
            let shot = try #require(try autoShot(id))
            #expect(shot.bean === kenya)
            #expect(shot.feedMethod == .fastDump)
            #expect(shot.grindSetting == 1.4)
        }
    }

    @Test("The logging sheet starts on the last shot's feed too; editing keeps the shot's own")
    func sheetFeed() throws {
        let model = ShotLoggingViewModel(bean: kenya, equipment: nil)
        #expect(model.feedMethod == .fastDump)
        #expect(model.grindTenths == 14)
        let own = try #require(kenya.latestShot)
        #expect(ShotLoggingViewModel(editing: own, bean: kenya).feedMethod == .slowFeed)
    }

    @Test("Changing the last shot's feed carries over to the next one")
    func editedFeedCarriesOver() throws {
        let last = try #require(bombon.latestShot)
        let model = ShotLoggingViewModel(editing: last, bean: bombon)
        model.isSlowFeed = true
        #expect(model.save(in: context) != nil)
        _ = try AutoShotImporter.importShots([IncomingShot(id: 1, t: 1_764_010_000, s: 30, y: 40)], into: context)
        #expect(try autoShot(1)?.feedMethod == .slowFeed)
    }

    @Test("The display gets the open bags: active first, plain names, each with its own grind")
    func payload() throws {
        #expect(DisplayBags.payload(in: context) ==
            "1764000000\n1764000000 1.4 KENYA AA\n1764001000 2.9 FINCA PENON BOMBO #2\n")
        bombon.markFinished()
        try context.save()
        #expect(DisplayBags.payload(in: context) == "1764000000\n1764000000 1.4 KENYA AA\n")
    }

    @Test("At most four bags are sent, in one Bluetooth write, the longest unused left out")
    func payloadLimit() throws {
        for n in 1...4 {
            let bean = CoffeeBean(name: "A very long coffee name \(n)", roaster: "", variety: "", process: "",
                                  roastDate: .now, bagNumber: 12)
            bean.createdAt = t0.addingTimeInterval(10_000 + Double(n))
            context.insert(bean)
        }
        try context.save()
        let bags = DisplayBags.openBags(in: context)
        #expect(bags.count == 4)
        #expect(bags.first === kenya)                          // active, though the oldest
        #expect(!bags.contains { $0 === bombon })
        #expect(DisplayBags.payload(in: context).utf8.count <= 182)
    }

    @Test("A picked bag becomes the only active one, and the grind follows it; a finished one is ignored")
    func activatesPick() throws {
        try DisplayBags.activate(key: bombon.displayKey, in: context)
        #expect(bombon.isActive && !kenya.isActive)
        #expect(AutoShotImporter.nextGrindBase(in: context) == 2.9)

        kenya.markFinished()
        try DisplayBags.activate(key: kenya.displayKey, in: context)
        try DisplayBags.activate(key: 42, in: context)
        #expect(bombon.isActive && !kenya.isActive)
    }

    @Test("Shots go to the bag picked on the display, else to the active one")
    func shotBag() throws {
        let json = #"{"v":1,"pending":3,"shots":[{"id":1,"t":1764010000,"s":30,"y":40,"c":93},{"id":2,"t":1764010600,"s":30,"y":40,"c":93,"b":1764001000},{"id":3,"t":1764011200,"s":30,"y":40,"c":93,"b":42}]}"#
        let shots = try JSONDecoder().decode(ShotQueuePayload.self, from: Data(json.utf8)).shots
        #expect(try AutoShotImporter.importShots(shots, into: context) == .imported(count: 3, ackUpTo: 3))
        #expect(try autoShot(1)?.bean === kenya)
        #expect(try autoShot(2)?.bean === bombon)
        #expect(try autoShot(2)?.grindSetting == 2.9)
        #expect(try autoShot(3)?.bean === kenya)               // that bag no longer exists
    }

    @Test("Without an active bag, a shot with a picked bag is still imported; the rest wait")
    func pickedBagWithoutActive() throws {
        kenya.isActive = false
        try context.save()
        let picked = IncomingShot(id: 1, t: 1_764_010_000, s: 30, y: 40, b: bombon.displayKey)
        #expect(try AutoShotImporter.importShots([picked], into: context) == .imported(count: 1, ackUpTo: 1))
        let plain = IncomingShot(id: 2, t: 1_764_010_600, s: 30, y: 40)
        #expect(try AutoShotImporter.importShots([plain], into: context) == .noActiveBean)
    }
}
