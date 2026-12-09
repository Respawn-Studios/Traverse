import AppKit
@_spi(ApplicationOwnership) @_spi(Qualification) import CloudStorage
@_spi(ApplicationOwnership) import ArchiveStorage
import GitStorage
import Combine
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(Qualification) import NetworkStorage
import UniformTypeIdentifiers

/// The ordinary editor uses the same guarded Save/recovery owner in both
/// configurations. Packaging/publication still follows release acceptance.
enum LocalTextEditorFeature {
    static var ordinaryEnabled: Bool { !GeneratedArchiveDriveReview.requested }
    static var allowsVersionRetirement: Bool { ordinaryEnabled }
}

@MainActor
final class ApplicationLocalTextEditors {
    static let shared = ApplicationLocalTextEditors()
    private struct Entry {
        let document: LocalTextDocumentController
        let context: Context
        let preferencesObservation: AnyCancellable
    }
    private final class LocalDestinationValidation: NSObject, NSOpenSavePanelDelegate {
        let chosenCloudRoots: [URL]

        init(chosenCloudRoots: [URL]) { self.chosenCloudRoots = chosenCloudRoots }

        func panel(_ sender: Any, validate url: URL) throws {
            guard !KnownCloudLocation.contains(url.deletingLastPathComponent(), including: chosenCloudRoots) else {
                throw NSError(domain: "Traverse.TextDestination", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: FileOperationFailure.cloudTextDestinationUnsupported.userMessage])
            }
        }
    }
    @MainActor private final class ICloudCopyStatus: NSObject {
        let label = NSTextField(wrappingLabelWithString: "")
        private let read: @MainActor () async throws -> LocalCloudAvailability?
        private var pending: Task<Void, Never>?
        private(set) var message = "Upload status has not been checked."

        init(read: @escaping @MainActor () async throws -> LocalCloudAvailability?) {
            self.read = read
            super.init()
            label.frame = .init(x: 0, y: 0, width: 360, height: 52)
            label.maximumNumberOfLines = 3
            label.stringValue = message
            label.setAccessibilityLabel("iCloud sync status")
        }

        @objc func check(_ button: NSButton) {
            guard pending == nil else { return }
            button.isEnabled = false
            label.stringValue = "Checking iCloud sync status…"
            pending = Task { [self, weak button] in
                defer { pending = nil; button?.isEnabled = true }
                do {
                    let status = try await read()
                    try Task.checkCancellation()
                    message = ApplicationLocalTextEditors.iCloudSyncMessage(status)
                } catch is CancellationError { return }
                catch {
                    guard !Task.isCancelled else { return }
                    message = "This copy changed or its sync status could not be verified."
                }
                label.stringValue = message
            }
        }

        func present(in window: NSWindow, details: String, requiresKeyWindow: Bool = true) async {
            guard window.isVisible, !requiresKeyWindow || window.isKeyWindow,
                  window.attachedSheet == nil, !Task.isCancelled else { return }
            let alert = NSAlert()
            alert.messageText = "iCloud Copy Created"
            alert.informativeText = details
            alert.accessoryView = label
            alert.addButton(withTitle: "Done")
            let check = alert.addButton(withTitle: "Check Sync Status")
            check.target = self
            check.action = #selector(ICloudCopyStatus.check(_:))
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    alert.beginSheetModal(for: window) { _ in continuation.resume() }
                }
            } onCancel: {
                Task { @MainActor in
                    if window.attachedSheet === alert.window { window.endSheet(alert.window, returnCode: .cancel) }
                }
            }
            pending?.cancel()
            await pending?.value
        }

        #if DEBUG
        var isCancellingCheck: Bool { pending?.isCancelled == true }
        #endif
    }
    @MainActor private final class Context {
        weak var browser: BrowserViewController?
        let access: FolderAccessController
        let settings: BrowserSettings
        let engine: RecoverableFileOperations
        let fileSystem: LocalFileSystem
        private let initialCloudRoots: [URL]
        var chosenCloudRoots: [URL] { Array(Set(initialCloudRoots + (browser?.chosenCloudRoots ?? []))) }

        init(browser: BrowserViewController, engine: RecoverableFileOperations, access: FolderAccessController? = nil) {
            self.browser = browser; self.access = access ?? browser.folderAccess
            settings = browser.settings; self.engine = engine
            fileSystem = browser.fileSystem
            initialCloudRoots = browser.chosenCloudRoots
        }
    }

    /// Remembers where this local draft came from without retaining a cloud
    /// lease after the browser leaves the original folder.
    private struct ICloudDraftFolder {
        let url: URL
        let tab: UUID
        let choice: UUID
        let original: LocalTextPreviewCopySource

        func matches(url: URL, tab: UUID, choice: UUID) -> Bool {
            self.tab == tab && self.choice == choice && self.url.path.utf8.elementsEqual(url.path.utf8)
        }

        @MainActor init?(original: LocalTextPreviewCopySource, in browser: BrowserViewController) {
            guard let cloud = browser.chosenICloudTextFolder,
                  cloud.folder.url.path.utf8.elementsEqual(original.url.deletingLastPathComponent().path.utf8) else { return nil }
            self.url = cloud.folder.url
            self.tab = browser.activeID
            self.choice = cloud.id
            self.original = original
        }
    }
    private let coordinator = ApplicationOperationCoordinator.shared
    private var documents: [UUID: Entry] = [:]
    private var opening: [UUID: Task<Void, Never>] = [:]
    static var iCloudCopiesAvailable: Bool {
        AppFeatureAvailability.policy.edition == .development && !GeneratedArchiveDriveReview.requested
    }
    static var iCloudFolderCommandsAvailable: Bool { iCloudCopiesAvailable || PreviewCloudConnections.available }

    enum ICloudDraftCopyAdmission: Equatable {
        case chooseFolder, checkedOriginalFolder

        static func select(inDevelopment development: Bool, inPreview preview: Bool,
                           fromCheckedFolder: Bool) -> Self? {
            if development { return .chooseFolder }
            return preview && fromCheckedFolder ? .checkedOriginalFolder : nil
        }
    }

    enum ICloudFolderAction {
        case createItem, renameFile, copyFiles, copyActivity, renameActivity, developmentOnly

        func available(inDevelopment development: Bool, inPreview preview: Bool) -> Bool {
            switch self {
            case .createItem, .renameFile, .copyFiles, .copyActivity, .renameActivity: development || preview
            case .developmentOnly: development
            }
        }
    }
    private var openingURLs = Set<URL>()
    private let openFilesChanged = PassthroughSubject<Void, Never>()
    private var historicalReviews: [UUID: Task<Void, Never>] = [:]
    private var reviewControllers: [UUID: NativeTextVersionsWindow] = [:]
    private var reviewDrainFailures: [UUID: LocalEditorFileSession] = [:]
    private var signals = Set<AnyCancellable>()
    private var reviewingTermination = false
    private var terminationPrepared = false
    private let archiveEditors = ApplicationArchiveTextEditors()
    private lazy var mutationAdmission = EditorMutationAdmission(begin: { [weak self] id in
        self?.coordinator.begin(owner: id) == true
    }, end: { [weak self] id in self?.coordinator.finish(owner: id) })

    var hasManagedDocuments: Bool { !documents.isEmpty || !opening.isEmpty || !historicalReviews.isEmpty || !reviewDrainFailures.isEmpty || archiveEditors.hasManagedDocuments }
    func hasDocuments(under root: URL) -> Bool {
        let components = root.standardizedFileURL.pathComponents
        return openingURLs.contains { $0.standardizedFileURL.pathComponents.starts(with: components) }
            || documents.values.contains { $0.document.currentURL.standardizedFileURL.pathComponents.starts(with: components) }
            || archiveEditors.hasManagedDocuments
    }
    var hasFileWork: Bool { !opening.isEmpty || documents.values.contains { $0.document.hasPendingFileWork || $0.document.hasPendingSave } || archiveEditors.hasFileWork }
    var documentCount: Int { documents.count + archiveEditors.documentCount }
    var documentReservationCount: Int { documents.count + opening.count + archiveEditors.reservationCount }

    func openArchiveText(_ selection: ZIPTextPreviewSelection, source: URL, path: String,
                         reader: ZIPArchiveReader, retaining access: FileAccessLifetimes,
                         from browser: BrowserViewController) {
        openArchiveText(.zip(selection, reader), source: source, path: path, retaining: access, from: browser)
    }
    func openArchiveText(_ selection: TARTextPreviewSelection, source: URL, path: String,
                         reader: TARArchiveReader, inCopy: Bool = false, retaining access: FileAccessLifetimes,
                         from browser: BrowserViewController) {
        openArchiveText(inCopy ? .tarXZCopy(selection, reader) : .tar(selection, reader),
            source: source, path: path, retaining: access, from: browser)
    }
    private func openArchiveText(_ request: ArchiveTextEditorRequest, source: URL, path: String,
                         retaining access: FileAccessLifetimes, from browser: BrowserViewController) {
        guard request.isAllowed(from: browser), !reviewingTermination, !terminationPrepared,
              let engine = browser.recoverableFileOperations else { return }
        if archiveEditors.showExisting(source: source, path: path) { return }
        guard documentReservationCount + ApplicationRemoteTextEditors.shared.allTextReservationCount < 4 else {
            browser.status.stringValue = "Close another editor. Up to four local and remote text documents can be open."; return
        }
        bindAdmissionSignalsIfNeeded()
        let context = Context(browser: browser, engine: engine)
        let names = browser.privateNames
        let interactions = ArchiveEditorInteractions(
            acquireMutation: { [self] in try await acquireMutation(engine) },
            finishMutation: { [self] in mutationAdmission.finish($0) },
            requireUnreferenced: { original in
                try await ArchiveOriginalReferences.requireUnreferenced([original], names: names, retaining: access)
            },
            confirmReload: { window, dirty in await Self.confirmReload(in: window, dirty: dirty) },
            chooseArchiveCopyName: ArchiveEditorInteractions.chooseArchiveCopyName,
            chooseTextCopy: { [self] window, name in
                if GeneratedArchiveDriveReview.requested { return nil }
                return await chooseDestination(in: window, source: nil, context: context, isTextCopy: true, suggestedName: name)
            },
            publishTextCopy: { [self] value, generation, destination, window in
                try await publishTextCopy(value, generation: generation, destination: destination, window: window, engine: engine)
            },
            showResult: { [self] id in _ = showResults(id, context: context) },
            chooseClose: { window, disposition, updatesOriginal in
                await Self.closeChoice(in: window, disposition: disposition, kind: updatesOriginal ? .archive : .archiveCopy)
            },
            publish: { [weak browser, coordinator] result, original in
                if let browser {
                    browser.lastOperationResult = result.result; browser.lastRecoveryRecordID = result.recordID; browser.lastRecoveryAction = nil
                    browser.lastTransferContinuation = nil; browser.continuationMoveClipboard = nil
                    browser.operationResultsButton.isHidden = false; browser.inspectOperationRecovery()
                }
                coordinator.reloadLocalDirectories(affectedBy: result.result, includingSources: false, excluding: nil)
                if let original { ArchiveOriginalReferences.refresh(original, in: coordinator) }
            },
            archiveWriteCloudRoots: { [weak browser, captured = browser.chosenCloudRoots] in
                Array(Set(captured + (browser?.chosenCloudRoots ?? [])))
            })
        archiveEditors.open(request, source: source, path: path, engine: engine,
                            access: access, settings: browser.settings, interactions: interactions,
                            report: { [weak browser] message in browser?.status.stringValue = message })
    }

    #if DEBUG || TRAVERSE_ARCHIVE_DRIVE_QA
    func archiveDocumentForVerification(source: URL, path: String) -> ArchiveTextDocumentController? {
        archiveEditors.documentForVerification(source: source, path: path)
    }
    #endif

    /// An empty text file uses the existing text producer, journal and receipt.
    /// There is no placeholder original-file token or direct UI filesystem write.
    func createTextFile(from browser: BrowserViewController) {
        guard LocalTextEditorFeature.ordinaryEnabled, !reviewingTermination, !terminationPrepared,
              browser.canModifyCurrentFolder, let parent = browser.location.directoryURL,
              let engine = browser.recoverableFileOperations,
              documentReservationCount + ApplicationRemoteTextEditors.shared.allTextReservationCount < 4 else { return }
        bindAdmissionSignalsIfNeeded()
        let id = UUID(), tab = browser.activeID, visit = browser.sessionID
        let trace = ApplicationDiagnostics.shared.currentTrace ?? id
        let context = Context(browser: browser, engine: engine)
        guard !KnownCloudLocation.contains(parent, including: context.chosenCloudRoots) else {
            browser.showOperationError(FileOperationFailure.cloudTextDestinationUnsupported)
            return
        }
        opening[id] = Task { [weak self, weak browser] in
            guard let self, let browser else { return }
            var permit: UUID?
            defer {
                if let permit { self.mutationAdmission.finish(permit) }
                self.opening.removeValue(forKey: id)
            }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && !browser.isBrowserSuspended && !self.reviewingTermination
                    && !self.terminationPrepared && browser.activeID == tab && browser.sessionID == visit
                    && browser.location.directoryURL == parent && browser.recoverableFileOperations === engine
                    && browser.isActiveCommandPane
            }
            guard let name = await browser.promptForName(title: FilenamePrompt.newFileTitle,
                initial: FilenamePrompt.newFileDefaultName,
                message: FilenamePrompt.newFileInstructions), isCurrent() else {
                ApplicationDiagnostics.shared.event(.fileOperation, .cancelled, trace: trace,
                    command: .newTextFile, context: .init(.newTextFile)); return
            }
            let access = await browser.accessLifetime(for: [parent])
            defer { withExtendedLifetime(access) {} }
            do {
                ApplicationDiagnostics.shared.event(.fileOperation, .waiting, trace: trace,
                    command: .newTextFile, context: .init(.newTextFile))
                permit = try await self.acquireMutation(engine)
                guard isCurrent(), let native = browser.view.window, native.attachedSheet == nil else { throw CancellationError() }
                let contents = try TextDocumentValue.original(Data())
                let destination = EditorSaveDestination(directory: parent, name: name, access: access,
                                                        chosenCloudRoots: context.chosenCloudRoots)
                ApplicationDiagnostics.shared.event(.fileOperation, .preparing, trace: trace,
                    command: .newTextFile, context: .init(.newTextFile))
                let reply = try await self.publishTextCopy(contents, generation: id,
                    destination: destination, window: native, engine: engine, newFile: true)
                // The actual worker returned before writer/access ownership ends.
                if let owner = permit { self.mutationAdmission.finish(owner); permit = nil }
                browser.inspectOperationRecovery()
                switch reply {
                case .saved(let receipt):
                    guard receipt.generation == id, receipt.document.contents == contents else {
                        ApplicationDiagnostics.shared.event(.fileOperation, .interrupted, trace: trace,
                            command: .newTextFile, error: DiagnosticErrors.operation(.recoveryUncertain),
                            context: .init(.newTextFile), relatedTrace: receipt.recordID)
                        if !browser.isBrowserSuspended { browser.status.stringValue = "The new file needs review. Open Operation Recovery before trying that name again." }
                        return
                    }
                    ApplicationDiagnostics.shared.event(.fileOperation, .completed, trace: trace,
                        command: .newTextFile, context: .init(.newTextFile), relatedTrace: receipt.recordID)
                    guard isCurrent() else { return }
                    browser.status.stringValue = "File created."
                    browser.loadLocation()
                    self.opening.removeValue(forKey: id)
                    let selection = receipt.openingSelection
                    if self.openDocument(at: selection.url.standardizedFileURL) != nil {
                        browser.status.stringValue = "File created. Close the older editor with this name before opening it."
                        return
                    }
                    self.open(selection, from: browser, in: native) { [weak browser] message in
                        browser?.status.stringValue = message
                    }
                case .refused(let publication):
                    let error: DiagnosticErrorCode? = if case .failed(let reason) = publication.status { DiagnosticErrors.operation(reason) } else { nil }
                    ApplicationDiagnostics.shared.event(.fileOperation, publication.status == .cancelled ? .cancelled : .failed,
                        trace: trace, command: .newTextFile, error: error,
                        context: .init(.newTextFile), relatedTrace: publication.recordID)
                    guard !browser.isBrowserSuspended else { return }
                    if let record = publication.recordID { _ = self.showResults(record, context: context) }
                    else if case .failed(let failure) = publication.status { browser.showOperationError(failure) }
                case .publishedNeedsReload(let publication), .uncertain(let publication):
                    ApplicationDiagnostics.shared.event(.fileOperation, .interrupted, trace: trace,
                        command: .newTextFile, error: DiagnosticErrors.operation(.recoveryUncertain),
                        context: .init(.newTextFile), relatedTrace: publication.recordID)
                    if let record = publication.recordID { _ = self.showResults(record, context: context) }
                    if !browser.isBrowserSuspended { browser.status.stringValue = "The new file needs review. Its recorded result is kept; nothing will be retried automatically." }
                }
            } catch is CancellationError {
                ApplicationDiagnostics.shared.event(.fileOperation, .cancelled, trace: trace,
                    command: .newTextFile, context: .init(.newTextFile))
            } catch {
                ApplicationDiagnostics.shared.event(.fileOperation, .failed, trace: trace,
                    command: .newTextFile, error: DiagnosticErrors.operation(error as? FileOperationFailure ?? .ioFailure),
                    context: .init(.newTextFile))
                if !browser.isBrowserSuspended { browser.showOperationError(error) }
            }
        }
    }

    func canRunICloudFolderCommand(_ choice: BrowserICloudTextFolder, from browser: BrowserViewController,
                                  action: ICloudFolderAction = .developmentOnly, requiresActivePane: Bool = true) -> Bool {
        action.available(inDevelopment: Self.iCloudCopiesAvailable, inPreview: PreviewCloudConnections.available)
            && browser.chosenICloudTextFolder?.id == choice.id
            && !reviewingTermination && !terminationPrepared && opening[choice.id] == nil
            && (!requiresActivePane || browser.isActiveCommandPane)
            && browser.canRunExclusiveFileCommand && browser.recoverableFileOperations != nil
            && browser.viewIfLoaded?.window?.attachedSheet == nil
    }

    func stopICloudFolderCommand(from browser: BrowserViewController, activity: BrowserICloudFolderActivity) {
        guard let current = browser.currentICloudFolderActivity, current.command == activity.command, current.phase.canStop,
              let task = opening[current.folder], !task.isCancelled else { return }
        browser.iCloudFolderActivity?.phase = .stopping
        browser.updateLocalStatusContext()
        task.cancel()
    }

    /// Reuse the checked new-copy worker for the exact folder the user opened
    /// in the cloud chooser. This does not give an editor an original Save.
    func createICloudItem(in choice: BrowserICloudTextFolder, from browser: BrowserViewController, asFolder: Bool) {
        fromICloudFolder(choice, browser: browser, action: .createItem) { [self] command in
            let window = command.window, engine = command.engine
            let item = asFolder ? "folder" : "file"
            let detail = "Create an empty \(item) in \(choice.folder.url.lastPathComponent). macOS manages iCloud sync."
                + (asFolder ? "" : " " + FilenamePrompt.newFileInstructions)
            guard let name = await EditorCopyNameChooser.choose(in: window, title: asFolder ? "New iCloud Folder" : "New iCloud File",
                    detail: detail,
                    name: asFolder ? "New Folder" : FilenamePrompt.newFileDefaultName,
                    label: asFolder ? "Folder name" : "File name", action: asFolder ? "Create Folder" : "Create File"), command.isCurrent else { return }
            command.show(.preparing)
            let plan: ICloudTextCopyPlan
            if asFolder {
                plan = try await engine.prepareICloudFolder(in: choice.folder, name: name, retaining: choice.access)
            } else {
                let value = try TextDocumentValue.original(Data())
                plan = try await engine.prepareICloudTextCopy(value, in: choice.folder, name: name, retaining: choice.access)
            }
            let result = try await submitICloudTextCopy(plan, using: engine, retaining: choice.access,
                isCurrent: { command.isCurrent && window.isKeyWindow && window.attachedSheet == nil },
                onSubmit: { command.show(.creating) })
            Self.recordICloudFolderPublication(result, for: command)
        }
    }

    func uploadLocalFileToICloud(_ choice: BrowserICloudTextFolder, from browser: BrowserViewController,
                                 offer: BrowserLocalCopyOffer? = nil, into child: FileEntry? = nil) {
        if let child {
            guard offer?.urls.count == 1, offer?.urls.first?.hasDirectoryPath == false,
                  browser.listedICloudCopyChild(at: child.url, in: choice)?.identifiesSameListedItem(as: child) == true else { return }
        }
        fromICloudFolder(choice, browser: browser, action: .copyFiles) { [self] command in
            let browser = command.browser, window = command.window, engine = command.engine
            let maximum = ICloudLocalCopySource.maximumGroupCount
            let development = Self.iCloudCopiesAvailable
            @MainActor func canContinue() -> Bool {
                guard command.isCurrent && window.isKeyWindow && window.attachedSheet == nil else { return false }
                guard let child else { return true }
                return browser.listedICloudCopyChild(at: child.url, in: choice)?.identifiesSameListedItem(as: child) == true
            }
            let initialRoots = browser.chosenCloudRoots
            let selected: [URL]?
            if let offer {
                try offer.requireCurrent()
                selected = offer.urls
            } else {
                let instruction = development
                    ? "Choose local UTF-8 text up to 1 MiB, or one supported PDF, image, Office document, OpenDocument file, or ZIP up to 64 MiB."
                    : "Choose local UTF-8 text up to 1 MiB, or one PDF or supported image up to 16 MiB."
                selected = await ResidentFileChooser.chooseFiles(in: window, prompt: "Review Copies",
                    message: instruction + " You can choose up to four supported files when each is 1 MiB or smaller.", allowsMultiple: true)
            }
            guard let selected, !selected.isEmpty, canContinue() else { return }
            guard selected.count <= maximum, Set(selected).count == selected.count else {
                browser.status.stringValue = "Choose up to four different local files."
                return
            }
            let roots = Array(Set(initialRoots + browser.chosenCloudRoots))
            guard selected.allSatisfy({ $0.isFileURL && !KnownCloudLocation.contains($0, including: roots) }) else {
                browser.status.stringValue = "Choose a file from a local folder outside cloud storage."
                return
            }
            command.show(.checkingSource)
            let destination: ICloudTextCopyFolder
            if let child {
                guard let checked = try await engine.observeNeighboringICloudTextCopyFolder(child.url, from: choice.folder,
                    matching: child, retaining: choice.access), canContinue() else { throw FileOperationFailure.destinationChanged }
                destination = checked
            } else { destination = choice.folder }
            var leases = choice.access.leases + (offer?.access.leases ?? [])
            var files: [(url: URL, source: ICloudLocalCopySource)] = []
            do {
                for url in selected {
                    let excluded = Array(Set(roots + browser.chosenCloudRoots))
                    guard canContinue(), !KnownCloudLocation.contains(url, including: excluded) else { return }
                    try offer?.requireCurrent()
                    let lease = try await FolderAccessLease.acquireWithoutMaterializing(url)
                    leases.append(lease)
                    guard canContinue() else { return }
                    try offer?.requireCurrent()
                    let checked = try await engine.observeICloudLocalCopySource(lease.url, excluding: excluded,
                        matching: offer?.observation, listedRow: offer?.listedRow(for: url),
                        asGroupMember: selected.count > 1, input: development ? .standard : .previewFiles,
                        retaining: FileAccessLifetimes(leases: leases))
                    files.append((lease.url, checked))
                }
            }
            catch FileOperationFailure.unsupported {
                if command.isCurrent {
                    browser.status.stringValue = if selected.count > 1 { "Grouped iCloud copies accept supported local files up to 1 MiB each." }
                        else if development { "Choose UTF-8 text up to 1 MiB, or a supported PDF, image, office document, or ZIP up to 64 MiB. Protected files need Finder." }
                        else { "Choose unprotected UTF-8 text up to 1 MiB, or a PDF or supported image up to 16 MiB." }
                }
                return
            }
            guard canContinue() else { return }
            try offer?.requireCurrent()
            let access = FileAccessLifetimes(leases: leases)
            if files.count > 1 {
                try await copyLocalGroupToICloud(files, in: choice.folder, access: access, roots: roots, offer: offer, command: command)
                return
            }
            guard let file = files.first else { return }
            let selectedSource = file.source
            let size = FileSizeText.unsigned(UInt64(selectedSource.byteCount))
            let detail = "Create a new file with the data from \(selectedSource.name) (\(size)) in \(destination.url.lastPathComponent). macOS manages iCloud sync."
            guard let name = await browser.promptForName(title: "Copy Local File to iCloud", initial: selectedSource.name, message: detail,
                    validating: { Self.iCloudCopyNameIssue($0, source: selectedSource) }), canContinue() else { return }
            try offer?.requireCurrent()
            let latestRoots = Array(Set(roots + browser.chosenCloudRoots))
            command.show(.preparing)
            let plan = try await engine.prepareICloudLocalCopy(selectedSource, in: destination, name: name, excluding: latestRoots, retaining: access)
            guard canContinue(), !KnownCloudLocation.contains(file.url, including: browser.chosenCloudRoots) else { return }
            do {
                let progress = selectedSource.byteCount > TextDocumentValue.maximumBytes ? command.stagingProgress : nil
                let result = try await submitICloudTextCopy(plan, using: engine, retaining: access,
                    isCurrent: { canContinue() && offer?.isCurrent != false }, onSubmit: { command.show(.creating) },
                    reportingStagedBytes: progress)
                Self.recordICloudFolderPublication(result, for: command, inChild: child != nil)
            } catch is CancellationError where !Task.isCancelled {
                try offer?.requireCurrent()
                throw CancellationError()
            }
        }
    }

    private static func iCloudCopyNameIssue(_ name: String, source: ICloudLocalCopySource) -> String? {
        if name.hasPrefix(".") || name.contains(":") || name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
            return "Choose a visible filename without colons or control characters."
        }
        return source.permitsFileExtension(in: name) ? nil : "Keep the original file extension."
    }

    func copyLocalFolderToICloud(_ choice: BrowserICloudTextFolder, from browser: BrowserViewController,
                                drop: LocalFileDropSource? = nil) {
        fromICloudFolder(choice, browser: browser) { [self] command in
            let window = command.window, engine = command.engine
            let initialRoots = browser.chosenCloudRoots
            @MainActor func roots() -> [URL] { Array(Set(initialRoots + browser.chosenCloudRoots)) }
            @MainActor func canContinue() -> Bool {
                command.isCurrent && window.isKeyWindow && window.attachedSheet == nil
            }
            let selected: URL
            if let drop {
                guard drop.observation != nil, drop.urls.count == 1, let url = drop.urls.first,
                      url.hasDirectoryPath, canContinue() else { return }
                selected = url
            } else {
                guard let url = await ResidentFileChooser.chooseFolder(in: window, prompt: "Review Folder",
                    message: "Choose a local folder with one to four supported files, each up to 1 MiB."), canContinue() else { return }
                selected = url
            }
            guard !KnownCloudLocation.contains(selected, including: roots()) else {
                browser.status.stringValue = "Choose a local folder outside cloud storage."
                return
            }
            command.show(.checkingSource)
            let lease = try await FolderAccessLease.acquireWithoutMaterializing(selected)
            guard canContinue() else { return }
            let access = FileAccessLifetimes(leases: choice.access.leases + (drop?.access.leases ?? []) + [lease])
            let source: ICloudLocalFolderCopySource
            do {
                source = try await engine.observeICloudLocalFolderCopySource(lease.url, excluding: roots(),
                    matching: drop?.observation, retaining: access)
            } catch FileOperationFailure.unsupported {
                if canContinue() { browser.status.stringValue = "Choose a flat local folder with up to four supported files, each 1 MiB or smaller." }
                return
            }
            guard canContinue() else { return }
            let list = source.files.map { "• " + $0.name }.joined(separator: "\n")
            let amount = FileSizeText.unsigned(source.byteCount)
            let detail = "In \(choice.folder.url.lastPathComponent)\n\n\(list)\n\n\(amount) · Files are copied one at a time. Open iCloud Copies to review an unfinished file. macOS manages iCloud sync."
            guard let name = await EditorCopyNameChooser.choose(in: window, title: "Copy Local Folder to iCloud",
                detail: detail, name: source.name, label: "New folder name", action: "Create Folder Copy"), canContinue() else { return }
            command.show(.preparing)
            try await engine.validateICloudLocalFolderCopySource(source, excluding: roots(), checkingContents: true, retaining: access)
            guard canContinue() else { return }
            let plan = try await engine.prepareICloudFolder(in: choice.folder, name: name, retaining: access)
            let madeFolder = try await submitICloudTextCopy(plan, using: engine, retaining: access, isCurrent: canContinue,
                onSubmit: { command.show(.creating) })
            guard case .createdLocally(let publication, false) = madeFolder else {
                Self.recordICloudFolderPublication(madeFolder, for: command)
                return
            }

            var result = ICloudCopyGroupResult()
            let canRecordProgress = choice.folder.url.path.utf8.elementsEqual(choice.folder.rootURL.path.utf8)
            var recording: ICloudFolderCopyProgressRecording?
            var progressUnavailable = false
            do {
                guard canContinue() else { throw CancellationError() }
                let child = try await engine.bindPublishedICloudFolder(publication, in: choice.folder, retaining: access)
                let plans = if source.files.count == 1, let file = source.files.first {
                    [try await engine.prepareICloudLocalCopy(file, in: child, name: file.name, excluding: roots(), retaining: access)]
                } else {
                    try await engine.prepareICloudLocalCopyGroup(source.files, in: child, excluding: roots(), retaining: access)
                }
                result = await publishICloudGroup(plans, for: command, retaining: access, isCurrent: { _ in canContinue() },
                    beforeEach: { copies in
                        try await engine.validateICloudLocalFolderCopySource(source, excluding: roots(), checkingContents: false, retaining: access)
                        try await engine.validateICloudFolderCopyProgress(copies, in: child, retaining: access)
                    }, afterEach: { copy in
                        guard canRecordProgress, !progressUnavailable else { return }
                        do {
                            if let recording {
                                try await engine.checkpointICloudFolderCopyProgress(recording, publication: copy)
                            } else {
                                recording = try await engine.beginICloudFolderCopyProgress(in: choice.folder, publication: publication,
                                    names: source.files.map(\.name), first: copy, retaining: access)
                            }
                        } catch { progressUnavailable = true }
                    })
                if result.outcome == .completed {
                    try await engine.validateICloudFolderCopyProgress(result.copies, in: child, retaining: access)
                    if let recording, !progressUnavailable {
                        do { try await engine.finishICloudFolderCopyProgress(recording) }
                        catch { progressUnavailable = true }
                    }
                }
            } catch {
                result.interrupt(error, changedSelection: nil)
            }
            guard command.ownsVisit() else { return }
            let savedProgress = recording != nil && (result.outcome != .completed || progressUnavailable)
            recording = nil
            command.show(.folderCopyFinished(completed: result.copies.count, total: source.files.count,
                         outcome: result.outcome, savedProgress: savedProgress),
                         publication: publication)
            if canContinue() {
                browser.revealICloudPublicationOnRefresh(publication, ifStillSelecting: command.initialSelection)
            }
            browser.refreshAfterDirectoryOperation()
            let message = result.reason ?? (result.outcome == .needsReview
                ? "Choose Review iCloud Copies to check the recorded file." : "Created \(name) on this Mac. macOS manages iCloud sync.")
            browser.status.stringValue = message + (progressUnavailable ? " Some folder copy progress could not be saved or cleared."
                : savedProgress && result.outcome != .needsReview ? " Review iCloud Copies shows the saved local progress." : "")
        }
    }

    private func copyLocalGroupToICloud(_ files: [(url: URL, source: ICloudLocalCopySource)], in folder: ICloudTextCopyFolder,
                                      access: FileAccessLifetimes, roots: [URL], offer: BrowserLocalCopyOffer?,
                                      command: ICloudFolderCommand) async throws {
        let browser = command.browser, window = command.window, engine = command.engine
        let sources = files.map(\.source)
        guard sources.allSatisfy({ Self.iCloudCopyNameIssue($0.name, source: $0) == nil }) else { throw FileOperationFailure.invalidRequest }
        let label = folder.url.lastPathComponent.components(separatedBy: .newlines).joined(separator: " ")
        let bytes = sources.reduce(0) { $0 + UInt64($1.byteCount) }
        guard await FileUploadGroupReview.choose(names: sources.map(\.name), bytes: bytes, destination: label, in: window, kind: .iCloud),
              command.isCurrent, window.isKeyWindow, window.attachedSheet == nil else { return }
        try offer?.requireCurrent()
        let excluded = Array(Set(roots + browser.chosenCloudRoots))
        command.show(.preparing)
        let plans = try await engine.prepareICloudLocalCopyGroup(sources, in: folder, excluding: excluded, retaining: access)
        let result = await publishICloudGroup(plans, for: command, retaining: access, isCurrent: { index in
            command.isCurrent && window.isKeyWindow && window.attachedSheet == nil && offer?.isCurrent != false
                && !KnownCloudLocation.contains(files[index].url, including: browser.chosenCloudRoots)
        }, changedSelection: { offer?.isCurrent == false ? offer?.changeMessage : nil })
        guard command.ownsVisit() else { return }
        command.show(.groupFinished(completed: result.copies.count, total: plans.count, outcome: result.outcome))
        if !result.copies.isEmpty || result.outcome == .needsReview { browser.refreshAfterDirectoryOperation() }
        browser.status.stringValue = result.reason ?? (result.outcome == .needsReview
            ? "Open Review iCloud Copies to check the recorded file." : "macOS manages iCloud sync.")
    }

    private struct ICloudCopyGroupResult {
        var copies: [ICloudTextCopyPublication] = []
        var outcome = BrowserICloudFolderActivity.GroupEnd.completed
        var reason: String?

        mutating func interrupt(_ error: any Error, changedSelection: String?) {
            if Task.isCancelled || (error is CancellationError && changedSelection == nil) {
                outcome = .stopped
                reason = "Copy stopped."
            } else {
                outcome = .blocked
                reason = changedSelection ?? (error as? FileOperationFailure)?.userMessage ?? "The next file could not be created."
            }
        }
    }

    private func publishICloudGroup(_ plans: [ICloudTextCopyPlan], for command: ICloudFolderCommand,
        retaining access: FileAccessLifetimes, isCurrent: @MainActor (Int) -> Bool,
        changedSelection: @MainActor () -> String? = { nil },
        beforeEach: @MainActor ([ICloudTextCopyPublication]) async throws -> Void = { _ in },
        afterEach: @MainActor (ICloudTextCopyPublication) async -> Void = { _ in }) async -> ICloudCopyGroupResult {
        var group = ICloudCopyGroupResult()
        for (index, plan) in plans.enumerated() {
            do {
                guard isCurrent(index) else { throw CancellationError() }
                try await beforeEach(group.copies)
                let result = try await submitICloudTextCopy(plan, using: command.engine, retaining: access, isCurrent: { isCurrent(index) },
                    onSubmit: { command.show(.copyingGroup(completed: group.copies.count, total: plans.count)) })
                switch result {
                case .createdLocally(let publication, let privateReviewPending):
                    group.copies.append(publication)
                    await afterEach(publication)
                    if privateReviewPending { group.outcome = .needsReview }
                case .notCreatedNeedsReview, .needsReview: group.outcome = .needsReview
                }
                if group.outcome == .needsReview { break }
            } catch {
                group.interrupt(error, changedSelection: changedSelection())
                break
            }
        }
        return group
    }

    private static func recordICloudFolderPublication(_ result: ICloudTextCopyOutcome, for command: ICloudFolderCommand,
                                                      inChild: Bool = false) {
        guard command.ownsVisit() else { return }
        let browser = command.browser
        switch result {
        case .createdLocally(let publication, let privateReviewPending):
            let statusSource = privateReviewPending || publication.isFolder || inChild ? nil : publication
            command.show(privateReviewPending ? .localRecordReview(.copies, "Created on this Mac · Review the local record")
                : .createdLocally, publication: statusSource)
            if command.isCurrent && !privateReviewPending && !inChild {
                browser.revealICloudPublicationOnRefresh(publication, ifStillSelecting: command.initialSelection)
            }
            browser.refreshAfterDirectoryOperation()
            let location = inChild ? " in " + publication.destination.deletingLastPathComponent().lastPathComponent : ""
            browser.status.stringValue = "Created \(publication.destination.lastPathComponent)\(location) on this Mac. macOS manages iCloud sync."
                + (privateReviewPending ? " Open Review iCloud Copies to check the local record." : "")
        case .notCreatedNeedsReview(let destination):
            command.show(.localRecordReview(.copies, "Copy wasn’t created · Review the local record"))
            browser.status.stringValue = "\(destination.lastPathComponent) could not be created. Open Review iCloud Copies."
        case .needsReview(let destination):
            command.show(.needsReview)
            browser.status.stringValue = "Open Review iCloud Copies to check \(destination.lastPathComponent) before trying again."
        }
    }

    func checkICloudFolderCopySync(_ activity: BrowserICloudFolderActivity, in choice: BrowserICloudTextFolder,
                                  from browser: BrowserViewController) {
        guard activity.phase.isSettled, browser.currentICloudFolderActivity == activity,
              activity.folder == choice.id, let publication = activity.publication, !publication.isFolder,
              publication.destination.deletingLastPathComponent().path.utf8.elementsEqual(choice.folder.url.path.utf8) else { return }
        fromICloudFolder(choice, browser: browser, action: .copyActivity) { command in
            guard command.browser.currentICloudFolderActivity == activity else { return }
            command.show(.checkingSync)
            let message: String
            do {
                let status = try await command.browser.fileSystem.observeICloudCopySyncStatus(publication, retaining: choice.access)
                message = Self.iCloudSyncMessage(status)
            } catch is CancellationError { return }
            catch { message = "The copy changed or macOS could not report sync status." }
            guard command.isCurrent else { return }
            command.show(.syncStatus(message), publication: publication)
        }
    }

    func reviewICloudCopies(in choice: BrowserICloudTextFolder, from browser: BrowserViewController) {
        fromICloudFolder(choice, browser: browser, action: .copyActivity) { command in
            let browser = command.browser, window = command.window, engine = command.engine
            command.show(.checkingCopies)
            let copies = try? await engine.pendingICloudTextCopies(in: choice.folder, includingSubfolders: true)
            guard !Task.isCancelled else { return }
            let progress: [ICloudFolderCopyProgressReview]? = if Self.iCloudCopiesAvailable {
                try? await engine.pendingICloudFolderCopyProgress(in: choice.folder)
            } else { [] }
            let records = (copies ?? []).map(ICloudCopyReviewChoice.copy) + (progress ?? []).map(ICloudCopyReviewChoice.folder)
            let unavailable = copies == nil || progress == nil
            guard command.isCurrent, window.isKeyWindow, window.attachedSheet == nil else { return }
            guard !records.isEmpty else {
                command.clear()
                browser.status.stringValue = unavailable ? "Traverse could not read all local iCloud copy records."
                    : "No iCloud copies in this folder or its subfolders need review."
                browser.restoreICloudFolderReview()
                return
            }
            guard let selected = await Self.chooseICloudCopyActivity(records, in: window,
                relativeTo: choice.folder.url, unavailable: unavailable),
                  command.isCurrent, window.isKeyWindow, window.attachedSheet == nil else { return }
            let record: ICloudTextCopyReview
            switch selected {
            case .copy(let copy): record = copy
            case .folder(let progress):
                try await Self.reviewICloudFolderCopyProgress(progress, in: choice, for: command)
                return
            }
            if record.canClearPrivateRecord {
                try await engine.clearICloudTextCopyRecord(record)
                if records.count == 1 || unavailable { command.clear(); browser.restoreICloudFolderReview() }
                else { command.show(.needsReview) }
                if command.isCurrent { browser.status.stringValue = "Cleared the local iCloud copy record." }
            } else {
                let url = try await engine.verifyICloudTextCopy(record, in: choice.folder, retaining: choice.access)
                if records.count == 1 || unavailable { command.clear(); browser.restoreICloudFolderReview() }
                else { command.show(.needsReview) }
                if command.ownsVisit() {
                    browser.status.stringValue = "Verified \(url.lastPathComponent) on this Mac. macOS manages iCloud sync."
                    browser.refreshAfterDirectoryOperation()
                }
            }
        }
    }

    private static func reviewICloudFolderCopyProgress(_ record: ICloudFolderCopyProgressReview,
        in choice: BrowserICloudTextFolder, for command: ICloudFolderCommand) async throws {
        let window = command.window, engine = command.engine
        let verified: Int?
        do { verified = try await engine.checkICloudFolderCopyProgress(record, in: choice.folder, retaining: choice.access) }
        catch is CancellationError { return }
        catch { verified = nil }
        guard command.isCurrent, window.isKeyWindow, window.attachedSheet == nil else { return }
        var detail = "Traverse saved local verification for \(record.recordedCount) of \(record.plannedCount) planned files."
        if let verified {
            if verified == 0 {
                detail += "\n\nThe first saved file could not be verified on this Mac."
            } else if verified == record.recordedCount {
                detail += "\n\nAll saved files still match on this Mac."
            } else {
                detail += "\n\nThe first \(verified) saved files still match on this Mac."
            }
        } else {
            detail += "\n\nTraverse could not check the saved files on this Mac."
        }
        detail += "\n\nmacOS manages iCloud sync. Clearing this record removes only the saved folder progress from Traverse."
        guard await confirm(in: window, title: record.destination.lastPathComponent, message: detail, action: "Clear Local Record"),
              command.isCurrent, window.isKeyWindow, window.attachedSheet == nil else { return }
        try await engine.clearICloudFolderCopyProgress(record, in: choice.folder)
        guard command.ownsVisit() else { return }
        command.clear()
        command.browser.restoreICloudFolderReview()
        if command.isCurrent { command.browser.status.stringValue = "Cleared the local folder copy progress record." }
    }

    func renameICloudItem(_ row: FileEntry, in choice: BrowserICloudTextFolder, from browser: BrowserViewController) {
        guard row.kind == .file || row.kind == .directory else { return }
        let presentation = browser.filePresentationID
        let folder = row.kind == .directory
        fromICloudFolder(choice, browser: browser, action: folder ? .developmentOnly : .renameFile) { [self] command in
            let browser = command.browser, window = command.window, engine = command.engine
            @MainActor func canSubmit(returningFromSheet: Bool = false) -> Bool {
                let returningFocus = returningFromSheet && NSApp.isActive && NSApp.keyWindow == nil
                guard command.isCurrent, window.attachedSheet == nil, window.isKeyWindow || returningFocus,
                      browser.filePresentationID == presentation, browser.selectedURLs == [row.url],
                      let index = browser.rowsByURL[row.url], browser.displayedEntries.indices.contains(index) else { return false }
                return browser.displayedEntries[index] == row
            }
            @MainActor func hasOriginalEditor(_ url: URL) -> Bool {
                openDocument(at: url) != nil || openingURLs.contains(url.standardizedFileURL)
            }
            command.show(.checkingRename)
            let selection = try await folder
                ? engine.observeICloudEmptyFolderRename(row, in: choice.folder, retaining: choice.access)
                : engine.observeICloudRename(row, in: choice.folder, retaining: choice.access)
            guard canSubmit() else { return }
            if !folder, hasOriginalEditor(selection.url) {
                browser.status.stringValue = "Close the editor for this iCloud file before renaming it."
                return
            }
            let nameSheet = NativeTextInputSheet(title: folder ? "Rename Empty iCloud Folder" : "Rename iCloud File",
                confirmTitle: "Rename", message: "Choose an unused name in this folder. macOS manages iCloud sync.",
                initial: selection.name, fieldLabel: folder ? "Folder name" : "File name", validate: selection.issue(with:))
            guard let name = await nameSheet.choose(in: window), canSubmit(returningFromSheet: true) else { return }
            let permit = try await acquireMutation(engine)
            defer { mutationAdmission.finish(permit) }
            guard canSubmit(), folder || !hasOriginalEditor(selection.url) else { return }
            command.show(.renaming)
            let outcome = try await folder
                ? engine.renameICloudEmptyFolder(selection, to: name, retaining: choice.access)
                : engine.renameICloudFile(selection, to: name, retaining: choice.access)
            switch outcome {
            case .renamedLocally(let destination, let reviewPending):
                command.show(reviewPending ? .localRecordReview(.renames, "Renamed on this Mac · Review the local record")
                    : .syncStatus("Renamed on this Mac · macOS manages sync"))
                if canSubmit() { browser.inlineRename.preserveListedRename(from: row, to: destination) }
            case .notRenamedNeedsReview:
                command.show(.localRecordReview(.renames, "Name stayed the same · Review the local record"))
            case .needsReview:
                command.show(.renameNeedsReview)
            }
            if command.ownsVisit() { browser.refreshAfterDirectoryOperation() }
        }
    }

    func duplicateICloudFile(_ row: FileEntry, in choice: BrowserICloudTextFolder, from browser: BrowserViewController) {
        let presentation = browser.filePresentationID
        fromICloudFolder(choice, browser: browser) { [self] command in
            let window = command.window, engine = command.engine
            @MainActor func canSubmit(returningFromSheet: Bool = false) -> Bool {
                let returningFocus = returningFromSheet && NSApp.isActive && NSApp.keyWindow == nil
                guard command.isCurrent, window.isKeyWindow || returningFocus, window.attachedSheet == nil,
                      browser.filePresentationID == presentation, browser.selectedURLs == [row.url],
                      let index = browser.rowsByURL[row.url], browser.displayedEntries.indices.contains(index)
                else { return false }
                return browser.displayedEntries[index] == row
            }
            command.show(.preparing)
            let selection = try await engine.observeICloudResidentCopy(row, in: choice.folder, retaining: choice.access)
            guard canSubmit() else { return }
            let filename = selection.name as NSString
            let suffix = filename.pathExtension.isEmpty ? "" : "." + filename.pathExtension
            let suggested = filename.deletingPathExtension + " Copy" + suffix
            let initial = selection.duplicateNameIssue(suggested) == nil ? suggested : "Text Copy" + suffix
            let nameSheet = NativeTextInputSheet(title: "Duplicate iCloud File", confirmTitle: "Duplicate",
                message: "Create a new copy in this folder and keep the original. macOS may download the source while it reads the file.",
                initial: initial, fieldLabel: "File name", validate: selection.duplicateNameIssue)
            guard let name = await nameSheet.choose(in: window), canSubmit(returningFromSheet: true) else { return }
            let plan = try await engine.prepareICloudResidentDuplicate(selection, named: name, retaining: choice.access)
            let result = try await submitICloudTextCopy(plan, using: engine, retaining: choice.access,
                isCurrent: { canSubmit() }, onSubmit: { command.show(.creating) })
            Self.recordICloudFolderPublication(result, for: command)
        }
    }

    func reviewICloudRenames(in choice: BrowserICloudTextFolder, from browser: BrowserViewController) {
        fromICloudFolder(choice, browser: browser, action: .renameActivity) { command in
            let browser = command.browser, window = command.window, engine = command.engine
            command.show(.checkingRenameRecords)
            let records = try await engine.pendingICloudRenames(in: choice.folder, retaining: choice.access)
            guard command.isCurrent, window.isKeyWindow, window.attachedSheet == nil else { return }
            guard !records.isEmpty else {
                command.clear()
                browser.status.stringValue = "No iCloud renames in this folder need review."
                browser.restoreICloudFolderReview()
                return
            }
            let rows = records.map { record -> NativeChoiceSheet<ICloudRenameReview>.Row in
                let label = switch record.state {
                case .interruptedPreparation: "Preparation interrupted"
                case .didNotRename: "Rename did not occur"
                case .atOriginalName: "Found at original name on this Mac"
                case .atNewName: "Found at new name on this Mac"
                case .uncertain: "The selected item’s location could not be confirmed"
                case .retirementPending: "Private record needs cleanup"
                }
                let title = [record.originalName, record.intendedName].compactMap { $0 }.joined(separator: " → ")
                return .init(title: title.isEmpty ? "Local record" : title, detail: label, value: record, isEnabled: record.canRetire)
            }
            let sheet = NativeChoiceSheet(title: "iCloud Renames", heading: "Rename Review", confirm: "Clear Local Record",
                rows: rows, note: "Review the item’s location on this Mac. Clearing removes the local review record.")
            guard let review = await sheet.choose(in: window), command.isCurrent, window.attachedSheet == nil,
                  (window.isKeyWindow || NSApp.isActive && NSApp.keyWindow == nil), review.canRetire else { return }
            try await engine.retireICloudRename(review, in: choice.folder, retaining: choice.access)
            if records.count > 1 { command.show(.renameNeedsReview) }
            else { command.clear(); browser.restoreICloudFolderReview() }
            if command.isCurrent { browser.status.stringValue = "Cleared the local iCloud rename record." }
        }
    }

    @discardableResult
    func moveICloudFile(_ row: FileEntry, from source: BrowserICloudTextFolder, browser: BrowserViewController,
                        to destination: BrowserICloudTextFolder, pane: LocalPaneDestination) -> Bool {
        let presentation = browser.filePresentationID
        return fromICloudFolder(source, browser: browser) { [self] command in
            let browser = command.browser, window = command.window, engine = command.engine
            @MainActor func currentPeer() -> BrowserViewController? {
                guard let peer = pane.currentBrowser(from: browser), peer.viewIfLoaded?.window === window,
                      peer.chosenICloudTextFolder?.id == destination.id, peer.recoverableFileOperations === engine else { return nil }
                return peer
            }
            @MainActor func canSubmit(returningFromSheet: Bool = false) -> Bool {
                let returningFocus = returningFromSheet && NSApp.isActive && NSApp.keyWindow == nil
                guard command.isCurrent, window.attachedSheet == nil, window.isKeyWindow || returningFocus,
                      browser.filePresentationID == presentation, browser.selectedURLs == [row.url],
                      let index = browser.rowsByURL[row.url], browser.displayedEntries.indices.contains(index),
                      browser.displayedEntries[index] == row, currentPeer() != nil,
                      opening[destination.id] == nil else { return false }
                return true
            }
            @MainActor func hasOriginalEditor(_ selection: ICloudPaneMoveSelection) -> Bool {
                [selection.sourceURL, selection.destinationURL].contains { url in
                    openDocument(at: url) != nil || openingURLs.contains(url.standardizedFileURL)
                }
            }
            let access = FileAccessLifetimes(leases: source.access.leases + destination.access.leases)
            command.show(.checkingMove)
            let selection: ICloudPaneMoveSelection
            do {
                selection = try await engine.observeICloudPaneMove(row, from: source.folder, to: destination.folder, retaining: access)
            } catch FileOperationFailure.unsupported {
                if canSubmit() {
                    browser.status.stringValue = "Choose an unshared, downloaded iCloud file with owner-only access in this folder."
                }
                return
            }
            guard canSubmit() else { return }
            guard !hasOriginalEditor(selection) else {
                browser.status.stringValue = "Close the editor for this file or its destination before moving it."
                return
            }
            let alert = NSAlert()
            alert.messageText = "Move “\(selection.name)” to the other pane?"
            alert.informativeText = pane.title + "\n\nTraverse moves this file on this Mac. macOS manages iCloud sync."
            alert.addButton(withTitle: "Move File")
            alert.addButton(withTitle: "Cancel")
            guard try await OperationWindowPrompt().present(alert, in: window) == .alertFirstButtonReturn,
                  canSubmit(returningFromSheet: true) else { return }
            let permit = try await acquireMutation(engine)
            defer { mutationAdmission.finish(permit) }
            guard canSubmit(), !hasOriginalEditor(selection) else { return }
            command.show(.moving)
            let outcome = try await engine.moveICloudFile(selection, retaining: access)
            switch outcome {
            case .movedLocally(_, let reviewPending):
                command.show(reviewPending ? .localRecordReview(.moves, "Moved on this Mac · Review the local record")
                    : .syncStatus("Moved on this Mac · macOS manages sync"))
            case .notMovedNeedsReview:
                command.show(.localRecordReview(.moves, "Move didn’t occur · Review the local record"))
            case .needsReview:
                command.show(.moveNeedsReview)
            }
            if command.ownsVisit() { browser.refreshAfterDirectoryOperation() }
            if let peer = currentPeer() {
                peer.refreshAfterDirectoryOperation()
                peer.restoreICloudFolderReview()
            }
        }
    }

    func reviewICloudMoves(in choice: BrowserICloudTextFolder, from browser: BrowserViewController) {
        fromICloudFolder(choice, browser: browser) { command in
            let browser = command.browser, window = command.window, engine = command.engine
            command.show(.checkingMoveRecords)
            let records = try await engine.pendingICloudMoves(in: choice.folder, retaining: choice.access)
            guard command.isCurrent, window.isKeyWindow, window.attachedSheet == nil else { return }
            guard !records.isEmpty else {
                command.clear()
                browser.status.stringValue = "No iCloud moves in this folder need review."
                browser.restoreICloudFolderReview()
                return
            }
            let rows = records.map { record -> NativeChoiceSheet<ICloudPaneMoveReview>.Row in
                let label = switch record.state {
                case .notMoved: "Move did not occur"
                case .atSource: "Found in the original folder on this Mac"
                case .atDestination: "Found in the receiving folder on this Mac"
                case .uncertain: "The file’s location could not be confirmed"
                case .retirementPending: "Private record needs cleanup"
                }
                let path = [record.source, record.destination].compactMap { $0 }.joined(separator: " → ")
                return .init(title: record.name ?? "Local record", detail: path.isEmpty ? label : path + " · " + label,
                             value: record, isEnabled: record.canRetire)
            }
            let sheet = NativeChoiceSheet(title: "iCloud Moves", heading: "Move Review", confirm: "Clear Local Record",
                rows: rows, note: "Review the file’s location on this Mac. Clearing removes the local review record.")
            guard let review = await sheet.choose(in: window), command.isCurrent, window.attachedSheet == nil,
                  (window.isKeyWindow || NSApp.isActive && NSApp.keyWindow == nil), review.canRetire else { return }
            try await engine.retireICloudMove(review, in: choice.folder, retaining: choice.access)
            command.clear()
            browser.restoreICloudFolderReview()
            if command.isCurrent { browser.status.stringValue = "Cleared the local iCloud move record." }
        }
    }

    @MainActor private struct ICloudFolderCommand {
        let browser: BrowserViewController, window: NSWindow, engine: RecoverableFileOperations
        let id: UUID, visit: UUID, folder: UUID
        let initialSelection: Set<URL>
        let ownsVisit: () -> Bool

        var isCurrent: Bool { !Task.isCancelled && browser.isActiveCommandPane && ownsVisit() }

        var stagingProgress: @Sendable (Int, Int) -> Void {
            let command = id
            return { [weak browser] completed, total in
                Task { @MainActor in browser?.updateICloudStagedBytes(completed, of: total, command: command) }
            }
        }

        func show(_ phase: BrowserICloudFolderActivity.Phase, publication: ICloudTextCopyPublication? = nil) {
            guard ownsVisit(), !Task.isCancelled || phase.isSettled else { return }
            browser.iCloudFolderActivity = .init(command: id, folder: folder, visit: visit, phase: phase, publication: publication)
            browser.updateLocalStatusContext()
        }

        func clear() {
            guard browser.iCloudFolderActivity?.command == id else { return }
            browser.iCloudFolderActivity = nil
            browser.updateLocalStatusContext()
        }
    }

    @discardableResult
    private func fromICloudFolder(_ choice: BrowserICloudTextFolder, browser: BrowserViewController,
                                 action: ICloudFolderAction = .developmentOnly,
                                 perform: @escaping @MainActor (ICloudFolderCommand) async throws -> Void) -> Bool {
        guard canRunICloudFolderCommand(choice, from: browser, action: action), let engine = browser.recoverableFileOperations,
              let window = browser.viewIfLoaded?.window, window.isKeyWindow else { return false }
        bindAdmissionSignalsIfNeeded()
        let visit = browser.locationVisitID, id = UUID(), previous = browser.currentICloudFolderActivity
        opening[choice.id] = Task { [weak self, weak browser, weak window] in
            guard let self else { return }
            defer { opening.removeValue(forKey: choice.id) }
            guard let browser, let window else { return }
            let command = ICloudFolderCommand(browser: browser, window: window, engine: engine, id: id, visit: visit, folder: choice.id,
                                             initialSelection: browser.selectedURLs) {
                !self.reviewingTermination && !self.terminationPrepared && !browser.isBrowserSuspended
                    && browser.locationVisitID == visit && browser.chosenICloudTextFolder?.id == choice.id
                    && browser.recoverableFileOperations === engine && browser.viewIfLoaded?.window === window && window.isVisible
            }
            defer {
                if let activity = browser.iCloudFolderActivity, activity.command == id, !activity.phase.isSettled {
                    browser.iCloudFolderActivity = previous
                    browser.updateLocalStatusContext()
                }
            }
            guard command.isCurrent else { return }
            do { try await perform(command) }
            catch let changed as BrowserLocalCopyOffer.Changed {
                if command.isCurrent { browser.status.stringValue = changed.message }
            }
            catch {
                if command.isCurrent, window.isKeyWindow, window.attachedSheet == nil, !(error is CancellationError) {
                    browser.showOperationError(error)
                }
            }
        }
        return true
    }

    /// Publish the exact reviewed preview text through the ordinary Save As
    /// writer, then open only that receipt. The source has no Save token.
    func editLocalPreviewCopy(_ selection: LocalTextPreviewCopySource, reviewed: TextDocumentValue,
                              from browser: BrowserViewController, in window: NSWindow,
                              mayPresentChooser: @escaping @MainActor () -> Bool,
                              stillSelected: @escaping @MainActor () -> Bool) {
        guard LocalTextEditorFeature.ordinaryEnabled, !reviewingTermination, !terminationPrepared,
              !browser.isReadOnlyFileSession, let engine = browser.recoverableFileOperations,
              documentReservationCount + ApplicationRemoteTextEditors.shared.allTextReservationCount < 4,
              openingURLs.insert(selection.url).inserted else { return }
        bindAdmissionSignalsIfNeeded()
        let id = UUID()
        let context = Context(browser: browser, engine: engine)
        let asPropertyList = selection.convertedPropertyList != nil
        let cloudDraftFolder = asPropertyList ? nil : ICloudDraftFolder(original: selection, in: browser)
        opening[id] = Task { [weak self, weak browser, weak window] in
            guard let self else { return }
            var permit: UUID?
            defer {
                if let permit { self.mutationAdmission.finish(permit) }
                self.openingURLs.remove(selection.url)
                self.opening.removeValue(forKey: id)
            }
            guard let browser, let window else { return }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && !self.reviewingTermination && !self.terminationPrepared && window.isVisible
                    && !browser.isBrowserSuspended && browser.recoverableFileOperations === engine && stillSelected()
            }
            guard isCurrent(), mayPresentChooser(), window.attachedSheet == nil else { return }
            let suggestedDirectory = await self.previewCopySuggestedDirectory(from: browser, engine: engine)
            guard isCurrent(), mayPresentChooser(), window.attachedSheet == nil else { return }
            let sourceName = selection.url.lastPathComponent
            let suggestedName = asPropertyList ? (sourceName as NSString).deletingPathExtension + " XML.plist" : sourceName
            let choice = await self.chooseLocalCopyDestination(in: window, context: context,
                suggestedName: suggestedName, suggestedDirectory: suggestedDirectory,
                message: asPropertyList ? "Save an XML property list in a local folder, then open it for editing." : nil,
                contentType: asPropertyList ? .propertyList : nil)
            guard let choice, isCurrent() else { return }
            defer { withExtendedLifetime(choice.access) {} }
            do {
                let destination = try await engine.observeLocalTextCopyDestination(choice.directory, chosenCloudRoots: choice.chosenCloudRoots)
                guard let directory = destination.urls.first else { throw FileOperationFailure.invalidRequest }
                let target = EditorSaveDestination(directory: directory, name: choice.name, access: choice.access,
                                                   chosenCloudRoots: choice.chosenCloudRoots)
                let sourceAccess = await browser.accessLifetime(for: [selection.url])
                defer { withExtendedLifetime(sourceAccess) {} }
                permit = try await self.acquireMutation(engine)
                guard isCurrent(), window.attachedSheet == nil else { return }
                let reply = try await self.publishTextCopy(reviewed, generation: id, destination: target,
                    window: window, engine: engine, observing: destination, previewCopy: selection, allowsPublication: isCurrent)
                if let owner = permit { self.mutationAdmission.finish(owner); permit = nil }
                browser.inspectOperationRecovery()
                switch reply {
                case .saved(let receipt) where receipt.generation == id && receipt.document.contents.encoded == reviewed.encoded:
                    let isCurrentSelection = isCurrent()
                    let refreshesOrigin = isCurrentSelection && browser.location.directoryURL == directory
                    self.coordinator.reloadLocalDirectory(directory, excluding: refreshesOrigin ? browser : nil)
                    guard isCurrentSelection else { return }
                    browser.status.stringValue = "Local copy saved."
                    if refreshesOrigin { browser.loadLocation() }
                    self.opening.removeValue(forKey: id)
                    let delivered = receipt.openingSelection
                    if self.openDocument(at: delivered.url.standardizedFileURL) != nil {
                        browser.status.stringValue = "Local copy saved. Close the older editor with this name before opening it."
                        return
                    }
                    let lease = (target.access as? FileAccessLifetimes)?.leaseCovering(delivered.url)
                    let base = cloudDraftFolder != nil && EditorDraftChanges.canRetain(reviewed) ? reviewed : nil
                    self.open(delivered.url, context: context, parent: window, matching: delivered,
                        retainingFolderAccess: lease, cloudDraftFolder: cloudDraftFolder, openedOriginal: base) { [weak browser] message in
                        browser?.status.stringValue = message
                    }
                case .saved(let receipt):
                    _ = self.showResults(receipt.recordID, context: context)
                case .refused(let publication):
                    if let record = publication.recordID { _ = self.showResults(record, context: context) }
                    else if isCurrent(), case .failed(let failure) = publication.status { browser.showOperationError(failure) }
                case .publishedNeedsReload(let publication), .uncertain(let publication):
                    if case .publishedNeedsReload = reply, publication.generation == id,
                       publication.status == .succeeded, publication.recordID != nil {
                        self.coordinator.reloadLocalDirectory(directory)
                    }
                    if let record = publication.recordID { _ = self.showResults(record, context: context) }
                    if isCurrent() { browser.status.stringValue = "The copy needs review. Open Operation Recovery to see its result." }
                }
            } catch is CancellationError {
                return
            } catch FileOperationFailure.sourceChanged {
                if isCurrent() { browser.status.stringValue = "The source changed. Refresh Preview before making a copy." }
            } catch FileOperationFailure.copyMetadataMismatch {
                if isCurrent() { browser.status.stringValue = "This file’s protection can’t be verified for an editable text copy. Use Finder to copy it." }
            } catch FileOperationFailure.unsupported {
                if isCurrent() { browser.status.stringValue = "Choose a writable local folder for the copy. Known cloud storage locations are excluded." }
            } catch {
                if isCurrent() { browser.showOperationError(error) }
            }
        }
    }

    private func previewCopySuggestedDirectory(from browser: BrowserViewController, engine: RecoverableFileOperations) async -> URL? {
        let candidates = LocalPaneDestination.available(from: browser, excluding: browser.location.directoryURL)
        guard candidates.count == 1, let candidate = candidates.first else { return nil }
        let access = await browser.accessLifetime(for: [candidate.directory])
        defer { withExtendedLifetime(access) {} }
        guard let observed = try? await engine.observeLocalTextCopyDestination(candidate.directory, chosenCloudRoots: browser.chosenCloudRoots),
              !Task.isCancelled,
              LocalPaneDestination.available(from: browser, excluding: browser.location.directoryURL) == candidates
        else { return nil }
        return observed.urls.first
    }

    #if DEBUG
    var previewCopyDestinationForVerification: (@MainActor (NSWindow, URL?) async -> EditorSaveDestination?)?
    func documentForVerification(at url: URL) -> LocalTextDocumentController? {
        openDocument(at: url)
    }
    var waitingMutationsForVerification: Int { mutationAdmission.waitingCount }
    var reviewingTerminationForVerification: Bool { reviewingTermination }
    var pendingHistoricalReviewsForVerification: Int { historicalReviews.count }
    var afterHistoricalAccessForVerification: (() async -> Void)?
    #endif

    private func openDocument(at url: URL) -> LocalTextDocumentController? {
        let canonical = url.standardizedFileURL
        return documents.values.first { $0.document.currentURL.standardizedFileURL == canonical }?.document
    }

    func reviewSource(for url: URL) -> GitLocalFileReview {
        .init(url: url, hasDraft: { [weak self] in self?.openDocument(at: url)?.canCaptureDraft == true },
            captureDraft: { [weak self] in self?.openDocument(at: url)?.captureDraft() })
    }

    /// Bind a comparison to the existing document even if this path later
    /// closes and opens in a different editor. Refresh reads that same buffer.
    func capturedEditorSource(for url: URL) -> (@MainActor () -> EditorComparisonCapture.Side?)? {
        guard let document = openDocument(at: url), document.canCaptureCurrentText else { return nil }
        return { [weak document] in
            guard let document, document.currentURL.standardizedFileURL == url.standardizedFileURL else { return nil }
            return document.captureCurrentText()
        }
    }

    /// Admit the complete explicit selection before reserving any new document.
    /// Each file still opens through its existing concrete access/Save owner.
    func openSelection(_ urls: [URL], from browser: BrowserViewController) {
        let admitted = admittedOpenSelection(urls) { browser.status.stringValue = $0 }
        for url in admitted { open(url, from: browser) }
    }

    func openCheckedSelection(_ selections: [LocalTextOpenSelection], from browser: BrowserViewController,
                              retaining access: FileAccessLifetimes, report: (String) -> Void) {
        guard let parent = browser.view.window else { return }
        // Saved Names can supply a read-only leaf reference for validation.
        // Editing uses the existing folder grant when this edition needs one.
        if TraverseAccessPolicy.requiresFolderSelection && !selections.allSatisfy({ access.covers($0.url.deletingLastPathComponent()) }) {
            report(selections.count == 1 ? "Choose its containing folder to open this result in the editor."
                : "Choose the containing folders to open these results in the editor.")
            return
        }
        for url in admittedOpenSelection(selections.map(\.url), report: report) {
            guard let selection = selections.first(where: { $0.url == url }) else { continue }
            open(selection, from: browser, in: parent,
                 retainingFolderAccess: access.leaseCovering(url.deletingLastPathComponent()), report: report)
        }
    }

    private func admittedOpenSelection(_ urls: [URL], report: (String) -> Void) -> [URL] {
        guard !urls.isEmpty, urls.count <= 4, urls.allSatisfy(\.isFileURL) else { return [] }
        var seen = Set<URL>()
        let unique = urls.filter { seen.insert($0.standardizedFileURL).inserted }
        let existing = Set(documents.values.map { $0.document.currentURL.standardizedFileURL })
        let required = unique.filter { !existing.contains($0.standardizedFileURL) && !openingURLs.contains($0.standardizedFileURL) }.count
        guard documentReservationCount + ApplicationRemoteTextEditors.shared.allTextReservationCount + required <= 4 else {
            report("Close another editor before opening this selection. Up to four text documents can be open at once.")
            return []
        }
        return unique
    }

    func open(_ url: URL, from browser: BrowserViewController) {
        guard !browser.isBrowserSuspended, let engine = browser.recoverableFileOperations else { return }
        open(url, context: Context(browser: browser, engine: engine), parent: browser.view.window) { [weak browser] message in
            browser?.status.stringValue = message
        }
    }

    func open(_ selection: LocalTextOpenSelection, from browser: BrowserViewController,
              in parent: NSWindow, repository: GitRepositoryLocation? = nil, access: FolderAccessController? = nil,
              retainingFolderAccess: FolderAccessLease? = nil, driveOrigin: GoogleDriveDraftOrigin? = nil,
              dropboxOrigin: DropboxDraftOrigin? = nil, connectedDraft: EditorConnectedDraft? = nil,
              report: (String) -> Void) {
        guard !browser.isBrowserSuspended, let engine = browser.recoverableFileOperations else { return }
        open(selection.url, context: Context(browser: browser, engine: engine, access: access), parent: parent,
             repository: repository, matching: selection, retainingFolderAccess: retainingFolderAccess,
             driveOrigin: driveOrigin, dropboxOrigin: dropboxOrigin, connectedDraft: connectedDraft, report: report)
    }

    private func open(_ url: URL, context: Context, parent: NSWindow?, visit: EditorSidebarVisit? = nil,
                      jump: EditorFileJump? = nil, repository: GitRepositoryLocation? = nil,
                      matching selection: LocalTextOpenSelection? = nil,
                      retainingFolderAccess: FolderAccessLease? = nil, driveOrigin: GoogleDriveDraftOrigin? = nil,
                      dropboxOrigin: DropboxDraftOrigin? = nil, connectedDraft: EditorConnectedDraft? = nil,
                      cloudDraftFolder: ICloudDraftFolder? = nil, openedOriginal: TextDocumentValue? = nil,
                      report: (String) -> Void) {
        guard LocalTextEditorFeature.ordinaryEnabled, !reviewingTermination, !terminationPrepared, url.isFileURL,
              parent?.attachedSheet == nil else { return }
        let canonical = url.standardizedFileURL
        if let existing = openDocument(at: canonical) {
            if let selection {
                guard let saved = existing.files.savedTextToken else {
                    report("The open editor is busy or needs to reload. Check the draft before opening this selection.")
                    return
                }
                guard saved.matchesSelectedObject(selection) else {
                    report("A different file is open at this path. Review its draft before opening this selection.")
                    return
                }
            }
            let controller = existing.window
            let native = controller.window
            if native?.isMiniaturized == true { native?.deminiaturize(nil) }
            if let native { native.tabGroup?.selectedWindow = native }
            controller.showWindow(nil); native?.makeKeyAndOrderFront(nil)
            if let jump { existing.revealFileJump(jump) }
            return
        }
        guard !openingURLs.contains(canonical) else { return }
        guard documentReservationCount + ApplicationRemoteTextEditors.shared.allTextReservationCount < 4 else {
            report("Close another editor to open this file. Up to four text documents can be open at once.")
            return
        }
        bindAdmissionSignalsIfNeeded()
        let ticket = UUID()
        openingURLs.insert(canonical)
        opening[ticket] = Task { [weak self, weak parent] in
            guard let self else { return }
            defer { self.opening.removeValue(forKey: ticket); self.openingURLs.remove(canonical) }
            let access = if let retainingFolderAccess { FileAccessLifetimes(leases: [retainingFolderAccess]) }
                else { await context.access.retainAccess(for: [url]) }
            guard !Task.isCancelled, !self.reviewingTermination, !self.terminationPrepared else { return }
            let files = LocalEditorFileSession(engine: context.engine, retaining: access)
            let document = LocalTextDocumentController(url: url, files: files,
                interactions: self.interactions(context, driveOrigin: driveOrigin, cloudDraftFolder: cloudDraftFolder,
                    dropboxOrigin: dropboxOrigin, connectedDraft: connectedDraft, localDraftURL: url),
                openedOriginal: openedOriginal, installChrome: { native in
                    native.isRestorable = false
                    ToolWindowChrome.install(in: native, settings: context.settings, section: .editorChrome)
                })
            document.window.bindPreferences(to: context.settings)
            document.window.surface.find.motion = { [weak settings = context.settings] in settings?.motion ?? .init() }
            let preferencesObservation = context.settings.$editorPreferences.removeDuplicates().sink { [weak document, weak settings = context.settings] value in
                guard let document, let settings else { return }
                document.applyEditorPreferences(value, pointSize: CGFloat(value.basePointSize) * settings.interfaceSize.scale)
            }
            self.documents[document.id] = .init(document: document, context: context,
                preferencesObservation: preferencesObservation)
            self.installFileSidebar(on: document, context: context, visit: visit, repository: repository)
            self.installDiagnostics(on: document)
            document.didClose = { [weak self] id in
                self?.documents.removeValue(forKey: id)
                self?.openFilesChanged.send()
                Task.detached(priority: .utility) {
                    await ManagedCloudCache.shared.removeDraft(at: url)
                }
            }
            document.didChangeURL = { [weak self, weak document] _, url in
                if url != canonical { dropboxOrigin?.retire() }
                document?.window.fileSidebar?.files?.documentChanged(to: url)
                self?.openFilesChanged.send()
                for browser in self?.coordinator.liveBrowsers ?? [] where !browser.isBrowserSuspended {
                    browser.inspectOperationRecovery()
                }
            }
            if let native = document.window.window {
                self.position(native, relativeTo: parent)
                InterfacePresentation.shared.register(document.window.surface)
            }
            document.showAndOpen(jump: jump, matching: selection)
            openFilesChanged.send()
        }
    }

    private func installFileSidebar(on document: LocalTextDocumentController, context: Context, visit: EditorSidebarVisit?,
                                    repository confirmedRepository: GitRepositoryLocation?) {
        guard let presentation = document.window.fileSidebar else { return }
        let repository: GitRepositoryLocation?
        if let confirmedRepository { repository = confirmedRepository }
        else if let browser = context.browser, browser.gitControls.isAvailable,
           browser.location.directoryURL?.standardizedFileURL == document.currentURL.deletingLastPathComponent().standardizedFileURL {
            repository = browser.gitControls.repository
        } else { repository = nil }
        let files = EditorFileSidebar(document: document.currentURL, fileSystem: context.fileSystem,
            access: context.access, settings: context.settings, visit: visit, repository: repository,
            openChanges: openFilesChanged.eraseToAnyPublisher(),
            openFiles: { [weak self] in self?.openFileList() ?? [] }) { [weak self, weak document] url, jump, selection in
                guard let self, let document, !document.isClosed, let native = document.window.window,
                      native.isKeyWindow else { return }
                self.open(url, context: context, parent: native, visit: document.window.fileSidebar?.visit, jump: jump,
                    matching: selection, report: document.window.reportNavigation)
            }
        files.onHistory = { [weak document] url in
            document?.window.openGitHistory(for: url, fileSystem: context.fileSystem, access: context.access, settings: context.settings)
        }
        files.onGitIndexAction = { [weak document] action in
            document?.editGitIndex(action, fileSystem: context.fileSystem, access: context.access, settings: context.settings)
        }
        files.onFolderReview = { [weak document] url, mode in
            guard let document, let workspace = context.browser?.workspace, !workspace.isClosing else {
                document?.window.reportNavigation("The browser workspace for this editor is unavailable.")
                return
            }
            document.window.openGitFolderReview(for: url, mode: mode, fileSystem: context.fileSystem,
                access: context.access, settings: context.settings, workspace: workspace)
        }
        files.onRevision = { [weak self, weak document] url, intent in
            document?.window.chooseGitRevision(for: url, intent: intent, fileSystem: context.fileSystem,
                                               access: context.access, settings: context.settings) {
                [weak self] in self?.openDocument(at: url)?.captureCurrentText()
            }
        }
        files.onWorktree = { [weak self, weak document] url in
            guard let document else { return }
            document.window.chooseGitWorktree(for: url, fileSystem: context.fileSystem, access: context.access,
                settings: context.settings, capture: { [weak document] in
                    guard let document, document.currentURL == url else { return nil }
                    return document.captureCurrentText()
                }, open: { [weak self, weak document] file, parent, origin in
                    guard let self, let document, !document.isClosed, parent.isKeyWindow else { return }
                    let current = document.window.fileSidebar?.visit
                    let visit = current.map { EditorSidebarVisit(shown: $0.shown, width: $0.width, folder: file.repository.root, mode: $0.mode) }
                    open(file.url, context: context, parent: parent, visit: visit,
                         jump: .init(destination: nil, origin: origin), repository: file.repository, matching: file.selection,
                         report: document.window.reportNavigation)
                })
        }
        document.window.onEditedChanged = { [weak self] in self?.openFilesChanged.send() }
        presentation.install(files, settings: context.settings, visit: visit)
        document.window.gitLineReview = .init(editor: document.window, fileSystem: context.fileSystem,
            folders: context.access, settings: context.settings)
    }

    private func openFileList() -> [EditorOpenFile] {
        documents.values.map {
            EditorOpenFile(url: $0.document.currentURL, isEdited: $0.document.isDirty)
        }.sorted {
            let ordering = $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent)
            return ordering == .orderedSame ? $0.url.path < $1.url.path : ordering == .orderedAscending
        }
    }

    /// Generic operation history may outlive or lose the original file. Open
    /// one exact text record without requiring a body read or fabricating a
    /// current-document token. Its session/access remains owned until Done.
    func review(_ record: OperationRecoveryRecord, from browser: BrowserViewController, in host: NSWindow?) {
        guard LocalTextEditorFeature.ordinaryEnabled, record.kind == .textRevision,
              !reviewingTermination, !terminationPrepared, !browser.isBrowserSuspended,
              let engine = browser.recoverableFileOperations, let host, host.isVisible, host.attachedSheet == nil,
              historicalReviews.count < 4 else { return }
        bindAdmissionSignalsIfNeeded()
        let id = UUID(), context = Context(browser: browser, engine: engine)
        historicalReviews[id] = Task { [weak self, weak host] in
            guard let self else { return }
            defer { self.reviewControllers.removeValue(forKey: id); self.historicalReviews.removeValue(forKey: id) }
            guard let capturedHost = host else { return }
            let hostClosure = BrowserNotificationObservation(name: NSWindow.willCloseNotification, object: capturedHost) { [weak self] _ in
                Task { @MainActor [weak self] in
                    // A presented sheet owns its normal Done/Stop lifetime.
                    // Cancel only the still-pending access acquisition.
                    if self?.reviewControllers[id] == nil { self?.historicalReviews[id]?.cancel() }
                }
            }
            defer { withExtendedLifetime(hostClosure) {} }
            let access = await browser.accessLifetime(for: record.locations)
            #if DEBUG
            if let barrier = self.afterHistoricalAccessForVerification { await barrier() }
            #endif
            guard !Task.isCancelled, !self.reviewingTermination, !self.terminationPrepared,
                  !browser.isBrowserSuspended, browser.recoverableFileOperations === engine,
                  let host, host.isVisible, host.attachedSheet == nil,
                  host !== browser.recoveryWindow?.window || browser.recoveryWindow?.isClosed == false else { return }
            let files = LocalEditorFileSession(engine: engine, retaining: access, selectedHistoricalRecordID: record.id)
            let review = NativeTextVersionsWindow(files: files, settings: context.settings, interactions: self.versionInteractions(context),
                installChrome: { native in
                    native.isRestorable = false; ToolWindowChrome.install(in: native, settings: context.settings, section: .editorChrome)
                })
            self.reviewControllers[id] = review
            await review.present(from: host, focus: record.id)
            do { try files.closeAfterDrain() }
            catch {
                self.reviewDrainFailures[id] = files
                browser.status.stringValue = "Saved versions are still finishing. Their access remains retained."
            }
        }
    }

    private func installDiagnostics(on document: LocalTextDocumentController) {
        let documentID = document.id
        document.observedFileEvent = { event, generation, record, result in
            let action: DiagnosticAction, phase: DiagnosticPhase
            switch event {
            case .opening: action = .open; phase = .reading
            case .opened: action = .open; phase = .completed
            case .openFailed: action = .open; phase = .failed
            case .saveCaptured: action = .fileOperation; phase = .preparing
            case .saveWaiting: action = .fileOperation; phase = .waiting
            case .saveStarted: action = .fileOperation; phase = .committing
            case .saved: action = .fileOperation; phase = .completed
            case .saveFailed: action = .fileOperation; phase = result == .cancelled ? .cancelled : .failed
            case .saveUncertain: action = .fileOperation; phase = .interrupted
            case .historyReviewRequired: action = .recovery; phase = .blocked
            case .reloadStarted: action = .open; phase = .reading
            case .reloaded: action = .open; phase = .completed
            case .reloadFailed: action = .open; phase = .failed
            case .reviewingVersions: action = .recovery; phase = .presenting
            case .closed: action = .control; phase = .finished
            case .textCopyCaptured: action = .fileOperation; phase = .preparing
            case .textCopyWaiting: action = .fileOperation; phase = .waiting
            case .textCopyStarted: action = .fileOperation; phase = .committing
            case .textCopySaved: action = .fileOperation; phase = .completed
            case .textCopyFailed: action = .fileOperation; phase = result == .cancelled ? .cancelled : .failed
            case .textCopyUncertain: action = .fileOperation; phase = .interrupted
            }
            let context: DiagnosticContext?
            switch event {
            case .textCopyCaptured, .textCopyWaiting, .textCopyStarted, .textCopySaved, .textCopyFailed, .textCopyUncertain:
                context = .init(.editorTextCopy)
            default: context = nil
            }
            let error: DiagnosticErrorCode?
            if case .historyReviewRequired(let reason) = event { error = DiagnosticErrors.localEditorCapacity(reason) }
            else if let result, case .failed(let failure) = result { error = DiagnosticErrors.operation(failure) }
            else { error = nil }
            ApplicationDiagnostics.shared.event(action, phase, trace: generation ?? documentID,
                error: error, context: context, relatedTrace: record)
        }
    }

    private func bindAdmissionSignalsIfNeeded() {
        guard signals.isEmpty else { return }
        // Existing transfers retain their priority. When their actual owner or
        // a volume barrier changes, try the queued editor intent again. No loop
        // polls the disk/coordinator and no second writer is introduced.
        Publishers.Merge3(coordinator.objectWillChange, coordinator.transfers.objectWillChange,
            coordinator.drives.objectWillChange).receive(on: RunLoop.main).sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.mutationAdmission.workDidChange() }
            }.store(in: &signals)
    }
    private func acquireMutation(_ engine: RecoverableFileOperations) async throws -> UUID {
        let permit = try await mutationAdmission.acquire()
        do { try Task.checkCancellation(); try await coordinator.prepareOperationState(for: engine); return permit }
        catch { mutationAdmission.finish(permit); throw error }
    }
    private func acquireInspection() throws -> UUID {
        guard let id = coordinator.beginInspection() else { throw FileOperationFailure.unavailable }
        return id
    }
    /// Remote Save and local fallback share the exact existing global writer
    /// queue. No second coordinator or parallel mutation lane is introduced.
    func remoteInteractions(from browser: BrowserViewController) -> RemoteEditorInteractions? {
        guard let engine = browser.recoverableFileOperations else { return nil }
        bindAdmissionSignalsIfNeeded()
        let context = Context(browser: browser, engine: engine)
        return .init(acquireSave: { [self] in
            let permit = try await mutationAdmission.acquire()
            do { try Task.checkCancellation(); return permit }
            catch { mutationAdmission.finish(permit); throw error }
        }, acquireCopy: { [self] in try await acquireMutation(engine) },
        finishMutation: { [self] in mutationAdmission.finish($0) },
        chooseCopy: { [self] window, name in
            await chooseDestination(in: window, source: nil, context: context, isTextCopy: true, suggestedName: name)
        }, publishCopy: { [self] value, generation, destination, window in
            try await publishTextCopy(value, generation: generation, destination: destination, window: window, engine: engine)
        }, showCopyResult: { [self] id in _ = showResults(id, context: context) },
        chooseClose: { window, recovery in
            guard window.attachedSheet == nil else { return .cancel }
            let alert = NSAlert()
            alert.messageText = recovery ? "Keep this text before closing?" : "Save remote changes before closing?"
            alert.informativeText = recovery
                ? "The remote connection or Save needs review. A local text copy preserves the visible text without confirming that Save. Closing discards only the visible buffer. Review any retained versions separately."
                : "Save updates the original captured remote file. Don't Save discards this window's visible changes."
            alert.addButton(withTitle: recovery ? "Save a Text Copy…" : "Save")
            alert.addButton(withTitle: "Don't Save")
            alert.addButton(withTitle: "Cancel")
            alert.window.initialFirstResponder = alert.buttons.last
            if recovery { alert.buttons[0].keyEquivalent = ""; alert.buttons[2].keyEquivalent = "\r" }
            let response: NSApplication.ModalResponse = await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            }
            if response == .alertFirstButtonReturn { return recovery ? .textCopy : .save }
            if response == .alertSecondButtonReturn { return .discard }
            return .cancel
        }, reviewVersions: { remote, window, request in
            await RemoteTextRecoveryController.review(document: remote, from: window, settings: context.settings,
                refusedReview: request,
                acquire: { [self] in try await acquireMutation(engine) },
                finish: { [self] in mutationAdmission.finish($0) },
                choose: { [self] native in await chooseDestination(in: native, source: nil,
                    context: context, isTextCopy: true, suggestedName: "Remote saved text.txt") },
                publish: { [self] value, generation, destination, native in
                    try await publishTextCopy(value, generation: generation, destination: destination, window: native, engine: engine)
                }, showResult: { [self] id in _ = showResults(id, context: context) })
        })
    }

    /// Opens a fresh local draft from text already checked by the selected provider session.
    func editLocalCopy(of contents: TextDocumentValue, suggestedName: String, from browser: BrowserViewController,
                       in window: NSWindow, driveOrigin: GoogleDriveDraftOrigin? = nil, dropboxOrigin: DropboxDraftOrigin? = nil,
                       connectedDraft: EditorConnectedDraft? = nil, copyMessage: String? = nil,
                       whileCurrent: @escaping @MainActor () -> Bool) async throws -> String? {
        guard LocalTextEditorFeature.ordinaryEnabled, let engine = browser.recoverableFileOperations else {
            throw FileOperationFailure.unavailable
        }
        #if DEBUG
        let hasGeneratedChooser = browser.isControlledVerification && previewCopyDestinationForVerification != nil
        #endif
        func isCurrent() -> Bool {
            #if DEBUG
            let windowReady = window.isVisible || hasGeneratedChooser
            #else
            let windowReady = window.isVisible
            #endif
            return !Task.isCancelled && !reviewingTermination && !terminationPrepared && !browser.isBrowserSuspended
                && browser.recoverableFileOperations === engine && windowReady && whileCurrent()
        }
        func canPresentChooser() -> Bool {
            #if DEBUG
            let keyReady = window.isKeyWindow || hasGeneratedChooser
            #else
            let keyReady = window.isKeyWindow
            #endif
            return window.attachedSheet == nil && keyReady
        }
        guard isCurrent(), canPresentChooser() else { return nil }
        bindAdmissionSignalsIfNeeded()
        let context = Context(browser: browser, engine: engine)
        #if DEBUG
        if hasGeneratedChooser {
            let directory = await previewCopySuggestedDirectory(from: browser, engine: engine)
            guard isCurrent(), canPresentChooser() else { return nil }
            guard let choice = await chooseLocalCopyDestination(in: window, context: context, suggestedName: suggestedName,
                suggestedDirectory: directory, message: copyMessage), isCurrent() else { return nil }
            let roots = Array(Set(choice.chosenCloudRoots + context.chosenCloudRoots))
            let selection = try await engine.observeLocalTextCopyDestination(choice.directory, chosenCloudRoots: roots)
            guard let parent = selection.urls.first else { throw FileOperationFailure.destinationChanged }
            let target = EditorSaveDestination(directory: parent, name: choice.name, access: choice.access,
                                               chosenCloudRoots: roots)
            func mayPublish() -> Bool { isCurrent() && !KnownCloudLocation.contains(parent, including: context.chosenCloudRoots) }
            let generation = UUID()
            let reply: LocalTextSaveAsResult
            do {
                let permit = try await acquireMutation(engine)
                defer { mutationAdmission.finish(permit) }
                guard mayPublish(), window.attachedSheet == nil else { return nil }
                reply = try await publishTextCopy(contents, generation: generation, destination: target, window: window,
                                                  engine: engine, observing: selection, allowsPublication: mayPublish)
            }
            browser.inspectOperationRecovery()
            switch reply {
            case .saved(let receipt) where receipt.generation == generation && receipt.document.contents.encoded == contents.encoded:
                coordinator.reloadLocalDirectory(parent)
                var notice = "Saved a local copy."
                if isCurrent(), window.isKeyWindow || hasGeneratedChooser, window.attachedSheet == nil {
                    let selection = receipt.openingSelection
                    let lease = (target.access as? FileAccessLifetimes)?.leaseCovering(selection.url)
                    let hasOriginal = connectedDraft != nil || driveOrigin != nil || dropboxOrigin != nil
                    let base = hasOriginal && EditorDraftChanges.canRetain(contents) ? contents : nil
                    open(selection.url, context: context, parent: window, matching: selection, retainingFolderAccess: lease,
                        driveOrigin: driveOrigin, dropboxOrigin: dropboxOrigin, connectedDraft: connectedDraft,
                        openedOriginal: base) { notice += " " + $0 }
                }
                return notice
            case .publishedNeedsReload(let result) where result.generation == generation && result.status == .succeeded && result.recordID != nil:
                coordinator.reloadLocalDirectory(parent)
                return "The copy was saved. Review it in Operation Recovery before opening it."
            case .refused(let result):
                if case .failed(let failure) = result.status { throw failure }
                return nil
            case .saved, .uncertain, .publishedNeedsReload:
                return "The copy needs review. Open Operation Recovery to see its result."
            }
        }
        #endif
        let stagedURL = try await ManagedCloudCache.shared.stageManagedDraft(
            filename: suggestedName,
            data: contents.encoded
        )
        guard isCurrent(), window.isKeyWindow, window.attachedSheet == nil else {
            await ManagedCloudCache.shared.removeDraft(at: stagedURL)
            return nil
        }
        let hasOriginal = connectedDraft != nil || driveOrigin != nil || dropboxOrigin != nil
        let base = hasOriginal && EditorDraftChanges.canRetain(contents) ? contents : nil
        var notice = "Opened “\(suggestedName)” in Traverse Editor."
        open(stagedURL, context: context, parent: window,
             driveOrigin: driveOrigin, dropboxOrigin: dropboxOrigin, connectedDraft: connectedDraft,
             openedOriginal: base) { notice += " " + $0 }
        return notice
    }
    /// Global retained review uses the SAME local engine, destination grants and
    /// mutation writer. It requires no remote browser/session/editor selection.
    func savedVersionsContext(from browser: BrowserViewController) -> RemoteSavedVersionsContext? {
        guard let engine = browser.recoverableFileOperations else { return nil }
        bindAdmissionSignalsIfNeeded()
        let context = Context(browser: browser, engine: engine)
        return .init(settings: context.settings,
            acquire: { [self] in try await acquireMutation(engine) },
            finish: { [self] in mutationAdmission.finish($0) },
            choose: { [self] native in await chooseDestination(in: native, source: nil,
                context: context, isTextCopy: true, suggestedName: "Retained text.txt") },
            publish: { [self] value, generation, destination, native in
                try await publishTextCopy(value, generation: generation,
                    destination: destination, window: native, engine: engine)
            }, showResult: { [self] id in _ = showResults(id, context: context) })
    }
    private func publishTextCopy(_ value: TextDocumentValue, generation: UUID,
        destination: EditorSaveDestination, window: NSWindow, engine: RecoverableFileOperations,
        newFile: Bool = false, observing selection: FileOperationSelection? = nil, previewCopy: LocalTextPreviewCopySource? = nil,
        allowsPublication: @MainActor () -> Bool = { true }) async throws -> LocalTextSaveAsResult {
            if KnownCloudLocation.contains(destination.directory, including: destination.chosenCloudRoots) {
                throw FileOperationFailure.cloudTextDestinationUnsupported
            }
            // Match the accepted local editor's explicit history compatibility
            // behavior; an old history is never silently upgraded.
            switch try await engine.inspectExistingHistory().readiness {
            case .available(catalogVersion: 10): break
            case .absent:
                let result = await engine.upgradeLocalTextHistory()
                guard result.status == .succeeded, result.catalogVersion == 10 else { throw FileOperationFailure.recoveryUncertain }
            case .available(catalogVersion: 3), .available(catalogVersion: 4), .available(catalogVersion: 7), .available(catalogVersion: 9):
                guard await Self.confirm(in: window, title: newFile ? "Enable creating text files?" : "Enable saving text copies?",
                    message: "Traverse will update its Undo history. Earlier Traverse builds cannot use the updated history. Existing files are unchanged by this update.", action: "Enable Saving") else { throw CancellationError() }
                let result = await engine.upgradeLocalTextHistory()
                guard result.status == .succeeded, result.catalogVersion == 10 else { throw FileOperationFailure.recoveryUncertain }
            default: throw FileOperationFailure.recoveryUncertain
            }
            try Task.checkCancellation()
            guard allowsPublication() else { throw CancellationError() }
            let plan = try await engine.prepareLocalTextSaveAs(contents: value, generation: generation,
                destinationDirectory: destination.directory, name: destination.name, observing: selection, previewCopy: previewCopy,
                chosenCloudRoots: destination.chosenCloudRoots)
            guard allowsPublication() else { throw CancellationError() }
            // Keep destination access through publication and actual readback.
            let result = await engine.performLocalTextSaveAs(plan)
            withExtendedLifetime(destination.access) {}
            return result
    }
    private func interactions(_ context: Context, driveOrigin: GoogleDriveDraftOrigin? = nil,
                              cloudDraftFolder: ICloudDraftFolder? = nil, dropboxOrigin: DropboxDraftOrigin? = nil,
                              connectedDraft: EditorConnectedDraft? = nil, localDraftURL: URL? = nil) -> EditorDocumentInteractions {
        var decisions = EditorDocumentInteractions(chooseDestination: { [weak self] native, source, suffix in
                await self?.chooseDestination(in: native, source: source, context: context,
                    suggestedName: FilenamePrompt.addingSuggestedExtension(suffix, to: source.lastPathComponent))
            }, confirmReload: { native, needsDecision in
                await Self.confirmReload(in: native, dirty: needsDecision)
            }, confirmHistoryUpgrade: { native in
                await Self.confirm(in: native, title: "Enable saving in the editor?",
                    message: "Traverse will update its Undo history and keep a backup. Earlier Traverse builds won’t be able to use the updated history. Your documents are not changed by this update.", action: "Enable Saving")
            }, chooseClose: { native, disposition in await Self.closeChoice(in: native, disposition: disposition) },
            reviewVersions: { [weak self] document, record in
                guard let self, let parent = document.window.window else { return }
                let review = NativeTextVersionsWindow(files: document.files, publication: document.unresolvedPublication,
                    settings: context.settings, interactions: self.versionInteractions(context), installChrome: { native in
                        native.isRestorable = false
                        ToolWindowChrome.install(in: native, settings: context.settings, section: .editorChrome)
                    })
                await review.present(from: parent, focus: record)
            }, acquireInspection: { [weak self] in
                guard let self else { throw FileOperationFailure.unavailable }; return try self.acquireInspection()
            }, finishInspection: { [weak self] in self?.coordinator.finishInspection($0) },
            acquireMutation: { [weak self] in
                guard let self else { throw FileOperationFailure.unavailable }
                return try await self.acquireMutation(context.engine)
            }, finishMutation: { [weak self] in self?.mutationAdmission.finish($0) },
            chooseTextCopyDestination: { [weak self] native, source, suffix in
                await self?.chooseDestination(in: native, source: source, context: context, isTextCopy: true,
                    suggestedName: FilenamePrompt.addingSuggestedExtension(suffix, to: source.lastPathComponent))
            }, showTextCopyResults: { [weak self, weak context] record in
                guard let self, let context else { return false }
                return self.showResults(record, context: context)
            })
        if let cloudDraftFolder {
            let original = cloudDraftFolder.original
            decisions.iCloudOriginal = .init(reference: .local(original.url), name: original.url.lastPathComponent,
                unavailable: "The selected iCloud original could not be read. Check its availability.", isAvailable: {
                Self.selectedICloudOriginal(cloudDraftFolder, in: context) != nil
            }, read: { try await Self.readICloudOriginal(cloudDraftFolder, in: context) })
        }
        let draftCopyAdmission = ICloudDraftCopyAdmission.select(inDevelopment: Self.iCloudCopiesAvailable,
            inPreview: PreviewCloudConnections.available, fromCheckedFolder: cloudDraftFolder != nil && localDraftURL != nil)
        if let draftCopyAdmission {
            decisions.publishICloudCopy = { [weak self] native, source, contents, suffix, current in
                guard let self else { throw FileOperationFailure.unavailable }
                if draftCopyAdmission == .checkedOriginalFolder, source != localDraftURL { throw FileOperationFailure.sourceChanged }
                return try await self.publishICloudCopy(contents, from: native, source: source, context: context,
                    preferredFolder: cloudDraftFolder, admission: draftCopyAdmission, suggestedExtension: suffix, whileCurrent: current)
            }
            if let cloudDraftFolder {
                decisions.iCloudDraftFolder = cloudDraftFolder.url.lastPathComponent
            }
            if draftCopyAdmission == .checkedOriginalFolder, let cloudDraftFolder {
                decisions.canPublishICloudCopy = { source in
                    source == localDraftURL && Self.currentICloudDraftFolder(cloudDraftFolder, in: context) != nil
                }
                decisions.reviewICloudCopies = { native in
                    try await Self.reviewCheckedICloudDraftCopies(cloudDraftFolder, in: native, context: context)
                }
            }
        }
        if Self.iCloudCopiesAvailable {
            decisions.reviewICloudCopies = { native in
                let reviews = try await context.engine.pendingICloudTextCopies()
                try Task.checkCancellation()
                guard let selection = await Self.chooseICloudCopyReview(reviews, in: native),
                      native.isVisible, !Task.isCancelled else { return nil }
                if selection.canClearPrivateRecord {
                    try await context.engine.clearICloudTextCopyRecord(selection)
                    return "Cleared the local iCloud copy record."
                }
                guard let intended = selection.intendedDestination else { return nil }
                let directory = intended.deletingLastPathComponent()
                guard let choice = await context.access.chooseFolder(in: native, initialDirectory: directory,
                        purpose: .iCloudCopy, requiredDirectory: directory) else { return nil }
                let access = FileAccessLifetimes(leases: [choice.lease])
                let observed = try await context.engine.observeICloudTextCopyFolder(choice.selection.url, retaining: access)
                try Task.checkCancellation()
                let verified = try await context.engine.verifyICloudTextCopy(selection.id, in: observed, retaining: access)
                return "Verified \(verified.lastPathComponent) on this Mac. macOS handles iCloud sync."
            }
            decisions.publishGoogleDriveCopy = { native, source, contents, suffix, current in
                try await ApplicationGoogleDrive.shared.publishDraft(contents, from: native, source: source,
                    settings: context.settings, origin: context.browser, driveOrigin: driveOrigin, suggestedExtension: suffix, whileCurrent: current)
            }
            decisions.googleDriveDraftFolder = driveOrigin?.folder.name
            decisions.reviewGoogleDriveCopies = { native in
                try await ApplicationGoogleDrive.shared.reviewCopies(from: native, settings: context.settings,
                    origin: context.browser, driveOrigin: driveOrigin)
            }
        }
        decisions.googleDriveOriginal = driveOrigin?.originalComparison()
        if let dropboxOrigin {
            decisions.connectedOriginal = ("Dropbox", dropboxOrigin.originalComparison())
        }
        if let dropboxOrigin, dropboxOrigin.offersSave, let localDraftURL {
            decisions.canSaveDropboxChanges = { source in source == localDraftURL && dropboxOrigin.isAvailable }
            decisions.saveDropboxChanges = { native, source, contents, current in
                guard source == localDraftURL else { throw DropboxFailure.changed }
                return try await dropboxOrigin.save(contents, from: native, whileCurrent: current)
            }
        }
        if let connectedDraft {
            decisions.connectedOriginal = (connectedDraft.providerName, connectedDraft.original)
        }
        if let connectedDraft, let publication = connectedDraft.publication, let localDraftURL {
            decisions.connectedDraftCopy = .init(provider: publication.provider, folderName: publication.folderName,
                isAvailable: { $0 == localDraftURL && publication.isAvailable() },
                publish: { native, source, contents, suffix, current in
                    guard source == localDraftURL, current() else { throw FileOperationFailure.sourceChanged }
                    return try await publication.publish(contents, native, suffix, current)
                })
        }
        if let connectedDraft, let original = connectedDraft.originalSave, let localDraftURL {
            decisions.connectedDraftOriginalSave = (connectedDraft.providerName, original.title,
                { $0 == localDraftURL && original.isAvailable() },
                { native, source, contents, current in
                    guard source == localDraftURL, current() else { throw FileOperationFailure.sourceChanged }
                    return try await original.save(contents, native, current)
                }, original.resetConfirmation)
        }
        return decisions
    }

    private static func currentICloudDraftFolder(_ origin: ICloudDraftFolder, in context: Context)
        -> (browser: BrowserViewController, folder: BrowserICloudTextFolder)? {
        guard let browser = context.browser, browser.recoverableFileOperations === context.engine, !browser.isBrowserSuspended,
              browser.isActiveCommandPane, let choice = browser.chosenICloudTextFolder,
              origin.matches(url: choice.folder.url, tab: browser.activeID, choice: choice.id) else { return nil }
        return (browser, choice)
    }

    private static func selectedICloudOriginal(_ origin: ICloudDraftFolder, in context: Context)
        -> (browser: BrowserViewController, folder: BrowserICloudTextFolder, row: FileEntry)? {
        let original = origin.original
        guard let (browser, folder) = currentICloudDraftFolder(origin, in: context),
              !browser.isLoading, !browser.isBackgroundRefreshing, browser.selectedURLs == [original.url],
              let index = browser.rowsByURL[original.url], browser.displayedEntries.indices.contains(index) else { return nil }
        let row = browser.displayedEntries[index]
        guard row.hasListedFileIdentity, !row.isDataless, let bytes = row.byteCount, (0...Int64(64 << 10)).contains(bytes),
              row.url.path.utf8.elementsEqual(original.url.path.utf8), folder.access.covers(row.url) else { return nil }
        return (browser, folder, row)
    }

    private static func readICloudOriginal(_ origin: ICloudDraftFolder, in context: Context) async throws -> TextDocumentValue {
        let unavailable = EditorComparisonLoadFailure.unavailable("Select the original file in its checked iCloud folder, then refresh.")
        guard let selected = selectedICloudOriginal(origin, in: context) else { throw unavailable }
        let visit = selected.browser.locationVisitID
        do {
            let text = try await context.engine.readICloudDraftOriginal(origin.original, row: selected.row, in: selected.folder.folder,
                                                                       retaining: selected.folder.access)
            try Task.checkCancellation()
            guard let current = selectedICloudOriginal(origin, in: context), current.browser.locationVisitID == visit,
                  current.folder.id == selected.folder.id, current.row == selected.row else { throw unavailable }
            return text
        } catch FileOperationFailure.sourceChanged {
            throw EditorComparisonLoadFailure.unavailable("Refresh the folder and select the original again. If it was replaced, make a new local draft.")
        }
    }

    private static func reviewCheckedICloudDraftCopies(_ origin: ICloudDraftFolder, in window: NSWindow,
                                                       context: Context) async throws -> String? {
        guard let current = currentICloudDraftFolder(origin, in: context) else {
            return "Open Review iCloud Copies from the original folder in Traverse."
        }
        let visit = current.browser.locationVisitID
        @MainActor func canReview() -> Bool {
            !Task.isCancelled && window.isVisible && window.isKeyWindow && window.attachedSheet == nil
                && current.browser.locationVisitID == visit && currentICloudDraftFolder(origin, in: context) != nil
        }
        let records = try await context.engine.pendingICloudTextCopies(in: current.folder.folder)
        guard canReview() else { return nil }
        guard !records.isEmpty else { return "No iCloud copies in this folder need review." }
        guard let selection = await chooseICloudCopyReview(records, in: window, relativeTo: origin.url),
              canReview() else { return nil }
        if selection.canClearPrivateRecord {
            try await context.engine.clearICloudTextCopyRecord(selection)
            current.browser.restoreICloudFolderReview()
            return "Cleared the local iCloud copy record."
        }
        let verified = try await context.engine.verifyICloudTextCopy(selection, in: current.folder.folder,
                                                                    retaining: current.folder.access)
        current.browser.restoreICloudFolderReview()
        return "Verified \(verified.lastPathComponent) on this Mac. macOS manages iCloud sync."
    }

    private func publishICloudCopy(_ contents: TextDocumentValue, from window: NSWindow, source: URL,
                                   context: Context, preferredFolder: ICloudDraftFolder?,
                                   admission: ICloudDraftCopyAdmission, suggestedExtension: String?,
                                   whileCurrent draftIsCurrent: @MainActor @Sendable () -> Bool) async throws -> String? {
        guard draftIsCurrent(), window.isVisible, window.isKeyWindow, window.attachedSheet == nil else { return nil }
        if admission == .checkedOriginalFolder, preferredFolder == nil { throw FileOperationFailure.sourceChanged }
        let ext = source.pathExtension.isEmpty ? suggestedExtension ?? "" : source.pathExtension
        let suggested = source.deletingPathExtension().lastPathComponent + " copy" + (ext.isEmpty ? "" : "." + ext)
        if let browser = context.browser, browser.isActiveCommandPane, browser.recoverableFileOperations === context.engine,
           let current = browser.chosenICloudTextFolder,
           preferredFolder?.matches(url: current.folder.url, tab: browser.activeID, choice: current.id) != false {
            let visit = browser.locationVisitID
            let decision = await EditorCopyNameChooser.choose(in: window, title: "Publish a New iCloud Copy",
                detail: Self.iCloudDraftDetails(current.folder), name: suggested, label: "iCloud copy name",
                action: "Publish Copy", offersOtherFolder: admission == .chooseFolder)
            switch decision {
            case .named(let name):
                @MainActor func isCurrent() -> Bool {
                    !browser.isBrowserSuspended && browser.isActiveCommandPane
                        && browser.locationVisitID == visit && browser.chosenICloudTextFolder?.id == current.id
                        && browser.recoverableFileOperations === context.engine
                }
                let message = try await publishICloudCopy(contents, name: name, in: current.folder, access: current.access,
                    from: window, context: context, isCurrent: { draftIsCurrent() && isCurrent() })
                if isCurrent() {
                    browser.refreshAfterDirectoryOperation()
                    browser.restoreICloudFolderReview()
                }
                return message
            case .otherFolder: break
            case nil: return nil
            }
        }
        guard admission == .chooseFolder else { return "Keep the original iCloud folder open in Traverse to publish a new copy." }
        guard draftIsCurrent(), window.isVisible, window.isKeyWindow, window.attachedSheet == nil,
              let choice = await context.access.chooseFolder(in: window, initialDirectory: preferredFolder?.url,
                  remember: false, purpose: .iCloudCopy),
              window.isVisible, !Task.isCancelled else { return nil }
        let access = FileAccessLifetimes(leases: [choice.lease])
        let folder = try await context.engine.observeICloudTextCopyFolder(choice.selection.url, retaining: access)
        guard draftIsCurrent(), window.isVisible, window.isKeyWindow, !Task.isCancelled,
              let name = await EditorCopyNameChooser.choose(in: window, title: "Publish a New iCloud Copy",
                detail: Self.iCloudDraftDetails(folder), name: suggested, label: "iCloud copy name", action: "Publish Copy") else { return nil }
        return try await publishICloudCopy(contents, name: name, in: folder, access: access, from: window,
            context: context, isCurrent: draftIsCurrent)
    }

    private static func iCloudDraftDetails(_ folder: ICloudTextCopyFolder) -> String {
        let location = folder.url.lastPathComponent.components(separatedBy: .newlines).joined(separator: " ")
        return "Choose an unused name in \(location). You’ll keep working in the local draft. macOS manages sync for the new copy."
    }

    private func publishICloudCopy(_ contents: TextDocumentValue, name: String, in folder: ICloudTextCopyFolder,
                                  access: FileAccessLifetimes, from window: NSWindow, context: Context,
                                  isCurrent: @MainActor () -> Bool) async throws -> String {
        @MainActor func canPublish() -> Bool {
            isCurrent() && !Task.isCancelled && window.isVisible && window.isKeyWindow && window.attachedSheet == nil
        }
        guard canPublish() else { throw CancellationError() }
        let plan = try await context.engine.prepareICloudTextCopy(contents, in: folder, name: name, retaining: access)
        let result = try await submitICloudTextCopy(plan, using: context.engine, retaining: access, isCurrent: canPublish)
        switch result {
        case .createdLocally(let publication, let privateReviewPending):
            guard window.isKeyWindow, window.isVisible, window.attachedSheet == nil, !Task.isCancelled else {
                return "Created \(publication.destination.lastPathComponent) on this Mac. macOS manages iCloud sync."
                    + (privateReviewPending ? " Open Review iCloud Copies to check the local record." : "")
            }
            return await Self.reviewICloudPublication(publication, privateReviewPending: privateReviewPending,
                in: window, fileSystem: context.fileSystem, access: access)
        case .notCreatedNeedsReview(let destination):
            return "\(destination.lastPathComponent) could not be created. Open Review iCloud Copies to clear the local record."
        case .needsReview(let destination):
            return "Check \(destination.lastPathComponent) in the chosen iCloud folder before trying again. Your editor text is still here."
        }
    }

    private func submitICloudTextCopy(_ plan: ICloudTextCopyPlan, using engine: RecoverableFileOperations,
                                     retaining access: FileAccessLifetimes, isCurrent: @MainActor () -> Bool,
                                     onSubmit: @MainActor () -> Void = {},
                                     reportingStagedBytes: (@Sendable (Int, Int) -> Void)? = nil) async throws -> ICloudTextCopyOutcome {
        let permit = try await acquireMutation(engine)
        defer { mutationAdmission.finish(permit) }
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        onSubmit()
        return try await engine.publishICloudTextCopy(plan, retaining: access, reportingStagedBytes: reportingStagedBytes)
    }

    private static func reviewICloudPublication(_ publication: ICloudTextCopyPublication, privateReviewPending: Bool,
                                                 in window: NSWindow, fileSystem: LocalFileSystem,
                                                 access: FileAccessLifetimes) async -> String {
        let created = "Created \(publication.destination.lastPathComponent) in iCloud Drive on this Mac."
        let review = privateReviewPending ? " Open Review iCloud Copies to clear the local record." : ""
        let status = ICloudCopyStatus {
            try await fileSystem.observeICloudCopySyncStatus(publication, retaining: access)
        }
        await status.present(in: window, details: created + review)
        return created + " " + status.message + review
    }

    private static func iCloudSyncMessage(_ status: LocalCloudAvailability?) -> String {
        guard let status else { return "macOS has not reported upload status." }
        if status.isExcludedFromSync { return "macOS reports that this copy is excluded from sync." }
        let upload = switch status.upload {
        case .uploaded: "macOS reports that upload is complete."
        case .uploading: "macOS is uploading this copy."
        case .failed: "macOS reports an upload error."
        case .waiting: "This copy is waiting to upload."
        case nil: "macOS has not confirmed upload."
        }
        return upload + (status.isSyncPaused == true ? " Sync is paused." : "")
            + (status.hasConflicts ? " macOS reports unresolved versions." : "")
    }

    #if DEBUG
    static func captureICloudDraftBindingForVerification(_ source: LocalTextPreviewCopySource,
                                                          in browser: BrowserViewController) -> (() -> Bool)? {
        guard let origin = ICloudDraftFolder(original: source, in: browser),
              let engine = browser.recoverableFileOperations else { return nil }
        let context = Context(browser: browser, engine: engine)
        return { Self.currentICloudDraftFolder(origin, in: context) != nil }
    }

    static func verifyICloudCopyStatusSheet(in window: NSWindow) async throws {
        let hold = UIVerification.Pause()
        var reads = 0, finished = false
        let status = ICloudCopyStatus {
            reads += 1
            if reads == 2 { await hold.wait() }
            return nil
        }
        let presentation = Task { @MainActor in
            await status.present(in: window, details: "The generated local copy is ready.", requiresKeyWindow: false)
            finished = true
        }
        do {
            try await UIVerification.waitUntil("The generated iCloud copy sheet is attached") { window.attachedSheet != nil }
            guard let sheet = window.attachedSheet, let content = sheet.contentView,
                  let check = UIVerification.viewTree(from: content).compactMap({ $0 as? NSButton })
                    .first(where: { $0.title == "Check Sync Status" }) else {
                throw UIVerification.Failure(message: "The native status sheet omitted Check Sync Status")
            }
            try UIVerification.require(reads == 0, "Opening the iCloud copy result started a sync status read")
            check.performClick(nil)
            try await UIVerification.waitUntil("The first explicit iCloud status read finished") {
                reads == 1 && check.isEnabled && status.message == "macOS has not reported upload status."
            }
            try UIVerification.require(window.attachedSheet === sheet && !finished,
                                       "Checking sync status dismissed the native copy result")
            check.performClick(nil)
            try await UIVerification.waitUntil("The second explicit status read is held") { hold.entered && !check.isEnabled }
            presentation.cancel()
            try await UIVerification.waitUntil("Cancelling the result retires its metadata read") { status.isCancellingCheck }
            try UIVerification.require(!finished, "Cancelling iCloud status released its owner before the read drained")
            hold.release()
            await presentation.value
            try UIVerification.require(finished && reads == 2 && window.attachedSheet == nil
                && status.message == "macOS has not reported upload status.", "Cancelled iCloud status changed the settled result")
        } catch {
            presentation.cancel(); hold.release()
            await presentation.value
            throw error
        }
    }
    #endif

    private enum ICloudCopyReviewChoice {
        case copy(ICloudTextCopyReview)
        case folder(ICloudFolderCopyProgressReview)

        var destination: URL? {
            switch self {
            case .copy(let record): return record.intendedDestination
            case .folder(let record): return record.destination
            }
        }

        var summary: String {
            switch self {
            case .copy(let record):
                switch record.state {
                case .interruptedPreparation: return "Preparation interrupted"
                case .notCreated: return "Copy was not created"
                case .locallyVerified: return "Local creation verified"
                case .needsVerification: return "Local file needs verification"
                case .retired: return "Private record needs cleanup"
                }
            case .folder(let record):
                return "Folder copy progress · \(record.recordedCount) of \(record.plannedCount) files recorded"
            }
        }
    }

    private static func chooseICloudCopyReview(_ reviews: [ICloudTextCopyReview], in window: NSWindow,
                                              relativeTo folder: URL? = nil) async -> ICloudTextCopyReview? {
        guard let choice = await chooseICloudCopyActivity(reviews.map(ICloudCopyReviewChoice.copy), in: window, relativeTo: folder),
              case .copy(let selected) = choice else { return nil }
        return selected
    }

    private static func chooseICloudCopyActivity(_ reviews: [ICloudCopyReviewChoice], in window: NSWindow,
        relativeTo folder: URL? = nil, unavailable: Bool = false) async -> ICloudCopyReviewChoice? {
        guard window.isVisible, window.isKeyWindow, window.attachedSheet == nil else { return nil }
        let alert = NSAlert()
        alert.messageText = "iCloud Copies"
        alert.informativeText = reviews.isEmpty ? "No iCloud copies need review."
            : "Select a record to check locally or clear from Traverse."
        if unavailable { alert.informativeText += "\n\nTraverse could not read all local copy records." }
        let choices = NSPopUpButton(frame: .zero)
        if !reviews.isEmpty {
            let scope = folder?.pathComponents.map { Data($0.utf8) }
            func displayPath(_ url: URL) -> String {
                let parts = url.pathComponents
                if let scope, parts.count > scope.count, parts.map({ Data($0.utf8) }).starts(with: scope) {
                    return parts.dropFirst(scope.count).joined(separator: "/")
                }
                return (url.path as NSString).abbreviatingWithTildeInPath
            }
            let text = NSTextView()
            text.isEditable = false
            text.isSelectable = true
            text.isVerticallyResizable = true
            text.textContainer?.widthTracksTextView = true
            text.font = .systemFont(ofSize: 12)
            text.textContainerInset = .init(width: 8, height: 7)
            text.string = reviews.map { review in
                guard let destination = review.destination else { return review.summary }
                return "\(review.summary)\n\(displayPath(destination))"
            }.joined(separator: "\n\n")
            let scroll = NSScrollView(frame: .init(x: 0, y: 0, width: 410, height: 140))
            scroll.hasVerticalScroller = true
            text.frame = scroll.contentView.bounds
            text.autoresizingMask = [.width]
            scroll.documentView = text
            for (index, review) in reviews.enumerated() {
                let path = review.destination.map(displayPath)
                let label = if case .folder = review, let path { "Folder progress · " + path }
                    else { path ?? "\(review.summary) · \(index + 1)" }
                choices.addItem(withTitle: label)
            }
            choices.setAccessibilityLabel("iCloud copy record")
            let content = stack([scroll, choices], orientation: .vertical, spacing: 8)
            scroll.widthAnchor.constraint(equalToConstant: 410).isActive = true
            scroll.heightAnchor.constraint(equalToConstant: 140).isActive = true
            content.frame.size = content.fittingSize
            alert.accessoryView = content
        }
        alert.addButton(withTitle: "Done")
        if !reviews.isEmpty { alert.addButton(withTitle: "Review Selected…") }
        let response = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            }
        } onCancel: {
            Task { @MainActor in
                if window.attachedSheet === alert.window { window.endSheet(alert.window, returnCode: .cancel) }
            }
        }
        let index = choices.indexOfSelectedItem
        guard response == .alertSecondButtonReturn, !Task.isCancelled, reviews.indices.contains(index) else { return nil }
        let selected = reviews[index]
        if case .copy(let record) = selected, record.canClearPrivateRecord {
            guard await Self.confirm(in: window, title: "Clear this local record?",
                message: "Traverse removes the private review record from this Mac.", action: "Clear Record") else { return nil }
        }
        return selected
    }
    private func versionInteractions(_ context: Context) -> EditorVersionInteractions {
        .init(acquireInspection: { [weak self] in
                guard let self else { throw FileOperationFailure.unavailable }; return try self.acquireInspection()
            }, finishInspection: { [weak self] in self?.coordinator.finishInspection($0) },
            acquireMutation: { [weak self] in
                guard let self else { throw FileOperationFailure.unavailable }; return try await self.acquireMutation(context.engine)
            }, finishMutation: { [weak self] in self?.mutationAdmission.finish($0) },
            chooseDirectory: { native in
                guard let choice = await context.access.chooseFolder(in: native, remember: true, purpose: .fileOperation) else { return nil }
                return .init(url: choice.selection.url, access: FileAccessLifetimes(leases: [choice.lease]),
                             chosenCloudRoots: context.chosenCloudRoots)
            }, confirmUndo: { native in
                await Self.confirm(in: native, title: "Undo this saved change?",
                    message: "The file will return to the verified version before this saved change. Any open editor keeps its current text; reload it afterwards. Text Undo is a separate command.", action: "Undo Saved Change")
            }, confirmRetirement: { native, _ in
                guard LocalTextEditorFeature.allowsVersionRetirement else { return false }
                return await Self.confirm(in: native, title: "Move these saved versions to Trash?",
                    message: "This ends Undo for the selected saved change. Your current document will stay where it is. Only these verified retained versions will move to Trash; nothing will be permanently deleted.", action: "Move Versions to Trash")
            }, showOperationResults: { [weak self, weak context] id in
                guard let self, let context else { return false }
                return self.showResults(id, context: context)
            }, allowsRetirement: LocalTextEditorFeature.allowsVersionRetirement,
            confirmUndoSection: { native, review in
                let count = review.endedUndoCount
                let changes = count == 1 ? "1 earlier saved change" : "\(count) earlier saved changes"
                let undoMessage = count == 0 ? "There are no earlier file Undo actions to end in this section."
                    : "File Undo will end for \(changes)."
                var message = undoMessage + " All \(review.retainedRecords) reviewed changes stay recorded, and available version copies are kept. Your visible editor text is not saved by this action."
                if review.adoptsExternalBaseline {
                    message += " The file you explicitly reloaded will become the new starting point."
                }
                return await Self.confirm(in: native, title: "Start a new Undo section?",
                    message: message, action: "Start New Section")
            }, gitReview: { url in
                guard context.settings.showsGitControls,
                      let checkout = try? await GitReviewAccess.discover(in: url.deletingLastPathComponent(),
                        fileSystem: context.fileSystem, access: context.access) else { return nil }
                return GitReviewAccess(location: checkout.location, fileSystem: context.fileSystem, access: context.access)
            })
    }

    private func showResults(_ id: UUID, context: Context) -> Bool {
        func eligible(_ browser: BrowserViewController) -> Bool {
            !browser.isBrowserSuspended && !browser.isReadOnlyFileSession
                && browser.recoverableFileOperations === context.engine
                && browser.isViewLoaded && browser.view.window != nil && browser.view.window?.attachedSheet == nil
                && browser.canRunExclusiveFileCommand
        }
        let candidates = context.browser.map { [$0] } ?? []
        let browser = (candidates + coordinator.liveBrowsers).first(where: eligible)
            ?? (NSApp.delegate as? ApplicationDelegate)?.revealEditorRecoveryHost(for: context.engine)
        guard let browser, eligible(browser) else { return false }
        browser.openOperationRecovery(recordID: id)
        return true
    }

    private func chooseLocalCopyDestination(in window: NSWindow, context: Context, suggestedName: String,
                                            suggestedDirectory: URL?, message: String? = nil,
                                            contentType: UTType? = nil) async -> EditorSaveDestination? {
        #if DEBUG
        if let choose = previewCopyDestinationForVerification {
            guard let choice = await choose(window, suggestedDirectory) else { return nil }
            return .init(directory: choice.directory, name: choice.name, access: choice.access,
                         chosenCloudRoots: choice.chosenCloudRoots + context.chosenCloudRoots)
        }
        #endif
        return await chooseDestination(in: window, source: nil, context: context, isTextCopy: true,
                                       suggestedName: suggestedName, suggestedDirectory: suggestedDirectory, message: message,
                                       contentType: contentType)
    }

    private func chooseDestination(in window: NSWindow, source: URL?, context: Context, isTextCopy: Bool = false,
                                   suggestedName: String? = nil, suggestedDirectory: URL? = nil,
                                   message: String? = nil, contentType: UTType? = nil) async -> EditorSaveDestination? {
        let picker = NSSavePanel()
        let validation = LocalDestinationValidation(chosenCloudRoots: context.chosenCloudRoots)
        picker.delegate = validation
        defer { withExtendedLifetime(validation) {} }
        picker.title = isTextCopy ? "Save a Text Copy" : "Save a New File"
        picker.prompt = isTextCopy ? "Save Text Copy" : "Save New File"
        picker.message = message ?? (isTextCopy
            ? "Choose a local folder and an unused name for the text copy."
            : "Choose a local folder and an unused name for the new file.")
        picker.canCreateDirectories = false; picker.isExtensionHidden = false
        if let contentType {
            picker.allowedContentTypes = [contentType]
            picker.allowsOtherFileTypes = false
        }
        picker.directoryURL = [suggestedDirectory, source?.deletingLastPathComponent(), context.browser?.location.directoryURL]
            .compactMap { $0 }.first { !KnownCloudLocation.contains($0, including: validation.chosenCloudRoots) }
        let name = (suggestedName ?? source?.lastPathComponent ?? "Text.txt") as NSString
        let stem = name.deletingPathExtension
        picker.nameFieldStringValue = stem + " copy" + (name.pathExtension.isEmpty ? "" : "." + name.pathExtension)
        let response = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in picker.beginSheetModal(for: window) { continuation.resume(returning: $0) } }
        } onCancel: { Task { @MainActor in picker.cancel(nil) } }
        guard response == .OK, !Task.isCancelled, let url = picker.url, url.isFileURL else { return nil }
        let directory = url.deletingLastPathComponent()
        var leases: [FolderAccessLease] = []
        if TraverseAccessPolicy.requiresFolderSelection && !context.access.hasSelectedAccess(to: directory) {
            guard let choice = await context.access.chooseFolder(in: window, initialDirectory: directory,
                remember: true, purpose: .fileOperation), context.access.hasSelectedAccess(to: directory) else { return nil }
            leases.append(choice.lease)
        }
        if let lease = await context.access.acquireAccess(to: directory) { leases.append(lease) }
        guard !Task.isCancelled else { return nil }
        return .init(directory: directory, name: url.lastPathComponent, access: FileAccessLifetimes(leases: leases),
                     chosenCloudRoots: Array(Set(validation.chosenCloudRoots + context.chosenCloudRoots)))
    }
    private static func confirm(in window: NSWindow, title: String, message: String, action: String) async -> Bool {
        guard window.attachedSheet == nil else { return false }
        let alert = NSAlert(); alert.messageText = title; alert.informativeText = message
        alert.addButton(withTitle: action); alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = alert.buttons.last
        return await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { continuation.resume(returning: $0 == .alertFirstButtonReturn) }
        }
    }
    private static func confirmReload(in window: NSWindow, dirty: Bool) async -> Bool {
        guard dirty else { return true }
        return await confirm(in: window, title: "Reload this file?",
            message: "The visible editor text will be replaced by a fresh read of the file. Unsaved text will be discarded. This does not confirm or clean up an earlier interrupted Save.", action: "Reload")
    }
    private enum EditorCloseSaveKind { case local, archive, archiveCopy }

    private static func closeChoice(in window: NSWindow, disposition: TextDocumentState.CloseDisposition,
                                    kind: EditorCloseSaveKind = .local) async -> EditorCloseChoice {
        guard window.attachedSheet == nil else { return .cancel }
        let alert = NSAlert()
        let needsRecovery = disposition == .needsRecoveryDecision
        alert.messageText = needsRecovery ? "Keep this visible text before closing?" : "Save your changes before closing?"
        let firstButton: String
        if needsRecovery {
            if kind == .archiveCopy {
                firstButton = "Review Archive Result…"
                alert.informativeText = "The earlier archive copy needs review. Keep this draft open to review it, or close and discard the visible text."
            } else {
                firstButton = "Save a Text Copy…"
                alert.informativeText = "The earlier Save is still unconfirmed. A saved version of this visible text may not exist. Save a separate text copy, or cancel and review the earlier result. Closing discards this window’s visible text without confirming the Save."
            }
        } else {
            firstButton = kind == .archiveCopy ? "Save Archive Copy…" : "Save"
            alert.informativeText = switch kind {
            case .local: "Unsaved text will be lost if you close without saving. If the saved file changed, Save creates a separate new file."
            case .archive: "Save updates this text file inside its archive and keeps the earlier archive for Undo. A changed archive is never overwritten. Don’t Save discards only this window’s changes."
            case .archiveCopy: "Save your changes in a new archive beside the original. You can choose the filename before saving."
            }
        }
        alert.addButton(withTitle: firstButton)
        alert.addButton(withTitle: needsRecovery ? "Close and Discard Visible Text" : "Don’t Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = alert.buttons.last
        if needsRecovery { alert.buttons[0].keyEquivalent = ""; alert.buttons[2].keyEquivalent = "\r" }
        let reply: NSApplication.ModalResponse = await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
        }
        if reply == .alertFirstButtonReturn {
            if needsRecovery { return kind == .archiveCopy ? .review : .textCopy }
            return .save
        }
        if reply == .alertSecondButtonReturn { return .discard }
        return .cancel
    }
    private func position(_ window: NSWindow, relativeTo owner: NSWindow?) {
        ToolWindowChrome.position(window, relativeTo: owner)
    }

    /// Returns only after actual grant acquisition and each approved document
    /// close has joined. Cancel keeps the remaining documents open and editable.
    func prepareForTermination() async -> Bool {
        guard !reviewingTermination, !terminationPrepared else { return terminationPrepared }
        reviewingTermination = true
        defer { reviewingTermination = false }
        for (id, files) in reviewDrainFailures {
            guard !files.isWorking else { return false }
            do { try files.closeAfterDrain(); reviewDrainFailures.removeValue(forKey: id) }
            catch { return false }
        }
        if !historicalReviews.isEmpty {
            reviewControllers.values.first?.window?.makeKeyAndOrderFront(nil)
            return false
        }
        let pending = Array(opening.values); pending.forEach { $0.cancel() }
        for task in pending { await task.value }
        guard await archiveEditors.prepareForTermination() else { return false }
        let current = documents.values.map(\.document)
        for document in current {
            if !document.isClosed {
                let closed = await document.closeForTermination()
                if !closed { return false }
            }
        }
        let ready = documents.isEmpty && opening.isEmpty && !mutationAdmission.hasActiveOwner && mutationAdmission.waitingCount == 0
        if ready { terminationPrepared = true; mutationAdmission.closeWaiters() }
        return ready
    }
    func resumeAfterCancelledTermination() {
        ApplicationRemoteTextEditors.shared.resumeAfterCancelledTermination()
        archiveEditors.resumeAfterCancelledTermination()
        terminationPrepared = false; mutationAdmission.resumeAfterCancelledTermination()
    }
}
