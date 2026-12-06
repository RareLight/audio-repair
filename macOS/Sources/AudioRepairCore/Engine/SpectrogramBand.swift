import Foundation

/// Accumulates weighted power for a portion of the logarithmic frequency axis.
struct SpectrogramBand {
    let size: Int
    private let fft: RealFFT
    private let taper: [Double]
    private let framesPerColumn: Double
    private let samplesPerColumn: Int
    private let mappings: [FrequencyRow]
    private let firstRow: Int
    private var powerBins: [Float]
    private var scratch: [Double]
    private var nextSample = 0

    private struct FrequencyRow {
        let bins: ClosedRange<Int>
        let fraction: Float
        let gain: Float

        func power(in spectrum: UnsafePointer<Float>) -> Float {
            if fraction > 0 {
                let bin = bins.lowerBound
                return spectrum[bin] + (spectrum[bin + 1] - spectrum[bin]) * fraction
            }
            var peak: Float = 0
            var bin = bins.lowerBound
            while bin <= bins.upperBound {
                let power = spectrum[bin]
                if power > peak { peak = power }
                bin += 1
            }
            return peak
        }
    }

    init(size: Int, rate: Int, framesPerColumn: Double, frequencies: [Double], weights: [Double]) {
        self.size = size
        self.framesPerColumn = framesPerColumn
        // Closely spaced windows already share most of their samples.
        samplesPerColumn = framesPerColumn >= Double(size) / 2 ? 2 : 1
        fft = RealFFT(size: size)
        taper = hann(size, periodic: true)
        powerBins = Array(repeating: 0, count: size / 2 + 1)
        scratch = Array(repeating: 0, count: powerBins.count)

        let nyquist = size / 2
        let centers = frequencies.map { $0 * Double(size) / Double(rate) }
        let first = weights.firstIndex { $0 > 0 } ?? weights.endIndex
        let scale = pow(4 / Double(size), 2) / Double(2 * samplesPerColumn)
        firstRow = first
        mappings = (first..<centers.endIndex).prefix { weights[$0] > 0 && centers[$0] <= Double(nyquist) }.map { row in
            let center = centers[row]
            let lower = row == 0 ? center : (centers[row - 1] + center) / 2
            let upper = row == centers.count - 1 ? center : (center + centers[row + 1]) / 2
            let gain = Float(weights[row] * scale)
            if upper - lower < 1 {
                let bin = min(nyquist - 1, Int(center))
                return FrequencyRow(bins: bin...bin, fraction: Float(center - Double(bin)), gain: gain)
            }
            return FrequencyRow(bins: Int(ceil(lower))...min(Int(floor(upper)), nyquist), fraction: 0, gain: gain)
        }
    }

    mutating func accumulate(_ input: [Float], start: Int64, end: Int64, frames: Int64,
                             columns: Int, rows: Int, into energy: inout [Float]) {
        guard !mappings.isEmpty else { return }
        let window = Int64(size)
        let fft = fft
        let samplesPerColumn = samplesPerColumn
        let framesPerColumn = framesPerColumn
        let firstRow = firstRow
        let limit = columns * samplesPerColumn
        input.withUnsafeBufferPointer { samples in
            taper.withUnsafeBufferPointer { taper in
                powerBins.withUnsafeMutableBufferPointer { power in
                    scratch.withUnsafeMutableBufferPointer { scratch in
                        mappings.withUnsafeBufferPointer { mappings in
                            energy.withUnsafeMutableBufferPointer { energy in
                                let bins = power.baseAddress!
                                let mapping = mappings.baseAddress!
                                while nextSample < limit {
                                    let center = Int64((Double(nextSample) + 0.5) * framesPerColumn / Double(samplesPerColumn))
                                    let first = min(max(0, center - window / 2), max(0, frames - window))
                                    guard min(frames, first + window) <= end else { break }
                                    let offset = Int(first - start)
                                    precondition(offset >= 0 && offset + fft.size <= input.count / 2)
                                    let source = samples.baseAddress! + offset * 2
                                    let target = energy.baseAddress! + nextSample / samplesPerColumn * rows + firstRow
                                    for channel in 0..<2 {
                                        fft.forwardStereoPower(source + channel, taper: taper.baseAddress!,
                                                               into: bins, scratch: scratch.baseAddress!)
                                        var row = 0
                                        while row < mappings.count {
                                            let frequency = mapping[row]
                                            target[row] += frequency.power(in: bins) * frequency.gain
                                            row += 1
                                        }
                                    }
                                    nextSample += 1
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
