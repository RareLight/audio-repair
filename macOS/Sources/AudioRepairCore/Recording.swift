import Foundation

public struct MediaTime: Codable, Hashable, Sendable {
    public var numerator: Int64
    public var denominator: Int64
    public var seconds: Double { Double(numerator) / Double(denominator) }

    public init(seconds: Double) {
        denominator = 1_000_000
        let maximum = Double(Int64.max / denominator - 1)
        let rounded = seconds.isFinite ? min(max(seconds, -maximum), maximum) : 0
        numerator = Int64((rounded * Double(denominator)).rounded())
    }

    public init(frame: Int64, rate: Int) {
        numerator = frame
        denominator = Int64(max(1, rate))
    }
}

public struct Passage: Codable, Hashable, Sendable {
    public var start: MediaTime
    public var duration: MediaTime

    public init(start: Double, duration: Double = 30) {
        self.init(start: MediaTime(seconds: start), duration: duration)
    }

    public init(start: MediaTime, duration: Double) {
        self.start = start
        self.duration = MediaTime(seconds: duration)
    }
}

public struct PreviewPlaybackRange: Equatable, Sendable {
    public let start: Double
    public let frames: Int64
    public let rate: Int

    public init?(start: Double, frames: Int64, rate: Int) {
        guard start.isFinite, frames > 0, rate > 0 else { return nil }
        self.start = start
        self.frames = frames
        self.rate = rate
    }

    public var duration: Double { Double(frames) / Double(rate) }
    public func elapsed(at showTime: Double) -> Double { min(duration, max(0, showTime - start)) }
    public func seekTime(at elapsed: Double) -> Double {
        start + min(Double(frames - 1) / Double(rate), max(0, elapsed))
    }
}

public enum RepairStrength: Int, Codable, CaseIterable, Sendable {
    case minimum, low, regular, high, maximum

    public var label: String {
        switch self {
        case .minimum: "Min"
        case .low: "Low"
        case .regular: "Regular"
        case .high: "High"
        case .maximum: "Max"
        }
    }
}

public struct Recipe: Codable, Hashable, Sendable {
    public var restore = true
    public var autoEQ = false
    public var balance = false
    public var stemBalance: StemBalanceAdjustment?
    public var noiseReductionDB: Int?
    public var manualEQ: [StageResults.Band]?
    public static let noiseReductionRange = 1...12
    public static let defaultNoiseReductionDB = 6
    public static let defaultManualEQ = [120.0, 1_000.0, 6_000.0].map { StageResults.Band(frequency: $0, gain_db: 0, q: 1) }

    public var activeManualEQ: [StageResults.Band] {
        autoEQ ? [] : (manualEQ ?? []).filter { $0.gain_db != 0 }
    }
    // Optional on disk and on the worker wire so existing recipes retain the Regular profile.
    public private(set) var balanceStrength: RepairStrength?
    public private(set) var autoEQStrength: RepairStrength?
    public var balanceAmount: RepairStrength {
        get { balanceStrength ?? .regular }
        set { balanceStrength = newValue == .regular ? nil : newValue }
    }
    public var autoEQAmount: RepairStrength {
        get { autoEQStrength ?? .regular }
        set { autoEQStrength = newValue == .regular ? nil : newValue }
    }
    public var activeStemBalance: StemBalanceAdjustment? {
        guard let stemBalance, !stemBalance.isNeutral else { return nil }
        return stemBalance
    }
    public var isEnabled: Bool { !processingOrder.isEmpty }
    public var effectsScratchCopies: Int64 {
        (autoEQ ? 2 : activeManualEQ.isEmpty ? 0 : 1) + (noiseReductionDB == nil ? 0 : 1)
    }
    public var usesMachineLearning: Bool { restore || activeStemBalance != nil }

    public var processingOrder: [RepairStage] {
        RepairStage.allCases.filter { stage in
            switch stage {
            case .restore: restore
            case .stemBalance: activeStemBalance != nil
            case .balance: balance
            case .noiseReduction: noiseReductionDB != nil
            case .autoEQ: autoEQ
            case .manualEQ: !activeManualEQ.isEmpty
            }
        }
    }

    public init(restore: Bool = true, autoEQ: Bool = false, balance: Bool = false,
                stemBalance: StemBalanceAdjustment? = nil) {
        self.restore = restore
        self.autoEQ = autoEQ
        self.balance = balance
        self.stemBalance = stemBalance
    }
}

public struct MediaIdentity: Codable, Hashable, Sendable {
    public let device: Int64
    public let inode: Int64
    public let size: Int64
    public let modified: Int64
}

public struct Chapter: Codable, Hashable, Sendable {
    public let start: MediaTime
    public let title: String
}

public struct AudioTrack: Codable, Hashable, Identifiable, Sendable {
    public var id: Int { index }
    public let index: Int
    public let codec: String
    public let rate: Int
    public let title: String
    public let `default`: Bool
    public let origin: MediaTime
    public let duration: MediaTime?
    public let chapters: [Chapter]

    public var label: String {
        title.isEmpty ? "Track \(index + 1) · \(codec.uppercased())" : title
    }
}

public struct Inspection: Codable, Hashable, Sendable {
    static let videoStartWarning = "An audio stream starts at a different time than the video."
    static let audioContinuityWarning = "The audio contains discontinuous or drifting presentation timestamps."
    private static let legacyVideoTimingIssue = videoStartWarning + " Choose audio-only delivery."

    public let identity: MediaIdentity
    public let tracks: [AudioTrack]
    public let video: Bool
    public let videoIssue: String?
    public let hasAudio: Bool?
    public let videoStartMismatch: Bool?

    var hasVideoStartMismatch: Bool {
        videoStartMismatch ?? (videoIssue == Self.legacyVideoTimingIssue)
    }

    public var preferredTrack: AudioTrack? {
        let defaults = tracks.filter(\.default)
        return defaults.count == 1 ? defaults.first : tracks.first
    }
}

public enum Delivery: String, Codable, CaseIterable, Sendable {
    case flac, wav, mkv
    public var label: String {
        switch self {
        case .flac: "Audio · 24-bit FLAC"
        case .wav: "Audio · Float WAV"
        case .mkv: "Video · Preserve in MKV"
        }
    }
}

public struct StageResults: Codable, Hashable, Sendable {
    public struct Band: Codable, Hashable, Sendable {
        public let frequency: Double
        public let gain_db: Double
        public let q: Double

        public init(frequency: Double, gain_db: Double, q: Double) {
            self.frequency = frequency
            self.gain_db = gain_db
            self.q = q
        }
    }
    public let restore: String
    public let device: String?
    public let autoEQ: String
    public let bands: [Band]
    public let deessing: String
    public let deessEvents: Int
    public let balance: String
    public let balancePeakDB: Double
    public let balanceReferenceUsed: Bool
    public internal(set) var stemBalance: StemBalanceAdjustment? = nil
    public internal(set) var noiseReductionDB: Int? = nil
    public internal(set) var noiseProfileUsed: Bool? = nil
    public internal(set) var manualEQ: String? = nil
    public internal(set) var processingOrder: [RepairStage]? = nil
}

public struct RunStats: Codable, Hashable, Sendable {
    public let elapsedSeconds: Double
    public let peakWorkerRSSBytes: Int64?
    public internal(set) var engine: String? = nil
}

public struct Receipt: Codable, Hashable, Sendable {
    public var path: String
    public let identity: MediaIdentity
    public let sha256: String
    public let stream: Int
    public let sourceStream: Int
    public let sourceIdentity: MediaIdentity
    public let sourceOrigin: MediaTime
    public let origin: MediaTime
    public let frames: Int64
    public let rate: Int
    public let gain: Double
    public let aligned: Bool
    public let tolerance: MediaTime
    public let stages: StageResults?
    public let runStats: RunStats?
    public let videoTimestampsRepaired: Bool?
}

public struct SavedPassage: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    public var stream: Int
    public var range: Passage
    public init(stream: Int, range: Passage) {
        self.stream = stream
        self.range = range
    }
}

public struct Recording: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    public var path: String
    public var included = true
    public var inspection: Inspection?
    public var stream: Int?
    public var recipe: Recipe
    public var reference: SavedPassage?
    public var noiseProfile: SavedPassage?
    public var passages: [SavedPassage] = []
    public var lastPassage = Passage(start: 0)
    public var delivery: Delivery = .flac
    public var repairVideoTimestamps: Bool?
    public var output: String?
    public var allowAttenuation = true
    public var attempt: UUID?
    public var receipt: Receipt?
    public var importIssue: String?
    public var exportIssue: String?
    public var reviewRequired = false
    public var discoveredFromFolder: Bool?

    public var name: String { URL(fileURLWithPath: path).lastPathComponent }
    public var track: AudioTrack? { inspection?.tracks.first { $0.index == stream } }
    public var noiseReference: Passage? { noiseProfile?.stream == stream ? noiseProfile?.range : nil }
    public var balanceReference: Passage? { reference?.stream == stream ? reference?.range : nil }

    public var videoTimingWarning: String? {
        guard delivery == .mkv else { return nil }
        if inspection?.hasVideoStartMismatch == true { return Inspection.videoStartWarning }
        return audioContinuityWarning
    }

    public var audioContinuityWarning: String? {
        exportIssue == Inspection.audioContinuityWarning ? Inspection.audioContinuityWarning : nil
    }

    public var blocker: String? {
        if let importIssue { return importIssue }
        guard inspection != nil else { return "Waiting for inspection" }
        guard let track else { return "No playable stereo track was found." }
        guard recipe.isEnabled else { return "Choose a repair to enable processing." }
        guard (track.duration?.seconds ?? 0) > 0 else { return "The show duration could not be established." }
        if delivery == .mkv {
            if let issue = inspection?.videoIssue, inspection?.hasVideoStartMismatch != true { return issue }
            if repairVideoTimestamps != true { return videoTimingWarning }
        }
        return nil
    }

    public var eligible: Bool { blocker == nil && attempt == nil && receipt == nil && !reviewRequired }

    public func outputFolder(queueDestination: String?) -> URL {
        if let output { return URL(fileURLWithPath: output).deletingLastPathComponent() }
        if let queueDestination { return URL(fileURLWithPath: queueDestination, isDirectory: true) }
        return URL(fileURLWithPath: path).deletingLastPathComponent()
    }

    public init(path: String, recipe: Recipe = Recipe(), discoveredFromFolder: Bool = false) {
        self.path = path
        self.recipe = recipe
        self.discoveredFromFolder = discoveredFromFolder
    }

    public func queuedAgain() -> Self {
        var copy = self
        copy.id = UUID()
        copy.included = true
        copy.attempt = nil
        copy.receipt = nil
        copy.output = nil
        copy.exportIssue = nil
        copy.reviewRequired = false
        return copy
    }
}
