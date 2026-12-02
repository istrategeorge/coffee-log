import Charts
import SwiftUI

/// Weight in the cup (with the target, if one was set) and the scale's flow over the shot, as
/// recorded by the Strumento. Two small charts on a shared time axis: flow tells you how the shot
/// ran (fast start = channeling, flat = choked), weight where it ended up.
struct ShotCurveChart: View {
    let curve: ShotCurve
    var target: Double?

    private var maxTime: Double { max(curve.duration, 1) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Weight")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Palette.inkSecondary)
                Spacer()
                if let drip = curve.firstDrip {
                    Text("first drip \(drip, format: .number.precision(.fractionLength(1))) s")
                        .font(.mono(.caption2))
                        .foregroundStyle(Palette.inkSecondary)
                }
            }
            Chart {
                ForEach(curve.samples) { s in
                    AreaMark(x: .value("Time", s.time), y: .value("Weight", max(0, s.weight)))
                        .foregroundStyle(Palette.accent.opacity(0.15))
                    LineMark(x: .value("Time", s.time), y: .value("Weight", max(0, s.weight)))
                        .foregroundStyle(Palette.accent)
                        .lineStyle(StrokeStyle(lineWidth: 2))
                }
                if let target {
                    RuleMark(y: .value("Target", target))
                        .foregroundStyle(Palette.ink.opacity(0.5))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        .annotation(position: .top, alignment: .leading) {
                            Text("target \(target, format: .number.precision(.fractionLength(0...1))) g")
                                .font(.mono(.caption2))
                                .foregroundStyle(Palette.inkSecondary)
                        }
                }
            }
            .chartXScale(domain: 0...maxTime)
            .chartXAxis(.hidden)
            .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) }
            .frame(height: 110)

            Text("Flow (g/s)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Palette.inkSecondary)
            Chart(curve.samples) { s in
                LineMark(x: .value("Time", s.time), y: .value("Flow", max(0, s.flow)))
                    .foregroundStyle(Palette.inkSecondary)
                    .interpolationMethod(.monotone)
            }
            .chartXScale(domain: 0...maxTime)
            .chartXAxis {
                AxisMarks(values: .stride(by: 10)) { value in
                    AxisGridLine()
                    AxisValueLabel { if let t = value.as(Double.self) { Text("\(Int(t)) s") } }
                }
            }
            .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) }
            .frame(height: 80)
        }
        .padding(16)
        .paperCard()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Shot curve")
        .accessibilityValue(accessibilitySummary)
    }

    private var accessibilitySummary: String {
        let end = curve.samples.last?.weight ?? 0
        var parts = ["\(Int(end.rounded())) grams in \(Int(curve.duration.rounded())) seconds",
                     "peak flow \(String(format: "%.1f", curve.peakFlow)) grams per second"]
        if let drip = curve.firstDrip { parts.append("first drip at \(Int(drip.rounded())) seconds") }
        return parts.joined(separator: ", ")
    }
}
