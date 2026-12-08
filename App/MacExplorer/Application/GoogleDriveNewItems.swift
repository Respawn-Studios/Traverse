import AppKit
@_spi(ApplicationOwnership) import CloudStorage
import ExplorerCore
import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

/// The Drive tab and the Development connection window use the same review,
/// selected local-file checks, and one new provider ID for each publication.
@MainActor enum GoogleDriveNewItems {
    enum Kind: Equatable {
        case folder, textFile

        var isFolder: Bool { self == .folder }
    }

    static let maximumUploadCount = GoogleDriveLocalUpload.maximumGroupCount

    enum UploadOutcome {
        case file(GoogleDriveCopyOutcome)
        case group(UploadGroup)
        case folder(GoogleDriveFolderUploadOutcome)
    }

    struct UploadGroup {
        let count: Int
        var outcomes: [GoogleDriveCopyOutcome] = []
        var interruption: String? = nil

        var verifiedIDs: Set<String> {
            Set(outcomes.compactMap { outcome in
                if case .created(let id, _, _) = outcome { return id }
                return nil
            })
        }

        var message: String {
            let verified = verifiedIDs.count
            if verified == count {
                return "\(verified.formatted()) files verified in Google Drive."
                    + (requiresReview ? " Open Review Drive Activity for local records." : "")
            }
            let prefix = "\(verified.formatted()) of \(count.formatted()) files verified in Google Drive."
            if let interruption { return prefix + " " + interruption }
            if let last = outcomes.last { return prefix + " " + GoogleDriveNewItems.message(for: last) }
            return prefix
        }

        var requiresReview: Bool { outcomes.contains(where: GoogleDriveNewItems.requiresReview) }

        mutating func stop(_ error: any Error) {
            interruption = Task.isCancelled || error is CancellationError ? "Upload stopped."
                : (error as? BrowserLocalCopyOffer.Changed)?.message
                    ?? (error as? GoogleDriveFailure)?.userMessage ?? (error as? FileOperationFailure)?.userMessage
                    ?? GoogleDriveFailure.serviceUnavailable.userMessage
        }
    }

    @MainActor struct Target {
        let page: GoogleDriveFolderPage
        let session: GoogleDriveSession
        let parent: NSWindow
        let isCurrent: @MainActor () -> Bool
        let report: @MainActor (_ message: String, _ progress: BrowserViewController.StatusContextProgress?) -> Void
        var confirmsAdditiveUpload = false
        var allowsNestedUpload: Bool { page.showsAccountDrive && !page.isSharedDriveBrowser }
        #if DEBUG
        var nameReviewForVerification: (name: String, history: GoogleDriveCopyHistory)?
        #endif

        func requireCurrent() throws {
            try Task.checkCancellation()
            let presents: Bool
            #if DEBUG
            presents = nameReviewForVerification != nil || (parent.isVisible && parent.isKeyWindow)
            #else
            presents = parent.isVisible && parent.isKeyWindow
            #endif
            guard presents, parent.attachedSheet == nil, isCurrent() else {
                throw GoogleDriveFailure.changed
            }
        }

        func receiptStore() throws -> GoogleDriveCopyHistory {
            #if DEBUG
            if let nameReviewForVerification { return nameReviewForVerification.history }
            #endif
            guard let state = AppStorageLocations.stateDirectory else { throw GoogleDriveFailure.receiptUnavailable }
            return GoogleDriveCopyHistory(stateDirectory: state)
        }

        var folderName: String { page.path.map(GoogleDriveFolderLocation.visibleName).joined(separator: " › ") }
    }

    static func create(_ kind: Kind, to target: Target) async throws -> GoogleDriveCopyOutcome? {
        try target.requireCurrent()
        let history = try target.receiptStore()
        let folder = kind.isFolder
        let detail = "The new \(folder ? "folder" : "file") will be inside \(target.folderName) and inherit its sharing settings."
            + (folder ? "" : " " + FilenamePrompt.newFileInstructions)
            + (target.page.isSharedDriveBrowser ? " Other people with access to the Shared Drive may see it." : "")
        var reviewedName: String?
        #if DEBUG
        reviewedName = target.nameReviewForVerification?.name
        #endif
        if reviewedName == nil {
            reviewedName = await EditorCopyNameChooser.choose(in: target.parent,
                title: folder ? "New Google Drive Folder" : "New Google Drive File", detail: detail,
                name: folder ? "Untitled Folder" : FilenamePrompt.newFileDefaultName, label: folder ? "Folder name" : "File name",
                action: folder ? "Create Folder" : "Create File")
        }
        guard let name = reviewedName else { return nil }
        try target.requireCurrent()
        guard GoogleDriveCopyHistory.validName(name) else { throw GoogleDriveFailure.invalidCopyName }
        target.report(folder ? "Creating the Google Drive folder…" : "Creating the Google Drive file…", nil)
        if folder { return try await target.session.createFolder(named: name, in: target.page, history: history) }
        return try await target.session.createTextFile(named: name, in: target.page, history: history)
    }

    static func publishDraft(_ contents: TextDocumentValue, suggestedName: String, to target: Target,
                             history: GoogleDriveCopyHistory) async throws -> GoogleDriveCopyOutcome? {
        try target.requireCurrent()
        var reviewedName: String?
        #if DEBUG
        reviewedName = target.nameReviewForVerification?.name
        #endif
        if reviewedName == nil {
            reviewedName = await chooseDraftName(suggestedName, in: target.parent, folderName: target.folderName,
                sharedDrive: target.page.isSharedDriveBrowser)
        }
        guard let name = reviewedName else { return nil }
        try target.requireCurrent()
        return try await target.session.publishNewTextCopy(contents, named: name, in: target.page, history: history,
            confirming: { (try? target.requireCurrent()) != nil })
    }

    static func chooseDraftName(_ suggested: String, in owner: NSWindow, folderName: String, sharedDrive: Bool = false) async -> String? {
        let details = "Create a new file in \(folderName). It inherits the folder’s sharing settings, and your draft stays in this editor."
            + (sharedDrive ? " Other people with access to the Shared Drive may see it." : "")
        return await EditorCopyNameChooser.choose(in: owner, title: "Publish a New Google Drive Copy",
            detail: details, name: suggested, label: "Google Drive copy name", action: "Publish Copy")
    }

    static func copyEarlierVersion(_ id: String, from report: GoogleDriveVersionHistory, to target: Target) async throws -> GoogleDriveCopyOutcome? {
        try target.requireCurrent()
        guard report.canCopyAsNewFile(id) else { throw GoogleDriveFailure.unsupportedItem }
        let suggested = CloudVersionPresentation.suggestedDownloadName(for: report.fileName)
        let initial = GoogleDriveCopyHistory.validName(suggested) ? suggested : "Earlier Version Copy"
        var reviewedName: String?
        #if DEBUG
        reviewedName = target.nameReviewForVerification?.name
        #endif
        if reviewedName == nil {
            let sheet = NativeTextInputSheet(title: "Copy Earlier Google Drive Version", confirmTitle: "Create Copy",
                message: "Create a separate file in \(target.folderName) from this earlier version. It inherits the folder’s sharing settings.",
                initial: initial, fieldLabel: "Copy name") { name in
                    if !GoogleDriveCopyHistory.validName(name) { return "Enter a valid single filename." }
                    if name.utf8.elementsEqual(report.fileName.utf8) { return "Choose a different name for the copy." }
                    return nil
                }
            reviewedName = await sheet.choose(in: target.parent)
            if !Task.isCancelled, sheet.isReturningKeyFocus { target.parent.makeKeyAndOrderFront(nil) }
        }
        guard let name = reviewedName else { return nil }
        try target.requireCurrent()
        let history = try target.receiptStore()
        target.report("Checking and copying the earlier version…", nil)
        return try await target.session.copyEarlierVersion(id: id, from: report, in: target.page, named: name, history: history) {
            (try? target.requireCurrent()) != nil
        }
    }

    static func duplicate(_ item: GoogleDriveSelectedItem, in target: Target) async throws -> GoogleDriveCopyOutcome? {
        try target.requireCurrent()
        let name = item.name as NSString
        let suffix = name.pathExtension.isEmpty ? "" : "." + name.pathExtension
        let suggested = name.deletingPathExtension + " copy" + suffix
        let initial = GoogleDriveCopyHistory.validName(suggested) ? suggested : "Drive Copy"
        let detail = "Copy the data from \(GoogleDriveFolderLocation.visibleName(item.name)) into a new file in \(target.folderName). "
            + "The new file inherits that folder’s sharing settings."
        let nameSheet = NativeTextInputSheet(title: "Duplicate Google Drive File", confirmTitle: "Create Copy",
            message: detail, initial: initial, fieldLabel: "Copy name") { name in
                if !GoogleDriveCopyHistory.validName(name) { return "Enter a valid single filename." }
                if name.utf8.elementsEqual(item.name.utf8) { return "Choose a different name for the copy." }
                return nil
            }
        guard let chosen = await nameSheet.choose(in: target.parent) else { return nil }
        try target.requireCurrent()
        target.report("Copying the checked Google Drive file…", nil)
        return try await target.session.duplicateFile(id: item.id, named: chosen, in: target.page, history: target.receiptStore())
    }

    static func copyFolder(_ item: GoogleDriveSelectedItem, in target: Target,
        to destination: (page: GoogleDriveFolderPage, otherAccount: GoogleDriveSession?)? = nil) async throws -> GoogleDriveFolderUploadOutcome? {
        try target.requireCurrent()
        let history = try target.receiptStore()
        let reviewed = if let destination, let receiver = destination.otherAccount {
            try await target.session.inspectFolderCopyToOtherAccount(id: item.id, from: target.page, to: destination.page, using: receiver)
        } else if let destination {
            try await target.session.inspectFolderCopyToOtherBrowser(id: item.id, from: target.page, to: destination.page)
        } else { try await target.session.inspectFolderDuplicate(id: item.id, in: target.page) }
        try target.requireCurrent()
        let suggested = reviewed.requiresDifferentName ? reviewed.name + " copy" : reviewed.name
        let initial = GoogleDriveCopyHistory.validName(suggested) ? suggested : "Drive Folder Copy"
        let count = reviewed.fileCount
        let contents = count == 0 ? "This folder is empty."
            : "Create a separate folder with \(count.formatted()) \(count == 1 ? "file" : "files") (\(FileSizeText.string(reviewed.logicalBytes)))."
        let receivingPage = destination?.page ?? target.page
        let folder = receivingPage.path.map(GoogleDriveFolderLocation.visibleName).joined(separator: " › ")
        let detail: String
        if destination?.otherAccount != nil {
            let from = target.page.accountNickname ?? target.page.accountDisplayName ?? "the source Google Drive account"
            let to = receivingPage.accountNickname ?? receivingPage.accountDisplayName ?? "the receiving Google Drive account"
            detail = "\(contents) Copy from \(from) to \(to) in \(folder). New items inherit the receiving folder’s sharing settings."
        } else {
            detail = contents + " New items inherit sharing from \(folder)."
        }
        let title = destination == nil ? "Duplicate Google Drive Folder" : "Copy Folder to Other Google Drive Pane"
        var name: String?
        #if DEBUG
        name = target.nameReviewForVerification?.name
        #endif
        if name == nil {
            let sheet = NativeTextInputSheet(title: title, confirmTitle: "Create Copy",
                message: detail, initial: initial, fieldLabel: "Copy name") { name in
                    if !GoogleDriveCopyHistory.validName(name) { return "Enter a valid folder name." }
                    if reviewed.requiresDifferentName, name.utf8.elementsEqual(reviewed.name.utf8) {
                        return "Choose a different name for the copy."
                    }
                    return nil
                }
            name = await sheet.choose(in: target.parent)
        }
        guard let name else { return nil }
        try target.requireCurrent()
        target.report("Copying the checked Google Drive folder…", nil)
        let current: @MainActor @Sendable () -> Bool = { (try? target.requireCurrent()) != nil }
        let report: @Sendable (Int, Int) async -> Void = { completed, total in
            await MainActor.run {
                guard current() else { return }
                target.report("Copying the checked Google Drive folder…", .init(completed: completed, total: total))
            }
        }
        if let destination, let receiver = destination.otherAccount {
            return try await target.session.copyFolderToOtherAccount(reviewed, named: name, from: target.page, to: destination.page,
                using: receiver, history: history, confirming: current, filesVerified: report)
        }
        if let destination {
            return try await target.session.copyFolderToOtherBrowser(reviewed, named: name, from: target.page, to: destination.page,
                history: history, confirming: current, filesVerified: report)
        }
        return try await target.session.duplicateFolder(reviewed, named: name, in: target.page, history: history,
            confirming: current, filesVerified: report)
    }

    static func upload(to target: Target, localFiles: LocalFileSystem, cloudRoots: @escaping @MainActor @Sendable () -> [URL],
                       allowsMultiple: Bool = false, allowsLargeSingleFile: Bool = false,
                       offer: BrowserLocalCopyOffer? = nil, allowsDroppedFolder: Bool = false,
                       requiringVacantName: Bool = false) async throws -> UploadOutcome? {
        let requireCurrent: @MainActor @Sendable () throws -> Void = {
            try offer?.requireCurrent()
            try target.requireCurrent()
        }
        try requireCurrent()
        let history = try target.receiptStore()
        let initialRoots = cloudRoots()
        let urls: [URL]
        if let offer { urls = offer.urls }
        else {
            let detail = if allowsMultiple && allowsLargeSingleFile {
                "Choose one local file up to 64 MiB, or up to four local files of 4 MiB each."
            } else if allowsMultiple { "Choose up to four local files of 4 MiB each." }
            else { "Choose one local file up to 4 MiB." }
            guard let chosen = await ResidentFileChooser.chooseFiles(in: target.parent, prompt: "Review Upload",
                message: detail, allowsMultiple: allowsMultiple) else { return nil }
            urls = chosen
        }
        try requireCurrent()
        guard !urls.isEmpty else { return nil }
        if urls.count > (allowsMultiple ? maximumUploadCount : 1) {
            return .group(.init(count: urls.count, interruption: "Choose a smaller selection to upload."))
        }
        let roots = Array(Set(initialRoots + cloudRoots()))
        var files: [LocalUpload] = []
        for url in urls {
            guard url.isFileURL, !KnownCloudLocation.contains(url, including: roots + cloudRoots()) else {
                throw GoogleDriveFailure.localUploadUnavailable
            }
            let lease = try await FolderAccessLease.acquireWithoutMaterializing(url)
            try requireCurrent()
            let access = FileAccessLifetimes(leases: (offer?.access.leases ?? []) + [lease])
            let currentRoots = Array(Set(roots + cloudRoots()))
            if allowsDroppedFolder, let offer, urls.count == 1 {
                let dropped = try await localFiles.observeGoogleDriveDrop(lease.url, excluding: currentRoots, retaining: access,
                    allowingLargeFile: allowsLargeSingleFile, matching: offer.observation, allowingSubfolders: target.allowsNestedUpload)
                try requireCurrent()
                switch dropped {
                case .file(let selection):
                    files.append(.init(url: lease.url, selection: selection, access: access))
                case .folder(let selection):
                    guard let outcome = try await uploadObservedFolder(selection, source: lease.url, access: access,
                        to: target, localFiles: localFiles, cloudRoots: cloudRoots, history: history,
                        requiringVacantName: requiringVacantName, offer: offer) else { return nil }
                    return .folder(outcome)
                }
                continue
            }
            let selection = try await localFiles.observeGoogleDriveUpload(lease.url,
                excluding: currentRoots, retaining: access,
                allowingLargeFile: allowsLargeSingleFile && urls.count == 1, matching: offer?.observation)
            try requireCurrent()
            files.append(.init(url: lease.url, selection: selection, access: access))
        }
        if files.count > 1 {
            return try await uploadGroup(files, to: target, localFiles: localFiles, cloudRoots: cloudRoots, history: history,
                requireCurrent: requireCurrent)
        }
        guard let file = files.first else { return nil }
        let selection = file.selection
        try requireCurrent()
        let size = FileSizeText.unsigned(UInt64(selection.byteCount))
        let name = GoogleDriveFolderLocation.visibleName(selection.name)
        let detail = "Upload \(name) (\(size)) as a new file in \(target.folderName). "
            + "The upload contains the file’s data and inherits the Drive folder’s sharing settings."
            + (target.page.isSharedDriveBrowser ? " Other people with access to the Shared Drive may see it." : "")
        let confirmedName: String?
        #if DEBUG
        confirmedName = target.nameReviewForVerification?.name
        #else
        confirmedName = nil
        #endif
        let hasConflict = target.page.items.contains { $0.name == selection.name }
        let chosen: String?
        if let confirmedName { chosen = confirmedName }
        else if offer != nil, !hasConflict, !target.confirmsAdditiveUpload, GoogleDriveCopyHistory.validName(selection.name) {
            chosen = selection.name
        } else {
            chosen = await EditorCopyNameChooser.choose(in: target.parent, title: "Upload to Google Drive", detail: detail,
                name: selection.name, label: "Google Drive file name", action: "Upload New File")
        }
        guard let chosen else { return nil }
        try requireCurrent()
        guard !KnownCloudLocation.contains(file.url, including: cloudRoots()) else { throw GoogleDriveFailure.localUploadUnavailable }
        let large = selection.byteCount > GoogleDriveLocalUpload.maximumBytes
        target.report(large ? "Preparing the new upload…" : "Uploading the new file to Google Drive…",
            large ? .init(completed: 0, total: selection.byteCount) : nil)
        let activeCloudRoots: (@MainActor @Sendable () throws -> [URL])? = if target.page.isSharedDriveBrowser { nil }
            else {
                {
                    try offer?.requireCurrent()
                    try Task.checkCancellation()
                    guard target.isCurrent() else { throw GoogleDriveFailure.changed }
                    return cloudRoots()
                }
            }
        let published = try await target.session.uploadLocalFile(selection, named: chosen, in: target.page, history: history,
            using: localFiles, retaining: file.access, requiringVacantName: requiringVacantName, activeCloudRoots: activeCloudRoots,
            uploadedBytes: { completed, total in
                await target.report(completed == total ? "Verifying the uploaded file…" : "Uploading the new file to Google Drive…",
                    .init(completed: completed, total: total))
            })
        return .file(published)
    }

    private struct LocalUpload: Sendable {
        let url: URL
        let selection: GoogleDriveLocalUpload
        let access: FileAccessLifetimes
    }

    static func uploadFolder(to target: Target, localFiles: LocalFileSystem,
                             cloudRoots: @escaping @MainActor @Sendable () -> [URL]) async throws -> GoogleDriveFolderUploadOutcome? {
        try target.requireCurrent()
        let history = try target.receiptStore()
        let scope = target.allowsNestedUpload ? "Choose a local folder with up to four files of 4 MiB each and four subfolders across two levels."
            : "Choose a local folder with up to four files of 4 MiB each and no subfolders."
        guard let source = await ResidentFileChooser.chooseFolder(in: target.parent, prompt: "Review Folder",
            message: scope) else { return nil }
        try target.requireCurrent()
        let roots = cloudRoots()
        guard !KnownCloudLocation.contains(source, including: roots) else { throw GoogleDriveFailure.localFolderUploadUnavailable }
        let lease = try await FolderAccessLease.acquireWithoutMaterializing(source)
        try target.requireCurrent()
        let access = FileAccessLifetimes(leases: [lease])
        let folder = try await localFiles.observeGoogleDriveFolderUpload(lease.url, excluding: Array(Set(roots + cloudRoots())), retaining: access,
            allowingSubfolders: target.allowsNestedUpload)
        return try await uploadObservedFolder(folder, source: lease.url, access: access, to: target,
            localFiles: localFiles, cloudRoots: cloudRoots, history: history)
    }

    private static func uploadObservedFolder(_ folder: GoogleDriveLocalFolderUpload, source: URL, access: FileAccessLifetimes,
                                             to target: Target, localFiles: LocalFileSystem, cloudRoots: @escaping @MainActor @Sendable () -> [URL],
                                             history: GoogleDriveCopyHistory, requiringVacantName: Bool = false,
                                             offer: BrowserLocalCopyOffer? = nil) async throws -> GoogleDriveFolderUploadOutcome? {
        try offer?.requireCurrent()
        try target.requireCurrent()
        let names = (folder.fileNames + folder.subfolderNames.map { $0 + "/" }).sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            .map { GoogleDriveFolderLocation.visibleName(String($0.prefix(96))) }
        let list = names.isEmpty ? "Empty folder." : names.joined(separator: "\n")
        let detail = "Create a new folder under \(target.folderName). Its files inherit the destination’s sharing settings. "
            + (target.page.isSharedDriveBrowser ? "Other people with access to the Shared Drive may see them. " : "")
            + (requiringVacantName ? "Choose an unused name.\n\n" : "Drive can keep multiple folders with the same name.\n\n") + list
        var reviewedName: String?
        #if DEBUG
        reviewedName = target.nameReviewForVerification?.name
        #endif
        if reviewedName == nil {
            if offer != nil, !target.confirmsAdditiveUpload, GoogleDriveCopyHistory.validName(folder.name) {
                reviewedName = folder.name
            } else {
                let title = target.page.isSharedDriveBrowser ? "Upload Folder to Shared Drive" : "Upload Folder to Google Drive"
                reviewedName = await EditorCopyNameChooser.choose(in: target.parent, title: title, detail: detail,
                    name: folder.name, label: "Google Drive folder name", action: "Upload Folder")
            }
        }
        guard let name = reviewedName else { return nil }
        try offer?.requireCurrent()
        try target.requireCurrent()
        guard !KnownCloudLocation.contains(source, including: cloudRoots()) else { throw GoogleDriveFailure.localFolderUploadUnavailable }
        target.report("Creating the new Google Drive folder…", nil)
        return try await target.session.uploadLocalFolder(folder, named: name, in: target.page, history: history,
            using: localFiles, retaining: access, requiringVacantName: requiringVacantName, activeCloudRoots: {
                try offer?.requireCurrent()
                guard target.isCurrent() else { throw GoogleDriveFailure.changed }
                return cloudRoots()
            }, filesVerified: { completed, total in
                let message = completed == total ? "Finishing the folder upload…"
                    : "Uploading file \((completed + 1).formatted()) of \(total.formatted())…"
                await target.report(message, .init(completed: completed, total: total))
            })
    }

    private static func uploadGroup(_ files: [LocalUpload], to target: Target, localFiles: LocalFileSystem,
                                    cloudRoots: @escaping @MainActor @Sendable () -> [URL], history: GoogleDriveCopyHistory,
                                    requireCurrent: @escaping @MainActor @Sendable () throws -> Void) async throws -> UploadOutcome? {
        var group = UploadGroup(count: files.count)
        let names = files.map { $0.selection.name }
        guard Set(names).count == names.count else {
            group.interruption = "Choose files with different names, or upload them separately to name each copy."
            return .group(group)
        }
        let shared = target.page.isSharedDriveBrowser
        let personal = shared ? nil : await target.session.capturePublicationFolder(in: target.page)
        guard shared || personal != nil else { throw GoogleDriveFailure.changed }
        try requireCurrent()
        let bytes = files.reduce(0) { $0 + $1.selection.byteCount }
        let alert = NSAlert()
        alert.messageText = "Upload \(files.count.formatted()) Files to \(shared ? "Shared Drive" : "Google Drive")"
        alert.informativeText = "Create \(FileSizeText.string(Int64(bytes))) of new files in \(target.folderName). "
            + "Each file inherits this folder’s sharing settings. "
            + (shared ? "Other people with access to the Shared Drive may see them. " : "")
            + "Google Drive can keep multiple items with the same name."
        let list = NSTextField(wrappingLabelWithString: names.map {
            GoogleDriveFolderLocation.visibleName(String($0.prefix(120))) + ($0.count > 120 ? "…" : "")
        }.joined(separator: "\n"))
        list.frame = .init(x: 0, y: 0, width: 350, height: CGFloat(files.count * 23))
        list.maximumNumberOfLines = files.count
        list.setAccessibilityLabel("Google Drive upload file names")
        alert.accessoryView = list
        alert.addButton(withTitle: "Upload Files")
        alert.addButton(withTitle: "Cancel")
        let confirmed: Bool
        #if DEBUG
        if target.nameReviewForVerification != nil { confirmed = true }
        else { confirmed = await ApplicationGoogleDrive.presentSheet(alert, in: target.parent) == .alertFirstButtonReturn }
        #else
        confirmed = await ApplicationGoogleDrive.presentSheet(alert, in: target.parent) == .alertFirstButtonReturn
        #endif
        guard confirmed else { return nil }
        let beforeFile: @MainActor @Sendable (Int) throws -> (String, BrowserViewController.StatusContextProgress) = { index in
            try requireCurrent()
            guard !KnownCloudLocation.contains(files[index].url, including: cloudRoots()) else {
                throw GoogleDriveFailure.localUploadUnavailable
            }
            return ("file \((index + 1).formatted()) of \(files.count.formatted())", .init(completed: index, total: files.count))
        }
        if shared {
            try requireCurrent()
            let access = FileAccessLifetimes(leases: files.flatMap(\.access.leases))
            let result = try await target.session.uploadLocalFilesToSharedDrive(files.map(\.selection), in: target.page,
                history: history, using: localFiles, retaining: access, beforeFile: { index in
                    let (ordinal, progress) = try await beforeFile(index)
                    await target.report("Checking and uploading \(ordinal) to the Shared Drive…", progress)
                })
            group.outcomes = result.items
            if let interruption = result.interruption { group.stop(interruption) }
            return .group(group)
        }
        guard let personal else { throw GoogleDriveFailure.changed }
        for (index, file) in files.enumerated() {
            do {
                let (ordinal, progress) = try beforeFile(index)
                target.report("Checking the Google Drive folder for \(ordinal)…", progress)
                // Each verified creation can advance the version of the same folder.
                let destination = try await target.session.observePublicationDestination(personal)
                try requireCurrent()
                target.report("Uploading \(ordinal) to Google Drive…", progress)
                let result = try await target.session.uploadLocalFile(file.selection, named: file.selection.name,
                    in: destination, on: target.page, history: history, using: localFiles, retaining: file.access)
                group.outcomes.append(result)
                guard case .created = result else { break }
            } catch {
                group.stop(error)
                break
            }
        }
        return .group(group)
    }

    static func chooseReview(_ records: [GoogleDriveCopyReview], in owner: NSWindow, canForget: Bool,
                             currentFolderIDs: Set<UUID>? = nil) async
        -> (record: GoogleDriveCopyReview, forget: Bool)? {
        let entries = records.map { record in
            let kind = record.isFolder ? "Folder" : record.isUploadedFile ? "Upload" : "Text copy"
            let canVerify = currentFolderIDs?.contains(record.id) ?? true
            return ReviewEntry(record: record, title: GoogleDriveFolderLocation.visibleName(record.name) + " · " + kind,
                               canVerify: canVerify)
        }
        return await chooseReview(entries, in: owner, canForget: canForget, accountWide: currentFolderIDs != nil)
    }

    struct ReviewEntry<Record> {
        let record: Record
        let title: String
        let canVerify: Bool
    }

    static func chooseReview<Record>(_ entries: [ReviewEntry<Record>], in owner: NSWindow, canForget: Bool,
                                     accountWide: Bool, notice: String? = nil) async -> (record: Record, forget: Bool)? {
        let alert = NSAlert()
        alert.messageText = "Review Google Drive Activity"
        if accountWide {
            alert.informativeText = "These records are stored on this Mac for the connected account. Open an item’s original folder to verify it."
        } else {
            alert.informativeText = canForget
                ? "Select an item to verify. If its folder isn’t open, choose the destination in the same Drive account."
                : "Choose a publication to check against its original Google Drive item."
        }
        if let notice { alert.informativeText += "\n\n" + notice }
        let choices = NSPopUpButton(frame: .init(x: 0, y: 0, width: 320, height: 26))
        choices.addItems(withTitles: entries.enumerated().map { index, entry in
            let scope = accountWide ? (entry.canVerify ? " · This folder" : " · Another folder") : ""
            return "\(index + 1). \(entry.title)\(scope)"
        })
        choices.setAccessibilityLabel("Google Drive item to review")
        alert.accessoryView = choices
        let verify = alert.addButton(withTitle: "Verify Item")
        alert.addButton(withTitle: "Cancel")
        if canForget { alert.addButton(withTitle: "Forget Local Record…") }
        let selection = ReviewSelection(verify: verify, eligible: entries.map(\.canVerify))
        choices.target = selection
        choices.action = #selector(ReviewSelection.update(_:))
        selection.update(choices)
        let response = await ApplicationGoogleDrive.presentSheet(alert, in: owner)
        withExtendedLifetime(selection) {}
        let index = choices.indexOfSelectedItem
        guard !Task.isCancelled, entries.indices.contains(index) else { return nil }
        if canForget && response == .alertThirdButtonReturn { return (entries[index].record, true) }
        guard response == .alertFirstButtonReturn, selection.eligible[index] else { return nil }
        return (entries[index].record, false)
    }

    @MainActor private final class ReviewSelection: NSObject {
        weak var verify: NSButton?
        let eligible: [Bool]

        init(verify: NSButton, eligible: [Bool]) {
            self.verify = verify
            self.eligible = eligible
        }

        @objc func update(_ popup: NSPopUpButton) {
            let index = popup.indexOfSelectedItem
            verify?.isEnabled = eligible.indices.contains(index) && eligible[index]
        }
    }

    static func confirmForgetting(_ record: GoogleDriveCopyReview, in owner: NSWindow) async -> Bool {
        await confirmForgetting(name: record.name, in: owner)
    }

    static func confirmForgetting(name: String, in owner: NSWindow) async -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Forget the local record for \(GoogleDriveFolderLocation.visibleName(name))?"
        alert.informativeText = "This removes Traverse’s verification record from this Mac."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Forget Local Record")
        return await ApplicationGoogleDrive.presentSheet(alert, in: owner) == .alertSecondButtonReturn && !Task.isCancelled
    }

    nonisolated static func message(for result: GoogleDriveCopyOutcome) -> String {
        switch result {
        case .created(_, let name, let review):
            "Verified \(GoogleDriveFolderLocation.visibleName(name)) in Google Drive."
                + (review ? " Open Review to check its local record." : "")
        case .needsReview(let review):
            "Google Drive could not verify \(GoogleDriveFolderLocation.visibleName(review.name)). Open Review to check the same item."
        case .notCreatedWithPendingRecord(let review):
            "\(GoogleDriveFolderLocation.visibleName(review.name)) could not be created. Traverse kept its local review record."
        }
    }

    nonisolated static func requiresReview(_ outcome: GoogleDriveCopyOutcome) -> Bool {
        if case .created(_, _, let pending) = outcome { return pending }
        return true
    }
}
