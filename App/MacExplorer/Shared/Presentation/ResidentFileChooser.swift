import AppKit

/// Explicitly selected local files. The eventual reader checks each item's
/// native identity and residency under a no-materialization policy.
@MainActor enum ResidentFileChooser {
    static func choose(in parent: NSWindow, prompt: String, message: String) async -> URL? {
        await chooseFiles(in: parent, prompt: prompt, message: message, allowsMultiple: false)?.first
    }

    static func chooseFiles(in parent: NSWindow, prompt: String, message: String, allowsMultiple: Bool) async -> [URL]? {
        await choose(in: parent, prompt: prompt, message: message, files: true, allowsMultiple: allowsMultiple)
    }

    static func chooseFolder(in parent: NSWindow, prompt: String, message: String) async -> URL? {
        await choose(in: parent, prompt: prompt, message: message, files: false, allowsMultiple: false)?.first
    }

    private static func choose(in parent: NSWindow, prompt: String, message: String,
                               files: Bool, allowsMultiple: Bool) async -> [URL]? {
        guard !Task.isCancelled, parent.attachedSheet == nil else { return nil }
        let panel = NSOpenPanel()
        panel.prompt = prompt
        panel.message = message
        panel.canChooseFiles = files
        panel.canChooseDirectories = !files
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = allowsMultiple
        panel.resolvesAliases = false
        panel.canDownloadUbiquitousContents = false
        panel.canResolveUbiquitousConflicts = false
        let response = await withTaskCancellationHandler {
            await panel.beginSheetModal(for: parent)
        } onCancel: { Task { @MainActor in panel.cancel(nil) } }
        return response == .OK && !Task.isCancelled ? panel.urls : nil
    }
}
