import Foundation
import os

enum NativeDSP {
    static func render(
        _ dry: PCMSource, kept: Range<Int64>, recipe: Recipe, reference: (PCMSource, Range<Int64>)?,
        directory: URL, progress: (String) throws -> Void,
        cache: PreviewCache? = nil, restoreIdentity: String = "", stemIdentity: String = "",
        checkpoint: () throws -> Void = {},
        stemBalance: (PCMSource, PCMSource, StemBalanceAdjustment) throws -> PCMSource = { _, _, _ in
            throw WorkerError.protocolViolation
        },
        restore: (PCMSource) throws -> (PCMSource, String)
    ) throws -> (PCMSource, StageResults) {
        let signpost = OSSignposter(subsystem: "AudioRepair", category: "DSP")
        func measure<T>(_ name: StaticString, _ perform: () throws -> T) rethrows -> T {
            let interval = signpost.beginInterval(name)
            defer { signpost.endInterval(name, interval) }
            return try perform()
        }
        func cachedAudio<Value: Codable>(
            _ key: [String], retain: (Value) -> Bool = { _ in true }, produce: () throws -> (PCMSource, Value)
        ) throws -> (PCMSource, Value) {
            guard let cache else { return try produce() }
            return try cache.audio(key, Value.self, retain: retain, produce: produce)
        }
        func analysis<Value: Codable>(_ key: [String], produce: () throws -> Value) throws -> Value {
            guard let cache else { return try produce() }
            return try cache.analysis(key, produce: produce)
        }
        if cache == nil { _ = try measure("Input Scan") { try dry.scan() } }
        let rate = dry.format.rate
        let keptKey = "\(kept.lowerBound):\(kept.upperBound)"
        var curve: BalanceCurve?
        var balancePeak = 0.0
        var balanceKey: [String] = []
        if recipe.balance {
            let strength = recipe.balanceAmount
            let dryMeasurements = try analysis(["balance measurements", dry.url.path]) {
                try progress("Analyzing stereo balance")
                return try measure("Balance Analysis") { try StereoBalance.measurements(dry, bounds: 0..<dry.frames) }
            }
            let referenceMeasurements = try reference.map { source, bounds in
                try analysis(["balance reference", source.url.path, "\(bounds.lowerBound):\(bounds.upperBound)"]) {
                    try progress("Analyzing balance reference")
                    return try StereoBalance.measurements(source, bounds: bounds)
                }
            }
            curve = StereoBalance.curve(dryMeasurements, frames: dry.frames, reference: referenceMeasurements,
                                        strength: strength)
            balancePeak = curve?.peak(in: kept) ?? 0
            let referenceKey = reference.map { ["\($0.1.lowerBound):\($0.1.upperBound)", $0.0.url.path] } ?? []
            balanceKey = [dry.url.path, String(strength.rawValue)] + referenceKey
        }
        var audio = dry
        var device: String?
        var bands: [StageResults.Band] = []
        var events = 0
        let order = recipe.processingOrder
        for stage in order {
            try checkpoint()
            switch stage {
            case .restore:
                let (restored, usedDevice) = try cachedAudio(["restore", audio.url.path, restoreIdentity]) {
                    try progress("Loading repair model")
                    let result = try measure("Apollo Restore") { try restore(audio) }
                    try checkGrid(result.0, against: dry, stage: "Apollo")
                    return result
                }
                audio = restored
                device = usedDevice
            case .stemBalance:
                guard let adjustment = recipe.activeStemBalance else { throw WorkerError.protocolViolation }
                let gains = StemBalanceAdjustment.Stem.allCases.map { String(adjustment[$0]) }
                let (mixed, _) = try cachedAudio(["stem mix", dry.url.path, audio.url.path, stemIdentity] + gains) {
                    if cache == nil { try progress(adjustment.progressLabel) }
                    let mixed = try measure("Stem Balance") { try stemBalance(dry, audio, adjustment) }
                    try checkGrid(mixed, against: dry, stage: "Stem Balance")
                    return (mixed, true)
                }
                audio = mixed
            case .balance:
                guard let curve, balancePeak > 0 else { continue }
                let (balanced, _) = try cachedAudio(["balance", audio.url.path] + balanceKey) {
                    try progress("Applying stereo balance")
                    let result = try measure("Balance Render") {
                        try transform(audio, to: directory.appending(path: "balanced.pcm")) {
                            curve.apply(to: &$1, at: $0)
                        }
                    }
                    return (result, true)
                }
                audio = balanced
            case .autoEQ:
                let strength = recipe.autoEQAmount
                let evidence = try analysis(["tonal measurements", audio.url.path, keptKey]) {
                    try progress("Analyzing tonal balance")
                    return try measure("EQ Analysis") { try Equalizer.measurements(audio, in: kept) }
                }
                bands = Equalizer.bands(evidence, strength: strength)
                if !bands.isEmpty {
                    let bandKey = cache == nil ? "" : try PreviewCache.key(bands)
                    let (equalized, _) = try cachedAudio(["equalize", audio.url.path, bandKey]) {
                        try progress("Applying parametric EQ")
                        var filters = bands.map { PeakingFilter($0, rate: rate) }
                        let result = try measure("EQ Render") {
                            try transform(audio, to: directory.appending(path: "equalized.pcm")) { _, buffer in
                                PeakingFilter.apply(&filters, to: &buffer)
                            }
                        }
                        return (result, true)
                    }
                    audio = equalized
                }
                let deessKey = ["de-ess", audio.url.path, keptKey, String(strength.rawValue)]
                if cache?.read(deessKey + ["unchanged"], as: Bool.self) != nil { continue }
                let (deessed, count) = try cachedAudio(deessKey, retain: { $0 > 0 }) {
                    try progress("Checking for sibilance")
                    let path = directory.appending(path: "deessed.pcm")
                    let rendered = try measure("De-ess") {
                        try Deesser.render(audio, kept: kept, to: path, strength: strength)
                    }
                    guard let (result, count) = rendered, count > 0 else { return (audio, 0) }
                    return (result, count)
                }
                if count > 0 { audio = deessed }
                else { _ = cache?.write(deessKey + ["unchanged"], value: true) }
                events = count
            }
        }
        try checkpoint()
        let balanceResult = recipe.balance
            ? (curve?.available == true ? (balancePeak > 0 ? "applied" : "unchanged") : "unavailable")
            : "off"
        let eqResult = recipe.autoEQ ? (bands.isEmpty ? "unchanged" : "applied") : "off"
        let deessingResult = recipe.autoEQ ? (rate < 24_000 ? "unavailable" : (events > 0 ? "applied" : "unchanged")) : "off"
        let stages = StageResults(restore: recipe.restore ? "applied" : "off", device: device, autoEQ: eqResult,
                                  bands: bands, deessing: deessingResult, deessEvents: events, balance: balanceResult,
                                  balancePeakDB: balancePeak, balanceReferenceUsed: curve?.referenceUsed ?? false,
                                  stemBalance: recipe.activeStemBalance, processingOrder: order)
        return (audio, stages)
    }

    private static func checkGrid(_ result: PCMSource, against source: PCMSource, stage: String) throws {
        guard result.format == source.format, result.frames == source.frames else {
            throw WorkerError.failed("\(stage) changed the PCM format or frame count.")
        }
        _ = try result.scan()
    }

    private static func transform(
        _ source: PCMSource, to target: URL, _ apply: (Int64, inout [Float]) -> Void
    ) throws -> PCMSource {
        let writer = try PCMWriter(target, format: source.format)
        try source.forBlocks(in: 0..<source.frames) { range, input in
            var samples = input
            apply(range.lowerBound, &samples)
            try writer.append(samples)
        }
        return try writer.finish(expecting: source.frames)
    }
}
