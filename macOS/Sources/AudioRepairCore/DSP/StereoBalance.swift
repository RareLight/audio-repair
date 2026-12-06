import Foundation

struct BalanceCurve {
    let centers: [Int64]
    let correction: [Double]
    let fixed: Double
    let referenceUsed: Bool
    let available: Bool

    func apply(to samples: inout [Float], at start: Int64) {
        var right = intervalEnd(at: start)
        for frame in 0..<(samples.count / 2) {
            let db = gain(at: start + Int64(frame), right: &right)
            if db != 0 {
                samples[2 * frame + (db > 0 ? 0 : 1)] *= Float(pow(10, -abs(db) / 20))
            }
        }
    }

    func peak(in frames: Range<Int64>) -> Double {
        var right = intervalEnd(at: frames.lowerBound)
        let first = gain(at: frames.lowerBound, right: &right)
        let last = gain(at: frames.upperBound - 1, right: &right)
        return zip(centers, correction).reduce(max(abs(first), abs(last))) {
            frames.contains($1.0) ? max($0, abs($1.1)) : $0
        }
    }

    private func intervalEnd(at frame: Int64) -> Int {
        var low = 1
        var high = centers.count - 1
        while low < high {
            let mid = low + (high - low) / 2
            if centers[mid] < frame {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    private func gain(at frame: Int64, right: inout Int) -> Double {
        while right < centers.count - 1, frame > centers[right] { right += 1 }
        let left = right - 1
        let fraction = Double(frame - centers[left]) / Double(centers[right] - centers[left])
        return correction[left] + (correction[right] - correction[left]) * fraction
    }
}

enum StereoBalance {
    struct Measurements: Codable {
        let centers: [Int64]
        let differences: [[Double]]
    }

    static func measurements(_ source: PCMSource, bounds: Range<Int64>,
                             maxWorkers: Int = DSPWorkers.maximum) throws -> Measurements {
        let (centers, differences) = try measure(source, bounds: bounds, maxWorkers: maxWorkers)
        return Measurements(centers: centers, differences: differences)
    }

    static func estimate(_ source: PCMSource, reference: (PCMSource, Range<Int64>)? = nil,
                         strength: RepairStrength = .regular, maxWorkers: Int = DSPWorkers.maximum) throws -> BalanceCurve {
        let dry = try measurements(source, bounds: 0..<source.frames, maxWorkers: maxWorkers)
        let ref = try reference.map { try measurements($0.0, bounds: $0.1, maxWorkers: maxWorkers) }
        return curve(dry, frames: source.frames, reference: ref, strength: strength)
    }

    static func curve(_ dry: Measurements, frames: Int64, reference: Measurements?,
                      strength: RepairStrength) -> BalanceCurve {
        let index = strength.rawValue
        let persistence = [12, 10, 8, 8, 8][index]
        let driftThreshold = [1.7, 1.3, 1, 1, 1][index]
        let fixedThreshold = [1.25, 1, 0.75, 0.75, 0.75][index]
        let trimLimit = [1.25, 2, 3, 4, 5][index]
        let response = [0.5, 0.75, 1, 1, 1][index]
        func trim(_ db: Double) -> Double { min(trimLimit, max(-trimLimit, response * db)) }
        let (centers, differences) = (dry.centers, dry.differences)
        var fixed = 0.0
        var referenceUsed = false
        var baseline = Array(repeating: Double.nan, count: 4)
        if let reference {
            let measured = reference.differences
            let minimum = max(8, Int(ceil(0.75 * Double(measured.count))))
            baseline = (0..<4).map { band in
                let active = measured.map { $0[band] }.filter(\.isFinite).sorted()
                guard active.count >= minimum,
                      quantileSorted(active, 0.9) - quantileSorted(active, 0.1) <= 0.65 else { return .nan }
                return quantileSorted(active, 0.5)
            }
            let absolute = consensus(baseline)
            if absolute.isFinite {
                referenceUsed = true
                fixed = abs(absolute) >= fixedThreshold ? absolute : 0
            }
        }

        var firstDynamic = 0
        if !referenceUsed, differences.count >= 8 {
            for start in 0...(differences.count - 8) {
                let window = differences[start..<(start + 8)]
                let candidate = (0..<4).map { band -> Double in
                    let values = window.map { $0[band] }.sorted()
                    guard values.allSatisfy(\.isFinite), values.last! - values.first! <= 0.65 else { return .nan }
                    return quantileSorted(values, 0.5)
                }
                if candidate.filter(\.isFinite).count >= 3 {
                    baseline = candidate
                    firstDynamic = start + 8
                    break
                }
            }
        }
        var residual = differences.map { row in
            consensus(zip(row, baseline).map { $0 - $1 })
        }
        for gap in trueRuns(residual.map { !$0.isFinite }) where
            gap.lowerBound > 0 && gap.upperBound < residual.count && gap.count <= 3 {
            let left = residual[gap.lowerBound - 1], right = residual[gap.upperBound]
            if abs(left - right) <= 1 {
                for (i, index) in gap.enumerated() {
                    residual[index] = left + (right - left) * Double(i + 1) / Double(gap.count + 1)
                }
            }
        }

        let endDynamic = referenceUsed ? residual.count :
            trueRuns(residual.map { abs($0) <= 0.6 }).last {
                $0.lowerBound >= firstDynamic && $0.count >= 8
            }?.lowerBound ?? 0
        var movement = Array(repeating: 0.0, count: residual.count)
        for sign in [-1.0, 1.0] {
            for run in trueRuns(residual.map { sign * $0 >= driftThreshold }) where
                run.lowerBound >= firstDynamic && run.upperBound <= endDynamic && run.count >= persistence {
                movement.replaceSubrange(run, with: residual[run])
            }
        }
        if movement.contains(where: { $0 != 0 }) {
            let unfiltered = movement
            for i in movement.indices {
                movement[i] = (unfiltered[max(0, i - 1)] + 2 * unfiltered[i] +
                               unfiltered[min(i + 1, unfiltered.count - 1)]) * 0.25
            }
        }
        let positions = [0] + centers + [frames]
        let gains = [movement.first ?? 0] + movement + [movement.last ?? 0]
        return BalanceCurve(centers: positions, correction: gains.map { trim(fixed + $0) },
                            fixed: trim(fixed), referenceUsed: referenceUsed,
                            available: referenceUsed || residual.contains(where: \.isFinite))
    }

    private static func consensus(_ values: [Double]) -> Double {
        let finite = values.filter(\.isFinite).sorted()
        guard finite.count >= 3 else { return .nan }
        let center = quantileSorted(finite, 0.5)
        return max(abs(finite.first! - center), abs(finite.last! - center)) <= 0.85 ? center : .nan
    }

    private static func measure(_ source: PCMSource, bounds: Range<Int64>,
                                maxWorkers: Int) throws -> ([Int64], [[Double]]) {
        let rate = source.format.rate
        guard rate >= 10_000, bounds.count >= rate else { return ([], []) }
        let size = fftSize(rate: rate, seconds: 0.045)
        let taper = hann(size)
        let edges = [250, 500, 1000, 2000, 4000].map { ($0 * size + rate - 1) / rate }
        let shared = edges[0]..<edges[4]
        let step = Int64((Double(rate) / 4).rounded(.toNearestOrEven))
        let lagLimit = Int((Double(rate) * 0.002).rounded(.toNearestOrEven))
        let spectralFrames = Array(stride(from: 0, through: rate - size, by: size / 2))
        let width = shared.count
        let windows = Int((Int64(bounds.count) - Int64(rate)) / step) + 1
        // Each lane gets contiguous windows and reuses its FFT scratch.
        let workers = min(max(1, maxWorkers), DSPWorkers.maximum, max(1, windows / 16))
        let rows = try DSPWorkers.map(0..<workers) { lane in
            let first = windows * lane / workers
            let last = windows * (lane + 1) / workers
            let fft = RealFFT(size: size)
            var left = Spectrum(size: size), right = Spectrum(size: size), lagSpectrum = Spectrum(size: size)
            var correlation = [Double](repeating: 0, count: size)
            var rows: [[Double]] = []
            rows.reserveCapacity(last - first)
            for index in first..<last {
                let start = bounds.lowerBound + Int64(index) * step
                let samples = try source.read(start..<(start + Int64(rate)))
                var leftEnergy: Float = 0, rightEnergy: Float = 0
                for i in 0..<rate {
                    leftEnergy += samples[i * 2] * samples[i * 2]
                    rightEnergy += samples[i * 2 + 1] * samples[i * 2 + 1]
                }
                var row = [Double](repeating: .nan, count: 4)
                guard min(leftEnergy, rightEnergy) / Float(rate) >= 1e-6 else { rows.append(row); continue }
                var leftPower = [Double](repeating: 0, count: width), rightPower = leftPower
                var real = leftPower, imaginary = leftPower
                for frame in spectralFrames {
                    fft.forward(samples, at: frame, channel: 0, taper: taper, into: &left)
                    fft.forward(samples, at: frame, channel: 1, taper: taper, into: &right)
                    for (i, bin) in shared.enumerated() {
                        leftPower[i] += left[power: bin]
                        rightPower[i] += right[power: bin]
                        real[i] += left.real[bin] * right.real[bin] + left.imaginary[bin] * right.imaginary[bin]
                        imaginary[i] += left.imaginary[bin] * right.real[bin] - left.real[bin] * right.imaginary[bin]
                    }
                }
                let count = Double(spectralFrames.count)
                for (i, bin) in shared.enumerated() {
                    leftPower[i] /= count; rightPower[i] /= count
                    real[i] /= count; imaginary[i] /= count
                    let magnitude = hypot(real[i], imaginary[i])
                    let denominator = max(sqrt(leftPower[i] * rightPower[i]), 1e-18)
                    real[i] /= denominator; imaginary[i] /= denominator
                    lagSpectrum.real[bin] = real[i] * magnitude
                    lagSpectrum.imaginary[bin] = imaginary[i] * magnitude
                }
                fft.inverse(lagSpectrum, into: &correlation)
                var bestLag = -lagLimit
                var best = -Double.infinity
                for lag in -lagLimit...lagLimit {
                    let value = correlation[(lag + size) % size]
                    if value > best { best = value; bestLag = lag }
                }

                let floor = max(leftPower.max()!, rightPower.max()!) * pow(10, -2.5)
                for band in 0..<4 {
                    var usable = 0
                    var a = 0.0, b = 0.0
                    for bin in edges[band]..<edges[band + 1] {
                        let i = bin - shared.lowerBound
                        let phase = 2 * .pi * Double(bin * bestLag) / Double(size)
                        let magnitude = hypot(real[i], imaginary[i])
                        if magnitude >= 0.7 && real[i] * cos(phase) - imaginary[i] * sin(phase) >= 0.7 * magnitude {
                            usable += 1
                            a += leftPower[i]; b += rightPower[i]
                        }
                    }
                    if usable >= 3 && min(a, b) > floor { row[band] = 10 * log10(a / b) }
                }
                rows.append(row.filter(\.isFinite).count >= 3 ? row : Array(repeating: .nan, count: 4))
            }
            return rows
        }.flatMap { $0 }
        let centers = (0..<windows).map { bounds.lowerBound + Int64($0) * step + Int64(rate / 2) }
        return (centers, rows)
    }
}
