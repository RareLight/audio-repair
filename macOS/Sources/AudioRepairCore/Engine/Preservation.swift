import Foundation

func staleLevel(_ key: String) -> Bool {
    let lower = key.lowercased()
    return lower.contains("replaygain") || lower.contains("r128") || lower.contains("peak")
}

private func tag(_ name: String, in tags: [String: String]?) -> String {
    tags?.first { $0.key.lowercased() == name }?.value ?? ""
}

private func language(_ tags: [String: String]?) -> String {
    let value = tag("language", in: tags)
    return value.lowercased() == "und" ? "" : value
}

extension MediaStream {
    var dispositions: [String] {
        (disposition ?? [:]).filter { $0.value == 1 }.keys.sorted()
    }

    var display: [String?] {
        let rotation = side_data_list?.compactMap(\.rotation).first
        return [width.map(String.init), height.map(String.init), sample_aspect_ratio, display_aspect_ratio,
                color_primaries, color_space, color_transfer, color_range, rotation.map(String.init)]
    }
}

extension MediaSource {
    var ordered: [MediaStream] { inventory.streams.sorted { $0.index < $1.index } }

    func validatePreservation(tools: MediaTool) throws {
        for stream in ordered {
            guard let kind = stream.codec_type, let codec = stream.codec_name,
                  ["video", "audio", "subtitle", "attachment"].contains(kind),
                  !["unknown", "mov_text", "none", "n/a"].contains(codec.lowercased()) else {
                throw WorkerError.failed("Stream \(stream.index) cannot be safely copied to Matroska. Choose audio-only delivery.")
            }
        }
        guard let video = ordered.first(where: { $0.codec_type == "video" && !$0.cover }) else {
            throw WorkerError.failed("Preservation delivery requires a video source.")
        }
        let origin = try first(video, tools: tools)
        for stream in ordered where stream.codec_type == "audio" {
            guard try MediaTiming.add(first(stream, tools: tools), origin, subtract: true).numerator == 0 else {
                throw WorkerError.failed("An audio stream starts at a different time than the video. Choose audio-only delivery.")
            }
        }
    }

    func remux(
        replacing primary: MediaStream, with flac: URL, span: StreamSpan, to output: URL, tools: MediaTool
    ) throws {
        let time = try MediaTiming.scale(span.start, by: 1_000_000)
        let micros = time.numerator / time.denominator
        let rest = time.numerator % time.denominator
        let rounded = rest.magnitude > UInt64(time.denominator) / 2
            || (time.denominator.isMultiple(of: 2) && rest.magnitude == UInt64(time.denominator) / 2
                && !micros.isMultiple(of: 2))
        let value = rounded ? micros + (rest > 0 ? 1 : -1) : micros
        let offset = "\(value < 0 ? "-" : "")\(value.magnitude / 1_000_000)."
            + String(format: "%06llu", value.magnitude % 1_000_000)
        var args = MediaTool.ffmpeg + ["-copyts"] + MediaTool.input + ["-i", url.path, "-itsoffset", offset]
            + MediaTool.input + ["-i", flac.path]
        for stream in ordered {
            args += ["-map", stream.index == primary.index ? "1:a:0" : "0:\(stream.index)"]
        }
        args += ["-c", "copy", "-map_metadata", "0", "-map_chapters", "0",
                 "-avoid_negative_ts", "disabled", "-default_mode", "passthrough"]
        for (position, stream) in ordered.enumerated() {
            let disposition = stream.dispositions.joined(separator: "+").nilIfEmpty ?? "0"
            args += ["-disposition:\(position)", disposition]
            if stream.index == primary.index {
                for key in ["language", "title"] {
                    let value = tag(key, in: stream.tags)
                    if !value.isEmpty { args += ["-metadata:s:\(position)", "\(key)=\(value)"] }
                }
            }
        }
        for key in (inventory.format.tags ?? [:]).keys where staleLevel(key) { args += ["-metadata", "\(key)="] }
        _ = try tools.run("ffmpeg", args + ["-f", "matroska", output.path])
    }

    func verifyPreservation(
        _ result: MediaSource, primary: MediaStream, source: StreamSpan, rate: Int, frames: Int64, tools: MediaTool
    ) throws -> (MediaStream, StreamSpan) {
        let originals = ordered
        let outputs = result.ordered
        guard originals.count == outputs.count,
              let video = originals.firstIndex(where: { $0.codec_type == "video" && !$0.cover }),
              let position = originals.firstIndex(where: { $0.index == primary.index }),
              let sourceTick = originals[video].tick, let outTick = outputs[video].tick else {
            throw WorkerError.failed("The preservation export changed the stream inventory.")
        }
        try result.validatePreservation(tools: tools)
        let oldPTS = try first(originals[video], tools: tools, packets: true)
        let newPTS = try result.first(outputs[video], tools: tools, packets: true)
        let shift = try MediaTiming.add(newPTS, oldPTS, subtract: true)
        guard try !MediaTiming.exceeds(shift, MediaTiming.add(sourceTick, outTick)) else {
            throw WorkerError.failed("The preservation export shifted the video timeline.")
        }
        let outputTags = result.inventory.format.tags
        guard tag("title", in: inventory.format.tags) == tag("title", in: outputTags),
              language(inventory.format.tags) == language(outputTags),
              !(outputTags?.keys.contains(where: staleLevel) ?? false) else {
            throw WorkerError.failed("The preservation export changed the global metadata.")
        }
        try checkChapters(result, shift: shift)
        for (index, pair) in zip(originals, outputs).enumerated() {
            try checkMetadata(pair.0, pair.1, replaced: index == position)
            if index == position || pair.0.codec_type == "attachment" { continue }
            if pair.0.codec_type == "audio" {
                let old = try span(pair.0, tools: tools, trimAAC: false)
                let new = try result.span(pair.1, tools: tools, trimAAC: false)
                guard let a = pair.0.tick, let b = pair.1.tick, old.rate == new.rate, old.frames == new.frames,
                      try within(new.start, old.start, shift: shift, tolerance: MediaTiming.add(a, b)) else {
                    throw WorkerError.failed("Copied audio stream \(pair.0.index) changed its timeline.")
                }
                guard try audioHash(pair.0, tools: tools) == result.audioHash(pair.1, tools: tools) else {
                    throw WorkerError.failed("Copied audio stream \(pair.0.index) changed its decoded samples.")
                }
            } else {
                try checkPackets(pair.0, result: result, output: pair.1, shift: shift, tools: tools)
            }
        }
        let output = outputs[position]
        let verified = try result.span(output, tools: tools, trimAAC: false)
        guard let tick = output.tick, output.codec_name == "flac", output.bits_per_raw_sample == "24",
              output.rate == rate, output.channels == primary.channels, verified.frames == frames else {
            throw WorkerError.failed("The replacement stream has the wrong audio format or frame count.")
        }
        let sourceEnd = try MediaTiming.add(source.start, .init(frame: source.frames, rate: source.rate))
        let outputEnd = try MediaTiming.add(verified.start, .init(frame: frames, rate: rate))
        let tolerance = try MediaTiming.add(tick, .init(frame: 1, rate: rate))
        guard try within(verified.start, source.start, shift: shift, tolerance: tolerance),
              try within(outputEnd, sourceEnd, shift: shift, tolerance: tolerance) else {
            throw WorkerError.failed("The replacement audio changed its start or end timing.")
        }
        return (output, verified)
    }

    private func audioHash(_ track: MediaStream, tools: MediaTool) throws -> Data {
        let args = MediaTool.ffmpeg + MediaTool.input + [
            "-i", url.path, "-map", "0:\(track.index)", "-c:a", "pcm_f32le", "-f", "hash", "-hash", "sha256", "-"
        ]
        let hash = try tools.capture("ffmpeg", args, limit: 128)
        guard hash.count == 72, hash.starts(with: "SHA256=".utf8) else {
            throw WorkerError.failed("Could not verify copied audio samples.")
        }
        return hash
    }

    private func checkMetadata(_ old: MediaStream, _ new: MediaStream, replaced: Bool) throws {
        let matches = old.codec_type == new.codec_type && (replaced || old.codec_name == new.codec_name)
            && old.dispositions == new.dispositions && tag("title", in: old.tags) == tag("title", in: new.tags)
            && language(old.tags) == language(new.tags)
        guard matches else { throw WorkerError.failed("Stream \(old.index) changed its type or metadata.") }
        if old.codec_type == "attachment",
           (old.extradata_hash == nil || old.extradata_hash != new.extradata_hash
            || ["filename", "mimetype"].contains(where: { tag($0, in: old.tags) != tag($0, in: new.tags) })) {
            throw WorkerError.failed("Attachment \(old.index) changed its data or metadata.")
        }
        if old.codec_type == "video" {
            let unsupported = ["N/A", "unknown", "unspecified", "0:1", "0:0"]
            guard old.width != nil, old.height != nil, zip(old.display, new.display).allSatisfy({
                guard let expected = $0.0, !unsupported.contains(expected) else { return true }
                return expected == $0.1
            }) else { throw WorkerError.failed("Video stream \(old.index) changed its display metadata.") }
        }
        if replaced, new.tags?.keys.contains(where: staleLevel) == true {
            throw WorkerError.failed("Repaired audio retained stale loudness or peak metadata.")
        }
    }

    private func checkChapters(_ result: MediaSource, shift: MediaTime) throws {
        let before = inventory.chapters ?? [], after = result.inventory.chapters ?? []
        guard before.count == after.count else { throw WorkerError.failed("The chapter count changed.") }
        for (old, new) in zip(before, after) {
            guard let a = MediaTiming.fraction(old.time_base), let b = MediaTiming.fraction(new.time_base),
                  a.numerator > 0, b.numerator > 0 else { throw MediaTiming.invalid }
            let tolerance = try MediaTiming.add(MediaTiming.add(a, b), .init(frame: 1, rate: 1_000))
            for (x, y) in [(old.start, new.start), (old.end, new.end)] {
                guard try within(MediaTiming.scale(b, by: y), MediaTiming.scale(a, by: x),
                                 shift: shift, tolerance: tolerance) else {
                    throw WorkerError.failed("The preservation export changed chapter timing.")
                }
            }
            guard tag("title", in: old.tags) == tag("title", in: new.tags), language(old.tags) == language(new.tags) else {
                throw WorkerError.failed("The preservation export changed chapter metadata.")
            }
        }
    }

    private func within(_ after: MediaTime, _ before: MediaTime, shift: MediaTime, tolerance: MediaTime) throws -> Bool {
        let delta = try MediaTiming.add(after, before, subtract: true)
        return try !MediaTiming.exceeds(MediaTiming.add(delta, shift, subtract: true), tolerance)
    }

    private func checkPackets(
        _ old: MediaStream, result: MediaSource, output: MediaStream, shift: MediaTime, tools: MediaTool
    ) throws {
        guard let a = old.tick, let b = output.tick else { throw MediaTiming.invalid }
        let tolerance = try MediaTiming.add(a, b)
        let path = tools.directory.appending(path: "packets-\(old.index)")
        let fields = "pts,duration,data_hash"
        let check = WorkerError.failed("Copied stream \(old.index) changed its packets or presentation timing.")
        let fd = open(path.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixFailure() }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close(); try? FileManager.default.removeItem(at: path) }
        func packet(_ row: [String: String]) throws -> PacketRecord {
            guard let pts = row["pts"].flatMap(Int64.init),
                  let hash = row["data_hash"], hash.hasPrefix("SHA256:"), hash.utf8.count == 71 else { throw check }
            return PacketRecord(pts: pts, duration: row["duration"].flatMap(Int64.init) ?? 0, hash: String(hash.dropFirst(7)))
        }
        try records(old, kind: "packets", fields: fields, tools: tools, hashData: true) { row in
            try file.write(contentsOf: packet(row).serialized)
            return true
        }
        try file.seek(toOffset: 0)
        var last: (MediaTime, MediaTime?, MediaTime?)?
        try result.records(output, kind: "packets", fields: fields, tools: tools, hashData: true) { row in
            guard let data = try file.read(upToCount: 80), let before = PacketRecord(data) else { throw check }
            let after = try packet(row)
            let oldPTS = try MediaTiming.scale(a, by: before.pts)
            let newPTS = try MediaTiming.scale(b, by: after.pts)
            guard before.hash == after.hash, try within(newPTS, oldPTS, shift: shift, tolerance: tolerance) else {
                throw check
            }
            let oldDuration = before.duration > 0 ? try MediaTiming.scale(a, by: before.duration) : nil
            let newDuration = after.duration > 0 ? try MediaTiming.scale(b, by: after.duration) : nil
            if old.codec_type == "subtitle", let oldDuration {
                guard let newDuration, try within(newDuration, oldDuration, shift: .init(frame: 0, rate: 1),
                                                  tolerance: tolerance) else { throw check }
            }
            let isLater = try last.map { try MediaTiming.add(oldPTS, $0.0, subtract: true).numerator > 0 } ?? true
            if old.codec_type == "video", isLater {
                last = (oldPTS, try oldDuration.map { try MediaTiming.add(oldPTS, $0) },
                        try newDuration.map { try MediaTiming.add(newPTS, $0) })
            }
            return true
        }
        guard try file.read(upToCount: 1)?.isEmpty != false else { throw check }
        if old.codec_type == "video" {
            guard let last else { throw check }
            if let oldEnd = last.1 {
                guard let newEnd = last.2, try within(newEnd, oldEnd, shift: shift, tolerance: tolerance) else { throw check }
            }
        }
    }
}

private struct PacketRecord {
    let pts: Int64
    let duration: Int64
    let hash: String

    init(pts: Int64, duration: Int64, hash: String) {
        self.pts = pts
        self.duration = duration
        self.hash = hash
    }

    init?(_ data: Data) {
        guard data.count == 80 else { return nil }
        (pts, duration) = data.withUnsafeBytes { ($0.loadUnaligned(as: Int64.self), $0.loadUnaligned(fromByteOffset: 8, as: Int64.self)) }
        hash = String(decoding: data.suffix(64), as: UTF8.self)
    }

    var serialized: Data {
        var fields = [pts, duration].withUnsafeBytes { Data($0) }
        fields.append(contentsOf: hash.utf8)
        return fields
    }
}
