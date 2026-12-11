import SwiftUI
import SwiftData

/// Moves brews logged on the wrong bag to another one. Opens with the long-pressed brew picked;
/// any other brews of the same bag can be added. Shows what each bag will have left.
struct MoveShotsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Query(sort: \CoffeeBean.createdAt, order: .reverse) private var allBags: [CoffeeBean]

    let source: CoffeeBean

    @State private var selected: Set<PersistentIdentifier>
    @State private var destinationID: PersistentIdentifier?
    @State private var didMove = false

    init(shot: ShotLog, from source: CoffeeBean) {
        self.source = source
        _selected = State(initialValue: [shot.persistentModelID])
    }

    /// Open bags first (the active one on top), then finished ones.
    private var destinations: [CoffeeBean] {
        allBags
            .filter { $0.persistentModelID != source.persistentModelID }
            .sorted { lhs, rhs in
                if lhs.isActive != rhs.isActive { return lhs.isActive }
                if lhs.isFinished != rhs.isFinished { return !lhs.isFinished }
                return lhs.createdAt > rhs.createdAt
            }
    }

    private var destination: CoffeeBean? {
        destinations.first { $0.persistentModelID == destinationID }
    }

    private var shots: [ShotLog] { source.shotsNewestFirst }

    private var chosen: [ShotLog] {
        shots.filter { selected.contains($0.persistentModelID) }
    }

    private var movedGrams: Double { chosen.reduce(0) { $0 + $1.dose } }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    destinationSection
                    if let destination, !chosen.isEmpty {
                        impactSection(to: destination)
                    }
                    brewsSection
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .paperBackground()
            .navigationTitle("Move Brews")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Palette.paper, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .foregroundStyle(Palette.ink)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Move", action: move)
                        .fontWeight(.bold)
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                        .disabled(chosen.isEmpty || destination == nil)
                }
            }
            .sensoryFeedback(.success, trigger: didMove)
            .onAppear {
                if destinationID == nil { destinationID = destinations.first?.persistentModelID }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Palette.paper)
    }

    // MARK: Sections

    private var destinationSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Move to")
                .padding(.horizontal, 4)
            if destinations.isEmpty {
                Text("Add the bag these brews came from first.")
                    .font(.subheadline)
                    .foregroundStyle(Palette.inkSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .paperCard(cornerRadius: 14)
            } else {
                Picker("Bag", selection: $destinationID) {
                    ForEach(destinations) { bag in
                        Text(Self.label(for: bag)).tag(Optional(bag.persistentModelID))
                    }
                }
                .pickerStyle(.menu)
                .tint(Palette.accent)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .paperCard(cornerRadius: 14)
            }
        }
    }

    private func impactSection(to destination: CoffeeBean) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Bags after the move")
                .padding(.horizontal, 4)
            VStack(spacing: 12) {
                impactRow(source, change: -movedGrams)
                Rectangle().fill(Palette.track).frame(height: 1)
                impactRow(destination, change: movedGrams)
            }
            .padding(16)
            .paperCard()
        }
    }

    private func impactRow(_ bag: CoffeeBean, change: Double) -> some View {
        let before = bag.remaining(adding: 0)
        let after = bag.remaining(adding: change)
        return VStack(alignment: .leading, spacing: 4) {
            Text(Self.label(for: bag))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Palette.ink)
                .lineLimit(1)
            if bag.isFinished {
                Text("Finished · stays at 0 g left")
                    .font(.mono(.caption))
                    .foregroundStyle(Palette.inkSecondary)
            } else {
                Text("\(before.grams.fixed(0)) g → \(after.grams.fixed(0)) g left · ~\(before.shots) → ~\(after.shots) shots")
                    .font(.mono(.caption))
                    .foregroundStyle(Palette.inkSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var brewsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                SectionLabel("Brews on \(source.name)")
                Spacer()
                Text("\(chosen.count) picked · \(movedGrams.fixed(1)) g")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Palette.inkSecondary)
            }
            .padding(.horizontal, 4)

            VStack(spacing: 0) {
                ForEach(Array(shots.enumerated()), id: \.element.persistentModelID) { index, shot in
                    if index > 0 {
                        Rectangle().fill(Palette.track).frame(height: 1)
                    }
                    brewRow(shot)
                }
            }
            .paperCard()
        }
    }

    private func brewRow(_ shot: ShotLog) -> some View {
        let id = shot.persistentModelID
        let isOn = selected.contains(id)
        return Button {
            withAnimation(.snappy) {
                if isOn { selected.remove(id) } else { selected.insert(id) }
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isOn ? Palette.accent : Palette.inkSecondary)
                    .contentTransition(.symbolEffect(.replace))
                VStack(alignment: .leading, spacing: 2) {
                    Text(shot.timestamp.formatted(date: .abbreviated, time: .shortened))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Palette.ink)
                    Text(ShotFormatter.headline(dose: shot.dose, yield: shot.yield,
                                                time: shot.totalTime, method: shot.brewMethod))
                        .font(.mono(.caption))
                        .foregroundStyle(Palette.inkSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .sensoryFeedback(.selection, trigger: isOn)
    }

    // MARK: Actions

    private func move() {
        guard let destination, !chosen.isEmpty else { return }
        ShotTransfer.move(chosen, to: destination)
        try? context.save()
        didMove.toggle()
        dismiss()
    }

    static func label(for bag: CoffeeBean) -> String {
        var parts = [bag.name + (bag.bagNumber > 1 ? " #\(bag.bagNumber)" : "")]
        if !bag.roaster.isEmpty { parts.append(bag.roaster) }
        if bag.isActive { parts.append("Active") } else if bag.isFinished { parts.append("Finished") }
        return parts.joined(separator: " · ")
    }
}
