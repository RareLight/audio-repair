import AppKit
import AudioRepairCore
import SwiftUI

struct RepairWindow: View {
    let model: RepairModel
    @AppStorage("previewTimelineDisplay") private var timelineDisplay = TimelineDisplay.timeline
    @State private var selection: Set<UUID> = []
    @State private var dropActive = false
    @State private var artwork = TimelineArtwork()
    @State private var canFitRepairInspector = false
    @State private var prefersRepairInspector = false

    var body: some View {
        VStack(spacing: 0) {
            workspace
            Divider()
            batchBar.background(.bar)
        }
        .onGeometryChange(for: Bool.self) { $0.size.width >= 1240 } action: {
            canFitRepairInspector = $0
        }
        .onChange(of: artworkSelection, initial: true) { _, selection in
            artwork.prepare(selection.takes, mode: selection.mode, allowsParallel: selection.allowsParallel,
                            updating: selection.updating, worker: model.worker)
        }
        .onDisappear { artwork.stop() }
    }

    private var workspace: some View {
        NavigationSplitView {
            queue
                .navigationSplitViewColumnWidth(min: 205, ideal: 252, max: 345)
        } detail: {
            if let recording = model.selected {
                RecordingDetail(model: model, recording: recording, artwork: artwork, plotKey: plotKey,
                                timelineDisplay: $timelineDisplay, isRepairInspectorPresented: repairInspector)
                    .id(recording.id)
            } else {
                ContentUnavailableView {
                    Label("Add a Recording", systemImage: "waveform")
                } description: {
                    Text("Drop whole-show recordings here or choose files from Finder.")
                } actions: {
                    Button("Add Files or Folder…") { model.add(FilePanels.importFiles()) }
                        .controlSize(.large)
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Add Files", systemImage: "plus") { model.add(FilePanels.importFiles()) }
                    .help("Add files or a folder")
            }
            if repairInspectorAvailable {
                ToolbarItem(placement: .primaryAction) {
                    Button("Repair Inspector", systemImage: "sidebar.right") {
                        prefersRepairInspector.toggle()
                    }
                    .accessibilityAddTraits(prefersRepairInspector ? .isSelected : [])
                    .help(prefersRepairInspector ? "Hide Repair Inspector" : "Show Repair Inspector")
                }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty else { return false }
            model.add(files)
            return true
        } isTargeted: { dropActive = $0 }
        .overlay {
            if dropActive {
                RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, lineWidth: 3)
                    .padding(4).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .onChange(of: selection) {
            if !selection.contains(model.queue.selected ?? UUID()) { model.select(selection.first) }
        }
        .onChange(of: model.queue.selected, initial: true) {
            if let current = model.queue.selected {
                if !selection.contains(current) { selection = [current] }
            } else if !selection.isEmpty {
                selection.removeAll()
            }
        }
        .alert("Audio Repair", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") { model.error = nil }
        } message: {
            Text(model.error ?? "")
        }
    }

    private var repairInspectorAvailable: Bool {
        canFitRepairInspector && model.selected?.track != nil && model.selected?.receipt == nil
    }

    private var repairInspector: Binding<Bool> {
        Binding(get: { repairInspectorAvailable && prefersRepairInspector }, set: { presented in
            if repairInspectorAvailable { prefersRepairInspector = presented }
        })
    }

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

    private var plotKey: TimelineArtwork.Key? {
        guard let mode = timelineDisplay.mode, let take = model.previewArtworkTakes.first else { return nil }
        return TimelineArtwork.Key(take: take, mode: mode)
    }

    private var queue: some View {
        List(selection: $selection) {
            Section("Queue") {
                ForEach(model.queue.recordings) { item in
                    HStack(spacing: 9) {
                        Toggle(isOn: Binding(get: { item.included }, set: { included in
                            model.edit(item.id) { $0.included = included }
                        })) { Text("Include \(item.name)") }
                            .toggleStyle(.checkbox)
                            .labelsHidden()
                            .disabled(model.frozen.contains(item.id) || item.receipt != nil || item.attempt != nil)
                            .help(item.included ? "Hold for later" : "Include in batch")
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.name).lineLimit(1)
                            Text(status(for: item)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .help(item.path)
                        Spacer(minLength: 2)
                        if item.receipt != nil { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityHidden(true) }
                        if model.active == item.id { ProgressView().controlSize(.small).accessibilityHidden(true) }
                    }
                    .padding(.vertical, 4)
                    .tag(item.id)
                }
            }
        }
        .listStyle(.sidebar)
        .onDeleteCommand { for id in selection { model.remove(id) } }
        .contextMenu(forSelectionType: UUID.self) { items in
            if !items.isEmpty {
                Button("Include") { changeInclusion(items, to: true) }
                Button("Hold") { changeInclusion(items, to: false) }
                Divider()
                if items.count == 1, let id = items.first, let item = model.queue.recordings.first(where: { $0.id == id }) {
                    Button("Reveal Original") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)]) }
                    if let receipt = item.receipt {
                        Button("Reveal Output") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: receipt.path)]) }
                        Button("Queue Again") { model.enqueueAgain(item) }
                    }
                }
                Button("Remove from Queue") { for id in items { model.remove(id) } }
                    .disabled(items.contains(where: { id in model.frozen.contains(id) ||
                        model.queue.recordings.first(where: { $0.id == id })?.attempt != nil }))
            }
        }
    }

    private func status(for item: Recording) -> String {
        if model.active == item.id { return model.stopping ? "Stopping…" : "Processing" }
        if item.receipt != nil { return "Finished" }
        if item.reviewRequired { return "Publication Needs Review" }
        if item.attempt != nil { return "Checking Interrupted Export" }
        if item.inspection == nil, item.importIssue == nil { return "Waiting for Inspection" }
        if item.blocker != nil || item.exportIssue != nil { return "Needs Attention" }
        if model.frozen.contains(item.id) { return "In This Batch" }
        return item.included ? "Ready" : "Held"
    }

    private func changeInclusion(_ ids: Set<UUID>, to included: Bool) {
        for id in ids where model.queue.recordings.first(where: { $0.id == id })?.receipt == nil {
            model.edit(id) { $0.included = included }
        }
    }

    private var batchBar: some View {
        HStack(spacing: 14) {
            Menu {
                Button("Save Beside Originals") { model.setDestination(nil) }
                Button("Choose Folder…") {
                    if let url = FilePanels.chooseFolder() { model.setDestination(url) }
                }
            } label: {
                Label {
                    Text(model.queue.destination.map { URL(fileURLWithPath: $0).lastPathComponent }
                         ?? "Save Beside Originals")
                        .lineLimit(1)
                } icon: {
                    Image(systemName: "folder")
                }
            }
            .frame(maxWidth: 195, alignment: .leading)
            .help(destinationHelp)
            .disabled(model.isBusy)
            Spacer(minLength: 0)
            PlaybackStatusBar(model: model, artwork: artwork, plotKey: plotKey)
                .frame(maxWidth: 255)
            Spacer(minLength: 0)
            if model.isBusy {
                let step = model.stopping ? "Stopping…" : model.exportMessage ?? "Processing"
                FooterProgress(title: step, label: "Queue progress", fraction: model.exportFraction,
                               titleIdentifier: "queue-step")
                    .frame(width: 205)
                Button("Stop Batch", role: .cancel) { model.stopBatch() }.disabled(model.stopping)
                    .fixedSize().layoutPriority(1)
            } else {
                Button(model.readyCount == 1 ? "Process 1 Item" : "Process \(model.readyCount) Items") { model.startBatch() }
                    .buttonStyle(.borderedProminent)
                    .fixedSize().layoutPriority(1)
                    .disabled(model.readyCount == 0)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
    }

    private var destinationHelp: String {
        let destination = model.queue.destination ?? "Save Beside Originals"
        guard let issue = model.importNotes, !model.isBusy else { return destination }
        return "\(destination)\n\(issue)"
    }
}
