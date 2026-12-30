import Foundation
import SwiftData

/// The open bags offered on the Strumento display, and the bag picked there.
///
/// Wire format (the device's `bags` characteristic). Written by the app: `"<active key>\n"`, then
/// `"<key> <grind> <NAME>\n"` per open bag. Read / notified: the key of a bag picked on the display
/// that isn't active here yet, `"0"` = none.
@MainActor
enum DisplayBags {
    /// Rows on the display. With the name length this also keeps the value inside one Bluetooth write.
    static let limit = 4
    static let nameLength = 20

    /// The active bag first, then the most recently used (or added).
    static func openBags(in context: ModelContext) -> [CoffeeBean] {
        func lastUsed(_ bean: CoffeeBean) -> Date { max(bean.createdAt, bean.latestShot?.timestamp ?? .distantPast) }
        let open = ((try? context.fetch(FetchDescriptor<CoffeeBean>())) ?? []).filter { !$0.isFinished }
        return Array(open.sorted {
            $0.isActive != $1.isActive ? $0.isActive : lastUsed($0) > lastUsed($1)
        }.prefix(limit))
    }

    static func payload(in context: ModelContext) -> String {
        var text = "\(AutoShotImporter.activeBean(in: context)?.displayKey ?? 0)\n"
        for bean in openBags(in: context) {
            let grind = AutoShotImporter.templateShot(for: bean, in: context)?.grindSetting ?? 0
            let value = String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), grind)
            text += "\(bean.displayKey) \(value) \(name(for: bean))\n"
        }
        return text
    }

    /// The display's fonts only have plain ASCII: "Finca Peñón" → "FINCA PENON".
    static func name(for bean: CoffeeBean) -> String {
        let suffix = bean.bagNumber > 1 ? " #\(bean.bagNumber)" : ""
        let latin = bean.name.applyingTransform(.toLatin, reverse: false) ?? bean.name
        let ascii = latin
            .folding(options: [.diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .uppercased()
            .unicodeScalars.filter { (0x20...0x7E).contains($0.value) }
        let plain = String(String.UnicodeScalarView(ascii)).trimmingCharacters(in: .whitespaces)
        let short = String((plain.isEmpty ? "COFFEE" : plain).prefix(nameLength - suffix.count))
        return short.trimmingCharacters(in: .whitespaces) + suffix
    }

    static func bag(withKey key: UInt32, in context: ModelContext) -> CoffeeBean? {
        guard key != 0 else { return nil }
        return ((try? context.fetch(FetchDescriptor<CoffeeBean>())) ?? []).first { $0.displayKey == key }
    }

    /// Makes the bag picked on the display the active one. A bag that is gone or finished is ignored.
    static func activate(key: UInt32, in context: ModelContext) throws {
        guard let bean = bag(withKey: key, in: context), !bean.isFinished, !bean.isActive else { return }
        context.activate(bean)
        try context.save()
    }
}

extension CoffeeBean {
    /// Identifies the bag on the display: its creation time in seconds, which backups keep too.
    var displayKey: UInt32 { UInt32(clamping: Int(createdAt.timeIntervalSince1970)) }
}
