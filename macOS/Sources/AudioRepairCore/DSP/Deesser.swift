import Foundation

enum Deesser {
    static func render(_ source: PCMSource, kept: Range<Int64>, to target: URL,
                       strength: RepairStrength = .regular, maxWorkers: Int = DSPWorkers.maximum) throws -> (PCMSource, Int)? {
        let rate = source.format.rate
        guard rate >= 24_000 else { return nil }
        let size = fftSize(rate: rate, seconds: 0.022)
        let hop = size / 4
        let hopTime = Double(hop) / Double(rate)
        let block = Int64(Int((4 / hopTime).rounded(.toNearestOrEven)) * hop)
        let context = Int64(Int(ceil((2 + 0.45 + 0.15) / hopTime)) * hop)
        let taper = hann(size, periodic: true)
        let scale = 2 / (Double(size) * taper.reduce(0) { $0 + $1 * $1 })
        let bins = (0...size / 2).map { Double($0) * Double(rate) / Double(size) }
        let band = bins.map { min(1, max(0, ($0 - 3750) / 1250)) *
                              min(1, max(0, (12_000 - $0) / 2500)) }
        let voice = binRange(300, 3400, in: bins)
        let lower = binRange(3000, 4200, in: bins)
        let sibilant = binRange(4500, 10_000, in: bins)
        let upper = binRange(10_500, 16_000, in: bins)
        let writer = try PCMWriter(target, format: source.format)
        var events = 0, previous = false
        let firstKept = max(0, kept.lowerBound - Int64(size / 2) + 1)
        let lastKept = min(source.frames, kept.upperBound + Int64(size / 2))

        @Sendable func renderBlock(_ index: Int) throws -> RenderedBlock {
            let fft = RealFFT(size: size)
            var a = Spectrum(size: size), b = Spectrum(size: size)
            var inverse = [Double](repeating: 0, count: size)
            let start = Int64(index) * block
            let end = min(start + block, source.frames)
            let firstCenter = start - context
            let lastCenter = (end + Int64(hop - 1)) / Int64(hop) * Int64(hop) + context
            let centers = Array(stride(from: firstCenter, through: lastCenter, by: hop))
            let readStart = firstCenter - Int64(size / 2), readEnd = lastCenter + Int64(size / 2)
            let usableStart = max(0, readStart), usableEnd = min(source.frames, readEnd)
            let region = try source.read(usableStart..<usableEnd)
            var samples = [Float](repeating: 0, count: Int(readEnd - readStart) * 2)
            let startIndex = Int(usableStart - readStart) * 2
            samples.replaceSubrange(startIndex..<(startIndex + region.count), with: region)
            let power = centers.indices.map { i -> Bands in
                fft.forward(samples, at: i * hop, channel: 0, taper: taper, into: &a)
                fft.forward(samples, at: i * hop, channel: 1, taper: taper, into: &b)
                func energy(_ bin: Int) -> Double { (a[power: bin] + b[power: bin]) * scale * 0.5 }
                var ess = 0.0, peak = 0.0
                for bin in sibilant {
                    let value = energy(bin)
                    ess += value
                    peak = max(peak, value)
                }
                return Bands(mid: voice.reduce(0) { $0 + energy($1) },
                             lower: lower.reduce(0) { $0 + energy($1) } / Double(lower.count),
                             upper: upper.reduce(0) { $0 + energy($1) } / Double(upper.count),
                             ess: ess, essPeak: peak, essBins: sibilant.count)
            }
            let valid = centers.map { $0 >= 0 && $0 < source.frames }
            let cuts = reductions(power, valid: valid, hopTime: hopTime, strength: strength)
            let cropFirst = Int(start - readStart), cropLast = Int(end - readStart)
            var correction: [Double] = []
            var firstActive: Bool?
            var lastActive = false
            var events = 0
            for i in centers.indices {
                let center = centers[i]
                let cut = cuts[i]
                if center >= max(start, firstKept), center < min(end, lastKept) {
                    let active = cut > 0
                    if firstActive == nil { firstActive = active }
                    if active && !lastActive { events += 1 }
                    lastActive = active
                }
                guard cut > 0, center + Int64(size / 2) > start, center - Int64(size / 2) < end else { continue }
                if correction.isEmpty { correction = Array(repeating: 0, count: Int(end - start) * 2) }
                let gain = pow(10, -cut / 20) - 1
                let frame = i * hop
                for channel in 0..<2 {
                    fft.forward(samples, at: frame, channel: channel, taper: taper, into: &a)
                    for j in bins.indices where band[j] > 0 {
                        let change = gain * band[j]
                        a.real[j] *= change
                        a.imaginary[j] *= change
                    }
                    for j in bins.indices where band[j] == 0 {
                        a.real[j] = 0
                        a.imaginary[j] = 0
                    }
                    fft.inverse(a, into: &inverse)
                    let from = max(0, cropFirst - frame), to = min(size, cropLast - frame)
                    for j in from..<to {
                        correction[2 * (frame + j - cropFirst) + channel] += inverse[j] * taper[j] / 1.5
                    }
                }
            }
            let offset = cropFirst * 2
            if !correction.isEmpty {
                for i in correction.indices { samples[offset + i] = Float(Double(samples[offset + i]) + correction[i]) }
            }
            return RenderedBlock(samples: samples[offset..<(cropLast * 2)],
                                 firstActive: firstActive, lastActive: lastActive, events: events)
        }

        let blocks = Int((source.frames + block - 1) / block)
        let workers = min(max(1, maxWorkers), DSPWorkers.maximum)
        // Bound buffered audio, then commit blocks in timeline order for seam-safe accounting.
        for first in stride(from: 0, to: blocks, by: workers) {
            for rendered in try DSPWorkers.map(first..<min(first + workers, blocks), renderBlock) {
                try writer.append(rendered.samples)
                if let firstActive = rendered.firstActive {
                    events += rendered.events - (previous && firstActive ? 1 : 0)
                    previous = rendered.lastActive
                }
            }
        }
        return (try writer.finish(expecting: source.frames), events)
    }

    private struct RenderedBlock: Sendable {
        let samples: ArraySlice<Float>
        let firstActive: Bool?
        let lastActive: Bool
        let events: Int
    }

    private struct Bands {
        let mid: Double, lower: Double, upper: Double, ess: Double, essPeak: Double
        let essBins: Int
    }

    private static func binRange(_ lower: Double, _ upper: Double, in bins: [Double]) -> Range<Int> {
        (bins.firstIndex { $0 >= lower } ?? bins.count)..<(bins.firstIndex { $0 >= upper } ?? bins.count)
    }

    private static func reductions(_ power: [Bands], valid: [Bool], hopTime: Double, strength: RepairStrength) -> [Double] {
        let index = strength.rawValue
        let eventEvidence: Double = [8, 7, 6, 6, 6][index]
        let briefCap = [1.25, 2, 3, 3.75, 4.5][index]
        let sustainedCap = [0.75, 1.25, 2, 2.5, 3][index]
        let briefSlope = [0.30, 0.42, 0.55, 0.67, 0.80][index]
        let sustainedSlope = [0.22, 0.31, 0.40, 0.48, 0.56][index]
        let count = power.count
        guard let firstValid = valid.firstIndex(of: true), let lastValid = valid.lastIndex(of: true) else {
            return Array(repeating: 0, count: count)
        }
        let vicinity = Int(ceil(0.045 / hopTime))
        let nearby = power.indices.map { i in
            let window = max(0, i - vicinity)...min(count - 1, i + vicinity)
            return power[window].map(\.mid).max()!
        }
        let raw = zip(power, nearby).map { 10 * log10(($0.ess + 1e-12) / ($1 + 1e-12)) }
        let ratio = raw.indices.map { raw[min(lastValid, max(firstValid, $0))] }
        let background = rollingMedian(ratio, radius: Int(ceil(0.24 / hopTime)))
        let excess = zip(ratio, background).map { $0 - $1 }
        let midPresent = zip(valid, nearby).map { $0 && $1 >= 1e-6 }
        let matches = power.indices.map { i in
            let p = power[i]
            return midPresent[i] && p.ess >= 1e-5 && ratio[i] >= -15 &&
                p.ess / Double(p.essBins) >= 2.5 * max(p.lower, p.upper) && p.essPeak < 0.23 * p.ess
        }
        var output = Array(repeating: 0.0, count: count)
        for run in trueRuns(zip(matches, excess).map { $0 && $1 >= eventEvidence }) where
            (0.025...0.18).contains(Double(run.count) * hopTime) {
            for i in run { output[i] = min(briefCap, briefSlope * (excess[i] - (eventEvidence - 1))) }
        }

        var sustained = matches
        for gap in trueRuns(matches.map { !$0 }) where gap.lowerBound > 0 && gap.upperBound < count &&
            Double(gap.count) * hopTime <= 0.06 {
            for i in gap { sustained[i] = true }
        }
        let flank = Int(ceil(0.45 / hopTime)), padding = Int(ceil(0.035 / hopTime))
        for run in trueRuns(sustained) {
            let duration = Double(run.count) * hopTime
            guard duration > 0.18, duration <= 2 + 4 * hopTime else { continue }
            let before = max(0, run.lowerBound - padding - flank)..<max(0, run.lowerBound - padding)
            let after = min(count, run.upperBound + padding)..<min(count, run.upperBound + padding + flank)
            let neighboringLeft = before.filter { midPresent[$0] }.map { ratio[$0] }
            let neighboringRight = after.filter { midPresent[$0] }.map { ratio[$0] }
            guard min(neighboringLeft.count, neighboringRight.count) >= (flank + 1) / 2 else { continue }
            let level = max(quantile(neighboringLeft, 0.5), quantile(neighboringRight, 0.5))
            let sustainedExcess = run.map { ratio[$0] - level }.sorted()
            if quantileSorted(sustainedExcess, 0.2) >= eventEvidence {
                let reduction = min(sustainedCap, sustainedSlope * (quantileSorted(sustainedExcess, 0.5) - (eventEvidence - 1)))
                for i in run { output[i] = reduction }
            }
        }
        let radius = Int(ceil(0.015 / hopTime))
        let smooth = hann(2 * radius + 1)
        let total = smooth.reduce(0, +)
        // Overlap–add the positive cuts, leaving untouched samples exactly at unity.
        var smoothed = Array(repeating: 0.0, count: count)
        for i in output.indices where output[i] > 0 {
            for j in smooth.indices where smooth[j] > 0 {
                let target = i + j - radius
                if smoothed.indices.contains(target) { smoothed[target] += output[i] * smooth[j] / total }
            }
        }
        return smoothed
    }

    private static func rollingMedian(_ values: [Double], radius: Int) -> [Double] {
        var window = (-radius...radius).map { values[max(0, min(values.count - 1, $0))] }.sorted()
        var output = [window[radius]]
        for i in 1..<values.count {
            let removed = values[max(0, i - radius - 1)]
            let added = values[min(values.count - 1, i + radius)]
            if removed != added {
                window.remove(at: lowerBound(window, value: removed))
                window.insert(added, at: lowerBound(window, value: added))
            }
            output.append(window[radius])
        }
        return output
    }

    private static func lowerBound(_ values: [Double], value: Double) -> Int {
        var low = 0, high = values.count
        while low < high {
            let mid = (low + high) / 2
            if values[mid] < value { low = mid + 1 } else { high = mid }
        }
        return low
    }
}
