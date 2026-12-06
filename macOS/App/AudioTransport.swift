import AVFAudio
import Darwin
import Foundation
import Observation
import AudioRepairCore

enum ListeningSide: String, Hashable, Sendable {
    case original, candidate
}

struct PlaybackBlock: Sendable {
    let original: AudioTake?
    let candidate: AudioTake?
    let aligned: Bool
    let issue: String?

    var first: AudioTake? { original ?? candidate }
    var canSwitch: Bool { aligned && original != nil && candidate != nil }
    func take(for side: ListeningSide) -> AudioTake? {
        side == .original ? original ?? candidate : candidate ?? original
    }
    func previewRange(for side: ListeningSide) -> PreviewPlaybackRange? {
        guard let take = canSwitch ? first : take(for: side) else { return nil }
        let count = canSwitch ? min(original?.frames ?? take.frames, candidate?.frames ?? take.frames) : take.frames
        return PreviewPlaybackRange(start: take.start.seconds, frames: count, rate: take.rate)
    }
    var end: MediaTime {
        guard let first else { return MediaTime(seconds: 0) }
        return MediaTime(frame: Int64((first.start.seconds * Double(first.rate)).rounded()) + first.frames,
                         rate: first.rate)
    }
}

private struct PCM: @unchecked Sendable {
    // AVAudioEngine only reads the buffer after this fully initialized value leaves the I/O task.
    let buffer: AVAudioPCMBuffer

    static func load(_ take: AudioTake, frames: Int64, skip: Int64) throws -> Self {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: take.path))
        guard file.processingFormat.channelCount == 2,
              file.processingFormat.sampleRate == Double(take.rate),
              file.length == take.frames, frames > 0, skip >= 0,
              frames + skip <= file.length, frames <= Int64(UInt32.max),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(frames))
        else { throw WorkerError.failed("The audio take could not be read at its expected sample rate.") }
        file.framePosition = skip
        try file.read(into: buffer, frameCount: UInt32(frames))
        guard buffer.frameLength == UInt32(frames) else {
            throw WorkerError.failed("The audio take ended early.")
        }
        return Self(buffer: buffer)
    }
}

@MainActor @Observable
final class AudioTransport {
    private(set) var position: Double = 0
    private(set) var isPlaying = false
    private(set) var ready = false
    private(set) var canSwitch = false
    private(set) var side: ListeningSide = .original
    private(set) var bufferedEnd: MediaTime = MediaTime(seconds: 0)
    private(set) var canMatch = true
    private(set) var isLooping = false
    var deviceChanged: (() -> Void)?

    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private let original = AVAudioPlayerNode()
    @ObservationIgnored private let candidate = AVAudioPlayerNode()
    @ObservationIgnored private let headroom = AVAudioMixerNode()
    @ObservationIgnored private var format: AVAudioFormat?
    @ObservationIgnored private var clock = ListeningSide.original
    @ObservationIgnored private var anchor: Double = 0
    @ObservationIgnored private var originalGain: Float = 1
    @ObservationIgnored private var candidateGain: Float = 1
    @ObservationIgnored private var sharedGain: Float = 1
    @ObservationIgnored private var epoch = UUID()
    @ObservationIgnored private var ramp: Task<Void, Never>?
    @ObservationIgnored private var pressureRamp: Task<Void, Never>?
    @ObservationIgnored private var observation: (any NSObjectProtocol)?

    init() {
        engine.attach(original)
        engine.attach(candidate)
        engine.attach(headroom)
        observation = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.deviceChanged?() }
        }
    }

    func stop(position: Double = 0) {
        epoch = UUID()
        ramp?.cancel()
        pressureRamp?.cancel()
        original.stop()
        candidate.stop()
        engine.pause()
        ready = false
        isPlaying = false
        canSwitch = false
        isLooping = false
        canMatch = true
        self.position = position
        bufferedEnd = MediaTime(seconds: position)
    }

    func load(_ block: PlaybackBlock, at start: Double, chosenSide: ListeningSide,
              match: Bool, autoplay: Bool, loop: Bool = false) async throws {
        stop(position: start)
        let token = epoch
        let pair = block.canSwitch
        let useCandidate = block.candidate != nil && (block.original == nil || chosenSide == .candidate)
        let a = (pair || !useCandidate) ? block.original : nil
        let b = (pair || useCandidate) ? block.candidate : nil
        guard let take = a ?? b else { return }
        let origin = take.start.seconds
        let skip = max(0, Int64(((start - origin) * Double(take.rate)).rounded()))
        let length = min(a?.frames ?? .max, b?.frames ?? .max) - skip
        let decoded = try await Self.decode(original: a, candidate: b, frames: length, skip: skip)
        guard token == epoch, !Task.isCancelled else { throw CancellationError() }

        let output = decoded.0?.buffer.format ?? decoded.1?.buffer.format
        guard let output else { return }
        try configure(output)
        clock = a == nil ? .candidate : .original
        side = useCandidate ? .candidate : .original
        canSwitch = pair
        canMatch = !pair || (a?.loudness != nil && b?.loudness != nil)
        let difference = match && pair ? (a?.loudness).flatMap { left in b?.loudness.map { left - $0 } } ?? 0 : 0
        originalGain = Float(pow(10, -min(24, max(0, difference)) / 20))
        candidateGain = Float(pow(10, -min(24, max(0, -difference)) / 20))
        sharedGain = 1
        updateHeadroom(a, b, duringPlayback: false)
        setVolumes(side: side)
        anchor = origin + Double(skip) / Double(take.rate)
        position = anchor
        isLooping = loop
        appendPCM(decoded, looping: loop)
        bufferedEnd = MediaTime(frame: Int64((anchor * Double(take.rate)).rounded()) + length, rate: take.rate)
        ready = true
        if autoplay { try play() }
    }

    func append(_ block: PlaybackBlock) async throws {
        guard ready else { return }
        let token = epoch
        let a = (clock == .original) ? block.original : nil
        let b = (canSwitch || clock == .candidate) ? block.candidate : nil
        guard let take = clock == .original ? a : b, !canSwitch || block.canSwitch,
              let format, Double(take.rate) == format.sampleRate else {
            throw WorkerError.failed("The next audio block cannot be aligned.")
        }
        let skip = Int64(((bufferedEnd.seconds - take.start.seconds) * Double(take.rate)).rounded())
        guard skip >= 0 else { throw WorkerError.failed("A gap was found in the listening timeline.") }
        let frames = min(a?.frames ?? .max, b?.frames ?? .max) - skip
        let decoded = try await Self.decode(original: a, candidate: b, frames: frames, skip: skip)
        guard token == epoch, !Task.isCancelled else { throw CancellationError() }
        updateHeadroom(a, b, duringPlayback: isPlaying)
        appendPCM(decoded)
        bufferedEnd = MediaTime(frame: bufferedEnd.numerator + frames, rate: take.rate)
    }

    func select(_ newSide: ListeningSide) {
        guard canSwitch, newSide != side else { return }
        let first = original.volume
        let second = candidate.volume
        side = newSide
        ramp?.cancel()
        guard isPlaying else { setVolumes(side: side); return }
        ramp = Task { [weak self] in
            guard let self else { return }
            let endA: Float = newSide == .original ? originalGain : 0
            let endB: Float = newSide == .candidate ? candidateGain : 0
            for step in 1...8 {
                guard !Task.isCancelled else { return }
                let fraction = Float(step) / 8
                original.volume = first + (endA - first) * fraction
                candidate.volume = second + (endB - second) * fraction
                try? await Task.sleep(for: .milliseconds(3))
            }
        }
    }

    func play() throws {
        guard ready && !isPlaying else { return }
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
        let when = AVAudioTime(hostTime: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.06))
        if #available(macOS 27, *) {
            do {
                if clock == .original { try original.playAudio(at: when) }
                if canSwitch || clock == .candidate { try candidate.playAudio(at: when) }
            } catch {
                original.pause()
                candidate.pause()
                throw error
            }
        } else {
            if clock == .original { original.play(at: when) }
            if canSwitch || clock == .candidate { candidate.play(at: when) }
        }
        isPlaying = true
    }

    func pause() {
        tick()
        original.pause()
        candidate.pause()
        isPlaying = false
    }

    func tick() {
        let node = clock == .original ? original : candidate
        if isPlaying, let render = node.lastRenderTime, let time = node.playerTime(forNodeTime: render) {
            let elapsed = max(0, Double(time.sampleTime) / time.sampleRate)
            let length = bufferedEnd.seconds - anchor
            position = anchor + (isLooping && length > 0 ?
                elapsed.truncatingRemainder(dividingBy: length) : min(length, elapsed))
        }
    }

    private func configure(_ output: AVAudioFormat) throws {
        if format == output { return }
        engine.stop()
        format = nil
        engine.disconnectNodeOutput(original)
        engine.disconnectNodeOutput(candidate)
        engine.disconnectNodeOutput(headroom)
        if #available(macOS 27, *) {
            try engine.connectNode(original, to: headroom, format: output)
            try engine.connectNode(candidate, to: headroom, format: output)
            try engine.connectNode(headroom, to: engine.mainMixerNode, format: output)
        } else {
            engine.connect(original, to: headroom, format: output)
            engine.connect(candidate, to: headroom, format: output)
            engine.connect(headroom, to: engine.mainMixerNode, format: output)
        }
        format = output
    }

    func resetRoute() {
        let time = position
        stop(position: time)
        engine.stop()
        format = nil
    }

    private func setVolumes(side: ListeningSide) {
        original.volume = side == .original ? originalGain : 0
        candidate.volume = side == .candidate ? candidateGain : 0
    }

    private func updateHeadroom(_ a: AudioTake?, _ b: AudioTake?, duringPlayback: Bool) {
        let peak = max((a?.peak ?? 0) * Double(originalGain), (b?.peak ?? 0) * Double(candidateGain))
        let limit = min(sharedGain, Float(0.97 / max(0.97, peak)))
        sharedGain = limit
        pressureRamp?.cancel()
        if duringPlayback {
            let current = headroom.outputVolume
            pressureRamp = Task {
                for step in 1...8 {
                    guard !Task.isCancelled else { return }
                    headroom.outputVolume = current + (limit - current) * Float(step) / 8
                    try? await Task.sleep(for: .milliseconds(3))
                }
            }
        } else {
            headroom.outputVolume = limit
        }
    }

    private func appendPCM(_ decoded: (PCM?, PCM?), looping: Bool = false) {
        let options: AVAudioPlayerNodeBufferOptions = looping ? .loops : []
        if let buffer = decoded.0?.buffer { original.scheduleBuffer(buffer, at: nil, options: options) }
        if let buffer = decoded.1?.buffer { candidate.scheduleBuffer(buffer, at: nil, options: options) }
    }

    private nonisolated static func decode(original: AudioTake?, candidate: AudioTake?,
                                           frames: Int64, skip: Int64) async throws -> (PCM?, PCM?) {
        let decoding = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let a = try original.map { try PCM.load($0, frames: frames, skip: skip) }
            try Task.checkCancellation()
            let b = try candidate.map { try PCM.load($0, frames: frames, skip: skip) }
            return (a, b)
        }
        return try await withTaskCancellationHandler {
            try await decoding.value
        } onCancel: {
            decoding.cancel()
        }
    }
}
