import Darwin
import Foundation

public struct QueueSnapshot: Codable, Sendable {
    public var version = 1
    public var recordings: [Recording] = []
    public var selected: UUID?
    public var destination: String?
    public var defaults = Recipe()

    public init() {}

    public func frozenBatch() -> [Recording] {
        recordings.filter { $0.included && $0.eligible }
    }
}

public struct QueueStore: Sendable {
    public let directory: URL
    private var file: URL { directory.appending(path: "queue.json") }

    public init(directory: URL) { self.directory = directory }

    public func load() throws -> QueueSnapshot {
        guard FileManager.default.fileExists(atPath: file.path) else { return QueueSnapshot() }
        let state = try JSONDecoder().decode(QueueSnapshot.self, from: Data(contentsOf: file))
        guard state.version == 1, Set(state.recordings.map(\.id)).count == state.recordings.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return state
    }

    public func loadForLaunch(reopenQueue: Bool) throws -> QueueSnapshot {
        var state = try load()
        if !reopenQueue, !state.recordings.isEmpty || state.selected != nil {
            state.recordings.removeAll()
            state.selected = nil
            try save(state)
        }
        return state
    }

    public func save(_ state: QueueSnapshot) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let staged = directory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: staged) }
        try JSONEncoder().encode(state).write(to: staged)
        let handle = try FileHandle(forWritingTo: staged)
        defer { try? handle.close() }
        try handle.synchronize()
        guard rename(staged.path, file.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
