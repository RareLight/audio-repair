import Foundation

public struct WorkerRequest: Codable, Sendable {
    public enum Operation: String, Codable, Sendable { case inspect, listen, preview, export, recover, visualize, findNoiseProfiles, reviewNoiseProfile }
    public let version: Int
    public var requestID = UUID()
    public var operation: Operation
    public var source: String?
    public var identity: MediaIdentity?
    public var stream: Int?
    public var recipe: Recipe?
    public var reference: Passage?
    public var noiseProfile: Passage?
    public var passage: Passage?
    public var receipt: Receipt?
    public var delivery: Delivery?
    public var repairVideoTimestamps: Bool?
    public var allowAttenuation: Bool?
    public var output: String?
    public var destination: String?
    public var job: UUID?
    public var attempt: UUID?
    public var journal: String?
    public var cache: String?
    public var previewCheckpoints: String?
    public var measure: Bool?
    public var rate: Int?
    public var side: String?
    public var visualization: AudioVisualizationMode?
    public var visualizationTake: AudioTake?

    public init(_ operation: Operation, recording: Recording? = nil) {
        version = 1
        self.operation = operation
        source = recording?.path
        identity = recording?.inspection?.identity
        stream = recording?.stream
        recipe = recording?.recipe
        reference = recording?.balanceReference
        noiseProfile = recording?.noiseReference
        delivery = recording?.delivery
        repairVideoTimestamps = recording?.repairVideoTimestamps
        allowAttenuation = recording?.allowAttenuation
        output = recording?.output
        job = recording?.id
        attempt = recording?.attempt
    }
}

public enum AudioVisualizationMode: String, Codable, Sendable { case waveform, spectrogram }

public struct AudioTake: Codable, Hashable, Sendable {
    public let path: String
    public let start: MediaTime
    public let rate: Int
    public let frames: Int64
    public let peak: Double
    public var loudness: Double?
    public internal(set) var contentID: String? = nil

    public func atPath(_ path: String) -> Self {
        Self(path: path, start: start, rate: rate, frames: frames, peak: peak, loudness: loudness, contentID: contentID)
    }
}

public struct WorkerEvent: Codable, Sendable {
    public enum Kind: String, Codable, Sendable { case progress, original, preview, result, error }
    public internal(set) var version = 1
    public let requestID: UUID
    public let event: Kind
    public internal(set) var message: String? = nil
    public internal(set) var fraction: Double? = nil
    public internal(set) var inspection: Inspection? = nil
    public internal(set) var take: AudioTake? = nil
    public internal(set) var receipt: Receipt? = nil
    public internal(set) var original: AudioTake? = nil
    public internal(set) var candidate: AudioTake? = nil
    public internal(set) var aligned: Bool? = nil
    public internal(set) var originalIssue: String? = nil
    public internal(set) var finishedIssue: String? = nil
    public internal(set) var stages: StageResults? = nil
    public internal(set) var noiseProfiles: [Passage]? = nil
    public internal(set) var noiseResidue: AudioTake? = nil
    public internal(set) var originalLoudness: Double? = nil
}

public enum WorkerError: Error, LocalizedError, Sendable {
    case configuration, protocolViolation, failed(String)
    public var errorDescription: String? {
        switch self {
        case .configuration: "The local audio engine is unavailable. Check the engine setup in Settings."
        case .protocolViolation: "The local audio engine returned an invalid response."
        case .failed(let detail): detail
        }
    }
}

struct EventFramer {
    private var pending = Data()
    private(set) var terminal: WorkerEvent?
    private let id: UUID
    init(id: UUID) { self.id = id }

    mutating func append(_ data: Data, onEvent: (WorkerEvent) -> Void) throws {
        pending.append(data)
        while let newline = pending.firstIndex(of: 10) {
            guard pending.distance(from: pending.startIndex, to: newline) < 256 * 1024,
                  terminal == nil,
                  let event = try? JSONDecoder().decode(WorkerEvent.self, from: pending[..<newline]),
                  event.version == 1, event.requestID == id else {
                throw WorkerError.protocolViolation
            }
            pending.removeSubrange(...newline)
            if event.event == .result || event.event == .error { terminal = event }
            onEvent(event)
        }
        guard pending.count < 256 * 1024 else { throw WorkerError.protocolViolation }
    }

    func finish(diagnostic: String, status: Int32) throws -> WorkerEvent {
        guard pending.isEmpty else { throw WorkerError.protocolViolation }
        guard let terminal else {
            throw WorkerError.failed(diagnostic.isEmpty ? "The audio engine exited early (\(status))." : diagnostic)
        }
        if terminal.event == .error { throw WorkerError.failed(terminal.message ?? "The audio engine failed.") }
        guard status == 0 else { throw WorkerError.protocolViolation }
        return terminal
    }
}
