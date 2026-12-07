import Foundation

public enum RepairStage: String, Codable, CaseIterable, Hashable, Sendable {
    case restore, stemBalance, balance, noiseReduction, autoEQ, manualEQ

    public var label: String {
        switch self {
        case .restore: "Restore"
        case .stemBalance: "Stem Balance"
        case .balance: "Balance"
        case .noiseReduction: "Noise Reduction"
        case .autoEQ: "Auto EQ"
        case .manualEQ: "Manual EQ"
        }
    }
}
