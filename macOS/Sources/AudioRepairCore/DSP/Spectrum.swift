import Accelerate
import Foundation

struct Spectrum {
    var real: [Double]
    var imaginary: [Double]

    init(size: Int) {
        real = [Double](repeating: 0, count: size / 2 + 1)
        imaginary = real
    }

    subscript(power bin: Int) -> Double { real[bin] * real[bin] + imaginary[bin] * imaginary[bin] }
}

final class RealFFT {
    let size: Int
    private let exponent: vDSP_Length
    private let setup: FFTSetupD
    private var packedReal: [Double]
    private var packedImaginary: [Double]

    init(size: Int) {
        precondition(size >= 4 && size.nonzeroBitCount == 1)
        self.size = size
        exponent = vDSP_Length(size.trailingZeroBitCount)
        setup = vDSP_create_fftsetupD(exponent, FFTRadix(kFFTRadix2))!
        packedReal = [Double](repeating: 0, count: size / 2)
        packedImaginary = packedReal
    }

    deinit { vDSP_destroy_fftsetupD(setup) }

    func forward(_ samples: [Float], at frame: Int, channel: Int, taper: [Double], into spectrum: inout Spectrum) {
        let half = size / 2
        for i in 0..<half {
            let n = i * 2
            let index = (frame + n) * 2 + channel
            packedReal[i] = Double(samples[index]) * taper[n]
            packedImaginary[i] = Double(samples[index + 2]) * taper[n + 1]
        }
        transform(Int32(FFT_FORWARD))
        spectrum.real[0] = packedReal[0] * 0.5
        spectrum.imaginary[0] = 0
        for i in 1..<half {
            spectrum.real[i] = packedReal[i] * 0.5
            spectrum.imaginary[i] = packedImaginary[i] * 0.5
        }
        spectrum.real[half] = packedImaginary[0] * 0.5
        spectrum.imaginary[half] = 0
    }

    /// Reads one channel of a full interleaved stereo window and writes the DC through Nyquist powers.
    func forwardStereoPower(_ input: UnsafePointer<Float>, taper: UnsafePointer<Double>,
                            into power: UnsafeMutablePointer<Float>, scratch: UnsafeMutablePointer<Double>) {
        let half = size / 2
        let count = vDSP_Length(half)
        packedReal.withUnsafeMutableBufferPointer { real in
            packedImaginary.withUnsafeMutableBufferPointer { imaginary in
                let re = real.baseAddress!
                let im = imaginary.baseAddress!
                // Each packed component reads every other frame of the selected stereo channel.
                vDSP_vspdp(input, 4, re, 1, count)
                vDSP_vspdp(input + 2, 4, im, 1, count)
                vDSP_vmulD(re, 1, taper, 2, re, 1, count)
                vDSP_vmulD(im, 1, taper + 1, 2, im, 1, count)
                var packed = DSPDoubleSplitComplex(realp: re, imagp: im)
                vDSP_fft_zripD(setup, &packed, 1, exponent, FFTDirection(FFT_FORWARD))

                let dc = re[0] * 0.5
                let nyquist = im[0] * 0.5
                scratch[0] = dc * dc
                scratch[half] = nyquist * nyquist
                var bin = 1
                while bin < half {
                    let real = re[bin] * 0.5
                    let imaginary = im[bin] * 0.5
                    scratch[bin] = real * real + imaginary * imaginary
                    bin += 1
                }
                vDSP_vdpsp(scratch, 1, power, 1, vDSP_Length(half + 1))
            }
        }
    }

    func inverse(_ spectrum: Spectrum, into samples: inout [Double]) {
        let half = size / 2
        packedReal[0] = spectrum.real[0]
        packedImaginary[0] = spectrum.real[half]
        for i in 1..<half {
            packedReal[i] = spectrum.real[i]
            packedImaginary[i] = spectrum.imaginary[i]
        }
        transform(Int32(FFT_INVERSE))
        let scale = 1 / Double(size)
        for i in 0..<half {
            samples[i * 2] = packedReal[i] * scale
            samples[i * 2 + 1] = packedImaginary[i] * scale
        }
    }

    private func transform(_ direction: Int32) {
        packedReal.withUnsafeMutableBufferPointer { real in
            packedImaginary.withUnsafeMutableBufferPointer { imaginary in
                var packed = DSPDoubleSplitComplex(realp: real.baseAddress!, imagp: imaginary.baseAddress!)
                vDSP_fft_zripD(setup, &packed, 1, exponent, FFTDirection(direction))
            }
        }
    }
}

func hann(_ size: Int, periodic: Bool = false) -> [Double] {
    if size == 1 { return [1] }
    let denominator = Double(periodic ? size : size - 1)
    return (0..<size).map { 0.5 - 0.5 * cos(2 * .pi * Double($0) / denominator) }
}

func fftSize(rate: Int, seconds: Double) -> Int {
    1 << max(2, Int(log2(Double(rate) * seconds).rounded(.toNearestOrEven)))
}

func quantile(_ values: [Double], _ q: Double, lower: Bool = false) -> Double {
    quantileSorted(values.sorted(), q, lower: lower)
}

func quantileSorted(_ sorted: [Double], _ q: Double, lower: Bool = false) -> Double {
    guard !sorted.isEmpty else { return .nan }
    let index = Double(sorted.count - 1) * q
    let i = Int(index)
    if lower || i == sorted.count - 1 { return sorted[i] }
    return sorted[i] + (sorted[i + 1] - sorted[i]) * (index - Double(i))
}

func trueRuns(_ flags: [Bool]) -> [Range<Int>] {
    var runs: [Range<Int>] = []
    var start: Int?
    for (index, flag) in flags.enumerated() {
        if flag, start == nil { start = index }
        if !flag, let first = start {
            runs.append(first..<index)
            start = nil
        }
    }
    if let start { runs.append(start..<flags.count) }
    return runs
}
