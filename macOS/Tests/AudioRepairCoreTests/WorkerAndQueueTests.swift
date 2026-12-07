import Darwin
import Foundation
import Testing
@testable import AudioRepairCore

struct WorkerAndQueueTests {
    @Test func maximumPreviewZoomAlignsToThePhysicalPixelGrid() {
        var zoom = PreviewZoom()
        let source = 12_288
        let viewport = 1_462
        let span = PreviewZoom.nativeSpan(viewportPixels: viewport, sourcePixels: source)
        zoom.change(by: 0.01, at: 0.37, minimumSpan: span)
        let aligned = zoom.pixelAligned(sourcePixels: source, viewportPixels: viewport)
        #expect(aligned.span * Double(source) == Double(viewport))
        #expect(abs(aligned.start * Double(source) - (aligned.start * Double(source)).rounded()) < 1e-9)
        #expect(PreviewZoom.nativeSpan(viewportPixels: 100, sourcePixels: 50) == 1)
    }
    @Test func previewZoomKeepsThePointerOnTheSameTimeAndClampsToThePassage() {
        var zoom = PreviewZoom()
        zoom.change(by: 0.5, at: 0.75)
        #expect(zoom.span == 0.5)
        #expect(zoom.fraction(at: 0.75) == 0.75)
        #expect(zoom.location(of: 0.75) == 0.75)
        #expect(zoom.fraction(at: -1) == zoom.start)
        #expect(zoom.fraction(at: 2) == zoom.start + zoom.span)
        zoom.change(by: 0.01, at: 1)
        #expect(zoom.span == 0.125)
        #expect(zoom.start + zoom.span <= 1)
        zoom.change(by: 100, at: 0)
        #expect(zoom == PreviewZoom())
    }
    @Test func strengthDefaultsAndRoundTrips() throws {
        let old = Data(#"{"restore":false,"autoEQ":true,"balance":true}"#.utf8)
        var recipe = try JSONDecoder().decode(Recipe.self, from: old)
        #expect(recipe.balanceAmount == .regular)
        #expect(recipe.autoEQAmount == .regular)
        recipe.balanceAmount = .low
        recipe.autoEQAmount = .maximum
        let encoded = try JSONEncoder().encode(recipe)
        #expect(try JSONDecoder().decode(Recipe.self, from: encoded) == recipe)
        recipe.balanceAmount = .regular
        recipe.autoEQAmount = .regular
        #expect(try JSONDecoder().decode(Recipe.self, from: old) == recipe)
    }

    @Test func noiseReductionAndManualEQAreOptInAndRoundTrip() throws {
        var recipe = try JSONDecoder().decode(Recipe.self, from: Data(#"{"restore":false,"autoEQ":false,"balance":false}"#.utf8))
        #expect(recipe.noiseReductionDB == nil)
        #expect(recipe.manualEQ == nil)
        #expect(!recipe.isEnabled)
        recipe.manualEQ = Recipe.defaultManualEQ
        #expect(!recipe.isEnabled)
        let band = StageResults.Band(frequency: 450, gain_db: -2.5, q: 1.8)
        recipe.manualEQ?[1] = band
        #expect(recipe.processingOrder == [.manualEQ])
        recipe.noiseReductionDB = 6
        #expect(recipe.processingOrder == [.noiseReduction, .manualEQ])
        recipe.autoEQ = true
        #expect(recipe.processingOrder == [.noiseReduction, .autoEQ])
        let data = try JSONEncoder().encode(recipe)
        var saved = try JSONDecoder().decode(Recipe.self, from: data)
        #expect(saved == recipe)
        saved.autoEQ = false
        #expect(saved.activeManualEQ == [band])
    }

    @Test func previewScrubbingStaysOnItsPCMGrid() throws {
        let range = try #require(PreviewPlaybackRange(start: 100, frames: 30 * 48_000, rate: 48_000))
        #expect(range.duration == 30)
        #expect(range.elapsed(at: 105) == 5)
        #expect(range.elapsed(at: 200) == 30)
        #expect(range.seekTime(at: -10) == 100)
        #expect(range.seekTime(at: 15) == 115)
        #expect(range.seekTime(at: 100) == 130 - 1.0 / 48_000)
        let short = try #require(PreviewPlaybackRange(start: 999, frames: 7, rate: 44_100))
        #expect(short.seekTime(at: short.duration) < short.start + short.duration)
    }
    @Test func outputFolderFollowsExportPrecedence() {
        var recording = Recording(path: "/Recordings/Live Show.wav")
        #expect(recording.outputFolder(queueDestination: nil).path == "/Recordings")
        #expect(recording.outputFolder(queueDestination: "/Batch Outputs").path == "/Batch Outputs")
        recording.output = "/Custom Folder/Alternate Name.flac"
        #expect(recording.outputFolder(queueDestination: "/Batch Outputs").path == "/Custom Folder")
        recording.output = nil
        #expect(recording.outputFolder(queueDestination: "/Batch Outputs").path == "/Batch Outputs")
    }

    @Test func videoStartMismatchRequiresPerRecordingConsent() throws {
        let decoder = JSONDecoder()
        let inspection = try decoder.decode(Inspection.self, from: Data("""
            {
                "identity": {"device": 1, "inode": 2, "size": 3, "modified": 4},
                "tracks": [
                    {"index": 1, "codec": "ac3", "rate": 48000, "title": "", "default": true,
                     "origin": {"numerator": 1, "denominator": 2},
                     "duration": {"numerator": 60, "denominator": 1}, "chapters": []}
                ],
                "video": true,
                "videoIssue": "An audio stream starts at a different time than the video. Choose audio-only delivery."
            }
            """.utf8))
        var recording = Recording(path: "/Recordings/DVD.mkv", recipe: Recipe(restore: false, balance: true))
        recording.inspection = inspection
        recording.stream = 1
        recording.delivery = .mkv
        let encoder = JSONEncoder()
        recording = try decoder.decode(Recording.self, from: encoder.encode(recording))
        let warning = try #require(recording.videoTimingWarning)
        #expect(recording.blocker == warning)
        #expect(!recording.eligible)
        #expect(WorkerRequest(.export, recording: recording).repairVideoTimestamps == nil)

        recording.repairVideoTimestamps = true
        let saved = try decoder.decode(Recording.self, from: encoder.encode(recording))
        #expect(saved.videoTimingWarning == warning)
        #expect(saved.eligible)
        #expect(WorkerRequest(.export, recording: saved).repairVideoTimestamps == true)

        recording.inspection = Inspection(identity: inspection.identity, tracks: inspection.tracks, video: true,
                                          videoIssue: nil, hasAudio: true, videoStartMismatch: nil)
        recording.repairVideoTimestamps = nil
        recording.exportIssue = Inspection.audioContinuityWarning
        #expect(recording.videoTimingWarning == Inspection.audioContinuityWarning)
        #expect(!recording.eligible)
        recording.repairVideoTimestamps = true
        #expect(recording.eligible)

        recording.inspection = Inspection(identity: inspection.identity, tracks: inspection.tracks, video: true,
                                          videoIssue: "Unsupported video stream.", hasAudio: true,
                                          videoStartMismatch: nil)
        recording.exportIssue = nil
        #expect(recording.videoTimingWarning == nil)
        #expect(!recording.eligible)
        #expect(recording.blocker == "Unsupported video stream.")
        recording.delivery = .flac
        #expect(recording.eligible)
    }

    @Test("The worker uses its own Metal environment and preserves the tool search path")
    func workerEnvironment() {
        let workspace = URL(fileURLWithPath: "/tmp/audio-repair")
        let client = WorkerClient(workspace: workspace, nativeExecutable: workspace.appending(path: "worker"))
        let parent = [
            "MTL_DEBUG_LAYER": "1",
            "METAL_DEVICE_WRAPPER_TYPE": "1",
            "PATH": "/custom/bin",
        ]
        let worker = client.workerEnvironment(inheriting: parent)
        #expect(worker["MTL_DEBUG_LAYER"] == nil)
        #expect(worker["METAL_DEVICE_WRAPPER_TYPE"] == nil)
        #expect(worker["PATH"]?.hasSuffix(":/custom/bin") == true)
    }

    @Test("The Swift worker resolves Apollo assets without Python")
    func nativeApolloEnvironment() {
        let workspace = URL(fileURLWithPath: "/tmp/audio-repair")
        let client = WorkerClient(workspace: workspace, nativeExecutable: workspace.appending(path: "worker"))
        let restore = client.workerEnvironment(inheriting: [:], usesApollo: true)
        #expect(restore["AUDIO_REPAIR_APOLLO_MODELS"] == workspace.appending(path: "models/apollo-coreml-v1").path)
        #expect(client.workerEnvironment(inheriting: [:])["AUDIO_REPAIR_APOLLO_MODELS"] == nil)
        let override = client.workerEnvironment(inheriting: ["AUDIO_REPAIR_APOLLO_MODELS": "/other-models"], usesApollo: true)
        #expect(override["AUDIO_REPAIR_APOLLO_MODELS"] == "/other-models")
    }

    @Test func stemBalanceDecodesLegacyRecipesAndSurvivesQueuePersistence() throws {
        let legacy = Data(#"{"restore":false,"autoEQ":true,"balance":false}"#.utf8)
        var recipe = try JSONDecoder().decode(Recipe.self, from: legacy)
        #expect(recipe.stemBalance == nil)
        let single = Data(#"{"restore":false,"autoEQ":true,"balance":false,"stemBalance":{"stem":"drums","gainDB":-9}}"#.utf8)
        recipe = try JSONDecoder().decode(Recipe.self, from: single)
        #expect(recipe.activeStemBalance?.activeStems == [.drums])
        #expect(recipe.stemBalance?[.drums] == -9)
        #expect(recipe.stemBalance?[.vocals] == 0)
        recipe.stemBalance?[.vocals] = 2
        recipe.stemBalance?[.other] = -4
        let saved = try JSONEncoder().encode(recipe)
        #expect(try JSONDecoder().decode(Recipe.self, from: saved) == recipe)
        #expect(recipe.activeStemBalance?.activeStems == [.vocals, .drums, .other])
        let workspace = URL(fileURLWithPath: "/tmp/audio-repair")
        let worker = WorkerClient(workspace: workspace, nativeExecutable: workspace.appending(path: "worker"))
        #expect(worker.workerEnvironment(inheriting: [:])["AUDIO_REPAIR_DEMUCS"] == nil)
        #expect(worker.workerEnvironment(inheriting: [:], usesDemucs: true)["AUDIO_REPAIR_DEMUCS"] ==
                workspace.appending(path: "models/demucs-mlx-v1").path)
    }

    @Test func neutralStemGainsSkipTheModel() throws {
        let data = Data(#"{"restore":false,"autoEQ":false,"balance":false,"stemBalance":{"gains":{"vocals":0,"drums":0}}}"#.utf8)
        let decoded = try JSONDecoder().decode(Recipe.self, from: data)
        #expect(decoded.stemBalance?.isNeutral == true)
        #expect(decoded.activeStemBalance == nil)
        #expect(decoded.processingOrder.isEmpty)
        #expect(!decoded.isEnabled)
        #expect(!decoded.usesMachineLearning)
        #expect(StemBalanceAdjustment.gainLabel(0) == "+0 dB")
    }

    @Test("Worker events may be split across pipe reads")
    func framing() throws {
        let id = UUID()
        let progress = "{\"version\":1,\"requestID\":\"\(id)\",\"event\":\"progress\",\"fraction\":0.5}\n"
        let result = "{\"version\":1,\"requestID\":\"\(id)\",\"event\":\"result\"}\n"
        let fragments = Data((progress + result).utf8)
        var events: [WorkerEvent.Kind] = []
        var framer = EventFramer(id: id)
        for fragment in fragments {
            try framer.append(Data([fragment])) { events.append($0.event) }
        }
        #expect(events == [.progress, .result])
        #expect(try framer.finish(diagnostic: "", status: 0).event == .result)
    }

    @Test("Protocol rejects malformed and unrelated events", arguments: ["truncated", "version", "id", "oversize", "after-result"])
    func rejects(mode: String) throws {
        let id = UUID()
        let result = "{\"version\":1,\"requestID\":\"\(id)\",\"event\":\"result\"}"
        var framer = EventFramer(id: id)
        #expect(throws: WorkerError.self) {
            switch mode {
            case "truncated":
                try framer.append(Data(result.utf8)) { _ in }
                _ = try framer.finish(diagnostic: "", status: 0)
            case "version":
                let wrongVersion = result.replacingOccurrences(of: "version\":1", with: "version\":2")
                try framer.append(Data((wrongVersion + "\n").utf8)) { _ in }
            case "id":
                let wrongID = result.replacingOccurrences(of: id.uuidString, with: UUID().uuidString)
                try framer.append(Data((wrongID + "\n").utf8)) { _ in }
            case "oversize":
                try framer.append(Data(repeating: 65, count: 256 * 1024)) { _ in }
            default:
                try framer.append(Data((result + "\n" + result + "\n").utf8)) { _ in }
            }
        }
    }

    @Test("A frozen batch keeps its original membership and settings")
    func batch() throws {
        var state = QueueSnapshot()
        var item = try ready()
        let included = item.id
        state.recordings.append(item)
        item.id = UUID()
        item.included = false
        state.recordings.append(item)
        let frozen = state.frozenBatch()
        state.recordings[0].recipe.balance = true
        state.recordings[1].included = true
        #expect(frozen.map(\.id) == [included])
        #expect(frozen.first?.recipe.balance == false)
        #expect(state.frozenBatch().count == 2)
    }

    @Test("Queue round trip retains whole-show playback configuration")
    func queue() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = QueueStore(directory: folder)
        var state = QueueSnapshot()
        var item = try ready()
        item.lastPassage = Passage(start: 4_500, duration: 60)
        item.passages = [SavedPassage(stream: 0, range: item.lastPassage)]
        item.attempt = UUID()
        state.selected = item.id
        state.recordings = [item]
        try store.save(state)
        let reopened = try store.load()
        #expect(reopened.recordings == [item])
        #expect(reopened.selected == item.id)
        #expect(reopened.frozenBatch().isEmpty)
    }

    @Test("Launching applies the queue preference and keeps the other settings", arguments: [true, false])
    func queueOnLaunch(reopen: Bool) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = QueueStore(directory: folder)
        let item = try ready()
        var state = QueueSnapshot()
        state.recordings = [item]
        state.selected = item.id
        state.defaults = Recipe(restore: false, autoEQ: true, balance: true)
        state.destination = "/tmp/Exports"
        try store.save(state)

        for _ in 0..<2 {
            let launched = try store.loadForLaunch(reopenQueue: reopen)
            #expect(launched.recordings == (reopen ? [item] : []))
            #expect(launched.selected == (reopen ? item.id : nil))
            #expect(launched.defaults == state.defaults)
            #expect(launched.destination == state.destination)
            // Simulate another queue of work saved during the next session.
            if !reopen { try store.save(state) }
        }

        _ = try store.loadForLaunch(reopenQueue: reopen)
        let reenabled = try store.loadForLaunch(reopenQueue: true)
        #expect(reenabled.recordings == (reopen ? [item] : []))
        #expect(reenabled.selected == (reopen ? item.id : nil))
    }

    @Test("Processing stats survive a queue round trip and old receipts still decode", arguments: [true, false])
    func runStats(includeStats: Bool) throws {
        let receiptJSON = """
            {
                "path": "/tmp/Finished.flac",
                "identity": {"device":1,"inode":2,"size":3,"modified":4},
                "sourceIdentity": {"device":1,"inode":5,"size":6,"modified":7},
                "sha256": "test",
                "stream": 0, "sourceStream": 0,
                "sourceOrigin": {"numerator":0,"denominator":1},
                "origin": {"numerator":0,"denominator":1},
                "frames": 96000, "rate": 48000, "gain": 1, "aligned": true,
                "tolerance": {"numerator":1,"denominator":48000}
                \(includeStats ? #","runStats":{"elapsedSeconds":12.5,"peakWorkerRSSBytes":268435456}"# : "")
            }
            """
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = QueueStore(directory: folder)
        var state = QueueSnapshot()
        var item = try ready()
        item.receipt = try JSONDecoder().decode(Receipt.self, from: Data(receiptJSON.utf8))
        state.recordings = [item]
        try store.save(state)
        let reopened = try #require(store.load().recordings.first?.receipt)
        #expect(reopened.runStats?.elapsedSeconds == (includeStats ? 12.5 : nil))
        #expect(reopened.runStats?.peakWorkerRSSBytes == (includeStats ? 268_435_456 : nil))
    }

    @Test("Publication refuses to replace a file and recovers after either atomic install",
          arguments: PublicationMethod.allCases)
    func publicationInstall(_ method: PublicationMethod) throws {
        let folder = try makeScratch(in: FileManager.default.temporaryDirectory, prefix: "publication-test-")
        defer { try? FileManager.default.removeItem(at: folder) }
        let scratch = try makeScratch(in: folder, prefix: ".audio-repair-")
        let staged = scratch.appending(path: "staged.mkv")
        let output = folder.appending(path: "output.mkv")
        let contents = Data("verified output".utf8)
        try contents.write(to: staged)
        let occupied = Data("existing file".utf8)
        try occupied.write(to: output)
        #expect(throws: POSIXError(.EEXIST)) { try method.install(staged, at: output) }
        #expect(try Data(contentsOf: output) == occupied)
        #expect(try Data(contentsOf: staged) == contents)
        try FileManager.default.removeItem(at: output)

        let identity = try fileIdentity(staged)
        let zero = MediaTime(frame: 0, rate: 1)
        let receipt = Receipt(path: output.path, identity: identity, sha256: try fileDigest(staged), stream: 1,
                              sourceStream: 1, sourceIdentity: identity, sourceOrigin: zero, origin: zero,
                              frames: 48_000, rate: 48_000, gain: 1, aligned: true, tolerance: zero,
                              stages: nil, runStats: nil, videoTimestampsRepaired: true)
        let job = UUID()
        let attempt = UUID()
        let publication = Publication(path: folder.appending(path: "publication.json"))
        try publication.save(PublicationRecord(job: job, attempt: attempt, scratch: scratch.path,
                                               method: method, staged: staged.path, receipt: receipt))
        try method.install(staged, at: output)
        #expect(try publication.recover(job: job, attempt: attempt) == receipt)
        #expect(!existingEntry(scratch))
        #expect(try Data(contentsOf: output) == contents)
    }

    @Test("Cancellation terminates the worker's owned descendant group")
    func cancellation() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let shell = folder.appending(path: "test-worker")
        let pidFile = folder.appending(path: "pid")
        try Data("""
            #!/bin/sh
            /bin/sleep 30 &
            child=$!
            trap 'wait "$child"; exit 0' TERM
            printf '%s' "$child" > "\(pidFile.path)"
            wait "$child"
            """.utf8).write(to: shell)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
        let client = WorkerClient(workspace: folder, nativeExecutable: shell)
        let task = Task { try await client.run(WorkerRequest(.inspect)) }
        defer { task.cancel() }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: pidFile.path) {
            try await Task.sleep(for: .milliseconds(15))
        }
        let pid = try #require(Int32(String(contentsOf: pidFile, encoding: .utf8)))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while descendantIsRunning(pid), clock.now < deadline {
            try await clock.sleep(for: .milliseconds(20))
        }
        #expect(descendantIsRunning(pid) == false)
    }

    private func descendantIsRunning(_ pid: pid_t) -> Bool {
        // An exited child can remain visible to kill(pid, 0) until it is reaped.
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let read = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        if read == size { return info.pbi_status != SZOMB }
        return kill(pid, 0) == 0 || errno != ESRCH
    }

    private func ready() throws -> Recording {
        var item = Recording(path: "/tmp/Show.flac")
        let inspection = """
            {"identity":{"device":1,"inode":2,"size":3,"modified":4},"video":false,
             "tracks":[{"index":0,"codec":"flac","rate":96000,"title":"","default":true,
                        "origin":{"numerator":0,"denominator":1},"duration":{"numerator":7200,"denominator":1},
                        "chapters":[]}]}
            """
        item.inspection = try JSONDecoder().decode(Inspection.self, from: Data(inspection.utf8))
        item.stream = 0
        return item
    }
}
