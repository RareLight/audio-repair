import Accelerate
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

extension RequestWorker {
    func visualize(cache: URL, tools: MediaTool) throws {
        guard let mode = request.visualization, let take = request.visualizationTake,
              (1...768_000).contains(take.rate), take.frames > 0,
              take.frames <= Int64(take.rate) * 121 else { throw WorkerError.protocolViolation }
        // These jobs are optional and run independently from preview audio and publication.
        _ = setpriority(PRIO_PROCESS, 0, 10)
        let profile = ProcessInfo.processInfo.environment["AUDIO_REPAIR_PROFILE_VISUALIZATION"] == "1"
        let start = ContinuousClock.now
        var analysis = AudioVisualization(mode: mode, rate: take.rate, frames: take.frames)
        let args = MediaTool.ffmpeg + MediaTool.input + ["-i", take.path, "-map", "0:a:0",
            "-af", "atrim=end_sample=\(take.frames)", "-c:a", "pcm_f32le", "-f", "f32le", "-"]
        var lastReportedStep = -1
        try tools.stream("ffmpeg", args) { file in
            var pending = Data()
            pending.reserveCapacity(131_080)
            _ = try readChunks(file, capacity: 131_072) { chunk in
                pending.append(contentsOf: chunk)
                let count = pending.count - pending.count % 8
                if count > 0 {
                    var samples = [Float](repeating: 0, count: count / 4)
                    _ = samples.withUnsafeMutableBytes { pending.copyBytes(to: $0, count: count) }
                    analysis.include(samples)
                    let step = Int(20 * analysis.framesRead / take.frames)
                    if step > lastReportedStep {
                        lastReportedStep = step
                        try emit(.progress) { $0.fraction = 0.9 * Double(analysis.framesRead) / Double(take.frames) }
                    }
                    // Retain at most one partial frame and reset Data's backing offset on every read.
                    let tail = Array(pending.suffix(pending.count - count))
                    pending.removeAll(keepingCapacity: true)
                    pending.append(contentsOf: tail)
                }
                return true
            }
            guard pending.isEmpty, analysis.framesRead == take.frames else { throw WorkerError.protocolViolation }
        }
        let analyzed = ContinuousClock.now
        try analysis.writePNG(to: cache.appending(path: "timeline.png"))
        if profile {
            FileHandle.standardError.write(Data("Visualization analysis and input \(start.duration(to: analyzed)), raster and write \(analyzed.duration(to: .now))\n".utf8))
        }
        try emit(.result)
    }
}

struct AudioVisualization {
    private static let fftLength = 2_048
    // Cover the 755-point detail pane at 2× backing scale through the full zoom range.
    private static let nativeColumns = Int(768 * 2 * PreviewZoom.maximumMagnification)
    let mode: AudioVisualizationMode
    let rate: Int
    let frames: Int64
    let columns: Int
    let height: Int
    private(set) var framesRead: Int64 = 0
    private var overlap = [Float]()
    private var peaks = [[Float]]()
    private var energy = [Float]()
    private var spectralBands: [SpectrogramBand] = []
    private let framesPerColumn: Double

    init(mode: AudioVisualizationMode, rate: Int, frames: Int64) {
        self.mode = mode
        self.rate = rate
        self.frames = frames
        columns = Int(min(frames, Int64(Self.nativeColumns)))
        height = mode == .waveform ? 336 : 464
        framesPerColumn = Double(frames) / Double(columns)
        if mode == .spectrogram {
            let frequencies = (0..<height).map { 40 * pow(500, Double($0) / Double(height - 1)) }
            // Blend the bass analysis into the short window so percussion keeps its time resolution.
            let bassSize = min(8_192, 1 << (Int64.bitWidth - 1 - frames.leadingZeroBitCount))
            let bassWeights = frequencies.map { bassSize > Self.fftLength ? min(1, max(0, (450 - $0) / 150)) : 0 }
            spectralBands.append(SpectrogramBand(size: Self.fftLength, rate: rate, framesPerColumn: framesPerColumn,
                                                   frequencies: frequencies, weights: bassWeights.map { 1 - $0 }))
            if bassSize > Self.fftLength {
                spectralBands.append(SpectrogramBand(size: bassSize, rate: rate, framesPerColumn: framesPerColumn,
                                                       frequencies: frequencies, weights: bassWeights))
            }
            energy = Array(repeating: 0, count: columns * height)
        } else {
            peaks = Array(repeating: Array(repeating: 0, count: columns), count: 4)
        }
    }

    mutating func include(_ samples: [Float]) {
        let count = min(samples.count / 2, Int(frames - framesRead))
        guard count > 0 else { return }
        if let longest = spectralBands.last?.size {
            let start = framesRead - Int64(overlap.count / 2)
            var input = overlap
            input.append(contentsOf: samples.prefix(count * 2))
            let end = framesRead + Int64(count)
            if frames < longest, end == frames, input.count < longest * 2 {
                input.append(contentsOf: repeatElement(0, count: longest * 2 - input.count))
            }
            for band in spectralBands.indices {
                spectralBands[band].accumulate(input, start: start, end: end, frames: frames,
                                                columns: columns, rows: height, into: &energy)
            }
            overlap = Array(input.suffix(longest * 2))
        } else {
            samples.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return }
                var index = 0
                while index < count {
                    let position = framesRead + Int64(index)
                    let column = min(columns - 1, Int(Double(position) / framesPerColumn))
                    let end = min(count, max(index + 1, Int(ceil(Double(column + 1) * framesPerColumn)) - Int(framesRead)))
                    for channel in 0..<2 {
                        var low: Float = 0, high: Float = 0
                        let pointer = base + index * 2 + channel
                        let length = vDSP_Length(end - index)
                        vDSP_minv(pointer, 2, &low, length)
                        vDSP_maxv(pointer, 2, &high, length)
                        peaks[channel * 2][column] = min(peaks[channel * 2][column], low)
                        peaks[channel * 2 + 1][column] = max(peaks[channel * 2 + 1][column], high)
                    }
                    index = end
                }
            }
        }
        framesRead += Int64(count)
    }

    func writePNG(to url: URL) throws {
        let color = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(data: nil, width: columns, height: height, bitsPerComponent: 8,
                                      bytesPerRow: columns * 4, space: color,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw WorkerError.failed("Could not allocate the audio visualization.")
        }
        if mode == .waveform {
            context.setFillColor(red: 0.28, green: 0.53, blue: 0.88, alpha: 1)
            let lane = CGFloat(height) / 2
            for channel in 0..<2 {
                let center = (1.5 - CGFloat(channel)) * lane
                for x in 0..<columns {
                    let low = CGFloat(max(-1, peaks[channel * 2][x]))
                    let high = CGFloat(min(1, peaks[channel * 2 + 1][x]))
                    let bottom = floor(center + low * lane / 2)
                    let top = ceil(center + high * lane / 2)
                    context.fill(CGRect(x: CGFloat(x), y: bottom, width: 1, height: max(1, top - bottom)))
                }
            }
        } else if let data = context.data?.assumingMemoryBound(to: UInt8.self) {
            let palette = (0...4095).map { index -> (UInt8, UInt8, UInt8) in
                let level = Double(index) / 4095
                return (UInt8(14 + 234 * level * level), UInt8(17 + 202 * pow(level, 1.6)), UInt8(26 + 170 * level))
            }
            energy.withUnsafeBufferPointer { energy in
                palette.withUnsafeBufferPointer { palette in
                    let powers = energy.baseAddress!
                    let colors = palette.baseAddress!
                    let rowBytes = columns * 4
                    for x in 0..<columns {
                        let column = powers + x * height
                        var row = 0
                        while row < height {
                            let power = Double(column[row])
                            let db = (10 * log10(power > 1e-12 ? power : 1e-12) + 90) / 90
                            let level = db < 0 ? 0 : (db > 1 ? 1 : db)
                            let color = colors[Int((level * 4095).rounded())]
                            let pixel = ((height - 1 - row) * rowBytes) + x * 4
                            data[pixel] = color.0
                            data[pixel + 1] = color.1
                            data[pixel + 2] = color.2
                            data[pixel + 3] = 255
                            row += 1
                        }
                    }
                }
            }
        }
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw WorkerError.failed("Could not create the audio visualization.")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw WorkerError.failed("Could not save the audio visualization.") }
    }
}
