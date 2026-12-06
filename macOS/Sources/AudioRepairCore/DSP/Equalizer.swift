import Foundation

enum Equalizer {
    static func analyze(_ source: PCMSource, in kept: Range<Int64>, strength: RepairStrength = .regular) throws -> [StageResults.Band] {
        bands(try measurements(source, in: kept), strength: strength)
    }

    struct Measurements: Codable {
        let centers: [Double]
        let active: [[Double]]
    }

    static func measurements(_ source: PCMSource, in kept: Range<Int64>) throws -> Measurements {
        let empty = Measurements(centers: [], active: [])
        let rate = source.format.rate
        let size = fftSize(rate: rate, seconds: 0.17)
        let count = min(12, kept.count / (3 * size))
        guard count >= 3 else { return empty }
        let frames = min(2 * rate, kept.count / count)
        var centers = (0..<28).map { 31.25 * pow(2, Double($0) / 3) }
            .filter { $0 * pow(2, 1.0 / 6) <= Double(rate) * 0.45 }
        guard centers.count >= 5 else { return empty }
        let halfThird = pow(2, 1.0 / 6)
        var edges = (centers.map { $0 / halfThird } + [centers.last! * halfThird])
            .map { Int(ceil($0 * Double(size) / Double(rate))) }
        guard let first = (0..<centers.count).first(where: { edges[$0 + 1] - edges[$0] >= 2 }) else { return empty }
        centers.removeFirst(first)
        edges.removeFirst(first)
        guard centers.count >= 5 else { return empty }
        let fft = RealFFT(size: size)
        let taper = hann(size)
        var spectrum = Spectrum(size: size)
        var measurements: [(power: Double, bands: [Double])] = []
        for section in 0..<count {
            let offset = kept.lowerBound + Int64(Double(section) * Double(kept.count - frames) / Double(count - 1))
            let audio = try source.read(offset..<(offset + Int64(frames)))
            var power = [Double](repeating: 0, count: size / 2 + 1)
            for frame in stride(from: 0, through: frames - size, by: size / 2) {
                for channel in 0..<2 {
                    fft.forward(audio, at: frame, channel: channel, taper: taper, into: &spectrum)
                    for bin in edges[0]..<edges.last! { power[bin] += spectrum[power: bin] * 0.5 }
                }
            }
            let levels = (0..<centers.count).map { i -> Double in
                let bins = edges[i]..<edges[i + 1]
                return 10 * log10(max(power[bins].reduce(0,+) / Double(bins.count), 1e-30))
            }
            let level = audio.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(audio.count)
            measurements.append((level, levels))
        }
        let floor = max(1e-7, quantile(measurements.map(\.power), 0.75) / 1000)
        let active = measurements.filter { $0.power >= floor }.map(\.bands)
        guard active.count >= 3 else { return empty }
        return Measurements(centers: centers, active: active)
    }

    static func bands(_ measurements: Measurements, strength: RepairStrength) -> [StageResults.Band] {
        let (centers, active) = (measurements.centers, measurements.active)
        guard centers.count >= 5, active.count >= 3 else { return [] }
        let index = strength.rawValue
        let cutEvidence = [5, 4, 3, 3, 2.75][index]
        let cutCap = [1.25, 2, 3, 4, 5][index]
        let cutSlope = [0.30, 0.40, 0.50, 0.60, 0.70][index]
        let boostEvidence = [7, 5.5, 4.5, 4.5, 4.5][index]
        let boostCap = [0.4, 0.7, 1, 1, 1][index]
        let spectralFloor = active.map { $0.max()! - 32 }
        var candidates: [(score: Double, band: StageResults.Band)] = []
        for i in 2..<(centers.count - 2) where (90...7100).contains(centers[i]) {
            var cut: [Double] = [], boost: [Double] = []
            for (window, limits) in zip(active, spectralFloor) {
                let (left, middle, right) = (window[i - 2], window[i], window[i + 2])
                let supported = min(left, right) >= limits
                let deviation = middle - (left + right) / 2
                cut.append(supported && middle > max(left, right) + 2.5 ? deviation : 0)
                boost.append(supported && middle < min(left, right) - 2.5 &&
                             middle >= limits && deviation >= -12 ? -deviation : 0)
            }
            let cutScore = quantile(cut, 0.25, lower: true), boostScore = quantile(boost, 0.25, lower: true)
            if cutScore >= cutEvidence {
                let gain = (-min(cutCap, cutScore * cutSlope) * 10).rounded(.toNearestOrEven) / 10
                candidates.append((cutScore, .init(frequency: centers[i], gain_db: gain, q: 1.6)))
            } else if boostScore >= boostEvidence {
                let gain = (min(boostCap, boostScore * 0.2) * 10).rounded(.toNearestOrEven) / 10
                candidates.append((boostScore - 2, .init(frequency: centers[i], gain_db: gain, q: 1.2)))
            }
        }
        var selected: [StageResults.Band] = []
        for (_, candidate) in candidates.sorted(by: { $0.score > $1.score }) {
            if selected.contains(where: {
                max($0.frequency, candidate.frequency) / min($0.frequency, candidate.frequency) < 2 ||
                ($0.gain_db > 0 && candidate.gain_db > 0)
            }) { continue }
            selected.append(candidate)
            if selected.count == 3 { break }
        }
        return selected.sorted { $0.frequency < $1.frequency }
    }
}

struct PeakingFilter {
    private let coefficients: (b0: Double, b1: Double, b2: Double, a1: Double, a2: Double)
    private var left = State()
    private var right = State()

    private struct State {
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        mutating func apply(_ x: Double, _ c: (b0: Double, b1: Double, b2: Double, a1: Double, a2: Double)) -> Double {
            let y = x * c.b0 + x1 * c.b1 + x2 * c.b2 - y1 * c.a1 - y2 * c.a2
            x2 = x1; x1 = x; y2 = y1; y1 = y
            return y
        }
    }

    init(_ band: StageResults.Band, rate: Int) {
        let amplitude = pow(10, band.gain_db / 40)
        // The reference sends frequency to FFmpeg with six decimal places.
        let frequency = (band.frequency * 1e6).rounded(.toNearestOrEven) / 1e6
        let angle = 2 * .pi * frequency / Double(rate)
        let alpha = sin(angle) / (2 * band.q)
        let a0 = 1 + alpha / amplitude
        let middle = -2 * cos(angle) / a0
        coefficients = ((1 + alpha * amplitude) / a0, middle, (1 - alpha * amplitude) / a0,
                        middle, (1 - alpha / amplitude) / a0)
    }

    mutating func process(_ a: inout Double, _ b: inout Double) {
        a = left.apply(a, coefficients)
        b = right.apply(b, coefficients)
    }

    static func apply(_ filters: inout [PeakingFilter], to samples: inout [Float]) {
        for i in stride(from: 0, to: samples.count, by: 2) {
            var a = Double(samples[i]), b = Double(samples[i + 1])
            for j in filters.indices { filters[j].process(&a, &b) }
            samples[i] = Float(a); samples[i + 1] = Float(b)
        }
    }
}
