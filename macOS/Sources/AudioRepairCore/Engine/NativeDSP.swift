import Foundation
import os

enum NativeDSP {
    static func render(
        _ dry: PCMSource, kept: Range<Int64>, recipe: Recipe, reference: (PCMSource, Range<Int64>)?,
        directory: URL, progress: (String) throws -> Void,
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
        _ = try measure("Input Scan") { try dry.scan() }
        let rate = dry.format.rate
        var curve: BalanceCurve?
        var balancePeak = 0.0
        if recipe.balance {
            try progress("Analyzing stereo balance")
            curve = try measure("Balance Analysis") {
                try StereoBalance.estimate(dry, reference: reference, strength: recipe.balanceAmount)
            }
            balancePeak = curve?.peak(in: kept) ?? 0
        }
        var audio = dry
        var device: String?
        var bands: [StageResults.Band] = []
        var events = 0
        let order = recipe.processingOrder
        for stage in order {
            switch stage {
            case .restore:
                try progress("Loading repair model")
                let (restored, usedDevice) = try measure("Apollo Restore") { try restore(audio) }
                try checkGrid(restored, against: dry, stage: "Apollo")
                audio = restored
                device = usedDevice
            case .stemBalance:
                guard let adjustment = recipe.activeStemBalance else { throw WorkerError.protocolViolation }
                try progress(adjustment.progressLabel)
                let mixed = try measure("Stem Balance") { try stemBalance(dry, audio, adjustment) }
                try checkGrid(mixed, against: dry, stage: "Stem Balance")
                audio = mixed
            case .balance:
                guard let curve, balancePeak > 0 else { continue }
                try progress("Applying stereo balance")
                audio = try measure("Balance Render") {
                    try transform(audio, to: directory.appending(path: "balanced.pcm")) {
                        curve.apply(to: &$1, at: $0)
                    }
                }
            case .autoEQ:
                try progress("Analyzing tonal balance")
                bands = try measure("EQ Analysis") { try Equalizer.analyze(audio, in: kept, strength: recipe.autoEQAmount) }
                if !bands.isEmpty {
                    try progress("Applying parametric EQ")
                    var filters = bands.map { PeakingFilter($0, rate: rate) }
                    audio = try measure("EQ Render") {
                        try transform(audio, to: directory.appending(path: "equalized.pcm")) { _, buffer in
                            PeakingFilter.apply(&filters, to: &buffer)
                        }
                    }
                }
                try progress("Checking for sibilance")
                let path = directory.appending(path: "deessed.pcm")
                let rendered = try measure("De-ess") {
                    try Deesser.render(audio, kept: kept, to: path, strength: recipe.autoEQAmount)
                }
                if let (result, count) = rendered {
                    events = count
                    if count > 0 { audio = result }
                }
            }
        }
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
