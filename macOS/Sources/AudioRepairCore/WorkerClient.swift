import Darwin
import Foundation

public struct WorkerClient: Sendable {
    public let workspace: URL
    public let nativeExecutable: URL
    public var engine: String { NativeWorker.rendererID }

    public init(workspace: URL, nativeExecutable: URL) {
        self.workspace = workspace
        self.nativeExecutable = nativeExecutable
    }

    public var isConfigured: Bool {
        FileManager.default.isExecutableFile(atPath: nativeExecutable.path)
    }

    func workerEnvironment(inheriting parent: [String: String], usesApollo: Bool = false,
                           usesDemucs: Bool = false) -> [String: String] {
        var environment = parent
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:" + (parent["PATH"] ?? "")
        if usesApollo, environment[ApolloCoreML.environmentKey] == nil {
            environment[ApolloCoreML.environmentKey] = workspace.appending(path: ApolloCoreML.workspacePath).path
        }
        if usesDemucs, environment[DemucsAssets.environmentKey] == nil {
            environment[DemucsAssets.environmentKey] = workspace.appending(path: DemucsAssets.workspacePath).path
        }
        environment.removeValue(forKey: "FFREPORT")
        // Scope Xcode's app Metal debugging to the GUI process.
        environment.removeValue(forKey: "MTL_DEBUG_LAYER")
        environment.removeValue(forKey: "METAL_DEVICE_WRAPPER_TYPE")
        return environment
    }

    public func previewIdentity(for recipe: Recipe) -> String? {
        let environment = workerEnvironment(inheriting: ProcessInfo.processInfo.environment,
                                            usesApollo: recipe.restore, usesDemucs: recipe.activeStemBalance != nil)
        let tools = MediaTool(directory: workspace)
        let media = ["ffmpeg", "ffprobe"].compactMap { try? tools.toolPath($0) }
        let binaries = ([nativeExecutable.path] + media).map {
            PreviewEngineIdentity.Asset(path: $0, identity: try? fileIdentity(URL(fileURLWithPath: $0)))
        }
        let restore = recipe.restore ? PreviewEngineIdentity.assets(at: environment[ApolloCoreML.environmentKey], model: .restore) : []
        let stems = recipe.activeStemBalance != nil
            ? PreviewEngineIdentity.assets(at: environment[DemucsAssets.environmentKey], model: .stemBalance) : []
        return try? PreviewCache.key(binaries + restore + stems)
    }

    public func validatePreviewSource(_ path: String, identity: MediaIdentity) throws {
        guard try fileIdentity(URL(fileURLWithPath: path)) == identity else {
            throw WorkerError.failed("The original recording has changed. Import it again to use this version.")
        }
    }

    public func run(
        _ request: WorkerRequest, events: @escaping @Sendable (WorkerEvent) -> Void = { _ in }
    ) async throws -> WorkerEvent {
        guard isConfigured else { throw WorkerError.configuration }
        let invocation = WorkerInvocation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    do {
                        let value = try invocation.run(request, client: self, events: events)
                        continuation.resume(returning: value)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            invocation.cancel()
        }
    }
}

private final class WorkerInvocation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.withLock { cancelled = true } }
    private var isCancelled: Bool { lock.withLock { cancelled } }

    func run(_ request: WorkerRequest, client: WorkerClient,
             events: (WorkerEvent) -> Void) throws -> WorkerEvent {
        if isCancelled { throw CancellationError() }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let requestFile = directory.appending(path: "request.json")
        try JSONEncoder().encode(request).write(to: requestFile)
        let stdout = Pipe()
        let stderr = Pipe()
        let readers = [stdout.fileHandleForReading, stderr.fileHandleForReading]
        let writers = [stdout.fileHandleForWriting, stderr.fileHandleForWriting]
        defer { (readers + writers).forEach { try? $0.close() } }
        let descriptors = readers.map(\.fileDescriptor)
        for descriptor in descriptors {
            let flags = fcntl(descriptor, F_GETFL)
            guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
                throw WorkerError.failed("Could not configure worker pipes.")
            }
        }
        let recipe = [.preview, .export].contains(request.operation) ? request.recipe : nil
        let pid = try spawn(client: client, request: requestFile, recipe: recipe,
                            stdout: writers[0].fileDescriptor,
                            stderr: writers[1].fileDescriptor)
        writers.forEach { try? $0.close() }

        var framer = EventFramer(id: request.requestID)
        var diagnostic = Data()
        var isOpen = [true, true]
        var failure: Error?
        var termination: TimeInterval?
        var status: Int32 = 0
        var marker = [UInt8](repeating: 0, count: 16_384)
        let start = ProcessInfo.processInfo.systemUptime
        while true {
            let now = ProcessInfo.processInfo.systemUptime
            if isCancelled { failure = CancellationError() }
            let timeout: TimeInterval = request.operation == .export ? 24 * 3600 :
                request.operation == .preview || request.operation == .recover || request.operation == .findNoiseProfiles ? 1200 : 120
            if failure == nil, now - start > timeout { failure = WorkerError.failed("The audio engine timed out.") }
            if failure != nil, termination == nil {
                kill(-pid, SIGTERM)
                termination = now
            }
            if let termination, now - termination >= 0.35 {
                kill(-pid, SIGKILL)
            }

            for index in descriptors.indices where isOpen[index] {
                for _ in 0..<16 {
                    let count = Darwin.read(descriptors[index], &marker, marker.count)
                    if count > 0 {
                        let bytes = Data(marker.prefix(count))
                        if index == 1 {
                            diagnostic.append(bytes)
                            if diagnostic.count > 8192 { diagnostic.removeFirst(diagnostic.count - 8192) }
                        } else if failure == nil {
                            do { try framer.append(bytes, onEvent: events) }
                            catch { failure = error }
                        }
                    } else if count == 0 {
                        isOpen[index] = false
                        break
                    } else {
                        if errno != EAGAIN && errno != EINTR {
                            failure = failure ?? WorkerError.failed("Could not read worker output.")
                            isOpen[index] = false
                        }
                        break
                    }
                }
            }

            // On cancellation keep the leader unreaped until escalation has reached its group.
            let cancellationSettled = termination.map { now - $0 >= 0.35 } ?? (failure == nil)
            if cancellationSettled, !isOpen.contains(true) {
                let result = waitpid(pid, &status, WNOHANG)
                if result == pid { break }
                if result < 0, errno != EINTR {
                    throw failure ?? WorkerError.failed("Could not reap the audio engine.")
                }
            }
            var polls = descriptors.enumerated().map {
                pollfd(fd: isOpen[$0.offset] ? $0.element : -1, events: Int16(POLLIN | POLLHUP), revents: 0)
            }
            _ = poll(&polls, nfds_t(polls.count), 20)
        }
        if let failure { throw failure }
        let lastLine = String(decoding: diagnostic, as: UTF8.self).split(separator: "\n").last
        return try framer.finish(diagnostic: lastLine.map(String.init) ?? "", status: status)
    }

    private func spawn(client: WorkerClient, request: URL, recipe: Recipe?, stdout: Int32, stderr: Int32) throws -> pid_t {
        var files: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        func check(_ code: Int32) throws {
            guard code == 0 else { throw WorkerError.failed("Could not start the audio engine (\(code)).") }
        }
        try check(posix_spawn_file_actions_init(&files))
        defer { posix_spawn_file_actions_destroy(&files) }
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)))
        try check(posix_spawnattr_setpgroup(&attributes, 0))
        try check(posix_spawn_file_actions_addopen(&files, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        try check(posix_spawn_file_actions_adddup2(&files, stdout, STDOUT_FILENO))
        try check(posix_spawn_file_actions_adddup2(&files, stderr, STDERR_FILENO))

        let environment = client.workerEnvironment(inheriting: ProcessInfo.processInfo.environment,
                                                   usesApollo: recipe?.restore == true, usesDemucs: recipe?.activeStemBalance != nil)
        let binary = client.nativeExecutable
        let command = [binary.path, request.path]
        let argvValues = command.map { strdup($0) }
        let envValues = environment.map { strdup("\($0.key)=\($0.value)") }
        defer { (argvValues + envValues).forEach { free($0) } }
        guard (argvValues + envValues).allSatisfy({ $0 != nil }) else {
            throw WorkerError.failed("Could not allocate worker arguments.")
        }
        var argv = argvValues + [nil]
        var envp = envValues + [nil]
        var pid: pid_t = 0
        try check(posix_spawn(&pid, binary.path, &files, &attributes, &argv, &envp))
        return pid
    }
}
