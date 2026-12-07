import AudioRepairCore
import SwiftUI

struct ManualEQControls: View {
    @Binding var bands: [StageResults.Band]?
    let preview: ([StageResults.Band]) -> Void
    @State private var expanded = false

    private var values: [StageResults.Band] {
        Recipe.defaultManualEQ.enumerated().map { index, fallback in
            bands.flatMap { $0.indices.contains(index) ? $0[index] : nil } ?? fallback
        }
    }

    var body: some View {
        DisclosureGroup("Manual EQ", isExpanded: $expanded.withoutExpansionAnimation) {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 7) {
                GridRow {
                    Text("Frequency (Hz)").gridColumnAlignment(.leading)
                    Text("Gain (dB)").gridColumnAlignment(.leading)
                    Text("Q").gridColumnAlignment(.leading)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
                ForEach(Recipe.defaultManualEQ.indices, id: \.self) { index in
                    ManualEQBandControls(index: index, band: Binding(get: { values[index] }, set: {
                        bands = replacing(index, with: $0)
                    })) { band in
                        preview(replacing(index, with: band))
                    }
                }
            }
            .controlSize(.small)
            .padding(.top, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func replacing(_ index: Int, with band: StageResults.Band) -> [StageResults.Band] {
        var edited = values
        edited[index] = band
        return edited
    }
}

private struct ManualEQBandControls: View {
    let index: Int
    @Binding var band: StageResults.Band
    let preview: (StageResults.Band) -> Void
    @Environment(\.isEnabled) private var isEnabled
    @State private var draftGain: Double?

    var body: some View {
        GridRow {
            TextField("Band \(index + 1) frequency", value: Binding(get: { band.frequency }, set: { frequency in
                band = .init(frequency: min(22_000, max(20, frequency)), gain_db: band.gain_db, q: band.q)
            }), format: .number.precision(.fractionLength(0...1)))
            .labelsHidden()
            .accessibilityIdentifier("manual-eq-frequency-\(index)")
            .frame(width: 74)

            HStack(spacing: 6) {
                Slider(value: Binding(get: { draftGain ?? band.gain_db }, set: changeGain),
                       in: -12...12, step: 0.5, onEditingChanged: editingGain) {
                    Text("Band \(index + 1) gain")
                }
                .labelsHidden()
                .accessibilityIdentifier("manual-eq-gain-\(index)")
                .accessibilityValue(Text(gainLabel))
                .simultaneousGesture(TapGesture(count: 2).onEnded { resetGain() })
                .accessibilityAction(named: Text("Reset to 0 dB"), resetGain)
                .help("Double-click to return to 0 dB.")
                .frame(minWidth: 65, idealWidth: 120, maxWidth: 160)
                Text(gainLabel).monospacedDigit().frame(width: 45, alignment: .trailing)
                    .accessibilityHidden(true)
            }

            TextField("Band \(index + 1) Q", value: Binding(get: { band.q }, set: { q in
                band = .init(frequency: band.frequency, gain_db: band.gain_db, q: min(12, max(0.1, q)))
            }), format: .number.precision(.fractionLength(0...2)))
            .labelsHidden()
            .frame(width: 49)
        }
    }

    private var gainLabel: String {
        (draftGain ?? band.gain_db).formatted(.number.precision(.fractionLength(0...1)).sign(strategy: .always()))
    }

    private func withGain(_ gain: Double) -> StageResults.Band {
        .init(frequency: band.frequency, gain_db: gain, q: band.q)
    }

    private func changeGain(_ gain: Double) {
        if draftGain == nil {
            band = withGain(gain)
        } else if draftGain != gain {
            draftGain = gain
            preview(withGain(gain))
        }
    }

    private func editingGain(_ editing: Bool) {
        if editing { draftGain = band.gain_db }
        else if let gain = draftGain {
            draftGain = nil
            band = withGain(gain)
        }
    }

    private func resetGain() {
        guard isEnabled else { return }
        draftGain = nil
        band = withGain(0)
    }
}
