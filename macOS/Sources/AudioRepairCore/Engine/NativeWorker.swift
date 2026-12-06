import Darwin
import Foundation
import os

public enum NativeWorker {
    public static let rendererID = "swift-v2"

    public static func run(arguments: [String]) -> Int32 {
        guard arguments.count == 2 else { return 2 }
        do {
            let path = URL(fileURLWithPath: arguments[1])
            let request = try JSONDecoder().decode(WorkerRequest.self, from: Data(contentsOf: path))
            let worker = RequestWorker(request: request, temporaryRoot: path.deletingLastPathComponent())
            do {
                guard request.version == 1 else { throw WorkerError.protocolViolation }
                try worker.execute()
                return 0
            } catch {
                try worker.emit(.error) { $0.message = error.localizedDescription }
                return 1
            }
        } catch {
            try? FileHandle.standardError.write(contentsOf: Data((error.localizedDescription + "\n").utf8))
            return 2
        }
    }
}

struct RequestWorker {
    let request: WorkerRequest
    let temporaryRoot: URL
    let signpost = OSSignposter(subsystem: "AudioRepair", category: "Worker")

    func emit(_ kind: WorkerEvent.Kind, _ configure: (inout WorkerEvent) -> Void = { _ in }) throws {
        var event = WorkerEvent(requestID: request.requestID, event: kind)
        configure(&event)
        var line = try JSONEncoder().encode(event)
        guard line.count < 256 * 1024 else { throw WorkerError.protocolViolation }
        line.append(10)
        try FileHandle.standardOutput.write(contentsOf: line)
    }

    func progress(_ message: String) throws {
        try emit(.progress) { $0.message = message }
    }

    func execute() throws {
        switch request.operation {
        case .export:
            try export()
        case .recover:
            guard let path = request.journal, let attempt = request.attempt, let job = request.job else {
                throw WorkerError.protocolViolation
            }
            let receipt = try Publication(path: URL(fileURLWithPath: path)).recover(job: job, attempt: attempt)
            try emit(.result) { $0.receipt = receipt }
        case .inspect, .preview, .listen, .visualize:
            let cache = request.cache.map { URL(fileURLWithPath: $0, isDirectory: true) }
            let folder = cache ?? temporaryRoot
            let scratch = try makeScratch(in: folder, prefix: "audio-repair-work-")
            defer { try? FileManager.default.removeItem(at: scratch) }
            let tools = MediaTool(directory: scratch)
            if request.operation == .inspect {
                try inspect(tools: tools)
            } else if let cache {
                if request.operation == .preview {
                    try preview(cache: cache, tools: tools)
                } else if request.operation == .visualize {
                    try visualize(cache: cache, tools: tools)
                } else {
                    try listen(cache: cache, tools: tools)
                }
            } else {
                throw WorkerError.protocolViolation
            }
        }
    }

    private func inspect(tools: MediaTool) throws {
        guard let path = request.source else { throw WorkerError.protocolViolation }
        let interval = signpost.beginInterval("Inspection")
        defer { signpost.endInterval("Inspection", interval) }
        let url = URL(fileURLWithPath: path)
        let identity = try fileIdentity(url)
        let media = try MediaSource(url, tools: tools)
        var tracks: [AudioTrack] = []
        var budget = 512
        for track in media.inventory.streams.filter(\.stereo).prefix(64) {
            guard let origin = try? media.first(track, tools: tools) else { continue }
            let duration: MediaTime?
            if let length = track.length {
                duration = length
            } else if let length = MediaTiming.fraction(media.inventory.format.duration) {
                let end = try MediaTiming.add(media.inventory.start, length)
                let relative = try MediaTiming.add(end, origin, subtract: true)
                duration = relative.numerator >= 0 ? relative : .init(frame: 0, rate: 1)
            } else {
                duration = nil
            }
            var chapters: [Chapter] = []
            for cue in (media.inventory.chapters ?? []).prefix(budget) {
                guard let tick = MediaTiming.fraction(cue.time_base), tick.numerator > 0,
                      let absolute = try? MediaTiming.scale(tick, by: cue.start),
                      let start = try? MediaTiming.add(absolute, origin, subtract: true), start.numerator >= 0
                else { continue }
                if let duration, !MediaTiming.exceeds(duration, start) { continue }
                chapters.append(Chapter(start: start, title: String((cue.tags?["title"] ?? "").prefix(96))))
            }
            budget -= chapters.count
            let title = track.tags?["title"] ?? track.tags?["language"] ?? ""
            tracks.append(AudioTrack(index: track.index, codec: track.codec_name ?? "unknown", rate: track.rate,
                                     title: String(title.prefix(120)), default: track.disposition?["default"] == 1,
                                     origin: origin, duration: duration, chapters: chapters))
        }
        var problem: String?
        if media.inventory.video {
            do { try media.validatePreservation(tools: tools) }
            catch { problem = error.localizedDescription }
        }
        guard try fileIdentity(url) == identity else {
            throw WorkerError.failed("The recording changed during inspection.")
        }
        let inventory = Inspection(identity: identity, tracks: tracks, video: media.inventory.video, videoIssue: problem,
                                   hasAudio: media.inventory.streams.contains { $0.codec_type == "audio" })
        try emit(.result) { $0.inspection = inventory }
    }

    func source(tools: MediaTool) throws -> (MediaSource, MediaStream, MediaTime) {
        guard let path = request.source, let identity = request.identity else { throw WorkerError.protocolViolation }
        let url = URL(fileURLWithPath: path)
        guard try fileIdentity(url) == identity else {
            throw WorkerError.failed("The original recording has changed. Import it again to use this version.")
        }
        let source = try MediaSource(url, tools: tools)
        let track = try source.inventory.selected(request.stream)
        return (source, track, try source.first(track, tools: tools))
    }

    func reference(
        _ media: MediaSource, _ track: MediaStream, origin: MediaTime, rate: Int, tools: MediaTool
    ) throws -> (PCMSource, Range<Int64>)? {
        guard request.recipe?.balance == true, let reference = request.reference else { return nil }
        guard (3...120).contains(reference.duration.seconds) else {
            throw WorkerError.failed("A centered reference must be 3–120 seconds.")
        }
        let part = try media.decode(track, origin: origin, passage: reference, rate: rate, contextSeconds: 1,
                                    to: tools.directory.appending(path: "reference.pcm"), tools: tools)
        let expected = try MediaTiming.ceil(reference.duration, at: rate)
        guard (Int64(part.kept.count) - expected).magnitude <= 1 else {
            throw WorkerError.failed("The balance reference is not fully contained in the audio track.")
        }
        _ = try part.pcm.scan()
        return (part.pcm, part.kept)
    }

    func render(
        _ decoded: PCMSource, kept: Range<Int64>, recipe: Recipe, reference: (PCMSource, Range<Int64>)?,
        tools: MediaTool
    ) throws -> (PCMSource, StageResults) {
        let interval = signpost.beginInterval("DSP")
        defer { signpost.endInterval("DSP", interval) }
        return try NativeDSP.render(decoded, kept: kept, recipe: recipe, reference: reference,
                                    directory: tools.directory, progress: progress,
                                    stemBalance: { try adjustStem(from: $0, in: $1, adjustment: $2, tools: tools) },
                                    restore: { try restore($0, tools: tools) })
    }

    private func preview(cache: URL, tools: MediaTool) throws {
        guard let passage = request.passage, let recipe = request.recipe, recipe.isEnabled else {
            throw WorkerError.failed("Choose a repair before rendering a preview.")
        }
        let (media, track, origin) = try source(tools: tools)
        let rate = recipe.restore ? 44_100 : track.rate
        let listeningRate = request.rate ?? rate
        try progress("Decoding passage")
        let context = recipe.activeStemBalance == nil ? 1 : DemucsSchedule.previewContext
        let decoded = try media.decode(track, origin: origin, passage: passage, rate: rate, contextSeconds: context,
                                       to: tools.directory.appending(path: "dry.pcm"), tools: tools)
        let original = try audition(decoded.pcm, in: decoded.kept, start: decoded.relativeStart,
                                    rate: listeningRate, name: "original", cache: cache, tools: tools, measure: false)
        try emit(.original) { $0.take = original }
        let ref = try reference(media, track, origin: origin, rate: rate, tools: tools)
        let (processed, stages) = try render(decoded.pcm, kept: decoded.kept, recipe: recipe, reference: ref, tools: tools)
        let take = try audition(processed, in: decoded.kept, start: decoded.relativeStart, rate: listeningRate,
                                name: "preview", cache: cache, tools: tools, measure: true)
        guard try fileIdentity(media.url) == request.identity else {
            throw WorkerError.failed("The original recording changed during the preview.")
        }
        try emit(.preview) { $0.take = take }
        let level = try? loudness(URL(fileURLWithPath: original.path), tools: tools)
        try emit(.result) {
            $0.stages = stages
            $0.originalLoudness = level
        }
    }

    private func listen(cache: URL, tools: MediaTool) throws {
        guard let passage = request.passage else { throw WorkerError.protocolViolation }
        let receipt = request.receipt
        var original: AudioTake?, candidate: AudioTake?
        var originalIssue: String?, finishedIssue: String?
        func take(_ source: MediaSource, _ stream: MediaStream, _ origin: MediaTime, name: String) throws -> AudioTake {
            let rate = request.rate ?? receipt?.rate ?? stream.rate
            let decoded = try source.decode(stream, origin: origin, passage: passage, rate: rate, contextSeconds: 1,
                                            to: tools.directory.appending(path: "\(name).pcm"), tools: tools)
            return try audition(decoded.pcm, in: decoded.kept, start: decoded.relativeStart,
                                rate: rate, name: name, cache: cache, tools: tools, measure: request.measure == true)
        }
        if request.side != "finished" {
            do {
                let (media, stream, origin) = try source(tools: tools)
                original = try take(media, stream, origin, name: "original")
                guard try fileIdentity(media.url) == request.identity else {
                    original = nil
                    throw WorkerError.failed("The original recording changed during listening preparation.")
                }
                if receipt == nil { try emit(.original) { $0.take = original } }
            } catch {
                if receipt == nil { throw error }
                originalIssue = error.localizedDescription
            }
        }
        if let receipt, request.side != "original" {
            do {
                let path = URL(fileURLWithPath: receipt.path)
                guard try fileIdentity(path) == receipt.identity else {
                    throw WorkerError.failed("The finished file has changed.")
                }
                let finished = try MediaSource(path, tools: tools)
                candidate = try take(finished, finished.inventory.selected(receipt.stream), receipt.origin, name: "finished")
                guard try fileIdentity(path) == receipt.identity else {
                    candidate = nil
                    throw WorkerError.failed("The finished file changed during listening preparation.")
                }
            } catch {
                finishedIssue = error.localizedDescription
            }
        }
        guard original != nil || candidate != nil else {
            throw WorkerError.failed(originalIssue ?? finishedIssue ?? "No playable audio in this passage.")
        }
        var aligned = false
        if let original, let candidate, let receipt, receipt.aligned, receipt.tolerance.denominator > 0,
           receipt.tolerance.numerator >= 0, original.rate == candidate.rate,
           receipt.sourceIdentity == request.identity, receipt.sourceStream == request.stream {
            let offset = try MediaTiming.add(original.start, candidate.start, subtract: true)
            let tolerance = try MediaTiming.scale(receipt.tolerance, by: Int64(original.rate))
            let frames = max(1, tolerance.seconds.rounded(.toNearestOrEven))
            aligned = !MediaTiming.exceeds(offset, receipt.tolerance)
                && Double((original.frames - candidate.frames).magnitude) <= frames
        }
        try emit(.result) {
            $0.original = original
            $0.candidate = candidate
            $0.originalIssue = originalIssue
            $0.finishedIssue = finishedIssue
            $0.aligned = aligned
        }
    }
}
