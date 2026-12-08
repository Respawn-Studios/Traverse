import AppKit
import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

/// A cloud tab supplies the selected provider plan. The shared native picker
/// and recoverable writer own its local destination and operation lifetime.
@MainActor enum CloudDownloadPresentation {
    typealias Prepare = (URL, RecoverableFileOperations, [URL], FolderAccessLease) async throws -> ReceivedFilePlan
    typealias PrepareFolder = (URL, RecoverableFileOperations, [URL], FolderAccessLease, FileOperationSelection?,
                                @escaping @MainActor @Sendable () -> Bool) async throws -> ReceivedDirectoryPlan

    static func earlierVersionName(for name: String) -> String {
        let file = name as NSString
        let suffix = file.pathExtension.isEmpty ? "" : "." + file.pathExtension
        let proposed = file.deletingPathExtension + " (earlier version)" + suffix
        if validPaneFilename(proposed) { return proposed }
        let fallback = "Earlier Version" + suffix
        return validPaneFilename(fallback) ? fallback : "Earlier Version"
    }

    static func status(for outcome: RecoverableOperationResult, completed: String) -> String {
        let result = outcome.result
        if result.disposition == .succeeded { return completed }
        if !outcome.transferIsSettled, outcome.recordID != nil {
            return "The local transfer needs review. Open Operation Recovery to check its result."
        }
        if result.items.contains(where: { $0.status == .failed(.recoveryUncertain) || !$0.recoveryURLs.isEmpty }) {
            return "The local result couldn’t be verified. Check the destination before trying again."
        }
        if result.disposition == .partial {
            return "Some items completed. Check the local destination."
        }
        if let failure = result.items.lazy.compactMap({ item -> FileOperationFailure? in
            if case .failed(let failure) = item.status { return failure }
            return nil
        }).first {
            return switch failure {
            case .sourceChanged: "The source changed. Select it again before transferring."
            case .destinationChanged: "The destination changed. Choose a local location again."
            case .outOfSpace: "There isn’t enough space at the local destination."
            case .quotaExceeded: "The local storage quota was exceeded."
            case .ioFailure: "A local disk error stopped the transfer."
            default: failure.userMessage
            }
        }
        return "Transfer stopped."
    }

    static func chooseAndPublish(named name: String, provider: String, from browser: BrowserViewController,
                                 in window: NSWindow, initialCloudRoots: [URL], current: () -> Bool,
                                 chooseForVerification: (() -> URL?)? = nil,
                                 preparing plan: Prepare)
        async throws -> RecoverableOperationResult? {
        guard current(), let operations = browser.recoverableFileOperations else { return nil }
        let picked: URL?
        #if DEBUG
        if browser.isControlledVerification, let chooseForVerification { picked = chooseForVerification() }
        else { picked = await choose(name: name, from: provider, in: window) }
        #else
        picked = await choose(name: name, from: provider, in: window)
        #endif
        guard let destination = picked else { return nil }
        return try await publish(destination, from: browser, using: operations, initialCloudRoots: initialCloudRoots,
            current: current, preparing: plan)
    }

    static func chooseAndPublishFolder(named name: String, provider: String, files: Int, folders: Int, bytes: Int64,
        from browser: BrowserViewController, in window: NSWindow, initialCloudRoots: [URL],
        current: @escaping @MainActor @Sendable () -> Bool, copyingTo panes: [LocalPaneDestination]? = nil,
        dropping drop: ArchiveExtractionDestination? = nil,
        chooseForVerification: (() -> URL?)? = nil,
        preparing plan: PrepareFolder)
        async throws -> RecoverableOperationResult? {
        if let panes {
            return try await copyFolderToPane(named: name, files: files, folders: folders, bytes: bytes, from: browser,
                in: window, destinations: panes, initialCloudRoots: initialCloudRoots, current: current, dropping: drop, preparing: plan)
        }
        guard drop == nil else { throw FileOperationFailure.invalidRequest }
        guard current(), let operations = browser.recoverableFileOperations else { return nil }
        let counts = folderSummary(files: files, folders: folders, bytes: bytes)
        let message = "\(counts). Choose an unused name for the new local folder."
        let picked: URL?
        #if DEBUG
        if browser.isControlledVerification, let chooseForVerification { picked = chooseForVerification() }
        else { picked = await choose(name: name, from: provider, in: window, message: message) }
        #else
        picked = await choose(name: name, from: provider, in: window, message: message)
        #endif
        guard let destination = picked else { return nil }
        return try await publishToLocalDestination(destination, from: browser, using: operations,
            initialCloudRoots: initialCloudRoots, current: current, preparing: { url, operations, roots, access in
                try await plan(url, operations, roots, access, nil, current)
            },
            discarding: { await operations.discardUnusedReceivedDirectory($0) },
            performing: { await operations.performReceivedDirectory($0) })
    }

    static func canCopyToPane(named name: String, from browser: BrowserViewController) -> Bool {
        validPaneFilename(name) && !paneDestinations(from: browser).isEmpty
    }

    static func copyToPane(named name: String, from browser: BrowserViewController, in window: NSWindow,
                           destinations: [LocalPaneDestination], initialCloudRoots: [URL],
                           current: @escaping CloudLocalFileDrag.Current,
                           dropping drop: ArchiveExtractionDestination? = nil,
                           preparing plan: Prepare) async throws -> RecoverableOperationResult? {
        try await copyToPane(named: name, from: browser, in: window, destinations: destinations,
            initialCloudRoots: initialCloudRoots, current: current, dropping: drop,
            preparingForVisit: { url, operations, roots, access, _ in try await plan(url, operations, roots, access) })
    }

    static func copyToPane(named name: String, from browser: BrowserViewController, in window: NSWindow,
                           destinations: [LocalPaneDestination], initialCloudRoots: [URL],
                           current: @escaping CloudLocalFileDrag.Current,
                           dropping drop: ArchiveExtractionDestination? = nil,
                           preparingForVisit plan: CloudLocalFileDrag.Prepare) async throws -> RecoverableOperationResult? {
        guard current() else { throw FileOperationFailure.destinationChanged }
        guard let target = try chooseCopyPane(named: name, from: browser, in: window, destinations: destinations, dropping: drop)
        else { return nil }
        let allowingPeerFocus = drop != nil
        let sameVisit: CloudLocalFileDrag.Current = {
            current() && target.isCurrent(from: browser, in: window, allowingPeerFocus: allowingPeerFocus)
        }
        guard sameVisit() else { throw FileOperationFailure.destinationChanged }
        let peerAccess = await target.peer.accessLifetime(for: [target.visit.directory])
        defer { withExtendedLifetime((peerAccess, drop?.access)) {} }
        guard sameVisit() else { throw FileOperationFailure.destinationChanged }
        return try await publish(target.visit.directory.appendingPathComponent(name), from: browser, using: target.operations,
            initialCloudRoots: initialCloudRoots, current: sameVisit, preparing: { url, operations, roots, access in
                try await plan(url, operations, roots, access, sameVisit)
            })
    }

    private static func copyFolderToPane(named name: String, files: Int, folders: Int, bytes: Int64, from browser: BrowserViewController,
        in window: NSWindow, destinations: [LocalPaneDestination], initialCloudRoots: [URL],
        current: @escaping @MainActor @Sendable () -> Bool, dropping drop: ArchiveExtractionDestination?,
        preparing plan: PrepareFolder) async throws -> RecoverableOperationResult? {
        guard current() else { throw FileOperationFailure.destinationChanged }
        guard let target = try chooseCopyPane(named: name, from: browser, in: window, destinations: destinations, dropping: drop)
        else { return nil }
        let allowedPeerFocus = drop != nil
        let sameVisit: @MainActor @Sendable () -> Bool = {
            current() && target.isCurrent(from: browser, in: window, allowingPeerFocus: allowedPeerFocus)
        }
        guard sameVisit() else { throw FileOperationFailure.destinationChanged }
        let parent = target.visit.directory
        let peerAccess = await target.peer.accessLifetime(for: [parent])
        defer { withExtendedLifetime((peerAccess, drop?.access)) {} }
        guard sameVisit() else { throw FileOperationFailure.destinationChanged }
        let roots = Array(Set(initialCloudRoots + browser.chosenCloudRoots))
        let expected = try await target.operations.observeLocalFolderDownload(parent: parent, name: name,
            chosenCloudRoots: roots, observing: drop?.observation)
        guard sameVisit() else { throw FileOperationFailure.destinationChanged }

        let needsConfirmation = browser.settings.cloudPreferences.globalDefaults.confirmAdditiveUploads
        if needsConfirmation {
            let review = NSAlert()
            review.messageText = "Copy Folder to Local Pane?"
            review.informativeText = "Copy “\(name)” into \(target.visit.title). " + folderSummary(files: files, folders: folders, bytes: bytes)
            review.addButton(withTitle: "Copy Folder")
            review.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
            let answer = await withTaskCancellationHandler {
                await review.beginSheetModal(for: window)
            } onCancel: {
                Task { @MainActor in
                    if window.attachedSheet === review.window { window.endSheet(review.window, returnCode: .cancel) }
                }
            }
            guard answer == .alertFirstButtonReturn else { return nil }
            guard sameVisit() else { throw FileOperationFailure.destinationChanged }
        }
        return try await publishToLocalDestination(parent.appendingPathComponent(name, isDirectory: true), from: browser,
            using: target.operations, initialCloudRoots: roots, current: sameVisit, preparing: { url, operations, roots, access in
                try await plan(url, operations, roots, access, expected, sameVisit)
            }, discarding: { await target.operations.discardUnusedReceivedDirectory($0) },
            performing: { await target.operations.performReceivedDirectory($0) })
    }

    private struct CopyPaneTarget: Sendable {
        let visit: LocalPaneDestination
        let peer: BrowserViewController
        let operations: RecoverableFileOperations

        @MainActor func isCurrent(from browser: BrowserViewController, in window: NSWindow, allowingPeerFocus: Bool = false) -> Bool {
            (browser.isActiveCommandPane || allowingPeerFocus && peer.isActiveCommandPane)
                && browser.viewIfLoaded?.window === window && (!allowingPeerFocus || peer.viewIfLoaded?.window === window)
                && (window.isKeyWindow || browser.isControlledVerification) && window.attachedSheet == nil
                && visit.currentBrowser(from: browser) === peer && peer.recoverableFileOperations === operations
                && !browser.ordinaryOperationRequiresFinder([visit.directory])
        }
    }

    private static func chooseCopyPane(named name: String, from browser: BrowserViewController, in window: NSWindow,
        destinations: [LocalPaneDestination], dropping drop: ArchiveExtractionDestination? = nil) throws -> CopyPaneTarget? {
        guard validPaneFilename(name), let operations = browser.recoverableFileOperations,
              browser.viewIfLoaded?.window === window, window.attachedSheet == nil,
              window.isKeyWindow || browser.isControlledVerification else { throw FileOperationFailure.destinationChanged }
        let available = paneDestinations(from: browser)
        guard !destinations.isEmpty, destinations.allSatisfy(available.contains) else { throw FileOperationFailure.destinationChanged }
        let destination: LocalPaneDestination
        if let drop {
            guard destinations.count == 1, let picked = destinations.first, picked.directory == drop.directory,
                  drop.matchesObservedDirectory else { throw FileOperationFailure.destinationChanged }
            destination = picked
        } else {
            guard let picked = LocalPaneDestination.choose(destinations, from: browser,
                in: browser.activeFileView, title: "Copy to Local Pane") else { return nil }
            destination = picked
        }
        guard let peer = destination.currentBrowser(from: browser), peer.recoverableFileOperations === operations else {
            throw FileOperationFailure.destinationChanged
        }
        return .init(visit: destination, peer: peer, operations: operations)
    }

    static func folderSummary(files: Int, folders: Int, bytes: Int64) -> String {
        let fileCount = files == 1 ? "1 file" : "\(files.formatted()) files"
        let folderCount = folders == 1 ? "1 subfolder" : "\(folders.formatted()) subfolders"
        return [fileCount, folderCount, FileSizeText.string(bytes)].joined(separator: " · ")
    }

    static func paneDestinations(from browser: BrowserViewController) -> [LocalPaneDestination] {
        guard !browser.isReadOnlyFileSession, let operations = browser.recoverableFileOperations else { return [] }
        return LocalPaneDestination.available(from: browser).filter { destination in
            !browser.ordinaryOperationRequiresFinder([destination.directory])
                && browser.workspace?.browsers[destination.pane]?.recoverableFileOperations === operations
        }
    }

    static func validPaneFilename(_ name: String) -> Bool {
        (1...255).contains(name.utf8.count) && name != "." && name != ".." && !name.contains("/") && !name.contains("\\")
            && !name.contains(":") && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private static func publish(_ destination: URL, from browser: BrowserViewController, using operations: RecoverableFileOperations,
                                initialCloudRoots: [URL], current: () -> Bool, preparing plan: Prepare)
        async throws -> RecoverableOperationResult {
        try await publishToLocalDestination(destination, from: browser, using: operations,
            initialCloudRoots: initialCloudRoots, current: current, preparing: plan,
            discarding: { await operations.discardUnusedReceivedFile($0) },
            performing: { await operations.performReceivedFile($0) })
    }

    private static func publishToLocalDestination<Plan>(_ destination: URL, from browser: BrowserViewController,
        using operations: RecoverableFileOperations, initialCloudRoots: [URL], current: () -> Bool,
        preparing plan: (URL, RecoverableFileOperations, [URL], FolderAccessLease) async throws -> Plan,
        discarding discard: (Plan) async -> Void, performing perform: (Plan) async -> RecoverableOperationResult)
        async throws -> RecoverableOperationResult {
        let parent = destination.deletingLastPathComponent()
        let roots = Array(Set(initialCloudRoots + browser.chosenCloudRoots))
        guard current() else { throw FileOperationFailure.sourceChanged }
        guard !KnownCloudLocation.contains(parent, including: roots) else {
            throw FileOperationFailure.cloudTextDestinationUnsupported
        }
        let access = try await FolderAccessLease.acquireWithoutMaterializing(parent)
        let coordinator = browser.operationCoordinator, id = UUID()
        guard current(), browser.recoverableFileOperations === operations,
              coordinator.begin(owner: id) else { throw FileOperationFailure.unavailable }
        defer { coordinator.finish(owner: id) }
        try await coordinator.prepareOperationState(for: operations)
        guard current() else { throw FileOperationFailure.sourceChanged }
        let received = try await plan(destination, operations, Array(Set(roots + browser.chosenCloudRoots)), access)
        guard current(), browser.recoverableFileOperations === operations,
              !KnownCloudLocation.contains(parent, including: browser.chosenCloudRoots) else {
            await discard(received)
            throw FileOperationFailure.sourceChanged
        }
        let result = await perform(received)
        coordinator.reloadLocalDirectories(affectedBy: result.result, excluding: nil)
        coordinator.refreshRecoveryHistory(for: operations, including: browser)
        return result
    }

    private static func choose(name: String, from provider: String, in window: NSWindow,
        message: String = "Choose a local folder and an unused filename.") async -> URL? {
        let picker = NSSavePanel()
        picker.title = "Download from \(provider)"
        picker.prompt = "Download"
        picker.message = message
        picker.nameFieldStringValue = name.utf8.count <= 255 ? name : "Downloaded File"
        picker.canCreateDirectories = false
        picker.isExtensionHidden = false
        let response = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                picker.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            }
        } onCancel: { Task { @MainActor in picker.cancel(nil) } }
        guard response == .OK, let url = picker.url, url.isFileURL, !Task.isCancelled else { return nil }
        return url
    }
}
