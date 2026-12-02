import Foundation

/// Weight and flow over a shot, sampled by the Strumento from the Bookoo scale.
///
/// Wire/storage format (little-endian), as read from the device's `curve` characteristic:
/// `uint16 count, uint16 intervalMs` then `count` × `{int16 weight × 10, int16 flow × 100}`.
/// Weight is grams in the cup since the shot started; flow is the scale's own g/s reading.
struct ShotCurve: Sendable, Equatable {
    struct Sample: Sendable, Equatable, Identifiable {
        var time: Double      // seconds since paddle up
        var weight: Double    // g
        var flow: Double      // g/s
        var id: Double { time }
    }

    var interval: Double
    var samples: [Sample]

    init?(data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count >= 4 else { return nil }
        func u16(_ i: Int) -> UInt16 { UInt16(bytes[i]) | UInt16(bytes[i + 1]) << 8 }
        func i16(_ i: Int) -> Int16 { Int16(bitPattern: u16(i)) }
        let count = Int(u16(0))
        let intervalMs = Int(u16(2))
        guard count > 0, intervalMs > 0, bytes.count >= 4 + count * 4 else { return nil }
        interval = Double(intervalMs) / 1000
        samples = (0..<count).map { n in
            let o = 4 + n * 4
            return Sample(time: Double(n) * Double(intervalMs) / 1000,
                          weight: Double(i16(o)) / 10,
                          flow: Double(i16(o + 2)) / 100)
        }
    }

    var duration: Double { samples.last?.time ?? 0 }
    var peakFlow: Double { samples.map(\.flow).max() ?? 0 }

    /// First moment coffee reaches the cup (≥ 0.5 g), if it did.
    var firstDrip: Double? { samples.first { $0.weight >= 0.5 }?.time }
}

extension ShotLog {
    var curve: ShotCurve? { curveData.flatMap(ShotCurve.init(data:)) }
}
