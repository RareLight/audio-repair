import Darwin
import Foundation

/// Descendants inherit the request's process group so the client can stop the entire request.
struct MediaTool {
    let directory: URL
    static let input = ["-protocol_whitelist", "file,pipe"]
    static let ffmpeg = ["-nostdin", "-v", "error", "-xerror", "-n"]

    private func toolPath(_ name: String) throws -> String {
        let env = ProcessInfo.processInfo.environment
        let roots = [
            env["AUDIO_REPAIR_MEDIA_TOOLS"],
            Bundle.main.executableURL?.deletingLastPathComponent().path,
            "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"
        ].compactMap { $0 }
        for root in roots {
            let candidate = URL(fileURLWithPath: root).appending(path: name).path
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        throw WorkerError.failed("Could not find \(name).")
    }

    func capture(_ name: String, _ arguments: [String], limit: Int = 4_194_304) throws -> Data {
        var result = Data()
        _ = try launch(try toolPath(name), arguments) { file in
            try readChunks(file) { block in
                guard result.count + block.count <= limit else {
                    throw WorkerError.failed("The media tool returned too much metadata.")
                }
                result.append(contentsOf: block)
                return true
            }
        }
        return result
    }

    func run(_ name: String, _ arguments: [String]) throws -> URL {
        try launch(try toolPath(name), arguments) { file in
            try readChunks(file) { _ in true }
        }
    }

    func stream(_ name: String, _ arguments: [String], _ consume: (FileHandle) throws -> Void) throws {
        _ = try launch(try toolPath(name), arguments) { file in
            try consume(file)
            return true
        }
    }

    func records(_ arguments: [String], _ consume: (String) throws -> Bool) throws {
        _ = try launch(try toolPath("ffprobe"), arguments) { file in
            try Self.lines(file, consume)
        }
    }

    func executable(_ path: String, _ arguments: [String], _ consume: (String) throws -> Bool) throws {
        _ = try launch(path, arguments) { file in try Self.lines(file, consume) }
    }

    static func lines(_ file: FileHandle, _ consume: (String) throws -> Bool) throws -> Bool {
        var pending = Data()
        let complete = try readChunks(file) { block in
            pending.append(contentsOf: block)
            var start = pending.startIndex
            while let end = pending[start...].firstIndex(of: 10) {
                guard end - start <= 262_144 else {
                    throw WorkerError.failed("A media tool reported an oversized line.")
                }
                if try !consume(String(decoding: pending[start..<end], as: UTF8.self)) { return false }
                start = end + 1
            }
            pending.removeSubrange(..<start)
            guard pending.count <= 262_144 else {
                throw WorkerError.failed("A media tool reported an oversized line.")
            }
            return true
        }
        guard complete else { return false }
        guard pending.isEmpty else {
            throw WorkerError.failed("The media tool ended mid-record.")
        }
        return true
    }

    private func launch(
        _ binary: String, _ arguments: [String], _ read: (FileHandle) throws -> Bool
    ) throws -> URL {
        let log = directory.appending(path: "tool-\(UUID()).log")
        let diagnostics = open(log.path, O_WRONLY | O_CLOEXEC | O_CREAT | O_EXCL, 0o600)
        guard diagnostics >= 0 else { throw posixFailure() }
        defer { close(diagnostics) }
        let pipe = Pipe()
        let reader = pipe.fileHandleForReading
        let writer = pipe.fileHandleForWriting
        defer {
            try? reader.close()
            try? writer.close()
        }
        var actions: posix_spawn_file_actions_t?
        var attrs: posix_spawnattr_t?
        func check(_ status: Int32) throws {
            if status != 0 { throw WorkerError.failed("Could not start the media tool (\(status)).") }
        }
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawnattr_init(&attrs))
        defer { posix_spawnattr_destroy(&attrs) }
        try check(posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)))
        try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        try check(posix_spawn_file_actions_adddup2(&actions, writer.fileDescriptor, STDOUT_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, diagnostics, STDERR_FILENO))
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "FFREPORT")
        env["AV_LOG_FORCE_NOCOLOR"] = "1"
        let command = ([binary] + arguments).map { strdup($0) }
        let environment = env.map { strdup("\($0.key)=\($0.value)") }
        defer { (command + environment).forEach { free($0) } }
        guard (command + environment).allSatisfy({ $0 != nil }) else {
            throw WorkerError.failed("Could not allocate media tool arguments.")
        }
        var argv = command + [nil]
        var envp = environment + [nil]
        var pid: pid_t = 0
        try check(posix_spawn(&pid, binary, &actions, &attrs, &argv, &envp))
        try? writer.close()
        var status: Int32 = 0
        var waited: pid_t = -1
        let completed: Bool
        do {
            completed = try read(reader)
        } catch {
            kill(pid, SIGKILL)
            repeat { waited = waitpid(pid, &status, 0) } while waited < 0 && errno == EINTR
            throw error
        }
        if !completed { kill(pid, SIGKILL) }
        repeat { waited = waitpid(pid, &status, 0) } while waited < 0 && errno == EINTR
        guard waited == pid else { throw posixFailure() }
        if completed, status != 0 {
            let file = try FileHandle(forReadingFrom: log)
            defer { try? file.close() }
            let size = try file.seekToEnd()
            try file.seek(toOffset: size - min(size, 8_192))
            let message = String(decoding: try file.readToEnd() ?? Data(), as: UTF8.self)
            throw WorkerError.failed(message.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                                     ?? "The media tool exited with status \(status).")
        }
        return log
    }
}

/// Reuse the same read buffer and release Objective-C temporaries between blocks.
func readChunks(
    _ file: FileHandle, capacity: Int = 32_768, _ consume: (UnsafeRawBufferPointer) throws -> Bool
) throws -> Bool {
    var storage = [UInt8](repeating: 0, count: capacity)
    return try storage.withUnsafeMutableBytes { buffer in
        while true {
            let count = Darwin.read(file.fileDescriptor, buffer.baseAddress, buffer.count)
            if count == 0 { return true }
            if count < 0 {
                if errno == EINTR { continue }
                throw posixFailure()
            }
            let data = UnsafeRawBufferPointer(rebasing: buffer[..<count])
            if try !autoreleasepool(invoking: { try consume(data) }) { return false }
        }
    }
}

func posixFailure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
