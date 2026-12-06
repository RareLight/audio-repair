import Accelerate
import CoreML

/// Bluestein's algorithm uses a power-of-two convolution without changing Apollo's FFT length.
final class ApolloWaveform {
    private static let size = ApolloSpectrum.windowSize
    private static let convolutionSize = 2048
    private static let exponent: vDSP_Length = 11

    private let setup: FFTSetupD
    private let window: [Double]
    private let chirpReal: [Double]
    private let chirpImaginary: [Double]
    private let kernelReal: [Double]
    private let kernelImaginary: [Double]
    private var real = [Double](repeating: 0, count: convolutionSize)
    private var imaginary = [Double](repeating: 0, count: convolutionSize)

    init(window: [Float]) throws {
        guard let setup = vDSP_create_fftsetupD(Self.exponent, FFTRadix(kFFTRadix2)) else {
            throw WorkerError.failed("Could not allocate the Apollo inverse FFT.")
        }
        self.setup = setup
        self.window = window.map(Double.init)
        let phase = (0..<Self.size).map { Double.pi * Double($0 * $0 % (2 * Self.size)) / Double(Self.size) }
        chirpReal = phase.map(cos)
        chirpImaginary = phase.map { -sin($0) }
        var kernelRe = real
        var kernelIm = imaginary
        for i in 0..<Self.size {
            kernelRe[i] = chirpReal[i]
            kernelIm[i] = -chirpImaginary[i]
            if i != 0 {
                kernelRe[Self.convolutionSize - i] = kernelRe[i]
                kernelIm[Self.convolutionSize - i] = kernelIm[i]
            }
        }
        Self.fft(&kernelRe, &kernelIm, setup: setup, direction: FFT_FORWARD)
        kernelReal = kernelRe
        kernelImaginary = kernelIm
    }

    deinit { vDSP_destroy_fftsetupD(setup) }

    func render(_ spectrum: MLMultiArray, frames: Int, keeping range: Range<Int>) throws -> [Float] {
        let hop = ApolloSpectrum.hop
        let bins = ApolloSpectrum.bins
        let padded = (frames - 1) * hop + Self.size
        let strides = spectrum.strides.map(\.intValue)
        var output = [Float](repeating: 0, count: range.count * 2)
        return try spectrum.withUnsafeBufferPointer(ofType: Float.self) { data in
            for channel in 0..<2 {
                var sum = [Double](repeating: 0, count: padded)
                var normalization = sum
                var re = [Double](repeating: 0, count: Self.size)
                var im = re
                let channelOffset = channel * strides[0]
                for frame in 0..<frames {
                    let frameOffset = channelOffset + frame * strides[3]
                    for bin in 0..<bins {
                        let at = frameOffset + bin * strides[2]
                        re[bin] = Double(data[at])
                        im[bin] = bin == 0 || bin == hop ? 0 : Double(data[at + strides[1]])
                        if bin > 0 && bin < hop {
                            re[Self.size - bin] = re[bin]
                            im[Self.size - bin] = -im[bin]
                        }
                    }
                    inverse(real: re, imaginary: im)
                    let start = frame * hop
                    for tap in 0..<Self.size {
                        sum[start + tap] += real[tap] * window[tap]
                        normalization[start + tap] += window[tap] * window[tap]
                    }
                }
                for (index, sample) in range.enumerated() {
                    let at = sample + hop
                    let value = Float(sum[at] / normalization[at])
                    guard value.isFinite else { throw WorkerError.failed("Apollo returned a nonfinite audio sample.") }
                    output[2 * index + channel] = value
                }
            }
            return output
        }
    }

    private func inverse(real inputReal: [Double], imaginary inputImaginary: [Double]) {
        for i in 0..<Self.size {
            // Conjugating the input turns the forward transform into a scaled inverse.
            real[i] = inputReal[i] * chirpReal[i] + inputImaginary[i] * chirpImaginary[i]
            imaginary[i] = inputReal[i] * chirpImaginary[i] - inputImaginary[i] * chirpReal[i]
        }
        for i in Self.size..<Self.convolutionSize {
            real[i] = 0
            imaginary[i] = 0
        }
        Self.fft(&real, &imaginary, setup: setup, direction: FFT_FORWARD)
        for i in 0..<Self.convolutionSize {
            let productRe = real[i] * kernelReal[i] - imaginary[i] * kernelImaginary[i]
            imaginary[i] = real[i] * kernelImaginary[i] + imaginary[i] * kernelReal[i]
            real[i] = productRe
        }
        Self.fft(&real, &imaginary, setup: setup, direction: FFT_INVERSE)
        let scale = 1 / Double(Self.convolutionSize * Self.size)
        for i in 0..<Self.size {
            real[i] = (real[i] * chirpReal[i] - imaginary[i] * chirpImaginary[i]) * scale
        }
    }

    private static func fft(_ real: inout [Double], _ imaginary: inout [Double], setup: FFTSetupD, direction: Int) {
        real.withUnsafeMutableBufferPointer { re in
            imaginary.withUnsafeMutableBufferPointer { im in
                var data = DSPDoubleSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                vDSP_fft_zipD(setup, &data, 1, exponent, FFTDirection(direction))
            }
        }
    }
}
