import Darwin
import Foundation

/// Hold a lease for this app's temporary audio so a later launch can remove abandoned sessions.
final class AuditionSession {
    private let descriptor: Int32

    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let descriptor = open(directory.appending(path: "lease").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            close(descriptor)
            throw error
        }
        self.descriptor = descriptor
        Self.reapAbandonedSessions(in: directory.deletingLastPathComponent())
    }

    deinit { close(descriptor) }

    private static func reapAbandonedSessions(in parent: URL) {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        guard let directories = try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: Array(keys))
        else { return }
        let cutoff = Date().addingTimeInterval(-86_400)
        for directory in directories {
            guard UUID(uuidString: directory.lastPathComponent) != nil,
                  let values = try? directory.resourceValues(forKeys: keys),
                  values.isDirectory == true, values.isSymbolicLink == false,
                  let modified = values.contentModificationDate, modified < cutoff else { continue }
            let lease = open(directory.appending(path: "lease").path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
            guard lease >= 0 else { continue }
            if flock(lease, LOCK_EX | LOCK_NB) == 0 {
                try? FileManager.default.removeItem(at: directory)
            }
            close(lease)
        }
    }
}
