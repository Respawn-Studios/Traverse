import AppKit
import Combine
import FileOperations
@_spi(ApplicationOwnership) import StorageAnalysis
import SwiftUI

enum StoredLocationAction: String, CaseIterable {
    case showInExplorer = "Show in Explorer", properties = "Properties", copyPath = "Copy Path"
    case reviewTrash = "Move to Trash…"

    var availableInCurrentBuild: Bool {
        self != .reviewTrash || NativeLocalProtectionPolicy.analyzerSelectedTrashAvailable
    }
    var unavailableHelp: String? {
        availableInCurrentBuild ? nil
            : "Open this location in Traverse to move it to Trash."
    }
}
enum AnalysisBrowserMode: String, CaseIterable { case browse = "Browse", largest = "Largest Files" }

extension StoredLargestDirectFolders.Folder {
    var recordedLocationLabel: String {
        let relative = String(decoding: relativePath, as: UTF8.self)
        let sourceName: String? = switch source {
        case 1: "Data"
        case 2: "System"
        default: nil
        }
        if relative.isEmpty { return sourceName ?? "Scan Root" }
        return sourceName.map { $0 + "/" + relative } ?? relative
    }
}

/// Native presentation of one result page. Folder navigation reuses stored
/// metadata; it never scans another scope or accumulates the entire hierarchy.
@MainActor
final class PagedAnalysisBrowserModel: ObservableObject {
    enum FileBreakdownPanel {
        case loading(FileBreakdownKind), report(StoredExtensionBreakdown), types(StoredFolderFileTypes), sizes(StoredSizeBreakdown),
             busy(FileBreakdownKind), unavailable(FileBreakdownKind)

        var kind: FileBreakdownKind {
            switch self {
            case .loading(let kind), .busy(let kind), .unavailable(let kind): kind
            case .report: .extensions
            case .types: .fileTypes
            case .sizes: .sizes
            }
        }
    }
    enum FileBreakdownKind: String {
        case extensions = "Extension Breakdown", fileTypes = "File Type Breakdown", sizes = "Size Breakdown"
    }
    enum FolderRankingScope: String, CaseIterable {
        case topLevel = "Top Level", directFiles = "Direct Files"
    }
    enum FolderRankingPanel {
        case loading, topLevel(StoredAnalysisBreakdown), directFiles(StoredLargestDirectFolders), busy, unavailable
    }
    struct FolderRankLocation: Equatable {
        let id: UInt64
        let title: String
        let recordedPath: String?
    }
    struct RankedFolderTile {
        enum Target: Equatable { case folder(UInt64), directFiles }
        let target: Target?
        let slice: StorageChartSlice
    }
    struct RankedFolderBreakdownSelection: Equatable {
        let folder: UInt64
        let title: String
        let presentation: UUID
        let directFilesOnly: Bool
    }
    struct Location {
        let id: UInt64, title: String, cursor: UInt64
        let previous: [UInt64]
    }
    @Published private(set) var rows: [StoredAnalysisRow] = []
    @Published private(set) var title: String
    @Published private(set) var loading = false
    @Published private(set) var message = ""
    @Published private(set) var canRetryPage = false
    @Published private(set) var ancestors: [Location] = []
    @Published private(set) var cursor: UInt64 = 0
    @Published private(set) var selectedID: UInt64?
    @Published private(set) var pagePresentation = UUID()
    @Published private(set) var mode = AnalysisBrowserMode.browse
    @Published private(set) var largestMetric = AnalysisLargestFileMetric.logical
    @Published private(set) var largestFileType: AnalysisFileType?
    @Published private(set) var largestFileExtension: AnalysisFileExtension?
    @Published private(set) var largestFilenameQuery: AnalysisFilenameQuery?
    @Published private(set) var largestMinimumBytes: UInt64?
    @Published private(set) var largestSizeBand: AnalysisFileSizeBand?
    @Published private(set) var largestDirectOnly = false
    @Published private(set) var showsExpandedLargestFiles = false
    @Published private(set) var fileBreakdownPanel: FileBreakdownPanel?
    private(set) var fileBreakdownPresentation = UUID()
    @Published private(set) var rankedFolderBreakdownSelection: RankedFolderBreakdownSelection?
    @Published private(set) var folderRankingPanel: FolderRankingPanel?
    @Published private(set) var showsFolderRanking = false
    @Published private(set) var folderRankingScope: FolderRankingScope = .topLevel
    @Published private var folderRankingTrail: [FolderRankLocation] = []
    @Published private(set) var folderRankingMetric = AnalysisLargestFileMetric.logical
    @Published private(set) var folderRankingType: AnalysisFileType?
    @Published private(set) var folderRankingFileExtension: AnalysisFileExtension?
    @Published private(set) var showsExpandedDirectFolders = false
    @Published var showsLargestMap = false
    #if DEBUG
    var largestToolbarIsStackedForVerification: Bool?
    var beforeBusyReadRetryForVerification: (() -> Void)?
    #endif
    var allowsPageMotion: () -> Bool = { true }
    var pageMotionMode: () -> BrowserMotionMode = { .full }
    @Published private(set) var actionRunning = false
    @Published private(set) var actionMessage = ""
    @Published var operationFeedback: AnalysisOperationFeedback?
    private var observedRows: [StoredAnalysisRow] = []
    private var displayedPageScope: (mode: AnalysisBrowserMode, node: UInt64, directOnly: Bool)?
    private var largestFileInfo: [UInt64: StoredLargestFile] = [:]
    private var largestCounts: (known: UInt64, unknown: UInt64, measuredBytes: UInt64?, metric: AnalysisLargestFileMetric)?
    private struct RankingKey: Equatable {
        let folder: UInt64
        let metric: AnalysisLargestFileMetric
        let type: AnalysisFileType?
        let fileExtension: AnalysisFileExtension?
        let filename: AnalysisFilenameQuery?
        let minimum: UInt64?
        let sizeBand: AnalysisFileSizeBand?
        let direct: Bool
    }
    /// One expanded page from this stored view is also its exact 32-row prefix.
    private var expandedRanking: (key: RankingKey, value: StoredLargestFiles)?
    private let rootTitle: String
    private struct BrowsePosition { let location: Location; let ancestors: [Location] }
    private var browsePosition: BrowsePosition?
    private var knownTrashes: [UUID: UInt64] = [:]
    private var changeObservation: AnyCancellable?
    private weak var changeBrowser: BrowserViewController?
    private weak var changeEngine: RecoverableFileOperations?
    @Published private(set) var sortOrder = StoredAnalysisSortOrder.nameAscending
    @Published private var nextPageAvailable = false
    private let sortedPagesAvailable: Bool
    private let maximumFolderDepth: Int
    private(set) var sortGeneration = UUID()
    var onLocationAction: ((StorageAnalysisResult, UInt64, StoredLocationAction, @escaping (String) -> Void) -> Void)?
    var onCancelLocationAction: ((UUID) -> Void)?
    var onRankSelectedFolder: ((UInt64, UUID) -> Void)?
    var onOpenRankedFolder: (() -> Void)?
    private var node: UInt64 = 0
    private var previous: [UInt64] = []
    private var result: StorageAnalysisResult?
    // The presentation owner retains a recorded view. Queries retain it only
    // until their actual return; this model cannot prolong its authority.
    private weak var readView: (any AnalysisStoredReadView)?
    private var request: Task<Void, Never>?
    private var fileBreakdownRequest: Task<Void, Never>?
    private var folderRankingRequest: Task<Void, Never>?
    private var folderRankingRevision = UUID()
    private var lastFolderRanking: (panel: FolderRankingPanel, metric: AnalysisLargestFileMetric, root: UInt64, scope: FolderRankingScope)?
    private var locationActionID: UUID?
    private var folderRankingNeedsRead = false
    private var token = UUID()
    private var pending: (node: UInt64, cursor: UInt64, order: StoredAnalysisSortOrder, mode: AnalysisBrowserMode,
                          metric: AnalysisLargestFileMetric, fileType: AnalysisFileType?, fileExtension: AnalysisFileExtension?,
                          filenameQuery: AnalysisFilenameQuery?, minimumBytes: UInt64?, sizeBand: AnalysisFileSizeBand?,
                          directOnly: Bool, expanded: Bool)?
    private var closed = false
    private(set) var hasRequestedPage = false
    let metadataPolicy: AnalysisMetadataPolicy
    var canGoBack: Bool { !previous.isEmpty }
    var hasNext: Bool { nextPageAvailable }
    var canSort: Bool { !closed && readView != nil && sortedPagesAvailable && mode == .browse }
    var canChooseLargest: Bool { !closed && readView?.supportsLargestFiles == true }
    var canFilterLargestByExtension: Bool { canChooseLargest && readView?.supportsLargestFilesByExtension == true }
    var canFilterWithoutSupportedExtension: Bool { canFilterLargestByExtension && readView?.supportsFilesWithoutSupportedExtension == true }
    var canFilterLargestByName: Bool { canChooseLargest && readView?.supportsLargestFilesByName == true }
    var canFilterLargestByMinimumSize: Bool { canChooseLargest && readView?.supportsLargestFilesByMinimumSize == true }
    var canCombineLargestFilters: Bool { canChooseLargest && readView?.supportsCombinedLargestFilters == true }
    var offersExtensionBreakdown: Bool { canFilterLargestByExtension && readView?.supportsExtensionBreakdown == true }
    var offersFileTypeBreakdown: Bool { canChooseLargest && readView?.supportsFolderFileTypes == true }
    var canRankDirectFiles: Bool { readView?.supportsLargestDirectFolders == true }
    var canFilterFolderRankingByExtension: Bool {
        switch folderRankingScope {
        case .topLevel: readView?.supportsTopLevelFolderExtensionFilter == true
        case .directFiles: readView?.supportsLargestFolderExtensionFilter == true
        }
    }
    var canFilterFolderRankingWithoutSupportedExtension: Bool {
        canFilterFolderRankingByExtension && readView?.supportsFilesWithoutSupportedExtension == true
    }
    var canRankFolder: Bool { canChooseLargest && readView?.supportsFolderLargestFiles == true }
    var offersExpandedDirectFolders: Bool {
        guard folderRankingScope == .directFiles, case .directFiles(let report) = displayedFolderRankingPanel else { return false }
        return showsExpandedDirectFolders || report.rankableFolders > UInt64(StoredLargestDirectFolders.standardLimit)
    }
    var folderRankingTypes: [AnalysisFileType] {
        guard canRankFolder, let readView, readView.classificationRevision == .v4,
              folderRankingScope == .topLevel || readView.supportsLargestFolderTypeFilter else { return [] }
        return readView.classificationRevision.fileTypes
    }
    private var activeFolderRankingType: AnalysisFileType? {
        folderRankingTypes.isEmpty ? nil : folderRankingType
    }
    var offersExpandedRanking: Bool {
        readView?.supportsExpandedLargestFiles == true
            && (showsExpandedLargestFiles || (largestCounts?.known ?? 0) > StoredLargestFiles.standardLimit)
    }
    var largestFileLimit: Int { showsExpandedLargestFiles ? StoredLargestFiles.expandedLimit : StoredLargestFiles.standardLimit }
    var folderRankingPresentation: UUID { folderRankingRevision }
    var folderRankingRoot: FolderRankLocation? { folderRankingTrail.last }
    var folderRankingScopeLabel: String? {
        guard let folder = folderRankingRoot else { return nil }
        return folder.recordedPath ?? folderRankingTrail.map(\.title).joined(separator: " › ")
    }
    var previousRankedFolder: FolderRankLocation? { folderRankingTrail.dropLast().last }
    private var previousFolderRanking: (panel: FolderRankingPanel, metric: AnalysisLargestFileMetric)? {
        guard case .loading = folderRankingPanel, let lastFolderRanking,
              lastFolderRanking.root == (folderRankingRoot?.id ?? 0), lastFolderRanking.scope == folderRankingScope else { return nil }
        return (lastFolderRanking.panel, lastFolderRanking.metric)
    }
    var showsPreviousFolderRanking: Bool { previousFolderRanking != nil }
    var displayedFolderRankingPanel: FolderRankingPanel? { previousFolderRanking?.panel ?? folderRankingPanel }
    var displayedFolderRankingMetric: AnalysisLargestFileMetric { previousFolderRanking?.metric ?? folderRankingMetric }
    var displayedFolderRankingType: AnalysisFileType? {
        switch displayedFolderRankingPanel {
        case .topLevel(let report):
            guard case .filtered(_, .fileTypes, let key) = report.filter, let value = Int(exactly: key) else { return nil }
            return AnalysisFileType(rawValue: value)
        case .directFiles(let report): return report.fileType
        default: return nil
        }
    }
    var displayedFolderRankingExtension: AnalysisFileExtension? {
        switch displayedFolderRankingPanel {
        case .topLevel(let report): report.fileExtension
        case .directFiles(let report): report.fileExtension
        default: nil
        }
    }
    var folderRankingTiles: [RankedFolderTile] {
        let groups: [(target: RankedFolderTile.Target?, title: String, value: StoredAnalysisValue)]
        switch displayedFolderRankingPanel {
        case .topLevel(let report):
            groups = report.rows.map { row in
                if let folder = row.folder { return (.folder(folder), row.title, row.value) }
                return (canOpenDirectFilesFromFolderRanking ? .directFiles : nil, row.title, row.value)
            } + [(nil, "Other top-level folders", report.remainder)]
        case .directFiles(let report):
            groups = report.folders.map { folder in
                let label = folder.id == 0 ? rootTitle : folder.recordedLocationLabel
                return (.folder(folder.id), label, folder.value)
            } + [(nil, "Other folders", report.remainder)]
        default:
            return []
        }
        let metric = displayedFolderRankingMetric
        let actionable = !showsPreviousFolderRanking
        return groups.enumerated().compactMap { index, group in
            let amount = group.value.bytes[metric.byteMetric]
            guard let bytes = amount.knownBytes, bytes > 0, !amount.overflowed else { return nil }
            let name: String, tint: StorageChartTint
            if case .folder(let id)? = group.target {
                name = "folder-\(id)"
                tint = index == 0 ? .hex(0x8E5CE8) : StorageChartPalette.candidates[index]
            } else {
                name = "aggregate-\(index)"
                tint = .hex(0x667085)
            }
            let slice = StorageChartSlice(id: name, title: group.title,
                amount: storageMetricText(amount, files: group.value.counts.regularFiles), bytes: bytes,
                canOpen: actionable && group.target != nil, tint: tint)
            return .init(target: group.target, slice: slice)
        }
    }
    var canRankSelectedFolder: Bool {
        canRankFolder && mode == .browse && !loading && !actionRunning && selectedRow?.kind == .directory
    }
    var isRankingFolder: Bool { mode == .largest && (node != 0 || largestDirectOnly) }
    var largestFileTypes: [AnalysisFileType] {
        canChooseLargest && readView?.classificationRevision == .v4 ? AnalysisClassificationRevision.v4.fileTypes : []
    }
    var readViewID: UUID? { readView?.viewID }
    var catalogID: UUID? { readView?.catalogID }
    func recordedFolder(_ id: UInt64) -> String { largestFileInfo[id]?.recordedFolder ?? "" }
    func unfilteredExtension(of id: UInt64) -> AnalysisFileExtension? {
        guard mode == .largest, canFilterLargestByExtension, !loading, !actionRunning,
              let suffix = largestFileInfo[id]?.fileExtension, suffix != largestFileExtension else { return nil }
        return suffix
    }
    func rankSelectedExtension(_ id: UInt64, presentation: UUID) {
        guard pagePresentation == presentation, selectedID == id,
              let suffix = unfilteredExtension(of: id) else { return }
        changeLargestFileExtension(suffix)
    }
    func unfilteredType(of id: UInt64) -> AnalysisFileType? {
        guard mode == .largest, !loading, !actionRunning, !showsFolderRanking,
              readView?.classificationRevision == .v4, let file = largestFileInfo[id] else { return nil }
        let type = file.classifiedType(in: .v4)
        return type == largestFileType ? nil : type
    }
    func rankSelectedType(_ id: UInt64, presentation: UUID) {
        guard pagePresentation == presentation, selectedID == id, let type = unfilteredType(of: id) else { return }
        changeLargestFileType(type)
    }
    func containingFolderForRanking(_ id: UInt64) -> (id: UInt64, title: String)? {
        guard mode == .largest, canRankFolder, !loading, !actionRunning, !showsFolderRanking,
              let folder = largestFileInfo[id]?.containingFolder, folder.id != node else { return nil }
        return folder
    }
    func rankSelectedContainingFolder(_ id: UInt64, presentation: UUID) {
        guard pagePresentation == presentation, selectedID == id,
              let folder = containingFolderForRanking(id) else { return }
        rank(folder: folder.id, title: folder.title, type: largestFileType, fileExtension: largestFileExtension,
             filenameQuery: largestFilenameQuery, minimumBytes: largestMinimumBytes, sizeBand: largestSizeBand, metric: largestMetric)
    }
    var largestMeasuredShare: (shown: UInt64, total: UInt64)? {
        largestMeasuredShare(for: rows[...])
    }
    var offersLargestShare: Bool { mode == .largest && (largestCounts?.measuredBytes ?? 0) > 0 }
    var displayedLargestMetric: AnalysisLargestFileMetric { largestCounts?.metric ?? largestMetric }
    var tableAccessibilityLabel: String {
        if loading {
            if rows.isEmpty { return "Loading recorded observations." }
            return mode == .largest ? "Previous Largest Files ranking while the new ranking loads."
                : "Previous stored page while the requested page loads."
        }
        return mode == .largest ? "Largest observed file names in \(title), at most \(largestFileLimit)."
            : "Stored storage-analysis page, at most 256 items. Double-click a folder to inspect it."
    }

    func measuredShare(for row: StoredAnalysisRow) -> String? {
        guard offersLargestShare,
              let fraction = AnalysisMeasuredShare.fraction(row.value.bytes[displayedLargestMetric.byteMetric].knownBytes,
                  of: largestCounts?.measuredBytes) else { return nil }
        return AnalysisMeasuredShare.percentage(fraction)
    }

    var largestMapRows: ArraySlice<StoredAnalysisRow> {
        largestCounts == nil ? [] : rows.prefix(StoredLargestFiles.standardLimit)
    }
    var largestMapShare: (shown: UInt64, total: UInt64)? {
        largestMeasuredShare(for: largestMapRows)
    }
    private func largestMeasuredShare(for displayedRows: ArraySlice<StoredAnalysisRow>) -> (shown: UInt64, total: UInt64)? {
        guard mode == .largest, let total = largestCounts?.measuredBytes, total > 0 else { return nil }
        var shown: UInt64 = 0
        for row in displayedRows {
            guard let bytes = row.value.bytes[displayedLargestMetric.byteMetric].knownBytes, bytes <= total - shown else { return nil }
            shown += bytes
        }
        return (shown, total)
    }
    var hasWork: Bool { request != nil || fileBreakdownRequest != nil || folderRankingRequest != nil }
    var selectedRow: StoredAnalysisRow? { rows.first { $0.id == selectedID } }
    var canActOnSelection: Bool {
        !closed && !loading && !actionRunning && result?.supportsStoredLocations == true
            && selectedRow.map { $0.kind == .directory || $0.kind == .regularFile } == true && onLocationAction != nil
    }
    func canAct(_ action: StoredLocationAction) -> Bool {
        action.availableInCurrentBuild && canActOnSelection && (action != .reviewTrash || knownTrashes.count < 1024)
    }
    /// Presentation only: the caller has already verified this exact operation.
    /// Never changes a stored observation or supplies mutation authority.
    func recordTrash(node: UInt64, recordID: UUID, browser: BrowserViewController, engine: RecoverableFileOperations) {
        guard !closed, knownTrashes.count < 1024, changeEngine == nil || changeEngine === engine else { return }
        knownTrashes[recordID] = node
        changeBrowser = browser; changeEngine = engine
        if changeObservation == nil {
            changeObservation = browser.operationCoordinator.objectWillChange.sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.reconcileKnownUndos() }
            }
        }
        applyKnownChanges()
    }
    func recordUndo(recordID: UUID) {
        guard !closed, knownTrashes.removeValue(forKey: recordID) != nil else { return }
        applyKnownChanges()
    }
    private func reconcileKnownUndos() {
        guard let browser = changeBrowser, browser.recoverableFileOperations === changeEngine else { return }
        for record in browser.recoveryRecords where record.state == "undone" { recordUndo(recordID: record.id) }
    }
    private func applyKnownChanges() {
        let removed = Set(knownTrashes.values)
        rows = observedRows.filter { !removed.contains($0.id) }
        if let selectedID, !rows.contains(where: { $0.id == selectedID }) { self.selectedID = nil }
        guard !loading else { return }
        let changed = observedRows.count - rows.count
        if changed > 0 {
            message = "\(rows.count) shown · \(changed) moved to Trash since analysis · sizes remain recorded"
        } else {
            if mode == .largest, let largestCounts {
                if largestCounts.known == 0, let band = largestSizeBand {
                    message = "No recorded files match the filters in \(band.title)."
                } else if largestCounts.known == 0, let minimum = largestMinimumBytes {
                    let files = largestFileType != nil || largestFileExtension != nil || largestFilenameQuery != nil
                        ? "matching files" : "measured files"
                    message = "No \(files) reach \(FileSizeText.unsigned(minimum))."
                    if largestCounts.unknown > 0 { message += " \(largestCounts.unknown.formatted()) unknown sizes excluded." }
                } else if largestCounts.known == 0 && largestCounts.unknown == 0 {
                    if largestFilenameQuery != nil, largestFileExtension != nil || largestFileType != nil {
                        message = "No recorded files match these filters."
                    } else if let extensionFilter = largestFileExtension {
                        message = extensionFilter.isWithoutSupportedSuffix ? "No observed files lack a supported extension."
                            : "No observed files match \(extensionFilter.displayName)."
                    } else if largestFilenameQuery != nil { message = "No observed filenames match this text." }
                    else if largestFileType != nil { message = "No observed files match this type." }
                    else { message = isRankingFolder ? "No files were observed in this folder." : "No files were observed in this analysis." }
                } else {
                    message = "\(rows.count) largest observed file names · \(largestCounts.known.formatted()) with known sizes"
                        + (largestCounts.unknown > 0 ? " · \(largestCounts.unknown.formatted()) unknown sizes excluded" : "")
                        + ". Shared blocks can overlap; sizes remain recorded."
                }
            } else {
                message = observedRows.isEmpty ? "No child observations in this stored result."
                    : "\(observedRows.count) observed items on this page · folder sizes include recorded descendants"
            }
        }
    }
    var locationActionHelp: String {
        if knownTrashes.count >= 1024 { return "Refresh this analysis before making more selected changes." }
        if !actionMessage.isEmpty { return actionMessage }
        if result == nil { return "These are saved observations. Analyze Again before using actions on current files." }
        if result?.supportsStoredLocations != true { return "Location actions need a supported local APFS result. Stored browsing is still available." }
        return selectedRow == nil ? "Select a file or folder to inspect its current location." : ""
    }

    convenience init(result: StorageAnalysisResult, title: String) {
        self.init(readView: result, liveResult: result, title: title)
    }
    convenience init(recordedView: any AnalysisStoredReadView, title: String) {
        self.init(readView: recordedView, liveResult: nil, title: title)
    }
    private init(readView: any AnalysisStoredReadView, liveResult: StorageAnalysisResult?, title: String) {
        self.result = liveResult; self.readView = readView
        self.title = title; rootTitle = title; metadataPolicy = readView.metadataPolicy
        sortedPagesAvailable = readView.supportsSortedPages
        maximumFolderDepth = readView.maximumStoredHierarchyDepth
    }
    deinit { request?.cancel(); fileBreakdownRequest?.cancel(); folderRankingRequest?.cancel() }
    func close() {
        cancelLocationAction()
        dismissRankingReports()
        operationFeedback?.close(); operationFeedback = nil
        changeObservation = nil; changeBrowser = nil; changeEngine = nil
        knownTrashes.removeAll(); browsePosition = nil
        closed = true; token = UUID(); pending = nil; request?.cancel(); loading = false
        canRetryPage = false
        withdrawDisplayedPage()
        // A closed hosting view may retain its observed model until a later
        // render pass. Release this view's store ownership now; an in-flight
        // query keeps its own handle until actual drain.
        readView = nil; result = nil; expandedRanking = nil
    }
    func waitUntilQueriesDrained() async {
        await request?.value
        await fileBreakdownRequest?.value
        await folderRankingRequest?.value
    }
    func select(_ id: UInt64?) {
        guard !loading || id == nil else { return }
        selectedID = id.flatMap { value in rows.contains(where: { $0.id == value }) ? value : nil }
    }

    func selectFromLargestMap(_ id: UInt64, presentation: UUID) {
        guard mode == .largest, showsLargestMap, !loading, pagePresentation == presentation,
              rows.contains(where: { $0.id == id }) else { return }
        select(id)
    }
    func changeMode(_ mode: AnalysisBrowserMode) {
        guard canChooseLargest, mode != self.mode else { return }
        if mode == .largest {
            rank(folder: 0, title: rootTitle, type: largestFileType, fileExtension: largestFileExtension,
                filenameQuery: largestFilenameQuery, minimumBytes: largestMinimumBytes, sizeBand: largestSizeBand, metric: largestMetric)
            return
        }
        if let position = browsePosition {
            node = position.location.id; title = position.location.title; cursor = position.location.cursor
            previous = position.location.previous; ancestors = position.ancestors; browsePosition = nil
        }
        self.mode = mode; sortGeneration = UUID(); load()
    }
    func changeLargestMetric(_ metric: AnalysisLargestFileMetric) {
        guard canChooseLargest, mode == .largest, metric != largestMetric else { return }
        largestMetric = metric; sortGeneration = UUID(); load()
    }
    func changeLargestFileType(_ type: AnalysisFileType?) {
        guard canChooseLargest, mode == .largest,
              type != largestFileType || largestFileExtension != nil,
              type.map(largestFileTypes.contains) ?? true else { return }
        largestFileType = type; largestFileExtension = nil
        if type != nil, !canCombineLargestFilters { largestFilenameQuery = nil }
        sortGeneration = UUID(); load()
    }
    func changeLargestFileExtension(_ value: AnalysisFileExtension) {
        guard canFilterLargestByExtension, mode == .largest, value != largestFileExtension,
              !value.isWithoutSupportedSuffix || canFilterWithoutSupportedExtension else { return }
        largestFileType = nil; largestFileExtension = value
        if !canCombineLargestFilters { largestFilenameQuery = nil }
        sortGeneration = UUID(); load()
    }
    func changeLargestFilenameQuery(_ value: AnalysisFilenameQuery?) {
        guard canFilterLargestByName, mode == .largest, value != largestFilenameQuery else { return }
        if value != nil, !canCombineLargestFilters { largestFileType = nil; largestFileExtension = nil }
        largestFilenameQuery = value
        sortGeneration = UUID(); load()
    }
    func clearLargestFilters() {
        guard canChooseLargest, mode == .largest,
              largestFilenameQuery != nil || largestFileType != nil || largestFileExtension != nil || largestMinimumBytes != nil || largestSizeBand != nil
        else { return }
        largestFileType = nil; largestFileExtension = nil; largestFilenameQuery = nil; largestMinimumBytes = nil
        largestSizeBand = nil
        sortGeneration = UUID(); load()
    }
    func changeLargestMinimumSize(_ bytes: UInt64?) {
        guard canFilterLargestByMinimumSize, mode == .largest, bytes.map((1...UInt64(Int64.max)).contains) ?? true,
              bytes != largestMinimumBytes else { return }
        largestMinimumBytes = bytes
        sortGeneration = UUID(); load()
    }
    func changeLargestSizeBand(_ band: AnalysisFileSizeBand?) {
        guard offersFileTypeBreakdown, mode == .largest, band != largestSizeBand else { return }
        largestSizeBand = band
        sortGeneration = UUID(); load()
    }
    private func offersBreakdown(_ kind: FileBreakdownKind) -> Bool {
        switch kind {
        case .extensions: offersExtensionBreakdown
        case .fileTypes, .sizes: offersFileTypeBreakdown
        }
    }
    func canShowFileBreakdown(_ kind: FileBreakdownKind) -> Bool {
        offersBreakdown(kind)
            && mode == .largest && !loading && !actionRunning
            && fileBreakdownRequest == nil && !showsFolderRanking
    }

    func showFileBreakdown(_ kind: FileBreakdownKind) {
        guard canShowFileBreakdown(kind) else { return }
        readFileBreakdown(kind, in: node, metric: largestMetric, directFilesOnly: largestDirectOnly)
    }

    func canShowRankedFileBreakdown(_ kind: FileBreakdownKind, folder id: UInt64, presentation: UUID) -> Bool {
        offersBreakdown(kind)
            && showsFolderRanking && !actionRunning && fileBreakdownRequest == nil
            && presentation == folderRankingRevision && rankedFolderTitle(id) != nil
    }

    func showRankedFileBreakdown(_ kind: FileBreakdownKind, folder id: UInt64, presentation: UUID) {
        guard canShowRankedFileBreakdown(kind, folder: id, presentation: presentation), let title = rankedFolderTitle(id) else { return }
        let directFilesOnly = folderRankingScope == .directFiles
        rankedFolderBreakdownSelection = .init(folder: id, title: title, presentation: presentation, directFilesOnly: directFilesOnly)
        readFileBreakdown(kind, in: id, metric: folderRankingMetric, directFilesOnly: directFilesOnly)
    }

    func retryFileBreakdown(presentation: UUID) {
        guard !closed, !actionRunning, fileBreakdownRequest == nil, presentation == fileBreakdownPresentation,
              case .busy(let kind) = fileBreakdownPanel else { return }
        if let ranked = rankedFolderBreakdownSelection {
            showRankedFileBreakdown(kind, folder: ranked.folder, presentation: ranked.presentation)
        } else {
            showFileBreakdown(kind)
        }
    }

    private func readFileBreakdown(_ kind: FileBreakdownKind, in folder: UInt64, metric: AnalysisLargestFileMetric, directFilesOnly: Bool) {
        guard let readView else { return }
        let expected = token, ranked = rankedFolderBreakdownSelection
        let fileType = ranked != nil ? displayedFolderRankingType : largestFileType
        let suffix = ranked != nil ? displayedFolderRankingExtension : largestFileExtension
        let name = ranked == nil ? largestFilenameQuery : nil
        let minimum = ranked == nil ? largestMinimumBytes : nil
        let presentation = UUID()
        fileBreakdownPresentation = presentation
        fileBreakdownPanel = .loading(kind)
        fileBreakdownRequest = Task { [weak self] in
            defer { self?.fileBreakdownRequest = nil }
            let panel: FileBreakdownPanel
            do {
                panel = try await Self.readWhenAvailable(onBusy: { self?.storedReadWasBusy() }) {
                    switch kind {
                    case .extensions:
                        return .report(try await readView.extensionBreakdown(in: folder, metric: metric, directFilesOnly: directFilesOnly))
                    case .fileTypes:
                        return .types(try await readView.folderFileTypes(in: folder, metric: metric, directFilesOnly: directFilesOnly))
                    case .sizes:
                        return .sizes(try await readView.sizeBreakdown(in: folder, metric: metric, directFilesOnly: directFilesOnly,
                            fileType: fileType, fileExtension: suffix, matching: name, minimumBytes: minimum))
                    }
                }
            } catch StorageScanFailure.busy {
                panel = .busy(kind)
            } catch {
                panel = .unavailable(kind)
            }
            guard let self, !Task.isCancelled, !closed, token == expected, readViewID == readView.viewID,
                  rankedFolderBreakdownSelection == ranked, fileBreakdownPresentation == presentation else { return }
            fileBreakdownPanel = panel
        }
    }
    func dismissFileBreakdown() {
        fileBreakdownRequest?.cancel()
        fileBreakdownPresentation = UUID()
        fileBreakdownPanel = nil
        rankedFolderBreakdownSelection = nil
    }
    func setFolderRankingVisible(_ visible: Bool) {
        let shouldShow = visible && canRankFolder
        guard showsFolderRanking != shouldShow else { return }
        showsFolderRanking = shouldShow
        if shouldShow {
            requestFolderRanking()
        } else {
            dismissFileBreakdown()
            cancelLocationAction()
            folderRankingRevision = UUID()
            folderRankingNeedsRead = false
            folderRankingRequest?.cancel()
            lastFolderRanking = nil
            folderRankingPanel = nil
        }
    }
    func changeFolderRankingMetric(_ metric: AnalysisLargestFileMetric) {
        guard showsFolderRanking, folderRankingMetric != metric else { return }
        folderRankingMetric = metric
        requestFolderRanking()
    }
    func toggleExpandedDirectFolders() {
        guard showsFolderRanking, !showsPreviousFolderRanking, offersExpandedDirectFolders else { return }
        showsExpandedDirectFolders.toggle()
        requestFolderRanking()
    }
    func changeFolderRankingType(_ type: AnalysisFileType?) {
        guard showsFolderRanking, folderRankingType != type || folderRankingFileExtension != nil,
              type.map(folderRankingTypes.contains) != false else { return }
        folderRankingType = type
        folderRankingFileExtension = nil
        requestFolderRanking()
    }
    func changeFolderRankingExtension(_ suffix: AnalysisFileExtension, presentation: UUID) {
        guard showsFolderRanking, canFilterFolderRankingByExtension, presentation == folderRankingRevision,
              !suffix.isWithoutSupportedSuffix || canFilterFolderRankingWithoutSupportedExtension,
              folderRankingFileExtension != suffix else { return }
        folderRankingType = nil
        folderRankingFileExtension = suffix
        requestFolderRanking()
    }
    func changeFolderRankingScope(_ scope: FolderRankingScope) {
        guard showsFolderRanking, folderRankingScope != scope, scope != .directFiles || canRankDirectFiles else { return }
        folderRankingScope = scope
        if !canFilterFolderRankingByExtension { folderRankingFileExtension = nil }
        requestFolderRanking()
    }
    func canRankFoldersInside(_ id: UInt64, presentation: UUID) -> Bool {
        canRankDirectFiles && !actionRunning && id != 0 && !folderRankingTrail.contains(where: { $0.id == id })
            && presentation == folderRankingRevision && rankedFolderTitle(id) != nil
    }
    func rankFoldersInside(_ id: UInt64, presentation: UUID) {
        guard canRankFoldersInside(id, presentation: presentation), let title = rankedFolderTitle(id) else { return }
        let recordedPath: String? = if case .directFiles(let report) = folderRankingPanel {
            report.folders.first { $0.id == id }?.recordedLocationLabel
        } else { nil }
        folderRankingTrail.append(.init(id: id, title: title, recordedPath: recordedPath))
        folderRankingScope = .directFiles
        requestFolderRanking()
    }
    func rankFoldersBack(presentation: UUID) {
        guard showsFolderRanking, !actionRunning, presentation == folderRankingRevision, previousRankedFolder != nil else { return }
        folderRankingTrail.removeLast()
        requestFolderRanking()
    }
    func rankFoldersEverywhere() {
        guard showsFolderRanking, folderRankingRoot != nil else { return }
        folderRankingTrail.removeAll()
        requestFolderRanking()
    }

    var canCopyFolderRanking: Bool {
        guard !closed, showsFolderRanking, rankedFolderBreakdownSelection == nil, !actionRunning else { return false }
        switch folderRankingPanel {
        case .topLevel(let report): return report.value.counts.regularFiles > 0
        case .directFiles(let report): return !report.folders.isEmpty
        default: return false
        }
    }

    var canCopyFileRanking: Bool {
        !closed && mode == .largest && !showsFolderRanking && !loading && !actionRunning && largestCounts != nil && !rows.isEmpty
    }

    var canCopyFileBreakdown: Bool {
        guard !closed, !actionRunning else { return false }
        switch fileBreakdownPanel {
        case .report(.exact), .types, .sizes: return true
        default: return false
        }
    }

    func copyFileBreakdown(presentation: UUID, to pasteboard: NSPasteboard = .general) {
        guard canCopyFileBreakdown, presentation == fileBreakdownPresentation, let panel = fileBreakdownPanel else { return }
        let ranked = rankedFolderBreakdownSelection
        let metric = ranked == nil ? largestMetric : folderRankingMetric
        let direct = ranked?.directFilesOnly ?? largestDirectOnly
        let folder = StorageScanPresentation.reportName(ranked?.title ?? title)
        let scopeTitle = if ranked == nil && node == 0 {
            direct ? "Directly in the scan root" : "Entire scan"
        } else { (direct ? "Directly in " : "Across ") + folder }
        var scope = [scopeTitle]
        let total: StoredExtensionBreakdown.Totals
        var rows: [(String, StoredExtensionBreakdown.Totals)]
        switch panel {
        case .report(.exact(let report)):
            total = report.total
            rows = report.rows.map { ("." + $0.fileExtension.value, $0.totals) }
            rows.append(("Other extensions", report.remainingExtensions))
            rows.append(("No supported extension", report.withoutExtension))
        case .types(let report):
            total = report.total
            rows = report.rows.map { ($0.type.title, $0.totals) }
        case .sizes(let report):
            total = report.total
            rows = report.rows.map { ($0.band.title, $0.totals) }
            rows.append(("Size unavailable", report.unmeasured))
            if report.usesFilters {
                let type = ranked == nil ? largestFileType : displayedFolderRankingType
                let suffix = ranked == nil ? largestFileExtension : displayedFolderRankingExtension
                if let suffix { scope.append(suffix.isWithoutSupportedSuffix ? suffix.displayName : "Extension " + suffix.displayName) }
                else if let type { scope.append(type.title) }
                if ranked == nil, let query = largestFilenameQuery { scope.append("Name contains \(StorageScanPresentation.reportName(query.value))") }
                if ranked == nil, let minimum = largestMinimumBytes { scope.append("At least \(minimum) bytes") }
            }
        default: return
        }
        func summary(_ value: StoredExtensionBreakdown.Totals) -> String {
            let count = value.names == 1 ? "1 name" : "\(value.names) names"
            let bytes = value.names == value.unknown && value.unknown > 0 ? "Size unavailable" : "\(value.knownBytes) measured bytes"
            let unknown = value.unknown > 0 ? " · \(value.unknown) without recorded size" : ""
            return "\(count) · \(bytes)\(unknown)"
        }
        var lines = [panel.kind.rawValue + " · " + metric.title, scope.joined(separator: " · "), "Total · " + summary(total)]
        if metric == .allocated { lines.append("Hard links and shared blocks can overlap across files.") }
        lines += rows.filter { $0.1.names > 0 }.map { "• \($0.0) · \(summary($0.1))" }
        publishAnalysisReport(lines, success: "Breakdown copied.", to: pasteboard)
    }

    func copyFileRanking(presentation: UUID, to pasteboard: NSPasteboard = .general) {
        guard canCopyFileRanking, presentation == pagePresentation, let counts = largestCounts else { return }
        let size = counts.metric == .logical ? "Logical Size" : "Allocated Size"
        let scope = if node == 0 { largestDirectOnly ? "Directly in the scan root" : "Entire scan" }
            else { (largestDirectOnly ? "Directly in " : "Across ") + StorageScanPresentation.reportName(title) }
        let type = largestFileExtension.map { $0.isWithoutSupportedSuffix ? $0.displayName : "Extension " + $0.displayName }
            ?? largestFileType?.title ?? "All File Types"
        var filters = [scope, type]
        if let query = largestFilenameQuery { filters.append("Name contains \(StorageScanPresentation.reportName(query.value))") }
        if let minimum = largestMinimumBytes { filters.append("At least \(minimum) bytes") }
        if let band = largestSizeBand { filters.append(band.title) }
        var lines = ["Largest Files · \(size)", filters.joined(separator: " · "),
                     "\(rows.count) of \(counts.known) files with recorded size"]
        if counts.unknown > 0 { lines.append("\(counts.unknown) without recorded size") }
        if let share = largestMeasuredShare {
            lines.append("\(share.shown) of \(share.total) measured bytes shown")
        }
        if counts.metric == .allocated { lines.append("Hard links and shared blocks can overlap across files.") }
        for row in rows {
            guard let file = largestFileInfo[row.id], let amount = row.value.bytes[counts.metric.byteMetric].knownBytes else { return }
            let location = StorageScanPresentation.reportName(file.recordedFolder + " / " + row.title)
            let measured = measuredShare(for: row).map { " · \($0)" } ?? ""
            lines.append("• \(location) · \(amount) measured bytes\(measured)")
        }
        publishAnalysisReport(lines, success: "File ranking copied.", to: pasteboard)
    }

    func copyFolderRanking(presentation: UUID, to pasteboard: NSPasteboard = .general) {
        guard canCopyFolderRanking, presentation == folderRankingRevision else { return }
        let all: StoredAnalysisValue
        var rows: [(title: String, value: StoredAnalysisValue)]
        switch folderRankingPanel {
        case .topLevel(let report):
            all = report.value
            rows = report.rows.map { ($0.title, $0.value) }
            rows.append(("Other top-level folders", report.remainder))
        case .directFiles(let report):
            all = report.total
            rows = report.folders.map { ($0.recordedLocationLabel, $0.value) }
            rows.append(("Other folders", report.remainder))
        default: return
        }
        func summary(_ value: StoredAnalysisValue) -> String {
            let size = value.bytes[folderRankingMetric.byteMetric]
            let bytes = size.overflowed ? "Size exceeds the reporting limit"
                : size.knownBytes.map { "\($0) measured bytes" } ?? "Size unavailable"
            let unavailable = size.notReturnedCount + size.failedCount
            let measurement = unavailable == 0 ? "" : " · \(unavailable) without size"
            return "\(bytes) · \(value.counts.regularFiles) files\(measurement)"
        }
        let size = folderRankingMetric == .logical ? "Logical Size" : "Allocated Size"
        let type = displayedFolderRankingExtension.map { $0.isWithoutSupportedSuffix ? $0.displayName : "Extension " + $0.displayName }
            ?? displayedFolderRankingType?.title ?? "All File Types"
        let scope = folderRankingScopeLabel.map { "Within " + StorageScanPresentation.reportName($0) } ?? "Entire scan"
        var lines = ["Largest Folders · \(folderRankingScope.rawValue) · \(size)", "\(scope) · \(type)", "Total · " + summary(all)]
        if folderRankingMetric == .allocated { lines.append("Hard links and shared blocks can overlap across folders.") }
        lines += rows.filter { $0.value.counts.regularFiles > 0 }.map { "• \(StorageScanPresentation.reportName($0.title)) · \(summary($0.value))" }
        publishAnalysisReport(lines, success: "Folder ranking copied.", to: pasteboard)
    }

    private func publishAnalysisReport(_ lines: [String], success: String, to pasteboard: NSPasteboard) {
        if case .text = BrowserClipboard.publish(lines.joined(separator: "\n"), urls: [], to: pasteboard) { actionMessage = success }
        else { actionMessage = "The clipboard could not be updated." }
    }

    func retryFolderRanking(presentation: UUID) {
        guard !closed, showsFolderRanking, !actionRunning, folderRankingRequest == nil,
              presentation == folderRankingRevision, case .busy = folderRankingPanel else { return }
        requestFolderRanking()
    }

    private func requestFolderRanking() {
        dismissFileBreakdown()
        cancelLocationAction()
        folderRankingRevision = UUID()
        folderRankingNeedsRead = true
        folderRankingPanel = .loading
        folderRankingRequest?.cancel()
        pumpFolderRanking()
    }
    private func pumpFolderRanking() {
        guard !closed, showsFolderRanking, folderRankingNeedsRead, folderRankingRequest == nil, let readView else { return }
        folderRankingNeedsRead = false
        let metric = folderRankingMetric, scope = folderRankingScope, expected = folderRankingRevision
        let root = folderRankingRoot?.id ?? 0, type = activeFolderRankingType, expanded = showsExpandedDirectFolders
        let suffix = folderRankingFileExtension
        folderRankingRequest = Task { [weak self] in
            let panel: FolderRankingPanel
            do {
                panel = try await Self.readWhenAvailable(onBusy: { self?.storedReadWasBusy() }) {
                    switch scope {
                    case .topLevel:
                        let target = suffix.map { StoredAnalysisDrillTarget.matchingExtension(folder: root, $0) }
                            ?? type.map { .filtered(folder: root, facet: .fileTypes, key: UInt64($0.rawValue)) }
                            ?? .folder(root)
                        return .topLevel(try await readView.breakdown(target, metric: metric.byteMetric))
                    case .directFiles:
                        let report = if let suffix {
                            try await readView.largestDirectFolders(in: root, metric: metric, matchingExtension: suffix, expanded: expanded)
                        } else if expanded {
                            try await readView.expandedLargestDirectFolders(in: root, metric: metric, matching: type)
                        } else if let type {
                            try await readView.largestDirectFolders(in: root, metric: metric, matching: type)
                        } else { try await readView.largestDirectFolders(in: root, metric: metric) }
                        return .directFiles(report)
                    }
                }
            } catch StorageScanFailure.busy {
                panel = .busy
            } catch {
                panel = .unavailable
            }
            guard let self else { return }
            defer { folderRankingRequest = nil; pumpFolderRanking() }
            guard !Task.isCancelled, !closed, showsFolderRanking, folderRankingRevision == expected,
                  readViewID == readView.viewID else { return }
            switch panel {
            case .topLevel, .directFiles: lastFolderRanking = (panel, metric, root, scope)
            case .loading, .busy, .unavailable: lastFolderRanking = nil
            }
            folderRankingPanel = panel
        }
    }
    func dismissRankingReports() {
        dismissFileBreakdown()
        setFolderRankingVisible(false)
    }
    func rankFiles(fromFolderRanking id: UInt64, presentation: UUID) {
        guard !actionRunning, presentation == folderRankingRevision,
              let title = rankedFolderTitle(id), let onOpenRankedFolder else { return }
        rank(folder: id, title: title, type: activeFolderRankingType, fileExtension: folderRankingFileExtension, metric: folderRankingMetric,
             directOnly: folderRankingScope == .directFiles)
        onOpenRankedFolder()
    }
    var canOpenDirectFilesFromFolderRanking: Bool {
        guard !closed, showsFolderRanking, !actionRunning, canRankDirectFiles, onOpenRankedFolder != nil,
              case .topLevel(let report) = folderRankingPanel else { return false }
        return report.rows.contains { $0.folder == nil && $0.value.counts.regularFiles > 0 }
    }
    func rankDirectFilesFromFolderRanking(presentation: UUID) {
        guard presentation == folderRankingRevision, canOpenDirectFilesFromFolderRanking,
              let onOpenRankedFolder else { return }
        rank(folder: folderRankingRoot?.id ?? 0, title: folderRankingRoot?.title ?? rootTitle, type: activeFolderRankingType,
             fileExtension: folderRankingFileExtension, metric: folderRankingMetric, directOnly: true)
        onOpenRankedFolder()
    }
    private func rankedFolderTitle(_ id: UInt64) -> String? {
        guard showsFolderRanking else { return nil }
        let title: String
        switch folderRankingPanel {
        case .topLevel(let report):
            guard let folder = report.rows.first(where: { $0.folder == id && $0.value.counts.regularFiles > 0 }) else { return nil }
            title = folder.title
        case .directFiles(let report):
            guard let folder = report.folders.first(where: { $0.id == id }) else { return nil }
            title = folder.title ?? (folder.source == 1 ? "Data" : folder.source == 2 ? "System" : rootTitle)
        default: return nil
        }
        return title
    }
    var offersRankedFolderLocations: Bool { !closed && result?.supportsStoredLocations == true && onLocationAction != nil }

    func canActOnRankedFolder(_ id: UInt64, presentation: UUID) -> Bool {
        offersRankedFolderLocations && !actionRunning && presentation == folderRankingRevision && rankedFolderTitle(id) != nil
    }
    func act(_ action: StoredLocationAction, onRankedFolder id: UInt64, presentation: UUID) {
        guard action != .reviewTrash, canActOnRankedFolder(id, presentation: presentation), let result else { return }
        checkLocation(action, node: id, in: result)
    }
    func limitLargestFiles(to fileExtension: AnalysisFileExtension) {
        guard rankedFolderBreakdownSelection == nil, case let .report(.exact(report)) = fileBreakdownPanel,
              canRank(fileExtension, in: report) else { return }
        dismissRankingReports()
        changeLargestFileExtension(fileExtension)
    }
    func limitLargestFiles(to fileExtension: AnalysisFileExtension, in selection: RankedFolderBreakdownSelection) {
        guard rankedFolderBreakdownSelection == selection, selection.presentation == folderRankingRevision,
              rankedFolderTitle(selection.folder) == selection.title, let onOpenRankedFolder,
              case let .report(.exact(report)) = fileBreakdownPanel,
              canRank(fileExtension, in: report) else { return }
        dismissFileBreakdown()
        rank(folder: selection.folder, title: selection.title, type: nil, fileExtension: fileExtension, metric: folderRankingMetric,
             directOnly: selection.directFilesOnly)
        onOpenRankedFolder()
    }
    private func canRank(_ fileExtension: AnalysisFileExtension, in report: StoredExtensionBreakdown.Report) -> Bool {
        if fileExtension.isWithoutSupportedSuffix {
            return canFilterWithoutSupportedExtension && report.withoutExtension.names > report.withoutExtension.unknown
        }
        return report.rows.contains { $0.fileExtension == fileExtension }
    }
    func limitLargestFiles(to type: AnalysisFileType, in selection: RankedFolderBreakdownSelection? = nil) {
        guard case .types(let report) = fileBreakdownPanel,
              report.rows.contains(where: { $0.type == type && $0.totals.names > $0.totals.unknown }),
              rankedFolderBreakdownSelection == selection else { return }
        if let selection {
            guard selection.presentation == folderRankingRevision, rankedFolderTitle(selection.folder) == selection.title,
                  let onOpenRankedFolder else { return }
            dismissFileBreakdown()
            rank(folder: selection.folder, title: selection.title, type: type, metric: folderRankingMetric, directOnly: selection.directFilesOnly)
            onOpenRankedFolder()
        } else {
            dismissRankingReports()
            changeLargestFileType(type)
        }
    }
    func limitLargestFiles(to band: AnalysisFileSizeBand, in selection: RankedFolderBreakdownSelection? = nil) {
        guard case .sizes(let report) = fileBreakdownPanel, report.rows.contains(where: { $0.band == band }),
              rankedFolderBreakdownSelection == selection else { return }
        if let selection {
            guard selection.presentation == folderRankingRevision, rankedFolderTitle(selection.folder) == selection.title,
                  let onOpenRankedFolder else { return }
            dismissFileBreakdown()
            rank(folder: selection.folder, title: selection.title, type: displayedFolderRankingType,
                 fileExtension: displayedFolderRankingExtension, sizeBand: band, metric: folderRankingMetric,
                 directOnly: selection.directFilesOnly)
            onOpenRankedFolder()
        } else {
            dismissRankingReports()
            changeLargestSizeBand(band)
        }
    }
    func rankLargestFiles(of type: AnalysisFileType, metric: AnalysisLargestFileMetric) {
        guard largestFileTypes.contains(type) else { return }
        rank(folder: 0, title: rootTitle, type: type, metric: metric)
    }
    func rankLargestFiles(in folder: UInt64, titled title: String, metric: AnalysisLargestFileMetric) {
        guard canRankFolder, folder != 0 else { return }
        rank(folder: folder, title: title, type: nil, metric: metric)
    }
    func rankSelectedFolder(_ id: UInt64, presentation: UUID) -> Bool {
        guard canRankSelectedFolder, pagePresentation == presentation, let row = selectedRow, row.id == id, id != 0
        else { return false }
        let metric: AnalysisLargestFileMetric = switch sortOrder {
        case .allocatedAscending, .allocatedDescending: .allocated
        default: .logical
        }
        rankLargestFiles(in: row.id, titled: row.title, metric: metric)
        return true
    }
    func rankAllFiles() {
        guard canChooseLargest, isRankingFolder else { return }
        rank(folder: 0, title: rootTitle, type: largestFileType, fileExtension: largestFileExtension,
            filenameQuery: largestFilenameQuery, minimumBytes: largestMinimumBytes, sizeBand: largestSizeBand, metric: largestMetric)
    }
    private func rank(folder: UInt64, title: String, type: AnalysisFileType?, fileExtension: AnalysisFileExtension? = nil,
                      filenameQuery: AnalysisFilenameQuery? = nil, minimumBytes: UInt64? = nil, sizeBand: AnalysisFileSizeBand? = nil,
                      metric: AnalysisLargestFileMetric, directOnly: Bool = false) {
        guard mode != .largest || node != folder || largestFileType != type || largestFileExtension != fileExtension
                || largestFilenameQuery != filenameQuery || largestMinimumBytes != minimumBytes || largestMetric != metric
                || largestSizeBand != sizeBand || largestDirectOnly != directOnly else { return }
        if mode == .browse {
            browsePosition = .init(location: .init(id: node, title: self.title, cursor: cursor, previous: previous), ancestors: ancestors)
        }
        self.mode = .largest; node = folder; self.title = title; cursor = 0; previous = []; ancestors = []
        largestFileType = type; largestFileExtension = fileExtension; largestFilenameQuery = filenameQuery; largestMetric = metric
        largestMinimumBytes = minimumBytes; largestSizeBand = sizeBand
        largestDirectOnly = directOnly
        sortGeneration = UUID(); load()
    }
    func toggleExpandedRanking() {
        guard mode == .largest, offersExpandedRanking, !loading else { return }
        showsExpandedLargestFiles.toggle()
        load()
    }
    func changeSort(_ value: StoredAnalysisSortOrder) {
        guard canSort, value != sortOrder else { return }
        sortOrder = value; sortGeneration = UUID(); cursor = 0; previous = []
        ancestors = ancestors.map { .init(id: $0.id, title: $0.title, cursor: 0, previous: []) }
        load()
    }
    var tableSort: (key: String, ascending: Bool)? {
        if mode == .largest {
            guard canChooseLargest, !showsFolderRanking else { return nil }
            return (largestMetric == .logical ? "logical" : "allocated", false)
        }
        guard canSort else { return nil }
        return switch sortOrder {
        case .nameAscending: ("name", true)
        case .nameDescending: ("name", false)
        case .logicalDescending: ("logical", false)
        case .logicalAscending: ("logical", true)
        case .allocatedDescending: ("allocated", false)
        case .allocatedAscending: ("allocated", true)
        }
    }
    func tableSortPrototype(for key: String) -> NSSortDescriptor? {
        guard ["logical", "allocated"].contains(key) || mode == .browse && key == "name", tableSort != nil else { return nil }
        return NSSortDescriptor(key: key, ascending: key == "name")
    }
    func changeTableSort(key: String, ascending: Bool) {
        if mode == .largest {
            guard !showsFolderRanking else { return }
            if key == "logical" { changeLargestMetric(.logical) }
            else if key == "allocated" { changeLargestMetric(.allocated) }
            return
        }
        switch key {
        case "name": changeSort(ascending ? .nameAscending : .nameDescending)
        case "logical": changeSort(ascending ? .logicalAscending : .logicalDescending)
        case "allocated": changeSort(ascending ? .allocatedAscending : .allocatedDescending)
        default: break
        }
    }
    func act(_ action: StoredLocationAction) {
        guard canAct(action), let result, let row = selectedRow else { return }
        checkLocation(action, node: row.id, in: result)
    }
    private func checkLocation(_ action: StoredLocationAction, node: UInt64, in result: StorageAnalysisResult) {
        let request = UUID()
        locationActionID = request
        actionRunning = true; actionMessage = "Checking the recorded location…"
        onLocationAction?(result, node, action) { [weak self] message in
            guard let self, !self.closed, self.locationActionID == request else { return }
            self.locationActionID = nil
            self.actionRunning = false; self.actionMessage = message
        }
    }
    private func cancelLocationAction() {
        locationActionID = nil
        if actionRunning, let result { onCancelLocationAction?(result.id) }
        actionRunning = false; actionMessage = ""
    }
    func next() {
        // The cursor belongs to the recorded page, even if its tail or every
        // row has since been hidden by a confirmed operation.
        guard !closed, let last = observedRows.last, hasNext, !loading else { return }
        if previous.count == 256 { previous.removeFirst() }
        previous.append(cursor); cursor = last.id; load()
    }
    func back() {
        guard !closed, !loading, let old = previous.popLast() else { return }; cursor = old; load()
    }
    func start() { guard !closed, !loading else { return }; cursor = 0; previous = []; load() }
    func startIfNeeded() {
        guard !hasRequestedPage else { return }
        load()
    }
    func retryPage() {
        guard canRetryPage, !closed, !loading else { return }
        load()
    }
    func open(_ row: StoredAnalysisRow) {
        guard !closed, mode == .browse, rows.contains(where: { $0.id == row.id }), row.kind == .directory, !loading else { return }
        guard ancestors.count < maximumFolderDepth else {
            message = "This result reaches its folder-depth limit here. Scan a smaller folder to explore further."
            return
        }
        ancestors.append(.init(id: node, title: title, cursor: cursor, previous: previous))
        node = row.id; title = row.title; cursor = 0; previous = []; load()
    }
    func up(to index: Int? = nil) {
        guard !closed, !loading, !ancestors.isEmpty else { return }
        let index = index ?? (ancestors.count - 1)
        guard ancestors.indices.contains(index) else { return }
        let old = ancestors[index]; ancestors.removeSubrange(index...)
        node = old.id; title = old.title; cursor = old.cursor; previous = old.previous; load()
    }
    private func withdrawDisplayedPage() {
        displayedPageScope = nil
        observedRows = []
        largestFileInfo = [:]
        largestCounts = nil
        rows = []
    }

    private func load() {
        guard !closed else { return }
        hasRequestedPage = true
        dismissFileBreakdown()
        cancelLocationAction(); selectedID = nil
        canRetryPage = false
        token = UUID(); loading = true
        let directOnly = mode == .largest && largestDirectOnly
        // Keep the previous page while updating metrics or filters within its scope.
        if let displayedPageScope, displayedPageScope != (mode, node, directOnly) { withdrawDisplayedPage() }
        if mode == .largest {
            message = rows.isEmpty ? "Ranking files…" : "Ranking files… Previous ranking shown."
        } else {
            message = rows.isEmpty ? "Loading stored observations…" : "Loading stored observations… Previous page shown."
        }
        nextPageAvailable = false
        pending = (node, cursor, sortOrder, mode, largestMetric, largestFileType, largestFileExtension, largestFilenameQuery,
            largestMinimumBytes, largestSizeBand, directOnly, showsExpandedLargestFiles)
        request?.cancel(); pump()
    }
    private func pump() {
        guard !closed, request == nil, let pending else { return }
        self.pending = nil
        guard let readView else {
            withdrawDisplayedPage()
            loading = false
            nextPageAvailable = false
            message = "This saved analysis is no longer open. Reopen it to continue browsing."
            return
        }
        let token = token
        let rankingKey = RankingKey(folder: pending.node, metric: pending.metric, type: pending.fileType,
            fileExtension: pending.fileExtension, filename: pending.filenameQuery, minimum: pending.minimumBytes,
            sizeBand: pending.sizeBand, direct: pending.directOnly)
        let cached = expandedRanking.flatMap { $0.key == rankingKey ? $0.value : nil }
        request = Task { [weak self] in
            @MainActor func readPage() async throws -> ([StoredAnalysisRow], Bool, StoredLargestFiles?) {
                try Task.checkCancellation()
                if pending.mode == .largest {
                    let page: StoredLargestFiles
                    let classification: AnalysisFileRankingFilter? = if let suffix = pending.fileExtension { .suffix(suffix) }
                        else { pending.fileType.map(AnalysisFileRankingFilter.type) }
                    let metadataFilter = pending.filenameQuery.map(AnalysisFileRankingFilter.name) ?? classification
                    let filter = metadataFilter ?? pending.minimumBytes.map(AnalysisFileRankingFilter.minimumBytes)
                    if let cached { page = cached }
                    else if let band = pending.sizeBand {
                        page = try await readView.largestFiles(in: pending.node, metric: pending.metric, inSizeBand: band,
                            fileType: pending.fileType, fileExtension: pending.fileExtension, matching: pending.filenameQuery,
                            minimumBytes: pending.minimumBytes, direct: pending.directOnly, expanded: pending.expanded)
                    }
                    else if let name = pending.filenameQuery, let classification {
                        page = try await readView.largestFiles(in: pending.node, metric: pending.metric, matching: name,
                            classifiedBy: classification, minimumBytes: pending.minimumBytes, direct: pending.directOnly, expanded: pending.expanded)
                    } else if let minimum = pending.minimumBytes, let metadataFilter {
                        page = try await readView.largestFiles(in: pending.node, metric: pending.metric, filter: metadataFilter,
                            minimumBytes: minimum, direct: pending.directOnly, expanded: pending.expanded)
                    } else if pending.expanded {
                        page = try await readView.expandedLargestFiles(in: pending.node, metric: pending.metric, filter: filter,
                            direct: pending.directOnly)
                    } else if pending.directOnly {
                        page = try await readView.largestDirectFiles(in: pending.node, metric: pending.metric, filter: filter)
                    } else if let minimum = pending.minimumBytes {
                        page = try await readView.largestFiles(in: pending.node, metric: pending.metric, minimumBytes: minimum)
                    } else if let query = pending.filenameQuery {
                        page = try await readView.largestFiles(in: pending.node, metric: pending.metric, matching: query)
                    } else if let extensionFilter = pending.fileExtension {
                        page = try await readView.largestFiles(in: pending.node, metric: pending.metric, fileExtension: extensionFilter)
                    } else {
                        page = try await readView.largestFiles(in: pending.node, metric: pending.metric, fileType: pending.fileType)
                    }
                    let limit = pending.expanded ? StoredLargestFiles.expandedLimit : StoredLargestFiles.standardLimit
                    return (page.files.prefix(limit).map(\.row), false, page)
                } else if readView.supportsSortedPages {
                    let page = try await readView.sortedPage(parent: pending.node, after: pending.cursor, order: pending.order)
                    return (page.rows, page.hasMore, nil)
                } else {
                    let values = try await readView.page(parent: pending.node, after: pending.cursor)
                    return (values, values.count == 256, nil)
                }
            }
            do {
                let (values, more, largest) = try await Self.readWhenAvailable(onBusy: { self?.storedReadWasBusy() }, readPage)
                guard let self else { return }
                if self.token == token, !Task.isCancelled {
                    self.largestFileInfo = [:]; self.largestCounts = nil
                    if let largest {
                        if pending.expanded { self.expandedRanking = (rankingKey, largest) }
                        self.largestFileInfo = Dictionary(uniqueKeysWithValues: largest.files.prefix(values.count).map { ($0.id, $0) })
                        self.largestCounts = (largest.rankableFileNames, largest.unknownSizeFileNames, largest.measuredBytes, pending.metric)
                    }
                    self.displayedPageScope = (pending.mode, pending.node, pending.directOnly)
                    self.observedRows = values; self.nextPageAvailable = more; self.loading = false
                    self.applyKnownChanges()
                    self.pagePresentation = UUID()
                }
            } catch {
                guard let self else { return }
                if self.token == token, !Task.isCancelled {
                    self.withdrawDisplayedPage()
                    self.canRetryPage = (error as? StorageScanFailure) == .busy && self.readViewID == readView.viewID
                    self.message = self.canRetryPage ? "The recorded analysis is busy."
                        : "This page is unavailable. The result may have changed; Analyze Again to refresh."
                    self.loading = false
                }
            }
            guard let self else { return }
            self.request = nil; self.pump()
        }
    }

    private static func readWhenAvailable<Value>(onBusy: @MainActor () -> Void,
                                                 _ read: @MainActor () async throws -> Value) async throws -> Value {
        // A shared catalog reader can still be draining after a selection
        // change or Refresh. Retry only the same checked stored query.
        for delay in [65, 125, 250] {
            try Task.checkCancellation()
            do { return try await read() }
            catch StorageScanFailure.busy {
                onBusy()
                try await Task.sleep(for: .milliseconds(delay))
            }
        }
        try Task.checkCancellation()
        return try await read()
    }

    private func storedReadWasBusy() {
        #if DEBUG
        beforeBusyReadRetryForVerification?()
        #endif
    }
}

struct PagedAnalysisBrowser: View {
    private enum FileFilterField { case filename, suffix, minimumSize }
    @ObservedObject var model: PagedAnalysisBrowserModel
    @State private var editingFilter: FileFilterField?
    @State private var filterDraft = ""
    var body: some View {
        Group {
            if model.showsFolderRanking {
                AnalysisFolderRankingView(model: model)
            } else {
                fileBrowser
            }
        }.onChange(of: model.showsFolderRanking) { _, visible in
            if visible { editingFilter = nil; filterDraft = "" }
        }
        .onChange(of: model.sortGeneration) { _, _ in editingFilter = nil; filterDraft = "" }
    }

    private var fileBrowser: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.mode == .browse {
            HStack {
                Button { model.up() } label: { Image(systemName: "arrow.up") }
                    .help("Parent folder in this analysis").disabled(model.ancestors.isEmpty || model.loading)
                Menu {
                    ForEach(Array(model.ancestors.enumerated()), id: \.offset) { index, item in
                        Button(item.title) { model.up(to: index) }
                    }
                } label: { Text(model.title).lineLimit(1).truncationMode(.middle) }
                .disabled(model.ancestors.isEmpty || model.loading)
                Spacer()
                if model.canSort {
                    Picker("Sort", selection: Binding(get: { model.sortOrder }, set: { model.changeSort($0) })) {
                        ForEach(StoredAnalysisSortOrder.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.labelsHidden().frame(width: 190)
                        .help("Sort this whole stored folder. Unknown sizes come last; partial sizes are known subtotals. Names use exact stored order.")
                }
                DelayedActivityIndicator(active: model.loading, label: "Loading stored observations")
                Button("First") { model.start() }.disabled(model.cursor == 0 || model.loading)
                Button("Previous") { model.back() }.disabled(!model.canGoBack || model.loading)
                Button("Next") { model.next() }.disabled(!model.hasNext || model.loading)
            }.controlSize(.small)
            } else { rankingToolbar }
            if model.metadataPolicy != .standard {
                Label(model.metadataPolicy.title, systemImage: "externaldrive.badge.checkmark")
                    .interfaceFont(.caption).foregroundStyle(.secondary)
            }
            if model.mode == .largest && model.showsLargestMap {
                Group {
                    if model.loading && model.largestMapRows.isEmpty { Color.clear }
                    else { largestFileMap }
                }.frame(height: InterfaceMetrics.points(154))
            }
            StoredAnalysisTable(rows: model.rows, model: model, selectedID: model.mode == .largest ? model.selectedID : nil)
                .frame(minHeight: 110)
                .accessibilityLabel(model.tableAccessibilityLabel)
            locationActions
            if let feedback = model.operationFeedback { AnalysisOperationFeedbackView(model: feedback) }
            if let share = model.largestMeasuredShare {
                let percent = AnalysisMeasuredShare.percentage(Double(share.shown) / Double(share.total))
                Text("\(percent) of recorded size shown · \(FileSizeText.unsigned(share.shown)) of \(FileSizeText.unsigned(share.total))")
                    .interfaceFont(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("analysis-largest-measured-share")
            }
            HStack {
                Text(model.message).interfaceFont(.caption).foregroundStyle(.secondary).lineLimit(2)
                if model.canRetryPage {
                    Button("Try Again", action: model.retryPage)
                        .controlSize(.small)
                        .help("Retry this recorded page")
                }
            }
        }
    }

    private var locationActions: some View {
        AdaptiveToolColumns(minimumWidth: 650) {
            HStack(spacing: 8) {
                ForEach(StoredLocationAction.allCases.filter(\.availableInCurrentBuild), id: \.self) { action in
                    Button(action.rawValue) { model.act(action) }.disabled(!model.canAct(action))
                        .help(action.rawValue)
                }
            }
        } trailing: {
            HStack(spacing: 8) {
                if model.mode == .browse && model.canRankFolder && model.onRankSelectedFolder != nil {
                    Button("Largest Files in Folder") {
                        if let id = model.selectedID { model.onRankSelectedFolder?(id, model.pagePresentation) }
                    }.disabled(!model.canRankSelectedFolder)
                        .help("Rank the selected folder’s recorded files and their descendants")
                }
                DelayedActivityIndicator(active: model.actionRunning)
                if !model.locationActionHelp.isEmpty {
                    Text(model.locationActionHelp).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }.controlSize(.small).interfaceFont(.caption)
    }

    private var rankingToolbar: some View {
        AdaptiveToolColumns(minimumWidth: 710, onArrangementChanged: rankingToolbarObserver) {
            HStack {
                Text((model.largestDirectOnly ? "Directly in " : "Across ") + model.title + " · up to \(model.largestFileLimit) files")
                    .lineLimit(1).truncationMode(.middle)
                    .interfaceFont(.caption).foregroundStyle(.secondary).help(model.title)
                Spacer(minLength: 4)
                if model.offersExpandedRanking {
                    Button(model.showsExpandedLargestFiles ? "Show 32" : "Show 128") { model.toggleExpandedRanking() }
                        .disabled(model.loading)
                        .help("Change how many of the largest stored files are shown")
                        .accessibilityIdentifier("analysis-largest-expanded")
                }
                if model.isRankingFolder {
                    Button("All Folders") { model.rankAllFiles() }
                        .accessibilityIdentifier("analysis-largest-all-folders")
                }
            }
        } trailing: {
            HStack {
                if !model.largestFileTypes.isEmpty { largestFileFilter }
                Picker("Rank by", selection: Binding(get: { model.largestMetric }, set: { model.changeLargestMetric($0) })) {
                    Text("Logical Size").tag(AnalysisLargestFileMetric.logical)
                    Text("Allocated Size").tag(AnalysisLargestFileMetric.allocated)
                }.labelsHidden()
                    .frame(minWidth: InterfaceMetrics.points(112), maxWidth: InterfaceMetrics.points(160))
                    .help("Allocated size includes reported resource fork storage.")
                Toggle("Map", isOn: $model.showsLargestMap).toggleStyle(.button)
                    .help("Show the ranked files by area")
                    .accessibilityIdentifier("analysis-largest-map-toggle")
                let presentation = model.pagePresentation
                Button {
                    model.copyFileRanking(presentation: presentation)
                } label: {
                    Label("Copy File Ranking", systemImage: "document.on.document")
                }.labelStyle(.iconOnly)
                    .help("Copy the displayed file ranking")
                    .disabled(!model.canCopyFileRanking)
                    .accessibilityIdentifier("analysis-file-rank-copy")
                DelayedActivityIndicator(active: model.loading, label: "Ranking files")
            }
        }.controlSize(.small)
    }

    private var rankingToolbarObserver: ((Bool) -> Void)? {
        #if DEBUG
        { model.largestToolbarIsStackedForVerification = $0 }
        #else
        nil
        #endif
    }

    private var largestFileFilter: some View {
        let classification = model.largestFileExtension?.displayName ?? model.largestFileType?.title
        let filename = model.largestFilenameQuery.map { "Name contains \($0.value)" }
        let size = model.largestMinimumBytes.map { "At least \(FileSizeText.unsigned($0))" }
        let filters = [classification, filename, size, model.largestSizeBand?.title].compactMap { $0 }.joined(separator: " · ")
        let title = filters.isEmpty ? "All Files" : filters
        return Menu {
            if !filters.isEmpty {
                Button("Clear All Filters", action: model.clearLargestFilters)
                Divider()
            }
            if classification != nil {
                Button("Any File Type") { model.changeLargestFileType(nil) }
            }
            ForEach(model.largestFileTypes, id: \.self) { type in
                Button(type.title) { model.changeLargestFileType(type) }
            }
            if model.offersFileTypeBreakdown {
                Divider()
                Button("File Type Breakdown…") { model.showFileBreakdown(.fileTypes) }
                    .disabled(!model.canShowFileBreakdown(.fileTypes))
                Button("Size Breakdown…") { model.showFileBreakdown(.sizes) }
                    .disabled(!model.canShowFileBreakdown(.sizes))
                if model.largestSizeBand != nil { Button("Clear Size Band") { model.changeLargestSizeBand(nil) } }
            }
            if model.canFilterLargestByExtension {
                Divider()
                Button("Filter by Extension…") {
                    model.dismissFileBreakdown()
                    filterDraft = model.largestFileExtension?.value ?? ""
                    editingFilter = .suffix
                }
                if model.offersExtensionBreakdown {
                    Button("Extension Breakdown…") { model.showFileBreakdown(.extensions) }
                        .disabled(!model.canShowFileBreakdown(.extensions))
                }
            }
            if model.canFilterLargestByName {
                Button("Filter by Filename…") {
                    model.dismissFileBreakdown()
                    filterDraft = model.largestFilenameQuery?.value ?? ""
                    editingFilter = .filename
                }
                if filename != nil { Button("Clear Filename Filter") { model.changeLargestFilenameQuery(nil) } }
            }
            if model.canFilterLargestByMinimumSize {
                Menu("Minimum Size") {
                    Button("No Minimum") { model.changeLargestMinimumSize(nil) }
                        .disabled(model.largestMinimumBytes == nil)
                    Divider()
                    ForEach([UInt64(1_000_000), 100_000_000, 1_000_000_000, 10_000_000_000], id: \.self) { bytes in
                        Button(FileSizeText.unsigned(bytes) + " or more") { model.changeLargestMinimumSize(bytes) }
                            .disabled(model.largestMinimumBytes == bytes)
                    }
                    Divider()
                    Button("Custom Minimum…") {
                        model.dismissFileBreakdown()
                        filterDraft = model.largestMinimumBytes.map { String($0) } ?? ""
                        editingFilter = .minimumSize
                    }
                }
            }
        } label: {
            Text(title).lineLimit(1)
        }
        .frame(minWidth: InterfaceMetrics.points(125), maxWidth: InterfaceMetrics.points(225))
        .accessibilityLabel("Filter largest files")
        .accessibilityValue(title)
        .help(title)
        .accessibilityIdentifier("analysis-largest-file-type")
        .popover(isPresented: Binding(get: { editingFilter != nil || model.rankedFolderBreakdownSelection == nil && model.fileBreakdownPanel != nil }, set: { presented in
            if !presented {
                editingFilter = nil
                filterDraft = ""
                if model.rankedFolderBreakdownSelection == nil { model.dismissFileBreakdown() }
            }
        }), arrowEdge: .bottom) {
            if let panel = model.fileBreakdownPanel {
                let presentation = model.fileBreakdownPresentation
                AnalysisFileBreakdownView(panel: panel, folder: model.title + (model.largestDirectOnly ? " · Direct files" : ""), metric: model.largestMetric,
                    canSelectWithoutSupportedSuffix: model.canFilterWithoutSupportedExtension,
                    select: model.limitLargestFiles, selectType: { model.limitLargestFiles(to: $0) },
                    selectBand: { model.limitLargestFiles(to: $0) }, canCopy: model.canCopyFileBreakdown,
                    copy: { model.copyFileBreakdown(presentation: presentation) },
                    retry: { model.retryFileBreakdown(presentation: presentation) }, dismiss: model.dismissFileBreakdown)
            } else if let field = editingFilter { fileFilterEntry(field) }
        }
    }

    private func fileFilterEntry(_ field: FileFilterField) -> some View {
        let name = field == .filename ? AnalysisFilenameQuery(filterDraft) : nil
        let suffix = field == .suffix ? AnalysisFileExtension(filterDraft) : nil
        let minimum = field == .minimumSize ? Self.minimumBytes(from: filterDraft) : nil
        let labels = switch field {
        case .filename: (title: "Filter by Filename", hint: "Find filenames containing this text in the current analysis.",
            name: "Filename contains", example: "Filename contains")
        case .suffix: (title: "Filter by Extension", hint: "Enter one filename extension such as mov or zip.",
            name: "Filename extension", example: "Filename extension")
        case .minimumSize: (title: "Filter by Minimum Size", hint: "Use bytes or a unit such as MB or GiB for the current size column.",
            name: "Minimum file size", example: "1.5 GB")
        }
        return VStack(alignment: .leading, spacing: 10) {
            Text(labels.title).interfaceFont(.headline)
            Text(labels.hint).interfaceFont(.caption)
            TextField(labels.name, text: $filterDraft, prompt: Text(labels.example)).accessibilityLabel(labels.name)
            HStack {
                Spacer()
                Button("Cancel") { editingFilter = nil; filterDraft = "" }.keyboardShortcut(.cancelAction)
                Button("Filter") {
                    if let name { model.changeLargestFilenameQuery(name) }
                    else if let suffix { model.changeLargestFileExtension(suffix) }
                    else if let minimum { model.changeLargestMinimumSize(minimum) }
                    editingFilter = nil
                    filterDraft = ""
                }.keyboardShortcut(.defaultAction).disabled(name == nil && suffix == nil && minimum == nil)
            }
        }.padding(16).frame(width: 290)
    }

    static func minimumBytes(from text: String, locale: Locale = .current) -> UInt64? {
        guard text.utf8.count <= 32 else { return nil }
        let input = text.trimmingCharacters(in: .whitespaces)
        let separator = locale.decimalSeparator ?? "."
        let number = input.prefix { character in
            character.isASCII && character.isNumber || character == "." || String(character) == separator
        }
        let normalized = number.replacingOccurrences(of: separator, with: ".")
        let groups = normalized.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(groups.count), groups.allSatisfy({ part in
            !part.isEmpty && part.utf8.allSatisfy { (48...57).contains($0) }
        }), let amount = Decimal(string: normalized, locale: Locale(identifier: "en_US_POSIX")), amount > 0 else {
            return nil
        }
        let unit = input.dropFirst(number.count).trimmingCharacters(in: .whitespaces).uppercased()
        let multiplier: UInt64
        switch unit {
        case "", "B": multiplier = 1
        case "KB": multiplier = 1_000
        case "MB": multiplier = 1_000_000
        case "GB": multiplier = 1_000_000_000
        case "TB": multiplier = 1_000_000_000_000
        case "KIB": multiplier = 1 << 10
        case "MIB": multiplier = 1 << 20
        case "GIB": multiplier = 1 << 30
        case "TIB": multiplier = 1 << 40
        default: return nil
        }
        var bytes = amount * Decimal(multiplier)
        var wholeBytes = Decimal()
        NSDecimalRound(&wholeBytes, &bytes, 0, .up)
        guard !wholeBytes.isNaN, (Decimal(1)...Decimal(Int64.max)).contains(wholeBytes) else { return nil }
        return NSDecimalNumber(decimal: wholeBytes).uint64Value
    }

    private var largestFileMap: some View {
        let ranked = model.largestMapRows
        let presentation = model.pagePresentation
        var slices = ranked.enumerated().map { index, row in
            let measure = row.value.bytes[model.displayedLargestMetric.byteMetric]
            return StorageChartSlice(id: String(row.id), title: row.title,
                amount: storageMetricText(measure, files: row.value.counts.regularFiles), bytes: measure.knownBytes,
                canOpen: true, tint: index == 0 ? .hex(0x8E5CE8) : StorageChartPalette.candidates[index])
        }
        if let share = model.largestMapShare, share.total > share.shown {
            let remaining = share.total - share.shown
            slices.append(.init(id: "other-measured-files", title: "Other measured files", amount: FileSizeText.unsigned(remaining),
                                bytes: remaining, canOpen: false, tint: .hex(0x667085)))
        }
        let context = if model.loading { "Previous size map. Ranking files." }
            else if model.largestMapShare == nil { "Area by size for up to 32 ranked files. Use the list to select a file." }
            else { "Area by recorded size for up to 32 ranked files and other measured files in this scope. Use the list to select a file." }
        return StorageTileMap(slices: slices, selectedTile: ranked.firstIndex { $0.id == model.selectedID },
            actionHint: "Select file", accessibilityName: context,
            accessibilityID: "analysis-largest-size-map") { index in
            guard ranked.indices.contains(index) else { return }
            model.selectFromLargestMap(ranked[index].id, presentation: presentation)
        }
        .allowsHitTesting(!model.loading)
        .opacity(model.loading ? 0.65 : 1)
    }
}

/// AppKit owns row reuse and selection. Actions defer model changes until the
/// table delegate callback returns, avoiding reentrant SwiftUI Table updates.
private struct StoredAnalysisTable: NSViewRepresentable {
    let rows: [StoredAnalysisRow]
    let model: PagedAnalysisBrowserModel
    let selectedID: UInt64?
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSScrollView {
        let table = StoredAnalysisNativeTable()
        #if DEBUG
        if StoredAnalysisTableProbe.enabled { StoredAnalysisTableProbe.latest = table }
        #endif
        InterfaceMetrics.setRowHeight(table, base: 25); table.style = .plain; table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        for (key, title, width) in [("name", "Name", 320.0), ("logical", "Logical", 125.0),
                                   ("allocated", "Allocated", 125.0), ("share", "Share", 77.0),
                                   ("recorded", "Recorded folder", 280.0), ("files", "Files", 80.0), ("folders", "Folders", 80.0)] {
            let column = NSTableColumn(identifier: .init(key)); column.title = title; column.width = width
            if key == "share" { column.headerToolTip = "Share of measured size in this ranking. Files with unknown sizes are excluded." }
            column.isHidden = key == "share" || key == "recorded"
            column.sortDescriptorPrototype = model.tableSortPrototype(for: key)
            column.minWidth = key == "name" ? 140 : 60; table.addTableColumn(column)
        }
        table.dataSource = context.coordinator; table.delegate = context.coordinator
        table.target = context.coordinator; table.doubleAction = #selector(Coordinator.openFolder(_:))
        table.contextMenu = { [weak owner = context.coordinator] row in owner?.menu(for: row) }
        let scroll = NSScrollView(); scroll.documentView = table
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
        return scroll
    }
    func updateNSView(_ view: NSScrollView, context: Context) {
        guard let table = view.documentView as? NSTableView else { return }
        let owner = context.coordinator
        owner.isUpdatingView = true
        defer { owner.isUpdatingView = false }
        owner.model = model
        let oldIDs = owner.rows.map(\.id), newIDs = rows.map(\.id)
        let newPage = owner.presentation != model.pagePresentation
        owner.presentation = model.pagePresentation
        let changed = oldIDs != newIDs || owner.mode != model.mode
        owner.mode = model.mode
        if let native = table as? StoredAnalysisNativeTable {
            native.configureLargestColumns(model.mode == .largest, metric: model.displayedLargestMetric, showsShare: model.offersLargestShare)
        }
        if model.loading && table.selectedRow >= 0 { table.deselectAll(nil) }
        for column in table.tableColumns {
            let key = column.identifier.rawValue
            column.sortDescriptorPrototype = model.tableSortPrototype(for: key)
        }
        owner.rows = rows
        #if DEBUG
        if StoredAnalysisTableProbe.enabled, let table = table as? StoredAnalysisNativeTable {
            table.installedRowIDsForQualification = rows.map(\.id)
            table.installedPresentationForQualification = model.pagePresentation
        }
        #endif
        if changed {
            // Keep single-row motion on the settled page. A new or pending
            // page replaces the table contents outright.
            let animateChanges = !newPage && !model.loading && model.allowsPageMotion()
                && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            if animateChanges,
               oldIDs.count == newIDs.count + 1,
               let index = oldIDs.firstIndex(where: { !newIDs.contains($0) }),
               oldIDs.enumerated().filter({ $0.offset != index }).map(\.element) == newIDs {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.20 * model.pageMotionMode().durationScale
                    table.removeRows(at: IndexSet(integer: index), withAnimation: .effectFade)
                }
                table.deselectAll(nil)
            } else if animateChanges,
                      newIDs.count == oldIDs.count + 1,
                      let index = newIDs.firstIndex(where: { !oldIDs.contains($0) }),
                      newIDs.enumerated().filter({ $0.offset != index }).map(\.element) == oldIDs {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.20 * model.pageMotionMode().durationScale
                    table.insertRows(at: IndexSet(integer: index), withAnimation: .effectFade)
                }
            } else {
                table.reloadData(); table.enclosingScrollView?.tile()
                (table as? StoredAnalysisNativeTable)?.fitLargestColumns()
                if oldIDs != newIDs && !model.loading { (table as? StoredAnalysisNativeTable)?.revealCurrentRows(model) }
            }
        } else if newPage, model.mode == .largest, !model.loading,
                  let shareColumn = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == "share" }) {
            table.reloadData(forRowIndexes: IndexSet(integersIn: 0..<rows.count), columnIndexes: IndexSet(integer: shareColumn))
        }
        if let sort = model.tableSort {
            let current = table.sortDescriptors.first
            if current?.key != sort.key || current?.ascending != sort.ascending {
                table.sortDescriptors = [NSSortDescriptor(key: sort.key, ascending: sort.ascending)]
            }
        } else if !table.sortDescriptors.isEmpty { table.sortDescriptors = [] }
        if newPage && !model.loading && !rows.isEmpty { table.scrollRowToVisible(0) }
        if model.mode == .largest, !model.loading,
           let selectedIndex = rows.firstIndex(where: { $0.id == selectedID }), table.selectedRow != selectedIndex {
            table.selectRowIndexes(IndexSet(integer: selectedIndex), byExtendingSelection: false)
            table.scrollRowToVisible(selectedIndex)
        }
    }
    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var rows: [StoredAnalysisRow] = []
        var mode = AnalysisBrowserMode.browse
        var presentation: UUID?
        var isUpdatingView = false
        weak var model: PagedAnalysisBrowserModel?
        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !isUpdatingView, let model, model.tableSort != nil,
                  let sort = tableView.sortDescriptors.first, let key = sort.key else { return }
            let generation = model.sortGeneration, ascending = sort.ascending
            DispatchQueue.main.async { [weak model, weak tableView] in
                guard let model, model.sortGeneration == generation, let current = model.tableSort,
                      let tableView, tableView.sortDescriptors.first?.key == key,
                      tableView.sortDescriptors.first?.ascending == ascending else { return }
                if model.mode == .largest, current.key == key, ascending {
                    // A largest-files ranking always runs from largest to smallest.
                    tableView.sortDescriptors = [NSSortDescriptor(key: key, ascending: false)]
                    return
                }
                model.changeTableSort(key: key, ascending: ascending)
            }
        }
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isUpdatingView, let table = notification.object as? NSTableView else { return }
            let selected = rows.indices.contains(table.selectedRow) ? rows[table.selectedRow].id : nil
            let presentation = self.presentation
            DispatchQueue.main.async { [weak model] in
                guard let model, !model.loading, model.pagePresentation == presentation else { return }
                model.select(selected)
            }
        }
        func menu(for index: Int) -> NSMenu? {
            guard rows.indices.contains(index), let model, !model.loading, model.pagePresentation == presentation else { return nil }
            let row = rows[index]
            model.select(row.id)
            let menu = NSMenu(); menu.autoenablesItems = false
            if row.kind == .directory, model.canRankFolder, model.onRankSelectedFolder != nil {
                let item = NSMenuItem(title: "Largest Files in Folder", action: #selector(rankFolder(_:)), keyEquivalent: "")
                item.target = self; item.isEnabled = model.canRankSelectedFolder
                item.representedObject = StoredAnalysisRowIntent(row: row.id, presentation: model.pagePresentation)
                menu.addItem(item)
                menu.addItem(.separator())
            }
            if model.containingFolderForRanking(row.id) != nil {
                let item = NSMenuItem(title: "Largest Files in Containing Folder", action: #selector(rankContainingFolder(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = StoredAnalysisRowIntent(row: row.id, presentation: model.pagePresentation)
                menu.addItem(item)
            }
            if let suffix = model.unfilteredExtension(of: row.id) {
                let item = NSMenuItem(title: "Largest .\(suffix.value) Files", action: #selector(rankExtension(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = StoredAnalysisRowIntent(row: row.id, presentation: model.pagePresentation)
                menu.addItem(item)
            }
            if let type = model.unfilteredType(of: row.id) {
                let item = NSMenuItem(title: "Filter to \(type.title)", action: #selector(rankType(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = StoredAnalysisRowIntent(row: row.id, presentation: model.pagePresentation)
                menu.addItem(item)
            }
            if menu.items.last?.isSeparatorItem == false { menu.addItem(.separator()) }
            for action in StoredLocationAction.allCases where action.availableInCurrentBuild {
                let item = NSMenuItem(title: action.rawValue, action: #selector(performLocation(_:)), keyEquivalent: "")
                item.target = self; item.isEnabled = model.canAct(action)
                // Pin the row and model that originated this menu. Never use
                // the key window, a chart title or another browser selection.
                item.representedObject = StoredLocationMenuIntent(model: model, row: row.id, presentation: model.pagePresentation, action: action)
                menu.addItem(item)
            }
            return menu
        }
        @objc private func rankFolder(_ sender: NSMenuItem) {
            guard let intent = sender.representedObject as? StoredAnalysisRowIntent else { return }
            model?.onRankSelectedFolder?(intent.row, intent.presentation)
        }
        @objc private func rankExtension(_ sender: NSMenuItem) {
            guard let intent = sender.representedObject as? StoredAnalysisRowIntent else { return }
            model?.rankSelectedExtension(intent.row, presentation: intent.presentation)
        }
        @objc private func rankType(_ sender: NSMenuItem) {
            guard let intent = sender.representedObject as? StoredAnalysisRowIntent else { return }
            model?.rankSelectedType(intent.row, presentation: intent.presentation)
        }
        @objc private func rankContainingFolder(_ sender: NSMenuItem) {
            guard let intent = sender.representedObject as? StoredAnalysisRowIntent else { return }
            model?.rankSelectedContainingFolder(intent.row, presentation: intent.presentation)
        }
        @objc private func performLocation(_ sender: NSMenuItem) {
            guard let intent = sender.representedObject as? StoredLocationMenuIntent,
                  intent.model?.selectedID == intent.row, intent.model?.pagePresentation == intent.presentation else { return }
            intent.model?.act(intent.action)
        }
        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard rows.indices.contains(row), let column else { return nil }
            let value = rows[row], key = column.identifier.rawValue
            let text = (tableView.makeView(withIdentifier: column.identifier, owner: nil) as? NSTextField)
                ?? NSTextField(labelWithString: "")
            text.identifier = column.identifier; text.lineBreakMode = .byTruncatingMiddle
            text.font = key == "name" ? .systemFont(ofSize: 12) : .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            switch key {
            case "name": text.stringValue = (value.kind == .directory ? "▸ " : "") + value.title
            case "logical": text.stringValue = value.kind == .regularFile || value.kind == .directory ? storageMetricText(value.value.bytes.dataLogical, files: value.value.counts.regularFiles) : "Not measured"
            case "allocated": text.stringValue = value.kind == .regularFile || value.kind == .directory ? storageMetricText(value.value.bytes.allForkAllocated, files: value.value.counts.regularFiles) : "Not measured"
            case "share": text.stringValue = model?.measuredShare(for: value) ?? "—"
            case "recorded": text.stringValue = model?.recordedFolder(value.id) ?? ""
            case "files": text.stringValue = String(value.value.counts.regularFiles)
            default: text.stringValue = String(value.value.counts.directories)
            }
            text.toolTip = switch key {
            case "recorded": text.stringValue
            case "share": text.stringValue == "—" ? nil : "\(text.stringValue) of measured size in this ranking"
            case "name" where value.kind == .directory: "Double-click to inspect this folder’s stored observations"
            case "name": model?.recordedFolder(value.id)
            default: nil
            }
            return text
        }
        @objc func openFolder(_ sender: NSTableView) {
            guard !isUpdatingView, rows.indices.contains(sender.clickedRow) else { return }
            let row = rows[sender.clickedRow], presentation = presentation
            DispatchQueue.main.async { [weak model] in
                guard let model, model.pagePresentation == presentation else { return }
                model.open(row)
            }
        }
    }
}

private struct StoredAnalysisRowIntent {
    let row: UInt64
    let presentation: UUID
}

@MainActor private final class StoredLocationMenuIntent: NSObject {
    weak var model: PagedAnalysisBrowserModel?
    let row: UInt64
    let presentation: UUID
    let action: StoredLocationAction
    init(model: PagedAnalysisBrowserModel, row: UInt64, presentation: UUID, action: StoredLocationAction) {
        self.model = model; self.row = row; self.presentation = presentation; self.action = action
    }
}

@MainActor final class StoredAnalysisNativeTable: NSTableView {
    var contextMenu: ((Int) -> NSMenu?)?
    private var largestColumns = false
    private var largestMetric: AnalysisLargestFileMetric = .logical
    private var largestHasShare = false
    private var fittingLargest = false
    private var browseWidths: [NSUserInterfaceItemIdentifier: CGFloat] = [:]
    func configureLargestColumns(_ largest: Bool, metric: AnalysisLargestFileMetric, showsShare: Bool) {
        largestMetric = metric; largestHasShare = showsShare
        guard largestColumns != largest else {
            if largest { fitLargestColumns() }
            return
        }
        if largest { browseWidths = Dictionary(uniqueKeysWithValues: tableColumns.map { ($0.identifier, $0.width) }) }
        largestColumns = largest
        columnAutoresizingStyle = largest ? .noColumnAutoresizing : .lastColumnOnlyAutoresizingStyle
        if let scroll = enclosingScrollView { scroll.contentView.scroll(to: .zero); scroll.reflectScrolledClipView(scroll.contentView) }
        if !largest {
            enclosingScrollView?.hasHorizontalScroller = true
            for column in tableColumns {
                column.isHidden = ["recorded", "share"].contains(column.identifier.rawValue)
                if let width = browseWidths[column.identifier] { column.width = width }
            }
            browseWidths = [:]
        } else { fitLargestColumns() }
        needsLayout = true
    }
    override func layout() {
        super.layout()
        fitLargestColumns()
    }
    func fitLargestColumns() {
        guard largestColumns, !fittingLargest, let scroll = enclosingScrollView else { return }
        let width = scroll.contentView.bounds.width
        guard width > 0 else { return }
        fittingLargest = true
        defer { fittingLargest = false }
        let primary = largestMetric == .logical ? "logical" : "allocated"
        let secondary = primary == "logical" ? "allocated" : "logical"
        var desired: [String: CGFloat] = [primary: 96]
        if width >= 525, largestHasShare { desired["share"] = 76 }
        if width >= (desired["share"] == nil ? 455 : 620) { desired[secondary] = 96 }
        let includesPath = width >= 365
        let visibleCount = desired.count + (includesPath ? 2 : 1)
        let spacing = max(0, intercellSpacing.width) * CGFloat(visibleCount) + 2
        let room = width - desired.values.reduce(0, +) - spacing
        let name = includesPath ? min(280, max(140, room * 0.55)) : max(140, room)
        desired["name"] = name
        if includesPath { desired["recorded"] = max(60, room - name) }
        for column in tableColumns {
            let size = desired[column.identifier.rawValue]
            if column.isHidden != (size == nil) { column.isHidden = size == nil }
            if let size, abs(column.width - size) > 0.5 { column.width = size }
        }
        let total = tableColumns.filter { !$0.isHidden }.reduce(spacing) { $0 + $1.width }
        let needsScroller = total - width >= 1 / (window?.backingScaleFactor ?? 1)
        if scroll.hasHorizontalScroller != needsScroller { scroll.hasHorizontalScroller = needsScroller }
    }
    func revealCurrentRows(_ model: PagedAnalysisBrowserModel) {
        guard model.allowsPageMotion(), model.pageMotionMode() != .off else { return }
        layoutSubtreeIfNeeded()
        let visible = rows(in: visibleRect)
        guard visible.location != NSNotFound else { return }
        // Animate only current rows. Headers/materials stay fixed, no outgoing
        // names/bitmap are retained, and visible targets always match input.
        for index in visible.location..<min(numberOfRows, visible.location + min(256, visible.length)) {
            if let row = rowView(atRow: index, makeIfNecessary: false) { ToolContentMotion.reveal(row) }
        }
    }
    #if DEBUG
    var installedRowIDsForQualification: [UInt64] = []
    var installedPresentationForQualification: UUID?
    #endif
    override func menu(for event: NSEvent) -> NSMenu? {
        let index = row(at: convert(event.locationInWindow, from: nil))
        guard index >= 0 else { return nil }
        selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        return contextMenu?(index)
    }
}

#if DEBUG
@MainActor enum StoredAnalysisTableProbe {
    static var enabled = false
    static weak var latest: StoredAnalysisNativeTable?
}
#endif
