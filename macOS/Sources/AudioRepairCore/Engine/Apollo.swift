import Foundation

struct ApolloChunk: Equatable {
    let start: Int64
    let length: Int64
    let leading: Int64
    let kept: Int64
}

struct ApolloSchedule {
    let frames: Int64
    static let rate = 44_100
    static let chunk = Int64(rate * 6)
    static let overlap = Int64(rate)
    static let hop = chunk - overlap
    static let modelFrames = Int(chunk + 2 * overlap)

    init(frames: Int64) throws {
        guard frames >= 442 else { throw WorkerError.failed("Audio is too short for Apollo. At least 442 frames are required.") }
        self.frames = frames
    }

    var count: Int64 {
        frames <= Self.chunk ? 1 : (frames - Self.chunk + Self.hop - 1) / Self.hop + 1
    }

    subscript(index: Int64) -> ApolloChunk {
        if count == 1 { return ApolloChunk(start: 0, length: frames, leading: 0, kept: frames) }
        let first = Self.hop * index
        let length = Int64(Self.modelFrames)
        let start = index == count - 1 ? max(0, frames - length) : max(0, first - Self.overlap)
        return ApolloChunk(start: start, length: length, leading: first - start, kept: min(Self.chunk, frames - first))
    }

    func merge(
        format: PCMFormat, output: URL, renderChunk: (Int64, ApolloChunk) throws -> [Float]
    ) throws -> PCMSource {
        let writer = try PCMWriter(output, format: format)
        var trailing: [Float] = []
        let overlap = Int(Self.overlap)
        let ramp = (0..<overlap).map { index -> Float in
            let step = 1 / Float(overlap - 1)
            return index < overlap / 2 ? Float(index) * step : 1 - Float(overlap - 1 - index) * step
        }
        for index in 0..<count {
            let chunk = self[index]
            var samples = try renderChunk(index, chunk)
            guard samples.count == Int(chunk.kept) * format.channels else {
                throw WorkerError.failed("Apollo returned an incomplete PCM render.")
            }
            if index > 0 {
                for frame in 0..<overlap {
                    let left = ramp[overlap - 1 - frame], right = ramp[frame]
                    let weight = left + right
                    for channel in 0..<2 {
                        let i = 2 * frame + channel
                        samples[i] = (trailing[i] * left + samples[i] * right) / weight
                    }
                }
            }
            if index == count - 1 {
                try writer.append(samples)
            } else {
                let end = samples.count - overlap * 2
                try writer.append(samples[..<end])
                trailing = Array(samples[end...])
            }
        }
        return try writer.finish(expecting: frames)
    }
}

extension RequestWorker {
    func restore(_ pcm: PCMSource, tools: MediaTool) throws -> (PCMSource, String) {
        guard pcm.format.rate == ApolloSchedule.rate else { throw WorkerError.protocolViolation }
        let schedule = try ApolloSchedule(frames: pcm.frames)
        let path = ProcessInfo.processInfo.environment[ApolloCoreML.environmentKey]
        let directory = path.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
        let model = try ApolloCoreML(directory: directory, samples: Int(schedule[0].length))
        let output = tools.directory.appending(path: "restored.pcm")
        let rendered = try schedule.merge(format: pcm.format, output: output) { index, chunk in
            let end = min(pcm.frames, chunk.start + chunk.length)
            var samples = try pcm.read(chunk.start..<end)
            let padding = Int(chunk.start + chunk.length - end) * pcm.format.channels
            samples.append(contentsOf: repeatElement(0, count: padding))
            let kept = Int(chunk.leading)..<Int(chunk.leading + chunk.kept)
            let prediction = try autoreleasepool { try model.predict(samples, keeping: kept) }
            let completed = index + 1
            if completed == 1 || completed == schedule.count || completed.isMultiple(of: max(1, schedule.count / 100)) {
                try emit(.progress) {
                    $0.message = "Restoring audio"
                    $0.fraction = Double(completed) / Double(schedule.count)
                }
            }
            return prediction
        }
        return (rendered, "Core ML")
    }
}
