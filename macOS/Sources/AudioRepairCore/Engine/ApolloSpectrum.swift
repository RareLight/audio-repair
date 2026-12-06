import CoreML
import Metal
import MetalPerformanceShadersGraph

/// Matches the periodic Hann, centered reflection and unnormalized real FFT used by Apollo.
final class ApolloSpectrum {
    static let windowSize = 882
    static let hop = windowSize / 2
    static let bins = hop + 1

    let frames: Int
    private let samples: Int
    private let window: [Float]
    private let queue: any MTLCommandQueue
    private let buffer: any MTLBuffer
    private let graph = MPSGraph()
    private let placeholder: MPSGraphTensor
    private let transform: MPSGraphTensor
    private let feed: MPSGraphTensorData
    private var complex: [Float]

    init(samples: Int, window: [Float]) throws {
        self.samples = samples
        self.window = window
        frames = samples / Self.hop + 1
        let shape = [2, frames, Self.windowSize].map { NSNumber(value: $0) }
        let bytes = 2 * frames * Self.windowSize * MemoryLayout<Float>.stride
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw WorkerError.failed("Apollo Restore requires a Metal GPU.")
        }
        guard let buffer = device.makeBuffer(length: bytes, options: .storageModeShared) else {
            throw WorkerError.failed("Could not allocate the Apollo FFT buffer.")
        }
        self.queue = queue
        self.buffer = buffer
        let placeholder = graph.placeholder(shape: shape, dataType: .float32, name: nil)
        self.placeholder = placeholder
        transform = graph.realToHermiteanFFT(placeholder, axes: [2], descriptor: MPSGraphFFTDescriptor(), name: nil)
        feed = MPSGraphTensorData(buffer, shape: shape, dataType: .float32)
        complex = [Float](repeating: 0, count: 2 * frames * Self.bins * 2)
    }

    func analyze(_ pcm: [Float], real: MLMultiArray, imaginary: MLMultiArray) throws {
        guard pcm.count == 2 * samples else { throw WorkerError.protocolViolation }
        let destination = buffer.contents().bindMemory(to: Float.self, capacity: 2 * frames * Self.windowSize)
        for channel in 0..<2 {
            for frame in 0..<frames {
                let start = frame * Self.hop - Self.hop
                let offset = (channel * frames + frame) * Self.windowSize
                for tap in 0..<Self.windowSize {
                    let at = start + tap
                    let reflected = at < 0 ? -at : (at >= samples ? 2 * (samples - 1) - at : at)
                    destination[offset + tap] = pcm[2 * reflected + channel] * window[tap]
                }
            }
        }
        let result = graph.run(with: queue, feeds: [placeholder: feed], targetTensors: [transform], targetOperations: nil)
        guard let spectrum = result[transform] else { throw WorkerError.failed("Apollo could not compute the spectrum.") }
        complex.withUnsafeMutableBytes { spectrum.mpsndarray().readBytes($0.baseAddress!, strideBytes: nil) }
        real.withUnsafeMutableBufferPointer(ofType: Float.self) { re, reStrides in
            imaginary.withUnsafeMutableBufferPointer(ofType: Float.self) { im, imStrides in
                for channel in 0..<2 {
                    for bin in 0..<Self.bins {
                        let r = channel * reStrides[0] + bin * reStrides[1]
                        let i = channel * imStrides[0] + bin * imStrides[1]
                        for frame in 0..<frames {
                            let source = ((channel * frames + frame) * Self.bins + bin) * 2
                            re[r + frame * reStrides[2]] = complex[source]
                            im[i + frame * imStrides[2]] = complex[source + 1]
                        }
                    }
                }
            }
        }
    }
}
