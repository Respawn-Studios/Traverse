import AppKit
@_spi(ArchiveProduction) import ArchiveStorage
import Combine
import ExplorerCore
@_spi(ArchiveProduction) import LocalStorage

struct TARClipboardSource {
    let archiveURL: URL
    let generation: UUID
    let folder: TARFolderID
    let ids: Set<TARItemID>
    let paths: [String]
    let memberSelection: TARMemberSelection?
}

/// A concrete TAR owner. It shares Explorer presentation and the existing
/// extraction review, without inventing ZIP compression or integrity facts.
@MainActor final class TARBrowserModel:ObservableObject {
    @Published private(set) var source:URL?
    @Published private(set) var summary:TARArchiveSummary?
    @Published private(set) var compressedSummary: TARCompressedPreparationSummary?
    @Published private(set) var items=[TARArchiveItem]()
    @Published private(set) var breadcrumbs=[TARBreadcrumb]()
    @Published private(set) var offset=0
    @Published private(set) var total=0
    @Published private(set) var busy=false
    @Published private(set) var current=false
    @Published private(set) var suspended=false
    @Published private(set) var isPreviewing=false
    @Published private(set) var isPreparingPreview=false
    @Published private(set) var notice=""
    @Published private(set) var requiresPreparation = false
    @Published private(set) var contentReport: TARContentReport?
    @Published var selection=Set<TARItemID>() {
        didSet { if selection != oldValue { prepareExternalExport() } }
    }
    @Published private(set) var externalExportReady = false
    @Published var query="" { didSet { if !installing && query != oldValue { scheduleQuery() } } }
    @Published var scope=ArchiveNameScope.folder { didSet { if !installing && scope != oldValue { scheduleQuery() } } }
    @Published private(set) var order=TARArchiveOrder()
    let settings:BrowserSettings
    weak var window:NSWindow?
    var embeddedNavigate: (([String], ArchiveBrowseState) -> Void)?
    var embeddedBack: (() -> Void)?
    var embeddedForward: (() -> Void)?
    var embeddedUp: (() -> Void)?
    var embeddedIsPresented: (() -> Bool)?
    private var permitsEmbeddedAction: Bool { embeddedIsPresented?() ?? true }
    var allowsVisibleNameSelection: Bool { permitsEmbeddedAction && current && !busy && !suspended && !closed }
    func reportNameSelection(_ message: String) { notice = message }
    var embeddedScrollOffset: Double = 0
    private struct EmbeddedPresentation {
        let location:ArchiveLocation;let state:ArchiveBrowseState;let token:UUID
        let preparesCompressed:Bool
    }
    private var embeddedPresentation:EmbeddedPresentation?,desiredEmbedded:EmbeddedPresentation?
    private var embeddedInstalledToken:UUID?
    private var desiredEmbeddedNavigation:(folder:TARFolderID,token:UUID)?
    private var embeddedSelectedPaths=Set<String>()
    private weak var browser:BrowserViewController?
    private let reader:TARArchiveReader
    private let textPreview:ArchiveTextPreviewOwner
    private var session:TARArchiveSession?
    private var token=UUID(),pageToken=UUID(),closed=false,installing=false
    private var readTask:Task<TARArchiveSession,Error>?,queryTask:Task<Page,Error>?
    private var work:Task<Void,Never>?,filterWork:Task<Void,Never>?,selectionWork:Task<Void,Never>?
    private var contentCheck: Task<Void, Never>?
    private let exportPreparation = ArchivePromisePreparation<Set<TARItemID>>()
    private var handedExports: [ArchivePromiseExport] = []
    #if DEBUG || TRAVERSE_ARCHIVE_DRIVE_QA
    var memberDragHandoffForVerification: ((ArchivePromiseExport) -> Void)?
    var lastHandedExportForVerification: ArchivePromiseExport? { handedExports.last }
    #endif
    #if DEBUG
    var beforeOpenAccessForVerification: (@MainActor () async -> Void)?
    #endif
    private var isPreparingDrag = false
    private var createdMemberToReveal: (archive: URL, path: String)?
    private struct Open {
        let source: URL
        let token: UUID
        let preparesCompressed: Bool
        let folderRefresh: ArchiveFolderRefresh?
    }
    private struct Visit {let folder:TARFolderID;var query="",scope=ArchiveNameScope.folder,order=TARArchiveOrder(),offset=0}
    private struct Pending {let visit:Visit;let token:UUID;var selected:TARItemID?}
    private struct Page:Sendable {let items:[TARArchiveItem],breadcrumbs:[TARBreadcrumb];let offset:Int,total:Int}
    private var desiredOpen:Open?,desiredPage:Pending?,history=[Visit](),historyIndex=0
    private var opensExtractionReview=false
    private var matching:AnyCancellable?
    init(settings:BrowserSettings,reader:TARArchiveReader) {
        self.settings=settings;self.reader=reader
        textPreview=ArchiveTextPreviewOwner(tarReader:reader,settings:settings)
        textPreview.onBusy={ [weak self] in self?.isPreviewing=$0 }
        exportPreparation.changed = { [weak self] in
            guard let self else { return }
            externalExportReady = exportPreparation.offer(for: selection) != nil
        }
        exportPreparation.refreshRequested = { [weak self] in self?.prepareExternalExport() }
        matching=settings.$symbolTolerantNames.dropFirst().receive(on:RunLoop.main).sink{[weak self]_ in self?.scheduleQuery()}
    }
    var canBack:Bool { !closed && !suspended && (embeddedBack != nil || historyIndex>0) }
    var retainsPreviewPresentation:Bool {textPreview.retainsPresentation}
    func validateAddressFolder(_ path: [String]) async throws {
        guard permitsEmbeddedAction, current, !busy, !closed, !suspended, let session else { throw CancellationError() }
        let expected = token
        guard await session.matchesCurrentSourceObservation() else { throw TARArchiveFailure.changed }
        _ = try await session.folder(at: path)
        try Task.checkCancellation()
        guard !closed, !suspended, token == expected, current else { throw CancellationError() }
    }
    var canForward:Bool { !closed && !suspended && (embeddedForward != nil || historyIndex+1<history.count) }
    var canUp:Bool { !closed && !suspended && !busy && (embeddedUp != nil || scope == .archive || breadcrumbs.count>1) }
    var publicationUnavailableHelp: String? {
        guard source.map(CompressedTARFeature.allowsExtraction) == false else { return nil }
        return "This archive is available to browse, preview and check in read-only mode."
    }
    var canExtract:Bool {
        ArchiveExtractionActivation.wholeArchiveAvailable && permitsEmbeddedAction && current && !busy
            && !isPreviewing && !isPreparingPreview && !suspended && !closed
            && source.map(CompressedTARFeature.allowsExtraction) == true && browser?.canStartArchiveExtraction == true
    }
    func canExtractSelected(presentation: ArchiveExtractionModel.Presentation = .extract) -> Bool {
        guard canExtract, selectedSupported else { return false }
        if presentation != .direct { return true }
        guard ApplicationArchiveExtraction.shared.canAcceptPreparedSelection, let source, let browser else { return false }
        return !browser.ordinaryOperationRequiresFinder([source.deletingLastPathComponent()])
    }
    var canCheckContents: Bool {
        ArchiveContentCheckActivation.available && permitsEmbeddedAction && current && !busy
            && !isPreparingPreview && !isPreviewing && !closed && !suspended && !ApplicationFileActivity.gate.isClosed
            && session != nil && source != nil && browser?.isBrowserSuspended == false
    }
    var isCheckingContents: Bool { contentCheck != nil }

    var checkedContentSummary: String? {
        guard let contentReport else { return nil }
        let size = FileSizeText.string(Int64(clamping: contentReport.tarBytes))
        return contentReport.verifiedCompression
            ? "Compressed stream checked · \(size) of TAR data · No per-file checksums"
            : "TAR readable · \(size) read · No per-file checksums"
    }

    func checkContents() {
        guard canCheckContents, let source, let session, let browser else { return }
        let epoch = token, page = pageToken
        let diagnostic = ApplicationDiagnostics.shared.begin(.archiveCheck)
        busy = true
        contentReport = nil
        notice = "Checking the archive locally…"
        contentCheck = Task { [self] in
            defer {
                contentCheck = nil
                busy = false
                continueBrowsing()
            }
            @MainActor func isCurrent() -> Bool {
                permitsEmbeddedAction && !closed && !suspended && !Task.isCancelled && token == epoch && pageToken == page
            }
            let lifetime = await browser.accessLifetime(for: [source])
            guard isCurrent() else {
                ApplicationDiagnostics.shared.event(.archiveCheck, .cancelled, trace: diagnostic)
                return
            }
            ApplicationDiagnostics.shared.event(.archiveCheck, .reading, trace: diagnostic)
            do {
                let result = try await reader.checkContents(in: session, retaining: lifetime)
                guard isCurrent() else {
                    ApplicationDiagnostics.shared.event(.archiveCheck, .cancelled, trace: diagnostic)
                    return
                }
                contentReport = result
                if let checkedContentSummary { notice = checkedContentSummary }
                ApplicationDiagnostics.shared.event(.archiveCheck, .completed, trace: diagnostic, count: result.archiveBytes)
            } catch {
                let cancelled = !isCurrent() || error is CancellationError || error as? TARArchiveFailure == .stopped
                if isCurrent() {
                    notice = error as? TARArchiveFailure == .limited
                        ? "This archive exceeds the size or time limit for checking contents." : Self.message(error)
                }
                ApplicationDiagnostics.shared.event(.archiveCheck, cancelled ? .cancelled : .failed, trace: diagnostic,
                    error: DiagnosticErrors.project(error))
            }
        }
    }
    private var selectedMember: TARArchiveItem? {
        guard permitsEmbeddedAction, current, !busy, !closed, !suspended, selection.count == 1,
              let id = selection.first else { return nil }
        return items.first { $0.id == id }
    }
    var observedMember: ArchiveMemberObservation? {
        guard let item = selectedMember, let source else { return nil }
        return .init(tar: item, source: source)
    }
    var canOpenSelectedMember: Bool {
        guard !isPreparingPreview, let item = selectedMember else { return false }
        return item.folder != nil || item.kind.isLink || canPreviewSelected
    }
    func showMemberProperties(relativeTo parent: NSWindow?) {
        guard let member = observedMember, let browser, !browser.isBrowserSuspended else { return }
        browser.showItemProperties(.archive(member), relativeTo: parent)
    }
    private var canReviewMemberText: Bool {
        TARTextPreviewFeature.available && (!isCompressedSource || compressedSummary != nil && !requiresPreparation)
            && permitsEmbeddedAction && current && !busy && !isPreparingPreview && !closed && !suspended
            && !ApplicationFileActivity.gate.isClosed
    }
    func canPreviewSelection(_ ids:Set<TARItemID>)->Bool {
        canReviewMemberText && ids.count == 1
            && items.contains{ids.contains($0.id) && $0.kind == .file}
    }
    var canPreviewSelected:Bool {canPreviewSelection(selection)}
    var canEditSelectedText: Bool { canEditTextSelection(selection) }
    var offersEditInXZCopy: Bool { source.map(TARXZCreationFeature.offersTextCopy) == true }
    var canEditSelectedTextInCopy: Bool {
        offersEditInXZCopy && browser?.canOpenTARTextEditor == true
            && summary?.blockedMembers == 0 && hasEditableText(selection)
    }
    var allowsTextEditing: Bool {
        browser?.canOpenTARTextEditor == true && summary?.blockedMembers == 0
            && (!isCompressedSource || source.map(Self.allowsCompressedEditing) == true
                && compressedSummary != nil && !requiresPreparation)
    }
    func canEditTextSelection(_ ids: Set<TARItemID>) -> Bool {
        allowsTextEditing && hasEditableText(ids)
    }
    private func hasEditableText(_ ids: Set<TARItemID>) -> Bool {
        canPreviewSelection(ids) && items.contains { ids.contains($0.id) && supportsTextReview($0) }
    }
    private func supportsTextReview(_ item: TARArchiveItem) -> Bool {
        item.kind == .file && !ArchiveImagePreview.supportsFilename(item.name)
            && item.logicalBytes <= TARTextPreview.maximumUTF8Bytes
    }
    var canCompareSelectedText: Bool { comparisonPair != nil }
    var selectedTextForPaneComparison: ArchiveTextComparisonMember? {
        guard canReviewMemberText, let item = selectedMember, supportsTextReview(item), let session, let source else { return nil }
        let id = item.id
        return .init(archive: source, path: item.path, read: { [reader] lifetime in
            let member = try await session.selectionForTextPreview(id)
            return try await reader.readComparisonText(member, retaining: lifetime)
        }, sourceIsCurrent: { await session.matchesCurrentSourceObservation() })
    }

    func listingForPaneComparison(_ location: ArchiveLocation) -> ArchiveFolderListing? {
        guard let session, source == location.source else { return nil }
        return .init(location: location, read: {
            let folder = try await session.folder(at: location.folderPath)
            return try await ArchiveFolderListing.document { offset in
                let page = try await session.page(in: folder, offset: offset)
                return (page.items.map(ArchiveFolderListing.Entry.init), page.total)
            }
        }, sourceIsCurrent: { await session.matchesCurrentSourceObservation() })
    }

    private var comparisonPair: (TARArchiveItem, TARArchiveItem)? {
        guard canReviewMemberText, selection.count == 2, browser?.workspace != nil else { return nil }
        let candidates = items.filter { selection.contains($0.id) }
        guard candidates.count == 2, candidates.allSatisfy(supportsTextReview) else { return nil }
        return (candidates[0], candidates[1])
    }
    func compareSelectedText(relativeTo parent: NSWindow?) {
        guard let (left, right) = comparisonPair, let session, let source, let parent,
              let browser, !browser.isBrowserSuspended else { return }
        let currentToken = token, currentPage = pageToken, captured = selection
        isPreparingPreview = true
        selectionWork = Task { [self, reader] in
            defer { selectionWork = nil; isPreparingPreview = false }
            do {
                let first = try await session.selectionForTextPreview(left.id)
                let second = try await session.selectionForTextPreview(right.id)
                guard permitsEmbeddedAction, !Task.isCancelled, !closed, !suspended,
                      currentToken == token, currentPage == pageToken, selection == captured,
                      parent.isKeyWindow, !browser.isBrowserSuspended else { return }
                ArchiveTextReview.show(source: source, left: left.path, right: right.path, from: browser, relativeTo: parent) {
                    try await reader.readTextComparison(left: first, right: second, retaining: $0)
                }
            } catch {
                if !closed, !Task.isCancelled, currentToken == token { notice = ArchiveTextPreviewOwner.message(error) }
            }
        }
    }
    func editSelectedText(inCopy: Bool = false) {
        guard inCopy ? canEditSelectedTextInCopy : canEditSelectedText,
              let id = selection.first, let session, let source,
              let item = items.first(where: { $0.id == id }), let browser else { return }
        let currentToken = token, currentPage = pageToken
        isPreparingPreview = true
        selectionWork = Task { [self] in
            defer { selectionWork = nil; isPreparingPreview = false }
            do {
                let chosen = try await session.selectionForTextPreview(id)
                let access = await browser.accessLifetime(for: [source, source.deletingLastPathComponent()])
                guard permitsEmbeddedAction, !Task.isCancelled, !closed, !suspended,
                      currentToken == token, currentPage == pageToken, selection == [id],
                      !browser.isBrowserSuspended else { return }
                ApplicationLocalTextEditors.shared.openArchiveText(chosen, source: source, path: item.path,
                    reader: reader, inCopy: inCopy, retaining: access, from: browser)
            } catch {
                if !closed, !Task.isCancelled, currentToken == token { notice = ArchiveTextDocumentController.message(error) }
            }
        }
    }
    enum MutationAction: Equatable { case rename, remove, duplicate, group, newFile, newFolder, add }
    private var canReviewMutation: Bool {
        permitsEmbeddedAction && current && !busy && !isPreviewing && !isPreparingPreview
            && !closed && !suspended && !ApplicationFileActivity.gate.isClosed && browser?.canStartArchiveCreation == true
    }
    var canModifyMembers: Bool {
        allowsTextEditing && (!isCompressedSource || source.map(Self.allowsCompressedEditing) == true)
            && canReviewMutation
    }
    var canModifySelectedMembers: Bool { canModifyMembers && selectedSupported && selection.count <= 128 }
    var offersRenameInXZCopy: Bool { source.map(TARXZCreationFeature.offersRenameInCopy) == true }
    var offersRemovalInXZCopy: Bool { source.map(TARXZCreationFeature.offersRemovalInCopy) == true }
    private var canChangeFileInXZCopy: Bool {
        canReviewMutation && summary?.blockedMembers == 0
            && selection.count == 1 && items.contains { selection.contains($0.id) && $0.kind == .file }
    }
    var canRenameSelectedMemberInCopy: Bool { canModifySelectedMembers || offersRenameInXZCopy && canChangeFileInXZCopy }
    var canRemoveSelectedMembersInCopy: Bool { canModifySelectedMembers || offersRemovalInXZCopy && canChangeFileInXZCopy }
    var canCreateMember: Bool { canModifyMembers && query.isEmpty && scope == .folder && breadcrumbs.last != nil }
    var canGroupMembers: Bool { canCreateMember && canModifySelectedMembers }
    var canAddFileToXZCopy: Bool {
        canReviewMutation && query.isEmpty && scope == .folder && breadcrumbs.last != nil
            && summary?.blockedMembers == 0 && source.map(TARXZCreationFeature.offersAdditionInCopy) == true
    }
    func reviewFileAdditionToXZCopy() {
        reviewMutation(.add, updateOriginal: false, addingFileToXZCopy: true)
    }
    func reviewMutation(_ action: MutationAction, updateOriginal: Bool = true,
        addedSource: ArchiveAdditionInput? = nil, destinationFolder: TARFolderID? = nil, addingFileToXZCopy: Bool = false) {
        let creates = action == .newFile || action == .newFolder || action == .add
        let changesXZCopy = !updateOriginal && addedSource == nil && destinationFolder == nil
            && ((action == .rename && offersRenameInXZCopy) || (action == .remove && offersRemovalInXZCopy))
            && canChangeFileInXZCopy
        let addsToXZCopy = action == .add && !updateOriginal && addedSource == nil && destinationFolder == nil && canAddFileToXZCopy
        guard addingFileToXZCopy ? addsToXZCopy : changesXZCopy || (creates ? canCreateMember : canModifySelectedMembers),
              action != .group || canGroupMembers,
              let session, let source, let browser else { return }
        let currentToken = token, currentPage = pageToken, ids = selection
        let folder = destinationFolder ?? breadcrumbs.last?.folder
        isPreparingPreview = true
        selectionWork = Task { [self] in
            defer { selectionWork = nil; isPreparingPreview = false }
            do {
                let intent: TARMemberMutation
                if creates {
                    guard let folder else { throw TARArchiveFailure.invalidSelection }
                    let destination = if addingFileToXZCopy { try await session.destinationForAddingFileToXZCopy(folder) }
                        else { try await session.destinationForMemberChanges(folder) }
                    switch action {
                    case .newFile: intent = .newFile(destination, name: "New File.txt")
                    case .newFolder: intent = .newFolder(destination, name: "New Folder")
                    case .add: intent = .add(destination, sources: [])
                    default: throw TARArchiveFailure.invalidSelection
                    }
                } else {
                    let selected: TARMemberSelection
                    if changesXZCopy, let id = ids.first {
                        selected = try await session.selectionForSingleFileXZCopy(id)
                    } else {
                        selected = try await session.selectionForMemberChanges(ids)
                    }
                    switch action {
                    case .rename:
                        guard let path = selected.archivePaths.first else { throw TARArchiveFailure.invalidSelection }
                        intent = selected.archivePaths.count == 1
                            ? .rename(selected, to: path.split(separator: "/").last.map(String.init) ?? "")
                            : .batchRename(selected, to: [])
                    case .remove: intent = .remove(selected)
                    case .duplicate: intent = .duplicate(selected, into: nil)
                    case .group: intent = .group(selected, name: "New Folder")
                    default: throw TARArchiveFailure.invalidSelection
                    }
                }
                guard !Task.isCancelled, permitsEmbeddedAction, !closed, !suspended,
                      currentToken == token, currentPage == pageToken, selection == ids, !browser.isBrowserSuspended,
                      addedSource?.isCurrent() != false else { return }
                ApplicationArchiveCreation.shared.show(sources: [source], from: browser, memberEdit: .tar(intent),
                    updateOriginal: updateOriginal, addedSource: addedSource, onMemberCreated: { [weak self] archive, path in
                        self?.createdMemberToReveal = (archive, path); self?.revealCreatedMemberIfReady()
                    })
            } catch { if !closed, !Task.isCancelled, currentToken == token { notice = ArchiveCreationModel.message(error) } }
        }
    }
    func canAddLocalFiles(to folder: TARFolderID?) -> Bool {
        canCreateMember && (folder == nil || items.contains { $0.folder == folder })
    }
    @discardableResult func addLocalFiles(_ input: LocalFileDropSource, to folder: TARFolderID?) -> Bool {
        guard canAddLocalFiles(to: folder) else { return false }
        reviewMutation(.add, addedSource: .init(urls: input.urls, access: input.access), destinationFolder: folder)
        return true
    }
    func canMoveMembers(_ ids: Set<TARItemID>, into folder: TARFolderID? = nil) -> Bool {
        canGroupMembers && selection == ids && (folder == nil || items.contains { $0.folder == folder && !ids.contains($0.id) })
    }
    @discardableResult func moveMembers(_ offer: ArchiveMemberDragOffer, into folder: TARFolderID) -> Bool {
        guard isCurrentMemberDrag(offer), canMoveMembers(offer.tarIDs, into: folder),
              let session, let source, let browser else { return false }
        let generation = token, page = pageToken
        isPreparingPreview = true
        selectionWork = Task { [self] in
            defer { selectionWork = nil; isPreparingPreview = false }
            do {
                let selected = try await session.selectionForMemberChanges(offer.tarIDs)
                let destination = try await session.destinationForMemberChanges(folder)
                guard !Task.isCancelled, permitsEmbeddedAction, !closed, !suspended,
                      token == generation, pageToken == page, !browser.isBrowserSuspended,
                      !ApplicationFileActivity.gate.isClosed else { return }
                ApplicationArchiveCreation.shared.show(sources: [source], from: browser,
                    memberEdit: .tar(.move(selected, into: destination)), updateOriginal: true)
            } catch { if !Task.isCancelled, !closed, token == generation { notice = ArchiveCreationModel.message(error) } }
        }
        return true
    }
    private func revealCreatedMemberIfReady() {
        guard let created = createdMemberToReveal, current, !busy, !closed, !suspended else { return }
        createdMemberToReveal = nil
        guard permitsEmbeddedAction, source == created.archive,
              let item = items.first(where: { $0.path.utf8.elementsEqual(created.path.utf8) }) else { return }
        selection = [item.id]
        if canEditSelectedText, settings.editorPreferences.route(forFilename: item.name, command: .ordinaryOpen) == .traverse {
            editSelectedText()
        }
    }
    var preferredPreview: ArchivePreviewMode { .preferred(for: items.first { selection.contains($0.id) }?.name) }
    var isCompressedSource: Bool { source.map(Self.isCompressed) ?? false }
    var formatName: String {
        source.map(ArchiveActionNames.formatName) ?? "TAR"
    }
    var showsCompressedPreparation: Bool {
        CompressedTARFeature.available && isCompressedSource && (requiresPreparation || busy && summary == nil)
    }
    var compressedSizeDescription: String? {
        guard let value = compressedSummary else { return nil }
        func size(_ bytes: UInt64) -> String { FileSizeText.string(Int64(clamping: bytes)) }
        return "Archive \(size(value.compressedBytes)) · Prepared TAR \(size(value.decodedTARBytes)) · Files \(size(value.memberLogicalBytes))"
    }
    var canPrepareCompressed: Bool {
        CompressedTARFeature.available && requiresPreparation && !busy && !suspended && !closed
            && permitsEmbeddedAction && browser?.isBrowserSuspended == false && !ApplicationFileActivity.gate.isClosed
    }
    static func isCompressed(_ source: URL) -> Bool {
        let kind = ArchiveFilename(source.lastPathComponent)?.kind
        // Recognizing a readable wrapper must not require permission to edit it.
        // Preparation still passes the separate browsing and source checks.
        return kind == .tarGzip || kind == .tarBzip2 || (kind == .tarXZ && CompressedTARFeature.xzAvailable)
    }
    static func allowsCompressedEditing(_ source: URL) -> Bool {
        let kind = ArchiveFilename(source.lastPathComponent)?.kind
        if kind == .tarXZ { return CompressedTARFeature.xzWritable }
        return (kind == .tarGzip || kind == .tarBzip2) && CompressedTARFeature.writable
    }
    func prepareCompressed() {
        guard canPrepareCompressed, let source, let browser else { return }
        open(source, from: browser, preparesCompressed: true)
    }
    func previewSelected(){previewSelection(selection)}
    func quickLookSelected(in browser: BrowserViewController) {
        guard canPreviewSelection(selection), let id = selection.first, let session, let source,
              !browser.isBrowserSuspended else { return }
        let currentToken = token, currentPage = pageToken
        isPreparingPreview = true
        notice = "Staging archive file for Quick Look…"
        selectionWork = Task { [self, reader, weak browser] in
            defer { selectionWork = nil; isPreparingPreview = false }
            do {
                let chosen = try await session.selectionForQuickLook(id)
                guard permitsEmbeddedAction, !Task.isCancelled, !closed, !suspended,
                      currentToken == token, currentPage == pageToken,
                      let browser, !browser.isBrowserSuspended else { return }
                let lifetime = await browser.accessLifetime(for: [source])
                let data = try await reader.readBoundedMemberBytes(chosen, retaining: lifetime)
                guard permitsEmbeddedAction, !Task.isCancelled, !closed, !suspended,
                      currentToken == token, currentPage == pageToken else { return }
                let cacheKey = "tar-\(source.path.hashValue)-\(chosen.displayName.hashValue)"
                let staged = try await ManagedCloudCache.shared.stageForQuickLook(
                    key: cacheKey,
                    filename: chosen.displayName,
                    fetch: { data }
                )
                guard permitsEmbeddedAction, !Task.isCancelled, !closed, !suspended,
                      currentToken == token, currentPage == pageToken else { return }
                notice = ""
                browser.quickLook.previewStagedURL(staged)
            } catch {
                if !Task.isCancelled, !closed, currentToken == token {
                    notice = ArchiveTextPreviewOwner.message(error, mode: .text)
                }
            }
        }
    }
    func copySelectedToLocalPane(_ target: BrowserViewController) {
        guard canExtractSelected(presentation: .extract), let session, let source,
              let origin = browser, let directory = target.location.directoryURL,
              let engine = target.recoverableFileOperations,
              target.canPasteArchiveIntoLocalFolder,
              ApplicationArchiveExtraction.shared.canAcceptPreparedSelection else { return }
        let capturedIDs = selection
        let currentToken = token, currentPage = pageToken
        let targetTab = target.activeID, targetVisit = target.sessionID
        busy = true; isPreparingDrag = true
        notice = "Preparing the selected items for copying…"
        selectionWork = Task { [self, origin, target] in
            defer { selectionWork = nil; isPreparingDrag = false; if work == nil { busy = false } }
            do {
                let members = try await session.selectionForExtraction(capturedIDs)
                guard !Task.isCancelled, !closed, !suspended, currentToken == token, currentPage == pageToken else { return }
                let sourceAccess = await origin.accessLifetime(for: [source])
                let access = await target.accessLifetime(for: [directory])
                let observation = try await engine.observeSelection([directory])
                guard !Task.isCancelled, !closed, !suspended, currentToken == token, currentPage == pageToken,
                      target.activeID == targetTab, target.sessionID == targetVisit,
                      target.location.directoryURL == directory, target.canPasteArchiveIntoLocalFolder else {
                    notice = "The destination folder changed. Try again."
                    return
                }
                let destination = ArchiveExtractionDestination(directory: directory, observation: observation, access: access)
                if ApplicationArchiveExtraction.shared.showSelection(source: source, from: target, selection: .tar(members),
                    destination: destination, sourceAccess: sourceAccess, presentation: .paste) {
                    notice = "Checking the copy destination…"
                } else {
                    notice = "Finish the open extraction review, then try again."
                }
            } catch {
                if !Task.isCancelled, !closed, currentToken == token { notice = Self.message(error) }
            }
        }
    }
    func previewSelectedAsBytes(){previewSelection(selection,mode:.hexadecimal)}
    func previewSelection(_ ids:Set<TARItemID>,mode explicitMode:ArchivePreviewMode? = nil) {
        guard canPreviewSelection(ids),let id=ids.first,let session,let source,let browser,!browser.isBrowserSuspended else{return}
        let mode = explicitMode ?? .preferred(for: items.first { $0.id == id }?.name)
        let currentToken=token,currentPage=pageToken
        let openHex: (() -> Bool)? = mode == .text && ZIPBytePreviewFeature.available ? { [weak self] in
            guard let self, token == currentToken, pageToken == currentPage, selection == ids,
                  canPreviewSelection(ids), self.browser?.isBrowserSuspended == false else { return false }
            previewSelection(ids, mode: .hexadecimal)
            return true
        } : nil
        isPreparingPreview=true
        selectionWork=Task{[self]in
            defer{selectionWork=nil;isPreparingPreview=false}
            do {
                let chosen = if mode.usesRasterCanvas { try await session.selectionForImagePreview(id) }
                    else { try await session.selectionForTextPreview(id) }
                #if DEBUG
                if let beforePreviewSelectionForVerification{await beforePreviewSelectionForVerification()}
                #endif
                guard permitsEmbeddedAction,!Task.isCancelled,!closed,!suspended,currentToken==token,currentPage==pageToken else{return}
                let lifetime=await browser.accessLifetime(for:[source])
                guard permitsEmbeddedAction,!Task.isCancelled,!closed,!suspended,currentToken==token,currentPage==pageToken,
                      !browser.isBrowserSuspended,!ApplicationFileActivity.gate.isClosed else{return}
                var offscreen=browser.isControlledVerification
                #if DEBUG
                if let previewOffscreenForVerification{offscreen=previewOffscreenForVerification}
                #endif
                textPreview.open(chosen,retaining:lifetime,offscreen:offscreen,mode:mode,openHex:openHex)
            }catch{if !Task.isCancelled,!closed,currentToken==token{notice=ArchiveTextPreviewOwner.message(error,mode:mode)}}
        }
    }
    #if DEBUG
    var beforePreviewSelectionForVerification:(@MainActor () async ->Void)?
    var previewOffscreenForVerification:Bool?
    var textPreviewForVerification:ArchiveTextPreviewOwner {textPreview}
    #endif
    var hasNext:Bool { offset+items.count<total }
    var archiveSearch:Bool { scope == .archive }
    var selectedSupported:Bool { !selection.isEmpty && selection.count<=1024 && selection.isSubset(of:Set(items.map(\.id)))
        && items.filter{selection.contains($0.id)}.allSatisfy{$0.kind == .file || $0.kind == .directory} }

    var canCaptureClipboardMembers: Bool {
        SelectedArchiveExtractionActivation.available && canExtract && selectedSupported && session != nil
    }
    func canCaptureClipboardMembers(_ operation: TransferClipboardFeedback.Intent) -> Bool {
        if operation == .move { return canGroupMembers }
        return canModifySelectedMembers || canCaptureClipboardMembers
    }
    func captureClipboardMembers(_ operation: TransferClipboardFeedback.Intent,
        _ publish: @escaping @MainActor (TARClipboardSource) -> Void) {
        guard canCaptureClipboardMembers(operation), let source, let session,
              let folder = breadcrumbs.last?.folder else { return }
        let generation = token, page = pageToken, ids = selection
        let paths = items.filter { ids.contains($0.id) }.map(\.path)
        guard paths.count == ids.count else { return }
        if operation == .copy && !canModifySelectedMembers {
            publish(.init(archiveURL: source, generation: generation, folder: folder,
                ids: ids, paths: paths, memberSelection: nil))
            return
        }
        isPreparingPreview = true
        selectionWork = Task { [self] in
            defer { selectionWork = nil; isPreparingPreview = false }
            do {
                let chosen = try await session.selectionForMemberChanges(ids)
                guard !Task.isCancelled, permitsEmbeddedAction, !closed, !suspended,
                      token == generation, pageToken == page, selection == ids else { return }
                publish(.init(archiveURL: source, generation: generation, folder: folder,
                    ids: ids, paths: paths, memberSelection: chosen))
            } catch { if !Task.isCancelled, !closed, token == generation { notice = ArchiveCreationModel.message(error) } }
        }
    }

    func retainsClipboard(_ copied: TARClipboardSource) -> Bool {
        !closed && !suspended && session != nil && token == copied.generation && source == copied.archiveURL
    }

    func matchesClipboardSelection(_ copied: TARClipboardSource) -> Bool {
        permitsEmbeddedAction && current && retainsClipboard(copied) && selection == copied.ids
    }

    func showsCut(_ copied: TARClipboardSource) -> Bool {
        retainsClipboard(copied) && current && (archiveSearch || breadcrumbs.last?.folder == copied.folder)
    }
    func canPasteMembers(_ copied: TARClipboardSource, operation: TransferClipboardFeedback.Intent) -> Bool {
        guard retainsClipboard(copied), let selected = copied.memberSelection, canCreateMember,
              operation == .copy || breadcrumbs.last?.folder != copied.folder else { return false }
        let path = breadcrumbs.dropFirst().map(\.name)
        return !selected.folderPaths.contains { path.starts(with: $0.split(separator: "/").map(String.init)) }
    }
    func pasteMembers(_ copied: TARClipboardSource, context: ScopedItemPaste) {
        guard context.isCurrent(), canPasteMembers(copied, operation: context.intent.operation),
              let selected = copied.memberSelection, let folder = breadcrumbs.last?.folder,
              let session, let source, let browser else { return }
        let generation = token, page = pageToken
        isPreparingPreview = true
        selectionWork = Task { [self] in
            defer { selectionWork = nil; isPreparingPreview = false }
            do {
                let destination = try await session.destinationForMemberChanges(folder)
                let mutation: TARMemberMutation = context.intent.operation == .move
                    ? .move(selected, into: destination) : .duplicate(selected, into: destination)
                guard !Task.isCancelled, permitsEmbeddedAction, !closed, !suspended,
                      token == generation, pageToken == page, context.isCurrent(), !browser.isBrowserSuspended,
                      !ApplicationFileActivity.gate.isClosed else { return }
                ApplicationArchiveCreation.shared.show(sources: [source], from: browser, memberEdit: .tar(mutation),
                    updateOriginal: true, onOriginalUpdated: { context.finish(confirmed: true) })
            } catch { if !Task.isCancelled, !closed, token == generation { notice = ArchiveCreationModel.message(error) } }
        }
    }

    func canExportClipboard(_ copied: TARClipboardSource) -> Bool {
        SelectedArchiveExtractionActivation.available && retainsClipboard(copied)
            && CompressedTARFeature.allowsExtraction(of: copied.archiveURL)
            && !busy && !isPreviewing && !isPreparingPreview && browser?.isBrowserSuspended == false
    }

    func exportClipboard(_ copied: TARClipboardSource, context: ScopedItemPaste, to target: BrowserViewController) {
        guard canExportClipboard(copied), let session, let origin = browser,
              let paste = ArchiveLocalPaste(context, to: target) else { return }
        busy = true
        selectionWork = Task { [self] in
            defer { selectionWork = nil; if work == nil { busy = false } }
            do {
                let members = try await session.selectionForExtraction(copied.ids)
                try await paste.present(.tar(members), source: copied.archiveURL, from: origin)
            } catch { paste.report(error) }
        }
    }
    func canExtractMemberDrag(_ ids: Set<TARItemID>) -> Bool {
        canCaptureClipboardMembers && selection == ids
            && (1...ArchiveMemberDragSource.maximumItems).contains(ids.count)
            && !ApplicationFileActivity.gate.isClosed
    }
    private func canPrepareExternalPromise(_ ids: Set<TARItemID>) -> Bool {
        guard source.map(CompressedTARFeature.allowsFinderExport) == true else { return false }
        #if TRAVERSE_ARCHIVE_DRIVE_QA && MAC_EXPLORER_DISTRIBUTION && !DEBUG
        if GeneratedArchiveDriveReview.tarPromisesForwardAdmitted {
            return selection == ids && selectedSupported && session != nil && source != nil
                && permitsEmbeddedAction && current && !busy && !isPreviewing && !isPreparingPreview
                && !suspended && !closed && !ApplicationFileActivity.gate.isClosed
                && browser?.isBrowserSuspended == false
                && browser?.recoverableFileOperations != nil
                && browser?.canRunExclusiveFileCommand == true
        }
        #endif
        return canCaptureClipboardMembers && selection == ids
    }
    func canStartMemberDrag(_ ids: Set<TARItemID>) -> Bool {
        ((ArchiveMemberDragActivation.available && canExtractMemberDrag(ids))
            || (TARPromiseExportFeature.available && exportPreparation.offer(for: ids) != nil
                && canPrepareExternalPromise(ids))
            || canMoveMembers(ids)) && selection == ids
            && (1...ArchiveMemberDragSource.maximumItems).contains(ids.count)
            && !ApplicationFileActivity.gate.isClosed
    }
    func captureMemberDrag(_ ids: Set<TARItemID>) -> ArchiveMemberDragOffer? {
        guard canStartMemberDrag(ids) else { return nil }
        let export = TARPromiseExportFeature.available ? exportPreparation.offer(for: ids) : nil
        return .init(tar: self, generation: token, page: pageToken, ids: ids, externalExport: export)
    }
    private func prepareExternalExport() {
        exportPreparation.invalidate()
        guard TARPromiseExportFeature.available, (1...128).contains(selection.count),
              canPrepareExternalPromise(selection), ApplicationArchiveExports.shared.canOffer,
              let session, let source, let browser else { return }
        #if TRAVERSE_ARCHIVE_DRIVE_QA && MAC_EXPLORER_DISTRIBUTION && !DEBUG
        guard GeneratedArchiveDriveReview.tarPromisesForwardAdmitted,
              let fixture = GeneratedArchiveDriveReview.selection?.fixtureRoot,
              source.deletingLastPathComponent().path == fixture.path,
              ["Promise.tar", "Promise.tar.gz", "Promise.tar.bz2"].contains(source.lastPathComponent),
              GeneratedArchiveDriveReview.permitsFixtureLocations([source]) else { return }
        #endif
        let ids = selection, generation = token, page = pageToken
        exportPreparation.request(ids, source: source, browser: browser, window: window,
            roots: { .tar(try await session.rootsForExport(ids)) },
            isCurrent: { [weak self] in
                guard let self else { return false }
                return !closed && !suspended && token == generation && pageToken == page
                    && selection == ids && current && permitsEmbeddedAction
            }, canPrepare: { [weak self] in self?.canPrepareExternalPromise(ids) == true },
            notice: { [weak self] in if let self, !closed { notice = $0 } })
    }
    func memberDragDidHandOff(_ offer: ArchiveMemberDragOffer) {
        guard let export = offer.externalExport, export.handed else { return }
        handedExports.removeAll { $0.isTerminal }
        if !handedExports.contains(where: { $0 === export }) { handedExports.append(export) }
        #if DEBUG || TRAVERSE_ARCHIVE_DRIVE_QA
        memberDragHandoffForVerification?(export)
        #endif
        externalExportReady = false
    }
    func memberDragDidEnd(_ offer: ArchiveMemberDragOffer) {
        if exportPreparation.prepared === offer.externalExport { prepareExternalExport() }
    }
    func isCurrentMemberDrag(_ offer: ArchiveMemberDragOffer) -> Bool {
        offer.tarModel === self && !closed && !suspended && current && permitsEmbeddedAction
            && (!busy || isPreparingDrag) && !isPreviewing && !isPreparingPreview
            && token == offer.generation && pageToken == offer.page && selection == offer.tarIDs
            && !offer.tarIDs.isEmpty && items.filter { offer.tarIDs.contains($0.id)
                && ($0.kind == .file || $0.kind == .directory) }.count == offer.tarIDs.count
            && browser?.isBrowserSuspended == false && !ApplicationFileActivity.gate.isClosed
    }
    @discardableResult func extractDropped(_ offer: ArchiveMemberDragOffer, to target: BrowserViewController,
        destination: ArchiveExtractionDestination, isCurrent: @escaping @MainActor () -> Bool) -> Bool {
        guard isCurrentMemberDrag(offer), canExtractMemberDrag(offer.tarIDs), let session, let source,
              let origin = browser, target.canStartArchiveExtraction, isCurrent(),
              ApplicationArchiveExtraction.shared.canAcceptPreparedSelection else { return false }
        busy = true; isPreparingDrag = true; notice = "Preparing the selected items for copying…"
        selectionWork = Task { [self, origin, target] in
            defer { selectionWork = nil; isPreparingDrag = false; if work == nil { busy = false } }
            do {
                let members = try await session.selectionForExtraction(offer.tarIDs)
                guard !Task.isCancelled, isCurrentMemberDrag(offer), isCurrent() else { return }
                let access = await origin.accessLifetime(for: [source])
                guard !Task.isCancelled, isCurrentMemberDrag(offer) else { return }
                guard isCurrent(), target.canStartArchiveExtraction else {
                    notice = "That destination changed. Drag the items to its current folder again."; return
                }
                if ApplicationArchiveExtraction.shared.showSelection(source: source, from: target, selection: .tar(members),
                    destination: destination, sourceAccess: access, presentation: .paste) {
                    notice = "Checking the copy destination…"
                } else { notice = "Finish the open archive copy, then drag these items again." }
            } catch { if !Task.isCancelled, !closed, token == offer.generation { notice = Self.message(error) } }
        }
        return true
    }
    var embeddedViewState:ArchiveBrowseState {
        if let embeddedPresentation,embeddedInstalledToken != embeddedPresentation.token {
            var state=embeddedPresentation.state;state.scrollOffset=embeddedScrollOffset;return state
        }
        let field:ArchiveSortField = switch order.field { case .name:.name;case .size:.size;case .modified:.modified;case .kind:.kind }
        return ArchiveBrowseState(query:query,scope:scope == .archive ? .archive:.folder,sortField:field,
            ascending:!order.descending,offset:current ? offset:(history.indices.contains(historyIndex) ? history[historyIndex].offset:0),
            selectedPaths:current ? Set(items.filter{selection.contains($0.id)}.map(\.path)):embeddedSelectedPaths,
            scrollOffset:embeddedScrollOffset)
    }
    private static func tarOrder(_ state:ArchiveBrowseState)->TARArchiveOrder {
        let field:TARArchiveOrder.Field = switch state.sortField {case .size:.size;case .modified:.modified;case .kind:.kind;default:.name}
        return .init(field,descending:!state.ascending)
    }
    func rebindEmbedded(source: URL, to browser: BrowserViewController) {
        guard !closed, embeddedIsPresented != nil, self.source == source else { return }
        self.browser = browser
        window = browser.viewIfLoaded?.window
    }

    func presentEmbedded(_ location:ArchiveLocation,state:ArchiveBrowseState,from browser:BrowserViewController,
                         preparesCompressed:Bool=false) {
        guard !closed,!suspended else{return}
        do {try location.validate();try state.validate(format:.tar);guard location.format == .tar else{throw TARArchiveFailure.unsupported}}
        catch {notice=Self.message(error);current=false;return}
        let prepares = preparesCompressed && CompressedArchiveOpenFeature.available && permitsEmbeddedAction
            && Self.isCompressed(location.source)
        let presentation=EmbeddedPresentation(location:location,state:state,token:UUID(),
            preparesCompressed:prepares && session != nil && !requiresPreparation)
        embeddedPresentation=presentation;embeddedSelectedPaths=state.selectedPaths;embeddedScrollOffset=state.scrollOffset
        installing=true;query=state.query;scope=state.scope == .archive ? .archive:.folder;order=Self.tarOrder(state);installing=false
        window=browser.view.window;self.browser=browser
        if prepares && requiresPreparation {
            open(location.source,from:browser,preparesCompressed:true)
            desiredEmbedded=presentation
            return
        }
        if source != location.source || session == nil || desiredOpen != nil || readTask != nil {
            if source != location.source || work?.isCancelled == true || desiredOpen == nil && readTask == nil {
                open(location.source,from:browser,preparesCompressed:prepares)
            }
            desiredEmbedded=presentation
        }else{
            desiredEmbedded=presentation;desiredEmbeddedNavigation=nil;desiredPage=nil;pageToken=presentation.token
            queryTask?.cancel();filterWork?.cancel();selectionWork?.cancel();current=false;selection=[];start()
        }
    }
    func open(_ url:URL,from browser:BrowserViewController,reviewExtraction:Bool=false,preparesCompressed:Bool=false) {
        open(url, from: browser, reviewExtraction: reviewExtraction, preparesCompressed: preparesCompressed, folderRefresh: nil)
    }
    private func open(_ url: URL, from browser: BrowserViewController, reviewExtraction: Bool,
                      preparesCompressed: Bool, folderRefresh: ArchiveFolderRefresh?) {
        guard !closed,!suspended else{return}
        if source != url { createdMemberToReveal = nil }
        textPreview.stop(closeWindow:true)
        token=UUID();pageToken=UUID();self.browser=browser;source=url
        opensExtractionReview=reviewExtraction
        requiresPreparation = CompressedTARFeature.available && Self.isCompressed(url) && !preparesCompressed
        current=false;selection=[]
        notice = requiresPreparation ? "Prepare a temporary copy on this Mac to browse folders and preview files. The original archive stays unchanged." : "Reading archive names…"
        summary=nil;compressedSummary=nil;contentReport=nil;items=[];breadcrumbs=[];total=0;offset=0;history=[];historyIndex=0
        desiredOpen = .init(source: url, token: token, preparesCompressed: preparesCompressed, folderRefresh: folderRefresh)
        desiredPage=nil
        desiredEmbedded=nil;desiredEmbeddedNavigation=nil
        readTask?.cancel();queryTask?.cancel();filterWork?.cancel();selectionWork?.cancel();start()
    }
    func refresh() {
        guard let source, let browser else { return }
        let folderRefresh: ArchiveFolderRefresh?
        if let embeddedPresentation {
            self.embeddedPresentation = .init(location: embeddedPresentation.location,
                state: embeddedViewState, token: UUID(), preparesCompressed: false)
            folderRefresh = nil
        } else if current, scope == .folder, !breadcrumbs.isEmpty {
            folderRefresh = .init(path: breadcrumbs.dropFirst().map(\.name), state: embeddedViewState)
        } else { folderRefresh = nil }
        open(source, from: browser, reviewExtraction: false, preparesCompressed: compressedSummary != nil && !requiresPreparation,
             folderRefresh: folderRefresh)
    }
    private func start() {
        if let contentCheck { contentCheck.cancel(); return }
        guard work == nil else { return }
        busy = true
        work = Task { [self] in await pump() }
    }
    private func continueBrowsing() {
        guard !closed, !suspended,
              desiredOpen != nil || desiredEmbedded != nil || desiredEmbeddedNavigation != nil || desiredPage != nil else { return }
        start()
    }
    private func pump()async {
        defer{
            work=nil;readTask=nil;queryTask=nil;busy=false
            if opensExtractionReview,current,!closed,!suspended{opensExtractionReview=false;extract(selected:false)}
            continueBrowsing()
            revealCreatedMemberIfReady()
        }
        while !closed && !suspended && !Task.isCancelled {
            if let request=desiredOpen {
                desiredOpen=nil
                await textPreview.drain()
                if let session{await session.close()};session=nil;await reader.drain()
                #if DEBUG
                if let beforeOpenAccessForVerification { await beforeOpenAccessForVerification() }
                #endif
                // A pending request can move while the old readers drain.
                // The model owns its current pane; the value request owns only
                // source identity and the explicit preparation permission.
                guard !closed,!suspended,!Task.isCancelled,request.token==token,source==request.source,
                      let browser,!browser.isBrowserSuspended else{continue}
                // Passive presentation never starts a body decode. Explicit
                // Prepare or a qualified deliberate Open admits that work.
                if requiresPreparation { continue }
                let access=await browser.accessLifetime(for:[request.source])
                guard !closed,!suspended,!Task.isCancelled,request.token==token else{continue}
                let action: DiagnosticAction = request.preparesCompressed ? .archiveCheck : .archiveBrowse
                let diagnostic = ApplicationDiagnostics.shared.begin(action)
                do {
                    let updates = AsyncStream<TARCompressedPreparationProgress>.makeStream(bufferingPolicy: .bufferingNewest(1))
                    let progressWork = Task { @MainActor [weak self] in
                        var previousPhase: DiagnosticPhase?
                        for await progress in updates.stream {
                            guard let self, !self.closed, !self.suspended, self.token == request.token, !Task.isCancelled else { return }
                            switch progress.phase {
                            case .checkingSource: self.notice = "Checking the archive…"
                            case .preparingStorage, .checkingOrphans, .checkingRoot: self.notice = "Getting ready…"
                            case .checkingSpace: self.notice = "Checking available space…"
                            case .decoding: self.notice = "Preparing archive… " + FileSizeText.string(Int64(clamping: progress.decodedBytes))
                            case .validating: self.notice = "Checking the prepared archive…"
                            case .cataloging: self.notice = "Reading archive folders and names…"
                            }
                            let phase: DiagnosticPhase = switch progress.phase {
                            case .checkingSource: .verifying
                            case .preparingStorage, .checkingOrphans, .checkingSpace, .checkingRoot: .preparing
                            case .decoding: .reading
                            case .validating: .verifying
                            case .cataloging: .presenting
                            }
                            if phase != previousPhase {
                                previousPhase = phase
                                ApplicationDiagnostics.shared.event(action, phase, trace: diagnostic, count: progress.decodedBytes)
                            }
                        }
                    }
                    let publicSource = ArchiveExtractionActivation.qualifiesPublicTARFile
                        || ArchiveExtractionActivation.qualifiesPublicTARTree
                    let read=Task{[reader,source=request.source,preparesCompressed=request.preparesCompressed]in
                        try await ArchiveMetadataAdmission.shared.withAdmission {
                            if preparesCompressed {
                                try await ApplicationCompressedArchives.shared.prepareStorage()
                                return try await reader.prepareCompressed(source,retaining:access,
                                    publicQuarantineSource: publicSource, progress:{ _ = updates.continuation.yield($0) })
                            }
                            return try await reader.open(source,retaining:access)
                        }
                    };readTask=read
                    let result = await read.result
                    updates.continuation.finish(); await progressWork.value
                    readTask=nil
                    let opened=try result.get()
                    ApplicationDiagnostics.shared.event(action, .completed, trace: diagnostic,
                        count: opened.compressedPreparation?.decodedTARBytes)
                    guard !closed,!suspended,request.token==token else{await opened.close();continue}
                    var visit = Visit(folder: opened.root)
                    if let refresh = request.folderRefresh {
                        do {
                            let folder = try await opened.folder(at: refresh.path)
                            visit = Visit(folder: folder, query: refresh.state.query, order: Self.tarOrder(refresh.state))
                        } catch TARArchiveFailure.invalidSelection {
                            // The old folder may have disappeared in the new archive.
                        } catch { await opened.close(); throw error }
                        guard !closed, !suspended, !Task.isCancelled, request.token == token else { await opened.close(); continue }
                    }
                    session=opened;summary=opened.summary;compressedSummary=opened.compressedPreparation
                    if embeddedPresentation == nil { install(visit) }
                    history = [visit]; historyIndex = 0
                    if let embeddedPresentation { desiredEmbedded = embeddedPresentation; pageToken = embeddedPresentation.token }
                    else { requestPage(visit, starting: false) }
                }catch{
                    let stopped = error is CancellationError || error as? TARArchiveFailure == .stopped
                    ApplicationDiagnostics.shared.event(action, stopped ? .cancelled : .failed, trace: diagnostic, error: DiagnosticErrors.project(error))
                    if !closed,request.token==token{notice=Self.message(error);current=false;requiresPreparation = CompressedTARFeature.available && Self.isCompressed(request.source)}
                }
                withExtendedLifetime(access){};continue
            }
            guard let session else{desiredEmbedded=nil;desiredEmbeddedNavigation=nil;desiredPage=nil;break}
            if let navigation=desiredEmbeddedNavigation {
                desiredEmbeddedNavigation=nil
                do {
                    let path=try await session.folderPath(of:navigation.folder)
                    guard !closed,!suspended,!Task.isCancelled,navigation.token==pageToken else{continue}
                    embeddedNavigate?(path,ArchiveBrowseState())
                }catch{if !closed,!Task.isCancelled,navigation.token==pageToken{notice=Self.message(error)}}
                continue
            }
            if let presentation=desiredEmbedded {
                desiredEmbedded=nil
                // Consume this presentation's deliberate Open before any
                // suspension. Neither a successful read nor a later refresh
                // can retain permission to prepare another changed source.
                if embeddedPresentation?.token == presentation.token {
                    embeddedPresentation = .init(location:presentation.location,state:presentation.state,
                        token:presentation.token,preparesCompressed:false)
                }
                do {
                    let matches=await session.matchesCurrentSourceObservation()
                    guard !closed,!suspended,!Task.isCancelled,embeddedPresentation?.token==presentation.token,
                          pageToken==presentation.token,desiredEmbedded==nil else{continue}
                    if !matches {
                        guard let browser else { return }
                        // Passive return to a changed compressed source must
                        // ask again; only this exact deliberate Open can prepare.
                        let prepares = presentation.preparesCompressed && CompressedArchiveOpenFeature.available
                            && permitsEmbeddedAction
                        open(presentation.location.source,from:browser,preparesCompressed:prepares)
                        return
                    }
                    let folder=try await session.folder(at:presentation.location.folderPath)
                    guard !closed,!suspended,!Task.isCancelled,embeddedPresentation?.token==presentation.token,pageToken==presentation.token,desiredEmbedded==nil else{continue}
                    let state=presentation.state
                    let visit=Visit(folder:folder,query:state.query,scope:state.scope == .archive ? .archive:.folder,order:Self.tarOrder(state),offset:state.offset)
                    history=[visit];historyIndex=0;install(visit);embeddedSelectedPaths=state.selectedPaths
                    embeddedInstalledToken=presentation.token
                    if state.query.utf8.count>128 {items=[];breadcrumbs=[];current=false;notice="That name search is too long. Try fewer words or characters."}
                    else{requestPage(visit,starting:false)}
                }catch{if !closed,!Task.isCancelled,embeddedPresentation?.token==presentation.token,pageToken==presentation.token{items=[];breadcrumbs=[];current=false;notice=Self.message(error)}}
                continue
            }
            guard let pending=desiredPage else{break};desiredPage=nil
            let symbols=settings.symbolTolerantNames,visit=pending.visit
            do {
                let task=Task{()->Page in
                    if visit.scope == .archive {
                        let result=try await session.searchNames(visit.query,offset:visit.offset,symbolTolerant:symbols,sorting:visit.order)
                        let root=try await session.page(in:session.root)
                        return .init(items:result.items,breadcrumbs:root.breadcrumbs,offset:result.offset,total:result.total)
                    }
                    let result=try await session.page(in:visit.folder,offset:visit.offset,filter:visit.query,symbolTolerant:symbols,sorting:visit.order)
                    return .init(items:result.items,breadcrumbs:result.breadcrumbs,offset:result.offset,total:result.total)
                };queryTask=task
                let page=try await task.value;queryTask=nil
                guard !closed,!suspended,pending.token==pageToken,desiredOpen==nil else{continue}
                items=page.items;breadcrumbs=page.breadcrumbs;offset=page.offset;total=page.total;current=true
                if let selected=pending.selected {selection=page.items.contains{$0.id==selected} ? [selected]:[]}
                else if embeddedPresentation != nil {selection=Set(page.items.filter{item in embeddedSelectedPaths.contains{$0.utf8.elementsEqual(item.path.utf8)}}.map(\.id));embeddedSelectedPaths=[]}
                else{selection=[]}
                notice=(summary?.blockedMembers ?? 0)>0 ? "Open a link to inspect its target. Links and special items are for viewing."
                    : publicationUnavailableHelp ?? ArchiveBrowsingGuidance.navigationHint
            }catch{if !closed,pending.token==pageToken{notice=Self.message(error);current=false}}
        }
    }
    private func install(_ visit:Visit) {
        installing=true;query=visit.query;scope=visit.scope;order=visit.order;installing=false
    }
    private func requestPage(_ visit:Visit,selected:TARItemID?=nil,starting:Bool=true) {
        pageToken=UUID();current=false;selection=[];desiredPage = .init(visit:visit,token:pageToken,selected:selected)
        queryTask?.cancel();if starting{start()}
    }
    private func scheduleQuery() {
        contentCheck?.cancel()
        current=false;selection=[];filterWork?.cancel();queryTask?.cancel();desiredPage=nil;pageToken=UUID()
        filterWork=Task{[weak self]in
            do{try await Task.sleep(for:.milliseconds(160))}catch{return}
            self?.applyQuery()
        }
    }
    func applyQuery() {
        filterWork?.cancel(); filterWork = nil
        guard !closed, !suspended, history.indices.contains(historyIndex) else { return }
        guard query.utf8.count <= 128 else {
            notice = "That name search is too long. Try fewer words or characters."; return
        }
        var visit = history[historyIndex]
        if current, visit.query == query, visit.scope == scope, visit.order == order { return }
        visit.query = query; visit.scope = scope; visit.order = order; visit.offset = 0
        history[historyIndex] = visit
        requestPage(visit)
    }
    func order(by value:TARArchiveOrder){guard !closed,!suspended,history.indices.contains(historyIndex)else{return};order=value;scheduleQuery()}
    func openSelection(relativeTo parent: NSWindow? = nil) {
        guard canOpenSelectedMember, let item = selectedMember else { return }
        if let folder=item.folder{visit(folder)}
        else if item.kind.isLink { showMemberProperties(relativeTo: parent) }
        else if canEditSelectedText, settings.editorPreferences.route(forFilename: item.name, command: .ordinaryOpen) == .traverse {
            editSelectedText()
        } else if item.kind == .file { previewSelected() }
    }
    func visit(_ folder:TARFolderID) {
        guard !closed,!suspended,session != nil else{return}
        if embeddedNavigate != nil {
            let token=UUID();pageToken=token;desiredPage=nil;desiredEmbedded=nil
            desiredEmbeddedNavigation=(folder,token);queryTask?.cancel();filterWork?.cancel();start();return
        }
        let value=Visit(folder:folder)
        if historyIndex+1<history.count{history.removeSubrange((historyIndex+1)...)}
        history.append(value);if history.count>128{history.removeFirst()};historyIndex=history.count-1;install(value);requestPage(value)
    }
    func back(){if let embeddedBack{embeddedBack();return};guard canBack else{return};historyIndex-=1;install(history[historyIndex]);requestPage(history[historyIndex])}
    func forward(){if let embeddedForward{embeddedForward();return};guard canForward else{return};historyIndex+=1;install(history[historyIndex]);requestPage(history[historyIndex])}
    func up(){if let embeddedUp{embeddedUp();return};guard canUp,let crumb=scope == .archive ? breadcrumbs.first:breadcrumbs.dropLast().last else{return};visit(crumb.folder)}
    func page(_ forward:Bool) {
        guard current,!busy,history.indices.contains(historyIndex),forward ? hasNext:offset>0 else{return}
        var visit=history[historyIndex];visit.offset=forward ? offset+items.count:max(0,offset-256);history[historyIndex]=visit;requestPage(visit)
    }
    func extract(selected: Bool, presentation: ArchiveExtractionModel.Presentation = .extract) {
        guard selected ? canExtractSelected(presentation: presentation) : canExtract,
              let session, let source, let browser else { return }
        let currentToken=token,currentPage=pageToken,ids=selection
        busy=true
        selectionWork=Task{[self]in
            defer{selectionWork=nil;if work==nil{busy=false}}
            do{
                let members=selected ? try await session.selectionForExtraction(ids):try await session.selectionForWholeExtraction()
                guard permitsEmbeddedAction,!Task.isCancelled,!closed,!suspended,currentToken==token,currentPage==pageToken,
                      !selected || ids==selection,browser.canStartArchiveExtraction else{return}
                if selected {
                    ApplicationArchiveExtraction.shared.showSelection(source: source, from: browser, selection: .tar(members), presentation: presentation)
                }
                else { ApplicationArchiveExtraction.shared.show(source: source, from: browser, tarMembers: members) }
            }catch{if !closed,currentToken==token{notice=Self.message(error)}}
        }
    }
    func stop() {
        if let contentCheck {
            contentCheck.cancel()
            if !closed, !suspended, current {
                notice = "Stopped checking archive contents."
                return
            }
        }
        exportPreparation.stop(); externalExportReady = false; createdMemberToReveal = nil
        token = UUID(); pageToken = UUID()
        desiredOpen = nil; desiredPage = nil; desiredEmbedded = nil; desiredEmbeddedNavigation = nil
        work?.cancel(); readTask?.cancel(); queryTask?.cancel(); filterWork?.cancel(); selectionWork?.cancel()
        textPreview.stop(); current = false
        requiresPreparation = CompressedTARFeature.available && isCompressedSource
        notice = "Stopped. Refresh the archive when you’re ready."
    }
    func suspend(){suspended=true;stop();handedExports.forEach { $0.retireUncalled() };textPreview.prepareForVolumeQuiescence()}
    func resume(){suspended=false;textPreview.resumeAfterVolumeQuiescence();notice="Refresh to read this archive again."}
    func drain()async {
        if let contentCheck { await contentCheck.value }
        if let work{await work.value};if let filterWork{await filterWork.value};if let selectionWork{await selectionWork.value}
        await exportPreparation.drain()
        for export in handedExports { await export.drain() }
        await textPreview.drain();await reader.drain()
        if suspended, let session { await session.close(); self.session=nil }
    }
    func closeAndDrain()async {
        closed=true;stop();handedExports.forEach { $0.retireUncalled() }
        await textPreview.closeAndDrain();await drain();handedExports = []
        if let session{await session.close()};session=nil;source=nil;summary=nil;compressedSummary=nil;items=[];breadcrumbs=[];browser=nil;matching=nil
    }
    static func message(_ error:Error)->String {
        if error is ArchiveMetadataAdmission.Failure{return "Other archives are still opening. Wait briefly, then refresh this archive."}
        if error is CancellationError{return "Stopped. Refresh the archive when you’re ready."}
        guard let failure=error as? TARArchiveFailure else{return ArchiveExtractionModel.message(error)}
        switch failure {
        case .compressed:return "This is a compressed TAR archive. Compressed TAR browsing isn’t available yet. Open it with Archive Utility instead."
        case .malformed:return "This archive is incomplete or damaged. No files were extracted."
        case .unsupported:return "This TAR uses an unsupported entry or format. Links and special items cannot be extracted."
        case .unsafeName,.ambiguousNames:return "Some archive names are unsafe or conflict. No files were extracted."
        case .limited:return "This archive exceeds the current browsing or extraction limits."
        case .changed:return "The archive changed. Refresh it and select the items again."
        case .stopped:return "Stopped. Refresh the archive when you’re ready."
        case .busy:return "The previous archive read is still finishing. Try again shortly."
        case .closed,.invalidSelection:return "That archive selection is no longer available. Refresh and choose it again."
        case .unavailable:return "This archive is unavailable. Check its location and folder access, then try again."
        }
    }
}
