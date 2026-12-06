import AppKit

@MainActor
final class RepairAppDelegate: NSObject, NSApplicationDelegate {
    lazy var model = RepairModel()
    private var confirmingQuit = false
    private var quitting = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if quitting { return .terminateLater }
        guard !confirmingQuit else { return .terminateCancel }
        if model.queue.recordings.count <= 1 {
            return finishQuitting(sender)
        }
        confirmingQuit = true
        defer { confirmingQuit = false }

        let alert = NSAlert()
        alert.messageText = "Quit Audio Repair?"
        alert.informativeText = model.isBusy
            ? "Processing will stop. With reopening turned off, the next launch starts with an empty queue."
            : "With reopening turned off, the next launch starts with an empty queue."
        alert.addButton(withTitle: "Quit").keyEquivalent = "\r"
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"

        let reopen = NSButton(checkboxWithTitle: RepairModel.reopenQueueLabel, target: nil, action: nil)
        reopen.state = model.reopenQueueOnLaunch ? .on : .off
        reopen.sizeToFit()
        alert.accessoryView = reopen

        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        model.reopenQueueOnLaunch = reopen.state == .on
        return finishQuitting(sender)
    }

    private func finishQuitting(_ sender: NSApplication) -> NSApplication.TerminateReply {
        quitting = true
        Task {
            await model.prepareToQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
