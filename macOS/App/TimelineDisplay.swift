import AudioRepairCore

enum TimelineDisplay: String, CaseIterable {
    case timeline, waveform, spectrogram

    var mode: AudioVisualizationMode? { AudioVisualizationMode(rawValue: rawValue) }

    var title: String {
        switch self {
        case .timeline: "Show timeline slider"
        case .waveform: "Show waveform"
        case .spectrogram: "Show spectrogram"
        }
    }

    var symbol: String {
        switch self {
        case .timeline: "slider.horizontal.below.rectangle"
        case .waveform: "waveform"
        case .spectrogram: "chart.bar.xaxis"
        }
    }
}
