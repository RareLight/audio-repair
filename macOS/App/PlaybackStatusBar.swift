import AppKit
import SwiftUI

struct PlaybackStatusBar: View {
    let model: RepairModel
    let artwork: TimelineArtwork
    let plotKey: TimelineArtwork.Key?

    private struct Status {
        enum Progress {
            case indeterminate, fraction(Double)

            var fraction: Double? {
                if case .fraction(let value) = self { return value }
                return nil
            }
        }

        let title: String
        var progress: Progress?
        var progressLabel = "Preview progress"
        var remainingSeconds: Double?
    }

    var body: some View {
        HStack(spacing: 8) {
            if let status {
                if let progress = status.progress {
                    let title = status.remainingSeconds.map { seconds in
                        let estimate = seconds < 1 ? "Less than 1 s remaining" : "About \(Int(ceil(seconds))) s remaining"
                        return "\(status.title) · \(estimate)"
                    } ?? status.title
                    FooterProgress(title: title, label: status.progressLabel, fraction: progress.fraction,
                                   titleIdentifier: "playback-status")
                        .frame(minWidth: 105)
                } else {
                    Text(status.title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(status.title)
                        .accessibilityIdentifier("playback-status")
                }
            }
            if model.previewStatus == nil, let key = plotKey, artwork.unavailable.contains(key) {
                Button("Retry Visualization") { artwork.retry(key, worker: model.worker) }
                    .controlSize(.small)
                    .fixedSize()
            }
        }
    }

    private var status: Status? {
        if let title = model.previewStatus {
            let progress: Status.Progress? = title == "Waiting for resources" ? nil :
                (model.previewFraction.map(Status.Progress.fraction) ?? .indeterminate)
            return Status(title: title, progress: progress)
        }
        if model.loading { return Status(title: "Preparing audio", progress: .indeterminate, progressLabel: "Audio preparation") }
        if let key = plotKey, artwork.images[key] == nil, !artwork.unavailable.contains(key) {
            let progress = artwork.progress[key]
            return Status(title: key.mode == .waveform ? "Drawing waveform" : "Drawing spectrogram",
                          progress: progress.map { .fraction($0.fraction) } ?? .indeterminate,
                          progressLabel: "Visualization progress",
                          remainingSeconds: progress?.remainingSeconds)
        }
        if let issue = model.listeningIssue { return Status(title: issue) }
        if model.isPreviewOutdated { return Status(title: "Previous preview") }
        if model.player.canSwitch && !model.player.canMatch && model.matchLevels {
            return Status(title: "Level matching is unavailable for this passage.")
        }
        if let item = model.selected, item.inspection == nil, item.importIssue == nil, model.worker.isConfigured {
            return Status(title: "Inspecting recordings", progress: .indeterminate, progressLabel: "Inspection progress")
        }
        if !model.isBusy, let issue = model.importNotes { return Status(title: issue) }
        return nil
    }
}

struct FooterProgress: View {
    let title: String
    let label: String
    let fraction: Double?
    let titleIdentifier: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help(title)
                .accessibilityIdentifier(titleIdentifier)
            FooterProgressIndicator(fraction: fraction, label: label, step: title)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct FooterProgressIndicator: NSViewRepresentable {
    let fraction: Double?
    let label: String
    let step: String

    func makeNSView(context: Context) -> NSProgressIndicator {
        let indicator = NSProgressIndicator()
        indicator.style = .bar
        indicator.controlSize = .small
        indicator.minValue = 0
        indicator.maxValue = 1
        indicator.isIndeterminate = false
        return indicator
    }

    func updateNSView(_ indicator: NSProgressIndicator, context: Context) {
        let indeterminate = fraction == nil
        if indicator.isIndeterminate != indeterminate {
            if !indeterminate { indicator.stopAnimation(nil) }
            indicator.isIndeterminate = indeterminate
            if indeterminate { indicator.startAnimation(nil) }
        }
        if let fraction { indicator.doubleValue = fraction }
        indicator.toolTip = step
        indicator.setAccessibilityLabel(label)
        indicator.setAccessibilityHelp(step)
    }

    static func dismantleNSView(_ indicator: NSProgressIndicator, coordinator: ()) {
        if indicator.isIndeterminate { indicator.stopAnimation(nil) }
    }
}
