import AudioRepairCore
import SwiftUI

struct DeliveryControls: View {
    let model: RepairModel
    let recording: Recording
    let locked: Bool
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            options
            if let warning = recording.videoTimingWarning {
                videoTimingOverride(warning)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recording-delivery")
    }

    private var options: some View {
        let folder = recording.outputFolder(queueDestination: model.queue.destination)
        let folderName = recording.output == nil && model.queue.destination == nil
            ? "Beside original" : (folder.lastPathComponent.isEmpty ? folder.path : folder.lastPathComponent)
        return DisclosureGroup(isExpanded: $expanded.withoutExpansionAnimation) {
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
            .toggleStyle(.checkbox)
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
}
