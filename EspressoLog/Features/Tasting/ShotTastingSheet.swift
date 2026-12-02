import SwiftUI
import SwiftData

/// "How was the cup?" Opened from a saved brew to update flow, balance, notes and the next tweak
/// once the cup is finished. The recipe is shown for context; "Edit Recipe" opens the full editor
/// for grind, dose, yield, time and the rest.
struct ShotTastingSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context

    @State private var model: ShotTastingViewModel
    @State private var newTag = ""
    @State private var didSave = false
    @State private var isEditingRecipe = false
    /// The brew as it was when the full editor opened, to tell whether it saved anything.
    @State private var beforeRecipeEdit: SavedState?

    private struct SavedState: Equatable {
        var snapshot: ShotSnapshot
        var flavorNotes: [String]
        var tweak: String?

        init(_ shot: ShotLog) {
            snapshot = shot.snapshot
            flavorNotes = shot.flavorNotes
            tweak = shot.actionableNextTweak
        }
    }

    init(shot: ShotLog) {
        _model = State(initialValue: ShotTastingViewModel(shot: shot))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    recipeSummary
                    if let curve = model.shot.curve {
                        ShotCurveChart(curve: curve, target: model.shot.targetYield)
                    }
                    flowSection
                    balanceSection
                    insightsSection
                    flavorSection
                    tweakSection
                    if model.offersTarget {
                        targetSection
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .animation(.snappy, value: model.insights)
            }
            .scrollDismissesKeyboard(.interactively)
            .paperBackground()
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Palette.paper, for: .navigationBar)
            .toolbar { toolbarContent }
            .sensoryFeedback(.success, trigger: didSave)
            .sheet(isPresented: $isEditingRecipe, onDismiss: recipeEditorClosed) {
                if let bean = model.shot.bean {
                    ShotLoggingSheetView(editing: model.shot, bean: bean)
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Palette.paper)
        .interactiveDismissDisabled(model.hasChanges)
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Cancel") { dismiss() }
                .foregroundStyle(Palette.ink)
        }
        ToolbarItem(placement: .principal) {
            VStack(spacing: 1) {
                Text("How was the cup?")
                    .font(.headline)
                    .foregroundStyle(Palette.ink)
                Text(model.shot.bean?.name ?? model.method.label)
                    .font(.caption)
                    .foregroundStyle(Palette.inkSecondary)
                    .lineLimit(1)
            }
        }
        ToolbarItem(placement: .confirmationAction) {
            Button("Save", action: save)
                .fontWeight(.bold)
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .disabled(!model.canSave)
        }
    }

    // MARK: Sections

    private var recipeSummary: some View {
        let shot = model.shot
        return HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("Day \(shot.restDaysAtBrew) · \(shot.timestamp, format: .dateTime.day().month(.abbreviated).hour().minute())")
                        .font(.footnote)
                        .foregroundStyle(Palette.inkSecondary)
                    BrewMethodBadge(method: shot.brewMethod, dripper: shot.dripper)
                    if shot.isAutoLogged {
                        AutoLogBadge(yieldMissing: shot.autoYieldMissing)
                    }
                }
                Text(ShotFormatter.headline(dose: shot.dose, yield: shot.yield, time: shot.totalTime, method: shot.brewMethod))
                    .font(.mono(.body, weight: .semibold))
                    .foregroundStyle(Palette.ink)
                Text(shot.notebookLine)
                    .font(.mono(.caption))
                    .foregroundStyle(Palette.inkSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                if let measured = autoMeasuredLine(shot) {
                    Text(measured)
                        .font(.caption)
                        .foregroundStyle(Palette.inkSecondary)
                }
            }
            Spacer(minLength: 0)
            if shot.bean != nil {
                Button {
                    beforeRecipeEdit = SavedState(shot)
                    isEditingRecipe = true
                } label: {
                    Label("Edit", systemImage: "slider.horizontal.3")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12)
                        .frame(minHeight: 36)
                }
                .buttonStyle(PaperButtonStyle(kind: .inset, cornerRadius: 18))
                .accessibilityLabel("Edit recipe: grind, dose, yield, time and more")
            }
        }
        .padding(16)
        .paperCard()
    }

    private var flowSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel(model.method == .pourOver ? "Drawdown & Bed" : "Flow")
                .padding(.horizontal, 4)
            FlowPicker(method: model.method, selection: $model.flowQuality)
        }
    }

    private var balanceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel("Balance")
                .padding(.horizontal, 4)
            BalanceSegmentedControl(selection: $model.tasteBalance)
        }
    }

    @ViewBuilder
    private var insightsSection: some View {
        let insights = model.insights
        if !insights.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                SectionLabel("Insights")
                    .padding(.horizontal, 4)
                ForEach(insights) { insight in
                    InsightCallout(insight: insight)
                        .transition(.opacity.combined(with: .scale(scale: 0.97)))
                }
            }
        }
    }

    private var flavorSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Flavor Notes")
                .padding(.horizontal, 4)
            FlowLayout(spacing: 8) {
                ForEach(allTags, id: \.self) { tag in
                    TagChip(title: tag, isSelected: model.flavorNotes.contains(tag)) {
                        model.toggleTag(tag)
                    }
                }
            }
            HStack {
                Image(systemName: "plus.circle")
                    .foregroundStyle(Palette.inkSecondary)
                TextField("Add note…", text: $newTag)
                    .submitLabel(.done)
                    .onSubmit {
                        model.addTag(newTag)
                        newTag = ""
                    }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 48)
            .paperCard(cornerRadius: 14)
        }
    }

    private var allTags: [String] {
        let extra = model.flavorNotes.filter { !model.flavorSuggestions.contains($0) }
        return model.flavorSuggestions + extra
    }

    private var tweakSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Next Tweak")
                .padding(.horizontal, 4)
            TextField("e.g. Go coarser +0.5", text: $model.nextTweak, axis: .vertical)
                .lineLimit(1...3)
                .padding(14)
                .paperCard(cornerRadius: 14)

            let suggestions = model.suggestedTweaks
            if !suggestions.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(suggestions, id: \.self) { tweak in
                            TagChip(title: tweak, isSelected: model.nextTweak.contains(tweak)) {
                                model.applyTweak(tweak)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                .scrollIndicators(.hidden)
            }
        }
        .padding(.bottom, 8)
    }

    /// What the Strumento measured itself, e.g. "Dose weighed · target 50 g".
    private func autoMeasuredLine(_ shot: ShotLog) -> String? {
        var parts: [String] = []
        if shot.autoDoseMeasured { parts.append("Dose weighed") }
        if let target = shot.targetYield {
            parts.append("target \(target.formatted(.number.precision(.fractionLength(0...1)))) g")
        }
        guard !parts.isEmpty else { return nil }
        var line = parts.joined(separator: " · ")
        line.replaceSubrange(line.startIndex...line.startIndex, with: line.prefix(1).uppercased())
        return line
    }

    private var targetSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Next Shot Target")
                .padding(.horizontal, 4)
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(model.nextTarget.formatted(.number.precision(.fractionLength(0)))) g")
                        .font(.mono(.title3, weight: .semibold))
                        .foregroundStyle(Palette.ink)
                        .contentTransition(.numericText(value: model.nextTarget))
                    Text("The Strumento buzzes when the cup is about to reach it.")
                        .font(.caption)
                        .foregroundStyle(Palette.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Stepper("Target yield", value: $model.nextTarget,
                        in: ShotTastingViewModel.targetRange, step: 1)
                    .labelsHidden()
            }
            .padding(14)
            .paperCard(cornerRadius: 14)
            .animation(.snappy, value: model.nextTarget)
        }
        .padding(.bottom, 8)
    }

    // MARK: Actions

    /// The full editor also covers flow, balance, notes and tweak, so after it saves, start this
    /// sheet over from the saved brew instead of keeping a now-stale draft.
    private func recipeEditorClosed() {
        let shot = model.shot
        if SavedState(shot) != beforeRecipeEdit {
            model = ShotTastingViewModel(shot: shot)
        }
        beforeRecipeEdit = nil
    }

    private func save() {
        // Pick up a note still sitting in the field.
        if !newTag.isEmpty {
            model.addTag(newTag)
            newTag = ""
        }
        guard model.save(in: context) else { return }
        didSave.toggle()
        dismiss()
    }
}

#Preview(traits: .sampleData) {
    @Previewable @Query(sort: \ShotLog.timestamp, order: .reverse) var shots: [ShotLog]

    Color.clear.sheet(isPresented: .constant(true)) {
        if let shot = shots.first {
            ShotTastingSheet(shot: shot)
        }
    }
}
