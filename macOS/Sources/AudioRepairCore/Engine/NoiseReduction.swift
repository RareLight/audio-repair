import Foundation

enum NoiseReduction {
    static let profileDuration = 3.0

    static func validateProfile(_ interval: Passage) throws {
        guard (0.6...profileDuration).contains(interval.duration.seconds) else {
            throw WorkerError.failed("Choose a noise-only passage between 0.6 and 3 seconds.")
        }
    }

    static func validateProfile(_ part: DecodedPassage, interval: Passage, rate: Int) throws {
        let expected = try MediaTiming.ceil(interval.duration, at: rate)
        guard (Int64(part.kept.count) - expected).magnitude <= 1 else {
            throw WorkerError.failed("The noise profile is not fully contained in the audio track.")
        }
    }

    static func render(
        _ source: PCMSource, amount: Int, profile: (PCMSource, Range<Int64>)?, tools: MediaTool
    ) throws -> PCMSource {
        let rate = source.format.rate
        // afftdn advances by floor(rate / 80) and delays the output by two advances.
        let hop = Int64(rate / 80)
        guard hop > 0, Recipe.noiseReductionRange.contains(amount) else {
            throw WorkerError.failed("Noise Reduction requires a supported amount and sample rate.")
        }
        let delay = 2 * hop
        var args = MediaTool.ffmpeg + rawInput(source)
        var graph = "[0:a]"
        var prefix: Int64 = 0
        var floorDB = -55
        var capture = ""
        if let (reference, frames) = profile {
            guard reference.format == source.format else { throw WorkerError.protocolViolation }
            prefix = Int64(frames.count) / hop * hop
            guard prefix >= Int64(rate) / 2 else {
                throw WorkerError.failed("Choose at least half a second of noise for the noise profile.")
            }
            args += rawInput(reference)
            graph = "[1:a]atrim=start_sample=\(frames.lowerBound):end_sample=\(frames.lowerBound + prefix),"
                + "asetpts=N/SR/TB[profile];[profile][0:a]concat=n=2:v=0:a=1,"
            var leftPower = 0.0
            var rightPower = 0.0
            try reference.forBlocks(in: frames.lowerBound..<(frames.lowerBound + prefix)) { _, samples in
                for index in stride(from: 0, to: samples.count, by: 2) {
                    let left = Double(samples[index])
                    let right = Double(samples[index + 1])
                    leftPower += left * left
                    rightPower += right * right
                }
            }
            // The sampled FFmpeg profile describes the spectral shape. Set its overall
            // floor from the quieter channel and cap it to avoid aggressive attenuation.
            let power = min(leftPower, rightPower) / Double(prefix)
            floorDB = Int(min(-48, max(-80, 10 * log10(max(1e-8, power)))).rounded())
            // FFmpeg includes the frame at the stop command. Stop on the last profile hop.
            let stop = Double(prefix - hop - hop / 2) / Double(rate)
            capture = "asetnsamples=n=\(hop):p=0,asendcmd=c='0 afftdn sn start;\(stop) afftdn sn stop',"
        }
        let start = prefix + delay
        graph += "asetpts=N/SR/TB,apad=pad_len=\(delay + hop),\(capture)"
            + "afftdn=nr=\(amount):nf=\(floorDB):gs=6:nl=average,"
            + "atrim=start_sample=\(start):end_sample=\(start + source.frames),asetpts=N/SR/TB[out]"
        let target = tools.directory.appending(path: "denoised.pcm")
        _ = try tools.run("ffmpeg", args + ["-filter_complex", graph, "-map", "[out]", "-c:a", "pcm_f32le", "-f", "f32le", target.path])
        return try PCMSource(target, format: source.format)
    }
}
