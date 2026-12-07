import SwiftUI

struct PlaybackStatusBar: View {
    let model: RepairModel
    let artwork: TimelineArtwork
    let plotKey: TimelineArtwork.Key?
    let inspecting: Bool

    private struct Status {
        enum Progress {
            case indeterminate, fraction(Double)
        }

        let title: String
        var progress: Progress?
        var remainingSeconds: Double?
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                if let status {
                    switch status.progress {
                    case .fraction(let value):
                        ProgressView(value: value).frame(width: 110)
                            .accessibilityLabel(status.title)
                    case .indeterminate:
                        ProgressView().controlSize(.small)
                            .accessibilityLabel(status.title)
                    case nil:
                        EmptyView()
                    }
                    Text(status.title)
                        .lineLimit(1)
                        .help(status.title)
                        .accessibilityIdentifier("playback-status")
                    if let seconds = status.remainingSeconds {
                        Text(seconds < 1 ? "Less than 1 s remaining" : "About \(Int(ceil(seconds))) s remaining")
                            .lineLimit(1)
                    }
                }
                if model.previewStatus == nil, let key = plotKey, artwork.unavailable.contains(key) {
                    Button("Retry Visualization") { artwork.retry(key, worker: model.worker) }
                        .controlSize(.small)
                        .fixedSize()
                }
                Spacer(minLength: 0)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(height: 27)
            .padding(.horizontal, 20)
        }
        .background(.bar)
    }

    private var status: Status? {
        if let title = model.previewStatus {
            let progress: Status.Progress? = title == "Waiting for resources" ? nil :
                (model.previewFraction.map(Status.Progress.fraction) ?? .indeterminate)
            return Status(title: title, progress: progress)
        }
        if model.loading { return Status(title: "Preparing audio", progress: .indeterminate) }
        if let key = plotKey, artwork.images[key] == nil, !artwork.unavailable.contains(key) {
            let progress = artwork.progress[key]
            return Status(title: key.mode == .waveform ? "Drawing waveform" : "Drawing spectrogram",
                          progress: progress.map { .fraction($0.fraction) } ?? .indeterminate,
                          remainingSeconds: progress?.remainingSeconds)
        }
        if let issue = model.listeningIssue { return Status(title: issue) }
        if model.isPreviewOutdated { return Status(title: "Previous preview") }
        if model.player.canSwitch && !model.player.canMatch && model.matchLevels {
            return Status(title: "Level matching is unavailable for this passage.")
        }
        if inspecting { return Status(title: "Inspecting recordings", progress: .indeterminate) }
        return nil
    }
}
