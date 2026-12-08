import AppKit
import AudioRepairCore
import Dispatch
import Foundation
import Observation

@MainActor @Observable
final class RepairModel {
    static let reopenQueueLabel = "Reopen queue on next launch"
    private static let reopenQueueKey = "reopenQueueOnLaunch"

    var reopenQueueOnLaunch: Bool {
        didSet { preferences.set(reopenQueueOnLaunch, forKey: Self.reopenQueueKey) }
    }
    var queue = QueueSnapshot()
    var error: String?
    var importNotes: String?
    var exportMessage: String?
    var exportFraction: Double?
    var previewStatus: String?
    var previewFraction: Double?
    var listeningIssue: String?
    var loading = false
    var active: UUID?
    var frozen = Set<UUID>()
    var stopping = false
    var matchLevels = true
    var loop = false
    var previewStages: StageResults?
    var comparison: Comparison?
    let player = AudioTransport()

    struct FinishedPlaybackFallback {
        var takes: Set<ListeningSide>
        var takesToLocate: Set<ListeningSide>
    }

    private(set) var finishedPlaybackFallback: FinishedPlaybackFallback?

    struct Comparison {
        let baselineRecipe: Recipe
        let previousSide: ListeningSide
        var recipe: Recipe
        var baseline: Trial?
        var candidate: Trial?
    }

    enum ComparisonTake { case baseline, candidate }

    struct Trial {
        let original: AudioTake
        let processed: AudioTake
        let stages: StageResults?
        let directory: URL
        let key: PreviewKey
    }

    struct PreviewKey: Hashable {
        let engine: String
        let source: MediaIdentity
        let stream: Int
        let passage: Passage
        let recipe: Recipe
        let reference: Passage?
        let noiseProfile: Passage?
        let listeningRate: Int?
    }

    struct PreviewRequest {
        let key: PreviewKey
        let recording: Recording
        let comparisonTake: ComparisonTake?
    }

    private let preferences: UserDefaults
    private let store: QueueStore
    private let auditionRoot: URL
    @ObservationIgnored private var auditionSession: AuditionSession?
    @ObservationIgnored private var cache: [(PreviewKey, Trial)] = []
    @ObservationIgnored private var previewTask: Task<Void, Never>?
    @ObservationIgnored private var listenTask: Task<Void, Never>?
    @ObservationIgnored private var earlyReader: Task<Void, Never>?
    @ObservationIgnored private var earlyDirectory: URL?
    @ObservationIgnored private var batchTask: Task<Void, Never>?
    @ObservationIgnored private var exportTask: Task<WorkerEvent, Error>?
    @ObservationIgnored private var inspectionTask: Task<Void, Never>?
    @ObservationIgnored private var recoveryTask: Task<Void, Never>?
    @ObservationIgnored private var pressureSource: (any DispatchSourceMemoryPressure)?
    private var pressure: DispatchSource.MemoryPressureEvent = .normal
    @ObservationIgnored private var stabilization: Task<Void, Never>?
    @ObservationIgnored private var pending: PreviewRequest?
    @ObservationIgnored private var runningPreview: PreviewRequest?
    @ObservationIgnored private var runningDirectory: URL?
    @ObservationIgnored private var sliderUpdate: Task<Void, Never>?
    @ObservationIgnored private var showScrubTask: Task<Void, Never>?
    @ObservationIgnored private var scrubTarget: Double?
    private var isScrubbingShow = false
    private var listeningWhilePreviewUpdates = false
    private var draftRecipe: Recipe?
    private(set) var livePreview = false
    @ObservationIgnored private var previewToken = UUID()
    @ObservationIgnored private var runningToken: UUID?
    @ObservationIgnored private var listenToken = UUID()
    private var block: PlaybackBlock?
    private var pinned: Trial?
    private var pendingPreviewSeekPlay: Bool?
    @ObservationIgnored private var useSingleSide: ListeningSide?
    private var desiredSide: ListeningSide = .original
    @ObservationIgnored private var isPrefetching = false
    @ObservationIgnored private var prefetchFailed = false
    @ObservationIgnored private var retryPreviewAt: Date?
    @ObservationIgnored private var storageFailed = false
    @ObservationIgnored private var isQuitting = false

    var workspacePath: String {
        didSet {
            UserDefaults.standard.set(workspacePath, forKey: "workerWorkspace")
            if oldValue != workspacePath {
                livePreview = false
                cancelPreview()
                comparison = nil
                clearListening()
                cache.removeAll()
                inspectPending()
                recoverInterrupted()
            }
        }
    }

    var workspace: URL { URL(fileURLWithPath: workspacePath, isDirectory: true) }
    var worker: WorkerClient {
        let native = Bundle.main.bundleURL.appending(path: "Contents/MacOS/audio-repair-worker")
        return WorkerClient(workspace: workspace, nativeExecutable: native)
    }
    var selected: Recording? { queue.recordings.first { $0.id == queue.selected } }
    var readyCount: Int { queue.frozenBatch().count }
    var isBusy: Bool { !frozen.isEmpty }
    var allowsParallelArtwork: Bool { pressure == .normal && !isBusy && !isPreviewActive }
    var isPreviewActive: Bool { previewStatus != nil }
    var hasCandidate: Bool { block?.candidate != nil }
    var hasAlignedPair: Bool { block?.canSwitch == true }
    var isAuditioningPreview: Bool { pinned != nil || comparison != nil }
    var isPreviewOutdated: Bool {
        guard let item = selected else { return false }
        if let comparison {
            if let candidate = comparison.candidate { return !matches(candidate, recipe: draftRecipe ?? comparison.recipe, item: item) }
            return block != nil && comparison.baseline == nil
        }
        guard let pinned else { return false }
        return !matches(pinned, recipe: draftRecipe ?? item.recipe, item: item)
    }
    var previewPlaybackRange: PreviewPlaybackRange? {
        guard isAuditioningPreview, !listeningWhilePreviewUpdates else { return nil }
        return block?.previewRange(for: desiredSide)
    }
    var previewArtworkTakes: [AudioTake] {
        guard previewPlaybackRange != nil, let block else { return [] }
        let ordered = desiredSide == .original ? [block.original, block.candidate] : [block.candidate, block.original]
        let takes = ordered.compactMap { $0 }
        if takes.count == 2, takes[0] == takes[1] { return [takes[0]] }
        return takes
    }
    var playbackRequested: Bool { pendingPreviewSeekPlay ?? player.isPlaying }
    var canApplyComparison: Bool {
        guard let item = selected, item.receipt == nil, item.attempt == nil, !frozen.contains(item.id) else { return false }
        guard draftRecipe == nil, let comparison, let candidate = comparison.candidate else { return false }
        return matches(candidate, recipe: comparison.recipe, item: item)
    }
    var duration: Double { selected?.track?.duration?.seconds ?? 0 }
    var passage: Passage { selected?.lastPassage ?? Passage(start: 0) }

    init() {
        var preferences = UserDefaults.standard
        var database = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "AudioRepair")
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["AUDIO_REPAIR_TEST_DATA"] {
            database = URL(fileURLWithPath: path, isDirectory: true)
        }
        if let suite = ProcessInfo.processInfo.environment["AUDIO_REPAIR_TEST_PREFERENCES"],
           let testPreferences = UserDefaults(suiteName: suite) {
            preferences = testPreferences
        }
        #endif
        self.preferences = preferences
        let reopenQueue = preferences.object(forKey: Self.reopenQueueKey) as? Bool ?? true
        reopenQueueOnLaunch = reopenQueue
        store = QueueStore(directory: database)
        auditionRoot = FileManager.default.temporaryDirectory
            .appending(path: "AudioRepair-Audition", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        workspacePath = UserDefaults.standard.string(forKey: "workerWorkspace")
            ?? (Bundle.main.object(forInfoDictionaryKey: "AudioRepairWorkspace") as? String)
            ?? FileManager.default.currentDirectoryPath
        do {
            queue = try store.loadForLaunch(reopenQueue: reopenQueue)
        } catch {
            storageFailed = true
            self.error = "The saved queue could not be opened. Its file is still in Application Support."
        }
        player.stop(position: selected?.lastPassage.start.seconds ?? 0)
        player.deviceChanged = { [weak self] in
            guard let self else { return }
            let playing = player.isPlaying
            let position = player.position
            player.resetRoute()
            seek(position, play: playing, preservePassage: true)
        }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.resourcePressureChanged() }
        }
        source.resume()
        pressureSource = source
    }

    func start() async {
        #if DEBUG
        if queue.recordings.isEmpty,
           let path = ProcessInfo.processInfo.environment["AUDIO_REPAIR_TEST_SOURCE"] {
            add([URL(fileURLWithPath: path)])
        }
        #endif
        inspectPending()
        recoverInterrupted()
        while !Task.isCancelled {
            tick()
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    func edit(_ id: UUID, _ update: (inout Recording) -> Void) {
        guard !frozen.contains(id), let index = queue.recordings.firstIndex(where: { $0.id == id }) else { return }
        update(&queue.recordings[index])
        persist()
    }

    @discardableResult private func persist() -> Bool {
        guard !storageFailed else { return false }
        do {
            try store.save(queue)
            return true
        } catch {
            self.error = "The queue could not be saved. \(error.localizedDescription)"
            return false
        }
    }

    func setDefaults(_ recipe: Recipe) {
        queue.defaults = recipe
        persist()
    }

    func setDestination(_ url: URL?) {
        queue.destination = url?.path
        persist()
    }

    func select(_ id: UUID?) {
        guard id != queue.selected else { return }
        livePreview = false
        cancelPreview()
        comparison = nil
        previewStages = nil
        clearListening()
        queue.selected = id
        player.stop(position: selected?.lastPassage.start.seconds ?? 0)
        persist()
    }

    func add(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        Task {
            let found = await Task.detached(priority: .utility) { Self.discover(urls) }.value
            let existing = Set(queue.recordings.map(\.path))
            let files = found.files.filter { !existing.contains($0.path) }
            queue.recordings.append(contentsOf: files.map {
                Recording(path: $0.path, recipe: queue.defaults, discoveredFromFolder: $0.discovered)
            })
            if queue.selected == nil { queue.selected = queue.recordings.first?.id }
            importNotes = found.issue
            persist()
            inspectPending()
        }
    }

    private nonisolated static func discover(_ urls: [URL]) -> (files: [(path: String, discovered: Bool)], issue: String?) {
        let manager = FileManager.default
        var results = Set<String>()
        var files: [(path: String, discovered: Bool)] = []
        var skipped = 0
        for url in urls where url.isFileURL {
            let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
            var directory: ObjCBool = false
            if manager.fileExists(atPath: resolved.path, isDirectory: &directory), directory.boolValue {
                guard let items = try? manager.contentsOfDirectory(at: resolved,
                       includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else {
                    skipped += 1
                    continue
                }
                for item in items.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
                    let name = item.deletingPathExtension().lastPathComponent.lowercased()
                        .replacingOccurrences(of: "-(?:[2-9]|[1-9][0-9]+)$", with: "", options: .regularExpression)
                    guard ![".repaired", ".eq", ".balance"].contains(where: { name.hasSuffix($0) }),
                          !["m3u", "m3u8", "ffconcat"].contains(item.pathExtension.lowercased()),
                          (try? item.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                    let path = item.resolvingSymlinksInPath().path
                    if results.insert(path).inserted { files.append((path, true)) }
                }
            } else if results.insert(resolved.path).inserted {
                files.append((resolved.path, false))
            } else if let index = files.firstIndex(where: { $0.path == resolved.path }) {
                files[index].discovered = false
            }
        }
        return (files, skipped == 0 ? nil : "\(skipped) folder(s) could not be read.")
    }

    func inspectPending() {
        guard !isQuitting, inspectionTask == nil, worker.isConfigured else { return }
        inspectionTask = Task {
            defer { inspectionTask = nil }
            while let next = queue.recordings.first(where: { $0.inspection == nil && $0.importIssue == nil }) {
                do {
                    let inspected = try await worker.run(WorkerRequest(.inspect, recording: next))
                    try Task.checkCancellation()
                    guard let inspection = inspected.inspection else { throw WorkerError.protocolViolation }
                    if next.discoveredFromFolder == true, inspection.hasAudio == false {
                        remove(next.id)
                        continue
                    }
                    if queue.recordings.contains(where: { $0.id != next.id && $0.inspection?.identity == inspection.identity }) {
                        remove(next.id)
                        continue
                    }
                    edit(next.id) {
                        $0.inspection = inspection
                        $0.stream = inspection.preferredTrack?.index
                        $0.delivery = inspection.video ? .mkv : .flac
                    }
                } catch is CancellationError {
                    return
                } catch {
                    if next.discoveredFromFolder == true {
                        remove(next.id)
                    } else {
                        edit(next.id) { $0.importIssue = error.localizedDescription }
                    }
                }
            }
        }
    }

    func retryInspection(_ recording: Recording) {
        edit(recording.id) { $0.importIssue = nil; $0.inspection = nil }
        inspectPending()
    }

    func remove(_ id: UUID) {
        guard !frozen.contains(id), queue.recordings.first(where: { $0.id == id })?.attempt == nil else { return }
        if queue.selected == id { select(nil) }
        queue.recordings.removeAll { $0.id == id }
        if queue.selected == nil { select(queue.recordings.first?.id) }
        persist()
    }

    func enqueueAgain(_ item: Recording) {
        let copy = item.queuedAgain()
        queue.recordings.append(copy)
        select(copy.id)
    }

    func changeTrack(_ item: Recording, _ stream: Int) {
        edit(item.id) {
            $0.stream = stream
            $0.lastPassage = Passage(start: 0)
            $0.exportIssue = nil
        }
        comparison = nil
        cancelPreview()
        clearListening()
        refreshPreview()
    }

    func changeRecipe(_ recipe: Recipe) {
        guard let selected, !frozen.contains(selected.id) else { return }
        clearSliderDraft()
        if selected.recipe != recipe {
            edit(selected.id) { $0.recipe = recipe; $0.exportIssue = nil }
        }
        refreshPreview()
    }

    func previewSlider(_ recipe: Recipe) {
        guard livePreview, let item = selected, item.receipt == nil, !frozen.contains(item.id) else { return }
        draftRecipe = recipe
        sliderUpdate?.cancel()
        sliderUpdate = Task {
            do {
                try await Task.sleep(for: .milliseconds(180))
                refreshPreview()
            } catch is CancellationError {
                // Another stepped value or the final commit replaced this request.
            } catch {}
        }
    }

    private func clearSliderDraft() {
        sliderUpdate?.cancel()
        sliderUpdate = nil
        draftRecipe = nil
    }

    func cancelSliderDraft(for recording: UUID) {
        guard selected?.id == recording, draftRecipe != nil else { return }
        clearSliderDraft()
        refreshPreview()
    }

    func setLength(_ length: Double) {
        guard let id = queue.selected else { return }
        let playing = playbackRequested
        if changePassage(id, to: Passage(start: passage.start, duration: length)) {
            refreshPreview()
            return
        }
        seek(passage.start.seconds, play: playing, preservePassage: true)
    }

    func savePassage() {
        guard let item = selected, let stream = item.stream else { return }
        edit(item.id) {
            guard !$0.passages.contains(where: { $0.stream == stream && $0.range == passage }) else { return }
            $0.passages.append(SavedPassage(stream: stream, range: passage))
        }
    }

    private func updatePassage(_ id: UUID, _ passage: Passage) {
        guard let index = queue.recordings.firstIndex(where: { $0.id == id }) else { return }
        queue.recordings[index].lastPassage = passage
        persist()
    }

    func choosePassage(_ passage: Passage) {
        guard let item = selected else { return }
        let playing = playbackRequested
        if changePassage(item.id, to: passage) {
            startLiveSource(item, at: passage.start.seconds, play: playing)
            refreshPreview()
        } else {
            seek(passage.start.seconds, play: playing, preservePassage: true)
        }
    }

    private func changePassage(_ id: UUID, to passage: Passage) -> Bool {
        guard passage != self.passage else { return false }
        updatePassage(id, passage)
        if livePreview, selected?.receipt == nil {
            comparison?.baseline = nil
            comparison?.candidate = nil
            return true
        }
        if isAuditioningPreview { desiredSide = .original }
        cancelPreview()
        pinned = nil
        previewStages = nil
        comparison?.baseline = nil
        comparison?.candidate = nil
        return false
    }

    func pinReference() {
        guard let item = selected, let stream = item.stream else { return }
        edit(item.id) { $0.reference = SavedPassage(stream: stream, range: passage) }
        refreshPreview()
    }

    func clearReference() {
        guard let id = queue.selected else { return }
        edit(id) { $0.reference = nil }
        refreshPreview()
    }

    func pinNoiseProfile() {
        guard let item = selected, let track = item.track else { return }
        let remaining = (track.duration?.seconds ?? 0) - passage.start.seconds
        let duration = min(3, passage.duration.seconds, remaining)
        guard duration >= 0.6 else {
            listeningIssue = "Choose at least 0.6 seconds of noise-only audio within the track."
            return
        }
        let profile = Passage(start: passage.start, duration: duration)
        edit(item.id) { $0.noiseProfile = SavedPassage(stream: track.index, range: profile) }
        refreshPreview()
    }

    func applyNoiseProfile(_ range: Passage, to recording: Recording) -> Bool {
        guard let item = selected, item.id == recording.id, let stream = item.stream, stream == recording.stream,
              let identity = item.inspection?.identity, identity == recording.inspection?.identity,
              item.receipt == nil, item.attempt == nil, !frozen.contains(item.id),
              (try? worker.validatePreviewSource(item.path, identity: identity)) != nil else { return false }
        edit(item.id) { $0.noiseProfile = SavedPassage(stream: stream, range: range) }
        refreshPreview()
        return true
    }

    func clearNoiseProfile() {
        guard let id = queue.selected else { return }
        edit(id) { $0.noiseProfile = nil }
        refreshPreview()
    }

    func relink(_ item: Recording, to url: URL, finished: Bool) {
        Task {
            var input = WorkerRequest(.inspect)
            input.source = url.path
            do {
                let output = try await worker.run(input)
                let expected = finished ? item.receipt?.identity : item.inspection?.identity
                guard let expected, output.inspection?.identity == expected else {
                    throw WorkerError.failed("This file does not match the saved recording.")
                }
                edit(item.id) {
                    if finished { $0.receipt?.path = url.path }
                    else { $0.path = url.path }
                }
                if selected?.id == item.id {
                    if item.receipt != nil { retryPair() }
                    else { seek(passage.start.seconds, preservePassage: true) }
                }
            } catch {
                listeningIssue = error.localizedDescription
            }
        }
    }

    func startBatch() {
        let snapshot = queue.frozenBatch()
        guard !isQuitting, batchTask == nil, !snapshot.isEmpty, worker.isConfigured, !storageFailed else {
            if !worker.isConfigured { error = WorkerError.configuration.localizedDescription }
            return
        }
        let destination = queue.destination
        let client = worker
        frozen = Set(snapshot.map(\.id))
        stopping = false
        batchTask = Task { [self] in
            defer {
                active = nil
                frozen.removeAll()
                exportMessage = nil
                exportFraction = nil
                stopping = false
                batchTask = nil
                tryPendingPreview()
            }
            for (jobIndex, item) in snapshot.enumerated() where !stopping {
                active = item.id
                exportFraction = Double(jobIndex) / Double(snapshot.count)
                exportMessage = "Preparing export"
                if let runningPreview, conflicts(item, runningPreview.recording) {
                    deferRunningPreview()
                    await previewTask?.value
                }
                guard !stopping, let index = queue.recordings.firstIndex(where: { $0.id == item.id }) else { break }
                let attempt = UUID()
                queue.recordings[index].attempt = attempt
                queue.recordings[index].exportIssue = nil
                guard persist() else { queue.recordings[index].attempt = nil; break }
                do {
                    let journal = try journalURL(job: item.id, attempt: attempt)
                    var request = WorkerRequest(.export, recording: item)
                    request.requestID = attempt
                    request.destination = destination
                    request.journal = journal.path
                    let frozenRequest = request
                    let task = Task {
                        try await client.run(frozenRequest) { [weak self] event in
                            guard event.event == .progress else { return }
                            Task { @MainActor in
                                guard let self, self.active == item.id, !self.stopping,
                                      self.queue.recordings.first(where: { $0.id == item.id })?.attempt == attempt else { return }
                                self.exportMessage = event.message
                                if let fraction = event.fraction, (0...1).contains(fraction) {
                                    let progress = (Double(jobIndex) + fraction) / Double(snapshot.count)
                                    self.exportFraction = max(self.exportFraction ?? 0, progress)
                                }
                            }
                        }
                    }
                    exportTask = task
                    do {
                        let result = try await task.value
                        guard let receipt = result.receipt else { throw WorkerError.protocolViolation }
                        finish(item.id, receipt: receipt, journal: journal)
                    } catch {
                        let issue = error is CancellationError ? nil : error.localizedDescription
                        await recover(item.id, attempt: attempt, failure: issue, client: client)
                    }
                    exportTask = nil
                } catch {
                    queue.recordings[index].attempt = nil
                    queue.recordings[index].exportIssue = error.localizedDescription
                    persist()
                }
            }
        }
    }

    func stopBatch() {
        guard batchTask != nil else { return }
        stopping = true
        exportTask?.cancel()
    }

    func prepareToQuit() async {
        isQuitting = true
        let listener = listenTask
        let early = earlyReader
        stopBatch()
        cancelPreview()
        clearListening()
        inspectionTask?.cancel()
        recoveryTask?.cancel()

        await batchTask?.value
        await previewTask?.value
        await listener?.value
        await early?.value
        await inspectionTask?.value
        await recoveryTask?.value
        try? FileManager.default.removeItem(at: auditionRoot)
        auditionSession = nil
    }

    private func recoverInterrupted() {
        guard !isQuitting, recoveryTask == nil, worker.isConfigured else { return }
        recoveryTask = Task {
            defer { recoveryTask = nil }
            let interrupted = queue.recordings.filter { $0.attempt != nil && !frozen.contains($0.id) }
            for item in interrupted where !Task.isCancelled {
                if let attempt = item.attempt {
                    await recover(item.id, attempt: attempt, failure: "Export was interrupted. You can run it again.",
                                  client: worker)
                }
            }
        }
    }

    func recheck(_ item: Recording) {
        guard let attempt = item.attempt else { return }
        Task { await recover(item.id, attempt: attempt, failure: "Export was interrupted. You can run it again.", client: worker) }
    }

    private func recover(_ id: UUID, attempt: UUID, failure: String?, client: WorkerClient) async {
        guard queue.recordings.first(where: { $0.id == id })?.attempt == attempt else { return }
        do {
            let journal = try journalURL(job: id, attempt: attempt)
            if FileManager.default.fileExists(atPath: journal.path) {
                var request = WorkerRequest(.recover)
                request.job = id
                request.attempt = attempt
                request.journal = journal.path
                let result = try await client.run(request)
                if let receipt = result.receipt { finish(id, receipt: receipt, journal: journal); return }
            }
            guard let index = queue.recordings.firstIndex(where: { $0.id == id && $0.attempt == attempt }) else { return }
            queue.recordings[index].attempt = nil
            queue.recordings[index].exportIssue = failure
            queue.recordings[index].reviewRequired = false
            if persist() { try? FileManager.default.removeItem(at: journal.deletingLastPathComponent()) }
        } catch is CancellationError {
            return
        } catch {
            guard let index = queue.recordings.firstIndex(where: { $0.id == id && $0.attempt == attempt }) else { return }
            queue.recordings[index].reviewRequired = true
            queue.recordings[index].exportIssue = error.localizedDescription
            persist()
        }
    }

    private func journalURL(job: UUID, attempt: UUID) throws -> URL {
        let location = store.directory.appending(path: "Attempts")
            .appending(path: job.uuidString).appending(path: attempt.uuidString)
        try FileManager.default.createDirectory(at: location, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return location.appending(path: "publication.json")
    }

    private func finish(_ id: UUID, receipt: Receipt, journal: URL) {
        guard let index = queue.recordings.firstIndex(where: { $0.id == id }) else { return }
        let previousAttempt = queue.recordings[index].attempt
        queue.recordings[index].attempt = nil
        queue.recordings[index].receipt = receipt
        queue.recordings[index].reviewRequired = false
        queue.recordings[index].exportIssue = nil
        if persist() {
            try? FileManager.default.removeItem(at: journal.deletingLastPathComponent())
            if selected?.id == id, !player.isPlaying { listenToFinished() }
        } else {
            queue.recordings[index].receipt = nil
            queue.recordings[index].attempt = previousAttempt
        }
    }

    private func resourcePressureChanged() {
        guard let pressureSource else { return }
        if pressureSource.data.contains(.critical) || pressureSource.data.contains(.warning) {
            pressure = pressureSource.data
            stabilization?.cancel()
            stabilization = Task {
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled, active != nil, runningPreview != nil { deferRunningPreview() }
            }
        } else {
            pressure = .normal
            stabilization?.cancel()
            stabilization = Task {
                try? await Task.sleep(for: .seconds(5))
                if !Task.isCancelled { tryPendingPreview() }
            }
        }
    }

    private func conflicts(_ export: Recording, _ preview: Recording) -> Bool {
        if pressure != .normal { return true }
        // Avoid competing for unified memory until simultaneous model runs are qualified.
        if export.recipe.usesMachineLearning && preview.recipe.usesMachineLearning { return true }
        let folder = export.outputFolder(queueDestination: queue.destination)
        let temporary = FileManager.default.temporaryDirectory
        let keys: Set<URLResourceKey> = [.volumeIdentifierKey, .volumeAvailableCapacityKey]
        guard let exportVolume = try? folder.resourceValues(forKeys: keys),
              let previewVolume = try? temporary.resourceValues(forKeys: keys),
              let exportID = exportVolume.volumeIdentifier as? NSObject,
              exportID == previewVolume.volumeIdentifier as? NSObject,
              let available = exportVolume.volumeAvailableCapacity else { return false }
        let seconds = export.track?.duration?.seconds ?? 0
        let rate = export.recipe.restore ? 44_100 : (export.track?.rate ?? 48_000)
        let hasStemBalance = export.recipe.activeStemBalance != nil
        let copies = (export.delivery == .mkv ? 4 : 3) + Int(export.recipe.effectsScratchCopies)
            + (export.recipe.balance ? 1 : 0) + (hasStemBalance ? 2 : 0)
        let videoBytes = export.delivery == .mkv ? Double(export.inspection?.identity.size ?? 0) : 0
        let modelScratch = hasStemBalance && rate != 44_100 ? 2 * 44_100.0 * 8 * seconds : 0
        let required = Double(copies * rate * 8) * seconds + modelScratch + videoBytes + 1_073_741_824
        return Double(available) < required
    }

    private func deferRunningPreview() {
        guard let runningPreview else { return }
        pending = pending ?? runningPreview
        retryPreviewAt = Date().addingTimeInterval(5)
        previewStatus = "Waiting for resources"
        previewFraction = nil
        previewToken = UUID()
        previewTask?.cancel()
    }

    func cancelPreview() {
        clearSliderDraft()
        pending = nil
        runningPreview = nil
        previewToken = UUID()
        previewTask?.cancel()
        previewStatus = nil
        previewFraction = nil
    }

    private func effectiveRecipe(_ recipe: Recipe) -> Recipe {
        var effective = recipe
        effective.stemBalance = recipe.activeStemBalance
        if !recipe.balance { effective.balanceAmount = .regular }
        if !recipe.autoEQ { effective.autoEQAmount = .regular }
        let bands = recipe.activeManualEQ
        effective.manualEQ = bands.isEmpty ? nil : bands
        return effective
    }

    private func matches(_ trial: Trial, recipe: Recipe, item: Recording) -> Bool {
        trial.key.recipe == effectiveRecipe(recipe) && trial.key.passage == passage &&
            trial.key.source == item.inspection?.identity && trial.key.stream == item.stream &&
            trial.key.reference == (recipe.balance ? item.balanceReference : nil) &&
            trial.key.noiseProfile == (recipe.noiseReductionDB == nil ? nil : item.noiseReference)
    }

    func requestPreview() {
        guard let item = selected, item.receipt == nil else { return }
        livePreview = true
        refreshPreview(force: true)
    }

    private func refreshPreview(force: Bool = false) {
        guard livePreview, !isScrubbingShow, let item = selected, item.receipt == nil else { return }
        let take: ComparisonTake? = comparison.map { $0.baseline == nil ? .baseline : .candidate }
        enqueuePreview(for: item, take: take, force: force)
        tryPendingPreview()
    }

    private func enqueuePreview(for recording: Recording, take: ComparisonTake?, force: Bool = false) {
        var item = recording
        guard let identity = item.inspection?.identity, let stream = item.stream else { return }
        let recipe = if let comparison {
            take == .baseline ? comparison.baselineRecipe : (draftRecipe ?? comparison.recipe)
        } else {
            draftRecipe ?? item.recipe
        }
        item.recipe = effectiveRecipe(recipe)
        guard let engine = worker.previewIdentity(for: item.recipe) else { return }
        let rate = take == .candidate ? comparison?.baseline?.processed.rate : nil
        let key = PreviewKey(engine: engine, source: identity, stream: stream, passage: passage,
                             recipe: item.recipe, reference: item.recipe.balance ? item.balanceReference : nil,
                             noiseProfile: item.recipe.noiseReductionDB == nil ? nil : item.noiseReference,
                             listeningRate: rate == (item.recipe.restore ? 44_100 : item.track?.rate) ? nil : rate)
        if pending?.key == key, pending?.comparisonTake == take { return }
        if previewToken == runningToken, runningPreview?.key == key, runningPreview?.comparisonTake == take { return }
        let displayed = switch take {
        case .candidate: comparison?.candidate
        case .baseline: comparison?.baseline
        case nil: pinned
        }
        if !force, runningPreview == nil, pending == nil, displayed?.key == key { return }

        pending = PreviewRequest(key: key, recording: item, comparisonTake: take)
        previewFraction = nil
        previewStatus = "Updating preview"
        if let runningPreview {
            previewToken = UUID()
            guard let runningDirectory else { previewTask?.cancel(); return }
            let old = runningPreview.key
            let rate = item.track?.rate
            let sharesDecode = old.source == key.source && old.stream == key.stream && old.passage == key.passage &&
                (old.recipe.restore == key.recipe.restore || rate == 44_100) &&
                (old.recipe.activeStemBalance == nil) == (key.recipe.activeStemBalance == nil)
            let reusableModel = (old.recipe.restore && key.recipe.restore) || key.recipe.activeStemBalance != nil
            let marker = runningDirectory.appending(path: "superseded")
            if !sharesDecode || !reusableModel ||
                (!FileManager.default.fileExists(atPath: marker.path) && (try? Data().write(to: marker)) == nil) {
                previewTask?.cancel()
            }
        }
    }

    private func tryPendingPreview() {
        guard !isQuitting, previewTask == nil, let next = pending,
              next.recording.id == selected?.id else { return }
        do {
            try worker.validatePreviewSource(next.recording.path, identity: next.key.source)
        } catch {
            pending = nil
            previewStatus = nil
            listeningIssue = error.localizedDescription
            return
        }
        if let cached = cache.last(where: { $0.0 == next.key })?.1,
           FileManager.default.fileExists(atPath: cached.processed.path),
           FileManager.default.fileExists(atPath: cached.original.path) {
            pending = nil
            previewStatus = nil
            listeningIssue = nil
            completePreview(cached, for: next)
            tryPendingPreview()
            return
        }
        let exporting = queue.recordings.first { $0.id == active }
        if (pressure != .normal || (exporting.map { conflicts($0, next.recording) } ?? false)
            || (active != nil && (retryPreviewAt ?? .distantPast) > Date())) {
            previewStatus = "Waiting for resources"
            return
        }
        guard worker.isConfigured else {
            listeningIssue = WorkerError.configuration.localizedDescription
            pending = nil
            previewStatus = nil
            return
        }
        pending = nil
        let token = UUID()
        previewToken = token
        runningPreview = next
        runningToken = token
        previewStatus = "Preparing preview"
        previewFraction = nil
        listeningIssue = nil
        let client = worker
        previewTask = Task { [self] in
            var directory: URL?
            defer {
                previewTask = nil
                runningPreview = nil
                runningToken = nil
                runningDirectory = nil
                if previewToken == token { previewStatus = nil; previewFraction = nil }
                if let directory, earlyDirectory != directory, !cache.contains(where: { $0.1.directory == directory }) {
                    try? FileManager.default.removeItem(at: directory)
                }
                tryPendingPreview()
            }
            do {
                guard previewToken == token, !Task.isCancelled else { return }
                let root = try newCacheDirectory()
                directory = root
                runningDirectory = root
                var request = WorkerRequest(.preview, recording: next.recording)
                request.passage = next.key.passage
                request.cache = root.path
                request.previewCheckpoints = auditionRoot.appending(path: "checkpoints").path
                request.rate = next.key.listeningRate
                #if DEBUG
                // A UI regression test holds only the repair render while the Original reader runs.
                if let path = ProcessInfo.processInfo.environment["AUDIO_REPAIR_TEST_PREVIEW_GATE"] {
                    let directory = URL(fileURLWithPath: path, isDirectory: true)
                    let hold = directory.appending(path: "hold-preview")
                    if FileManager.default.fileExists(atPath: hold.path) {
                        try Data().write(to: directory.appending(path: "preview-is-blocked"))
                        while FileManager.default.fileExists(atPath: hold.path) {
                            try await Task.sleep(for: .milliseconds(40))
                        }
                    }
                }
                #endif
                let prepared = PreviewEvents()
                let final = try await client.run(request) { [weak self] event in
                    prepared.append(event)
                    Task { @MainActor in
                        guard let self, self.runningToken == token else { return }
                        if self.previewToken != token {
                            if event.event == .progress, self.pending != nil,
                               self.previewStatus != "Waiting for resources",
                               FileManager.default.fileExists(atPath: root.appending(path: "superseded").path),
                               ["Loading repair model", "Restoring audio", "Separating stems"].contains(event.message ?? "") {
                                self.previewStatus = event.message
                                self.previewFraction = event.fraction
                            }
                            return
                        }
                        if event.event == .progress {
                            self.previewStatus = event.message
                            self.previewFraction = event.fraction
                        }
                        if event.event == .original, let take = event.take {
                            self.presentEarlyOriginal(take, directory: root)
                        }
                    }
                }
                guard previewToken == token else { return }
                guard var original = prepared.original, let candidate = prepared.candidate else {
                    throw WorkerError.protocolViolation
                }
                original.loudness = final.originalLoudness
                let trial = Trial(original: original, processed: candidate, stages: final.stages,
                                  directory: root, key: next.key)
                cache.removeAll { $0.0 == next.key }
                cache.append((next.key, trial))
                completePreview(trial, for: next)
                while cache.count > 3, let index = cache.firstIndex(where: {
                    $0.1.directory != pinned?.directory && $0.1.directory != comparison?.baseline?.directory
                        && $0.1.directory != comparison?.candidate?.directory && $0.1.directory != root
                }) {
                    let old = cache.remove(at: index)
                    try? FileManager.default.removeItem(at: old.1.directory)
                }
            } catch is CancellationError {
                // If Original became ready, its decoded buffer stays available.
            } catch {
                if previewToken == token { listeningIssue = error.localizedDescription }
            }
        }
    }

    private func presentEarlyOriginal(_ take: AudioTake, directory: URL) {
        guard comparison == nil, !player.ready, listenTask == nil, earlyReader == nil else { return }
        let early = PlaybackBlock(original: take, candidate: nil, aligned: false, issue: nil)
        earlyDirectory = directory
        block = early
        earlyReader = Task {
            defer { earlyReader = nil }
            try? await player.load(early, at: take.start.seconds, chosenSide: .original, match: false,
                                   autoplay: false, loop: shouldLoop(at: take.start.seconds))
        }
    }

    private func releaseEarlyOriginal() {
        earlyReader?.cancel()
        guard let directory = earlyDirectory else { return }
        earlyDirectory = nil
        let reader = earlyReader
        let writer = previewTask
        Task {
            await reader?.value
            await writer?.value
            if !cache.contains(where: { $0.1.directory == directory }) {
                try? FileManager.default.removeItem(at: directory)
            }
        }
    }

    private func completePreview(_ trial: Trial, for request: PreviewRequest) {
        switch request.comparisonTake {
        case .baseline:
            guard comparison != nil else { return }
            comparison?.baseline = trial
            presentComparison(reposition: !listeningWhilePreviewUpdates)
            if let item = selected {
                runningPreview = nil
                enqueuePreview(for: item, take: .candidate)
            }
        case .candidate:
            guard comparison?.baseline != nil else { return }
            comparison?.candidate = trial
            presentComparison()
        case nil:
            show(trial)
        }
    }

    private func show(_ trial: Trial) {
        let reposition = pinned?.key.passage != nil && pinned?.key.passage != trial.key.passage
        pinned = trial
        previewStages = trial.stages
        let aligned = trial.original.start == trial.processed.start &&
            trial.original.frames == trial.processed.frames && trial.original.rate == trial.processed.rate
        let next = PlaybackBlock(original: trial.original, candidate: trial.processed, aligned: aligned, issue: nil)
        present(next, reposition: reposition)
    }

    func beginComparison() {
        guard let pinned, let selected, selected.receipt == nil, selected.attempt == nil,
              !frozen.contains(selected.id), comparison == nil, !isPreviewOutdated else { return }
        cancelPreview()
        comparison = Comparison(baselineRecipe: selected.recipe, previousSide: player.side,
                                recipe: selected.recipe, baseline: pinned)
        self.pinned = nil
        desiredSide = .original
        presentComparison()
    }

    func setComparisonRecipe(_ recipe: Recipe) {
        guard comparison != nil else { return }
        clearSliderDraft()
        comparison?.recipe = recipe
        refreshPreview()
    }

    func applyComparison() {
        guard canApplyComparison, let id = queue.selected, let comparison, let trial = comparison.candidate else { return }
        self.comparison = nil
        cancelPreview()
        edit(id) { $0.recipe = comparison.recipe; $0.exportIssue = nil }
        desiredSide = .candidate
        show(trial)
    }

    func cancelComparison() {
        guard let comparison else { return }
        self.comparison = nil
        cancelPreview()
        if let baseline = comparison.baseline {
            desiredSide = comparison.previousSide
            show(baseline)
        }
    }

    private func presentComparison(reposition: Bool = false) {
        guard let comparison, let baseline = comparison.baseline else { return }
        let base = baseline.processed
        let other = comparison.candidate?.processed
        let aligned = other.map {
            $0.rate == base.rate && abs($0.frames - base.frames) <= 2 &&
                abs($0.start.seconds - base.start.seconds) <= 1 / Double(base.rate)
        } ?? false
        let next = PlaybackBlock(original: base, candidate: other, aligned: aligned,
                                 issue: other != nil && !aligned ? "These two previews have different audio grids." : nil)
        present(next, reposition: reposition)
    }

    private func present(_ next: PlaybackBlock, reposition: Bool = false) {
        guard let range = next.previewRange(for: desiredSide) else { return }
        releaseEarlyOriginal()
        isPrefetching = false
        let time = (!reposition || listeningWhilePreviewUpdates) &&
            (range.start..<(range.start + range.duration)).contains(player.position)
            ? player.position : range.start
        listeningWhilePreviewUpdates = false
        block = next
        listeningIssue = next.issue
        loadPreview(next, at: time, play: playbackRequested)
    }

    func chooseSide(_ side: ListeningSide) {
        desiredSide = side
        if player.canSwitch {
            player.select(side)
        } else if selected?.receipt != nil && !isAuditioningPreview {
            useSingleSide = side
            seek(player.position, play: player.isPlaying, preservePassage: true)
        } else if let block {
            present(block)
        }
    }

    func seekPreview(to elapsed: Double) {
        guard elapsed.isFinite, let range = previewPlaybackRange, let block else { return }
        loadPreview(block, at: range.seekTime(at: elapsed), play: playbackRequested)
    }

    func changeLoop(_ enabled: Bool) {
        loop = enabled
        if let range = previewPlaybackRange {
            seekPreview(to: enabled ? 0 : range.elapsed(at: player.position))
        } else {
            seek(enabled ? passage.start.seconds : player.position, play: playbackRequested, preservePassage: true)
        }
    }

    func locateTake(_ side: ListeningSide) {
        guard let item = selected, let url = FilePanels.locate() else { return }
        relink(item, to: url, finished: side == .candidate)
    }

    func retryPair() {
        useSingleSide = nil
        seek(player.position, play: player.isPlaying, preservePassage: true)
    }

    func listenToFinished() {
        let playing = player.isPlaying
        let position = player.ready ? player.position : passage.start.seconds
        livePreview = false
        cancelPreview()
        comparison = nil
        clearListening()
        seek(position, play: playing, preservePassage: true)
    }

    func changeMatch() {
        if let block, pinned != nil || comparison?.baseline != nil {
            present(block)
        } else if selected?.receipt != nil, player.ready {
            seek(player.position, play: player.isPlaying, preservePassage: true)
        }
    }

    func togglePlay() {
        if let pendingPreviewSeekPlay {
            self.pendingPreviewSeekPlay = !pendingPreviewSeekPlay
            return
        }
        if player.isPlaying { player.pause(); return }
        do {
            if player.ready && player.position + 0.005 < player.bufferedEnd.seconds {
                try player.play()
            } else if let range = previewPlaybackRange, let block {
                loadPreview(block, at: range.start, play: true)
            } else {
                let at = player.position + 0.005 >= duration ? passage.start.seconds : player.position
                seek(at, play: true, preservePassage: true)
            }
        } catch {
            listeningIssue = error.localizedDescription
        }
    }

    func scrubWholeShow(to time: Double) {
        guard livePreview, !isQuitting, let item = selected, item.receipt == nil, item.track != nil,
              duration > 0, time.isFinite else { return }
        if !isScrubbingShow {
            isScrubbingShow = true
            cancelPreview()
            comparison?.baseline = nil
            comparison?.candidate = nil
        }
        scrubTarget = min(max(0, time), max(0, duration - 0.05))
        guard showScrubTask == nil else { return }
        showScrubTask = Task {
            do {
                try await Task.sleep(for: .milliseconds(100))
                guard selected?.id == item.id, let target = scrubTarget else { return }
                showScrubTask = nil
                startLiveSource(item, at: target, play: playbackRequested)
            } catch {}
        }
    }

    private func startLiveSource(_ item: Recording, at target: Double, play: Bool) {
        // Cancel the previous audio read, while a separate worker prepares the updated repair.
        clearListening(resetSide: false, preserveShowScrub: true)
        listeningWhilePreviewUpdates = true
        player.stop(position: target)
        readBlock(item, start: MediaTime(seconds: target), append: false, play: play)
    }

    func seek(_ time: Double, play: Bool = false, preservePassage: Bool = false) {
        guard !isQuitting, let item = selected, item.track != nil, duration > 0, time.isFinite else { return }
        let target = min(max(0, time), max(0, duration - 0.05))
        if !preservePassage {
            let wasScrubbing = isScrubbingShow
            showScrubTask?.cancel()
            showScrubTask = nil
            scrubTarget = nil
            isScrubbingShow = false
            if changePassage(item.id, to: Passage(start: target, duration: passage.duration.seconds)) || wasScrubbing {
                startLiveSource(item, at: target, play: play)
                refreshPreview()
                return
            }
        }
        if let block, let range = previewPlaybackRange {
            loadPreview(block, at: range.seekTime(at: target - range.start), play: play)
            return
        }
        clearListening(resetSide: false)
        player.stop(position: target)
        readBlock(item, start: MediaTime(seconds: target), append: false, play: play)
    }

    private func loadPreview(_ block: PlaybackBlock, at time: Double, play: Bool) {
        let token = UUID()
        listenToken = token
        listenTask?.cancel()
        loading = false
        pendingPreviewSeekPlay = play
        listenTask = Task {
            defer {
                if listenToken == token {
                    listenTask = nil
                    pendingPreviewSeekPlay = nil
                }
            }
            do {
                let atStart = abs(time - (previewPlaybackRange?.start ?? passage.start.seconds)) < 0.002
                try await player.load(block, at: time, chosenSide: desiredSide, match: matchLevels,
                                      autoplay: false, loop: loop && atStart)
                if listenToken == token, pendingPreviewSeekPlay == true { try player.play() }
            } catch is CancellationError {
            } catch {
                if listenToken == token { listeningIssue = error.localizedDescription }
            }
        }
    }

    private func clearListening(resetSide: Bool = true, preserveShowScrub: Bool = false) {
        if !preserveShowScrub {
            showScrubTask?.cancel()
            showScrubTask = nil
            scrubTarget = nil
            isScrubbingShow = false
        }
        listeningWhilePreviewUpdates = false
        releaseEarlyOriginal()
        listenToken = UUID()
        listenTask?.cancel()
        listenTask = nil
        pendingPreviewSeekPlay = nil
        player.stop()
        pinned = nil
        block = nil
        previewStages = nil
        loading = false
        isPrefetching = false
        listeningIssue = nil
        prefetchFailed = false
        if resetSide {
            desiredSide = .original
            useSingleSide = nil
            finishedPlaybackFallback = nil
        }
    }

    private func newCacheDirectory() throws -> URL {
        if auditionSession == nil { auditionSession = try AuditionSession(directory: auditionRoot) }
        let destination = auditionRoot.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return destination
    }

    private func shouldLoop(at start: Double) -> Bool {
        loop && abs(start - passage.start.seconds) < 0.002
    }

    private func readBlock(_ item: Recording, start: MediaTime, append: Bool, play: Bool) {
        guard listenTask == nil else { return }
        let end = loop && !isScrubbingShow ? min(duration, passage.start.seconds + passage.duration.seconds) : duration
        let looping = !append && !isScrubbingShow && shouldLoop(at: start.seconds)
        let length = min(end - start.seconds, looping ? 120 : 12)
        guard length > 0.005 else { return }
        let token = listenToken
        let client = worker
        // Continuation blocks follow the currently loaded take when a finished pair couldn't align.
        let singleSide = useSingleSide ?? (append && finishedPlaybackFallback != nil ? player.side : nil)
        loading = !append
        if !append { pendingPreviewSeekPlay = play }
        isPrefetching = append
        listenTask = Task {
            var directory: URL?
            defer {
                if let directory { try? FileManager.default.removeItem(at: directory) }
                if listenToken == token {
                    listenTask = nil
                    loading = false
                    isPrefetching = false
                    if !append { pendingPreviewSeekPlay = nil }
                }
            }
            do {
                let root = try newCacheDirectory()
                directory = root
                var request = WorkerRequest(.listen, recording: item)
                request.cache = root.path
                request.passage = Passage(start: start, duration: length)
                request.receipt = item.receipt
                request.measure = !append && item.receipt != nil
                if let singleSide { request.side = singleSide == .original ? "original" : "finished" }
                let events = PreviewEvents()
                let outcome = try await client.run(request) { events.append($0) }
                guard listenToken == token else { return }
                let next = PlaybackBlock(original: outcome.original ?? events.original,
                                         candidate: outcome.candidate, aligned: outcome.aligned == true,
                                         issue: outcome.originalIssue ?? outcome.finishedIssue)
                if append {
                    try await player.append(next)
                } else {
                    if item.receipt != nil, singleSide == nil {
                        updateFinishedPlayback(for: item, original: next.original != nil,
                                               finished: next.candidate != nil, aligned: next.canSwitch)
                    }
                    let detail = next.canSwitch || next.original == nil || next.candidate == nil ? next.issue :
                        "Unable to verify alignment. Either file can still play on its own."
                    listeningIssue = detail
                    // Only descriptors for previews are reusable. Worker blocks are consumed and then reclaimed.
                    block = next
                    try await player.load(next, at: start.seconds, chosenSide: desiredSide, match: matchLevels,
                                          autoplay: false, loop: looping)
                    if listenToken == token, pendingPreviewSeekPlay == true { try player.play() }
                }
            } catch is CancellationError {
            } catch {
                if listenToken == token {
                    listeningIssue = error.localizedDescription
                    prefetchFailed = append
                    if item.receipt != nil && !append {
                        if let singleSide, finishedPlaybackFallback != nil {
                            finishedPlaybackFallback?.takes.remove(singleSide)
                            if missingTake(singleSide, in: item) {
                                finishedPlaybackFallback?.takesToLocate.insert(singleSide)
                            }
                        } else {
                            updateFinishedPlayback(for: item, original: false, finished: false, aligned: false)
                        }
                    }
                }
            }
        }
    }

    private func updateFinishedPlayback(for item: Recording, original: Bool, finished: Bool, aligned: Bool) {
        guard !aligned else { finishedPlaybackFallback = nil; return }
        var takes = Set<ListeningSide>()
        var toLocate = Set<ListeningSide>()
        for (side, isAvailable) in [(ListeningSide.original, original), (.candidate, finished)] {
            if isAvailable { takes.insert(side) }
            else if missingTake(side, in: item) { toLocate.insert(side) }
        }
        finishedPlaybackFallback = FinishedPlaybackFallback(takes: takes, takesToLocate: toLocate)
    }

    private func missingTake(_ side: ListeningSide, in item: Recording) -> Bool {
        guard let path = side == .original ? item.path : item.receipt?.path else { return true }
        return !FileManager.default.fileExists(atPath: path)
    }

    private func tick() {
        guard !isQuitting else { return }
        if pending != nil { tryPendingPreview() }
        player.tick()
        guard player.isPlaying, let item = selected else { return }
        if player.isLooping { return }
        let position = player.position
        let mayLoop = loop && !isScrubbingShow
        let limit = min(duration, mayLoop ? passage.start.seconds + passage.duration.seconds : duration)
        let end = player.bufferedEnd.seconds
        if let range = previewPlaybackRange {
            if position >= end - 0.01 {
                if loop, let block { loadPreview(block, at: range.start, play: true) }
                else { player.pause() }
            }
            return
        }
        if mayLoop && position >= limit - 0.015 {
            seek(passage.start.seconds, play: true, preservePassage: true)
            return
        }
        if end - position < 6 && limit - end > 0.01 && !isPrefetching && !prefetchFailed {
            readBlock(item, start: player.bufferedEnd, append: true, play: true)
        }
        if position >= end - 0.003 && (limit - end < 0.01 || prefetchFailed) {
            player.pause()
        }
    }
}

private final class PreviewEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var first: AudioTake?
    private var second: AudioTake?
    var original: AudioTake? { lock.withLock { first } }
    var candidate: AudioTake? { lock.withLock { second } }

    func append(_ event: WorkerEvent) {
        guard let take = event.take else { return }
        lock.withLock {
            if event.event == .original { first = take }
            if event.event == .preview { second = take }
        }
    }
}
