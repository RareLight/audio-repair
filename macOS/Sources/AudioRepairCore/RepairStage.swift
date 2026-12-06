import Foundation

public enum RepairStage: String, Codable, CaseIterable, Hashable, Sendable {
    case restore, stemBalance, balance, autoEQ

    public var label: String {
        switch self {
        case .restore: "Restore"
        case .stemBalance: "Stem Balance"
        case .balance: "Balance"
        case .autoEQ: "Auto EQ"
        }
    }
}
