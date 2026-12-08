import AudioRepairCore
import SwiftUI

struct RepairDisclosures {
    var strength = false
    var stems = false
    var manualEQ = false
}

struct RecipeControls: View {
    enum Scope {
        case all, quick, advanced
    }

    @Binding var recipe: Recipe
    @Binding var disclosures: RepairDisclosures
    var scope: Scope = .all
    var preview: ((Recipe) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if scope != .advanced {
                HStack(spacing: 15) {
                    Toggle("Restore", isOn: $recipe.restore)
                        .help("Repair codec damage with Apollo before mixing or EQ.")
                    Toggle("Balance", isOn: $recipe.balance)
                        .help("Correct sustained shifts in the stereo balance.")
                    Toggle("Auto EQ", isOn: $recipe.autoEQ)
                        .help("Apply recording-specific EQ and de-essing to the resulting mix.")
                }
                .toggleStyle(.checkbox)
            }
            if scope != .quick {
                advancedRepairs
            }
            if scope != .advanced {
                Toggle("Noise Reduction", isOn: Binding(get: { recipe.noiseReductionDB != nil }, set: {
                    recipe.noiseReductionDB = $0 ? Recipe.defaultNoiseReductionDB : nil
                }))
                .toggleStyle(.checkbox)
                .help("Reduce steady noise. Use a noise-only passage to match the recording’s noise floor.")
            }
            if scope != .quick, let amount = recipe.noiseReductionDB {
                Stepper("Maximum reduction · \(amount) dB", value: Binding(get: {
                    recipe.noiseReductionDB ?? Recipe.defaultNoiseReductionDB
                }, set: { recipe.noiseReductionDB = $0 }), in: Recipe.noiseReductionRange)
                    .controlSize(.small)
                    .font(.callout)
            }
        }
    }

    @ViewBuilder private var advancedRepairs: some View {
        if recipe.balance || recipe.autoEQ {
            strength
        }
        StemGainControls(adjustment: $recipe.stemBalance, expanded: $disclosures.stems) { adjustment in
            var draft = recipe
            draft.stemBalance = adjustment
            preview?(draft)
        }
        if !recipe.autoEQ {
            ManualEQControls(bands: $recipe.manualEQ, expanded: $disclosures.manualEQ) { bands in
                var draft = recipe
                draft.manualEQ = bands
                preview?(draft)
            }
        }
    }

    private var strength: some View {
        DisclosureGroup(isExpanded: $disclosures.strength.withoutExpansionAnimation) {
            VStack(alignment: .leading, spacing: 6) {
                if recipe.balance {
                    RepairStrengthSlider(title: "Balance", amount: $recipe.balanceAmount) { amount in
                        var draft = recipe
                        draft.balanceAmount = amount
                        preview?(draft)
                    }
                }
                if recipe.autoEQ {
                    RepairStrengthSlider(title: "Auto EQ", amount: $recipe.autoEQAmount) { amount in
                        var draft = recipe
                        draft.autoEQAmount = amount
                        preview?(draft)
                    }
                }
            }
            .padding(.top, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            let changes = [recipe.balance && recipe.balanceAmount != .regular ? "Balance \(recipe.balanceAmount.label)" : nil,
                           recipe.autoEQ && recipe.autoEQAmount != .regular ? "Auto EQ \(recipe.autoEQAmount.label)" : nil]
                .compactMap { $0 }
            Text(changes.isEmpty ? "Repair Strength" : "Repair Strength · \(changes.joined(separator: " · "))")
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
