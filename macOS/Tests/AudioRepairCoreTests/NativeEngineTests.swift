import Foundation
import Testing
@testable import AudioRepairCore

struct NativeEngineTests {
    @Test func fftHasCorrectScalingAndPackedEndBins() {
        let n = 64
        let fft = RealFFT(size: n)
        let input = (0..<n).flatMap { i -> [Float] in
            [Float(2 + (i.isMultiple(of: 2) ? 0.5 : -0.5) + sin(2 * Double.pi * 5 * Double(i) / Double(n))), 0]
        }
        var spectrum = Spectrum(size: n)
        fft.forward(input, at: 0, channel: 0, taper: Array(repeating: 1, count: n), into: &spectrum)
        #expect(abs(spectrum.real[0] - 128) < 0.00001)
        #expect(abs(spectrum.real[n / 2] - 32) < 0.00001)
        #expect(abs(spectrum.imaginary[5] + 32) < 0.00001)
        var output = Array(repeating: 0.0, count: n)
        fft.inverse(spectrum, into: &output)
        #expect(zip(output, stride(from: 0, to: input.count, by: 2)).allSatisfy { abs($0 - Double(input[$1])) < 1e-12 })
    }

    @Test func spectrogramPowerMatchesScalarFFTForBothChannels() {
        let size = 2_048
        let offset = 7
        let taper = hann(size, periodic: true)
        let input: [Float] = (0..<(offset + size)).flatMap { frame -> [Float] in
            let phase = 2 * Double.pi * Double(frame) / Double(size)
            return [Float(0.25 + 0.6 * sin(17 * phase)),
                    Float(0.1 + 0.4 * cos(57 * phase) + (frame.isMultiple(of: 2) ? 0.3 : -0.3))]
        }
        let fft = RealFFT(size: size)
        var scalar = Spectrum(size: size)
        var bins = [Float](repeating: 0, count: size / 2 + 1)
        var scratch = [Double](repeating: 0, count: bins.count)
        for channel in 0..<2 {
            fft.forward(input, at: offset, channel: channel, taper: taper, into: &scalar)
            input.withUnsafeBufferPointer { samples in
                taper.withUnsafeBufferPointer { window in
                    fft.forwardStereoPower(samples.baseAddress! + 2 * offset + channel,
                                           taper: window.baseAddress!, into: &bins, scratch: &scratch)
                }
            }
            #expect(bins == bins.indices.map { Float(scalar[power: $0]) })
        }
    }

    @Test func rawFrameOffsetsBeyondFourGiBAndEarlyEOF() throws {
        let directory = try makeScratch(in: FileManager.default.temporaryDirectory, prefix: "AudioRepair-Test-")
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "offset.pcm")
        try Data().write(to: path)
        let file = try FileHandle(forWritingTo: path)
        defer { try? file.close() }
        let offset: Int64 = 536_870_913
        try file.seek(toOffset: UInt64(offset * 8))
        try file.write(contentsOf: [Float(0.75), Float(-0.25)].withUnsafeBytes { Data($0) })
        let source = try PCMSource(path, format: PCMFormat(rate: 96_000))
        #expect(source.frames == offset + 1)
        #expect(try source.read(offset..<(offset + 1)) == [0.75, -0.25])
        try file.truncate(atOffset: UInt64(offset * 8))
        #expect(throws: WorkerError.self) { _ = try source.read(offset..<(offset + 1)) }
    }

    @Test func mediaRecordsCanSpanChunksButRequireTerminatedLines() throws {
        let directory = try makeScratch(in: FileManager.default.temporaryDirectory, prefix: "AudioRepair-Test-")
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "records")
        let long = String(repeating: "a", count: 32_772)
        try Data((long + "\nsecond\nunfinished").utf8).write(to: path)
        let file = try FileHandle(forReadingFrom: path)
        defer { try? file.close() }
        var observed: [String] = []
        #expect(throws: WorkerError.self) {
            _ = try MediaTool.lines(file) {
                observed.append($0)
                return true
            }
        }
        #expect(observed == [long, "second"])
        try file.seek(toOffset: 0)
        #expect(try !MediaTool.lines(file) { $0 != long })
    }

    @Test func checkedTimeUsesCeilingAndRejectsOverflow() throws {
        #expect(try MediaTiming.ceil(.init(frame: -3, rate: 2), at: 1) == -1)
        #expect(try MediaTiming.ceil(.init(frame: 3, rate: 2), at: 1) == 2)
        #expect(try MediaTiming.add(.init(frame: 1, rate: 48_000), .init(frame: 1, rate: 96_000))
            == MediaTime(frame: 1, rate: 32_000))
        #expect(throws: WorkerError.self) {
            _ = try MediaTiming.scale(.init(frame: Int64.max, rate: 1), by: 2)
        }
    }

    @Test(arguments: [442, 264_600, 264_601, 485_100, 485_101, 731_279])
    func apolloIdentityOutputPreservesGridAcrossSeams(_ frames: Int) throws {
        let directory = try makeScratch(in: FileManager.default.temporaryDirectory, prefix: "AudioRepair-Test-")
        defer { try? FileManager.default.removeItem(at: directory) }
        let schedule = try ApolloSchedule(frames: Int64(frames))
        var index: Int64 = 0
        func sample(_ frame: Int64) -> Float { Float(frame % 983) / 1000 - 0.5 }
        let actual = try schedule.merge(format: PCMFormat(rate: 44_100), output: directory.appending(path: "identity.pcm")) { chunkIndex, chunk in
            #expect(chunkIndex == index)
            #expect(chunk.start + chunk.leading == ApolloSchedule.hop * chunkIndex)
            index += 1
            return (0..<chunk.kept).flatMap { local -> [Float] in
                let value = sample(chunk.start + chunk.leading + local)
                return [value, -value]
            }
        }
        #expect(actual.frames == frames)
        #expect(index == schedule.count)
        try actual.forBlocks(in: 0..<actual.frames) { range, values in
            #expect(range.enumerated().allSatisfy {
                let expected = sample($0.element)
                return abs(values[2 * $0.offset] - expected) < 1e-7 && abs(values[2 * $0.offset + 1] + expected) < 1e-7
            })
        }
    }

    @Test(arguments: 0..<16)
    func recipesSelectOnlyRequestedStages(_ flags: Int) throws {
        let directory = try makeScratch(in: FileManager.default.temporaryDirectory, prefix: "AudioRepair-Test-")
        defer { try? FileManager.default.removeItem(at: directory) }
        var mix = StemBalanceAdjustment(stem: .vocals)
        mix[.bass] = 2
        let adjustment = flags & 8 != 0 ? mix : nil
        let recipe = Recipe(restore: flags & 1 != 0, autoEQ: flags & 2 != 0, balance: flags & 4 != 0,
                            stemBalance: adjustment)
        let format = try PCMFormat(rate: recipe.restore ? 44_100 : 22_050)
        let source = try PCMWriter(directory.appending(path: "dry.pcm"), format: format)
        try source.append(Array(repeating: Float(0), count: 882 * 2))
        let pcm = try source.finish(expecting: 882)
        var progress: [String] = []
        var models: [RepairStage] = []
        let (_, stages) = try NativeDSP.render(pcm, kept: 0..<pcm.frames, recipe: recipe, reference: nil,
                                               directory: directory, progress: { progress.append($0) },
                                               stemBalance: { source, base, selected in
            models.append(.stemBalance)
            #expect(selected == adjustment)
            #expect(source.url == pcm.url)
            let expectedBase = recipe.restore ? directory.appending(path: "restored.pcm").path : pcm.url.path
            #expect(base.url.path == expectedBase)
            return base
        }) {
            models.append(.restore)
            let output = try PCMWriter(directory.appending(path: "restored.pcm"), format: $0.format)
            try output.append($0.read(0..<$0.frames))
            return (try output.finish(expecting: $0.frames), "identity")
        }
        let expectedOrder = [(1, RepairStage.restore), (8, .stemBalance), (4, .balance), (2, .autoEQ)].compactMap {
            flags & $0.0 != 0 ? $0.1 : nil
        }
        let expectedAnalysis = [(4, "Analyzing stereo balance"), (1, "Loading repair model"),
                                (8, "Separating stems"), (2, "Analyzing tonal balance"),
                                (2, "Checking for sibilance")].compactMap { flags & $0.0 != 0 ? $0.1 : nil }
        #expect(recipe.isEnabled == (flags != 0))
        #expect(stages.processingOrder == expectedOrder)
        #expect(models == expectedOrder.filter { $0 == .restore || $0 == .stemBalance })
        #expect(progress == expectedAnalysis)
        #expect(stages.stemBalance == adjustment)
        #expect(stages.restore == (recipe.restore ? "applied" : "off"))
        #expect(stages.autoEQ == (recipe.autoEQ ? "unchanged" : "off"))
        #expect(stages.balance == (recipe.balance ? "unavailable" : "off"))
        let expected = recipe.autoEQ ? (recipe.restore ? "unchanged" : "unavailable") : "off"
        #expect(stages.deessing == expected)
    }

    @Test(arguments: [Int64(2_205), DemucsSchedule.kept, DemucsSchedule.kept + 1,
                      DemucsSchedule.kept + DemucsSchedule.hop, DemucsSchedule.kept + 3 * DemucsSchedule.hop + 107])
    func demucsWindowsKeepTheModelGridAndCoverTheTail(_ frames: Int64) {
        let schedule = DemucsSchedule(frames: frames)
        var end: Int64 = 0
        for index in 0..<schedule.count {
            let window = schedule[index]
            #expect(window.kept.lowerBound == (index == 0 ? 0 : end - DemucsSchedule.overlap))
            #expect(window.input.lowerBound <= window.kept.lowerBound)
            #expect(window.input.upperBound >= window.kept.upperBound)
            #expect(window.input.upperBound <= frames)
            #expect(window.input.lowerBound.isMultiple(of: DemucsSchedule.overlap))
            #expect(window.input.count <= DemucsSchedule.kept + 2 * DemucsSchedule.context)
            end = window.kept.upperBound
        }
        #expect(end == frames)
    }

    @Test func pcmRejectsNonfiniteSamples() throws {
        let directory = try makeScratch(in: FileManager.default.temporaryDirectory, prefix: "AudioRepair-Test-")
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try PCMWriter(directory.appending(path: "bad.pcm"), format: PCMFormat(rate: 48_000))
        try writer.append([0, .infinity])
        let source = try writer.finish(expecting: 1)
        #expect(throws: WorkerError.self) { _ = try source.scan() }
    }
}
