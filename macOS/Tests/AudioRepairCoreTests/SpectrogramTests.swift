import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import AudioRepairCore

struct SpectrogramTests {
    @Test func bassNotesRemainDistinctWhenInputArrivesInChunks() throws {
        let directory = try makeScratch(in: FileManager.default.temporaryDirectory, prefix: "AudioRepair-Test-")
        defer { try? FileManager.default.removeItem(at: directory) }
        let rate = 48_000
        let frames = 24_000
        let samples = (0..<frames).flatMap { frame -> [Float] in
            let time = Double(frame) / Double(rate)
            let value = Float(0.15 * sin(2 * .pi * 93.75 * time) + 0.15 * sin(2 * .pi * 117.1875 * time))
            return [value, value]
        }
        let wholeURL = directory.appending(path: "whole.png")
        let chunkedURL = directory.appending(path: "chunked.png")
        var whole = AudioVisualization(mode: .spectrogram, rate: rate, frames: Int64(frames))
        var chunked = AudioVisualization(mode: .spectrogram, rate: rate, frames: Int64(frames))
        whole.include(samples)
        for start in stride(from: 0, to: samples.count, by: 3_014) {
            chunked.include(Array(samples[start..<min(start + 3_014, samples.count)]))
        }
        try whole.writePNG(to: wholeURL)
        try chunked.writePNG(to: chunkedURL)
        #expect(try Data(contentsOf: wholeURL) == Data(contentsOf: chunkedURL))

        let source = try #require(CGImageSourceCreateWithURL(chunkedURL as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let strip = try #require(image.cropping(to: CGRect(x: image.width / 2, y: 0, width: 1, height: image.height)))
        let color = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let bitmap = try #require(CGContext(data: nil, width: 1, height: image.height, bitsPerComponent: 8,
                                            bytesPerRow: 4, space: color,
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        bitmap.draw(strip, in: CGRect(x: 0, y: 0, width: 1, height: image.height))
        let pixels = try #require(bitmap.data).assumingMemoryBound(to: UInt8.self)
        func red(at frequency: Double) -> Int {
            let row = Int((log(frequency / 40) / log(500) * Double(image.height - 1)).rounded())
            return Int(pixels[(image.height - 1 - row) * 4])
        }
        let trough = red(at: 105.46875)
        #expect(red(at: 93.75) > trough + 20)
        #expect(red(at: 117.1875) > trough + 20)
    }
}
