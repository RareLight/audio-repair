import AudioRepairCore
import SwiftUI

struct PassagePlayer: View {
    let model: RepairModel
    let recording: Recording
    let compact: Bool
    @AppStorage("previewTimelineDisplay") private var timelineDisplay = TimelineDisplay.timeline
    @State private var artwork = TimelineArtwork()
    @State private var timeText = ""
    @FocusState private var editingTime: Bool

    private struct ArtworkSelection: Equatable {
        let takes: [AudioTake]
        let mode: AudioVisualizationMode?
        let allowsParallel: Bool
        let updating: Bool
    }

    private var artworkSelection: ArtworkSelection {
        ArtworkSelection(takes: model.previewArtworkTakes, mode: timelineDisplay.mode,
                         allowsParallel: model.allowsParallelArtwork, updating: model.isPreviewActive)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 5 : 9) {
            Text("Whole Show").font(.caption.weight(.semibold))
            let preview = model.previewPlaybackRange
            TimelineScrubber(title: "Show Position", duration: showDuration, position: preview?.start ?? position,
                             step: 5, display: nil, compact: compact, image: nil,
                             highlightedRange: preview.map { $0.start...($0.start + $0.duration) }, availability: nil) {
                model.seek($0, play: model.playbackRequested)
            }
            HStack(spacing: 10) {
                TextField("Jump to Time", text: $timeText)
                    .font(.callout.monospacedDigit())
                    .frame(width: 78)
                    .focused($editingTime)
                    .help("Enter seconds or hours:minutes:seconds, then press Return.")
                    .onSubmit {
                        if let time = TimeLabel.parse(timeText) {
                            model.seek(time, play: model.playbackRequested)
                            editingTime = false
                        } else {
                            timeText = TimeLabel.format(preview?.start ?? position)
                        }
                    }
                    .onChange(of: preview?.start ?? position, initial: true) {
                        if !editingTime {
                            let label = TimeLabel.format(preview?.start ?? position)
                            if timeText != label { timeText = label }
                        }
                    }
                passages
                Spacer(minLength: 8)
                Text("\(Int(model.passage.duration.seconds)) s passage")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let preview {
                VStack(alignment: .leading, spacing: 5) {
                    ViewThatFits(in: .horizontal) {
                        HStack { previewHeading(preview); Spacer(minLength: 8); displayButtons }
                        VStack(alignment: .leading, spacing: 4) { previewHeading(preview); displayButtons }
                    }
                    previewScrubber(preview)
                    if model.isPreviewOutdated {
                        Text(model.isPreviewActive ? "Updating preview" : "Previous preview")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(compact ? 5 : 8)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 7))
            }
            TransportLayout {
                HStack(spacing: 8) { playbackControls }
                HStack(spacing: 8) { previewControls }
            }
            if let fallback = finishedFallback, !fallback.takesToLocate.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack { locateActions(fallback) }
                    VStack(alignment: .leading) { locateActions(fallback) }
                }
            }
            if let status = model.previewStatus ?? plotStatus {
                let plotProgress = model.previewStatus == nil ? plotKey.flatMap { artwork.progress[$0] } : nil
                HStack {
                    if let fraction = model.previewFraction ?? plotProgress?.fraction {
                        ProgressView(value: fraction).frame(width: 110)
                    } else if status != "Waiting for resources" {
                        ProgressView().controlSize(.small)
                    }
                    Text(status)
                    if let seconds = plotProgress?.remainingSeconds {
                        Text(seconds < 1 ? "Less than 1 s remaining" : "About \(Int(ceil(seconds))) s remaining")
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            if model.previewStatus == nil, let key = plotKey, artwork.unavailable.contains(key) {
                Button("Retry Visualization") { artwork.retry(key, worker: model.worker) }.controlSize(.small)
            }
            if model.loading { ProgressView("Preparing audio").controlSize(.small) }
        }
        .onAppear { prepareArtwork(artworkSelection) }
        .onChange(of: artworkSelection) { _, selection in
            prepareArtwork(selection)
        }
        .onDisappear { artwork.stop() }
        .focusable()
        .onKeyPress(.space) {
            guard !editingTime, !model.loading else { return .ignored }
            model.togglePlay()
            return .handled
        }
    }

    private var showDuration: Double {
        if let receipt = recording.receipt, !model.isAuditioningPreview, model.player.side == .candidate, model.player.ready {
            return Double(receipt.frames) / Double(receipt.rate)
        }
        return model.duration
    }

    private func previewHeading(_ preview: PreviewPlaybackRange) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Preview Passage").font(.caption.weight(.semibold))
            Text("At \(TimeLabel.format(preview.start)) in show")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
    }

    private var plotKey: TimelineArtwork.Key? {
        guard let mode = timelineDisplay.mode, let take = model.previewArtworkTakes.first else { return nil }
        return TimelineArtwork.Key(take: take, mode: mode)
    }

    private var plotStatus: String? {
        guard let key = plotKey, artwork.images[key] == nil, !artwork.unavailable.contains(key) else { return nil }
        return key.mode == .waveform ? "Drawing waveform" : "Drawing spectrogram"
    }

    private func previewScrubber(_ preview: PreviewPlaybackRange) -> some View {
        let selection = artworkSelection
        let mode = selection.mode
        let key = mode.flatMap { mode in selection.takes.first.map { TimelineArtwork.Key(take: $0, mode: mode) } }
        let image = key.flatMap { artwork.images[$0] }
        let availability = mode == nil || image != nil ? nil :
            (key.map { artwork.unavailable.contains($0) } ?? true ? "Visualization unavailable" :
                "Preparing \(mode?.rawValue ?? "audio")…")
        return TimelineScrubber(title: "Preview Position", duration: preview.duration,
                                position: preview.elapsed(at: model.player.position), step: 0.25, display: mode,
                                compact: compact, image: image, highlightedRange: nil, availability: availability,
                                zoomResetID: model.passage) { model.seekPreview(to: $0) }
    }

    private func prepareArtwork(_ selection: ArtworkSelection) {
        artwork.prepare(selection.takes, mode: selection.mode, allowsParallel: selection.allowsParallel,
                        updating: selection.updating, worker: model.worker)
    }

    private var displayButtons: some View {
        HStack(spacing: 3) {
            ForEach(TimelineDisplay.allCases, id: \.self) { display in
                Button {
                    timelineDisplay = display
                } label: {
                    Label(display.title, systemImage: display.symbol).labelStyle(.iconOnly)
                }
                .buttonStyle(.bordered)
                .tint(timelineDisplay == display ? Color.accentColor : nil)
                .accessibilityAddTraits(timelineDisplay == display ? .isSelected : [])
                .help(display.title)
            }
        }
        .controlSize(.small)
    }

    @ViewBuilder private var playbackControls: some View {
        Button(model.playbackRequested ? "Pause" : "Play", systemImage: model.playbackRequested ? "pause.fill" : "play.fill") {
            model.togglePlay()
        }
        .disabled(model.loading || model.duration <= 0 || finishedFallback?.takes.isEmpty == true)
        Toggle(isOn: Binding(get: { model.loop }, set: model.changeLoop)) { Label("Loop Passage", systemImage: "repeat") }
            .toggleStyle(.button)
            .labelStyle(.iconOnly)
            .help(model.loop ? "Stop looping the passage" : "Loop the passage")
        if let fallback = finishedFallback {
            ForEach([ListeningSide.original, .candidate].filter { fallback.takes.contains($0) }, id: \.self) { side in
                let title = side == .original ? "Original" : "Finished"
                if model.player.ready && model.player.side == side && fallback.takes.count == 1 {
                    Text("\(title) only").font(.callout).foregroundStyle(.secondary)
                } else {
                    Button(title) { model.chooseSide(side) }
                        .disabled(model.loading || (model.player.ready && model.player.side == side))
                        .help("Listen to \(title.lowercased()) audio on its own")
                }
            }
        } else {
            takeSelector
        }
    }

    private var takeSelector: some View {
        Picker("Audition Take", selection: Binding(get: { model.player.side }, set: { model.chooseSide($0) })) {
            Text(model.comparison == nil ? "Original" : "A")
                .accessibilityLabel(model.comparison == nil ? "Original" : "A, queued settings")
                .tag(ListeningSide.original)
            Text(model.comparison != nil ? "B" :
                 recording.receipt != nil && !model.isAuditioningPreview ? "Finished" : "Preview")
                .accessibilityLabel(model.comparison != nil ? "B, new settings" :
                                    recording.receipt != nil && !model.isAuditioningPreview ? "Finished" : "Preview")
                .tag(ListeningSide.candidate)
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .fixedSize()
        .disabled(!model.player.canSwitch)
    }

    @ViewBuilder private var previewControls: some View {
        if recording.receipt != nil && model.isAuditioningPreview {
            Button("Open Finished Audio") { model.listenToFinished() }
        } else if finishedFallback != nil {
            Button("Retry Comparison", systemImage: "arrow.clockwise") { model.retryPair() }
                .disabled(model.loading)
        } else if recording.receipt == nil {
            if model.isPreviewActive {
                Button("Cancel Preview", role: .cancel) { model.cancelPreview() }
            } else {
                let title = model.comparison.map { $0.baseline == nil ? "Render A and B" : "Render B" } ?? "Render Preview"
                Button(title) { model.requestPreview() }
                    .disabled(!model.livePreview && !(model.comparison?.recipe ?? recording.recipe).isEnabled)
            }
        }
        actions
    }

    private var finishedFallback: RepairModel.FinishedPlaybackFallback? {
        guard recording.receipt != nil, !model.isAuditioningPreview else { return nil }
        return model.finishedPlaybackFallback
    }

    @ViewBuilder private func locateActions(_ fallback: RepairModel.FinishedPlaybackFallback) -> some View {
        if fallback.takesToLocate.contains(.original) {
            Button("Locate Original…") { model.locateTake(.original) }
        }
        if fallback.takesToLocate.contains(.candidate) {
            Button("Locate Output…") { model.locateTake(.candidate) }
        }
    }

    private var position: Double {
        model.player.ready || model.loading ? model.player.position :
            max(model.passage.start.seconds, model.player.position)
    }

    private var passages: some View {
        Menu("Passages") {
            Button("Save This Passage") { model.savePassage() }
                .disabled(model.frozen.contains(recording.id))
            let saved = recording.passages.filter { $0.stream == recording.stream }
            if !saved.isEmpty {
                Section("Saved") {
                    ForEach(saved) { item in
                        Button(TimeLabel.format(item.range.start.seconds)) { model.choosePassage(item.range) }
                    }
                }
            }
            if let chapters = recording.track?.chapters, !chapters.isEmpty {
                Section("Chapters") {
                    ForEach(Array(chapters.enumerated()), id: \.offset) { _, chapter in
                        Button(chapter.title.isEmpty ? TimeLabel.format(chapter.start.seconds) : chapter.title) {
                            model.choosePassage(Passage(start: chapter.start, duration: model.passage.duration.seconds))
                        }
                    }
                }
            }
        }
        .fixedSize()
    }

    private var actions: some View {
        Menu {
            Toggle("Match Levels", isOn: Binding(get: { model.matchLevels }, set: { enabled in
                model.matchLevels = enabled
                model.changeMatch()
            }))
            Menu("Passage Length") {
                ForEach([10, 30, 60, 120], id: \.self) { seconds in
                    Button("\(seconds) Seconds") { model.setLength(Double(seconds)) }
                }
            }
            if recording.receipt == nil && model.comparison == nil {
                Button("Compare Settings") { model.beginComparison() }
                    .disabled(!model.hasAlignedPair || model.isPreviewOutdated || model.frozen.contains(recording.id))
            }
            if model.comparison != nil && model.hasCandidate && !model.player.canSwitch {
                Button("Listen to A") { model.chooseSide(.original) }
                Button("Listen to B") { model.chooseSide(.candidate) }
            }
        } label: {
            Label("Playback Options", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
        }
        .fixedSize()
        .help("Show playback options")
    }
}

enum TimeLabel {
    static func format(_ time: Double, padded: Bool = false, tenths: Bool = false) -> String {
        guard time.isFinite else { return "0:00" }
        let bounded = min(max(0, time), Double(Int32.max))
        let deciseconds = Int((bounded * 10).rounded())
        let seconds = tenths ? deciseconds / 10 : Int(bounded)
        let hours = seconds / 3600
        let minutes = (seconds / 60) % 60
        let remainder = seconds % 60
        let formatted = hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, remainder) :
            String(format: padded ? "%02d:%02d" : "%d:%02d", minutes, remainder)
        return tenths ? formatted + ".\(deciseconds % 10)" : formatted
    }

    static func parse(_ text: String) -> Double? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { Double($0) }
        guard (1...3).contains(parts.count), numbers.count == parts.count,
              numbers.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return nil }
        if numbers.count > 1, numbers.dropFirst().contains(where: { $0 >= 60 }) { return nil }
        return numbers.reduce(0) { $0 * 60 + $1 }
    }
}
