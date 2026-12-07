import AppKit
import AudioRepairCore
import AVFAudio
import SwiftUI

struct NoiseProfileReview: View {
    let recording: Recording
    let passage: Passage
    let worker: WorkerClient
    let confirm: (Passage) -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var candidates: [Passage]?
    @State private var selection: Passage?
    @State private var searchProgress: Double?
    @State private var searchError: String?
    @State private var reviewError: String?
    @State private var snippet: Data?
    @State private var waveform: NSImage?
    @State private var trialRequest: Passage?
    @State private var trial: Trial?
    @State private var player: AVAudioPlayer?
    @State private var playingTrial = false

    private struct Trial {
        let original: Data
        let filtered: Data
        let removed: Data
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Find Noise Profile").font(.headline)
            if let searchError {
                Text(searchError)
            } else if let candidates {
                if candidates.isEmpty {
                    Text("No suitable noise-only passages found. You can still choose a passage manually.")
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("Suggested passages", selection: $selection) {
                            ForEach(candidates, id: \.self) { candidate in
                                Text(TimeLabel.format(candidate.start.seconds, tenths: true)).tag(Optional(candidate))
                            }
                        }
                        .pickerStyle(.segmented)
                        if let waveform {
                            Image(nsImage: waveform).resizable().frame(height: 62)
                                .accessibilityLabel("Candidate waveform")
                        }
                        HStack {
                            Button("Play Candidate") { if let snippet { play(snippet, inTrial: false) } }
                                .disabled(snippet == nil)
                            Button("Stop") { stop() }.disabled(player == nil)
                        }
                        Divider()
                        Text("Noise Reduction on the preview passage").font(.subheadline)
                        Text("The comparison uses Noise Reduction alone on a short excerpt at the start of your preview.")
                            .font(.caption).foregroundStyle(.secondary)
                        if let trial {
                            HStack {
                                Button("Original") { play(trial.original, inTrial: true) }
                                Button("Noise Reduced") { play(trial.filtered, inTrial: true) }
                                Button("Removed Noise") { play(trial.removed, inTrial: true) }
                            }
                        } else if trialRequest != nil, reviewError == nil {
                            ProgressView("Preparing comparison").controlSize(.small)
                        } else {
                            Button("Prepare Comparison") {
                                reviewError = nil
                                trialRequest = selection
                            }
                            .disabled(selection == nil || trialRequest == selection)
                        }
                        if let reviewError { Text(reviewError).font(.caption).foregroundStyle(.secondary) }
                    }
                }
            } else if let searchProgress {
                ProgressView("Searching for steady noise", value: searchProgress)
            } else {
                ProgressView("Searching for steady noise")
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Use This Profile") {
                    guard let selection else { return }
                    if confirm(selection) { dismiss() }
                    else { reviewError = "The recording is unavailable or its selected track has changed." }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selection == nil || snippet == nil)
            }
        }
        .padding(20)
        .frame(width: 490)
        .task { await findCandidates() }
        .task(id: selection) { await prepareSnippet(selection) }
        .task(id: trialRequest) { await prepareTrial(trialRequest) }
        .onChange(of: selection) {
            stop()
            snippet = nil
            waveform = nil
            trial = nil
            trialRequest = nil
            reviewError = nil
        }
        .onDisappear { stop() }
    }

    private func findCandidates() async {
        do {
            let request = WorkerRequest(.findNoiseProfiles, recording: recording)
            let result = try await worker.run(request) { event in
                guard let fraction = event.fraction else { return }
                Task { @MainActor in
                    if candidates == nil, searchError == nil { searchProgress = fraction }
                }
            }
            try Task.checkCancellation()
            guard let found = result.noiseProfiles else { throw WorkerError.protocolViolation }
            candidates = found
            selection = found.first
        } catch {
            if !Task.isCancelled { searchError = error.localizedDescription }
        }
    }

    private func prepareSnippet(_ candidate: Passage?) async {
        guard let candidate else { return }
        do {
            let folder = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            var request = WorkerRequest(.listen, recording: recording)
            request.passage = candidate
            request.cache = folder.path
            request.rate = min(recording.track?.rate ?? 48_000, 48_000)
            let result = try await worker.run(request)
            try Task.checkCancellation()
            guard selection == candidate, let original = result.original else { return }
            snippet = try Data(contentsOf: URL(fileURLWithPath: original.path))
            var artwork = WorkerRequest(.visualize)
            artwork.visualization = .waveform
            artwork.visualizationTake = original
            artwork.cache = folder.path
            _ = try await worker.run(artwork)
            try Task.checkCancellation()
            if selection == candidate {
                waveform = NSImage(contentsOf: folder.appending(path: "timeline.png"))
            }
        } catch {
            if !Task.isCancelled, selection == candidate {
                reviewError = error.localizedDescription
            }
        }
    }

    private func prepareTrial(_ candidate: Passage?) async {
        guard let candidate else { return }
        do {
            let folder = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            var request = WorkerRequest(.reviewNoiseProfile, recording: recording)
            request.noiseProfile = candidate
            request.passage = Passage(start: passage.start, duration: min(passage.duration.seconds, 8))
            request.cache = folder.path
            let result = try await worker.run(request)
            try Task.checkCancellation()
            guard selection == candidate, trialRequest == candidate else { return }
            guard let original = result.original, let filtered = result.candidate, let removed = result.noiseResidue
            else { throw WorkerError.protocolViolation }
            func read(_ take: AudioTake) throws -> Data { try Data(contentsOf: URL(fileURLWithPath: take.path)) }
            trial = try Trial(original: read(original), filtered: read(filtered), removed: read(removed))
        } catch {
            if !Task.isCancelled, selection == candidate, trialRequest == candidate {
                reviewError = error.localizedDescription
                trialRequest = nil
            }
        }
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return folder
    }

    private func play(_ audio: Data, inTrial: Bool) {
        let position = inTrial && playingTrial ? player?.currentTime ?? 0 : 0
        stop()
        do {
            let next = try AVAudioPlayer(data: audio)
            next.numberOfLoops = -1
            next.currentTime = min(position, next.duration)
            guard next.play() else { throw WorkerError.failed("The audio audition could not start.") }
            player = next
            playingTrial = inTrial
        } catch {
            reviewError = error.localizedDescription
        }
    }

    private func stop() {
        player?.stop()
        player = nil
        playingTrial = false
    }
}
