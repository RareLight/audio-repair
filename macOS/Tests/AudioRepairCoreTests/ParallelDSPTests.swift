import Foundation
import Testing
@testable import AudioRepairCore

struct ParallelDSPTests {
    @Test func parallelBalanceAndDeessingPreserveSerialResults() throws {
        let directory = try makeScratch(in: FileManager.default.temporaryDirectory, prefix: "AudioRepair-Test-")
        defer { try? FileManager.default.removeItem(at: directory) }
        let rate = 48_000
        let frameCount = rate * 17 + 733
        let writer = try PCMWriter(directory.appending(path: "source.pcm"), format: PCMFormat(rate: rate))
        let trebleBins = (0..<21).map { 5_180 + 171 * $0 }
        var seed: UInt32 = 8
        for second in 0...17 {
            var samples: [Float] = []
            for frame in second * rate..<min((second + 1) * rate, frameCount) {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                let phase = 2 * Double.pi * Double(frame) / Double(rate)
                let noise = 0.004 * (2 * Double(seed) / Double(UInt32.max) - 1)
                let voice = 0.11 * sin(210 * phase) + 0.045 * sin(630 * phase)
                    + 0.024 * (sin(315 * phase) + sin(1_470 * phase) + sin(2_670 * phase))
                let fromStart = frame - (8 * rate - 2_400)
                let untilEnd = 8 * rate + 4_320 - frame
                let fade = min(fromStart, untilEnd, 200)
                let treble = fade > 0 ? trebleBins.enumerated().reduce(0.0) {
                    $0 + sin(Double($1.element) * phase + Double($1.offset * $1.offset))
                } * 0.028 * Double(fade) / 200 : 0
                let audio = Float(voice + noise + treble)
                samples.append(audio * 1.3)
                samples.append(audio)
            }
            try writer.append(samples)
        }
        let source = try writer.finish(expecting: Int64(frameCount))
        let reference = (source, 117..<source.frames - 37)
        let serialBalance = try StereoBalance.estimate(source, reference: reference, maxWorkers: 1)
        let parallelBalance = try StereoBalance.estimate(source, reference: reference, maxWorkers: 4)
        #expect(serialBalance.referenceUsed)
        #expect(serialBalance.fixed > 2)
        #expect(parallelBalance.referenceUsed == serialBalance.referenceUsed)
        #expect(parallelBalance.available == serialBalance.available)
        #expect(parallelBalance.centers == serialBalance.centers)
        #expect(parallelBalance.correction == serialBalance.correction)
        #expect(parallelBalance.fixed == serialBalance.fixed)

        // The kept passage crosses an eight-second block seam and excludes the first and last blocks.
        let kept = Int64(8 * rate - 3_840)..<Int64(8 * rate + 5_760)
        let serialURL = directory.appending(path: "serial.pcm")
        let parallelURL = directory.appending(path: "parallel.pcm")
        let serial = try #require(try Deesser.render(source, kept: kept, to: serialURL, maxWorkers: 1))
        let parallel = try #require(try Deesser.render(source, kept: kept, to: parallelURL, maxWorkers: 4))
        #expect(serial.1 == 1)
        #expect(parallel.1 == serial.1)
        #expect(try Data(contentsOf: parallelURL, options: .mappedIfSafe) == Data(contentsOf: serialURL, options: .mappedIfSafe))
    }
}
