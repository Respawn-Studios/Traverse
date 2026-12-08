import AppKit
@_spi(ApplicationOwnership) import CloudStorage
import ExplorerCore
import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

@MainActor enum CloudUploadPresentation {
    enum Result<Single: Sendable, Page: Sendable>: Sendable {
        case single(Single, Page?)
        case group(CloudUploadGroupReport, Page?)
    }

    static func observe<Selection>(_ files: [URL], from offer: BrowserLocalCopyOffer?, in browser: BrowserViewController,
                                   excluding initialRoots: [URL], whileCurrent: () -> Bool,
                                   inspecting: (URL, [URL], FileAccessLifetimes, FileOperationSelection?, FileEntry?) async throws -> Selection)
        async throws -> [Selection] {
        var selections: [Selection] = []
        for file in files {
            try offer?.requireCurrent()
            try Task.checkCancellation()
            guard whileCurrent() else { throw CancellationError() }
            let roots = Array(Set(initialRoots + browser.chosenCloudRoots))
            guard !KnownCloudLocation.contains(file, including: roots) else {
                throw BrowserLocalCopyOffer.Changed(message: "Choose resident files stored on this Mac.")
            }
            let row = offer?.listedRow(for: file)
            let folderAccess: [FolderAccessLease] = if row != nil { await browser.accessLifetime(for: [file]).leases } else { [] }
            try offer?.requireCurrent()
            guard whileCurrent() else { throw CancellationError() }
            let lease = try await FolderAccessLease.acquireWithoutMaterializing(file)
            try offer?.requireCurrent()
            guard whileCurrent() else { throw CancellationError() }
            let access = FileAccessLifetimes(leases: (offer?.access.leases ?? []) + folderAccess + [lease])
            let checked = try await inspecting(lease.url, Array(Set(roots + browser.chosenCloudRoots)), access,
                offer?.observation, row)
            selections.append(checked)
        }
        try offer?.requireCurrent()
        guard whileCurrent() else { throw CancellationError() }
        return selections
    }

    static func confirmsAdditiveUpload(in browser: BrowserViewController, connectionKey: String? = nil) -> Bool {
        browser.settings.cloudPreferences.confirmsAdditiveUploads(for: connectionKey)
    }

    static func review(_ names: [String], bytes: [Int], destination: String, in browser: BrowserViewController,
                       window: NSWindow, kind: FileUploadGroupReview.Destination = .cloud,
                       connectionKey: String? = nil) async -> Bool {
        #if DEBUG
        if browser.isControlledVerification, let prompt = browser.operationNamePrompt {
            return await prompt("Upload Files", destination) != nil
        }
        #endif
        if !confirmsAdditiveUpload(in: browser, connectionKey: connectionKey) {
            return true
        }
        return await FileUploadGroupReview.choose(names: names, bytes: UInt64(bytes.reduce(0, +)),
            destination: destination, in: window, kind: kind)
    }

    static func reviewFolder(_ suggestedName: String, names: [String], bytes: Int, title: String, destination: String,
                             in browser: BrowserViewController, window: NSWindow, copying: Bool = false,
                             sharingNotice: String? = nil, includesSubfolders: Bool = false,
                             connectionKey: String? = nil,
                             acceptsName: @escaping (String) -> Bool) async -> String? {
        #if DEBUG
        if browser.isControlledVerification, let prompt = browser.operationNamePrompt { return await prompt(title, suggestedName) }
        #endif
        if !confirmsAdditiveUpload(in: browser, connectionKey: connectionKey), acceptsName(suggestedName) {
            return suggestedName
        }
        let list = names.map { String($0.prefix(100)) }.joined(separator: "\n")
        let verb = copying ? "copy" : "upload"
        let item = includesSubfolders ? "items" : "files"
        var message = if names.isEmpty { "Create an empty folder in \(destination)." }
            else { "Create a folder in \(destination) and \(verb) these \(item) (\(FileSizeText.string(Int64(bytes)))). Completed \(item) stay there if the transfer stops." }
        if let sharingNotice { message += " " + sharingNotice }
        if !list.isEmpty { message += "\n\n" + list }
        return await NativeTextInputSheet(title: title, confirmTitle: copying ? "Copy Folder" : "Upload Folder", message: message,
            initial: suggestedName, fieldLabel: "Folder name", validate: { acceptsName($0) ? nil : "Enter a valid folder name." })
            .choose(in: window)
    }

    static func resolveSingleUploadName(
        suggestedName: String,
        title: String,
        detail: String,
        fieldLabel: String,
        confirmTitle: String,
        in browser: BrowserViewController,
        window: NSWindow,
        connectionKey: String? = nil,
        hasConflict: Bool = false,
        invalidNameMessage: String = "Enter a valid filename.",
        acceptsName: @escaping (String) -> Bool,
        verificationName: String? = nil
    ) async -> String? {
        if let verificationName { return verificationName }
        if let prompt = browser.operationNamePrompt {
            return await prompt(title, suggestedName)
        }
        if !hasConflict, !confirmsAdditiveUpload(in: browser, connectionKey: connectionKey), acceptsName(suggestedName) {
            return suggestedName
        }
        return await NativeTextInputSheet(
            title: title,
            confirmTitle: confirmTitle,
            message: detail,
            initial: suggestedName,
            fieldLabel: fieldLabel,
            validate: { acceptsName($0) ? nil : invalidNameMessage }
        ).choose(in: window)
    }

    static func message(for report: CloudUploadGroupReport, reviewName: String, copying: Bool = false) -> (message: String, review: Bool) {
        let count = "Verified \(report.verified.formatted()) of \(report.total.formatted()) \(copying ? "items" : "uploads")."
        switch report.stop {
        case nil: return (count, false)
        case .cancelled: return (count + (copying ? " Copy stopped." : " Upload stopped."), false)
        case .refused(let name, let reason):
            return (count + " “\(name)” could not be \(copying ? "copied" : "uploaded"). " + reason, false)
        case .unconfirmed(let name): return (count + " Check “\(name)” in \(reviewName) before trying again.", true)
        case .localRecord(let name): return (count + " A local record for “\(name)” remains in \(reviewName).", true)
        case .savedUnderDifferentName(let requested, let actual, let retained):
            let message = count + " The server used “\(actual)” for “\(requested)”."
            return retained ? (message + " Check \(reviewName) for the local record.", true) : (message, false)
        }
    }
}
