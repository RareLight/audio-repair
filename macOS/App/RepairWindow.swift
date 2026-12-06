import AppKit
import AudioRepairCore
import SwiftUI

struct RepairWindow: View {
    let model: RepairModel
    @State private var selection: Set<UUID> = []
    @State private var dropActive = false

    var body: some View {
        NavigationSplitView {
            queue
                .navigationSplitViewColumnWidth(min: 205, ideal: 252, max: 345)
        } detail: {
            if let recording = model.selected {
                RecordingDetail(model: model, recording: recording)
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
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider()
                batchBar.background(.bar)
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Add Files", systemImage: "plus") { model.add(FilePanels.importFiles()) }
                    .help("Add files or a folder")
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
        if model.active == item.id { return model.stopping ? "Stopping…" : model.exportMessage ?? "Processing" }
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
            .frame(maxWidth: 235, alignment: .leading)
            .help(model.queue.destination ?? "Save Beside Originals")
            .disabled(model.isBusy)
            if let issue = model.importNotes, !model.isBusy {
                Text(issue).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).help(issue)
            }
            Spacer()
            if model.isBusy {
                if let fraction = model.exportFraction {
                    ProgressView(value: fraction).frame(width: 105).accessibilityLabel("Current export progress")
                }
                Text(model.stopping ? "Stopping…" : model.exportMessage ?? "Processing")
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).help(model.stopping ? "Stopping…" : model.exportMessage ?? "Processing")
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
        .padding(.vertical, 10)
    }
}
