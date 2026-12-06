import Foundation

public struct StemBalanceAdjustment: Codable, Hashable, Sendable {
    public enum Stem: String, Codable, CaseIterable, Sendable {
        case vocals, drums, bass, other

        public var label: String { rawValue.capitalized }
    }

    public static let gainRange = -12...12
    private var gains: [String: Int] = [:]

    public init() {}

    public init(stem: Stem, gainDB: Int = -6) {
        self[stem] = gainDB
    }

    public subscript(stem: Stem) -> Int {
        get { gains[stem.rawValue] ?? 0 }
        set { gains[stem.rawValue] = newValue == 0 ? nil : newValue }
    }

    public var isNeutral: Bool { gains.isEmpty }
    public var activeStems: [Stem] { Stem.allCases.filter { self[$0] != 0 } }

    public static func gainLabel(_ value: Int) -> String {
        "\(value >= 0 ? "+" : "")\(value) dB"
    }

    func gainDelta(for stem: Stem) -> Float { Float(pow(10, Double(self[stem]) / 20) - 1) }

    var progressLabel: String {
        let active = activeStems
        return active.count == 1 ? "Separating \(active[0].rawValue)" : "Separating stems"
    }

    private enum CodingKeys: String, CodingKey { case gains, stem, gainDB }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.gains) {
            let stored = try container.decode([String: Int].self, forKey: .gains)
            guard stored.keys.allSatisfy({ Stem(rawValue: $0) != nil }) else {
                throw DecodingError.dataCorruptedError(forKey: .gains, in: container,
                                                        debugDescription: "Unknown Demucs stem.")
            }
            gains = stored.filter { $0.value != 0 }
        } else {
            // Queues and receipts from the single-stem version used stem and gainDB.
            let stem = try container.decode(Stem.self, forKey: .stem)
            self[stem] = try container.decode(Int.self, forKey: .gainDB)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(gains, forKey: .gains)
    }
}
