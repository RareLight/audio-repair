import AudioRepairCore

enum TimelineDisplay: String, CaseIterable {
    case timeline, waveform, spectrogram

    var mode: AudioVisualizationMode? { AudioVisualizationMode(rawValue: rawValue) }

    var title: String {
        switch self {
        case .timeline: "Timeline"
        case .waveform: "Waveform"
        case .spectrogram: "Spectrogram"
        }
    }
}
