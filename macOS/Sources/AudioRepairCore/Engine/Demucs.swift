import AVFoundation
import Foundation

enum DemucsAssets {
    static let environmentKey = "AUDIO_REPAIR_DEMUCS"
    static let workspacePath = "models/demucs-mlx-v1"

    static func locate() throws -> (executable: URL, weights: URL) {
        let missing = WorkerError.failed("Stem Balance requires the Demucs assets. Run script/prepare_demucs_mlx.sh in the Audio Repair workspace.")
        guard let path = ProcessInfo.processInfo.environment[environmentKey], !path.isEmpty else { throw missing }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let executable = directory.appending(path: "demucs-mlx-swift")
        let weights = directory.appending(path: "weights", directoryHint: .isDirectory)
        let files = FileManager.default
        guard files.isExecutableFile(atPath: executable.path),
              files.fileExists(atPath: directory.appending(path: "mlx-swift_Cmlx.bundle").path),
              files.isReadableFile(atPath: weights.appending(path: "htdemucs.safetensors").path),
              files.isReadableFile(atPath: weights.appending(path: "htdemucs_config.json").path) else { throw missing }
        return (executable, weights)
    }
}

extension RequestWorker {
    func adjustStem(from source: PCMSource, in base: PCMSource, adjustment: StemBalanceAdjustment,
                    tools: MediaTool, checkpoints: PreviewCache? = nil, modelIdentity: String = "",
                    reportProgress: (String, Double?) throws -> Void, checkpoint: () throws -> Void = {}) throws -> PCMSource {
        guard base.format == source.format, base.frames == source.frames else { throw WorkerError.protocolViolation }
        let active = adjustment.activeStems
        guard !active.isEmpty, active.allSatisfy({ StemBalanceAdjustment.gainRange.contains(adjustment[$0]) }) else {
            throw WorkerError.failed("Choose a supported Stem Balance gain.")
        }
        let gainDeltas = active.map { ($0, adjustment.gainDelta(for: $0)) }
        guard source.frames >= Int64(source.format.rate) / 20 else {
            throw WorkerError.failed("Audio is too short for Stem Balance.")
        }
        let assets = try DemucsAssets.locate()
        let work = try makeScratch(in: tools.directory, prefix: "demucs-")
        defer { try? FileManager.default.removeItem(at: work) }
        let demucs = MediaTool(directory: work)
        let modelRate = DemucsSchedule.rate
        let modelInput: PCMSource
        if let checkpoints, source.format.rate != modelRate {
            (modelInput, _) = try checkpoints.audio(["demucs input", source.url.path], Bool.self) {
                (try resampleStem(source, rate: modelRate, name: "model-input", tools: demucs), true)
            }
        } else {
            modelInput = try resampleStem(source, rate: modelRate, name: "model-input", tools: demucs)
        }
        let schedule = DemucsSchedule(frames: modelInput.frames)
        let delta = try PCMWriter(work.appending(path: "stem-delta.pcm"), format: modelInput.format)
        let overlapSamples = Int(DemucsSchedule.overlap) * 2
        var tail: [Float] = []
        for first in stride(from: Int64(0), to: schedule.count, by: Int(DemucsSchedule.batchSize)) {
            let end = min(first + DemucsSchedule.batchSize, schedule.count)
            let batch = try makeScratch(in: work, prefix: "batch-")
            defer { try? FileManager.default.removeItem(at: batch) }
            let helper = MediaTool(directory: batch)
            let destination = batch.appending(path: "stems", directoryHint: .isDirectory)
            // Keep gain-independent float WAVs in model order. Mix before overlap blending
            // and resampling so a warm render performs the same arithmetic as a cold one.
            let stems = checkpoints == nil ? active : StemBalanceAdjustment.Stem.allCases
            let batchKey = ["separation", source.url.path, modelIdentity, String(first), String(end)]
            let cached = checkpoints?.read(batchKey, as: Bool.self)?.1
            let expectedFiles = Int(end - first) * stems.count
            let files: [URL]
            if let cached, cached.count == expectedFiles {
                files = cached
            } else {
                if checkpoints != nil { try reportProgress("Separating stems", nil) }
                var inputs: [URL] = []
                for index in first..<end {
                    let path = batch.appending(path: "window-\(index).wav")
                    try writeModelWindow(modelInput, range: schedule[index].input, to: path, tools: helper)
                    inputs.append(path)
                }
                var arguments = ["separate", "--model", "htdemucs", "--no-download", "--cache", assets.weights.path,
                                 "--shifts", "0", "--batch-size", "1", "--attention", "fp32",
                                 "--prefetch", "0", "--io-memory-budget", "0", "--write-workers", "1",
                                 "--format", "wav-float32",
                                 "--output", destination.path]
                if stems.count == 1 { arguments += ["--two-stems", stems[0].rawValue] }
                try helper.executable(assets.executable.path, arguments + inputs.map(\.path)) { _ in true }
                files = (first..<end).flatMap { index in
                    stems.map { destination.appending(path: "htdemucs/window-\(index)/\($0.rawValue).wav") }
                }
                if let checkpoints {
                    for (offset, file) in files.enumerated() {
                        let window = schedule[first + Int64(offset / stems.count)]
                        try validateStem(AVAudioFile(forReading: file), window: window)
                    }
                    _ = checkpoints.write(batchKey, value: true, files: files)
                    try checkpoint()
                }
            }

            for index in first..<end {
                let window = schedule[index]
                var samples = [Float](repeating: 0, count: window.kept.count * 2)
                for (stem, gain) in gainDeltas {
                    guard let position = stems.firstIndex(of: stem) else { throw WorkerError.protocolViolation }
                    let url = files[Int(index - first) * stems.count + position]
                    try readStem(url, window: window, gain: gain, into: &samples)
                }
                guard samples.allSatisfy(\.isFinite) else { throw WorkerError.failed("Demucs returned nonfinite audio.") }
                if index > 0 {
                    guard tail.count == overlapSamples, samples.count >= overlapSamples else {
                        throw WorkerError.protocolViolation
                    }
                    for frame in 0..<Int(DemucsSchedule.overlap) {
                        let weight = Float(frame) / Float(DemucsSchedule.overlap - 1)
                        for channel in 0..<2 {
                            let i = frame * 2 + channel
                            samples[i] = tail[i] + weight * (samples[i] - tail[i])
                        }
                    }
                }
                if index == schedule.count - 1 {
                    try delta.append(samples)
                } else {
                    let split = samples.count - overlapSamples
                    try delta.append(samples[..<split])
                    tail = Array(samples[split...])
                }
                try reportProgress(checkpoints == nil ? adjustment.progressLabel : "Mixing stems",
                                   Double(index + 1) / Double(schedule.count))
            }
        }
        let modelDelta = try delta.finish(expecting: modelInput.frames)
        let aligned = try resampleStem(modelDelta, rate: source.format.rate, name: "source-rate", tools: demucs)
        // A round trip can round the last sample boundary twice. The sample origin is unchanged.
        let endTolerance = max(1, (source.format.rate + modelRate - 1) / modelRate)
        guard (aligned.frames - source.frames).magnitude <= endTolerance else {
            throw WorkerError.failed("Demucs resampling changed the source frame grid.")
        }
        try reportProgress("Applying stem balance", nil)
        let writer = try PCMWriter(tools.directory.appending(path: "stem-balanced.pcm"), format: source.format)
        try base.forBlocks(in: 0..<base.frames) { range, block in
            var mix = block
            let stemRange = min(range.lowerBound, aligned.frames)..<min(range.upperBound, aligned.frames)
            let samples = try aligned.read(stemRange)
            for i in samples.indices { mix[i] += samples[i] }
            try writer.append(mix)
        }
        return try writer.finish(expecting: source.frames)
    }

    private func resampleStem(_ source: PCMSource, rate: Int, name: String, tools: MediaTool) throws -> PCMSource {
        guard source.format.rate != rate else { return source }
        let path = tools.directory.appending(path: "\(name).pcm")
        _ = try tools.run("ffmpeg", MediaTool.ffmpeg + rawInput(source) + [
            "-af", "aresample=\(rate):filter_size=64:exact_rational=1", "-c:a", "pcm_f32le", "-f", "f32le", path.path
        ])
        let result = try PCMSource(path, format: PCMFormat(rate: rate))
        let expected = try MediaTiming.ceil(.init(frame: source.frames, rate: source.format.rate), at: rate)
        guard result.frames > 0, (result.frames - expected).magnitude <= 1 else {
            throw WorkerError.failed("Demucs sample-rate conversion changed the frame count.")
        }
        return result
    }

    private func writeModelWindow(_ source: PCMSource, range: Range<Int64>, to url: URL, tools: MediaTool) throws {
        let raw = url.deletingPathExtension().appendingPathExtension("pcm")
        let writer = try PCMWriter(raw, format: source.format)
        try source.forBlocks(in: range) { _, samples in try writer.append(samples) }
        let staged = try writer.finish(expecting: Int64(range.count))
        _ = try tools.run("ffmpeg", MediaTool.ffmpeg + rawInput(staged) + ["-c:a", "pcm_f32le", "-f", "wav", url.path])
        try FileManager.default.removeItem(at: raw)
    }

    private func validateStem(_ stem: AVAudioFile, window: DemucsSchedule.Window) throws {
        guard stem.fileFormat.sampleRate == Double(DemucsSchedule.rate), stem.fileFormat.channelCount == 2,
              stem.length == window.input.count else {
            throw WorkerError.failed("Demucs returned a stem with the wrong rate, channels or frame count.")
        }
    }

    private func readStem(_ url: URL, window: DemucsSchedule.Window, gain: Float, into samples: inout [Float]) throws {
        let stem = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: true)
        let capacity = AVAudioFrameCount(min(window.kept.count, 65_536))
        try validateStem(stem, window: window)
        guard stem.processingFormat.isInterleaved,
              let buffer = AVAudioPCMBuffer(pcmFormat: stem.processingFormat, frameCapacity: capacity) else {
            throw WorkerError.failed("Demucs returned a stem with the wrong rate, channels or frame count.")
        }
        stem.framePosition = window.kept.lowerBound - window.input.lowerBound
        var offset = 0
        while offset < samples.count {
            let requested = AVAudioFrameCount(min((samples.count - offset) / 2, Int(capacity)))
            try stem.read(into: buffer, frameCount: requested)
            guard buffer.frameLength > 0, buffer.frameLength <= requested, let frames = buffer.floatChannelData?[0] else {
                throw WorkerError.failed("Demucs returned incomplete stereo samples.")
            }
            let count = Int(buffer.frameLength) * 2
            for index in 0..<count { samples[offset + index] += gain * frames[index] }
            offset += count
        }
    }
}
