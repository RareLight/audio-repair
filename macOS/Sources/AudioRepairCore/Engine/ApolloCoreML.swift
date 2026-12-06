import CoreML
import Foundation

final class ApolloCoreML {
    static let environmentKey = "AUDIO_REPAIR_APOLLO_MODELS"
    static let workspacePath = "models/apollo-coreml-v1"

    private let model: MLModel
    private let spectrum: ApolloSpectrum
    private let waveform: ApolloWaveform
    private let input: MLDictionaryFeatureProvider
    private let real: MLMultiArray
    private let imaginary: MLMultiArray

    init(directory: URL?, samples: Int) throws {
        let name = samples == ApolloSchedule.modelFrames ? "ApolloFixed" : "ApolloShort"
        guard let directory else { throw Self.missingAssets }
        let modelURL = directory.appending(path: "\(name).mlmodelc", directoryHint: .isDirectory)
        let windowURL = directory.appending(path: "hann.f32")
        guard FileManager.default.fileExists(atPath: modelURL.path),
              FileManager.default.fileExists(atPath: windowURL.path) else { throw Self.missingAssets }
        let windowData = try Data(contentsOf: windowURL)
        guard windowData.count == ApolloSpectrum.windowSize * MemoryLayout<Float>.size else {
            throw WorkerError.failed("The Apollo Core ML window file is invalid. Reinstall the model assets.")
        }
        let window = windowData.withUnsafeBytes { bytes in
            (0..<ApolloSpectrum.windowSize).map { i in
                Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)))
            }
        }
        guard window.allSatisfy({ $0.isFinite && (0...1).contains($0) }), window[ApolloSpectrum.hop] == 1 else {
            throw WorkerError.failed("The Apollo Core ML window file is invalid. Reinstall the model assets.")
        }

        spectrum = try ApolloSpectrum(samples: samples, window: window)
        waveform = try ApolloWaveform(window: window)
        let shape = [2, ApolloSpectrum.bins, spectrum.frames].map { NSNumber(value: $0) }
        real = try MLMultiArray(shape: shape, dataType: .float32)
        imaginary = try MLMultiArray(shape: shape, dataType: .float32)
        input = try MLDictionaryFeatureProvider(dictionary: ["real": real, "imaginary": imaginary])
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndGPU
        do {
            model = try MLModel(contentsOf: modelURL, configuration: configuration)
        } catch {
            throw WorkerError.failed("Could not load the Apollo Core ML model. \(error.localizedDescription)")
        }
    }

    func predict(_ pcm: [Float], keeping range: Range<Int>) throws -> [Float] {
        try spectrum.analyze(pcm, real: real, imaginary: imaginary)
        let output = try model.prediction(from: input)
        guard let field = output.featureValue(for: "spectrum")?.multiArrayValue,
              field.dataType == .float32,
              field.shape.map(\.intValue) == [2, 2, ApolloSpectrum.bins, spectrum.frames] else {
            throw WorkerError.failed("Apollo Core ML returned an invalid spectrum.")
        }
        return try waveform.render(field, frames: spectrum.frames, keeping: range)
    }

    private static var missingAssets: WorkerError {
        .failed("Restore requires the Apollo Core ML model files. Run script/prepare_apollo_coreml.py in the Audio Repair workspace.")
    }
}
