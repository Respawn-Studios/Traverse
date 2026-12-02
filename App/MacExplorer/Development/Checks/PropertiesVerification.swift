import AppKit
import Darwin
import Foundation
@_spi(ApplicationOwnership) import LocalStorage

#if DEBUG
extension UIVerification {
    static func verifyICloudGroupedDownloadRemoval(under root: URL) async throws {
        let urls = (1...3).map { root.appendingPathComponent("Removal item \($0).txt") }
        let bytes = Data("Generated Properties fixture".utf8)
        for url in urls { try bytes.write(to: url, options: .withoutOverwriting) }
        let initial = try await FilePropertiesReader().read(urls)
        let current = try initial.observations.map { item -> FilePropertyObservation in
            var item = item
            item.cloudAvailability = .simulatedICloudDownload(.current)
            item.cloudDownloadRemoval = try ICloudDownloadRemoval.generatedForProperties(at: item.url)
            return item
        }
        func model(_ observations: [FilePropertyObservation], replacement: [FilePropertyObservation]? = nil) -> FilePropertiesModel {
            func report(_ items: [FilePropertyObservation]) -> FilePropertiesReport {
                .init(selectedCount: urls.count, observations: items,
                    cloudSummary: .init(observations: items, recognizedFolder: true))
            }
            return .init(reader: PropertiesWatchVerificationReader(initial: report(observations), replacement: report(replacement ?? observations)),
                permitsCloudDownloadRemoval: { true }, copyPaths: { _ in })
        }
        try require(current.count == urls.count, "Inspect the three generated input files")
        var mixed = current
        mixed[1].cloudDownloadRemoval = nil
        let held = model(mixed)
        held.update(urls: urls)
        try await waitUntil("Observe the mixed group") { !held.isLoading }
        try require(held.cloudRemovalReview == nil, "A group with an unchecked item must not offer Remove Downloads")
        held.cancel()

        let stopped = model(current)
        var requests: [URL] = []
        var release: CheckedContinuation<Void, Never>?
        stopped.cloudRemovalForVerification = { selection in
            requests.append(selection.url)
            if requests.count == 1 { await withCheckedContinuation { release = $0 } }
            return .requested
        }
        // On an assertion failure, let the held generated callback drain.
        defer { release?.resume(); stopped.cancel() }
        stopped.update(urls: urls)
        try await waitUntil("Observe all three fully synced generated files") { stopped.canRemoveCloudDownload }
        guard let old = stopped.cloudRemovalReview else { throw Failure(message: "No group confirmation") }
        stopped.update(urls: urls)
        try await waitUntil("Reobserve a fresh selection") { stopped.canRemoveCloudDownload }
        stopped.removeCloudDownloads(old)
        try require(requests.isEmpty && !stopped.isRemovingCloudDownload, "A retired confirmation issued a request")
        guard let currentReview = stopped.cloudRemovalReview, currentReview.count == 3 else {
            throw Failure(message: "The selected group did not remain eligible")
        }
        stopped.removeCloudDownloads(currentReview)
        try await waitUntil("Start only the first macOS request") { release != nil }
        stopped.stopCloudRemovals()
        release?.resume()
        release = nil
        try await waitUntil("Drain the already-started request") { !stopped.isRemovingCloudDownload }
        try require(requests == [urls[0]] && stopped.cloudRemovalFeedback == "1 removal request accepted · 2 not requested",
            "Stop should drain the accepted request without submitting the other files")

        var replaced = current
        replaced[0].identity = current[1].identity
        replaced[0].cloudDownloadRemoval = nil
        let reports = model(current, replacement: replaced)
        var visited: [URL] = []
        reports.cloudRemovalForVerification = { selection in
            visited.append(selection.url)
            if selection.url == urls[0] { return .requested }
            return selection.url == urls[1] ? .noLongerEligible : .unconfirmed
        }
        reports.update(urls: urls)
        try await waitUntil("The fully eligible group can be confirmed") { reports.canRemoveCloudDownload }
        guard let review = reports.cloudRemovalReview else { throw Failure(message: "Missing complete group") }
        reports.removeCloudDownloads(review)
        try await waitUntil("Refresh only metadata after settling the requests") { reports.canCheckAvailability }
        try require(visited == urls && reports.cloudRemovalReview == nil
            && reports.cloudRemovalFeedback == "1 removal request accepted · 1 skipped after recheck · 1 unconfirmed"
            && urls.allSatisfy { (try? Data(contentsOf: $0)) == bytes },
            "Report each outcome and suppress repeat requests while macOS availability is unchecked")
        reports.checkAvailability()
        try await waitUntil("Retire removal feedback for a replaced object") { reports.canCheckAvailability }
        try require(reports.cloudRemovalFeedback == nil && visited == urls,
            "A replacement should show its own availability with no additional removal request")
        reports.cancel()
    }

    /// Call only with the owned fixture and evidence roots already validated by run().
    static func verifyProperties(_ browser: BrowserViewController, fixture: URL, output: URL) async throws {
        let file = fixture.appendingPathComponent("Résumé – नमस्ते – 日本語.txt")
        let folder = fixture.appendingPathComponent("Folder A", isDirectory: true)
        let link = fixture.appendingPathComponent("Broken link")
        let missing = fixture.appendingPathComponent("not-created-by-fixture")
        let reader = FilePropertiesReader()
        let report = try await reader.read([file, folder, link, missing])
        try require(report.observations.count == 4 && report.unavailableCount == 1 && report.cloudSummary == nil,
                    "Properties lost unavailable-item coverage or mislabeled an ordinary selection")
        try require(report.observations[0].byteCount != nil && report.observations[0].mode != nil,
                    "Properties did not inspect ordinary file metadata")
        try require(report.observations[1].isDirectory && report.observations[1].byteCount == nil,
                    "Properties calculated a folder's recursive size")
        try require(report.observations[2].isSymbolicLink && report.observations[2].failure == nil,
                    "Properties followed or rejected a broken symbolic link")
        let bounded = try await reader.read(Array(repeating: file, count: FilePropertiesReader.maximumInspectedItems + 1))
        try require(bounded.observations.count == FilePropertiesReader.maximumInspectedItems && bounded.omittedCount == 1,
                    "Properties inspection was not bounded or coverage was inaccurate")
        let unsupported = try await reader.read([URL(string: "https://example.invalid/not-a-local-file")!])
        try require(unsupported.unavailableCount == 1, "Properties accepted a non-local URL")
        try await verifyUnsharedAllocation(in: output, using: reader)

        let cancelled = Task { try await reader.read([file]) }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            throw Failure(message: "Cancelled Properties metadata read completed successfully")
        } catch is CancellationError {}

        // Deliberately complete an old request after the newer request. This fake
        // ignores cancellation so rejection also depends on the model's revision.
        let oldReport = try await reader.read([file])
        let newReport = try await reader.read([folder])
        let delayed = PropertiesDelayedVerificationReader(oldURL: file, oldReport: oldReport, newReport: newReport)
        let model = FilePropertiesModel(reader: delayed, copyPaths: { _ in })
        model.update(urls: [file])
        try await Task.sleep(for: .milliseconds(20))
        model.update(urls: [folder])
        try await waitUntil("New Properties selection") { !model.isLoading && model.report != nil }
        try await Task.sleep(for: .milliseconds(260))
        try require(model.report?.observations.first?.url == folder, "A stale Properties read replaced the newer selection")
        model.update(urls: [file])
        model.cancel()
        try await Task.sleep(for: .milliseconds(260))
        try require(!model.isLoading && model.report == nil, "Cancelled Properties session repainted its content")

        let appearance = NSApplication.shared.appearance
        defer { NSApplication.shared.appearance = appearance }
        let content = NSView()
        let surface = NavigationGlassSurface(contentView: content)
        surface.isGlassEnabled = false
        try require(surface.isUsingOpaqueSurface && content.isDescendant(of: surface), "Solid navigation material lost its content")
        surface.isGlassEnabled = true
        try require(surface.isUsingOpaqueSurface == NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
                    && content.isDescendant(of: surface), "Glass material did not respect Reduce Transparency or retain its content")

        var copied: [URL] = []
        let controller = FilePropertiesWindowController(copyPaths: { copied = $0 })
        defer { controller.window?.orderOut(nil); controller.cancel() }
        BrowserAppearanceController.apply(.light)
        let controlled = ProcessInfo.processInfo.arguments.contains("--offscreen")
        if controlled { controller.update(urls: [file]) }
        else { controller.show(urls: [file], relativeTo: browser.view.window) }
        try await waitUntil("Single-item Properties and Light appearance") {
            !controller.model.isLoading && controller.model.report != nil
                && controller.window?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua
        }
        controller.model.copyPaths(controller.model.urls)
        try require(copied == [file], "Properties Copy Path did not use the injected writer")
        try require(controller.window?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua,
                    "Properties did not adopt the Light application appearance")
        try require(controller.model.selectedObservation?.cloudAvailability == nil,
                    "Ordinary local file acquired a cloud availability section")
        try require(!controller.model.showsAvailabilityCheck, "Ordinary Properties exposed a cloud check")
        try await snapshot(controller.window!, to: output.appendingPathComponent("10-properties-light.png"))
        let provider = output.appendingPathComponent("CloudStorage", isDirectory: true)
        try FileManager.default.createDirectory(at: provider, withIntermediateDirectories: true)
        let cloud = provider.appendingPathComponent("Generated Cloud Document.txt")
        try Data("metadata-only Properties".utf8).write(to: cloud, options: .withoutOverwriting)
        controller.update(urls: [cloud])
        try await waitUntil("Generated cloud Properties report") {
            !controller.model.isLoading && controller.model.selectedObservation?.url == cloud
        }
        let availability = controller.model.selectedObservation?.cloudAvailability
        try require(availability?.isICloud == false && availability?.download == .localData
                    && availability?.upload == nil && availability?.isSyncPaused == nil,
                    "Recognized cloud path invented iCloud status or failed to show the local data")
        try require(controller.model.canCheckAvailability, "A single cloud file did not offer Check Availability")
        controller.model.submitCloudDownloads()
        try require(controller.model.cloudDownloadTitle == nil && !controller.model.isSubmittingCloudDownloads,
                    "A single resident provider-shaped file acquired a native iCloud request")
        try require(controller.model.selectedObservation?.sizeDescription == FileSizeText.string(24),
                    "Properties repeated an already-exact byte count")
        try await snapshot(controller.window!, to: output.appendingPathComponent("10-properties-cloud.png"))
        let companion = provider.appendingPathComponent("Generated Companion.txt")
        let unavailable = provider.appendingPathComponent("Unavailable.txt")
        try Data("second generated item".utf8).write(to: companion, options: .withoutOverwriting)
        controller.update(urls: [cloud, companion, unavailable])
        try await waitUntil("Cloud Properties for one folder selection") {
            !controller.model.isLoading && controller.model.report?.cloudSummary != nil
        }
        let group = controller.model.report
        try require(group?.selectedCount == 3 && group?.observations.count == 3 && group?.unavailableCount == 1
                    && group?.cloudSummary?.count(.onThisMac) == 2 && group?.cloudSummary?.count(.unknown) == 1
                    && group?.observations[1].cloudAvailability?.download == .localData
                    && group?.observations.allSatisfy { $0.checksumSelection == nil } == true,
                    "Group cloud status lost coverage or admitted a checksum")
        controller.model.submitCloudDownloads()
        try require(controller.model.cloudDownloadCount == 0 && !controller.model.isSubmittingCloudDownloads
                    && controller.model.cloudDownloadFeedback == nil,
                    "A recognized provider path alone admitted a native iCloud request")
        let mixed = try await reader.read([cloud, file])
        try require(mixed.cloudSummary == nil && mixed.observations.allSatisfy { $0.cloudAvailability == nil },
                    "Cloud Properties grouped items from different folders")
        try await snapshot(controller.window!, to: output.appendingPathComponent("10-properties-cloud-selection.png"))
        controller.model.selectedObservationID = 1
        try require(controller.model.inspectionCloudCategories == [.onThisMac, .unknown],
                    "Cloud inspection filters did not match this report's statuses")
        controller.model.filterInspection(by: .onThisMac)
        try require(controller.model.inspectableObservations.map(\.url) == [cloud, companion]
                    && controller.model.selectedObservation?.url == companion,
                    "Filtering local status dropped an inspected item that should stay selected")
        controller.model.filterInspection(by: .unknown)
        controller.model.filterInspection(by: .onlineOnly)
        try require(controller.model.inspectionCloudFilter == .unknown
                    && controller.model.inspectableObservations.map(\.url) == [unavailable]
                    && controller.model.selectedObservation?.url == unavailable && controller.model.cloudDownloadCount == 0,
                    "The availability filter lost its item, admitted an empty category or changed download eligibility")
        try Data("now available".utf8).write(to: unavailable, options: .withoutOverwriting)
        controller.model.checkAvailability()
        try require(controller.model.isCheckingAvailability && !controller.model.isLoading
                    && !controller.model.canCheckAvailability
                    && controller.model.report?.cloudSummary?.count(.unknown) == 1
                    && controller.model.selectedObservation?.url == unavailable && controller.model.inspectionCloudFilter == .unknown,
                    "An availability check blanked the earlier report or reset the inspected item")
        try await waitUntil("Check Availability updates the existing report") {
            !controller.model.isCheckingAvailability && controller.model.report?.cloudSummary?.count(.onThisMac) == 3
        }
        try require(!controller.model.availabilityCheckFailed && controller.model.selectedObservation?.url == unavailable
                    && controller.model.inspectionCloudFilter == nil && controller.model.inspectableObservations.count == 3
                    && controller.model.report?.observations[2].cloudAvailability?.download == .localData,
                    "Availability refresh lost the item picker or left stale provider metadata")
        let providerFolder = provider.appendingPathComponent("Generated Folder", isDirectory: true)
        try FileManager().createDirectory(at: providerFolder, withIntermediateDirectories: false)
        let manualFolder = FilePropertiesModel(reader: reader, copyPaths: { _ in })
        defer { manualFolder.cancel() }
        manualFolder.update(urls: [fixture], checkingFolderAvailability: true)
        try await waitUntil("Metadata from an explicitly checked ordinary-looking folder") {
            !manualFolder.isLoading && manualFolder.selectedObservation?.isDirectory == true
        }
        try require(manualFolder.showsUnreportedFolderAvailability && manualFolder.canCheckAvailability
            && manualFolder.cloudDownloadTitle == nil && manualFolder.selectedObservation?.cloudAvailability == nil,
            "The folder-only availability route invented native status or admitted a download")
        manualFolder.checkAvailability()
        try await waitUntil("The explicit folder status read settles") { manualFolder.canCheckAvailability }
        try require(manualFolder.showsUnreportedFolderAvailability && !manualFolder.availabilityCheckFailed,
                    "Checking the folder status again did not retain the availability context")
        manualFolder.update(urls: [fixture])
        try await waitUntil("Ordinary Properties for the same folder") { !manualFolder.isLoading && manualFolder.report != nil }
        try require(!manualFolder.showsUnreportedFolderAvailability && !manualFolder.showsAvailabilityCheck,
                    "Opening ordinary Properties inherited the earlier folder-availability action")
        let chosen = try await browser.fileSystem.observeChosenCloudFolder(fixture)
        let listed = try await Task.detached { try InlinePreviewVerification.generatedRow(at: file) }.value
        manualFolder.update(urls: [file], cloudFile: .init(entry: listed, folder: chosen))
        try await waitUntil("The selected custom cloud item status settles") { manualFolder.canCheckAvailability }
        try require(manualFolder.cloudFile?.entry == listed && manualFolder.cloudFileAvailability == nil
            && manualFolder.report == nil && manualFolder.cloudDownloadTitle == nil && !manualFolder.canCalculateChecksum
            && !manualFolder.canAnalyzeStorage && !manualFolder.showsCloudFinderAction,
            "The custom cloud item inspection invented sync state or granted an unrelated action")
        manualFolder.checkAvailability()
        try await waitUntil("Rechecking the selected custom cloud item settles") { manualFolder.canCheckAvailability }
        try require(manualFolder.cloudFile?.entry == listed && manualFolder.cloudFileAvailability == nil,
                    "Rechecking custom cloud status changed the selection or invented a provider")
        manualFolder.update(urls: [file])
        try await waitUntil("Standard Properties resumes after a custom availability view") { !manualFolder.isLoading && manualFolder.report != nil }
        try require(manualFolder.cloudFile == nil && !manualFolder.showsAvailabilityCheck,
                    "Ordinary file Properties kept the earlier custom cloud status")
        let folderReport = try await reader.read([providerFolder, cloud])
        try require(folderReport.cloudSummary?.count(.onThisMac) == 2 && folderReport.directoryCount == 1
            && folderReport.observations[0].isDirectory && folderReport.observations[0].byteCount == nil
            && folderReport.observations[0].cloudDownloadSelection == nil,
            "Properties treated a cloud directory like a downloaded regular file")
        var reveals: [URL] = []
        let finder = FilePropertiesModel(reader: reader, revealInFinder: { reveals.append($0); return true }, copyPaths: { _ in })
        finder.update(urls: [providerFolder, cloud])
        try await waitUntil("Cloud Properties can reveal the inspected item") { finder.canCheckAvailability }
        try require(finder.showsCloudFinderAction && reveals.isEmpty,
            "Cloud Properties lost the selected folder or revealed it during an ordinary read")
        finder.revealCloudItem()
        try await waitUntil("Verified folder handed off without a download") { finder.canCheckAvailability }
        try require(reveals == [providerFolder] && finder.selectedObservation?.url == providerFolder,
            "Cloud Properties revealed a group, changed selection or lost the selected folder")
        finder.retireCloudFinderReveal()
        finder.checkAfterFinderReturn()
        try require(finder.isCheckingAvailability, "Returning to the inspected item did not check its availability")
        try await waitUntil("The same cloud Properties selection refreshes once after Finder") { finder.canCheckAvailability }
        finder.checkAfterFinderReturn()
        try require(finder.canCheckAvailability && reveals == [providerFolder],
            "An additional focus return checked availability or revealed the item again")
        finder.cancel()

        let cloudReport = try await reader.read([cloud])
        guard var replacement = cloudReport.observations.first,
              let replacementIdentity = group?.observations.first(where: { $0.url == companion })?.identity,
              replacement.identity != replacementIdentity else { throw Failure(message: "Distinct watched file identity unavailable") }
        replacement.identity = replacementIdentity
        replacement.cloudAvailability = .simulatedICloudDownload(.current)
        var readyFiles: [Set<URL>] = []
        let watchReader = PropertiesWatchVerificationReader(initial: cloudReport,
            replacement: .init(selectedCount: 1, observations: [replacement]))
        let watched = FilePropertiesModel(reader: watchReader, copyPaths: { _ in })
        watched.update(urls: [cloud], onCloudAvailabilityChanged: { readyFiles.append($0) })
        try await waitUntil("Generated Properties watch initial selection") { watched.canCheckAvailability }
        guard let firstItem = watched.selectedObservation else { throw Failure(message: "Missing generated watched item") }
        watched.watchAcceptedDownloadForVerification(firstItem)
        try require(watched.isWatchingDownloads && !watched.isLoading && !watched.isCheckingAvailability
            && watched.selectedObservation?.identity == firstItem.identity && !watched.canCheckAvailability,
            "Watching a download cleared the current report or admitted a second check")
        try await waitUntil("Replacement retires the watched object") {
            !watched.isWatchingDownloads && watched.selectedObservation?.identity == replacementIdentity
        }
        let readCount = await watchReader.readCount
        try require(readCount == 3 && watched.canCheckAvailability && !watched.isSubmittingCloudDownloads && readyFiles.isEmpty,
            "Watching a download did not perform paced metadata-only checks, or continued across replacement")
        watched.cancel()
        try await verifyCurrentDownloadRefresh(browser, initial: cloudReport, original: firstItem)

        let delayedCloud = PropertiesDelayedVerificationReader(oldURL: cloud, oldReport: cloudReport,
                                                               newReport: oldReport)
        let superseded = FilePropertiesModel(reader: delayedCloud, revealInFinder: { reveals.append($0); return true }, copyPaths: { _ in })
        superseded.update(urls: [cloud])
        try await waitUntil("Generated Properties shows the cloud selection") { superseded.canCheckAvailability }
        superseded.revealCloudItem()
        superseded.retireCloudFinderReveal()
        try await waitUntil("A cloud metadata check finishes after the Properties window loses focus") { superseded.canCheckAvailability }
        try require(reveals == [providerFolder],
            "A previously focused Properties window could still open Finder after losing focus")
        superseded.revealCloudItem()
        try await Task.sleep(for: .milliseconds(20))
        superseded.update(urls: [file])
        try await waitUntil("New ordinary Properties selection replaces the cloud selection") { !superseded.isLoading }
        try await Task.sleep(for: .milliseconds(260))
        try require(superseded.selectedObservation?.url == file && !superseded.showsAvailabilityCheck
                    && !superseded.isCheckingAvailability && !superseded.availabilityCheckFailed && reveals == [providerFolder],
                    "A late reveal repainted a newer Properties selection or opened Finder")
        superseded.cancel()
        BrowserAppearanceController.apply(.dark)
        controller.update(urls: [file, folder, link, missing])
        try await waitUntil("Multiple-item Properties and Dark appearance") {
            !controller.model.isLoading && controller.model.report != nil
                && controller.window?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        }
        try require(controller.model.report?.selectedCount == 4, "Properties panel retained the old selection")
        try require(controller.window?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua,
                    "Properties did not adopt the Dark application appearance")
        try await snapshot(controller.window!, to: output.appendingPathComponent("11-properties-dark-multiple.png"))
        BrowserAppearanceController.apply(.system)
        try require(NSApplication.shared.appearance == nil, "System appearance retained an application override")
        controller.close()
        try await waitUntil("Properties window close") { controller.window?.isVisible == false }
        if !controlled { browser.view.window?.makeKeyAndOrderFront(nil) }
    }

    private static func verifyCurrentDownloadRefresh(_ browser: BrowserViewController, initial: FilePropertiesReport,
                                                     original: FilePropertyObservation) async throws {
        let url = original.url
        var ready = original
        ready.cloudAvailability = .simulatedICloudDownload(.current)
        let completion = FilePropertiesReport(selectedCount: 1, observations: [ready])
        let reader = PropertiesWatchVerificationReader(initial: initial, replacement: completion)
        let model = FilePropertiesModel(reader: reader, copyPaths: { _ in })
        let previousLocation = browser.location, previousAutoRefresh = browser.settings.autoRefreshFolders
        defer { model.cancel(); browser.settings.autoRefreshFolders = previousAutoRefresh; browser.navigate(to: previousLocation) }
        browser.settings.autoRefreshFolders = false
        let folder = url.deletingLastPathComponent()
        browser.navigate(to: .directory(folder))
        try await waitUntil("Generated cloud listing settled") { !browser.isLoading }
        guard let refresh = browser.cloudAvailabilityRefresh() else { throw Failure(message: "No cloud listing refresh") }
        let visit = browser.locationVisitID
        var deliveries: [Set<URL>] = []
        model.update(urls: [url], onCloudAvailabilityChanged: { files in deliveries.append(files); refresh(files) })
        try await waitUntil("Generated download observation settled") { model.canCheckAvailability }

        model.watchAcceptedDownloadForVerification(original)
        let deadline = ContinuousClock.now + .milliseconds(350)
        while await reader.readCount < 2 {
            try require(.now < deadline, "The first metadata recheck did not start")
            try await Task.sleep(for: .milliseconds(10))
        }
        model.stopWatchingDownloads()
        try await waitUntil("Stop Checking drains its worker") { !model.isWatchingDownloads && model.canCheckAvailability }
        try await Task.sleep(for: .milliseconds(560))
        let stoppedCount = await reader.readCount
        try require(stoppedCount == 2 && deliveries.isEmpty && model.selectedObservation?.identity == original.identity,
            "Stop Checking scheduled another read or discarded the current observation")

        let before = browser.sessionID
        model.watchAcceptedDownloadForVerification(original)
        try await waitUntil("Observed iCloud file becomes current and refreshes the same listing") {
            !model.isWatchingDownloads && !browser.isLoading && browser.sessionID != before
        }
        try require(deliveries == [[url]] && browser.locationVisitID == visit,
            "The current download did not publish once or the refresh changed the folder visit")
        model.checkAvailability()
        try await waitUntil("Repeated availability check settled") { model.canCheckAvailability }
        try require(deliveries == [[url]], "An ordinary metadata recheck repeated the download completion")
        let refreshed = browser.sessionID
        refresh([url])
        try await waitUntil("Later completed file can refresh a previously refreshed visit") {
            !browser.isLoading && browser.sessionID != refreshed
        }
        browser.navigate(to: .directory(folder))
        try require(browser.locationVisitID != visit, "An ordinary same-folder navigation retained the old visit")
        refresh([url])
        try require(browser.directoryRefreshPending == nil, "A completed download reached a new folder visit")
    }
}

private extension UIVerification {
    static func verifyUnsharedAllocation(in evidenceRoot: URL, using reader: FilePropertiesReader) async throws {
        var volume = statfs()
        guard statfs(evidenceRoot.path, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
              withUnsafeBytes(of: volume.f_fstypename, { $0.prefix(while: { $0 != 0 }).elementsEqual("apfs".utf8) })
        else { return }

        let root = evidenceRoot.appendingPathComponent("Allocations \(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("Original.bin")
        let clone = root.appendingPathComponent("Clone.bin")
        let linked = root.appendingPathComponent("Linked.bin")
        try await Task.detached {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            try Data(repeating: 0xA6, count: 1 << 20).write(to: source, options: .withoutOverwriting)
        }.value
        let ordinary = try await reader.read([source])
        try require(ordinary.observations.first?.unsharedAllocationBytes == 1 << 20,
                    "A new independent APFS file did not report its allocation")

        let copied = await Task.detached { clonefile(source.path, clone.path, 0) == 0 }.value
        try require(copied, "APFS did not create the generated clone")
        let shared = try await reader.read([clone])
        try require(shared.observations.first?.allocatedByteCount == 1 << 20
                    && shared.observations.first?.unsharedAllocationBytes == 0,
                    "Properties confused a fully shared clone with its allocated blocks")
        let sharedSelection = try await reader.read([source, clone])
        try require(sharedSelection.unsharedSelectionBytes == 0,
                    "Clones gained an unshared allocation when selected together")
        try await Task.detached {
            let file = try FileHandle(forWritingTo: clone)
            defer { try? file.close() }
            try file.write(contentsOf: Data(repeating: 0x53, count: 4096))
            try file.synchronize()
        }.value
        let diverged = try await reader.read([clone])
        guard let unshared = diverged.observations.first?.unsharedAllocationBytes else {
            throw Failure(message: "The edited clone lost its unshared allocation")
        }
        try require((4096..<(1 << 20)).contains(unshared), "The edited clone did not report partial allocation")
        let sourceAfterEdit = try await reader.read([source])
        let editedSelection = try await reader.read([source, clone])
        guard let sourceUnshared = sourceAfterEdit.observations.first?.unsharedAllocationBytes else {
            throw Failure(message: "The clone source lost its unshared allocation")
        }
        try require(editedSelection.unsharedSelectionBytes == sourceUnshared + unshared,
                    "The selection did not sum the checked unshared allocations")
        let repeated = try await reader.read([clone, clone])
        try require(repeated.unsharedSelectionBytes == nil, "The same file was counted twice")
        let hardLinked = await Task.detached { link(source.path, linked.path) == 0 }.value
        try require(hardLinked, "Could not link the generated source")
        let hardLink = try await reader.read([linked])
        let group = try await reader.read([source, clone])
        try require(hardLink.observations.first?.linkedNameCount == 2 && hardLink.observations.first?.unsharedAllocationBytes == nil
                    && group.unsharedSelectionBytes == nil,
                    "A hard-linked file contributed to the unshared allocation total")
        try await Task.detached { try FileManager.default.removeItem(at: root) }.value
    }
}

private actor PropertiesWatchVerificationReader: FilePropertiesReading {
    let initial: FilePropertiesReport
    let replacement: FilePropertiesReport
    private(set) var readCount = 0

    init(initial: FilePropertiesReport, replacement: FilePropertiesReport) {
        self.initial = initial; self.replacement = replacement
    }

    func read(_ urls: [URL]) async throws -> FilePropertiesReport {
        readCount += 1
        return readCount <= 2 ? initial : replacement
    }
}

private struct PropertiesDelayedVerificationReader: FilePropertiesReading {
    let oldURL: URL
    let oldReport: FilePropertiesReport
    let newReport: FilePropertiesReport

    func read(_ urls: [URL]) async throws -> FilePropertiesReport {
        let old = urls.first == oldURL
        let report = old ? oldReport : newReport
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + (old ? 0.2 : 0.01)) {
                continuation.resume(returning: report)
            }
        }
    }
}
#endif
