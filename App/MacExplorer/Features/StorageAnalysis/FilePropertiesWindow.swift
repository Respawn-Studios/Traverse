import AppKit
@_spi(ApplicationOwnership) import DiskImages
import Combine
import Darwin
import ExplorerCore
import FileOperations
import Foundation
import SwiftUI
@_spi(ApplicationOwnership) import LocalStorage
@_spi(ApplicationOwnership) import StorageAnalysis


/// Retain one controller in the browser. Opening again replaces its selection;
/// closing cancels the pending metadata session and rejects any late completion.
@MainActor
final class FilePropertiesWindowController: NSWindowController, NSWindowDelegate {
    let model: FilePropertiesModel
    let namesEditor: PrivateNamesEditorModel?
    var choosingDiscard = false
    #if DEBUG
    var isChoosingDiscardForVerification: Bool { choosingDiscard }
    #endif

    init(reader: (any FilePropertiesReading)? = nil,
         retainAccess: @escaping @MainActor @Sendable ([URL]) async -> (any Sendable)? = { _ in nil },
         settings: BrowserSettings? = nil,
         namesOwner: ApplicationPrivateNames? = nil,
         fileSystem: LocalFileSystem = .init(activityGate: ApplicationFileActivity.gate),
         diskImageVerificationDirectory: URL? = AppStorageLocations.stateDirectory,
         copyText: ((String) -> Void)? = nil,
         revealInFinder: ((URL) -> Bool)? = nil,
         permitsCloudDownloadRemoval: @escaping @MainActor () -> Bool = { false },
         copyPaths: @escaping ([URL]) -> Void) {
        if let namesOwner, let settings {
            namesEditor = PrivateNamesEditorModel(owner: namesOwner, settings: settings, access: { url in await retainAccess([url]) })
        } else { namesEditor = nil }
        model = FilePropertiesModel(reader: reader ?? FilePropertiesReader(retainAccess: retainAccess),
            analysisAccess: retainAccess, fileSystem: fileSystem, settings: settings,
            diskImageVerificationDirectory: diskImageVerificationDirectory, copyText: copyText,
            revealInFinder: revealInFinder, permitsCloudDownloadRemoval: permitsCloudDownloadRemoval, copyPaths: copyPaths)
        let window = ToolWindowChrome.makeWindow(title: "Properties", size: .init(width: 580, height: 600),
            minimumSize: .init(width: 440, height: 460),
            content: InterfaceHostingController(rootView: FilePropertiesView(model: model, namesEditor: namesEditor)))
        window.acceptsMouseMovedEvents = true
        super.init(window: window)
        window.delegate = self
        ToolWindowChrome.install(in: window, settings: settings)
        namesEditor?.clearNativeUndo = { [weak window] in clearPrivateTextUndo(in: window) }
    }

    required init?(coder: NSCoder) { nil }

    func show(urls: [URL], relativeTo parent: NSWindow? = nil, checkingFolderAvailability: Bool = false,
              cloudFile: FilePropertiesModel.CloudFileCheck? = nil, diskImage: FilePropertiesModel.DiskImageSource? = nil,
              onCloudAvailabilityChanged: ((Set<URL>) -> Void)? = nil) {
        guard !urls.isEmpty, let window else { return }
        update(urls: urls, checkingFolderAvailability: checkingFolderAvailability, cloudFile: cloudFile, diskImage: diskImage,
               onCloudAvailabilityChanged: onCloudAvailabilityChanged)
        if !window.isVisible {
            ToolWindowChrome.position(window, relativeTo: parent)
        }
        window.makeKeyAndOrderFront(nil)
    }

    func update(urls: [URL], checkingFolderAvailability: Bool = false, cloudFile: FilePropertiesModel.CloudFileCheck? = nil,
                diskImage: FilePropertiesModel.DiskImageSource? = nil,
                onCloudAvailabilityChanged: ((Set<URL>) -> Void)? = nil) {
        guard namesEditor?.saving != true else { return }
        if namesEditor?.hasChanges == true, cloudFile != nil || namesEditor?.source != urls.first, let window {
            confirmDiscard(in: window) { [weak self] in
                self?.update(urls: urls, checkingFolderAvailability: checkingFolderAvailability, cloudFile: cloudFile, diskImage: diskImage,
                             onCloudAvailabilityChanged: onCloudAvailabilityChanged)
            }
            return
        }
        model.update(urls: urls, checkingFolderAvailability: checkingFolderAvailability, cloudFile: cloudFile, diskImage: diskImage,
                     onCloudAvailabilityChanged: onCloudAvailabilityChanged)
        updateWindowTitle(urls: urls, cloudFile: cloudFile)
        if cloudFile == nil, urls.count == 1, let first = urls.first {
            if namesEditor?.source != first || (namesEditor?.itemID == nil && namesEditor?.hasChanges != true) { namesEditor?.select(first) }
        } else { namesEditor?.cancel() }
    }

    private func updateWindowTitle(urls: [URL], cloudFile: FilePropertiesModel.CloudFileCheck?) {
        if let cloudFile {
            let name = String(cloudFile.entry.name.singleLineDisplayName.prefix(80))
            window?.title = "\(name) · Cloud Availability"
        } else if urls.count == 1, let first = urls.first {
            let raw = FileManager.default.displayName(atPath: first.path)
            let name = String((raw.isEmpty ? first.lastPathComponent : raw).singleLineDisplayName.prefix(80))
            window?.title = "\(name) · Properties"
        } else if urls.count > 1 {
            window?.title = "\(urls.count) Items · Properties"
        } else {
            window?.title = "Properties"
        }
    }
    func cancel() { namesEditor?.cancel(); model.cancel() }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard namesEditor?.saving != true else { return false }
        guard namesEditor?.hasChanges == true else { return true }
        confirmDiscard(in: sender) { sender.performClose(nil) }; return false
    }
    func confirmDiscard(in window: NSWindow, action: @escaping @MainActor () -> Void) {
        guard !choosingDiscard else { return }; choosingDiscard = true
        let alert = NSAlert(); alert.messageText = "Discard changes to names and labels?"
        alert.informativeText = "The saved description stays unchanged."
        let discard = alert.addButton(withTitle: "Discard Changes")
        discard.hasDestructiveAction = true
        discard.keyEquivalent = ""
        let keep = alert.addButton(withTitle: "Keep Editing")
        keep.keyEquivalent = "\u{1b}"
        alert.window.initialFirstResponder = keep
        Task { [weak self] in
            let response = await alert.beginSheetModal(for: window)
            self?.choosingDiscard = false
            if response == .alertFirstButtonReturn { self?.namesEditor?.cancel(); action() }
        }
    }
    func windowWillClose(_ notification: Notification) {
        window?.title = "Properties"
        cancel()
    }
    func windowDidResignKey(_ notification: Notification) { model.retireCloudFinderReveal() }
    func windowDidBecomeKey(_ notification: Notification) {
        if window?.attachedSheet == nil { model.checkAfterFinderReturn() }
    }
}

struct FilePropertiesView: View {
    @ObservedObject var model: FilePropertiesModel
    var namesEditor: PrivateNamesEditorModel? = nil
    @State private var scrollPosition = ScrollPosition()
    @State private var chartViewport = ChartViewport()
    @State private var confirmingDownloadRemoval: FilePropertiesModel.CloudRemovalReview?

    final class ChartViewport {
        var visibleY: CGFloat = 0
        var pendingY: CGFloat?
    }

    func preserveChartViewport() {
        chartViewport.pendingY = chartViewport.visibleY
        restoreChartViewport()
    }
    func restoreChartViewport() {
        Task { @MainActor in
            await Task.yield() // Let the chart's new SwiftUI layout settle first.
            guard let y = chartViewport.pendingY else { return }
            withTransaction(Transaction(animation: nil)) { scrollPosition.scrollTo(y: y) }
            if !model.chartDrill.loading { chartViewport.pendingY = nil }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                headerIdentity
                Spacer(minLength: 8)
                if model.isWatchingDownloads {
                    Text("Checking iCloud availability…").interfaceFont(.caption).foregroundStyle(.secondary)
                }
                DelayedActivityIndicator(active: model.isLoading || model.isCheckingAvailability,
                    label: model.isCheckingAvailability ? "Checking availability" : nil)
            }.padding(.horizontal, 20).padding(.vertical, 16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if model.isLoading {
                        Text("Reading selected-item metadata…").foregroundStyle(.secondary)
                    } else if let error = model.errorMessage {
                        Text(error).foregroundStyle(.secondary)
                        Button("Retry", action: model.retryMetadata)
                        if model.cloudFile == nil { Button("Review Access…") { ApplicationStorageAnalysis.shared.reviewAccess() } }
                    } else if let file = model.cloudFile {
                        property("Name", file.entry.name)
                        property("Path", file.entry.url.path)
                        if let availability = model.cloudFileAvailability { cloudDetails(availability, isDirectory: false) }
                        else { property("Sync status", "macOS did not report sync status for this file.") }
                    } else if let report = model.report {
                        if model.availabilityCheckFailed {
                            Text("Availability could not be checked. These are the earlier details.")
                                .interfaceFont(.callout).foregroundStyle(.secondary)
                        }
                        if report.selectedCount > 1 { summary(report) }
                        if report.observations.count > 1 {
                            inspectionPicker
                        }
                        driveCapacitySection
                        if model.canAnalyzeStorage { storageSection }
                        else if report.observations.contains(where: { $0.failure != nil }) {
                            Button("Review Access…") { ApplicationStorageAnalysis.shared.reviewAccess() }
                        }
                        if let item = model.selectedObservation { details(item).toolPageEntrance(item.url, enabled: model.allowsDetailMotion, mode: model.detailMotionMode) }
                        if report.selectedCount == 1, let namesEditor {
                            Divider()
                            PrivateNamesEditorView(model: namesEditor, embedded: true)
                        }
                    } else {
                        Text("No items selected.").foregroundStyle(.secondary)
                    }
                    Text("Metadata edits apply only when changed above; storage inspection is read-only.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                        .help("Properties reads selected-item metadata. Folder scans read names and sizes. Checking a disk image reads its partition and filesystem headers. macOS privacy and file permissions can restrict access.")
                }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollPosition($scrollPosition)
            .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y }) { _, y in
                chartViewport.visibleY = y
            }
            .onScrollPhaseChange { _, phase in
                if phase == .tracking || phase == .interacting || phase == .decelerating {
                    chartViewport.pendingY = nil
                }
            }
            .onReceive(model.chartDrill.$loading.removeDuplicates()) { loading in
                if !loading { restoreChartViewport() }
            }
            .onReceive(model.chartDrill.$canBrowse) { _ in chartViewport.pendingY = nil }
            Divider()
            HStack {
                Button(model.urls.count > 1 ? "Copy Paths" : "Copy Path") { model.copyPaths(model.urls) }
                    .disabled(model.urls.isEmpty)
                if model.isWatchingDownloads {
                    Button("Stop Checking", action: model.stopWatchingDownloads)
                        .help("Stop checking availability. macOS can continue downloads already requested.")
                        .accessibilityIdentifier("properties-stop-checking")
                } else if model.showsAvailabilityCheck {
                    Button("Check Availability", action: model.checkAvailability)
                        .disabled(!model.canCheckAvailability)
                        .help("Check the selected items’ status without requesting downloads.")
                        .accessibilityIdentifier("properties-check-availability")
                }
                Spacer()
                Text("Changes apply immediately to local metadata").interfaceFont(.caption).foregroundStyle(.secondary)
                Button("Close") { NSApp.keyWindow?.performClose(nil) }
                    .keyboardShortcut(.cancelAction)
            }.padding(16)
        }
        .frame(minWidth: 400, minHeight: 400)
        .textSelection(.enabled)
    }

    @ViewBuilder
    private var headerIdentity: some View {
        if let file = model.cloudFile {
            let icon = NSWorkspace.shared.icon(forFile: file.entry.url.path)
            let parentName = file.entry.url.deletingLastPathComponent().lastPathComponent
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .frame(width: 36, height: 36)
            VStack(alignment: .leading, spacing: 3) {
                Text(file.entry.name.singleLineDisplayName)
                    .interfaceFont(.title2.bold())
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(file.entry.url.path)
                Text(parentName.isEmpty ? "Cloud Availability" : "Cloud Availability · \(parentName)")
                    .interfaceFont(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        } else if model.urls.count == 1, let first = model.urls.first {
            let icon = NSWorkspace.shared.icon(forFile: first.path)
            let rawName = FileManager.default.displayName(atPath: first.path)
            let displayName = (rawName.isEmpty ? first.lastPathComponent : rawName).singleLineDisplayName
            let parentURL = first.deletingLastPathComponent()
            let parentLabel = parentURL.lastPathComponent.isEmpty ? parentURL.path : parentURL.lastPathComponent
            let subtitleParts = [model.selectedObservation?.kind, parentLabel].compactMap { value -> String? in
                guard let value, !value.isEmpty else { return nil }
                return value
            }
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .frame(width: 36, height: 36)
            VStack(alignment: .leading, spacing: 3) {
                Text(displayName)
                    .interfaceFont(.title2.bold())
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(first.path)
                if !subtitleParts.isEmpty {
                    Text(subtitleParts.joined(separator: " · "))
                        .interfaceFont(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        } else if model.urls.count > 1 {
            Image(systemName: "doc.on.doc")
                .interfaceFont(.system(size: 28))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text("\(model.urls.count) items selected")
                    .interfaceFont(.title2.bold())
                if let obs = model.selectedObservation {
                    Text("Inspecting: \(obs.name.singleLineDisplayName)")
                        .interfaceFont(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        } else {
            Text("Properties")
                .interfaceFont(.title2.weight(.semibold))
        }
    }

    var storageSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text("Storage").interfaceFont(.headline)
                    Spacer()
                    storageActions
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Storage").interfaceFont(.headline)
                    storageActions
                }
            }
            if model.canAnalyzeStartupData {
                Button("Analyze Data Volume…") { model.analyzeStartupDataVolume() }
                    .accessibilityIdentifier("properties-startup-data")
                    .help("Choose a volume or folder to analyze separately, without the macOS System volume.")
            }
            if let value = model.analysisValue {
                if let root = model.urls.first {
                    Text(StorageScanPresentation.location(root)).interfaceFont(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(root.path)
                        .accessibilityLabel("Scanned location: " + root.path)
                }
                if let timing = StorageScanPresentation.scanTime(value.scanElapsed,
                    working: value.isRunning, previous: value.observationIsPrevious) {
                    Text(timing)
                        .interfaceFont(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                if value.observationIsPrevious {
                    Text(value.message).interfaceFont(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("properties-analysis-last-analyzed")
                }
                let presentation = StorageScanPresentation(status: value.observationIsPrevious ? nil : value.scanStatus,
                    working: value.isRunning, coverage: value.coverage, hasCurrentResults: !value.observationIsPrevious,
                    fallback: value.observationIsPrevious
                        ? (value.scanStatus == .partial ? "Previous partial analysis" : "Previous analysis") : value.message)
                HStack(alignment: .top) {
                    if value.isRunning { ProgressView().controlSize(.small) }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(value.observationIsPrevious && value.isRunning ? "Refreshing…" : presentation.title)
                            .interfaceFont(.callout.weight(.medium))
                        if value.observationIsPrevious && value.isRunning {
                            Text("Previous results remain visible while this location is checked.")
                                .interfaceFont(.caption).foregroundStyle(.secondary)
                        } else if !presentation.guidance.isEmpty {
                            Text(presentation.guidance).interfaceFont(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if let counts = value.counts, let bytes = value.bytes {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(StorageScanPresentation.size(bytes, files: counts.regularFiles, live: value.isRunning && !value.observationIsPrevious))
                            .interfaceFont(.title3.weight(.semibold)).monospacedDigit()
                        Text(StorageScanPresentation.counts(counts) + (value.observationIsPrevious ? " · previous scan" : ""))
                            .interfaceFont(.caption).foregroundStyle(.secondary)
                    }.help(StorageScanPresentation.sizeHelp())
                }
                if let report = model.attribution {
                    StorageAttributionView(report: report, compact: true, drill: model.chartDrill,
                        folderRootTitle: model.selectedObservation?.name ?? "Selected folder", onOpenFullAnalysis: { model.openFullAnalysis() },
                        onNavigation: preserveChartViewport)
                        .toolPageEntrance("storage-breakdown", enabled: model.allowsDetailMotion,
                            mode: model.detailMotionMode, initiallyRevealed: false)
                }
                else if value.counts != nil && !value.isRunning {
                    Text("Recorded totals. Open Full Analysis for the breakdown.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                } else { StorageScanPlaceholder(working: value.isRunning) }
                HStack {
                    Spacer()
                    Button("Review Access…") { ApplicationStorageAnalysis.shared.reviewAccess() }
                        .accessibilityIdentifier("properties-review-access")
                }
                DisclosureGroup("Scan details") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(value.message).interfaceFont(.caption).foregroundStyle(.secondary)
                        if let policy = model.analysisMetadataPolicy {
                            Text(policy.title).interfaceFont(.caption).foregroundStyle(.secondary)
                                .accessibilityIdentifier("properties-analysis-metadata-policy")
                        }
                        if value.coverage.hasExplanation {
                            Text(StorageAnalysisCoverageText.details(value.coverage, root: model.urls.first,
                                paired: model.startupAccounting != nil)).interfaceFont(.caption).foregroundStyle(.secondary)
                        }
                        if let counts = value.counts, let bytes = value.bytes {
                            StorageAccountingView(bytes: bytes, regularFiles: counts.regularFiles)
                        }
                    }.padding(.top, 4)
                }
            } else {
                Text("See what takes up space here. Scanning doesn’t change your files.")
                    .interfaceFont(.callout).foregroundStyle(.secondary)
            }
            DisclosureGroup("Scan options") {
                Toggle("Include application data", isOn: $model.includeApplicationData)
                    .toggleStyle(.checkbox)
                    .disabled(!ApplicationStorageAnalysis.shared.applicationDataControlsQualified)
                    .accessibilityIdentifier("properties-include-app-data")
                    .help(AnalysisMetadataPolicy.applicationDataHelp)
                Toggle("Remember for this location", isOn: $model.rememberAnalysisScope).toggleStyle(.checkbox).disabled(!model.canRememberAnalysisScope)
                    .help("Use this application-data choice next time you scan this location. Change defaults or clear remembered choices in Settings.")
                Text("Includes more local app folders. Private and online-only data stay excluded.")
                    .interfaceFont(.caption).foregroundStyle(.secondary).help(AnalysisMetadataPolicy.applicationDataHelp)
                Button("Scan Every Folder") { model.analyzeStorage(scanEveryFolder: true) }
                    .disabled(model.analysisValue?.isRunning == true)
                    .accessibilityIdentifier("properties-scan-every-folder")
                    .help(StorageScanPresentation.fullScanHelp)
            }
        }
    }

    var inspectionPicker: some View {
        let categories = model.inspectionCloudCategories
        let items = model.inspectableObservations
        return VStack(alignment: .leading, spacing: 8) {
            if categories.count > 1 {
                Picker("Show availability", selection: Binding(get: { model.inspectionCloudFilter },
                    set: { model.filterInspection(by: $0) })) {
                    Text("All statuses").tag(Optional<FileSelectionCloudSummary.Category>.none)
                    ForEach(categories, id: \.self) { category in
                        let count = model.report?.cloudSummary?.count(category) ?? 0
                        Text("\(category.pickerTitle) (\(count))").tag(Optional(category))
                    }
                }
                .pickerStyle(.menu)
                .help("Filter the items you can inspect below.")
                .accessibilityIdentifier("properties-cloud-inspection-filter")
            }
            Picker("Inspect item", selection: $model.selectedObservationID) {
                ForEach(items) { item in
                    Text(item.name).lineLimit(1).tag(item.id)
                }
            }
            .disabled(items.count < 2)
        }
    }

    var storageActions: some View {
        HStack(spacing: 8) {
            if model.canOpenFullAnalysis {
                Button("Open Full Analysis") { model.openFullAnalysis() }
                    .accessibilityIdentifier("properties-open-full-analysis")
            }
            if model.analysisValue?.isRunning == true {
                Button("Stop") { model.stopAnalysis() }.accessibilityIdentifier("properties-stop-storage")
            } else {
                Button(model.storageScanActionTitle) { model.analyzeStorage() }
                    .accessibilityIdentifier("properties-analyze-storage")
                    .help(StorageScanPresentation.refreshHelp)
            }
        }
    }

    @ViewBuilder private var driveCapacitySection: some View {
        if model.startupAccounting != nil || model.selectedObservation?.volumeCapacity != nil {
            VStack(alignment:.leading,spacing:8) {
                Text("Drive capacity").interfaceFont(.headline)
                if let startup = model.startupAccounting { StartupStorageAccountingView(value:startup) }
                else if let volume = model.selectedObservation?.volumeCapacity { StorageVolumeAccountingView(value:volume) }
            }.help("Drive capacity comes from macOS. It includes storage that a file scan may not be able to count.")
        }
    }

    @ViewBuilder private func summary(_ report: FilePropertiesReport) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Selection").interfaceFont(.headline)
            property("Metadata available",
                "\(report.observations.count - report.unavailableCount) of \(report.selectedCount) selected items")
            if report.omittedCount > 0 {
                Text("The remaining \(report.omittedCount) items were not inspected. Subtotals below cover only the inspected items.")
                    .interfaceFont(.caption).foregroundStyle(.secondary)
            }
            property("Observed folders / links", "\(report.directoryCount) folders · \(report.linkCount) symbolic links")
            property("Known file sizes", report.regularFileBytes.map(FileSizeText.string) ?? "Subtotal exceeds supported size")
            Text("Size subtotal excludes folders, package contents, symbolic links and unavailable sizes.")
                .interfaceFont(.caption).foregroundStyle(.secondary)
            if let total = report.unsharedSelectionBytes {
                property("Unshared APFS allocation", FilePropertyObservation.allocationDescription(total))
                Text("Blocks shared by selected files are excluded. Snapshots can retain storage after deletion.")
                    .interfaceFont(.caption).foregroundStyle(.secondary)
            }
            if report.unavailableCount > 0 {
                property("Unavailable metadata", report.unavailableCount == 1 ? "1 item" : "\(report.unavailableCount) items")
            }
            if let cloud = report.cloudSummary {
                property("Cloud availability", cloud.description)
                if report.directoryCount > 0 {
                    Text("Folder status covers the folder itself. Each folder counts as one item.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                }
                if report.selectedCount > FilePropertiesReport.maximumCloudRequestItems,
                   report.observations.contains(where: { $0.cloudDownloadSelection != nil }) {
                    Text("Select up to \(FilePropertiesReport.maximumCloudRequestItems.formatted()) items to request iCloud downloads together.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                }
                cloudDownloadControls
                cloudRemovalControls
            }
        }
    }

    @ViewBuilder private var cloudDownloadControls: some View {
        let submitting = model.isSubmittingCloudDownloads
        if let title = submitting ? "Stop Requests" : model.cloudDownloadTitle {
            Button(title) {
                if submitting { model.stopCloudDownloads() }
                else { model.submitCloudDownloads() }
            }
            .disabled(!submitting && !model.canSubmitCloudDownloads)
            .help(submitting ? "Downloads already requested may continue in iCloud."
                : "Request the latest versions of the eligible files. macOS handles the downloads.")
            .accessibilityIdentifier("properties-icloud-downloads")
        }
        if let feedback = model.cloudDownloadFeedback {
            Text(feedback).interfaceFont(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var cloudRemovalControls: some View {
        if model.isRemovingCloudDownload {
            HStack {
                ProgressView("Requesting removal…").controlSize(.small)
                Button("Stop Requests", action: model.stopCloudRemovals)
                    .help("macOS may finish requests already sent.")
            }
        } else if let review = model.cloudRemovalReview {
            Button(review.count == 1 ? "Remove Download…" : "Remove \(review.count.formatted()) Downloads…") {
                confirmingDownloadRemoval = review
            }
                .disabled(!model.canRemoveCloudDownload)
                .accessibilityIdentifier("properties-icloud-remove-download")
                .confirmationDialog(removalPrompt, isPresented: Binding(get: { confirmingDownloadRemoval != nil },
                    set: { if !$0 { confirmingDownloadRemoval = nil } }), titleVisibility: .visible) {
                        if let confirmingDownloadRemoval {
                            Button(confirmingDownloadRemoval.count == 1 ? "Remove Download" : "Remove Downloads") {
                                model.removeCloudDownloads(confirmingDownloadRemoval)
                            }
                        }
                        Button("Cancel", role: .cancel) { confirmingDownloadRemoval = nil }
                    } message: {
                        Text("Files stay in iCloud. You may need to download them again to open them.")
                    }
        }
        if let feedback = model.cloudRemovalFeedback {
            Text(feedback).interfaceFont(.caption).foregroundStyle(.secondary)
        }
    }

    var removalPrompt: String {
        guard let review = confirmingDownloadRemoval, review.count > 1 else { return "Remove this download?" }
        return "Remove \(review.count.formatted()) local downloads?"
    }

    @ViewBuilder private func details(_ item: FilePropertyObservation) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.urls.count > 1 { Text("Item metadata").interfaceFont(.headline) }
            property("Name", item.name)
            property("Kind", item.kind)
            property("Path", item.url.path)
            if let failure = item.failure {
                property("Status", failure)
            } else {
                if let cloud = item.cloudAvailability {
                    cloudDetails(cloud, isDirectory: item.isDirectory)
                    if model.urls.count == 1 {
                        cloudDownloadControls
                        cloudRemovalControls
                    }
                    if item.cloudVersionSelection != nil { ICloudVersionDetailsView(model: model) }
                    if model.showsCloudFinderAction {
                        Button("Reveal in Finder", action: model.revealCloudItem)
                            .disabled(!model.canCheckAvailability)
                            .accessibilityIdentifier("properties-cloud-reveal")
                            .help("Show this item in Finder to use the sync app’s controls.")
                    }
                } else if model.showsUnreportedFolderAvailability {
                    property("Cloud Folder Availability", "macOS did not report sync status for this folder.")
                }
                property("Size", item.isDirectory && model.analysisValue != nil
                    ? "See Storage above for the separate descendant observation." : item.sizeDescription)
                if let source = model.diskImageSource, item.url == source.entry.url {
                    DiskImageProperties(source: source, read: model.readDiskImage, readVHDX: model.readVHDX,
                        readVHDXLayout: model.readVHDXLayout, hasAPFSVerificationStorage: model.hasAPFSVerificationStorage,
                        verifyAPFS: model.verifyAPFS, copyReport: model.copyText).id(source.id)
                }
                property("Created", formatted(item.createdAt))
                property("Modified", formatted(item.modifiedAt))
                if model.urls.count == 1, !item.isSymbolicLink, item.isVolumeReadOnly != true {
                    Divider()
                    EditableFileMetadataView(item: item, onMetadataChanged: model.retryMetadata)
                }
                Divider()
                DisclosureGroup("Advanced & Storage Details") {
                    VStack(alignment: .leading, spacing: 10) {
                        if item.checksumSelection != nil {
                            FilePropertyChecksumView(model: model).id(item.url)
                        }
                        if !item.isDirectory && !item.isSymbolicLink && item.byteCount != nil {
                            property("Size on disk", item.allocatedSizeDescription)
                            if let unshared = item.unsharedAllocationDescription {
                                property("Unshared allocation", unshared)
                            }
                            Text("Shared blocks and snapshots may remain after a file is deleted.")
                                .interfaceFont(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            if let names = item.linkedNameCount, names > 1 {
                                property("Linked names", "\(names) names refer to this same file")
                            }
                        }
                        property("Accessed", formatted(item.accessedAt))
                        property("POSIX permissions", item.permissionDescription)
                        if let owner = item.ownerID, let group = item.groupID {
                            property("Owner / group IDs", "\(owner) / \(group)")
                        }
                        property("Access observations", item.accessDescription)
                        if item.isSymbolicLink {
                            if let target = item.symlinkTarget {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text("Link target").interfaceFont(.caption).foregroundStyle(.secondary)
                                        Spacer()
                                        if let copy = model.copyText {
                                            Button("Copy Target") { copy(target) }
                                                .buttonStyle(.link)
                                                .interfaceFont(.caption)
                                        }
                                    }
                                    Text(target)
                                        .interfaceFont(.callout.monospaced())
                                        .fixedSize(horizontal: false, vertical: true)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            property("Symbolic link", "These observations describe the link itself. Its target is not inspected.")
                        }
                    }
                    .padding(.top, 8)
                }
            }
        }
    }

    @ViewBuilder private func cloudDetails(_ cloud: LocalCloudAvailability, isDirectory: Bool) -> some View {
        let download = switch cloud.download {
        case .onlineOnly: "Online only"
        case .localData: "Local data is present"
        case .current: "Up to date on this Mac"
        case .olderCopy: "An older copy is on this Mac"
        case .requested: "Download requested"
        case .downloading: "Downloading"
        case .failed: "Download failed"
        case .unknown: "Download state unavailable"
        }
        let title = isDirectory ? "Cloud Folder Availability" : (cloud.isICloud ? "iCloud Download" : "Storage Availability")
        property(title, download,
                 tone: cloud.download == .failed ? .error : nil)
        if cloud.isSyncPaused == true { property("iCloud Sync", "Paused", tone: .warning) }
        if let support = cloud.syncSupport {
            let value = switch support {
            case .unavailable: "Sync pause unavailable"
            case .pause: "Pause sync supported"
            case .pauseAndFailOnConflict: "Pause and conflict-checked upload supported"
            }
            property("iCloud Sync Controls", value)
        }
        if cloud.isExcludedFromSync { property("Sync Status", "Excluded from sync") }
        if let sharing = cloud.sharing {
            let role: String? = switch sharing.role {
            case .owner: "Owner"
            case .participant: "Participant"
            case nil: nil
            }
            let access: String? = switch sharing.access {
            case .readOnly: "View only"
            case .readWrite: "Can make changes"
            case nil: nil
            }
            property("iCloud Sharing", (["Shared"] + [role, access].compactMap { $0 }).joined(separator: " · "))
        }
        if isDirectory {
            Text("This status covers the folder itself. Open it to check individual files.")
                .interfaceFont(.caption).foregroundStyle(.secondary)
        }
        if let upload = cloud.upload {
            let value = switch upload {
            case .waiting: "Waiting to upload"
            case .uploading: "Uploading"
            case .uploaded: "Stored in iCloud"
            case .failed: "Upload failed"
            }
            property("iCloud Upload", value, tone: upload == .failed ? .error : nil)
        }
        if cloud.hasConflicts { property("iCloud Versions", "Unresolved versions were reported by macOS.", tone: .warning) }
    }

    func property(_ name: String, _ value: String, tone: InterfaceStatusTone? = nil) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(name).interfaceFont(.caption).foregroundStyle(.secondary)
            Text(value).interfaceFont(.body).foregroundStyle(tone?.textColor ?? Color.primary)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
        }.accessibilityElement(children: .combine)
    }

    func formatted(_ date: Date?) -> String {
        date?.formatted(date: .abbreviated, time: .standard) ?? "Unavailable"
    }
}

struct FilePropertyChecksumView: View {
    @ObservedObject var model: FilePropertiesModel
    @State private var expected = ""

    var body: some View {
        switch model.checksum {
        case .idle:
            Button("Calculate SHA-256", action: model.calculateChecksum)
                .disabled(!model.canCalculateChecksum)
                .help("Compute SHA-256, SHA-512, MD5, and CRC32 in one streaming pass")
        case .calculating, .stopping:
            HStack {
                ProgressView().controlSize(.small)
                Text(model.checksum == .stopping ? "Stopping checksum…" : "Calculating checksums…")
                    .interfaceFont(.callout).foregroundStyle(.secondary)
                if model.checksum == .calculating { Button("Stop", action: model.stopChecksum) }
            }
        case .calculated(let digest):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("SHA-256").interfaceFont(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if let copy = model.copyText { Button("Copy Checksum") { copy(digest) } }
                }
                Text(digest).interfaceFont(.callout.monospaced()).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if let report = model.checksumReport {
                    DisclosureGroup("More Checksums (SHA-512, MD5, CRC32)") {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach([FileChecksumAlgorithm.sha512, .md5, .crc32], id: \.self) { algorithm in
                                if let value = report.digests[algorithm] {
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack {
                                            Text(algorithm.title).interfaceFont(.caption).foregroundStyle(.secondary)
                                            Spacer()
                                            if let copy = model.copyText {
                                                Button("Copy") { copy(value) }
                                                    .buttonStyle(.link)
                                                    .interfaceFont(.caption)
                                                    .accessibilityLabel("Copy \(algorithm.title) checksum")
                                            }
                                        }
                                        Text(value)
                                            .interfaceFont(.caption.monospaced())
                                            .fixedSize(horizontal: false, vertical: true)
                                            .textSelection(.enabled)
                                    }
                                }
                            }
                            if let copy = model.copyText {
                                Button("Copy All Checksums") {
                                    let lines = FileChecksumAlgorithm.allCases.compactMap { alg in
                                        report.digests[alg].map { "\(alg.title): \($0)" }
                                    }
                                    copy(lines.joined(separator: "\n"))
                                }
                                .buttonStyle(.link)
                                .interfaceFont(.caption)
                            }
                        }
                        .padding(.top, 4)
                    }
                    .interfaceFont(.caption)
                }
                TextField("Expected SHA-256", text: $expected, prompt: Text("Paste an expected SHA-256"))
                    .textFieldStyle(.roundedBorder).interfaceFont(.callout.monospaced())
                    .help("Paste an expected SHA-256, SHA-512, MD5, or CRC32 digest to verify")
                if let message = comparison(with: digest) {
                    Label(message.text, systemImage: message.symbol)
                        .interfaceFont(.caption)
                        .foregroundStyle(message.color)
                }
            }
        case .unavailable:
            VStack(alignment: .leading, spacing: 6) {
                Text("The file changed or could not be read. Refresh its metadata before trying again.")
                    .interfaceFont(.callout).foregroundStyle(.secondary)
                Button("Refresh Item") { model.update(urls: model.urls) }
            }
        }
    }

    func comparison(with digest: String) -> (text: String, symbol: String, color: Color)? {
        if let report = model.checksumReport {
            switch report.verify(expectedHash: expected) {
            case .empty:
                return nil
            case .matched(let algorithm):
                let text = algorithm == .sha256 ? "Checksum matches" : "\(algorithm.title) checksum matches"
                return (text, "checkmark.circle.fill", InterfaceStatusTone.success.textColor)
            case .mismatched(let algorithm):
                let text = algorithm == .sha256 ? "Checksum differs" : "\(algorithm.title) checksum differs"
                return (text, "exclamationmark.circle.fill", InterfaceStatusTone.error.textColor)
            case .invalid:
                return ("Enter a valid SHA-256, SHA-512, MD5, or CRC32 hex digest.", "info.circle", .secondary)
            }
        }
        let invalid = ("Enter 64 hexadecimal digits.", "info.circle", Color.secondary)
        guard expected.utf8.prefix(256).count < 256 else { return invalid }
        let input = expected.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return nil }
        guard input.utf8.count == 64, input.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
        else { return invalid }
        return input.lowercased() == digest
            ? ("Checksum matches", "checkmark.circle.fill", InterfaceStatusTone.success.textColor)
            : ("Checksum differs", "exclamationmark.circle.fill", InterfaceStatusTone.error.textColor)
    }
}

/// All values already belong to the observation. Expanding this explanation
/// performs no I/O and never subtracts logical sizes from physical volume use.
