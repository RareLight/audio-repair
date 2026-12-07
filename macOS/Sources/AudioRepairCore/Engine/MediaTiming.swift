import Foundation

enum MediaTiming {
    static let invalid = WorkerError.failed("The recording has invalid or unsupported presentation timestamps.")
    static let sampleClockFilter = "asettb=1/sr,asetpts=N"

    static func fraction(_ text: String?) -> MediaTime? {
        guard let text else { return nil }
        let fields = text.split(separator: "/", omittingEmptySubsequences: false)
        if fields.count == 2, let n = Int64(fields[0]), let d = Int64(fields[1]), d > 0 {
            return .init(frame: n, rate: Int(d))
        }
        let decimal = text.split(separator: ".", omittingEmptySubsequences: false)
        guard !decimal.isEmpty, decimal.count <= 2 else { return nil }
        var numerator = String(decimal[0])
        var denominator = 1
        if decimal.count == 2 {
            let digits = decimal[1]
            guard digits.count <= 9, !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                return nil
            }
            numerator += digits
            for _ in digits { denominator *= 10 }
        }
        guard let value = Int64(numerator) else { return nil }
        return .init(frame: value, rate: denominator)
    }

    static func add(_ a: MediaTime, _ b: MediaTime, subtract: Bool = false) throws -> MediaTime {
        guard a.denominator > 0, b.denominator > 0 else { throw invalid }
        let common = gcd(a.denominator, b.denominator)
        let left = b.denominator / common
        let right = a.denominator / common
        let (lhs, overflowA) = a.numerator.multipliedReportingOverflow(by: left)
        let (rhs, overflowB) = b.numerator.multipliedReportingOverflow(by: right)
        let (n, overflowC) = subtract ? lhs.subtractingReportingOverflow(rhs) : lhs.addingReportingOverflow(rhs)
        let (d, overflowD) = a.denominator.multipliedReportingOverflow(by: left)
        guard !overflowA, !overflowB, !overflowC, !overflowD else { throw invalid }
        return reduce(n, d)
    }

    static func scale(_ time: MediaTime, by value: Int64) throws -> MediaTime {
        guard time.denominator > 0 else { throw invalid }
        let divisor = gcd(time.denominator, value % time.denominator)
        let (n, overflow) = time.numerator.multipliedReportingOverflow(by: value / divisor)
        guard !overflow else { throw invalid }
        return reduce(n, time.denominator / divisor)
    }

    static func exceeds(_ value: MediaTime, _ tolerance: MediaTime) -> Bool {
        let lhs = value.numerator.magnitude.multipliedFullWidth(by: UInt64(tolerance.denominator))
        let rhs = tolerance.numerator.magnitude.multipliedFullWidth(by: UInt64(value.denominator))
        return lhs.high > rhs.high || (lhs.high == rhs.high && lhs.low > rhs.low)
    }

    static func ceil(_ time: MediaTime, at rate: Int) throws -> Int64 {
        let scaled = try scale(time, by: Int64(rate))
        let n = scaled.numerator
        let d = scaled.denominator
        return n / d + (n % d > 0 ? 1 : 0)
    }

    static func reduce(_ n: Int64, _ d: Int64) -> MediaTime {
        let divisor = gcd(d, n % d)
        return .init(frame: n / divisor, rate: Int(d / divisor))
    }

    private static func gcd(_ first: Int64, _ second: Int64) -> Int64 {
        var a = first
        var b = abs(second)
        while b != 0 { (a, b) = (b, a % b) }
        return a
    }
}

struct MediaStream: Decodable {
    let index: Int
    let codec_name: String?
    let codec_type: String?
    let channels: Int?
    let channel_layout: String?
    let sample_rate: String?
    let sample_fmt: String?
    let time_base: String?
    let start_pts: Int64?
    let duration_ts: Int64?
    let start_time: String?
    let duration: String?
    let disposition: [String: Int]?
    let tags: [String: String]?
    let bits_per_raw_sample: String?
    let width: Int?
    let height: Int?
    let sample_aspect_ratio: String?
    let display_aspect_ratio: String?
    let color_primaries: String?
    let color_space: String?
    let color_transfer: String?
    let color_range: String?
    let extradata_hash: String?
    struct SideData: Decodable { let rotation: Int? }
    let side_data_list: [SideData]?

    var rate: Int { sample_rate.flatMap(Int.init) ?? 0 }
    var tick: MediaTime? { MediaTiming.fraction(time_base).flatMap { $0.numerator > 0 ? $0 : nil } }
    var start: MediaTime? { timestamp(start_pts, fallback: start_time) }
    var length: MediaTime? { timestamp(duration_ts, fallback: duration) }
    var stereo: Bool { codec_type == "audio" && channels == 2 && (1...768_000).contains(rate) }
    var cover: Bool { disposition?["attached_pic"] == 1 }
    private func timestamp(_ pts: Int64?, fallback: String?) -> MediaTime? {
        if let pts, let tick { return try? MediaTiming.scale(tick, by: pts) }
        return MediaTiming.fraction(fallback)
    }
}

struct MediaInventory: Decodable {
    struct Format: Decodable {
        let format_name: String
        let start_time: String?
        let duration: String?
        let tags: [String: String]?
    }

    struct Cue: Decodable {
        let time_base: String
        let start: Int64
        let end: Int64
        let tags: [String: String]?
    }

    let streams: [MediaStream]
    let format: Format
    let chapters: [Cue]?
    var video: Bool { streams.contains { $0.codec_type == "video" && !$0.cover } }
    var mp4: Bool { format.format_name.split(separator: ",").contains("mp4") }
    var start: MediaTime { MediaTiming.fraction(format.start_time) ?? .init(frame: 0, rate: 1) }

    func selected(_ index: Int?) throws -> MediaStream {
        guard let stream = streams.first(where: { $0.index == index && $0.stereo }) else {
            throw WorkerError.failed("The selected stereo track is unavailable.")
        }
        return stream
    }
}

struct StreamSpan {
    let start: MediaTime
    let rate: Int
    let frames: Int64
    let discardTail: Bool
    var rebuildTimestamps = false
}

struct MediaSource {
    let url: URL
    let inventory: MediaInventory

    init(_ url: URL, tools: MediaTool) throws {
        self.url = url
        _ = try fileIdentity(url)
        let args = ["-v", "error"] + MediaTool.input + [
            "-show_streams", "-show_format", "-show_chapters", "-show_data_hash", "sha256", "-of", "json", url.path
        ]
        inventory = try JSONDecoder().decode(MediaInventory.self, from: tools.capture("ffprobe", args))
        guard Set(inventory.streams.map(\.index)).count == inventory.streams.count,
              inventory.streams.allSatisfy({ $0.index >= 0 }) else { throw MediaTiming.invalid }
    }

    func records(
        _ track: MediaStream, kind: String, fields: String, tools: MediaTool,
        hashData: Bool = false, _ consume: ([String: String]) throws -> Bool
    ) throws {
        var args = ["-v", "error"] + MediaTool.input + [
            "-select_streams", String(track.index), "-show_\(kind)",
            "-show_entries", "\(kind.dropLast())=\(fields)", "-of", "compact=p=0:nk=0"
        ]
        if hashData { args += ["-show_data_hash", "sha256"] }
        args.append(url.path)
        try tools.records(args) { line in
            if line.isEmpty { return true }
            var fields: [String: String] = [:]
            for entry in line.split(separator: "|") {
                let pair = entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard pair.count == 2, !pair[0].isEmpty else { throw MediaTiming.invalid }
                fields[String(pair[0])] = String(pair[1])
            }
            return try consume(fields)
        }
    }

    func first(_ track: MediaStream, tools: MediaTool, packets: Bool = false) throws -> MediaTime {
        guard let tick = track.tick else { throw MediaTiming.invalid }
        let field = packets ? "pts" : "best_effort_timestamp"
        var first: MediaTime?
        try records(track, kind: packets ? "packets" : "frames", fields: field, tools: tools) { fields in
            guard let raw = fields[field].flatMap(Int64.init) else { throw MediaTiming.invalid }
            first = try MediaTiming.scale(tick, by: raw)
            return false
        }
        guard let first else { throw WorkerError.failed("The selected stream has no presented frames.") }
        return first
    }

    func span(_ track: MediaStream, tools: MediaTool, trimAAC: Bool, repairTimestamps: Bool = false) throws -> StreamSpan {
        guard let tick = track.tick, track.rate > 0 else { throw MediaTiming.invalid }
        let frameTime = MediaTime(frame: 1, rate: track.rate)
        let tolerance = MediaTiming.exceeds(tick, frameTime) ? tick : frameTime
        var first: MediaTime?
        var total: Int64 = 0
        var last: (pts: MediaTime?, frames: Int64, duration: Int64?)?
        var rebuildTimestamps = false
        try records(track, kind: "frames", fields: "best_effort_timestamp,nb_samples,duration,pkt_duration",
                    tools: tools) { fields in
            guard let count = fields["nb_samples"].flatMap(Int64.init), count > 0 else { throw MediaTiming.invalid }
            let pts = try fields["best_effort_timestamp"].flatMap(Int64.init).map { try MediaTiming.scale(tick, by: $0) }
            if let first {
                if !rebuildTimestamps {
                    if let pts {
                        let relative = try MediaTiming.add(pts, first, subtract: true)
                        let drift = try MediaTiming.add(relative, .init(frame: total, rate: track.rate), subtract: true)
                        rebuildTimestamps = MediaTiming.exceeds(drift, tolerance)
                    } else {
                        rebuildTimestamps = true
                    }
                    guard !rebuildTimestamps || repairTimestamps else {
                        throw WorkerError.failed(Inspection.audioContinuityWarning)
                    }
                }
            } else {
                guard let pts else { throw MediaTiming.invalid }
                first = pts
            }
            let (next, overflow) = total.addingReportingOverflow(count)
            guard !overflow else { throw MediaTiming.invalid }
            total = next
            last = (pts, count, fields["duration"].flatMap(Int64.init) ?? fields["pkt_duration"].flatMap(Int64.init))
            return true
        }
        guard let first, let last else { throw MediaTiming.invalid }
        if inventory.mp4, let declared = track.length {
            let expected = try MediaTiming.scale(declared, by: Int64(track.rate))
            let trim = trimAAC && track.codec_name == "aac"
            if trim, let start = track.start, try MediaTiming.add(first, start, subtract: true).numerator == 0,
               expected.denominator == 1, expected.numerator > 0, expected.numerator < total,
               total - expected.numerator < last.frames, let lastDuration = last.duration, let lastPTS = last.pts {
                let duration = try MediaTiming.scale(tick, by: lastDuration)
                let remaining = MediaTime(frame: last.frames - (total - expected.numerator), rate: track.rate)
                let end = try MediaTiming.add(lastPTS, duration)
                let declaredEnd = try MediaTiming.add(first, declared)
                if try MediaTiming.add(duration, remaining, subtract: true).numerator == 0,
                   try MediaTiming.add(end, declaredEnd, subtract: true).numerator == 0 {
                    return StreamSpan(start: first, rate: track.rate, frames: expected.numerator, discardTail: true,
                                      rebuildTimestamps: rebuildTimestamps)
                }
            }
            let discrepancy = try MediaTiming.add(.init(frame: total, rate: track.rate), declared, subtract: true)
            let ms = MediaTime(frame: 1, rate: 1_000)
            let limit = trim ? tolerance : (MediaTiming.exceeds(tick, ms) ? tick : ms)
            guard !MediaTiming.exceeds(discrepancy, limit) else {
                throw WorkerError.failed("The MP4 audio has unverifiable editing or decoder padding.")
            }
        }
        return StreamSpan(start: first, rate: track.rate, frames: total, discardTail: false,
                          rebuildTimestamps: rebuildTimestamps)
    }
}
