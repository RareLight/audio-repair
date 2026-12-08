import Foundation

struct DecodedPassage {
    let pcm: PCMSource
    let kept: Range<Int64>
    let relativeStart: MediaTime
}

extension MediaSource {
    func decode(
        _ track: MediaStream, origin: MediaTime, passage: Passage, rate: Int, contextSeconds: Int,
        to url: URL, tools: MediaTool
    ) throws -> DecodedPassage {
        let format = try PCMFormat(rate: rate)
        guard passage.start.denominator > 0, passage.start.numerator >= 0,
              passage.duration.denominator > 0, passage.duration.numerator > 0,
              passage.duration.seconds <= 120 else { throw WorkerError.failed("Invalid listening interval.") }
        let beginning = try MediaTiming.add(origin, passage.start)
        let start = try MediaTiming.ceil(beginning, at: rate)
        let end = try MediaTiming.ceil(MediaTiming.add(beginning, passage.duration), at: rate)
        let margin = Int64(contextSeconds * rate)
        let (trimStart, startOverflow) = start.subtractingReportingOverflow(margin)
        let (trimEnd, endOverflow) = end.addingReportingOverflow(margin)
        guard !startOverflow, !endOverflow else { throw MediaTiming.invalid }

        var args = ["-nostdin", "-v", "info", "-xerror", "-n", "-copyts"] + MediaTool.input
        let seek = try MediaTiming.add(.init(frame: trimStart, rate: rate), .init(frame: 2, rate: 1), subtract: true)
        if seek.seconds > max(0, inventory.start.seconds) {
            let microseconds = try MediaTiming.scale(seek, by: 1_000_000)
            let value = microseconds.numerator / microseconds.denominator
            args += ["-seek_timestamp", "1", "-ss", "\(value / 1_000_000).\(String(format: "%06lld", value % 1_000_000))"]
        }
        var filters = [String]()
        if inventory.mp4, track.codec_name == "aac", let streamStart = track.start, let duration = track.length {
            let last = try MediaTiming.scale(MediaTiming.add(streamStart, duration), by: Int64(track.rate))
            if last.denominator == 1 { filters += ["asettb=1/\(track.rate)", "atrim=end_pts=\(last.numerator)"] }
        }
        filters += ["aresample=\(rate)", "asettb=1/\(rate)", "atrim=start_pts=\(trimStart):end_pts=\(trimEnd)",
                    "ashowinfo", "asetpts=PTS-STARTPTS"]
        args += ["-i", self.url.path, "-map", "0:\(track.index)", "-af", filters.joined(separator: ","),
                 "-c:a", "pcm_f32le", "-f", "f32le", url.path]
        let log = try tools.run("ffmpeg", args)
        let file = try FileHandle(forReadingFrom: log)
        defer { try? file.close() }
        var first: Int64?
        var total: Int64 = 0
        let tolerance = max(1, try MediaTiming.ceil(track.tick ?? .init(frame: 1, rate: rate), at: rate))
        let record = try NSRegularExpression(pattern: #"\bpts:\s*(-?\d+)\b.*\bnb_samples:\s*(\d+)"#)
        _ = try MediaTool.lines(file) { line in
            guard line.contains("ashowinfo"), line.range(of: #"\bn:\s*\d+"#, options: .regularExpression) != nil else {
                return true
            }
            guard let match = record.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                  let position = Range(match.range(at: 1), in: line), let pts = Int64(line[position]),
                  let length = Range(match.range(at: 2), in: line), let count = Int64(line[length]), count > 0
            else { throw MediaTiming.invalid }
            if let first {
                let (expected, overflow) = first.addingReportingOverflow(total)
                let (difference, driftOverflow) = pts.subtractingReportingOverflow(expected)
                guard !overflow, !driftOverflow, difference.magnitude <= UInt64(tolerance) else {
                    throw WorkerError.failed("The passage contains discontinuous presentation timestamps.")
                }
            } else {
                first = pts
            }
            let (next, overflow) = total.addingReportingOverflow(count)
            guard !overflow else { throw MediaTiming.invalid }
            total = next
            return true
        }
        let pcm = try PCMSource(url, format: format)
        guard let first, pcm.frames == total else { throw MediaTiming.invalid }
        let (last, overflow) = first.addingReportingOverflow(total)
        guard !overflow else { throw MediaTiming.invalid }
        let keepStart = max(start, first), keepEnd = min(end, last)
        guard keepEnd > keepStart else { throw WorkerError.failed("The passage contains no audio.") }
        let relative = try MediaTiming.add(.init(frame: keepStart, rate: rate), origin, subtract: true)
        return DecodedPassage(pcm: pcm, kept: (keepStart - first)..<(keepEnd - first), relativeStart: relative)
    }

    func verifyPCM(_ track: MediaStream, frames expected: Int64, tools: MediaTool) throws {
        let args = MediaTool.ffmpeg + MediaTool.input + [
            "-i", url.path, "-map", "0:\(track.index)", "-c:a", "pcm_f32le", "-f", "f32le", "-"
        ]
        var decoded: Int64 = 0
        var tail = [UInt8]()
        try tools.stream("ffmpeg", args) { file in
            _ = try readChunks(file, capacity: 131_072) { chunk in
                var first = 0
                if !tail.isEmpty {
                    first = min(8 - tail.count, chunk.count)
                    tail.append(contentsOf: chunk.prefix(first))
                    guard tail.count == 8 else { return true }
                    try tail.withUnsafeBytes { try countFrames($0) }
                    tail.removeAll(keepingCapacity: true)
                }
                let end = chunk.count - (chunk.count - first) % 8
                try countFrames(UnsafeRawBufferPointer(rebasing: chunk[first..<end]))
                tail.append(contentsOf: chunk[end...])
                return true
            }
        }
        func countFrames(_ bytes: UnsafeRawBufferPointer) throws {
            var at = 0
            while at < bytes.count {
                let left = bytes.loadUnaligned(fromByteOffset: at, as: Float.self)
                let right = bytes.loadUnaligned(fromByteOffset: at + 4, as: Float.self)
                guard left.isFinite, right.isFinite else {
                    throw WorkerError.failed("Encoded audio contains a nonfinite sample.")
                }
                at += 8
            }
            decoded += Int64(bytes.count / 8)
            guard decoded <= expected else {
                throw WorkerError.failed("Encoded audio contains too many frames.")
            }
        }
        guard tail.isEmpty, decoded == expected else {
            throw WorkerError.failed("Encoded audio did not read back with the verified frame count.")
        }
    }

    func decode(
        _ track: MediaStream, span: StreamSpan? = nil, rate: Int, to output: URL, tools: MediaTool,
        framesWritten: ((Int64) throws -> Void)? = nil
    ) throws -> PCMSource {
        let format = try PCMFormat(rate: rate)
        var args = MediaTool.ffmpeg + MediaTool.input + ["-i", url.path, "-map", "0:\(track.index)"]
        var filters: [String] = []
        if let span {
            if span.discardTail { filters.append("atrim=end_sample=\(span.frames)") }
            if span.rebuildTimestamps { filters.append(MediaTiming.sampleClockFilter) }
        }
        if !filters.isEmpty { args += ["-af", filters.joined(separator: ",")] }
        args += ["-ar", String(rate), "-c:a", "pcm_f32le", "-f", "f32le", output.path]
        if let framesWritten {
            #if DEBUG
            // Give the macOS UI tests time to observe multiple updates from a short fixture.
            if ProcessInfo.processInfo.environment["AUDIO_REPAIR_TEST_SLOW_EXPORT_DECODE"] == "1" {
                args.insert(contentsOf: ["-readrate", "0.3"], at: 0)
            }
            #endif
            var last: Int64 = 0
            try tools.stream("ffmpeg", ["-progress", "pipe:1"] + args) { file in
                _ = try MediaTool.lines(file) { line in
                    if let bytes = line.wholeMatch(of: #/total_size=(\d+)/#)?.1,
                       let size = Int64(bytes) {
                        let frames = size / format.bytesPerFrame
                        if frames > last {
                            last = frames
                            try framesWritten(frames)
                        }
                    }
                    return true
                }
            }
        } else {
            _ = try tools.run("ffmpeg", args)
        }
        let pcm = try PCMSource(output, format: format)
        if let span {
            let expected = try MediaTiming.ceil(.init(frame: span.frames, rate: span.rate), at: rate)
            guard (pcm.frames - expected).magnitude <= (rate == span.rate ? 0 : 1) else {
                throw WorkerError.failed("Decoded audio did not match the verified source frame count.")
            }
        }
        guard pcm.frames > 0 else { throw WorkerError.failed("The selected track is empty.") }
        return pcm
    }
}

func rawInput(_ source: PCMSource) -> [String] {
    MediaTool.input + ["-f", "f32le", "-ar", String(source.format.rate), "-ac", "2", "-i", source.url.path]
}

func loudness(_ path: URL, tools: MediaTool) throws -> Double? {
    let args = ["-nostdin", "-v", "info"] + MediaTool.input + [
        "-i", path.path, "-af", "ebur128=framelog=verbose", "-f", "null", "-"
    ]
    let log = try tools.run("ffmpeg", args)
    let file = try FileHandle(forReadingFrom: log)
    defer { try? file.close() }
    var result: Double?
    _ = try MediaTool.lines(file) { line in
        let fields = line.split(whereSeparator: \.isWhitespace)
        if fields.count >= 3, fields[0] == "I:", fields[2] == "LUFS" {
            result = Double(fields[1])
        }
        return true
    }
    return result.flatMap { $0 > -70 ? $0 : nil }
}

func audition(
    _ pcm: PCMSource, in frames: Range<Int64>, start: MediaTime, rate: Int, name: String,
    cache: URL, tools: MediaTool, measure: Bool
) throws -> AudioTake {
    _ = try PCMFormat(rate: rate)
    let temporary = tools.directory.appending(path: "\(name)-take.wav")
    let final = cache.appending(path: "\(name).wav")
    let trim = "atrim=start_sample=\(frames.lowerBound):end_sample=\(frames.upperBound)"
    let args = MediaTool.ffmpeg + rawInput(pcm) + [
        "-map", "0:a:0", "-af", trim, "-ar", String(rate), "-c:a", "pcm_f32le", "-f", "wav", temporary.path
    ]
    _ = try tools.run("ffmpeg", args)
    let media = try MediaSource(temporary, tools: tools)
    let track = try media.inventory.selected(0)
    let readback = try media.decode(track, rate: rate, to: tools.directory.appending(path: "\(name)-check.pcm"),
                                    tools: tools)
    let expected = try MediaTiming.ceil(.init(frame: Int64(frames.count), rate: pcm.format.rate), at: rate)
    guard track.rate == rate, (readback.frames - expected).magnitude <= (rate == pcm.format.rate ? 0 : 1) else {
        throw WorkerError.failed("The audition changed its sample grid unexpectedly.")
    }
    let peak = try readback.scan().peak
    let level = measure && readback.frames >= Int64(rate) * 2 / 5 ? try? loudness(temporary, tools: tools) : nil
    guard rename(temporary.path, final.path) == 0 else { throw posixFailure() }
    return AudioTake(path: final.path, start: start, rate: rate, frames: readback.frames, peak: peak, loudness: level)
}
