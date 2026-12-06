import Foundation

/// Private little-endian, interleaved float32 PCM. Frame offsets are independent of the container timeline.
struct PCMFormat: Equatable {
    let rate: Int
    let channels: Int

    init(rate: Int, channels: Int = 2) throws {
        guard (1...768_000).contains(rate), channels == 2 else {
            throw WorkerError.failed("Expected stereo PCM with a valid sample rate.")
        }
        self.rate = rate
        self.channels = channels
    }

    var bytesPerFrame: Int64 { Int64(channels * MemoryLayout<Float>.size) }
}

/// Immutable after opening. Reads use pread, so analysis workers never share a file offset.
final class PCMSource: Sendable {
    let url: URL
    let format: PCMFormat
    let frames: Int64
    private let file: FileHandle

    init(_ url: URL, format: PCMFormat) throws {
        self.url = url
        self.format = format
        file = try FileHandle(forReadingFrom: url)
        let length = try file.seekToEnd()
        guard let bytes = Int64(exactly: length), bytes.isMultiple(of: format.bytesPerFrame) else {
            throw WorkerError.failed("The PCM data ends in a partial frame.")
        }
        frames = bytes / format.bytesPerFrame
    }

    func read(_ range: Range<Int64>) throws -> [Float] {
        guard range.lowerBound >= 0, range.upperBound <= frames,
              range.count <= 8_388_608 else {
            throw WorkerError.failed("The PCM read is outside its verified frame bounds.")
        }
        let count = range.count * Int(format.bytesPerFrame)
        var samples = [Float](repeating: 0, count: range.count * format.channels)
        let offset = range.lowerBound * format.bytesPerFrame
        try samples.withUnsafeMutableBytes { target in
            guard let base = target.baseAddress else { return }
            var copied = 0
            while copied < count {
                let amount = pread(file.fileDescriptor, base + copied, count - copied, offset + Int64(copied))
                if amount > 0 {
                    copied += amount
                } else if amount == 0 {
                    throw WorkerError.failed("The PCM input ended early.")
                } else if errno != EINTR {
                    throw posixFailure()
                }
            }
        }
        return samples
    }

    func scan(_ selection: Range<Int64>? = nil) throws -> PCMExtrema {
        let bounds = selection ?? 0..<frames
        guard !bounds.isEmpty else { throw WorkerError.failed("The recording contains no audio frames.") }
        var extrema = PCMExtrema()
        try forBlocks(in: bounds) { _, samples in try extrema.include(samples) }
        return extrema
    }

    func forBlocks(in bounds: Range<Int64>, _ body: (Range<Int64>, [Float]) throws -> Void) throws {
        guard bounds.lowerBound >= 0, bounds.upperBound <= frames else {
            throw WorkerError.failed("The PCM block is outside its verified frame bounds.")
        }
        var first = bounds.lowerBound
        while first < bounds.upperBound {
            let range = first..<min(bounds.upperBound, first + 65_536)
            try body(range, read(range))
            first = range.upperBound
        }
    }
}

struct PCMExtrema {
    private(set) var minimum = Float.infinity
    private(set) var maximum = -Float.infinity
    var peak: Double { Double(max(abs(minimum), abs(maximum))) }

    mutating func include(_ samples: [Float]) throws {
        for value in samples {
            guard value.isFinite else { throw WorkerError.failed("The audio contains a nonfinite sample.") }
            minimum = min(minimum, value)
            maximum = max(maximum, value)
        }
    }
}

final class PCMWriter {
    let url: URL
    let format: PCMFormat
    private let file: FileHandle
    private(set) var frames: Int64 = 0

    init(_ url: URL, format: PCMFormat) throws {
        self.url = url
        self.format = format
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    func append(_ samples: [Float]) throws {
        try append(samples[...])
    }

    func append(_ samples: ArraySlice<Float>) throws {
        guard samples.count.isMultiple(of: format.channels) else {
            throw WorkerError.failed("The PCM write ends in a partial frame.")
        }
        try samples.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var written = 0
            while written < bytes.count {
                let count = write(file.fileDescriptor, base + written, bytes.count - written)
                if count > 0 {
                    written += count
                } else if count == 0 || errno != EINTR {
                    throw posixFailure()
                }
            }
        }
        frames += Int64(samples.count / format.channels)
    }

    func finish(expecting frameCount: Int64) throws -> PCMSource {
        try file.close()
        let result = try PCMSource(url, format: format)
        guard frameCount == frames, result.frames == frames else {
            throw WorkerError.failed("The PCM render changed the frame count.")
        }
        return result
    }
}
