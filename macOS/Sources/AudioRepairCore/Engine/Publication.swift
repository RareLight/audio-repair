import CryptoKit
import Darwin
import Foundation

func fileIdentity(_ url: URL) throws -> MediaIdentity {
    var info = stat()
    guard stat(url.path, &info) == 0 else { throw posixFailure() }
    guard info.st_mode & S_IFMT == S_IFREG else { throw WorkerError.failed("Expected a regular local file.") }
    let (seconds, overflowA) = Int64(info.st_mtimespec.tv_sec).multipliedReportingOverflow(by: 1_000_000_000)
    let (modified, overflowB) = seconds.addingReportingOverflow(Int64(info.st_mtimespec.tv_nsec))
    guard !overflowA, !overflowB, let inode = Int64(exactly: info.st_ino) else {
        throw WorkerError.failed("The file identity cannot be represented.")
    }
    return MediaIdentity(device: Int64(info.st_dev), inode: inode, size: info.st_size, modified: modified)
}

func fileDigest(_ url: URL) throws -> String {
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    var digest = SHA256()
    _ = try readChunks(file, capacity: 1_048_576) { contents in
        digest.update(bufferPointer: contents)
        return true
    }
    return digest.finalize().map { String(format: "%02x", $0) }.joined()
}

func syncFile(_ url: URL) throws {
    let fd = open(url.path, O_RDONLY | O_CLOEXEC)
    guard fd >= 0 else { throw posixFailure() }
    defer { close(fd) }
    guard fsync(fd) == 0 else { throw posixFailure() }
}

func existingEntry(_ url: URL) -> Bool {
    var info = stat()
    return lstat(url.path, &info) == 0
}

func makeScratch(in folder: URL, prefix: String) throws -> URL {
    let url = folder.appending(path: prefix + UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    return url
}

enum PublicationMethod: String, Codable, CaseIterable {
    case link, exclusiveRename

    func install(_ staged: URL, at output: URL) throws {
        let result = switch self {
        case .link: Darwin.link(staged.path, output.path)
        case .exclusiveRename: renamex_np(staged.path, output.path, UInt32(RENAME_EXCL))
        }
        guard result == 0 else { throw posixFailure() }
    }

    static func supported(in scratch: URL) throws -> Self {
        let marker = scratch.appending(path: "publication-check")
        let published = scratch.appending(path: "publication-check-output")
        defer {
            try? FileManager.default.removeItem(at: marker)
            try? FileManager.default.removeItem(at: published)
        }
        try Data().write(to: marker, options: .withoutOverwriting)
        do {
            try Self.link.install(marker, at: published)
            return .link
        } catch {
            // Some network shares can rename without replacing a file but cannot create a hard link.
            do {
                try Self.exclusiveRename.install(marker, at: published)
                return .exclusiveRename
            } catch {
                throw WorkerError.failed("This destination cannot publish an export without risking replacement of an existing file. Choose another folder.")
            }
        }
    }
}

struct PublicationRecord: Codable {
    let job: UUID
    let attempt: UUID
    let scratch: String
    var method: PublicationMethod?
    var staged: String?
    var receipt: Receipt?
    var committed: Bool?
}

struct Publication {
    let path: URL
    func locked<T>(_ operation: () throws -> T) throws -> T {
        let lock = path.deletingLastPathComponent().appending(path: "lock")
        let fd = open(lock.path, O_CREAT | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw posixFailure() }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw WorkerError.failed("This processing attempt is still active.")
        }
        return try operation()
    }

    func save(_ record: PublicationRecord) throws {
        let directory = path.deletingLastPathComponent()
        let temporary = directory.appending(path: ".journal-\(UUID())")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try JSONEncoder().encode(record).write(to: temporary, options: .withoutOverwriting)
        try syncFile(temporary)
        guard rename(temporary.path, path.path) == 0 else { throw posixFailure() }
        try syncFile(directory)
    }

    func recover(job: UUID, attempt: UUID) throws -> Receipt? {
        try locked {
            guard existingEntry(path) else { return nil }
            let record = try JSONDecoder().decode(PublicationRecord.self, from: Data(contentsOf: path))
            guard record.job == job, record.attempt == attempt else {
                throw WorkerError.failed("The publication journal belongs to another attempt.")
            }
            var result = record.receipt
            if let receipt = result {
                let output = URL(fileURLWithPath: receipt.path)
                guard let staged = record.staged, record.method != nil else {
                    throw WorkerError.protocolViolation
                }
                let stage = URL(fileURLWithPath: staged)
                if existingEntry(output) {
                    guard try fileIdentity(output) == receipt.identity,
                          try !existingEntry(stage) || fileIdentity(stage) == receipt.identity,
                          try record.committed == true || fileDigest(output) == receipt.sha256 else {
                        throw WorkerError.failed("Publication was interrupted and the destination could not be verified.")
                    }
                } else if record.committed == true {
                    throw WorkerError.failed("The previously published file is missing.")
                } else {
                    result = nil
                }
            }
            let scratch = URL(fileURLWithPath: record.scratch)
            if scratch.lastPathComponent.hasPrefix(".audio-repair-") {
                try? FileManager.default.removeItem(at: scratch)
            }
            return result
        }
    }
}
