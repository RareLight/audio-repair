import Darwin
import Foundation

extension RequestWorker {
    func export() throws {
        let started = ContinuousClock.now
        guard let journal = request.journal, let job = request.job, let recipe = request.recipe,
              let delivery = request.delivery, recipe.isEnabled else {
            throw WorkerError.failed("Choose a repair before exporting.")
        }
        let adjustment = recipe.activeStemBalance
        let progressPlan = ExportProgressPlan(recipe: recipe, video: delivery == .mkv)
        var overall = 0.0
        func report(_ message: String, _ fraction: Double? = nil) throws {
            if let fraction { overall = max(overall, fraction) }
            try progress(message, fraction: overall)
        }
        if adjustment != nil { _ = try DemucsAssets.locate() }
        let publication = Publication(path: URL(fileURLWithPath: journal))
        try publication.locked {
            try report("Opening source")
            let probe = try makeScratch(in: temporaryRoot, prefix: "audio-repair-probe-")
            defer { try? FileManager.default.removeItem(at: probe) }
            let (media, track, origin) = try source(tools: MediaTool(directory: probe))
            let output = try destination(for: media.url, recipe: recipe, delivery: delivery)
            let scratch = try makeScratch(in: output.deletingLastPathComponent(), prefix: ".audio-repair-")
            defer { try? FileManager.default.removeItem(at: scratch) }
            let tools = MediaTool(directory: scratch)
            var record = PublicationRecord(job: job, attempt: request.requestID, scratch: scratch.path)
            try publication.save(record)
            let method = try PublicationMethod.supported(in: scratch)

            let rate = recipe.restore ? 44_100 : track.rate
            try report("Checking source timing")
            let timing = try delivery == .mkv ? media.preservationTiming(tools: tools) : nil
            let mayRepairTiming = timing != nil && request.repairVideoTimestamps == true
            let correctsStartTimes = timing.map { !$0.audioCorrections.isEmpty } ?? false
            if correctsStartTimes, !mayRepairTiming {
                throw WorkerError.failed(Inspection.videoStartWarning
                    + " Enable Treat streams as already aligned to export video.")
            }
            let span = try media.span(track, tools: tools, trimAAC: true, repairTimestamps: mayRepairTiming)
            guard try MediaTiming.add(span.start, origin, subtract: true).numerator == 0 else {
                throw WorkerError.failed("Original audio timing changed during export.")
            }
            var companionSpans: [Int: StreamSpan] = [:]
            var companionRepairs: [Int: CompanionTimingRepair] = [:]
            var containerBytes = timing == nil ? 0 : request.identity?.size ?? 0
            if timing != nil {
                for companion in media.ordered where companion.codec_type == "audio" && companion.index != track.index {
                    let span = try media.span(companion, tools: tools, trimAAC: false, repairTimestamps: mayRepairTiming)
                    companionSpans[companion.index] = span
                    if span.rebuildTimestamps {
                        let repair = try CompanionTimingRepair(companion, span: span)
                        companionRepairs[companion.index] = repair
                        // Reserve space for both the temporary track and its copy in the finished MKV.
                        guard repair.bytes <= (Int64.max - containerBytes) / 2 else { throw MediaTiming.invalid }
                        containerBytes += 2 * repair.bytes
                    }
                }
            }
            let repairingTimestamps = correctsStartTimes || span.rebuildTimestamps || !companionRepairs.isEmpty
            let estimated = try MediaTiming.ceil(.init(frame: span.frames, rate: span.rate), at: rate)
            let refs: Int64 = recipe.balance && request.reference != nil ? Int64(rate) * 122 : 0
            let profileFrames = recipe.noiseReductionDB != nil && request.noiseProfile != nil ? Int64(rate) * 3 : 0
            let copies: Int64 = 2 + (recipe.balance ? 1 : 0) + recipe.effectsScratchCopies
                + (recipe.restore ? 1 : 0) + (delivery == .mkv ? 1 : 0) + (adjustment == nil ? 0 : 2)
            var extraFrames = refs + profileFrames
            if let adjustment {
                let modelFrames = try MediaTiming.ceil(.init(frame: estimated, rate: rate), at: DemucsSchedule.rate)
                let windowLimit = DemucsSchedule.kept + 2 * DemucsSchedule.context
                let windows = min(DemucsSchedule.batchSize, DemucsSchedule(frames: modelFrames).count)
                let stemFiles: Int64 = adjustment.activeStems.count == 1 ? 2 : 4
                let batchCopies = windows * (1 + stemFiles) + 1
                extraFrames += min(modelFrames, windowLimit) * batchCopies
                if rate != DemucsSchedule.rate {
                    let (additional, overflow) = modelFrames.multipliedReportingOverflow(by: 2)
                    guard !overflow, additional <= Int64.max - extraFrames else { throw MediaTiming.invalid }
                    extraFrames += additional
                }
            }
            try checkScratch(at: scratch, frames: estimated, reference: extraFrames, copies: copies,
                             videoBytes: containerBytes)

            let decodeStep = span.rebuildTimestamps ? "Decoding audio and rebuilding its sample clock" : "Decoding audio"
            try report(decodeStep, progressPlan.fraction(.decode))
            let decoding = signpost.beginInterval("Decode")
            let decoded = try media.decode(track, span: span, rate: rate, to: scratch.appending(path: "dry.pcm"),
                                           tools: tools) { frames in
                try report(decodeStep, progressPlan.fraction(.decode, completed: Double(frames) / Double(estimated)))
            }
            signpost.endInterval("Decode", decoding)
            try report("Preparing audio repair", progressPlan.fraction(.repair))
            let rebuiltSource = span.rebuildTimestamps ? decoded : nil
            let ref = try reference(media, track, origin: origin, rate: rate, tools: tools, rebuiltSource: rebuiltSource)
            let profile = try decodeNoiseProfile(media, track, origin: origin, rate: rate, tools: tools,
                                                 rebuiltSource: rebuiltSource, reportProgress: { try report($0) })
            let (pcm, stages) = try render(decoded, kept: 0..<decoded.frames, recipe: recipe, reference: ref,
                                           noiseProfile: profile, tools: tools, exportProgress: { message, stage, fraction in
                try report(message, progressPlan.repairFraction(stage: stage, completed: fraction))
            })
            let extrema = try pcm.scan()
            let gain = try outputGain(extrema, floating: delivery == .wav)
            try report("Encoding audio", progressPlan.fraction(.encode))
            let encode = signpost.beginInterval("Encode")
            let encoded = try encodeAudio(pcm, media: media, delivery: delivery, gain: gain, tools: tools)
            signpost.endInterval("Encode", encode)

            let staged: URL
            if let timing {
                var replacements = [track.index: encoded]
                for companion in media.ordered {
                    if let repair = companionRepairs[companion.index] {
                        try report("Rebuilding timestamps for audio stream \(companion.index)", progressPlan.fraction(.assemble))
                        replacements[companion.index] = try media.rebuildCompanion(companion, repair: repair, tools: tools)
                    }
                }
                try report(repairingTimestamps ? "Assembling video with corrected audio timestamps" : "Assembling and checking video",
                           progressPlan.fraction(.assemble))
                staged = scratch.appending(path: "staged.mkv")
                try media.remux(primary: track.index, replacing: replacements, timing: timing, to: staged, tools: tools)
            } else {
                staged = encoded
            }

            try report("Verifying publication", progressPlan.fraction(.verify))
            let verification = signpost.beginInterval("Verify")
            let rendered = try MediaSource(staged, tools: tools)
            let outputTrack: MediaStream
            let outputSpan: StreamSpan
            if let timing {
                (outputTrack, outputSpan) = try media.verifyPreservation(rendered, primary: track, source: span,
                                                                        timing: timing, companionSpans: companionSpans,
                                                                        companionRepairs: companionRepairs,
                                                                        rate: rate, frames: pcm.frames, tools: tools)
            } else {
                outputTrack = try rendered.inventory.selected(0)
                outputSpan = try rendered.span(outputTrack, tools: tools, trimAAC: false)
                let covers = artwork(media, delivery: delivery)
                let written = rendered.ordered.filter(\.cover)
                guard outputTrack.rate == rate, outputSpan.frames == pcm.frames,
                      outputTrack.codec_name == (delivery == .wav ? "pcm_f32le" : "flac"),
                      delivery == .wav || outputTrack.bits_per_raw_sample == "24",
                      covers.map(\.codec_name) == written.map(\.codec_name),
                      rendered.inventory.streams.count == 1 + written.count else {
                    throw WorkerError.failed("Encoded audio has an unexpected format or frame count.")
                }
            }
            try rendered.verifyPCM(outputTrack, frames: outputSpan.frames, tools: tools)
            let stagedIdentity = try fileIdentity(staged)
            let digest = try fileDigest(staged)
            try syncFile(staged)
            guard let sourceIdentity = request.identity, try fileIdentity(media.url) == sourceIdentity else {
                throw WorkerError.failed("The original recording changed during export.")
            }
            signpost.endInterval("Verify", verification)

            let tolerance = try MediaTiming.add(
                MediaTiming.add(outputTrack.tick ?? .init(frame: 0, rate: 1), track.tick ?? .init(frame: 0, rate: 1)),
                .init(frame: 1, rate: rate)
            )
            let lengthDifference = try MediaTiming.add(.init(frame: outputSpan.frames, rate: rate),
                                                       .init(frame: span.frames, rate: span.rate), subtract: true)
            // Source audition seeks by the original timestamps, which are unreliable after a clock rebuild.
            let aligned = !span.rebuildTimestamps && !MediaTiming.exceeds(lengthDifference, tolerance)
            record.method = method
            record.staged = staged.path
            try report("Publishing output", progressPlan.fraction(.publish))
            for index in 1..<Int.max {
                let candidate = numbered(output, index: index)
                if request.output == nil, existingEntry(candidate) { continue }
                var usage = rusage()
                let peak = getrusage(RUSAGE_SELF, &usage) == 0 ? usage.ru_maxrss : 0
                let elapsed = started.duration(to: .now).components
                let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                let stats = RunStats(elapsedSeconds: seconds, peakWorkerRSSBytes: peak > 0 ? Int64(peak) : nil,
                                     engine: NativeWorker.rendererID)
                let receipt = Receipt(path: candidate.path, identity: stagedIdentity, sha256: digest, stream: outputTrack.index,
                                      sourceStream: track.index, sourceIdentity: sourceIdentity, sourceOrigin: origin,
                                      origin: outputSpan.start, frames: outputSpan.frames, rate: rate, gain: gain,
                                      aligned: aligned, tolerance: tolerance, stages: stages, runStats: stats,
                                      videoTimestampsRepaired: repairingTimestamps ? true : nil)
                record.receipt = receipt
                try publication.save(record)
                do {
                    try method.install(staged, at: candidate)
                } catch let error as POSIXError where error.code == .EEXIST {
                    if request.output == nil { continue }
                    throw WorkerError.failed("The output already exists.")
                }
                try syncFile(candidate.deletingLastPathComponent())
                record.committed = true
                try publication.save(record)
                try report("Export complete", 1)
                try emit(.result) { $0.receipt = receipt }
                return
            }
            throw WorkerError.failed("No numbered output name is available in the destination.")
        }
    }

    private func destination(for source: URL, recipe: Recipe, delivery: Delivery) throws -> URL {
        let defaultStem = source.deletingPathExtension().lastPathComponent
            + (recipe.restore ? ".repaired" : "") + (recipe.activeStemBalance == nil ? "" : ".stems")
            + (recipe.noiseReductionDB == nil ? "" : ".denoise")
            + (recipe.autoEQ || !recipe.activeManualEQ.isEmpty ? ".eq" : "") + (recipe.balance ? ".balance" : "")
        let output: URL
        if let path = request.output {
            let explicit = URL(fileURLWithPath: path)
            guard explicit.pathExtension.lowercased() == delivery.rawValue else {
                throw WorkerError.failed("The selected output extension does not match the delivery format.")
            }
            output = explicit
        } else {
            let folder = request.destination.map { URL(fileURLWithPath: $0) } ?? source.deletingLastPathComponent()
            output = folder.appending(path: defaultStem + "." + delivery.rawValue)
        }
        let folder = output.deletingLastPathComponent().resolvingSymlinksInPath()
        let target = folder.appending(path: output.lastPathComponent)
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &directory), directory.boolValue else {
            throw WorkerError.failed("The output folder is unavailable.")
        }
        if request.output != nil, existingEntry(target) {
            throw WorkerError.failed("The output already exists. Choose a different file.")
        }
        return target
    }

    private func numbered(_ path: URL, index: Int) -> URL {
        guard index > 1 else { return path }
        let stem = path.deletingPathExtension().lastPathComponent
        return path.deletingLastPathComponent().appending(path: "\(stem)-\(index).\(path.pathExtension)")
    }

    private func checkScratch(at folder: URL, frames: Int64, reference: Int64, copies: Int64, videoBytes: Int64) throws {
        let values = try FileManager.default.attributesOfFileSystem(forPath: folder.path)
        guard let free = (values[.systemFreeSize] as? NSNumber)?.int64Value, free > 0,
              frames > 0, videoBytes >= 0, videoBytes < free else {
            throw WorkerError.failed("The destination has insufficient free space or unknown storage capacity.")
        }
        let availablePCMFrames = max(0, free - videoBytes - 64 * 1_048_576) / 8
        guard reference <= availablePCMFrames, frames <= (availablePCMFrames - reference) / copies else {
            throw WorkerError.failed("There is insufficient disk space for this export and its temporary audio.")
        }
    }

    private func outputGain(_ values: PCMExtrema, floating: Bool) throws -> Double {
        let maximum = 1.0 - 1.0 / 8_388_608.0
        if floating || (values.minimum >= -1 && Double(values.maximum) <= maximum) { return 1 }
        let gain = 1 / max(-Double(values.minimum), Double(values.maximum) / maximum)
        let reduction = -20 * log10(gain)
        let limit = request.allowAttenuation == false ? 0.0 : 6.0
        guard reduction <= limit else {
            throw WorkerError.failed("Audio needs \(String(format: "%.2f", reduction)) dB of attenuation. Use float WAV to preserve headroom.")
        }
        return gain.nextDown
    }

    private func artwork(_ media: MediaSource, delivery: Delivery) -> [MediaStream] {
        guard delivery == .flac, !media.inventory.video else { return [] }
        return media.ordered.filter { $0.cover && ["png", "mjpeg"].contains($0.codec_name ?? "") }
    }

    private func encodeAudio(
        _ pcm: PCMSource, media: MediaSource, delivery: Delivery, gain: Double, tools: MediaTool
    ) throws -> URL {
        let output = tools.directory.appending(path: delivery == .wav ? "staged.wav" : "fixed.flac")
        let covers = artwork(media, delivery: delivery)
        var args = MediaTool.ffmpeg + rawInput(pcm)
        if !covers.isEmpty { args += MediaTool.input + ["-i", media.url.path] }
        args += ["-map", "0:a:0", "-map_metadata", "-1"]
        if delivery != .mkv {
            for (key, value) in (media.inventory.format.tags ?? [:]).sorted(by: { $0.key < $1.key })
                where !staleLevel(key) && !key.contains("=") && key.unicodeScalars.allSatisfy({ $0.value >= 32 }) {
                args += ["-metadata", "\(key)=\(value)"]
            }
        }
        for (position, cover) in covers.enumerated() {
            args += ["-map", "1:\(cover.index)", "-map_metadata:s:v:\(position)", "1:s:\(cover.index)"]
        }
        if !covers.isEmpty { args += ["-c:v", "copy", "-disposition:v", "attached_pic"] }
        if gain < 1 { args += ["-af", "volume=\(String(gain)):precision=double"] }
        args += delivery == .wav ? ["-c:a", "pcm_f32le", "-f", "wav", "-rf64", "auto"]
            : ["-c:a", "flac", "-sample_fmt", "s32", "-bits_per_raw_sample", "24", "-f", "flac"]
        _ = try tools.run("ffmpeg", args + [output.path])
        return output
    }
}

private struct ExportProgressPlan {
    enum Phase { case decode, repair, encode, assemble, verify, publish }

    private let modelStages: [RepairStage]
    private let repairWeight: Double
    private let ranges: [Phase: ClosedRange<Double>]
    private static let modelWeight = 10.0

    init(recipe: Recipe, video: Bool) {
        modelStages = recipe.processingOrder.filter { $0 == .restore || $0 == .stemBalance }
        // These weights allocate progress to completed work. They are independent of elapsed time.
        repairWeight = 3 + Double(modelStages.count) * Self.modelWeight
        let weights: [(Phase, Double)] = [
            (.decode, 2), (.repair, repairWeight), (.encode, 2), (.assemble, video ? 2 : 0),
            (.verify, 2), (.publish, 1)
        ]
        let timingWeight = 1.0
        let total = weights.reduce(timingWeight) { $0 + $1.1 }
        var offset = timingWeight
        var phases: [Phase: ClosedRange<Double>] = [:]
        for (phase, weight) in weights {
            phases[phase] = (offset / total)...((offset + weight) / total)
            offset += weight
        }
        ranges = phases
    }

    func fraction(_ phase: Phase, completed: Double = 0) -> Double {
        guard let range = ranges[phase] else { return 0 }
        return range.lowerBound + (range.upperBound - range.lowerBound) * min(max(0, completed), 1)
    }

    func repairFraction(stage: RepairStage?, completed: Double?) -> Double? {
        guard let stage, let completed, let index = modelStages.firstIndex(of: stage) else { return nil }
        return fraction(.repair, completed: (Double(index) + completed) * Self.modelWeight / repairWeight)
    }
}
