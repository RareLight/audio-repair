import AppKit
import AudioRepairCore
import SwiftUI

@main
struct AudioRepairApp: App {
    @NSApplicationDelegateAdaptor(RepairAppDelegate.self) private var delegate
    private var model: RepairModel { delegate.model }

    var body: some Scene {
        Window("Audio Repair", id: "main") {
            RepairWindow(model: model)
                .frame(minWidth: 690, minHeight: 445)
                .task { await model.start() }
        }
        .defaultSize(width: 970, height: 610)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Add Files or Folder…") { model.add(FilePanels.importFiles()) }
                    .keyboardShortcut("o")
            }
            CommandMenu("Processing") {
                Button("Process Queue") { model.startBatch() }
                    .keyboardShortcut(.return, modifiers: [.command])
                    .disabled(model.isBusy || model.readyCount == 0)
                Button("Stop Batch") { model.stopBatch() }
                    .disabled(!model.isBusy || model.stopping)
            }
        }

        Settings {
            RepairSettings(model: model)
        }
    }
}

@MainActor
enum FilePanels {
    static func importFiles() -> [URL] {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        return panel.runModal() == .OK ? panel.urls : []
    }

    static func chooseFolder(prompt: String = "Choose") -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = prompt
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func locate() -> URL? {
        let panel = NSOpenPanel()
        panel.prompt = "Locate"
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func chooseOutput(for item: Recording, queueDestination: String?) -> URL? {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.directoryURL = item.outputFolder(queueDestination: queueDestination)
        panel.nameFieldStringValue = item.output.map { URL(fileURLWithPath: $0).lastPathComponent }
            ?? (URL(fileURLWithPath: item.path).deletingPathExtension().lastPathComponent
                + ".repaired." + item.delivery.rawValue)
        panel.message = "Choose an output file. Audio Repair keeps any existing file."
        panel.allowedContentTypes = [.init(filenameExtension: item.delivery.rawValue) ?? .data]
        return panel.runModal() == .OK ? panel.url : nil
    }
}
