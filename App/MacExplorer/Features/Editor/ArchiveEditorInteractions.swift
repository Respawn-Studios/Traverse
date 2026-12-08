import AppKit
import FileOperations

/// UI decisions and the existing application mutation queue. Filesystem
/// authority remains in the concrete archive reader and FileOperations plans.
@MainActor struct ArchiveEditorInteractions {
    var acquireMutation: () async throws -> UUID
    var finishMutation: (UUID) -> Void
    var requireUnreferenced: (URL) async throws -> Void
    var confirmReload: (NSWindow, Bool) async -> Bool
    var chooseArchiveCopyName: (NSWindow, URL) async -> String?
    var chooseTextCopy: (NSWindow, String) async -> EditorSaveDestination?
    var publishTextCopy: (TextDocumentValue, UUID, EditorSaveDestination, NSWindow) async throws -> LocalTextSaveAsResult
    var showResult: (UUID) -> Void
    var chooseClose: (NSWindow, TextDocumentState.CloseDisposition, Bool) async -> EditorCloseChoice
    var publish: (RecoverableOperationResult, URL?) -> Void
    var archiveWriteCloudRoots: () -> [URL] = { [] }

    static func chooseArchiveCopyName(in window: NSWindow, source: URL) async -> String? {
        let format = ArchiveActionNames.formatName(for: source)
        return await EditorCopyNameChooser.choose(in: window, title: "Save an edited " + format + " copy",
            detail: "The copy will be saved beside the original archive. Existing files are kept. This editor will follow the new copy.",
            name: ArchiveActionNames.editedCopyName(source), label: "Archive copy name", action: "Save Copy")
    }
}

@MainActor enum EditorCopyNameChooser {
    enum Decision {
        case named(String)
        case otherFolder
    }

    static func choose(in window: NSWindow, title: String, detail: String, name: String,
                       label: String, action: String) async -> String? {
        guard case .named(let chosen) = await choose(in: window, title: title, detail: detail,
            name: name, label: label, action: action, offersOtherFolder: false) else { return nil }
        return chosen
    }

    static func choose(in window: NSWindow, title: String, detail: String, name: String,
                       label: String, action: String, offersOtherFolder: Bool) async -> Decision? {
        guard !Task.isCancelled, window.attachedSheet == nil else { return nil }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        let field = NSTextField(string: name)
        let width = InterfaceMetrics.points(320)
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.frame = .init(x: 0, y: 0, width: width, height: 24)
        field.widthAnchor.constraint(equalToConstant: width).isActive = true
        field.setAccessibilityLabel(label)
        alert.accessoryView = field
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "Cancel")
        if offersOtherFolder { alert.addButton(withTitle: "Choose Another Folder…") }
        alert.window.initialFirstResponder = field
        let response = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            }
        } onCancel: {
            Task { @MainActor in
                if window.attachedSheet === alert.window { window.endSheet(alert.window, returnCode: .cancel) }
            }
        }
        guard !Task.isCancelled else { return nil }
        if response == .alertFirstButtonReturn {
            field.validateEditing()
            return .named(field.stringValue)
        }
        return offersOtherFolder && response == .alertThirdButtonReturn ? .otherFolder : nil
    }
}
