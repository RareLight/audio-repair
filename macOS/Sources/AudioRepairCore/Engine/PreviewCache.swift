import CryptoKit
import Foundation

/// The app runs one preview worker at a time. An entry becomes visible only after its files and
/// manifest have been published together. Audition files are linked out into the trial's directory.
final class PreviewCache {
    private let limit: Int64
    private let root: URL
    private let scratch: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var used = Set<String>()

    private struct Entry<Value: Codable>: Codable {
        let value: Value
        let files: [MediaIdentity]
    }

    init?(root: URL?, scratch: URL, limit: Int64 = 768 * 1_048_576) {
        guard let root else { return nil }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            guard (try? root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
        }
        self.root = root
        self.scratch = scratch
        self.limit = limit
        encoder.outputFormatting = [.sortedKeys]
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "+inf", negativeInfinity: "-inf", nan: "nan")
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "+inf", negativeInfinity: "-inf", nan: "nan")
    }

    static func key<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: try encoder.encode(value)).map { String(format: "%02x", $0) }.joined()
    }

    func read<Value: Codable>(_ key: [String], as: Value.Type) -> (Value, [URL])? {
        guard let directory = location(key) else { return nil }
        let manifest = directory.appending(path: "manifest.json")
        guard let data = try? Data(contentsOf: manifest),
              let entry = try? decoder.decode(Entry<Value>.self, from: data) else { return nil }
        let files = entry.files.indices.map { directory.appending(path: String($0)) }
        guard zip(files, entry.files).allSatisfy({ (try? fileIdentity($0.0)) == $0.1 }) else {
            try? FileManager.default.removeItem(at: directory)
            return nil
        }
        touch(directory)
        return (entry.value, files)
    }

    func write<Value: Codable>(_ key: [String], value: Value, files: [URL] = []) -> [URL]? {
        guard let directory = location(key) else { return nil }
        do {
            let identities = try files.map(fileIdentity)
            let data = try encoder.encode(Entry(value: value, files: identities))
            let cost = identities.reduce(Int64(data.count)) { $0 + $1.size }
            guard makeRoom(for: cost, replacing: directory) else { return nil }
            let staging = try makeScratch(in: scratch, prefix: "checkpoint-")
            defer { try? FileManager.default.removeItem(at: staging) }
            for (index, file) in files.enumerated() {
                try FileManager.default.linkItem(at: file, to: staging.appending(path: String(index)))
            }
            try data.write(to: staging.appending(path: "manifest.json"))
            if existingEntry(directory) { try FileManager.default.removeItem(at: directory) }
            try FileManager.default.moveItem(at: staging, to: directory)
            touch(directory)
            return files.indices.map { directory.appending(path: String($0)) }
        } catch {
            // Retention is optional. The current worker can use its verified scratch output.
            return nil
        }
    }

    struct PCM: Codable {
        let frames: Int64
        let rate: Int

        init(_ source: PCMSource) {
            frames = source.frames
            rate = source.format.rate
        }

        func open(_ url: URL) throws -> PCMSource {
            let source = try PCMSource(url, format: PCMFormat(rate: rate))
            guard source.frames == frames else { throw WorkerError.protocolViolation }
            return source
        }
    }

    func audio<Metadata: Codable>(
        _ key: [String], _ metadata: Metadata.Type, retain: (Metadata) -> Bool = { _ in true }, produce: () throws -> (PCMSource, Metadata)
    ) throws -> (PCMSource, Metadata) {
        if let (entry, files) = read(key, as: AudioEntry<Metadata>.self),
           let file = files.first, let source = try? entry.pcm.open(file) {
            return (source, entry.metadata)
        }
        let (source, metadata) = try produce()
        let entry = AudioEntry(pcm: PCM(source), metadata: metadata)
        if retain(metadata), let file = write(key, value: entry, files: [source.url])?.first {
            return ((try? entry.pcm.open(file)) ?? source, metadata)
        }
        return (source, metadata)
    }

    func analysis<Value: Codable>(_ key: [String], produce: () throws -> Value) rethrows -> Value {
        if let (value, _) = read(key, as: Value.self) { return value }
        let value = try produce()
        _ = write(key, value: value)
        return value
    }

    private struct AudioEntry<Metadata: Codable>: Codable {
        let pcm: PCM
        let metadata: Metadata
    }

    private func location(_ key: [String]) -> URL? {
        (try? Self.key(["preview-v1"] + key)).map { root.appending(path: $0) }
    }

    private func touch(_ directory: URL) {
        used.insert(directory.lastPathComponent)
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: directory.path)
    }

    /// Reclaim optional checkpoints before opening any inputs when scratch space is tight.
    func reserveScratch(bytes: Int64) {
        func available() -> Int64? {
            (try? FileManager.default.attributesOfFileSystem(forPath: root.path)[.systemFreeSize] as? NSNumber)?.int64Value
        }
        guard let free = available(), free < bytes else { return }
        for entry in inventory().sorted(by: { $0.modified < $1.modified }) where !used.contains(entry.url.lastPathComponent) {
            try? FileManager.default.removeItem(at: entry.url)
            if (available() ?? bytes) >= bytes { break }
        }
    }

    private func inventory() -> [(url: URL, modified: Date, bytes: Int64)] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return folders.map { folder in
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
            let bytes = files.reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
            let modified = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return (folder, modified, bytes)
        }
    }

    private func makeRoom(for cost: Int64, replacing: URL) -> Bool {
        guard cost <= limit else { return false }
        let entries = inventory().filter { $0.url.lastPathComponent != replacing.lastPathComponent }
        var total = entries.reduce(cost) { $0 + $1.bytes }
        let evictable = entries.filter { !used.contains($0.url.lastPathComponent) }
        for entry in evictable.sorted(by: { $0.modified < $1.modified }) where total > limit {
            if (try? FileManager.default.removeItem(at: entry.url)) != nil { total -= entry.bytes }
        }
        return total <= limit
    }

}

struct PreviewEngineIdentity: Encodable {
    struct Asset: Encodable {
        let path: String
        let identity: MediaIdentity?
    }

    static func assets(at path: String?, model: RepairStage) -> [Asset] {
        guard let path else { return [] }
        let root = URL(fileURLWithPath: path)
        let names = switch model {
        case .restore: ["ApolloFixed.mlmodelc", "ApolloShort.mlmodelc", "hann.f32"]
        case .stemBalance: ["demucs-mlx-swift", "weights/htdemucs.safetensors", "weights/htdemucs_config.json",
                            "mlx-swift_Cmlx.bundle"]
        case .balance, .noiseReduction, .autoEQ, .manualEQ: [String]()
        }
        return names.flatMap { name in
            let asset = root.appending(path: name).resolvingSymlinksInPath()
            let children = FileManager.default.enumerator(at: asset, includingPropertiesForKeys: [.isRegularFileKey])
            let files = (children?.allObjects as? [URL] ?? []).filter {
                (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }
            return ([asset] + files.sorted(by: { $0.path < $1.path })).map {
                Asset(path: $0.path, identity: try? fileIdentity($0))
            }
        }
    }
}
