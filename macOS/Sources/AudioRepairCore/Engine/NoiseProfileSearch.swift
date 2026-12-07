import Foundation

/// Ranks quiet, stationary sections of the selected track for human review.
struct NoiseProfileSearch {
    static let seconds = 2
    private static let slicesPerSecond = 8
    private static let separation = 5.0

    private struct Slice {
        let level: Double
        let peak: Double
        let spectrum: [Double]
        let pitched: Bool
    }

    private var candidates: [(passage: Passage, score: Double)] = []

    var suggestions: [Passage] { candidates.prefix(3).map(\.passage) }

    mutating func scan(_ decoded: DecodedPassage) throws {
        let rate = decoded.pcm.format.rate
        let sliceFrames = rate / Self.slicesPerSecond
        let count = Self.seconds * Self.slicesPerSecond
        let size = fftSize(rate: rate, seconds: 0.064)
        guard sliceFrames >= size, decoded.kept.count >= sliceFrames * count else { return }
        let fft = RealFFT(size: size)
        let taper = hann(size)
        var spectrum = Spectrum(size: size)
        let resolution = Double(rate) / Double(size)
        let bands = [0.0, 180, 500, 1_000, 2_000, 4_000].map { Int(ceil($0 / resolution)) }
        let upperBin = size / 2
        let bandOfBin = (0...upperBin).map { bin in (bands.lastIndex(where: { $0 <= bin }) ?? 0) }
        let mainsBins = (0...upperBin).map { Self.isMains(Double($0) * resolution, tolerance: resolution * 1.2) }
        var slices: [Slice] = []
        // Use blocks of at most eight seconds when the underlying PCM is file-backed.
        for first in stride(from: decoded.kept.lowerBound, to: decoded.kept.upperBound, by: sliceFrames * 64) {
            let end = min(decoded.kept.upperBound, first + Int64(sliceFrames * 64))
            let samples = try decoded.pcm.read(first..<end)
            let frames = samples.count / 2
            guard frames >= sliceFrames else { break }
            for offset in stride(from: 0, through: frames - sliceFrames, by: sliceFrames) {
                slices.append(measure(samples, at: offset, frames: sliceFrames,
                                      fft: fft, taper: taper, bandOfBin: bandOfBin, mainsBins: mainsBins,
                                      spectrum: &spectrum))
                guard slices.count == count else { continue }
                if let score = score(slices) {
                    let startFrame = first + Int64(offset - (count - 1) * sliceFrames) - decoded.kept.lowerBound
                    let start = try MediaTiming.add(decoded.relativeStart, .init(frame: startFrame, rate: rate))
                    let passage = Passage(start: start, duration: Double(sliceFrames * count) / Double(rate))
                    consider(passage, score: score)
                }
                slices.removeFirst(count / 2)
            }
        }
    }

    private func measure(
        _ samples: [Float], at offset: Int, frames: Int, fft: RealFFT, taper: [Double],
        bandOfBin: [Int], mainsBins: [Bool], spectrum: inout Spectrum
    ) -> Slice {
        var sum = 0.0
        var peak = 0.0
        for sample in samples[(offset * 2)..<((offset + frames) * 2)] {
            let value = Double(sample)
            sum += value * value
            peak = max(peak, abs(value))
        }
        let level = 10 * log10(max(1e-12, sum / Double(frames * 2)))
        guard level.isFinite, (-83 ... -27).contains(level) else {
            return Slice(level: level, peak: peak, spectrum: [], pitched: false)
        }
        var bands = [Double](repeating: 0, count: 6)
        var pitched = false
        let center = offset + (frames - fft.size) / 2
        for channel in 0..<2 {
            fft.forward(samples, at: center, channel: channel, taper: taper, into: &spectrum)
            var tonalPower = 0.0
            var total = 0.0
            for bin in 1..<bandOfBin.count {
                let power = spectrum[power: bin]
                bands[bandOfBin[bin]] += power
                total += power
                // Allow stable mains fundamentals and their low harmonics. Other dominant
                // narrow peaks are a reason to prefer a different passage.
                if !mainsBins[bin] {
                    tonalPower = max(tonalPower, power)
                }
            }
            pitched = pitched || tonalPower > total * 0.20
        }
        let total = max(1e-24, bands.reduce(0, +))
        return Slice(level: level, peak: peak, spectrum: bands.map { $0 / total }, pitched: pitched)
    }

    private static func isMains(_ frequency: Double, tolerance: Double) -> Bool {
        [50.0, 60.0].contains {
            let harmonic = (frequency / $0).rounded()
            return (1...3).contains(harmonic) && abs(frequency - harmonic * $0) <= tolerance
        }
    }

    private func score(_ slices: [Slice]) -> Double? {
        guard slices.allSatisfy({ !$0.spectrum.isEmpty }) else { return nil }
        let levels = slices.map(\.level)
        let median = quantile(levels, 0.5)
        let spread = levels.max()! - levels.min()!
        guard spread <= 5, slices.filter(\.pitched).count <= 1,
              20 * log10(slices.map(\.peak).max()!) - median < 18 else { return nil }
        let changes = zip(slices, slices.dropFirst()).map { a, b in
            zip(a.spectrum, b.spectrum).reduce(0.0) { $0 + abs($1.0 - $1.1) }
        }
        let movement = quantile(changes, 0.75)
        guard movement < 0.45 else { return nil }
        return median + spread * 2 + movement * 10
    }

    private mutating func consider(_ passage: Passage, score: Double) {
        let overlaps = candidates.filter { abs($0.passage.start.seconds - passage.start.seconds) < Self.separation }
        guard overlaps.allSatisfy({ score < $0.score }) else { return }
        candidates.removeAll { abs($0.passage.start.seconds - passage.start.seconds) < Self.separation }
        candidates.append((passage, score))
        candidates.sort { $0.score < $1.score }
        if candidates.count > 8 { candidates.removeLast() }
    }
}
