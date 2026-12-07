import AppKit
import AudioRepairCore
import SwiftUI

struct RecordingDetail: View {
    let model: RepairModel
    let recording: Recording
    @AppStorage("previewTimelineDisplay") private var timelineDisplay = TimelineDisplay.timeline
    @State private var artwork = TimelineArtwork()
    @State private var details = false
    @State private var runDetailsExpanded = false
    @State private var deliveryOptions = false
    @State private var viewportFrame = CGRect.null
    @State private var noiseSearch: NoiseSearch?

    private struct NoiseSearch: Identifiable {
        let id = UUID()
        let recording: Recording
        let passage: Passage
    }

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.height < 530
            VStack(spacing: 0) {
                ScrollView {
                    VStack(spacing: 0) {
                        VStack(alignment: .leading, spacing: compact ? 7 : 12) {
                            header
                            if recording.track != nil {
                                PassagePlayer(model: model, recording: recording, compact: compact,
                                              artwork: artwork, plotKey: plotKey, timelineDisplay: $timelineDisplay)
                            }
                        }
                        .frame(maxWidth: 755, alignment: .leading)
                        .padding(.horizontal, 20)
                        .padding(.vertical, compact ? 8 : 14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Divider()
                        detailContent
                            .frame(maxWidth: 755, alignment: .leading)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .background(DetailScrollRegion(viewportFrame: viewportFrame))
                }
                .accessibilityIdentifier("recording-detail-scroll")
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { viewportFrame = $0 }
                PlaybackStatusBar(model: model, artwork: artwork, plotKey: plotKey,
                                  inspecting: pendingInspection && model.worker.isConfigured)
            }
        }
        .sheet(item: $noiseSearch) { search in
            NoiseProfileReview(recording: search.recording, passage: search.passage, worker: model.worker) {
                model.applyNoiseProfile($0, to: search.recording)
            }
        }
    }

    private var plotKey: TimelineArtwork.Key? {
        guard let mode = timelineDisplay.mode, let take = model.previewArtworkTakes.first else { return nil }
        return TimelineArtwork.Key(take: take, mode: mode)
    }

    private var pendingInspection: Bool { recording.inspection == nil && recording.importIssue == nil }

    private var detailContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            if recording.track != nil {
                if recording.receipt == nil {
                    processing
                    delivery
                    if let warning = recording.videoTimingWarning {
                        videoTimingOverride(warning)
                    }
                } else if let receipt = recording.receipt {
                    finished(receipt)
                }
            } else if pendingInspection, !model.worker.isConfigured {
                Text("Configure the local audio engine in Settings.").foregroundStyle(.secondary)
                SettingsLink()
            }
            if let issue = recording.blocker, issue != recording.videoTimingWarning,
               recording.receipt == nil, recording.inspection != nil || recording.importIssue != nil {
                Label(issue, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
            }
            if let issue = recording.exportIssue, recording.delivery != .mkv || issue != recording.audioContinuityWarning {
                Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
            }
            if recording.reviewRequired {
                Button("Recheck Publication") { model.recheck(recording) }
            }
            if recording.importIssue != nil {
                Button("Retry Inspection") { model.retryInspection(recording) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var locked: Bool { model.frozen.contains(recording.id) || recording.receipt != nil || recording.attempt != nil }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 5) {
                Text(recording.name).font(.title2.bold()).lineLimit(2).help(recording.name).textSelection(.enabled)
                if let track = recording.track {
                    Text("Stereo · \(track.codec.uppercased()) · \(Double(track.rate) / 1000, format: .number) kHz")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Menu {
                Button("Reveal Original") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: recording.path)])
                }
                Button("Locate Original…") {
                    if let url = FilePanels.locate() { model.relink(recording, to: url, finished: false) }
                }
                .disabled(model.comparison != nil)
                if let receipt = recording.receipt {
                    Button("Reveal Output") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: receipt.path)])
                    }
                    Button("Locate Output…") {
                        if let url = FilePanels.locate() { model.relink(recording, to: url, finished: true) }
                    }
                    Button("Queue Again") { model.enqueueAgain(recording) }
                }
            } label: {
                Label("Recording Actions", systemImage: "ellipsis.circle")
                    .labelStyle(.iconOnly)
            }
            .fixedSize()
            .help("Show recording actions")
        }
    }

    private var processing: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let comparison = model.comparison {
                Text("Editing B").font(.headline)
                Text(comparison.baseline == nil ? "Render both takes for this passage." : "A uses the queued settings.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let inspection = recording.inspection, inspection.tracks.count > 1 {
                Picker("Stereo Track", selection: Binding(get: { recording.stream }, set: {
                    if let stream = $0 { model.changeTrack(recording, stream) }
                })) {
                    ForEach(inspection.tracks) { track in Text(track.label).tag(Optional(track.index)) }
                }
                .disabled(locked || model.comparison != nil)
            }
            RecipeControls(recipe: Binding(get: { model.comparison?.recipe ?? recording.recipe }, set: { recipe in
                if model.comparison == nil { model.changeRecipe(recipe) }
                else { model.setComparisonRecipe(recipe) }
            }), preview: model.previewSlider)
                .id(recording.id)
                .disabled(locked)
            if model.comparison != nil {
                ViewThatFits(in: .horizontal) {
                    HStack { comparisonActions }
                    VStack(alignment: .leading) { comparisonActions }
                }
            } else if recording.recipe.balance {
                Menu {
                    Button("Use Passage as Center Reference") { model.pinReference() }
                    if recording.balanceReference != nil {
                        Button("Clear Reference") { model.clearReference() }
                    }
                } label: {
                    if let reference = recording.balanceReference {
                        Label("Center Reference · \(TimeLabel.format(reference.start.seconds))", systemImage: "scope")
                    } else {
                        Label("Center Reference", systemImage: "scope")
                    }
                }
                .fixedSize()
                .disabled(locked || model.passage.duration.seconds < 3)
                .help("Use a centered stereo passage between 3 and 120 seconds.")
            }
            if recording.recipe.noiseReductionDB != nil, model.comparison == nil {
                Menu {
                    Button("Find Noise Profile…") {
                        if model.playbackRequested { model.togglePlay() }
                        noiseSearch = NoiseSearch(recording: recording, passage: model.passage)
                    }
                    Button("Use Start of Passage as Noise Profile", action: model.pinNoiseProfile)
                    if recording.noiseReference != nil {
                        Button("Clear Noise Profile", action: model.clearNoiseProfile)
                    }
                } label: {
                    Label(recording.noiseReference.map {
                        "Noise Profile · \(TimeLabel.format($0.start.seconds))"
                    } ?? "Noise Profile", systemImage: "waveform")
                }
                .fixedSize()
                .disabled(locked)
                .help("Choose a passage that starts with steady noise alone. The profile uses up to its first 3 seconds.")
            }
            if let stages = model.previewStages, model.comparison == nil {
                stageDisclosure(stages)
            }
        }
    }

    @ViewBuilder private var comparisonActions: some View {
        Button("Use B Settings") { model.applyComparison() }
            .disabled(!model.canApplyComparison)
        Button("Cancel Comparison") { model.cancelComparison() }
    }

    private var delivery: some View {
        let folder = recording.outputFolder(queueDestination: model.queue.destination)
        let folderName = recording.output == nil && model.queue.destination == nil
            ? "Beside original" : (folder.lastPathComponent.isEmpty ? folder.path : folder.lastPathComponent)
        return DisclosureGroup(isExpanded: $deliveryOptions.withoutExpansionAnimation) {
            VStack(alignment: .leading, spacing: 9) {
                Picker("Format", selection: Binding(get: { recording.delivery }, set: { delivery in
                    model.edit(recording.id) { $0.delivery = delivery; $0.output = nil; $0.exportIssue = nil }
                })) {
                    ForEach(Delivery.allCases.filter { $0 != .mkv || recording.inspection?.video == true }, id: \.self) {
                        Text($0.label).tag($0)
                    }
                }
                if recording.delivery != .wav {
                    Toggle("Allow up to 6 dB of attenuation to prevent clipping", isOn: Binding(
                        get: { recording.allowAttenuation },
                        set: { allowed in model.edit(recording.id) { $0.allowAttenuation = allowed } }
                    ))
                }
                if recording.delivery == .mkv, recording.videoTimingWarning == nil, recording.blocker == nil {
                    videoTimingOverride()
                }
                Text(recording.output ?? "Automatic filename")
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                ViewThatFits(in: .horizontal) {
                    HStack { outputActions }
                    VStack(alignment: .leading) { outputActions }
                }
            }
            .padding(.top, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .disabled(locked)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text("Delivery").fontWeight(.semibold)
                Text("\(recording.delivery.rawValue.uppercased()) · \(folderName)")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(recording.output ?? folder.path)
                    .accessibilityLabel("\(recording.delivery.label), \(recording.output ?? folder.path)")
            }
            .accessibilityElement(children: .combine)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func videoTimingOverride(_ warning: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let warning {
                Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
            }
            if let continuity = recording.audioContinuityWarning, continuity != warning {
                Label(continuity, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
            }
            Toggle("Treat streams as already aligned", isOn: Binding(
                get: { recording.repairVideoTimestamps == true },
                set: { enabled in
                    model.edit(recording.id) {
                        $0.repairVideoTimestamps = enabled ? true : nil
                        if $0.audioContinuityWarning == nil { $0.exportIssue = nil }
                    }
                }
            ))
            .accessibilityIdentifier("repair-video-timestamps")
            .disabled(locked)
            Text("Use this if the content already lines up. MKV export can align stream starts and rebuild broken audio timestamps from the sample count.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var outputActions: some View {
        Button("Choose Output File…") {
            if let url = FilePanels.chooseOutput(for: recording, queueDestination: model.queue.destination) {
                model.edit(recording.id) { $0.output = url.path; $0.exportIssue = nil }
            }
        }
        if recording.output != nil {
            Button("Use Automatic Name") { model.edit(recording.id) { $0.output = nil; $0.exportIssue = nil } }
        }
    }

    private func finished(_ receipt: Receipt) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(URL(fileURLWithPath: receipt.path).lastPathComponent, systemImage: "checkmark.circle")
                .font(.headline)
                .textSelection(.enabled)
            Text("\(recording.delivery.label) · \(TimeLabel.format(Double(receipt.frames) / Double(receipt.rate)))")
                .foregroundStyle(.secondary)
            if receipt.videoTimestampsRepaired == true {
                Text("Audio timing metadata repaired.")
                    .foregroundStyle(.secondary)
            }
            if receipt.gain < 1 {
                Text("Output attenuated by \(-20 * log10(receipt.gain), format: .number.precision(.fractionLength(2))) dB.")
                    .foregroundStyle(.secondary)
            }
            DisclosureGroup("Run Details", isExpanded: $runDetailsExpanded.withoutExpansionAnimation) {
                VStack(alignment: .leading, spacing: 8) {
                    if let stats = receipt.runStats {
                        let duration = Duration.seconds(stats.elapsedSeconds).formatted(
                            .units(allowed: [.hours, .minutes, .seconds], width: .abbreviated,
                                   fractionalPart: .show(length: 1))
                        )
                        LabeledContent("Processing time", value: duration)
                            .help("Elapsed export time through output verification.")
                        if stats.engine?.hasPrefix("swift-") == true {
                            LabeledContent("Engine", value: "Swift")
                        }
                        if let bytes = stats.peakWorkerRSSBytes {
                            LabeledContent("Peak worker RAM", value: bytes.formatted(.byteCount(style: .memory)))
                                .help("Peak resident memory of the repair worker, excluding child processes and total GPU memory.")
                        }
                    } else {
                        Text("No run measurements saved.")
                    }
                    if let stages = receipt.stages {
                        Divider()
                        stageResults(stages)
                    }
                }
                .foregroundStyle(.secondary)
                .font(.callout)
                .padding(.top, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func stageDisclosure(_ stages: StageResults) -> some View {
        DisclosureGroup("Repair Details", isExpanded: $details.withoutExpansionAnimation) {
            stageResults(stages)
                .foregroundStyle(.secondary)
                .font(.callout)
                .padding(.top, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func stageResults(_ stages: StageResults) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Restore · \(stages.restore.capitalized)\(stages.device.map { " (\($0.uppercased()))" } ?? "")")
            if let gains = stages.stemBalance, !gains.isNeutral {
                let summary = gains.activeStems.map {
                    "\($0.label) \(StemBalanceAdjustment.gainLabel(gains[$0]))"
                }
                Text("Stem Balance · \(summary.joined(separator: ", "))")
            }
            Text("Balance · \(stages.balance.capitalized)")
            if stages.balancePeakDB > 0 {
                Text("Peak channel trim · \(stages.balancePeakDB, format: .number.precision(.fractionLength(2))) dB")
            }
            if recording.balanceReference != nil, stages.balance != "off", !stages.balanceReferenceUsed {
                Text("The reference lacked stable shared sound. The detector checked for relative shifts.")
            }
            if let amount = stages.noiseReductionDB {
                Text("Noise Reduction · \(amount) dB maximum")
                Text(stages.noiseProfileUsed == true ? "Using saved noise profile" : "Using built-in noise floor")
            }
            if let manual = stages.manualEQ {
                Text("Manual EQ · \(manual.capitalized)")
            } else {
                Text("Auto EQ · \(stages.autoEQ.capitalized)")
            }
            ForEach(stages.bands, id: \.frequency) { band in
                Text("\(band.frequency, format: .number.precision(.fractionLength(0))) Hz · \(band.gain_db, format: .number.precision(.fractionLength(1))) dB")
            }
            Text("De-essing · \(stages.deessing.capitalized)")
        }
    }
}

struct RecipeControls: View {
    @Binding var recipe: Recipe
    var preview: ((Recipe) -> Void)? = nil
    @State private var strengthExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 15) {
                Toggle("Restore", isOn: $recipe.restore)
                    .help("Repair codec damage with Apollo before mixing or EQ.")
                Toggle("Balance", isOn: $recipe.balance)
                    .help("Correct sustained shifts in the stereo balance.")
                Toggle("Auto EQ", isOn: $recipe.autoEQ)
                    .help("Apply recording-specific EQ and de-essing to the resulting mix.")
            }
            .toggleStyle(.checkbox)
            if recipe.balance || recipe.autoEQ {
                DisclosureGroup(isExpanded: $strengthExpanded.withoutExpansionAnimation) {
                    VStack(alignment: .leading, spacing: 6) {
                        if recipe.balance {
                            RepairStrengthSlider(title: "Balance", amount: $recipe.balanceAmount) { amount in
                                var draft = recipe
                                draft.balanceAmount = amount
                                preview?(draft)
                            }
                        }
                        if recipe.autoEQ {
                            RepairStrengthSlider(title: "Auto EQ", amount: $recipe.autoEQAmount) { amount in
                                var draft = recipe
                                draft.autoEQAmount = amount
                                preview?(draft)
                            }
                        }
                    }
                    .padding(.top, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    let changes = [recipe.balance && recipe.balanceAmount != .regular ? "Balance \(recipe.balanceAmount.label)" : nil,
                                   recipe.autoEQ && recipe.autoEQAmount != .regular ? "Auto EQ \(recipe.autoEQAmount.label)" : nil]
                        .compactMap { $0 }
                    Text(changes.isEmpty ? "Repair Strength" : "Repair Strength · \(changes.joined(separator: " · "))")
                }
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            StemGainControls(adjustment: $recipe.stemBalance) { adjustment in
                var draft = recipe
                draft.stemBalance = adjustment
                preview?(draft)
            }
            if !recipe.autoEQ {
                ManualEQControls(bands: $recipe.manualEQ) { bands in
                    var draft = recipe
                    draft.manualEQ = bands
                    preview?(draft)
                }
            }
            Toggle("Noise Reduction", isOn: Binding(get: { recipe.noiseReductionDB != nil }, set: {
                recipe.noiseReductionDB = $0 ? Recipe.defaultNoiseReductionDB : nil
            }))
            .toggleStyle(.checkbox)
            .help("Reduce steady noise. Use a noise-only passage to match the recording’s noise floor.")
            if let amount = recipe.noiseReductionDB {
                Stepper("Maximum reduction · \(amount) dB", value: Binding(get: {
                    recipe.noiseReductionDB ?? Recipe.defaultNoiseReductionDB
                }, set: { recipe.noiseReductionDB = $0 }), in: Recipe.noiseReductionRange)
                    .controlSize(.small)
                    .font(.callout)
            }
        }
    }
}

struct RepairSettings: View {
    @Bindable var model: RepairModel
    var body: some View {
        Form {
            Section("Queue") {
                Toggle(RepairModel.reopenQueueLabel, isOn: $model.reopenQueueOnLaunch)
                    .toggleStyle(.checkbox)
                    .help("Turn this off to start with an empty queue each time you open Audio Repair.")
            }
            Section("Default Repairs") {
                RecipeControls(recipe: Binding(get: { model.queue.defaults }, set: { model.setDefaults($0) }))
            }
            Section("Local Audio Engine") {
                let configured = model.worker.isConfigured
                Label(configured ? "Swift Worker Available" : "Swift Worker Missing",
                      systemImage: configured ? "checkmark.circle" : "exclamationmark.circle")
                    .foregroundStyle(.secondary)
                Text(model.workspacePath).textSelection(.enabled)
                    .help("Workspace for the Apollo and Demucs model files.")
                Button("Choose Workspace…") {
                    if let url = FilePanels.chooseFolder() { model.workspacePath = url.path }
                }
                .disabled(model.isBusy)
            }
        }
        .formStyle(.grouped)
        .frame(width: 515)
        .padding()
    }
}
