import AudioRepairCore
import CoreGraphics
import Foundation
import ImageIO
import Observation

@MainActor @Observable
final class TimelineArtwork {
    struct Key: Hashable, Sendable {
        let take: AudioTake
        let mode: AudioVisualizationMode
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

    func prepare(_ takes: [AudioTake], mode: AudioVisualizationMode?, allowsParallel: Bool, worker: WorkerClient) {
        limit = allowsParallel ? 2 : 1
        let available = Set(takes)
        images = images.filter { available.contains($0.key.take) }
        unavailable = unavailable.filter { available.contains($0.take) }

        // The visible plot comes first, followed by its A/B counterpart and then the other mode.
        if let mode {
            let alternate: AudioVisualizationMode = mode == .waveform ? .spectrogram : .waveform
            desired = [mode, alternate].flatMap { mode in takes.map { Key(take: $0, mode: mode) } }
        } else {
            desired = []
        }
        for (key, render) in renders where !available.contains(key.take) { render.task.cancel() }
        if !allowsParallel, renders.count > 1 {
            // Keep the highest-priority in-flight plot when the app needs the extra CPU slot.
            let retained = desired.first { renders[$0] != nil }
            for (key, render) in renders where key != retained { render.task.cancel() }
        }
        fillSlots(using: worker)
    }

    func stop() {
        desired = []
        for render in renders.values { render.task.cancel() }
    }

    private func fillSlots(using worker: WorkerClient) {
        guard let mode = desired.first?.mode else { return }
        let pending = desired.filter { images[$0] == nil && !unavailable.contains($0) }
        for key in pending where renders[key] == nil {
            guard renders.count < limit else { break }
            // Finish the visible pair before using spare capacity on the alternate mode.
            if key.mode != mode, pending.contains(where: { $0.mode == mode }) { break }
            start(key, using: worker)
        }
    }

    private func start(_ key: Key, using worker: WorkerClient) {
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
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeItem(at: directory) }
                var request = WorkerRequest(.visualize)
                request.cache = directory.path
                request.visualization = key.mode
                request.visualizationTake = key.take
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
                images[key] = image
            } catch {
                if !Task.isCancelled { unavailable.insert(key) }
            }
        }
        renders[key] = Render(task: task, startedAt: start)
    }

    private func reportProgress(_ fraction: Double, for key: Key, since start: ContinuousClock.Instant) {
        guard renders[key]?.startedAt == start, let progress = progress[key], fraction.isFinite,
              fraction > progress.fraction, fraction <= 1 else { return }
        let elapsed = start.duration(to: .now).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        let remaining = fraction >= 0.05 ? max(0, seconds * (1 - fraction) / fraction) : nil
        self.progress[key] = Progress(fraction: fraction, remainingSeconds: remaining)
    }
}
