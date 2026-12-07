import AudioRepairCore
import SwiftUI

struct StemGainControls: View {
    @Binding var adjustment: StemBalanceAdjustment?
    var preview: ((StemBalanceAdjustment?) -> Void)? = nil
    @Environment(\.isEnabled) private var isEnabled
    @State private var draft: StemBalanceAdjustment?
    @State private var expanded = false

    private var shown: StemBalanceAdjustment { draft ?? adjustment ?? StemBalanceAdjustment() }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded.withoutExpansionAnimation) {
            VStack(alignment: .leading, spacing: 6) {
                gainSliders
                Button("Reset Gains", action: reset)
                    .buttonStyle(.borderless)
                    .disabled(shown.isNeutral)
                    .help("Return all four stems to +0 dB.")
            }
            .padding(.top, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            let summary = shown.isNeutral ? "All gains +0 dB" : shown.activeStems.map {
                "\($0.label) \(StemBalanceAdjustment.gainLabel(shown[$0]))"
            }.joined(separator: " · ")
            VStack(alignment: .leading, spacing: 2) {
                Text("Stem Balance").fontWeight(.semibold)
                Text(summary).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        }
        .help("Stem gains are applied together in one Demucs pass.")
        .controlSize(.small)
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var gainSliders: some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
            ForEach(StemBalanceAdjustment.Stem.allCases, id: \.self) { stem in
                GridRow {
                    Text(stem.label).accessibilityHidden(true)
                    Slider(value: gain(for: stem), in: sliderRange, step: 1, onEditingChanged: editingChanged) {
                        Text("\(stem.label) gain")
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("stem-gain-\(stem.rawValue)")
                    .accessibilityValue(Text(StemBalanceAdjustment.gainLabel(shown[stem])))
                    .simultaneousGesture(TapGesture(count: 2).onEnded { reset(stem) })
                    .accessibilityAction(named: Text("Reset to 0 dB")) { reset(stem) }
                    .frame(minWidth: 100, idealWidth: 180, maxWidth: 240, alignment: .leading)
                    .help("Adjust the estimated \(stem.rawValue) stem. Double-click to return to +0 dB.")
                    Text(StemBalanceAdjustment.gainLabel(shown[stem]))
                        .monospacedDigit()
                        .frame(width: 52, alignment: .trailing)
                        .accessibilityHidden(true)
                }
            }
        }
    }

    private var sliderRange: ClosedRange<Double> {
        let range = StemBalanceAdjustment.gainRange
        return Double(range.lowerBound)...Double(range.upperBound)
    }

    private func gain(for stem: StemBalanceAdjustment.Stem) -> Binding<Double> {
        Binding(get: { Double(shown[stem]) }, set: { value in
            var edited = shown
            edited[stem] = Int(value.rounded())
            if draft == nil { commit(edited) }
            else if draft != edited {
                draft = edited
                preview?(edited.isNeutral ? nil : edited)
            }
        })
    }

    private func editingChanged(_ editing: Bool) {
        if editing {
            draft = shown
        } else if let draft {
            self.draft = nil
            commit(draft)
        }
    }

    private func reset() {
        draft = nil
        commit(StemBalanceAdjustment())
    }

    private func reset(_ stem: StemBalanceAdjustment.Stem) {
        guard isEnabled else { return }
        var gains = shown
        gains[stem] = 0
        draft = nil
        commit(gains)
    }

    private func commit(_ gains: StemBalanceAdjustment) {
        let updated = gains.isNeutral ? nil : gains
        adjustment = updated
    }
}
