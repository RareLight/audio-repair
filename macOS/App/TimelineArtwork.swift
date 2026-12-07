import AudioRepairCore
import CoreGraphics
import Foundation
import ImageIO
import Observation

@MainActor @Observable
final class TimelineArtwork {
    struct Key: Hashable, Sendable {
        let audio: String
        let mode: AudioVisualizationMode

        init(take: AudioTake, mode: AudioVisualizationMode) {
            audio = take.contentID ?? take.path
            self.mode = mode
        }
    }

    struct Progress {
        let fraction: Double
        let remainingSeconds: Double?
    }

    private struct Render {
        let task: Task<Void, Never>
        let startedAt: ContinuousClock.Instant
    }

    private(set) var images: [Key: CGImage] = [:]
    private(set) var unavailable = Set<Key>()
    private(set) var progress: [Key: Progress] = [:]
    @ObservationIgnored private var desired: [Key] = []
    @ObservationIgnored private var renders: [Key: Render] = [:]
    @ObservationIgnored private var limit = 1
    @ObservationIgnored private var sources: [Key: AudioTake] = [:]
    @ObservationIgnored private var recency: [Key] = []

    func prepare(_ takes: [AudioTake], mode: AudioVisualizationMode?, allowsParallel: Bool,
                 updating: Bool, worker: WorkerClient) {
        limit = allowsParallel ? 2 : 1
        sources = [:]
        desired = []
        if let mode, !updating {
            let alternate: AudioVisualizationMode = mode == .waveform ? .spectrogram : .waveform
            let modes = allowsParallel ? [mode, alternate] : [mode]
            for mode in modes {
                for take in takes {
                    let key = Key(take: take, mode: mode)
                    if sources.updateValue(take, forKey: key) == nil { desired.append(key) }
                }
            }
            if !allowsParallel { desired = Array(desired.prefix(1)) }
        }
        unavailable.formIntersection(desired)
        for (key, render) in renders where !desired.contains(key) { render.task.cancel() }
        fillSlots(using: worker)
    }

    func retry(_ key: Key, worker: WorkerClient) {
        unavailable.remove(key)
        fillSlots(using: worker)
    }

    func stop() {
        desired = []
        for render in renders.values { render.task.cancel() }
    }

    private func fillSlots(using worker: WorkerClient) {
        guard let visible = desired.first else { return }
        let pending = desired.filter { images[$0] == nil && !unavailable.contains($0) }
        for key in pending where renders[key] == nil {
            guard renders.count < limit else { break }
            if key != visible, pending.contains(visible) { break }
            guard let take = sources[key] else { continue }
            start(key, take: take, using: worker)
        }
    }

    private func start(_ key: Key, take: AudioTake, using worker: WorkerClient) {
        let start = ContinuousClock.now
        progress[key] = Progress(fraction: 0, remainingSeconds: nil)
        let task = Task { [self] in
            defer {
                progress.removeValue(forKey: key)
                renders.removeValue(forKey: key)
                fillSlots(using: worker)
            }
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            do {
                #if DEBUG
                if let path = ProcessInfo.processInfo.environment["AUDIO_REPAIR_TEST_PREVIEW_GATE"] {
                    let gate = URL(fileURLWithPath: path, isDirectory: true)
                    let hold = gate.appending(path: "hold-artwork")
                    if FileManager.default.fileExists(atPath: hold.path) {
                        try Data().write(to: gate.appending(path: "artwork-is-blocked"))
                        while FileManager.default.fileExists(atPath: hold.path) {
                            try await Task.sleep(for: .milliseconds(40))
                        }
                    }
                }
                #endif
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeItem(at: directory) }
                // Hold an independent link while the trial cache may evict its directory.
                let input = directory.appending(path: "audio.wav")
                try FileManager.default.linkItem(at: URL(fileURLWithPath: take.path), to: input)
                var request = WorkerRequest(.visualize)
                request.cache = directory.path
                request.visualization = key.mode
                request.visualizationTake = take.atPath(input.path)
                _ = try await worker.run(request) { [weak self] event in
                    guard event.event == .progress, let fraction = event.fraction else { return }
                    Task { @MainActor in self?.reportProgress(fraction, for: key, since: start) }
                }
                try Task.checkCancellation()
                let url = directory.appending(path: "timeline.png") as CFURL
                guard let source = CGImageSourceCreateWithURL(url, nil),
                      let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
                    throw WorkerError.protocolViolation
                }
                guard desired.contains(key) else { return }
                images[key] = image
                recency.removeAll { $0 == key }
                recency.append(key)
                let budget = 96 * 1_048_576
                var bytes = images.values.reduce(0) { $0 + $1.bytesPerRow * $1.height }
                for old in recency where bytes > budget && !desired.contains(old) {
                    if let evicted = images.removeValue(forKey: old) { bytes -= evicted.bytesPerRow * evicted.height }
                }
                recency.removeAll { images[$0] == nil }
            } catch {
                if !Task.isCancelled, desired.contains(key) { unavailable.insert(key) }
            }
        }
        renders[key] = Render(task: task, startedAt: start)
    }

    private func reportProgress(_ fraction: Double, for key: Key, since start: ContinuousClock.Instant) {
        guard renders[key]?.startedAt == start, let previous = progress[key], fraction.isFinite,
              fraction > previous.fraction, fraction <= 1 else { return }
        let elapsed = start.duration(to: .now).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        let remaining = fraction >= 0.05 ? max(0, seconds * (1 - fraction) / fraction) : nil
        progress[key] = Progress(fraction: fraction, remainingSeconds: remaining)
    }
}
