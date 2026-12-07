import AudioRepairCore
import SwiftUI

struct RepairStrengthSlider: View {
    let title: String
    @Binding var amount: RepairStrength
    var preview: ((RepairStrength) -> Void)? = nil
    @Environment(\.isEnabled) private var isEnabled
    @State private var draft: RepairStrength?

    var body: some View {
        let shown = draft ?? amount
        VStack(alignment: .leading, spacing: 2) {
            LabeledContent(title, value: shown.label)
                .accessibilityHidden(true)
            Slider(value: Binding(get: { Double(shown.rawValue) }, set: { value in
                guard let step = RepairStrength(rawValue: Int(value.rounded())) else { return }
                if draft == nil { amount = step }
                else if draft != step {
                    draft = step
                    preview?(step)
                }
            }), in: 0...4, step: 1) {
                Text("\(title) strength")
            } minimumValueLabel: {
                Text("Min")
            } maximumValueLabel: {
                Text("Max")
            } onEditingChanged: { editing in
                if editing { draft = amount }
                else if let draft { self.draft = nil; amount = draft }
            }
            .accessibilityIdentifier("repair-strength-\(title)")
            .accessibilityValue(shown.label)
            .simultaneousGesture(TapGesture(count: 2).onEnded { reset() })
            .accessibilityAction(named: Text("Reset to Minimum"), reset)
            .help("Regular is the default. Double-click to set the strength to Min.")
        }
        .frame(maxWidth: 330, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func reset() {
        guard isEnabled else { return }
        draft = nil
        amount = .minimum
    }
}
