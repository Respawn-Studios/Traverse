#if DEBUG
import AppKit
import ExplorerCore
@_spi(ApplicationOwnership) import StorageAnalysis

@MainActor enum LargestFilesVerification {
    private final class WeakResult { weak var value: StorageAnalysisResult? }
    private actor BranchReadProbe {
        private(set) var cancelled = false
        func recordCancellation() { cancelled = true }
    }
    static func run() async {
        guard let path = ProcessInfo.processInfo.environment["MAC_EXPLORER_TEST_ROOT"] else { exit(2) }
        let root = URL(fileURLWithPath: path)
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directFolders = ProcessInfo.processInfo.arguments.contains("--largest-direct-folders-only")
        let expanded = ProcessInfo.processInfo.arguments.contains("--largest-expanded-only")
        let generated = directFolders || expanded
        let action = expanded ? "native-largest-expanded" : directFolders ? "native-largest-direct-folders" : "traverse-largest-files-ui"
        let parent = repo.appendingPathComponent(generated ? ".build/traverse-development" : ".build/traverse-release")
        guard root.deletingLastPathComponent() == parent,
              root.resolvingSymlinksInPath().path == root.path,
              UUID(uuidString: root.lastPathComponent)?.uuidString == root.lastPathComponent,
              let marker = try? JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("reservation.json"))) as? [String: Any],
              marker["action"] as? String == action,
              !generated || marker["packet"] as? String == "traverse-development-v1"
                  && ProcessInfo.processInfo.arguments.contains("--offscreen") else { exit(2) }
        let gate = FileActivityGate(), weakResult = WeakResult()
        var checks: [String] = [], failures: [String] = [], metrics: [String: Any] = [:]
        do {
            try await verify(root: root, gate: gate, weakResult: weakResult, checks: &checks, metrics: &metrics,
                directFolders: directFolders, expanded: expanded)
            try await wait("Closed native model retained its result or activity") { weakResult.value == nil && gate.activeCount == 0 }
            checks.append("Close releases largest-mode result ownership after actual reader/activity drain")
        } catch { failures.append(String(describing: error)) }
        try? JSONSerialization.data(withJSONObject: ["passed": failures.isEmpty, "checks": checks, "failures": failures,
            "metrics": metrics, "generatedOnly": true, "sourceContentsReadByScanner": false,
            "personalCatalogs": 0, "networkRequests": 0, "retainedQualificationCatalog": !generated,
            "drained": gate.activeCount == 0], options: [.prettyPrinted, .sortedKeys])
            .write(to: root.appendingPathComponent("result.json"), options: .withoutOverwriting)
        NSApp.terminate(nil)
    }
    private static func verify(root: URL, gate: FileActivityGate, weakResult: WeakResult,
        checks: inout [String], metrics: inout [String: Any], directFolders: Bool, expanded: Bool) async throws {
        let generated = directFolders || expanded
        let settings = BrowserSettings(persist: false)
        settings.appearance = .dark; settings.navigationStyle = .glass; settings.glassFileContent = true; settings.motion.mode = .off
        StorageChartIntegration.configure(settings: settings)
        let source = root.appendingPathComponent("source")
        StoredAnalysisTableProbe.enabled = true
        defer { StoredAnalysisTableProbe.enabled = false }
        let storage = try AnalysisResultStorage(directory: root.appendingPathComponent("catalog"), sessionByteLimit: 8 << 20,
            poolByteLimit: 8 << 20, preserveAfterClose: !generated)
        let worker = generated || ProcessInfo.processInfo.arguments.contains("--ordinary-largest-files")
            ? Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/storage-scanner-worker") : root.appendingPathComponent("worker")
        let scanner = StorageScanner(workerURL: worker, activityGate: gate)
        let session = try scanner.startPaged(root: source, storage: storage, retainingAccess: "Admitted generated Largest Files root only")
        let controller = StorageAnalysisWindowController(onChooseFolder: {}, onRefresh: {}, onStop: { session.cancel() }, onAppStorage: {})
        controller.applyToolStyle(settings)
        guard let window = controller.window else { throw UIVerification.Failure(message: "Missing native analysis window") }
        window.setFrame(.init(x: 140, y: 140, width: 960, height: 640), display: true)
        if !generated {
            controller.showWindow(nil); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        }
        let backdrop = ProcessInfo.processInfo.arguments.contains("--record-motion") ? GlassVerification.makeBrowserBackdropWindow(behind: window) : nil
        defer { controller.close(); backdrop?.close(); session.cancel() }
        var terminal: PagedStorageScanUpdate?
        for await update in session.updates {
            controller.renderPaged(root: source, update: update)
            if update.workerDrained { terminal = update }
        }
        await session.waitUntilDrained()
        guard let terminal, let result = terminal.result else { throw UIVerification.Failure(message: "Generated scan result unavailable") }
        weakResult.value = result
        defer { if !generated { result.retainAfterCloseForQualification() } }
        let summary = try await result.summary()
        let expectedCoverage = expanded
            ? !summary.complete && terminal.coverage[.policyExclusion] == 2 && terminal.coverage.workerNotices == 2
            : summary.complete
        try UIVerification.require(expectedCoverage && result.supportsLargestFiles,
            "The bundled scanner did not report the expected coverage and ranked-file capability")
        let attribution = try await result.attribution(scopeName: source.lastPathComponent, summary: summary)
        controller.renderPaged(root: source, update: terminal, summary: summary, report: attribution)
        try UIVerification.require(controller.overviewVisibleForVerification, "A new analysis opened a file list instead of its overview")
        if expanded {
            try await verifyExpandedRanking(controller, result: result, source: source, settings: settings, checks: &checks)
            return
        }
        if directFolders {
            try await verifyDirectFolderRanking(controller, result: result, source: source, checks: &checks)
            guard let attribution else { throw UIVerification.Failure(message: "Generated folder attribution is missing") }
            try await verifyChangedFolderRanking(controller, result: result, source: source, update: terminal,
                summary: summary, report: attribution, checks: &checks)
            try await verifyRetainedBranchComparison(checks: &checks)
            try await verifyExpandedDirectFolders(scanner, under: root, checks: &checks)
            return
        }
        if ProcessInfo.processInfo.arguments.contains("--capture-size-map") {
            try await verifySizeMap(window: window, result: result, root: root)
            checks.append("Overview switches from the ring to a proportional size map without another worker")
        }
        controller.selectFoldersForVerification()
        guard let model = controller.pagedModelForVerification else { throw UIVerification.Failure(message: "Native stored browser missing") }
        try await settled(model)
        guard let folder = model.rows.first(where: { $0.kind == .directory && $0.title == "One" }) else {
            throw UIVerification.Failure(message: "Generated child folder missing")
        }
        var rankingCommand: NSMenuItem?
        if result.supportsFolderLargestFiles {
            try await wait("The native folder table did not display the stored row") {
                StoredAnalysisTableProbe.latest?.window === window
                    && StoredAnalysisTableProbe.latest?.installedRowIDsForQualification == model.rows.map(\.id)
            }
            guard let index = model.rows.firstIndex(where: { $0.id == folder.id }),
                  let command = StoredAnalysisTableProbe.latest?.contextMenu?(index)?.item(withTitle: "Largest Files in Folder"),
                  command.isEnabled, let action = command.action
            else { throw UIVerification.Failure(message: "The selected folder did not offer its ranking") }
            rankingCommand = command
            try UIVerification.require(NSApp.sendAction(action, to: command.target, from: command),
                "The native folder ranking command did not dispatch")
            try await settled(model)
            let launches = result.queryWorkerLaunchCountForQualification
            let ranked = try await result.largestFiles(in: folder.id, metric: .logical, fileType: nil)
            try UIVerification.require(model.isRankingFolder && model.title == folder.title && model.rows.map(\.id) == ranked.files.map(\.id)
                && ranked.files.allSatisfy { $0.rawRelativePath.starts(with: Data("One/".utf8)) }
                && result.queryWorkerLaunchCountForQualification == launches,
                "The native command did not rank the exact selected folder’s existing catalog")
            controller.selectFoldersForVerification(); try await settled(model)
            try UIVerification.require(model.mode == .browse && model.ancestors.isEmpty && model.cursor == 0,
                "Returning from the folder ranking did not restore its Browse position")
            checks.append("Folders context command ranks the selected descendants and returns to the same stored folder page")
        }
        model.open(folder); try await settled(model)
        if let rankingCommand, let action = rankingCommand.action {
            _ = NSApp.sendAction(action, to: rankingCommand.target, from: rankingCommand)
            try UIVerification.require(model.mode == .browse && model.title == folder.title && !model.loading,
                "A previous page’s context command changed the current analysis view")
            checks.append("A context command from a previous folder page can’t change the current view")
        }
        try UIVerification.require(model.hasNext, "Generated browse fixture did not span two stored pages")
        model.next(); try await settled(model)
        try UIVerification.require(model.cursor > 0 && model.canGoBack, "Generated browse cursor did not advance")
        let position = (model.title, model.ancestors.count, model.cursor, model.sortOrder)
        let began = CACurrentMediaTime()
        controller.selectLargestForVerification(); try await settled(model)
        metrics["nativeLargestFirstDisplayMilliseconds"] = (CACurrentMediaTime() - began) * 1000
        guard let oracle = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("oracle.json"))) as? [String: UInt64] else {
            throw UIVerification.Failure(message: "Generated literal source oracle missing")
        }
        let initialRankingLaunches = result.queryWorkerLaunchCountForQualification
        let largest = try await result.largestFiles()
        try UIVerification.require(result.queryWorkerLaunchCountForQualification == initialRankingLaunches,
            "The repeated Largest Files read started another catalog worker")
        checks.append("The same completed ranking reuses its checked frames without starting another child")
        let expected = oracle.sorted { a, b in
            if a.value != b.value { return a.value > b.value }
            let left = Data((a.key as NSString).lastPathComponent.utf8), right = Data((b.key as NSString).lastPathComponent.utf8)
            // This fixture's equal-sized distinct names are unique. Exact
            // duplicate-name ties are independently covered by Rust/Swift.
            return left.lexicographicallyPrecedes(right)
        }.prefix(32)
        try UIVerification.require(model.mode == .largest && model.rows.count == 32 && !model.hasNext && !model.canSort
            && largest.rankableFileNames == oracle.count && largest.unknownSizeFileNames == 0
            && largest.files.map { String(data: $0.rawRelativePath, encoding: .utf8)! } == expected.map(\.key),
            "Largest Files lost its full-analysis scope, exact literal ranking or fixed row bound")
        try await wait("Primary native table did not install largest rows") {
            StoredAnalysisTableProbe.latest?.window === window && StoredAnalysisTableProbe.latest?.installedRowIDsForQualification == model.rows.map(\.id)
        }
        guard let table = StoredAnalysisTableProbe.latest else { throw UIVerification.Failure(message: "Primary analysis table missing") }
        window.contentView?.layoutSubtreeIfNeeded()
        let recordedIndex = table.column(withIdentifier: .init("recorded"))
        metrics["largestVisibleTableWidth"] = table.visibleRect.width
        metrics["largestScrollContentWidth"] = table.enclosingScrollView?.contentSize.width
        metrics["largestClipVisibleWidth"] = table.enclosingScrollView?.contentView.visibleRect.width
        metrics["largestVisibleTableOrigin"] = table.visibleRect.minX
        metrics["largestRecordedColumnRight"] = recordedIndex >= 0 ? table.rect(ofColumn: recordedIndex).maxX : -1
        metrics["largestCellSpacing"] = table.intercellSpacing.width
        metrics["largestSortDescriptorCount"] = table.sortDescriptors.count
        metrics["largestColumns"] = table.tableColumns.map { ["id": $0.identifier.rawValue, "width": $0.width, "hidden": $0.isHidden] as [String: Any] }
        try UIVerification.require(table.tableColumns.first { $0.identifier.rawValue == "recorded" }?.isHidden == false
            && table.tableColumns.first { $0.identifier.rawValue == "files" }?.isHidden == true && table.sortDescriptors.isEmpty
            && recordedIndex >= 0 && table.rect(ofColumn: recordedIndex).maxX <= table.visibleRect.maxX + 2
            && table.enclosingScrollView?.hasHorizontalScroller == false,
            "Native largest table retained misleading folder columns or sortable headers")
        try UIVerification.require(table.rows(in: table.visibleRect).location == 0,
            "Largest mode did not show its first ranked row at the top")
        metrics["largestColumnWidths"] = Dictionary(uniqueKeysWithValues: table.tableColumns.filter { !$0.isHidden }.map { ($0.identifier.rawValue, $0.width) })
        checks.append("Actual generated scan, source-free result and native32-row mode match a literal cross-folder/sparse/hardlink oracle")
        guard let mapTarget = model.rows.dropFirst().first else { throw UIVerification.Failure(message: "Missing ranked map target") }
        let mapPresentation = model.pagePresentation
        let mapLaunches = result.queryWorkerLaunchCountForQualification
        model.showsLargestMap = true
        model.selectFromLargestMap(mapTarget.id, presentation: UUID())
        try UIVerification.require(model.selectedID == nil, "A stale map selection changed the current row")
        model.selectFromLargestMap(mapTarget.id, presentation: mapPresentation)
        try UIVerification.require(model.selectedID == mapTarget.id, "The current map selection was not accepted")
        try await wait("Map selection did not select the corresponding list row") {
            StoredAnalysisTableProbe.latest?.selectedRow == 1
        }
        try UIVerification.require(model.selectedID == mapTarget.id && result.queryWorkerLaunchCountForQualification == mapLaunches,
            "Selecting the ranked map changed the catalog workload")
        let mapTiles = StorageTileMapLayout(bytes: model.rows.map { $0.value.bytes.dataLogical.knownBytes },
            size: .init(width: 900, height: 154)).tiles
        try UIVerification.require(mapTiles.count == 32, "The ranked map lost the checked nonzero file ranking")
        if ProcessInfo.processInfo.arguments.contains("--capture-size-map") {
            try await UIVerification.snapshot(window, to: root.appendingPathComponent("evidence/largest-map.png"))
        }
        model.showsLargestMap = false
        checks.append("Largest Files map selects the same native table row from the checked ranking without another reader")
        let launchesBeforeReturn = result.queryWorkerLaunchCountForQualification
        controller.selectFoldersForVerification(); try await settled(model)
        try UIVerification.require(model.title == position.0 && model.ancestors.count == position.1 && model.cursor == position.2
            && model.sortOrder == position.3 && result.queryWorkerLaunchCountForQualification == launchesBeforeReturn,
            "Returning to Browse lost the prior folder position or bypassed its bounded cached page")
        checks.append("Browse preserves a nonzero page cursor/folder/sort using the existing bounded cache without another child")
        for mode in BrowserMotionMode.allCases {
            settings.motion.mode = mode; controller.applyToolStyle(settings)
            controller.selectFoldersForVerification(); try await settled(model)
            if ProcessInfo.processInfo.arguments.contains("--record-motion") {
                window.title = "Largest files · generated review"
                let report = try await NativeMotionRecorder.record(window: window, root: root, label: "largest-" + mode.rawValue) { controller.selectLargestForVerification() }
                try JSONEncoder().encode(report).write(to: root.appendingPathComponent("evidence/largest-" + mode.rawValue + ".json"), options: .withoutOverwriting)
            } else { controller.selectLargestForVerification() }
            try await settled(model)
            try UIVerification.require(model.rows.count == 32, "Mode transition dropped largest-file rows")
        }
        window.contentView?.layoutSubtreeIfNeeded()
        model.changeLargestMetric(.allocated); try await settled(model)
        try UIVerification.require(model.rows.count == 32 && model.largestMetric == .allocated && model.message.contains("Shared blocks"),
            "Allocation ranking was displayed as exclusive or lost its mode")
        model.changeLargestMetric(.logical); controller.selectFoldersForVerification(); controller.selectLargestForVerification()
        model.changeLargestMetric(.allocated); model.changeLargestMetric(.logical)
        try await settled(model)
        try UIVerification.require(model.largestMetric == .logical && model.rows.first?.value.bytes.dataLogical.knownBytes == 256 << 10,
            "Rapid mode/metric changes allowed a stale result to replace the latest request")
        checks.append("Logical/allocation mode changes coalesce and reject obsolete responses through the existing query owner")
        guard let first = model.rows.first else { throw UIVerification.Failure(message: "No generated selected row") }
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        try await wait("Native largest selection did not reach its model") { model.selectedID == first.id }
        var resolved: URL?
        controller.onLocationAction = { result, node, action, completion in
            Task {
                do { resolved = try await result.resolveLocation(node: node, retainingAccess: "Generated selected location only").url; completion("Recorded item verified") }
                catch { completion("Recorded item unavailable") }
            }
        }
        model.act(.copyPath)
        try await wait("Selected location action did not finish") { !model.actionRunning }
        let selectedPath = largest.files.first(where: { $0.id == first.id })!.rawRelativePath
        try UIVerification.require(resolved == source.appendingPathComponent(String(data: selectedPath, encoding: .utf8)!),
            "Largest-file action resolved a folder approximation instead of the exact recorded node")
        checks.append("Selected largest-file action resolves its exact current node through the existing fresh ancestry checks")
        controller.selectOverviewForVerification()
        let chart = controller.chartDrillForVerification
        chart.openRootFolder(title: "Generated")
        try await wait("Chart did not load recorded folders") { !chart.loading && chart.current != nil }
        guard let chartNode = chart.current?.value.rows.first(where: { $0.title == "One" })?.folder else {
            throw UIVerification.Failure(message: "Chart omitted the generated folder")
        }
        chart.open(.folder(chartNode), title: "One")
        try await wait("Chart did not open the selected folder") { !chart.loading && chart.current?.target == .folder(chartNode) }
        try UIVerification.require(chart.offersOpenCurrentFolder, "Chart folder did not offer a direct handoff")
        resolved = nil
        chart.openCurrentFolder()
        try await wait("Chart folder location handoff did not settle") { !chart.locationActionRunning && resolved != nil }
        try UIVerification.require(resolved?.path == source.appendingPathComponent("One").path,
            "Chart handoff did not use the checked folder identity")
        if result.supportsFolderLargestFiles {
            controller.rankChartFolderForVerification(chartNode + 1, metric: .logical)
            try UIVerification.require(controller.overviewVisibleForVerification, "A different folder changed the rank scope")
            controller.rankChartFolderForVerification(chartNode, metric: .logical)
            try await settled(model)
            let launches = result.queryWorkerLaunchCountForQualification
            let scoped = try await result.largestFiles(in: chartNode, metric: .logical, fileType: nil)
            let exact = oracle.filter { $0.key.hasPrefix("One/") }.sorted { left, right in
                if left.value != right.value { return left.value > right.value }
                return Data((left.key as NSString).lastPathComponent.utf8)
                    .lexicographicallyPrecedes(Data((right.key as NSString).lastPathComponent.utf8))
            }
            try UIVerification.require(model.isRankingFolder && model.title == "One" && model.rows.map(\.id) == scoped.files.map(\.id)
                && scoped.rankableFileNames == exact.count && scoped.unknownSizeFileNames == 0
                && scoped.files.map { String(data: $0.rawRelativePath, encoding: .utf8) } == exact.prefix(32).map(\.key)
                && result.queryWorkerLaunchCountForQualification == launches,
                "The folder-scoped ranking added sibling files or used a different cached query")
            if ProcessInfo.processInfo.arguments.contains("--capture-size-map") {
                try await UIVerification.snapshot(window, to: root.appendingPathComponent("evidence/largest-folder.png"))
            }
            model.rankAllFiles(); try await settled(model)
            try UIVerification.require(!model.isRankingFolder && model.rows.map(\.id) == largest.files.map(\.id),
                "All Folders did not restore the whole-analysis ranking")
            controller.selectOverviewForVerification()
            checks.append("Overview folder opens an exact descendant-only ranking and All Folders returns to the full set without a rescan")
        }
        chart.returnToLevelCount(1)
        try UIVerification.require(!chart.offersOpenCurrentFolder, "Chart handoff remained available on the analysis root")
        checks.append("A folder from the overview chart opens its freshly checked recorded location without visiting the folder table")
        if result.classificationRevision == .v4, oracle.keys.contains(where: { $0.lowercased().hasSuffix(".mp4") }) {
            let target = StoredAnalysisDrillTarget.filtered(folder: 0, facet: .fileTypes, key: UInt64(AnalysisFileType.video.rawValue))
            chart.reset()
            guard let viewID = model.readViewID else { throw UIVerification.Failure(message: "No active analysis view") }
            controller.rankOverviewFileTypeForVerification(.video, metric: .logical, viewID: UUID())
            try UIVerification.require(controller.overviewVisibleForVerification, "A stale overview ranked a newer catalog")
            controller.rankOverviewFileTypeForVerification(.video, metric: .logical, viewID: viewID)
            try await settled(model)
            let directRows = model.rows.map(\.id)
            try UIVerification.require(!controller.overviewVisibleForVerification && model.mode == .largest
                && model.largestFileType == .video && !directRows.isEmpty, "Largest by Type did not rank from the overview")
            controller.selectOverviewForVerification()
            chart.open(target, title: AnalysisFileType.video.title)
            try await wait("Chart did not load the selected file type") { !chart.loading && chart.current?.target == target }
            controller.rankOverviewFileTypeForVerification(.video, metric: .logical, viewID: viewID)
            try UIVerification.require(controller.overviewVisibleForVerification, "An old overview action interrupted a drilled chart")
            controller.rankChartFileTypeForVerification(.video, metric: .logical)
            try await settled(model)
            let expectedVideos = oracle.filter { $0.key.lowercased().hasSuffix(".mp4") }.sorted { $0.value > $1.value }
            let logicalLaunches = result.queryWorkerLaunchCountForQualification
            let videos = try await result.largestFiles(metric: .logical, fileType: .video)
            try UIVerification.require(result.queryWorkerLaunchCountForQualification == logicalLaunches,
                "Rechecking the same type and metric started another ranking worker")
            try UIVerification.require(!controller.overviewVisibleForVerification && model.mode == .largest
                && model.largestFileType == .video && model.rows.map(\.id) == videos.files.map(\.id) && directRows == videos.files.map(\.id)
                && videos.rankableFileNames == expectedVideos.count
                && videos.files.map { String(data: $0.rawRelativePath, encoding: .utf8) } == expectedVideos.map(\.key),
                "Chart handoff did not rank all matching names across the source")
            let allocatedVideos = try await result.largestFiles(metric: .allocated, fileType: .video)
            let bothMetricsLaunches = result.queryWorkerLaunchCountForQualification
            let repeatedAllocated = try await result.largestFiles(metric: .allocated, fileType: .video)
            let repeatedLogical = try await result.largestFiles(metric: .logical, fileType: .video)
            try UIVerification.require(bothMetricsLaunches == logicalLaunches + 1
                && result.queryWorkerLaunchCountForQualification == bothMetricsLaunches
                && allocatedVideos.metric == .allocated && repeatedAllocated.files.map(\.id) == allocatedVideos.files.map(\.id)
                && repeatedLogical.metric == .logical && repeatedLogical.files.map(\.id) == videos.files.map(\.id),
                "Filtering or switching metrics mixed cached rankings or reran a completed key")
            checks.append("Largest Files caches separate checked type and metric keys without evicting the folder browser")
            model.changeLargestFileType(.dataFiles); model.changeLargestFileType(.video)
            try await settled(model)
            try UIVerification.require(model.largestFileType == .video && model.rows.map(\.id) == videos.files.map(\.id),
                "An older filter replaced the current ranking")
            model.changeLargestFileType(nil); try await settled(model)
            try UIVerification.require(model.rows.count == 32, "Clearing the type filter did not restore the full ranking")
            checks.append("Largest by Type and the drilled File Types chart open the same full-catalog ranking, including matches below the original top 32")
            if result.supportsLargestFilesByExtension {
                guard let suffix = AnalysisFileExtension(".mP4"), let absent = AnalysisFileExtension("no-qa-match") else {
                    throw UIVerification.Failure(message: "Generated filter spelling was not accepted")
                }
                model.changeLargestFileExtension(absent)
                model.changeLargestFileExtension(suffix)
                try await settled(model)
                let currentLaunches = result.queryWorkerLaunchCountForQualification
                let filtered = try await result.largestFiles(in: 0, metric: .logical, fileExtension: suffix)
                let scoped = try await result.largestFiles(in: folder.id, metric: .logical, fileExtension: suffix)
                try UIVerification.require(model.largestFileType == nil && model.largestFileExtension == suffix
                    && model.rows.map(\.id) == filtered.files.map(\.id)
                    && filtered.files.map { String(data: $0.rawRelativePath, encoding: .utf8) } == expectedVideos.prefix(32).map(\.key)
                    && filtered.rankableFileNames == expectedVideos.count
                    && scoped.rankableFileNames == expectedVideos.count(where: { $0.key.hasPrefix("One/") })
                    && result.queryWorkerLaunchCountForQualification == currentLaunches + 1,
                    "Extension scope, stale reply rejection or cached key did not match the literal filename oracle")
                if ProcessInfo.processInfo.arguments.contains("--capture-size-map") {
                    try await UIVerification.snapshot(window, to: root.appendingPathComponent("evidence/largest-extension.png"))
                }
                model.changeLargestFileType(nil); try await settled(model)
                try UIVerification.require(model.largestFileExtension == nil && model.rows.count == 32,
                    "All File Types did not clear the suffix")
                checks.append("Largest Files filters the whole stored scope or a checked folder by exact filename suffix, without opening files")
                if result.supportsExtensionBreakdown {
                    model.showFileBreakdown(.extensions)
                    try await wait("The native Extension Breakdown did not settle") {
                        if case .report = model.fileBreakdownPanel { return true }
                        return false
                    }
                    guard case let .report(.exact(report)) = model.fileBreakdownPanel,
                          let videoBytes = report.rows.first(where: { $0.fileExtension == suffix })?.totals.knownBytes else {
                        throw UIVerification.Failure(message: "The extension report did not include the recorded video names")
                    }
                    let afterReport = result.queryWorkerLaunchCountForQualification
                    _ = try await result.extensionBreakdown(in: 0, metric: .logical)
                    let expectedVideoBytes = expectedVideos.reduce(0) { $0 + $1.value }
                    try UIVerification.require(report.total.names == oracle.count && report.total.unknown == 0
                        && report.total.knownBytes == oracle.values.reduce(0, +)
                        && videoBytes == expectedVideoBytes
                        && afterReport == result.queryWorkerLaunchCountForQualification,
                        "Extension sizes did not match the literal names, or a repeated read launched a worker")
                    if ProcessInfo.processInfo.arguments.contains("--capture-size-map"),
                       let popover = NSApp.windows.first(where: { $0 !== window && $0.isVisible && $0.parent === window }) {
                        try await UIVerification.snapshot(popover, to: root.appendingPathComponent("evidence/extension-breakdown.png"))
                    }
                    model.limitLargestFiles(to: suffix)
                    try await settled(model)
                    try UIVerification.require(model.fileBreakdownPanel == nil && model.largestFileExtension == suffix
                        && model.rows.map(\.id) == filtered.files.map(\.id), "Selecting an extension did not filter the exact ranking")
                    model.rankLargestFiles(in: folder.id, titled: folder.title, metric: .logical)
                    try await settled(model)
                    model.showFileBreakdown(.extensions)
                    try await wait("The scoped Extension Breakdown did not settle") {
                        if case .report = model.fileBreakdownPanel { return true }
                        return false
                    }
                    guard case let .report(.exact(scopedReport)) = model.fileBreakdownPanel else {
                        throw UIVerification.Failure(message: "Expected exact totals in the selected folder")
                    }
                    let inside = oracle.filter { $0.key.hasPrefix("One/") }
                    try UIVerification.require(scopedReport.total.names == inside.count
                        && scopedReport.total.knownBytes == inside.values.reduce(0, +), "Sibling files entered the extension breakdown")
                    model.dismissFileBreakdown()
                    model.showFileBreakdown(.extensions)
                    controller.selectOverviewForVerification()
                    await model.waitUntilQueriesDrained()
                    try UIVerification.require(model.fileBreakdownPanel == nil, "A retired query reopened the extension breakdown")
                    model.rankAllFiles(); try await settled(model)
                    controller.selectLargestForVerification()
                    checks.append("Extension Breakdown partitions stored sizes, filters the selected suffix, and retires a pending scope on navigation")
                }
            }
        }
        window.setFrame(.init(x: 140, y: 100, width: 960, height: 820), display: true)
        window.contentView?.layoutSubtreeIfNeeded()
        controller.selectOverviewForVerification()
        try UIVerification.require(controller.overviewVisibleForVerification, "Overview did not take the results area")
        controller.selectLargestForVerification()
        try await Task.sleep(for: .milliseconds(80))
        window.contentView?.layoutSubtreeIfNeeded()
        try UIVerification.require(!controller.overviewVisibleForVerification && table.visibleRect.height >= 100,
            "Largest Files did not retain a usable native list after switching away and back")
        checks.append("Overview and Largest Files use the full results area and preserve the ranked list across switching and resizing")
        window.setContentSize(.init(width: 740, height: 480)); window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        try UIVerification.require(table.rect(ofColumn: recordedIndex).maxX <= table.visibleRect.maxX + 2,
            "Recorded folder requires horizontal scrolling at the supported narrow width")
        let late = Task { try await result.largestFiles() }
        model.close(); controller.close(); late.cancel()
        _ = try? await late.value
        await result.waitUntilReadersDrained()
        try UIVerification.require(result.activeReaderCount == 0 && gate.activeCount == 0 && model.rows.isEmpty,
            "Close retained a reader or allowed a late result to republish")
        checks.append("Close during a queued query cancels/drains without republishing rows")
    }
    private static func verifyExpandedRanking(_ controller: StorageAnalysisWindowController, result: StorageAnalysisResult,
        source: URL, settings: BrowserSettings, checks: inout [String]) async throws {
        controller.selectFoldersForVerification()
        guard let model = controller.pagedModelForVerification, result.supportsExpandedLargestFiles else {
            throw UIVerification.Failure(message: "The bundled worker did not offer the expanded ranking")
        }
        try await settled(model)
        let browseRows = model.rows.map(\.id)
        try UIVerification.require(model.mode == .browse && model.rows.contains { $0.kind == .directory },
            "The generated Browse page did not contain its recorded folder")
        controller.selectLargestForVerification()
        try UIVerification.require(model.mode == .largest && model.loading && model.rows.isEmpty
            && model.tableAccessibilityLabel == "Loading recorded observations.",
            "The pending Largest Files table exposed rows from Browse")
        try await settled(model)
        let initial = model.rows.map(\.id)
        try UIVerification.require(initial.count == 32 && model.offersExpandedRanking && model.rows.first?.title == "Generated outside.txt",
            "Largest Files must start with its original 32 rows")
        let standard = try await result.largestFiles()
        try UIVerification.require(standard.rankableFileNames == 133,
            "The metadata scan ranked the private staging namespace or lost an ordinary file")
        checks.append("The native scanner excludes a generated private staging folder before ranking")
        try await verifyBusyPages(model, result: result, initial: initial, checks: &checks)
        try await verifyBusyReports(model, result: result, checks: &checks)
        guard let folder = model.rows.first(where: { $0.title == "Generated 132.txt" }),
              let parent = model.containingFolderForRanking(folder.id), let query = AnalysisFilenameQuery("Generated") else {
            throw UIVerification.Failure(message: "The largest file’s recorded parent is missing")
        }
        model.changeLargestFilenameQuery(query)
        try await settled(model)
        model.toggleExpandedRanking()
        try await settled(model)
        try UIVerification.require(model.showsExpandedLargestFiles && model.rows.count == 128
            && model.rows.prefix(32).map(\.id) == initial && model.largestFilenameQuery == query && model.largestMapRows.count == 32,
            "Expanding changed the exact name filter or the first ranked rows")
        try UIVerification.require(model.largestMapShare?.total == model.largestMeasuredShare?.total
            && (model.largestMapShare?.shown ?? 0) < (model.largestMeasuredShare?.shown ?? 0),
            "The map did not keep the smaller measured files in its remainder")
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        let copiedPresentation = model.pagePresentation
        let beforeCopy = result.queryWorkerLaunchCountForQualification
        model.copyFileRanking(presentation: copiedPresentation, to: clipboard)
        guard let report = clipboard.string(forType: .string) else {
            throw UIVerification.Failure(message: "The current file ranking did not reach the clipboard")
        }
        try UIVerification.require(report.contains("Largest Files · Logical Size") && report.contains("Entire scan · All File Types · Name contains Generated")
            && report.contains("128 of 133 files with recorded size") && report.contains("Generated outside.txt")
            && !report.contains("Generated 001.txt") && !report.contains(source.path)
            && report.split(separator: "\n").filter { $0.hasPrefix("• ") }.count == 128
            && result.queryWorkerLaunchCountForQualification == beforeCopy,
            "Copy File Ranking lost the current filter, returned extra rows or queried the source")
        guard let window = controller.window else { throw UIVerification.Failure(message: "Missing ranking window") }
        let originalFrame = window.frame, originalSize = settings.interfaceSize
        let ranked = model.rows.map(\.id), beforeReflow = result.queryWorkerLaunchCountForQualification
        settings.interfaceSize = .init(100)
        window.setContentSize(.init(width: 980, height: 640))
        window.contentView?.layoutSubtreeIfNeeded()
        try await wait("Largest Files did not use one toolbar row at standard size") { model.largestToolbarIsStackedForVerification == false }
        try await wait("Largest Files did not show the measured share") {
            guard let table = StoredAnalysisTableProbe.latest,
                  let index = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == "share" }),
                  !table.tableColumns[index].isHidden, let row = model.rows.first,
                  let expected = model.measuredShare(for: row),
                  let cell = table.view(atColumn: index, row: 0, makeIfNecessary: true) as? NSTextField else { return false }
            return cell.stringValue == expected && cell.toolTip?.contains("measured size") == true
        }
        settings.interfaceSize = .init(150)
        window.setContentSize(.init(width: 750, height: 640))
        window.contentView?.layoutSubtreeIfNeeded()
        try await wait("Largest Files controls did not reflow in the narrow window") { model.largestToolbarIsStackedForVerification == true }
        if let table = StoredAnalysisTableProbe.latest, let scroll = table.enclosingScrollView {
            let visible = table.tableColumns.filter { !$0.isHidden }
            let width = visible.reduce(CGFloat.zero) { $0 + $1.width + table.intercellSpacing.width }
            try UIVerification.require(visible.map(\.identifier.rawValue).contains("logical")
                && width <= scroll.contentView.bounds.width && !scroll.hasHorizontalScroller,
                "The narrow ranking hid its selected metric or exposed unnecessary horizontal scroll")
        } else { throw UIVerification.Failure(message: "The resized native ranking table is missing") }
        settings.interfaceSize = originalSize
        window.setFrame(originalFrame, display: true)
        window.contentView?.layoutSubtreeIfNeeded()
        try await wait("Largest Files controls did not return to their standard arrangement") { model.largestToolbarIsStackedForVerification == false }
        try UIVerification.require(ranked == model.rows.map(\.id) && model.largestFilenameQuery == query
            && result.queryWorkerLaunchCountForQualification == beforeReflow,
            "Resizing replaced the active ranked results or filter")
        checks.append("Largest Files controls reflow at 150% and keep the exact ranking and filter")
        let copiedChangeCount = clipboard.changeCount
        model.toggleExpandedRanking()
        try await settled(model)
        model.copyFileRanking(presentation: copiedPresentation, to: clipboard)
        try UIVerification.require(clipboard.changeCount == copiedChangeCount, "An obsolete file report overwrote the clipboard")
        try UIVerification.require(model.rows.map(\.id) == initial && model.largestFilenameQuery == query,
            "Collapsing the ranking changed the exact prefix or filter")
        checks.append("Copy File Ranking uses the current filtered page and relative recorded names without a query. Stale actions leave the clipboard unchanged.")
        model.toggleExpandedRanking()
        try await settled(model)
        try UIVerification.require(model.rows.map(\.id) == ranked && result.queryWorkerLaunchCountForQualification == beforeReflow,
            "Toggling Show 32 and Show 128 reread the same stored view")
        checks.append("Show 32 and Show 128 reuse the checked expanded page and keep the exact stored counts")
        let direct = try await result.expandedLargestFiles(in: parent.id, metric: .logical, filter: .name(query), direct: true)
        try UIVerification.require(direct.files.count == 128 && direct.rankableFileNames == 132
            && direct.files.first?.row.title == "Generated 132.txt" && direct.files.last?.row.title == "Generated 005.txt"
            && direct.files.allSatisfy { $0.containingFolder?.id == parent.id },
            "Expanded Direct Files lost its folder, rank bounds or filename filter")
        try await wait("Largest Files did not install its two size columns") {
            StoredAnalysisTableProbe.latest?.installedRowIDsForQualification == model.rows.map(\.id)
                && StoredAnalysisTableProbe.latest?.sortDescriptors.first?.key == "logical"
        }
        guard let table = StoredAnalysisTableProbe.latest else {
            throw UIVerification.Failure(message: "The generated native ranking table is missing")
        }
        let allocated = try await result.expandedLargestFiles(in: 0, metric: .allocated, filter: .name(query), direct: false)
        table.sortDescriptors = [NSSortDescriptor(key: "allocated", ascending: false)]
        try await wait("Allocated column did not select a ranked metric") { model.largestMetric == .allocated }
        try await settled(model)
        try UIVerification.require(model.rows.map(\.id) == allocated.files.map(\.id) && model.largestFilenameQuery == query,
            "The Allocated header sorted the visible page instead of ranking the whole filtered catalog")
        let allocatedLaunches = result.queryWorkerLaunchCountForQualification
        table.sortDescriptors = [NSSortDescriptor(key: "allocated", ascending: true)]
        try await wait("Largest Files did not keep descending rank") { table.sortDescriptors.first?.ascending == false }
        try UIVerification.require(result.queryWorkerLaunchCountForQualification == allocatedLaunches,
            "Clicking the current metric started a duplicate ranking")
        table.sortDescriptors = [NSSortDescriptor(key: "logical", ascending: false)]
        try await wait("Logical column did not restore the logical rank") { model.largestMetric == .logical }
        try await settled(model)
        try UIVerification.require(model.rows.map(\.id) == ranked && result.queryWorkerLaunchCountForQualification == allocatedLaunches,
            "Returning to the same logical scope reran its recorded ranking")

        let previousMap = model.largestMapShare
        let previousPresentation = model.pagePresentation
        guard let previousFile = model.rows.first else { throw UIVerification.Failure(message: "Missing mapped file") }
        model.showsLargestMap = true
        model.changeLargestMetric(.allocated)
        try UIVerification.require(model.loading && model.displayedLargestMetric == .logical
            && model.largestMapRows.first?.id == previousFile.id && model.largestMapShare?.shown == previousMap?.shown
            && model.largestMapShare?.total == previousMap?.total && model.message.contains("Previous ranking shown")
            && model.tableAccessibilityLabel.hasPrefix("Previous Largest Files ranking"),
            "Switching metrics cleared the previous map or applied the new unit to the old result")
        model.selectFromLargestMap(previousFile.id, presentation: previousPresentation)
        try UIVerification.require(model.selectedID == nil && table.contextMenu?(0) == nil,
            "A row from the previous presentation accepted an action while ranking")
        try await settled(model)
        try UIVerification.require(model.displayedLargestMetric == .allocated && model.pagePresentation != previousPresentation,
            "The replacement map did not bind to its completed metric")
        model.selectFromLargestMap(previousFile.id, presentation: previousPresentation)
        try UIVerification.require(model.selectedID == nil, "A stale map event selected a row from the new ranking")
        model.showsLargestMap = false
        model.changeLargestMetric(.logical)
        try await settled(model)
        checks.append("The previous map keeps its size metric during updates and stale row actions refuse.")

        let type = AnalysisFileType.textAndSource
        let filterTitle = "Filter to \(type.title)"
        try await wait("Largest Files did not install the restored logical presentation") {
            StoredAnalysisTableProbe.latest?.installedPresentationForQualification == model.pagePresentation
        }
        guard let rankedTable = StoredAnalysisTableProbe.latest,
              let command = rankedTable.contextMenu?(0)?.item(withTitle: filterTitle), let action = command.action else {
            throw UIVerification.Failure(message: "The ranked text row did not offer its recorded type filter")
        }
        model.select(nil)
        _ = NSApp.sendAction(action, to: command.target, from: command)
        try UIVerification.require(model.largestFileType == nil && model.largestFilenameQuery == query,
            "A previously selected row replaced the current filter")
        guard let current = rankedTable.contextMenu?(0)?.item(withTitle: filterTitle), let currentAction = current.action,
              NSApp.sendAction(currentAction, to: current.target, from: current) else {
            throw UIVerification.Failure(message: "The current type filter command could not dispatch")
        }
        try await settled(model)
        let typed = try await result.largestFiles(in: 0, metric: .logical, matching: query, classifiedBy: .type(type),
            minimumBytes: nil, direct: false, expanded: true)
        try UIVerification.require(model.largestFileType == type && model.largestFilenameQuery == query
            && model.rows.map(\.id) == typed.files.map(\.id), "The native row type lost the expanded ranking scope")
        let beforeClearingType = result.queryWorkerLaunchCountForQualification
        model.changeLargestFileType(nil)
        try await settled(model)
        try UIVerification.require(model.rows.map(\.id) == ranked && result.queryWorkerLaunchCountForQualification == beforeClearingType,
            "Clearing the type did not restore the recently checked rank")
        let launches = result.queryWorkerLaunchCountForQualification
        model.toggleExpandedRanking()
        try await settled(model)
        try UIVerification.require(!model.showsExpandedLargestFiles && model.rows.map(\.id) == initial
            && model.largestFilenameQuery == query && result.queryWorkerLaunchCountForQualification == launches,
            "Show 32 failed to reuse the same filtered ranking")
        let french = Locale(identifier: "fr_FR"), english = Locale(identifier: "en_US")
        guard let minimum = PagedAnalysisBrowser.minimumBytes(from: "0,132 KB", locale: french) else {
            throw UIVerification.Failure(message: "A local decimal file size was refused")
        }
        func parse(_ input: String) -> UInt64? { PagedAnalysisBrowser.minimumBytes(from: input, locale: english) }
        try UIVerification.require(minimum == 132 && parse("1.5 GB") == 1_500_000_000
            && parse("1.5 KiB") == 1_536 && parse("131.1 B") == 132 && parse("9223372036854775807 B") == UInt64(Int64.max)
            && ["0 B", "-1 GB", "2e3 MB", "1,234 MB", "1..2 GB", "9223372036854775807.1 B", "9999999999 TiB"]
                .allSatisfy { parse($0) == nil }, "Minimum file sizes lost an exact byte, binary unit or input bound")
        model.changeLargestMinimumSize(minimum)
        try await settled(model)
        try UIVerification.require(model.largestMinimumBytes == 132 && model.largestFilenameQuery == query
            && model.rows.map(\.title) == ["Generated outside.txt", "Generated 132.txt"] && model.largestMeasuredShare?.total == 644,
            "The filename and minimum-size filters did not use the whole saved ranking or include the boundary")
        guard let suffix = AnalysisFileExtension("txt") else { throw UIVerification.Failure(message: "Generated suffix is invalid") }
        model.changeLargestFileExtension(suffix)
        try await settled(model)
        try UIVerification.require(model.largestFileExtension == suffix && model.largestFilenameQuery == query
            && model.largestMinimumBytes == 132 && model.rows.map(\.title) == ["Generated outside.txt", "Generated 132.txt"],
            "Selecting a suffix lost the active filename or minimum")
        let onlyDirect = try await result.largestDirectFiles(in: parent.id, metric: .logical, filter: .minimumBytes(132))
        try UIVerification.require(onlyDirect.files.map(\.row.title) == ["Generated 132.txt"] && onlyDirect.measuredBytes == 132,
            "The minimum-size filter escaped the direct folder")
        let combinedDirect = try await result.largestFiles(in: parent.id, metric: .logical, matching: query,
            classifiedBy: .suffix(suffix), minimumBytes: 132, direct: true, expanded: true)
        try UIVerification.require(combinedDirect.files.map(\.id) == onlyDirect.files.map(\.id)
            && combinedDirect.rankableFileNames == 1 && combinedDirect.measuredBytes == 132,
            "Combining filters in the expanded direct ranking changed the exact match or counted other rows")
        model.changeLargestMetric(.allocated)
        try await settled(model)
        let allocatedMinimum = try await result.largestFiles(in: 0, metric: .allocated, matching: query,
            classifiedBy: .suffix(suffix), minimumBytes: 132, direct: false, expanded: false)
        try UIVerification.require(model.largestMinimumBytes == 132 && model.rows.map(\.id) == allocatedMinimum.files.map(\.id),
            "Changing the size column did not apply the same minimum to its new metric")
        model.changeLargestMetric(.logical)
        model.changeLargestMinimumSize(513)
        try await settled(model)
        try UIVerification.require(model.rows.isEmpty && model.message.hasPrefix("No matching files reach"),
            "The combined filter did not explain an empty result")
        model.changeLargestMinimumSize(nil)
        try await settled(model)
        try UIVerification.require(model.largestFileExtension == suffix && model.rows.map(\.id) == initial,
            "Clearing only the size lost the current suffix or left the old bound active")
        guard let rare = AnalysisFilenameQuery("005"), let alternate = AnalysisFileExtension("mov") else {
            throw UIVerification.Failure(message: "The generated combined ranking filter is invalid")
        }
        model.changeLargestFilenameQuery(rare)
        try await settled(model)
        try UIVerification.require(model.rows.map(\.title) == ["Generated 005.txt"] && model.largestFileExtension == suffix,
            "A matching file below the displayed ranking was missed")
        model.changeLargestFileExtension(alternate)
        try await settled(model)
        try UIVerification.require(model.rows.isEmpty && model.message == "No recorded files match these filters.",
            "The combined query ignored its suffix")
        model.changeLargestFilenameQuery(nil)
        try await settled(model)
        try UIVerification.require(model.largestFileExtension == alternate && model.largestFilenameQuery == nil,
            "Clearing only the filename lost the active extension")
        model.clearLargestFilters()
        try await settled(model)
        try UIVerification.require(model.largestMinimumBytes == nil && model.rows.map(\.id) == initial,
            "Clearing the minimum did not recover the original recorded rank")
        checks.append("Expand and return from 128 ranked files while preserving names, exact containing folder and the 32 map tiles.")
        checks.append("Native size column sorting ranks the whole stored scope. A current row can filter by its recorded type.")
        checks.append("Recently viewed exact metric and filter combinations reuse their recorded results without a query worker launch.")
        checks.append("Largest Files combines a type or suffix, filename, and inclusive minimum before ranking, and clears each filter independently.")

        model.changeLargestFilenameQuery(query)
        model.changeLargestFileExtension(suffix)
        model.changeLargestMinimumSize(132)
        try await settled(model)
        model.showFileBreakdown(.sizes)
        try await wait("Size Breakdown did not finish reading the saved scope") {
            if case .loading = model.fileBreakdownPanel { return false }
            return model.fileBreakdownPanel != nil
        }
        guard case .sizes(let sizeReport) = model.fileBreakdownPanel else {
            throw UIVerification.Failure(message: "The stored size report was unavailable")
        }
        try UIVerification.require(sizeReport.usesFilters && sizeReport.rows.count == 1 && sizeReport.rows.first?.band == .belowOneMiB
            && sizeReport.total.names == 2 && sizeReport.total.knownBytes == 132 + 512
            && sizeReport.unmeasured.names == 0, "Size Breakdown ignored the active filename, extension or minimum")
        let cachedReportAt = result.queryWorkerLaunchCountForQualification
        let presentation = model.fileBreakdownPresentation
        model.copyFileBreakdown(presentation: presentation, to: clipboard)
        guard let copied = clipboard.string(forType: .string) else {
            throw UIVerification.Failure(message: "The size breakdown did not reach the clipboard")
        }
        try UIVerification.require(copied.contains("Size Breakdown · " + AnalysisLargestFileMetric.logical.title)
            && copied.contains("Entire scan · Extension .txt · Name contains Generated · At least 132 bytes")
            && copied.contains("2 names · 644 measured bytes") && copied.contains("• " + AnalysisFileSizeBand.belowOneMiB.title)
            && result.queryWorkerLaunchCountForQualification == cachedReportAt,
            "Copy Breakdown lost the report scope, data or cache")
        _ = try await result.sizeBreakdown(in: 0, metric: .logical, fileExtension: suffix, matching: query, minimumBytes: 132)
        try UIVerification.require(result.queryWorkerLaunchCountForQualification == cachedReportAt,
            "The same filtered size report started a second stored query")
        let all = try await result.sizeBreakdown(in: 0, metric: .logical)
        try UIVerification.require(!all.usesFilters && all.total.names == 133
            && all.total.knownBytes == (132 * 133) / 2 + 512, "Filtered counts replaced the whole-scope cached report")
        model.limitLargestFiles(to: .belowOneMiB)
        try await settled(model)
        let clipboardChange = clipboard.changeCount
        model.copyFileBreakdown(presentation: presentation, to: clipboard)
        try UIVerification.require(clipboard.changeCount == clipboardChange,
            "A retired breakdown could still update the clipboard")
        try UIVerification.require(model.largestSizeBand == .belowOneMiB && model.largestMinimumBytes == 132
            && model.largestFilenameQuery == query && model.largestFileExtension == suffix
            && model.rows.map(\.title) == ["Generated outside.txt", "Generated 132.txt"],
            "Opening a size band lost the active filters or its measured rows")
        let directSize = try await result.sizeBreakdown(in: parent.id, metric: .logical, directFilesOnly: true,
            fileExtension: suffix, matching: query, minimumBytes: 132)
        let directRank = try await result.largestFiles(in: parent.id, metric: .logical, inSizeBand: .belowOneMiB,
            fileType: nil, fileExtension: suffix, matching: query, minimumBytes: 132, direct: true, expanded: true)
        try UIVerification.require(directSize.total.names == 1 && directSize.total.knownBytes == 132
            && directRank.files.map(\.row.title) == ["Generated 132.txt"],
            "The direct size band included a nested file")
        model.changeLargestSizeBand(nil)
        try await settled(model)
        try UIVerification.require(model.largestSizeBand == nil && model.largestMinimumBytes == 132
            && model.largestFilenameQuery == query && model.largestFileExtension == suffix,
            "Clearing the band lost another active filter")
        checks.append("Saved size bands use the active extension, name and minimum, preserve direct scope and open the same subset of Largest Files.")

        guard let outside = model.rows.first(where: { $0.title == "Generated outside.txt" }),
              let recordedFolder = model.containingFolderForRanking(outside.id) else {
            throw UIVerification.Failure(message: "The generated nested file is missing from the whole-scan ranking")
        }
        model.select(outside.id)
        model.rankSelectedContainingFolder(outside.id, presentation: model.pagePresentation)
        try UIVerification.require(model.loading && model.title == recordedFolder.title && model.rows.isEmpty
            && model.largestMapRows.isEmpty && model.largestMeasuredShare == nil && model.largestMapShare == nil,
            "The nested folder showed rows or measured totals from the whole scan while loading")
        try await settled(model)
        try UIVerification.require(model.rows.map(\.id) == [outside.id] && model.largestMeasuredShare?.total == 512
            && model.largestFilenameQuery == query && model.largestFileExtension == suffix && model.largestMinimumBytes == 132,
            "Changing folder did not retain its exact recorded rank and filters")

        controller.selectFoldersForVerification()
        try UIVerification.require(model.mode == .browse && model.loading && model.rows.isEmpty
            && model.tableAccessibilityLabel == "Loading recorded observations.",
            "The pending Browse table exposed rows from Largest Files")
        try await settled(model)
        try UIVerification.require(model.rows.map(\.id) == browseRows, "Returning to Browse changed its recorded page")
        try await wait("The native table did not install the returned Browse page") {
            StoredAnalysisTableProbe.latest?.installedRowIDsForQualification == browseRows
        }
        guard let folder = model.rows.first(where: { $0.id == parent.id && $0.kind == .directory }) else {
            throw UIVerification.Failure(message: "The generated parent is missing from Folder Tree")
        }
        model.open(folder)
        try UIVerification.require(model.loading && model.title == folder.title && model.rows.isEmpty,
            "The child folder displayed the previous folder's observations")
        try await settled(model)
        try UIVerification.require(model.rows.contains(where: { $0.id == recordedFolder.id }),
            "The child folder omitted the recorded nested folder")
        model.up()
        try UIVerification.require(model.loading && model.rows.isEmpty,
            "The parent folder displayed the child folder's observations")
        try await settled(model)
        try UIVerification.require(model.rows.map(\.id) == browseRows,
            "Returning from the child folder changed the recorded root page")
        checks.append("Folder Tree and Largest Files clear the previous scope before showing a new folder.")
    }

    private static func verifyBusyPages(_ model: PagedAnalysisBrowserModel, result: StorageAnalysisResult,
                                        initial: [UInt64], checks: inout [String]) async throws {
        guard let wanted = AnalysisFilenameQuery("Generated 132"), let superseded = AnalysisFilenameQuery("Generated 131"),
              let newest = AnalysisFilenameQuery("Generated 001") else {
            throw UIVerification.Failure(message: "Invalid generated ranking filters")
        }
        defer { model.beforeBusyReadRetryForVerification = nil }
        let brief = try await result.suspendReaders()
        defer { brief.release() }
        var attempts = 0
        model.beforeBusyReadRetryForVerification = { attempts += 1; brief.release() }
        model.changeLargestMetric(.allocated)
        try await settled(model)
        let expected = try await result.largestFiles(metric: .allocated)
        try UIVerification.require(attempts == 1 && !model.canRetryPage && model.largestMetric == .allocated
            && model.rows.map(\.id) == expected.files.map(\.id), "A brief stored-reader hold did not resume its same ranking")

        let held = try await result.suspendReaders()
        defer { held.release() }
        attempts = 0
        let before = result.queryWorkerLaunchCountForQualification
        model.beforeBusyReadRetryForVerification = { attempts += 1 }
        model.changeLargestFilenameQuery(wanted)
        try await settled(model)
        try UIVerification.require(attempts == 3 && model.canRetryPage && model.rows.isEmpty
            && model.largestFilenameQuery == wanted && result.queryWorkerLaunchCountForQualification == before,
            "A busy saved page should offer a bounded retry of the same filter without launching a reader")
        held.release()
        model.retryPage()
        try await settled(model)
        try UIVerification.require(!model.canRetryPage && model.rows.map(\.title) == ["Generated 132.txt"]
            && model.largestMetric == .allocated && model.largestFilenameQuery == wanted, "Retry changed the checked page")

        let obsolete = try await result.suspendReaders()
        defer { obsolete.release() }
        let beforeChange = result.queryWorkerLaunchCountForQualification
        attempts = 0
        model.beforeBusyReadRetryForVerification = {
            attempts += 1
            model.changeLargestFilenameQuery(newest)
            obsolete.release()
        }
        model.changeLargestFilenameQuery(superseded)
        try await settled(model)
        try UIVerification.require(attempts == 1 && model.largestFilenameQuery == newest
            && model.rows.map(\.title) == ["Generated 001.txt"]
            && result.queryWorkerLaunchCountForQualification == beforeChange + 1, "A superseded page retry still ran")
        model.changeLargestFilenameQuery(nil)
        model.changeLargestMetric(.logical)
        try await settled(model)
        try UIVerification.require(model.rows.map(\.id) == initial, "Clearing the generated filters changed the original rank")
        checks.append("Busy stored pages retry within their existing scope, stay retryable after the limit and retire superseded reads")
    }

    private static func verifyBusyReports(_ model: PagedAnalysisBrowserModel, result: StorageAnalysisResult,
                                          checks: inout [String]) async throws {
        guard let query = AnalysisFilenameQuery("Generated 132") else {
            throw UIVerification.Failure(message: "Invalid generated breakdown filter")
        }
        defer { model.beforeBusyReadRetryForVerification = nil }
        let brief = try await result.suspendReaders()
        defer { brief.release() }
        var attempts = 0
        model.beforeBusyReadRetryForVerification = { attempts += 1; brief.release() }
        model.setFolderRankingVisible(true)
        try await wait("A briefly busy folder ranking did not recover") {
            if case .topLevel = model.folderRankingPanel { return !model.hasWork }
            return false
        }
        try UIVerification.require(attempts == 1 && model.folderRankingScope == .topLevel,
            "The automatic retry changed the selected folder ranking")

        let heldFolders = try await result.suspendReaders()
        defer { heldFolders.release() }
        let before = result.queryWorkerLaunchCountForQualification
        let oldRanking = model.folderRankingPresentation
        attempts = 0
        model.beforeBusyReadRetryForVerification = { attempts += 1 }
        model.changeFolderRankingScope(.directFiles)
        model.changeFolderRankingMetric(.allocated)
        try await wait("The folder ranking did not expose its bounded busy state") {
            if case .busy = model.folderRankingPanel { return !model.hasWork }
            return false
        }
        heldFolders.release()
        model.retryFolderRanking(presentation: oldRanking)
        try UIVerification.require(attempts == 3 && !model.hasWork && result.queryWorkerLaunchCountForQualification == before,
            "A held folder ranking launched readers or an obsolete Retry action was accepted")
        model.retryFolderRanking(presentation: model.folderRankingPresentation)
        try await wait("Retry did not restore the exact direct-files ranking") {
            if case .directFiles = model.folderRankingPanel { return !model.hasWork }
            return false
        }
        try UIVerification.require(model.folderRankingScope == .directFiles && model.displayedFolderRankingMetric == .allocated,
            "Retry changed the selected folder scope or byte metric")
        model.changeFolderRankingMetric(.logical)
        model.changeFolderRankingScope(.topLevel)
        model.setFolderRankingVisible(false)

        model.changeLargestFilenameQuery(query)
        try await settled(model)
        try await wait("Cancelled folder ranking did not drain") { !model.hasWork }
        let heldBreakdown = try await result.suspendReaders()
        defer { heldBreakdown.release() }
        attempts = 0
        model.showFileBreakdown(.sizes)
        try await wait("Bounded read contention did not leave a retryable size breakdown") {
            if case .busy(.sizes) = model.fileBreakdownPanel { return !model.hasWork }
            return false
        }
        try UIVerification.require(attempts == 3 && !model.canCopyFileBreakdown, "A busy breakdown offered stale data")
        heldBreakdown.release()
        model.retryFileBreakdown(presentation: model.fileBreakdownPresentation)
        try await wait("Retry did not restore the checked size breakdown") {
            if case .sizes = model.fileBreakdownPanel { return !model.hasWork }
            return false
        }
        guard case .sizes(let report) = model.fileBreakdownPanel else {
            throw UIVerification.Failure(message: "The retried size breakdown disappeared")
        }
        try UIVerification.require(report.usesFilters && report.total.names == 1 && report.total.knownBytes == 132,
            "The retried breakdown changed its filename filter or measured contents")
        model.dismissFileBreakdown()

        let obsolete = try await result.suspendReaders()
        defer { obsolete.release() }
        let beforeDismissal = result.queryWorkerLaunchCountForQualification
        model.beforeBusyReadRetryForVerification = { model.dismissFileBreakdown(); obsolete.release() }
        model.showFileBreakdown(.fileTypes)
        try await wait("The dismissed breakdown did not drain") { !model.hasWork }
        try UIVerification.require(model.fileBreakdownPanel == nil && result.queryWorkerLaunchCountForQualification == beforeDismissal,
            "A dismissed breakdown was reopened by its pending read")
        model.changeLargestFilenameQuery(nil)
        try await settled(model)
        checks.append("Busy stored folder rankings and breakdowns retry their own scope, reject stale actions and drain on dismissal")
    }

    private static func verifyRetainedBranchComparison(checks: inout [String]) async throws {
        let earlier = UUID(), later = UUID(), first = Data("Project".utf8), second = Data("Archive".utf8)
        let filename = Data("Draft.txt".utf8)
        let prior = AnalysisRefreshComparison.TopLevelSizes(catalog: earlier, sizes: [
            first: .init(id: 1, bytes: 100), second: .init(id: 2, bytes: 10),
        ])
        let updated = AnalysisRefreshComparison.TopLevelSizes(catalog: later, sizes: [
            first: .init(id: 4, bytes: 300), second: .init(id: 5, bytes: 35),
        ])
        let probe = BranchReadProbe()
        let snapshot = await AnalysisRefreshComparison.BranchSnapshot.prepare(prior: prior, currentCatalog: later,
            budget: .milliseconds(300), previous: { parent in
                if parent == 1 { return .init(catalog: earlier, sizes: [:], files: [filename: 100]) }
                guard parent == 2 else { return nil }
                do { try await Task.sleep(for: .seconds(20)) }
                catch { await probe.recordCancellation(); throw error }
                return nil
            }, updated: { parent in
                if parent == 0 { return updated }
                guard parent == 4 else { return nil }
                return .init(catalog: later, sizes: [:], files: [filename: 300], fileNodes: [filename: 11])
            })
        let drained = await probe.cancelled
        try UIVerification.require(drained && snapshot?.current.catalog == later && snapshot?.priorCatalog == earlier
            && snapshot?.current.sizes[second]?.bytes == 35 && snapshot?.branches[second] == nil
            && snapshot?.branches[first]?.rows(for: .logical)?.entries.first?.currentFile == 11,
            "The comparison discarded completed reads or retained an unfinished branch after the deadline")
        checks.append("An unfinished branch drains on deadline while the exact root and completed branch remain available.")

        let equal = Data("Balanced".utf8), unchanged = Data("Unchanged".utf8), smaller = Data("Small".utf8)
        let gained = Data("Grew.txt".utf8), lost = Data("Shrank.txt".utf8), empty = Data("Empty.txt".utf8)
        let balanced = AnalysisRefreshComparison.TopLevelSizes(catalog: earlier, sizes: [
            equal: .init(id: 1, bytes: 100, allocatedBytes: 4_096, regularFiles: 2),
            unchanged: .init(id: 2, bytes: 300, allocatedBytes: 8_192, regularFiles: 1),
            smaller: .init(id: 3, bytes: 200, allocatedBytes: 4_096, regularFiles: 1),
        ])
        let laterBalanced = AnalysisRefreshComparison.TopLevelSizes(catalog: later, sizes: [
            equal: .init(id: 4, bytes: 100, allocatedBytes: 4_096, regularFiles: 3),
            unchanged: .init(id: 5, bytes: 300, allocatedBytes: 8_192, regularFiles: 1),
            smaller: .init(id: 6, bytes: 200, allocatedBytes: 4_096, regularFiles: 1),
        ])
        let neutral = await AnalysisRefreshComparison.BranchSnapshot.prepare(prior: balanced, currentCatalog: later,
            budget: .seconds(2), previous: { parent in
                switch parent {
                case 1: .init(catalog: earlier, sizes: [:], files: [gained: 25, lost: 75], allocatedFiles: [gained: 0, lost: 4_096])
                case 2: .init(catalog: earlier, sizes: [:], files: [filename: 300], allocatedFiles: [filename: 8_192])
                case 3: .init(catalog: earlier, sizes: [:], files: [filename: 200])
                default: nil
                }
            }, updated: { parent in
                switch parent {
                case 0: laterBalanced
                case 4: .init(catalog: later, sizes: [:], files: [gained: 75, lost: 25, empty: 0],
                              allocatedFiles: [gained: 4_096, lost: 0, empty: 0], fileNodes: [gained: 11, lost: 12, empty: 13])
                case 5: .init(catalog: later, sizes: [:], files: [filename: 300], allocatedFiles: [filename: 8_192])
                case 6: .init(catalog: later, sizes: [:], files: [gained: 200], fileNodes: [gained: 14])
                default: nil
                }
            })
        let changes = neutral?.branches[equal]
        try UIVerification.require(changes?.rows(for: .logical)?.total == 3
            && changes?.rows(for: .logical, direction: .increases)?.entries.map(\.id.name) == [gained]
            && changes?.rows(for: .logical, direction: .decreases)?.entries.map(\.id.name) == [lost]
            && changes?.rows(for: .allocated, direction: .increases)?.entries.first?.currentFile == 11
            && neutral?.branches[unchanged]?.rows(for: .logical) == nil && neutral?.branches[smaller] == nil,
            "A neutral folder missed opposing changes, or zero-byte additions appeared as decreases")
        checks.append("A bounded comparison measures selected folders with unchanged totals and ranks opposite changes by the selected metric.")
    }

    private static func verifyChangedFolderRanking(_ controller: StorageAnalysisWindowController, result: StorageAnalysisResult,
        source: URL, update: PagedStorageScanUpdate, summary: StoredAnalysisSummary, report: AnalysisAttributionReport,
        checks: inout [String]) async throws {
        let name = Data("Archive".utf8)
        guard let current = try await AnalysisRefreshComparison.TopLevelSizes.read(from: result),
              let folder = current.sizes[name],
              var comparison = AnalysisRefreshComparison(from: summary, priorReport: report, to: summary, report: report,
                date: .now, previousCoverage: update.coverage, coverage: update.coverage),
              let model = controller.pagedModelForVerification else {
            throw UIVerification.Failure(message: "Generated comparison inputs are missing")
        }
        var before = current.sizes
        before.removeValue(forKey: name)
        let rootName = Data("Readme.txt".utf8)
        guard let node = current.fileNodes[rootName], current.files?[rootName] == 1_024 else {
            throw UIVerification.Failure(message: "The stored comparison did not bind the root file's size and node")
        }
        let removed = Data("Old.txt".utf8)
        let removedAllocation: UInt64 = 64 << 10
        let previous = AnalysisRefreshComparison.TopLevelSizes(catalog: UUID(), sizes: before, files: [removed: 4_096],
            allocatedFiles: [removed: removedAllocation])
        comparison.compareTopLevelItems(from: previous, to: current)
        try UIVerification.require(comparison.rootFileChanges == [
            .init(id: removed, size: .init(from: 4_096, to: 0)),
            .init(id: rootName, size: .init(from: 0, to: 1_024), currentFile: node),
        ], "The stored comparison did not rank only changed names at the measured root")
        let olderNames = Dictionary(uniqueKeysWithValues: (0..<40).map { (Data("Removed-\($0).txt".utf8), UInt64(4_096 + $0)) })
        let crowdedPrior = AnalysisRefreshComparison.TopLevelSizes(catalog: UUID(), sizes: before, files: olderNames)
        var crowded = comparison
        crowded.compareTopLevelItems(from: crowdedPrior, to: current)
        let increases = crowded.logical.rootFileRanks.rows(for: .increases)
        let decreases = crowded.logical.rootFileRanks.rows(for: .decreases)
        let branches = AnalysisRefreshComparison.BranchChanges(from: crowdedPrior, to: current)
        try UIVerification.require(!crowded.rootFileChanges.contains { $0.id == rootName }
            && increases.entries.map(\.currentFile) == [node] && increases.total == 1
            && decreases.entries.count == 4 && decreases.total == 40
            && branches.rows(for: .logical)?.entries.contains { $0.id.name == rootName } == false
            && branches.rows(for: .logical, direction: .increases)?.entries.contains { $0.currentFile == node } == true
            && branches.rows(for: .logical, direction: .decreases)?.total == 40,
            "The directional ranks filtered the already shortened overall rank")
        checks.append("Recorded comparisons rank increases and decreases independently before the display limit.")
        var incomplete = comparison
        incomplete.compareTopLevelItems(from: previous, to: .init(catalog: current.catalog, sizes: current.sizes, files: nil))
        try UIVerification.require(incomplete.rootFileChanges.isEmpty && incomplete.folderChanges == comparison.folderChanges,
            "An incomplete file observation should withhold name deltas and preserve the folder comparison")
        guard let growth = comparison.folderChanges?.rows.first else {
            throw UIVerification.Failure(message: "Generated folder delta is missing")
        }
        controller.selectOverviewForVerification()
        controller.renderPaged(root: source, update: update, summary: summary, report: report, comparison: comparison)
        var stale = comparison
        stale.compareTopLevelItems(from: previous, to: .init(catalog: UUID(), sizes: current.sizes))
        let priorLocationAction = controller.onLocationAction
        defer { controller.onLocationAction = priorLocationAction }
        var located: [UInt64] = []
        var actions: [StoredLocationAction] = []
        controller.onLocationAction = { candidate, node, action, completion in
            if candidate.id == result.id { located.append(node); actions.append(action) }
            completion("")
        }
        guard let oldRow = comparison.rootFileChanges.first, let liveRow = comparison.rootFileChanges.last else {
            throw UIVerification.Failure(message: "The compared file rows are missing")
        }
        controller.openComparedFileForVerification(oldRow, comparison: comparison, metric: .logical, action: .showInExplorer)
        controller.openComparedFileForVerification(liveRow, comparison: stale, metric: .logical, action: .showInExplorer)
        controller.openComparedFileForVerification(liveRow, comparison: comparison, metric: .logical, action: .reviewTrash)
        try UIVerification.require(located.isEmpty, "A removed or obsolete compared file acquired a location action")
        controller.openComparedFileForVerification(liveRow, comparison: comparison, metric: .logical, action: .showInExplorer)
        let resolved = try await result.resolveLocation(node: node, retainingAccess: source)
        try UIVerification.require(located == [node] && actions == [.showInExplorer]
            && resolved.url.path == source.appendingPathComponent("Readme.txt").path,
            "The live comparison did not route the exact current file through stored location checks")
        controller.rankChangedFolderForVerification(growth, comparison: stale)
        try UIVerification.require(controller.overviewVisibleForVerification, "An obsolete comparison changed the current scope")
        controller.rankChangedFolderForVerification(growth, comparison: comparison)
        try await settled(model)
        let ranked = try await result.largestFiles(in: folder.id, metric: .logical, fileType: nil)
        try UIVerification.require(model.isRankingFolder && model.title == "Archive" && !controller.overviewVisibleForVerification
            && model.rows.map(\.id) == ranked.files.map(\.id) && !ranked.files.isEmpty
            && ranked.files.allSatisfy { $0.rawRelativePath.starts(with: Data("Archive/".utf8)) },
            "The changed folder action did not read only its exact stored ranking")
        guard let allocated = comparison.allocated,
              let growthInAllocation = allocated.folders?.rows.first(where: { $0.id == name }),
              let fileAllocated = current.allocatedFiles?[rootName] else {
            throw UIVerification.Failure(message: "The complete saved recording did not provide its allocated measurements")
        }
        let expectedAllocation: [AnalysisRefreshComparison.RootFileChange] = [
            .init(id: removed, size: .init(from: removedAllocation, to: 0)),
        ] + (fileAllocated == 0 ? [] : [.init(id: rootName, size: .init(from: 0, to: fileAllocated), currentFile: node)])
        try UIVerification.require(allocated.rootFiles == expectedAllocation && allocated.total.magnitude == 0,
            "Allocated deltas used logical sizes or changed the matched-scan total")
        controller.selectOverviewForVerification()
        controller.rankChangedFolderForVerification(growthInAllocation, comparison: comparison, metric: .allocated)
        try await settled(model)
        let allocatedRating = try await result.largestFiles(in: folder.id, metric: .allocated, fileType: nil)
        try UIVerification.require(!controller.overviewVisibleForVerification && model.isRankingFolder
            && model.rows.map(\.id) == allocatedRating.files.map(\.id),
            "The allocated comparison did not request its stored allocated ranking")
        checks.append("Refresh compares root files in both size metrics and checks the exact changed folder before ranking it")

        guard let children = try await AnalysisRefreshComparison.TopLevelSizes.read(from: result, within: folder.id),
              var earlierFiles = children.files, let child = earlierFiles.keys.sorted(by: { $0.lexicographicallyPrecedes($1) }).first,
              let bytes = earlierFiles.removeValue(forKey: child), let childID = children.fileNodes[child] else {
            throw UIVerification.Failure(message: "Generated balanced folder files are missing")
        }
        earlierFiles[removed] = bytes
        let earlierRoot = AnalysisRefreshComparison.TopLevelSizes(catalog: previous.catalog, sizes: current.sizes, files: current.files)
        let earlierChildren = AnalysisRefreshComparison.TopLevelSizes(catalog: previous.catalog, sizes: children.sizes, files: earlierFiles)
        let checkedBranch = AnalysisRefreshComparison.BranchChanges(from: earlierChildren, to: children)
        var balanced = comparison
        balanced.compareTopLevelItems(from: earlierRoot, to: current,
            branchSnapshot: .init(priorCatalog: earlierRoot.catalog, current: current, branches: [name: checkedBranch]))
        guard let unchanged = balanced.folderChanges?.sameSize.first, unchanged.currentFolder == folder.id,
              let currentChild = checkedBranch.rows(for: .logical, direction: .increases)?.entries.first,
              currentChild.currentFile == childID else {
            throw UIVerification.Failure(message: "The current unchanged-size folder lost its recorded child change")
        }
        controller.selectOverviewForVerification()
        controller.renderPaged(root: source, update: update, summary: summary, report: report, comparison: balanced)
        controller.openComparedFolderForVerification(unchanged, comparison: balanced, metric: .logical, action: .properties)
        controller.openComparedBranchItemForVerification(currentChild, in: name, comparison: balanced, metric: .logical, action: .copyPath)
        try UIVerification.require(balanced.folderChanges?.rows.isEmpty == true && Array(located.suffix(2)) == [folder.id, childID]
            && Array(actions.suffix(2)) == [.properties, .copyPath], "The balanced folder or its live child lost their checked locations")
        controller.rankChangedFolderForVerification(unchanged, comparison: balanced)
        try await settled(model)
        try UIVerification.require(model.isRankingFolder && model.rows.map(\.id) == ranked.files.map(\.id),
            "An equal-sized folder did not open the current stored ranking")
        checks.append("A folder with the same total opens its checked current ranking and preserves exact child actions.")
    }

    private static func verifyExpandedDirectFolders(_ scanner: StorageScanner, under root: URL,
                                                    checks: inout [String]) async throws {
        let source = root.appendingPathComponent("expanded-folders", isDirectory: true)
        try await Task.detached {
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            for size in 1...52 {
                let parent = source.appendingPathComponent("Folder \(size)", isDirectory: true)
                let folder = size >= 51 ? parent.appendingPathComponent("Cache", isDirectory: true) : parent
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data(repeating: 65, count: size).write(to: folder.appendingPathComponent("Draft.txt"), options: .withoutOverwriting)
            }
            try Data(repeating: 66, count: 128).write(to: source.appendingPathComponent("Picture.png"), options: .withoutOverwriting)
            for (name, size) in [("Generated Notes", 12), (".generated-note", 13), ("Readme.unsupported suffix", 14),
                                 ("Folder 52/Cache/Generated Nested", 18)] {
                try Data(repeating: 65, count: size).write(to: source.appendingPathComponent(name), options: .withoutOverwriting)
            }
        }.value
        let storage = try AnalysisResultStorage(directory: root.appendingPathComponent("expanded-folder-catalog"),
            sessionByteLimit: 8 << 20, poolByteLimit: 8 << 20)
        let session = try scanner.startPaged(root: source, storage: storage, retainingAccess: "Generated folder ranking fixture")
        defer { session.cancel() }
        var finished: StorageAnalysisResult?
        for await update in session.updates where update.workerDrained { finished = update.result }
        await session.waitUntilDrained()
        guard let result = finished else { throw UIVerification.Failure(message: "Missing expanded folder rank fixture") }
        let model = PagedAnalysisBrowserModel(result: result, title: "Generated Folders")
        defer { model.close() }
        func currentReport() -> StoredLargestDirectFolders? {
            if case .directFiles(let report) = model.folderRankingPanel { return report }
            return nil
        }
        model.setFolderRankingVisible(true)
        model.changeFolderRankingScope(.directFiles)
        try await wait("Read the compact direct-folder ranking") { currentReport()?.rankableFolders == 53 }
        try UIVerification.require(model.offersExpandedDirectFolders && currentReport()?.folders.count == 12,
            "Direct-folder ranking did not initially offer up to 12 folders")
        model.changeFolderRankingType(.textAndSource)
        try await wait("Rank text folders in the compact view") { currentReport()?.rankableFolders == 52 }
        let repeated = model.folderRankingTiles.prefix(2)
        let expectedTargets = currentReport()?.folders.prefix(2).map { PagedAnalysisBrowserModel.RankedFolderTile.Target.folder($0.id) }
        try UIVerification.require(repeated.map(\.slice.title) == ["Folder 52/Cache", "Folder 51/Cache"]
            && repeated.compactMap(\.target) == expectedTargets,
            "The map did not distinguish same-named ranked folders using their recorded paths")
        checks.append("The Direct Files map distinguishes same-named folders by their recorded paths.")
        let compact = currentReport()?.folders.map(\.id)
        let before = result.queryWorkerLaunchCountForQualification
        model.toggleExpandedDirectFolders()
        try UIVerification.require(model.showsPreviousFolderRanking && model.showsExpandedDirectFolders,
            "The expanded query cleared the previous folder measurements")
        try await wait("Read up to 48 direct folders from the same scan") { currentReport()?.folders.count == 48 }
        guard let expanded = currentReport() else { throw UIVerification.Failure(message: "Missing expanded report") }
        let logical = expanded.folders.compactMap { $0.value.bytes.dataLogical.knownBytes }
        try UIVerification.require(logical == (5...52).reversed().map(UInt64.init)
            && expanded.fileType == .textAndSource && expanded.total.bytes.dataLogical.knownBytes == 1_378
            && expanded.remainder.counts.regularFiles == 4 && expanded.remainder.bytes.dataLogical.knownBytes == 10
            && compact == Array(expanded.folders.prefix(12).map(\.id))
            && result.queryWorkerLaunchCountForQualification == before + 1,
            "The expanded result lost its type, order, total or independent cache key")
        model.toggleExpandedDirectFolders()
        try await wait("Restore the compact report from the same result") { currentReport()?.folders.count == 12 }
        try UIVerification.require(currentReport()?.folders.map(\.id) == compact && !model.showsExpandedDirectFolders
            && result.queryWorkerLaunchCountForQualification == before + 1,
            "Returning to 12 re-ran the earlier query or discarded the selected type")
        guard let suffix = AnalysisFileExtension(".TXT") else { throw UIVerification.Failure(message: "Missing test extension") }
        let beforeSuffix = result.queryWorkerLaunchCountForQualification
        model.changeFolderRankingExtension(suffix, presentation: model.folderRankingPresentation)
        try await wait("Read exact extension-matched folders") { currentReport()?.fileExtension == suffix }
        try UIVerification.require(currentReport()?.fileType == nil && currentReport()?.folders.map(\.id) == compact
            && result.queryWorkerLaunchCountForQualification == beforeSuffix + 1,
            "The extension did not replace the type or query its own report")
        model.toggleExpandedDirectFolders()
        try await wait("Expand the exact extension report") { currentReport()?.folders.count == 48 }
        try UIVerification.require(currentReport()?.fileExtension == suffix && currentReport()?.folders.map(\.id) == expanded.folders.map(\.id)
            && currentReport()?.remainder == expanded.remainder && result.queryWorkerLaunchCountForQualification == beforeSuffix + 2,
            "Changing the folder limit discarded the current extension")
        model.toggleExpandedDirectFolders()
        try await wait("Return to the cached extension report") { currentReport()?.folders.count == 12 }
        try UIVerification.require(currentReport()?.fileExtension == suffix && result.queryWorkerLaunchCountForQualification == beforeSuffix + 2,
            "The compact extension view was not reused")
        model.changeFolderRankingType(nil)
        try await wait("Remove the extension filter") { currentReport()?.rankableFolders == 53 }
        try UIVerification.require(currentReport()?.fileExtension == nil && currentReport()?.fileType == nil,
            "Removing the extension retained a filter in the unfiltered report")
        model.setFolderRankingVisible(false)
        model.changeMode(.largest)
        try await settled(model)
        model.showFileBreakdown(.extensions)
        try await wait("Read the exact unsupported extension group") {
            if case .report(.exact) = model.fileBreakdownPanel { return true }
            return false
        }
        guard case .report(.exact(let breakdown)) = model.fileBreakdownPanel else {
            throw UIVerification.Failure(message: "Missing extension breakdown")
        }
        try UIVerification.require(model.canFilterWithoutSupportedExtension && breakdown.withoutExtension.names == 4
            && breakdown.withoutExtension.knownBytes == 57, "The group omitted an unsupported suffix or counted a regular extension")
        let withoutSuffix = AnalysisFileExtension.withoutSupportedSuffix
        model.limitLargestFiles(to: withoutSuffix)
        try await settled(model)
        try UIVerification.require(model.largestFileExtension == withoutSuffix && model.fileBreakdownPanel == nil
            && model.rows.map(\.title) == ["Generated Nested", "Readme.unsupported suffix", ".generated-note", "Generated Notes"]
            && model.largestMeasuredShare?.total == 57, "The group did not rank the same names and bytes as its breakdown")
        let direct = try await result.largestDirectFiles(in: 0, metric: .logical, filter: .suffix(withoutSuffix))
        try UIVerification.require(direct.files.map(\.row.title) == ["Readme.unsupported suffix", ".generated-note", "Generated Notes"]
            && direct.measuredBytes == 39, "The immediate-scope rank included a nested file")
        let nameFilter = AnalysisFilenameQuery("generated")!
        let size = try await result.sizeBreakdown(in: 0, metric: .logical,
            fileExtension: withoutSuffix, matching: nameFilter, minimumBytes: 13)
        try UIVerification.require(size.total.names == 2 && size.total.knownBytes == 31,
            "The size breakdown lost the filter for names without a supported extension")
        checks.append("Extension Breakdown opens the exact names without supported suffixes and retains direct folder, filename and size filters.")

        model.setFolderRankingVisible(true)
        model.changeFolderRankingScope(.directFiles)
        try UIVerification.require(model.canFilterFolderRankingWithoutSupportedExtension,
            "Folder ranking withheld its supported extensionless filter")
        let previous = model.folderRankingPresentation
        model.changeFolderRankingExtension(withoutSuffix, presentation: previous)
        model.changeFolderRankingExtension(AnalysisFileExtension("txt")!, presentation: previous)
        try await wait("Rank the direct folders containing names without a supported extension") {
            guard case .directFiles(let current) = model.folderRankingPanel else { return false }
            return current.fileExtension == withoutSuffix
        }
        guard case .directFiles(let directFolders) = model.folderRankingPanel else {
            throw UIVerification.Failure(message: "Missing the direct extensionless folder ranking")
        }
        try UIVerification.require(directFolders.folders.map { $0.recordedLocationLabel }
            == ["Scan Root", "Folder 52/Cache"] && directFolders.folders.map { $0.value.bytes.dataLogical.knownBytes } == [39, 18]
            && directFolders.total.counts.regularFiles == 4, "The filter lost its direct folder scope or included a supported suffix")
        model.changeFolderRankingScope(.topLevel)
        try await wait("Keep the same extension filter in Top Level") {
            guard case .topLevel(let current) = model.folderRankingPanel else { return false }
            return current.fileExtension == withoutSuffix
        }
        guard case .topLevel(let groupedFolders) = model.folderRankingPanel else {
            throw UIVerification.Failure(message: "Missing the top-level extensionless folder ranking")
        }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        model.copyFolderRanking(presentation: model.folderRankingPresentation, to: board)
        try UIVerification.require(groupedFolders.value.bytes.dataLogical.knownBytes == 57
            && groupedFolders.value.counts.regularFiles == 4
            && board.string(forType: .string)?.contains("Entire scan · No supported extension") == true,
            "The inclusive ranking or report lost its exact filter")
        checks.append("Largest Folders ranks names without supported extensions in Direct Files and Top Level without another filesystem scan.")
        model.close()
        await model.waitUntilQueriesDrained()
        checks.append("Direct Files expands from 12 to 48 checked folders and caches each exact type or extension and limit independently.")
    }

    private static func verifyDirectFolderRanking(_ controller: StorageAnalysisWindowController,
        result: StorageAnalysisResult, source: URL, checks: inout [String]) async throws {
        controller.selectOverviewForVerification()
        guard let model = controller.pagedModelForVerification, let content = controller.window?.contentView,
              let tabs = UIVerification.viewTree(from: content).compactMap({ $0 as? NSSegmentedControl })
                  .first(where: { $0.accessibilityIdentifier() == "storage-analysis-result-view" }),
              let index = (0..<tabs.segmentCount).first(where: { tabs.label(forSegment: $0) == "Largest Folders" }),
              let action = tabs.action else {
            throw UIVerification.Failure(message: "Native stored browser missing")
        }
        controller.selectFoldersForVerification()
        try await settled(model)
        let names = try await result.sortedPage(order: .nameAscending)
        try UIVerification.require(model.sortOrder == .nameAscending && model.rows.count > 1
            && model.rows.map(\.id) == names.rows.map(\.id),
            "Folder Tree did not start on the checked name page")
        model.changeSort(.logicalDescending)
        try await settled(model)
        let sizes = try await result.sortedPage(order: .logicalDescending)
        try UIVerification.require(model.rows.map(\.id) == sizes.rows.map(\.id),
            "The explicit logical sort did not load the checked size page")
        controller.selectOverviewForVerification()
        checks.append("Folder Tree uses the indexed name page by default and keeps explicit size sorting")
        func openRanking() throws {
            try UIVerification.require(tabs.isEnabled(forSegment: index), "The checked scan did not offer a folder ranking")
            tabs.selectedSegment = index
            try UIVerification.require(NSApp.sendAction(action, to: tabs.target, from: tabs)
                && controller.largestFoldersVisibleForVerification, "Largest Folders was not reachable directly from Overview")
        }
        try openRanking()
        try await wait("The top-level folder ranking did not settle") {
            if case .topLevel = model.folderRankingPanel { return true }
            return false
        }
        guard case .topLevel(let branches) = model.folderRankingPanel,
              let archive = branches.rows.first(where: { $0.title == "Archive" })?.folder else {
            throw UIVerification.Failure(message: "Largest Folders did not start with the top-level breakdown")
        }
        let ranked = branches.rows.filter { $0.folder != nil }
        try UIVerification.require(model.folderRankingScope == .topLevel
            && ranked.map(\.title) == ["Archive", "Build"]
            && ranked.compactMap { $0.value.bytes.dataLogical.knownBytes } == [270_336, 65_536]
            && branches.rows.first(where: { $0.folder == nil })?.value.bytes.dataLogical.knownBytes == 1_024
            && branches.value.bytes.dataLogical.knownBytes == 336_896,
            "Top-level results failed to combine descendant files or show root files separately")
        let map = model.folderRankingTiles
        try UIVerification.require(map.compactMap(\.slice.bytes) == [270_336, 65_536, 1_024]
            && map.first?.target == .folder(archive) && map.last?.target == .directFiles && map.last?.slice.canOpen == true,
            "The folder map did not preserve the measured branches and separate root files")
        try await wait("Largest Folders did not expose the size-map control") {
            UIVerification.ownedAccessibilityControls(in: content, roles: ["AXButton", "AXCheckBox"])
                .contains { $0.name == "Size Map" }
        }
        let ownRecordedShare = (1_024.0 / 336_896.0).formatted(.percent.precision(.fractionLength(0...1)))
        try await wait("Ranked folders show the observed share for files directly in the scan root") {
            UIVerification.ownedAccessibilityButtons(in: content).contains {
                $0.name == "Files directly in this folder" && $0.stringValue?.contains("\(ownRecordedShare) of recorded size") == true
            }
        }
        try UIVerification.require(AnalysisMeasuredShare.fraction(nil, of: 1_024) == nil
            && AnalysisMeasuredShare.fraction(0, of: 0) == nil && AnalysisMeasuredShare.fraction(1_025, of: 1_024) == nil
            && AnalysisMeasuredShare.fraction(0, of: 1_024) == 0 && AnalysisMeasuredShare.fraction(256, of: 1_024) == 0.25,
            "Recorded share conflated missing size, an inconsistent total and a measured zero")
        let fileTypes = StoredAnalysisDrillTarget.filtered(folder: archive, facet: .fileTypes, key: 0)
        let filtered = try await result.breakdown(fileTypes, metric: .dataLogical)
        try UIVerification.require(filtered.filter == fileTypes && filtered.value.counts.regularFiles == 4
            && filtered.value.bytes.dataLogical.knownBytes == 270_336
            && filtered.rows.map(\.title) == ["Movies", "Files directly in this folder"],
            "The selected type breakdown included another branch or omitted its direct files")
        checks.append("Filtered breakdown walks the selected recorded branch and keeps its own descendant and direct-file totals")
        let presentation = model.folderRankingPresentation
        var resolved: ResolvedAnalysisLocation?
        var requests: [StoredLocationAction] = []
        controller.onLocationAction = { result, node, action, completion in
            requests.append(action)
            Task {
                resolved = try? await result.resolveLocation(node: node, retainingAccess: "Generated analysis fixture")
                completion(resolved == nil ? "Location unavailable" : "Location checked")
            }
        }
        model.act(.reviewTrash, onRankedFolder: archive, presentation: presentation)
        model.act(.copyPath, onRankedFolder: UInt64.max, presentation: presentation)
        model.act(.properties, onRankedFolder: archive, presentation: presentation)
        try await wait("The ranked folder location did not settle") { !model.actionRunning }
        try UIVerification.require(requests == [.properties] && resolved?.kind == .directory
            && resolved?.url.path == source.appendingPathComponent("Archive").path,
            "A ranking action missed the exact stored folder or admitted an unlisted or Trash action")
        var lateLocation: ((String) -> Void)?
        var cancelledLocation: UUID?
        controller.onLocationAction = { _, _, action, completion in
            requests.append(action); lateLocation = completion
        }
        controller.onCancelLocationAction = { cancelledLocation = $0 }
        model.act(.showInExplorer, onRankedFolder: archive, presentation: presentation)
        model.changeFolderRankingMetric(.allocated)
        lateLocation?("A retired location")
        let updatingPresentation = model.folderRankingPresentation
        try UIVerification.require(model.showsPreviousFolderRanking && model.displayedFolderRankingMetric == .logical
            && model.folderRankingTiles.compactMap(\.slice.bytes) == map.compactMap(\.slice.bytes)
            && model.folderRankingTiles.allSatisfy { !$0.slice.canOpen },
            "Changing the folder metric replaced or activated the previous size map before the new result")
        model.act(.copyPath, onRankedFolder: archive, presentation: presentation)
        model.rankFiles(fromFolderRanking: archive, presentation: presentation)
        model.act(.properties, onRankedFolder: archive, presentation: updatingPresentation)
        model.rankFiles(fromFolderRanking: archive, presentation: updatingPresentation)
        model.showRankedFileBreakdown(.fileTypes, folder: archive, presentation: updatingPresentation)
        try UIVerification.require(cancelledLocation == result.id && !model.actionRunning && model.actionMessage.isEmpty
            && requests == [.properties, .showInExplorer] && model.showsFolderRanking && model.fileBreakdownPanel == nil,
            "Changing the metric failed to retire a pending or obsolete ranked location action")
        controller.onLocationAction = nil; controller.onCancelLocationAction = nil
        model.changeFolderRankingMetric(.logical)
        try await wait("The original ranking metric was not restored") {
            if case .topLevel = model.folderRankingPanel { return !model.showsPreviousFolderRanking && model.displayedFolderRankingMetric == .logical }
            return false
        }
        checks.append("Ranked folders keep their previous measurements during metric changes and disable actions until the current ranking returns.")
        model.showRankedFileBreakdown(.extensions, folder: archive, presentation: presentation)
        model.showRankedFileBreakdown(.extensions, folder: UInt64.max, presentation: model.folderRankingPresentation)
        try UIVerification.require(model.rankedFolderBreakdownSelection == nil && model.fileBreakdownPanel == nil,
            "An obsolete or unlisted folder opened an extension report")
        model.showRankedFileBreakdown(.extensions, folder: archive, presentation: model.folderRankingPresentation)
        try await wait("The selected folder's extension breakdown did not settle") {
            if case .report = model.fileBreakdownPanel { return true }
            return false
        }
        guard let extensionFolder = model.rankedFolderBreakdownSelection,
              case .report(.exact(let extensions)) = model.fileBreakdownPanel,
              let suffix = extensions.rows.first?.fileExtension else {
            throw UIVerification.Failure(message: "The ranked folder's extension report is missing")
        }
        try UIVerification.require(extensionFolder.title == "Archive" && extensions.rows.count == 1 && suffix.value == "bin"
            && extensions.total.names == 4 && extensions.total.knownBytes == 270_336,
            "Extension grouping used the whole scan or omitted the selected folder's descendants")
        let fullShare = 1.0.formatted(.percent.precision(.fractionLength(0...1)))
        try await wait("The selected folder breakdown shows shares relative to that folder's own recorded size") {
            let labels = UIVerification.ownedAccessibilityTexts(in: content)
            return labels.contains("Share") && labels.contains("\(fullShare) of recorded size")
        }
        checks.append("Ranked folders and extension groups display shares of their own measured totals, with unknown sizes kept separate")
        model.limitLargestFiles(to: suffix, in: extensionFolder)
        try await settled(model)
        try UIVerification.require(model.isRankingFolder && model.title == "Archive" && model.largestFileExtension == suffix
            && model.fileBreakdownPanel == nil && model.rankedFolderBreakdownSelection == nil
            && Set(model.rows.map(\.title)) == Set(["Clip.bin", "Alias.bin", "Top.bin", "Zero.bin"]),
            "The extension selection did not rank only the files in its branch")
        try UIVerification.require(model.largestMeasuredShare?.shown == 270_336 && model.largestMeasuredShare?.total == 270_336,
            "Ranked coverage did not retain the selected metric and folder totals")
        guard result.supportsLargestFilesByName, let needle = AnalysisFilenameQuery("cLiP"),
              let miss = AnalysisFilenameQuery("archive") else {
            throw UIVerification.Failure(message: "The checked scanner did not offer filename ranking")
        }
        model.changeLargestFilenameQuery(needle)
        try await settled(model)
        try UIVerification.require(model.isRankingFolder && model.largestFileExtension == suffix
            && model.rows.map(\.title) == ["Clip.bin"] && model.largestMeasuredShare?.total == 131_072,
            "The stored filename search included a folder name or left its checked branch")
        model.changeLargestFilenameQuery(miss)
        try await settled(model)
        try UIVerification.require(model.rows.isEmpty && model.message == "No recorded files match these filters.",
            "A different filename search reused the earlier result")
        checks.append("A private filename query ranks only matching metadata in the checked branch and reports an empty result.")
        func rankedFileCommand(_ title: String) async throws -> NSMenuItem {
            try await wait("Install the current file ranking") {
                StoredAnalysisTableProbe.latest?.window === controller.window
                    && StoredAnalysisTableProbe.latest?.installedRowIDsForQualification == model.rows.map(\.id)
            }
            guard let row = model.rows.firstIndex(where: { $0.title == "Clip.bin" }),
                  let action = StoredAnalysisTableProbe.latest?.contextMenu?(row)?.item(withTitle: title) else {
                throw UIVerification.Failure(message: "The ranked file omitted \(title)")
            }
            return action
        }
        model.clearLargestFilters()
        model.changeLargestFilenameQuery(needle)
        try await settled(model)
        let stale = try await rankedFileCommand("Largest .bin Files")
        let staleFolder = try await rankedFileCommand("Largest Files in Containing Folder")
        model.clearLargestFilters()
        try await settled(model)
        if let selector = stale.action { NSApp.sendAction(selector, to: stale.target, from: stale) }
        if let selector = staleFolder.action { NSApp.sendAction(selector, to: staleFolder.target, from: staleFolder) }
        try UIVerification.require(model.largestFileExtension == nil && model.title == "Archive", "A menu from a retired ranking took control")
        let command = try await rankedFileCommand("Largest .bin Files")
        guard let selector = command.action, NSApp.sendAction(selector, to: command.target, from: command) else {
            throw UIVerification.Failure(message: "The ranked file did not open its extension filter")
        }
        try await settled(model)
        try UIVerification.require(model.isRankingFolder && model.largestFileExtension == suffix
            && Set(model.rows.map(\.title)) == Set(["Clip.bin", "Alias.bin", "Top.bin", "Zero.bin"]),
            "The ranked row did not filter the same stored scope by its verified suffix")
        checks.append("The native ranked-file menu filters its own folder by extension and rejects a retired menu")
        let containing = try await rankedFileCommand("Largest Files in Containing Folder")
        guard let action = containing.action, NSApp.sendAction(action, to: containing.target, from: containing) else {
            throw UIVerification.Failure(message: "The native containing-folder command did not dispatch")
        }
        try await settled(model)
        try UIVerification.require(model.title == "Movies" && model.largestFileExtension == suffix
            && model.largestMetric == .logical && model.rows.map(\.title) == ["Alias.bin", "Clip.bin", "Zero.bin"]
            && model.rows.allSatisfy { model.containingFolderForRanking($0.id) == nil },
            "The containing folder did not reuse the exact stored parent and current metric and filter")
        checks.append("Largest Files narrows a recorded row to its own containing folder and keeps the metric and filter")
        let rankedMap = StorageTileMapLayout(bytes: Array(repeating: 1, count: 32) + [32], size: .init(width: 200, height: 100))
        guard let remainder = rankedMap.tiles.first(where: { $0.id == 32 }) else {
            throw UIVerification.Failure(message: "The map did not show the measured remainder alongside 32 rows")
        }
        try UIVerification.require(rankedMap.tiles.count == 33 && remainder.rect.width * remainder.rect.height == 10_000,
            "The remainder was not proportional to the displayed measured size")
        checks.append("The largest file coverage follows the checked scope and its map preserves the area for unlisted measured files.")
        checks.append("Largest Folders shows inclusive branches and root files separately. An extension report classifies only its folder and opens a filtered ranking.")
        try openRanking()
        try await wait("Restore the top-level ranking for file types") {
            if case .topLevel = model.folderRankingPanel { return true }
            return false
        }
        model.showRankedFileBreakdown(.fileTypes, folder: archive, presentation: model.folderRankingPresentation)
        try await wait("Read recorded file types for Archive") {
            if case .types = model.fileBreakdownPanel { return true }
            return false
        }
        guard let typeFolder = model.rankedFolderBreakdownSelection, case .types(let types) = model.fileBreakdownPanel
        else { throw UIVerification.Failure(message: "The ranked folder's file types report is missing") }
        try UIVerification.require(typeFolder.title == "Archive" && types.rows.map(\.type) == [.other]
            && types.total.names == 4 && types.total.knownBytes == 270_336,
            "The folder file type report included files outside its branch or lost descendants")
        model.limitLargestFiles(to: .other, in: typeFolder)
        try await settled(model)
        try UIVerification.require(model.isRankingFolder && model.title == "Archive" && model.largestFileType == .other
            && model.largestFileExtension == nil && Set(model.rows.map(\.title)) == Set(["Clip.bin", "Alias.bin", "Top.bin", "Zero.bin"]),
            "A file type selection lost the selected folder’s scope")
        checks.append("File Type Breakdown counts only the selected recorded branch and opens scoped results without rescanning.")
        try openRanking()
        model.changeFolderRankingScope(.directFiles)
        try await wait("Largest Folders did not settle") {
            if case .directFiles = model.folderRankingPanel { return true }
            return false
        }
        guard case .directFiles(let report) = model.folderRankingPanel, let movies = report.folders.first else {
            throw UIVerification.Failure(message: "The native folder ranking was empty")
        }
        try UIVerification.require(report.folders.map { String(decoding: $0.relativePath, as: UTF8.self) }
            == ["Archive/Movies", "Build", "Archive", ""]
            && report.folders.compactMap { $0.value.bytes.dataLogical.knownBytes } == [262_144, 65_536, 8_192, 1_024]
            && report.total.counts.regularFiles == 6 && report.total.bytes.dataLogical.knownBytes == 336_896
            && report.rankableFolders == 4,
            "Ranked direct file totals rolled descendants into their ancestors or lost a hard-linked name")
        let launches = result.queryWorkerLaunchCountForQualification
        _ = try await result.largestDirectFolders(metric: .logical)
        try UIVerification.require(result.queryWorkerLaunchCountForQualification == launches,
            "The checked direct-folder rows were not cached in the same result")
        try UIVerification.require(model.folderRankingTiles.compactMap(\.slice.bytes) == [262_144, 65_536, 8_192, 1_024]
            && model.folderRankingTiles.first?.target == .folder(movies.id),
            "Direct-folder map areas counted files in both their parents and ancestors")
        try UIVerification.require(result.queryWorkerLaunchCountForQualification == launches,
            "The folder map launched another reader")
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        model.copyFolderRanking(presentation: model.folderRankingPresentation, to: clipboard)
        guard let copied = clipboard.string(forType: .string) else {
            throw UIVerification.Failure(message: "The folder ranking was not copied as text")
        }
        try UIVerification.require(copied.contains("Direct Files · Logical Size")
            && copied.contains("336896 measured bytes · 6 files")
            && copied.contains("• Archive/Movies · 262144 measured bytes")
            && !copied.contains(source.path) && result.queryWorkerLaunchCountForQualification == launches,
            "The folder report leaked the absolute root, lost measured results or started another scan")
        checks.append("Direct Files uses cached exact counts and bytes without counting child files in their parents")
        let beforeScope = model.folderRankingPresentation
        model.rankFoldersInside(archive, presentation: beforeScope)
        let copiedRevision = clipboard.changeCount
        model.copyFolderRanking(presentation: beforeScope, to: clipboard)
        try UIVerification.require(clipboard.changeCount == copiedRevision,
            "An obsolete folder report replaced a newer clipboard item")
        try await wait("Rank only the selected branch") {
            if case .directFiles = model.folderRankingPanel { return model.folderRankingRoot?.id == archive }
            return false
        }
        guard case .directFiles(let branch) = model.folderRankingPanel else {
            throw UIVerification.Failure(message: "The checked branch report did not load")
        }
        let launchesAfterScope = result.queryWorkerLaunchCountForQualification
        let sameBranch = try await result.largestDirectFolders(in: archive, metric: .logical)
        model.rankFoldersInside(movies.id, presentation: beforeScope)
        try UIVerification.require(model.folderRankingRoot?.id == archive && model.folderRankingRoot?.title == "Archive"
            && branch.folders.map(\.id) == [movies.id, archive] && sameBranch.folders.map(\.id) == branch.folders.map(\.id)
            && branch.total.counts.regularFiles == 4 && branch.total.bytes.dataLogical.knownBytes == 270_336
            && launchesAfterScope == launches + 1 && result.queryWorkerLaunchCountForQualification == launchesAfterScope,
            "The branch ranking included a sibling, reread a cached result or accepted a stale command")
        model.copyFolderRanking(presentation: model.folderRankingPresentation, to: clipboard)
        let copiedBranch = clipboard.string(forType: .string)
        try UIVerification.require(copiedBranch?.contains("Within Archive · All File Types") == true
            && copiedBranch?.contains("270336 measured bytes · 4 files") == true
            && copiedBranch?.contains("• Build ·") == false, "Copy Ranking ignored the selected branch")
        checks.append("Copy Folder Ranking uses only the displayed report, omits the absolute root and refuses an obsolete presentation.")
        model.rankFoldersInside(movies.id, presentation: model.folderRankingPresentation)
        try await wait("Rank the narrower folder") {
            if case .directFiles(let current) = model.folderRankingPanel { return current.folders.map(\.id) == [movies.id] }
            return false
        }
        let launchesAfterNestedScope = result.queryWorkerLaunchCountForQualification
        try UIVerification.require(model.previousRankedFolder?.id == archive && launchesAfterNestedScope == launchesAfterScope + 1,
            "The nested ranking lost its previous scope or queried other folders")
        model.rankFoldersBack(presentation: beforeScope)
        try UIVerification.require(model.folderRankingRoot?.id == movies.id, "An obsolete Back action changed the current scope")
        model.rankFoldersBack(presentation: model.folderRankingPresentation)
        try await wait("Return to the previous folder rank") {
            if case .directFiles(let current) = model.folderRankingPanel { return current.folders.map(\.id) == [movies.id, archive] }
            return false
        }
        try UIVerification.require(model.folderRankingRoot?.id == archive && model.previousRankedFolder == nil
            && result.queryWorkerLaunchCountForQualification == launchesAfterNestedScope,
            "Back failed to reuse the previous recorded ranking")
        model.rankFoldersEverywhere()
        try await wait("Restore the complete recorded rank") {
            if case .directFiles(let current) = model.folderRankingPanel { return current.folders.map(\.id) == report.folders.map(\.id) }
            return false
        }
        try UIVerification.require(model.folderRankingRoot == nil && result.queryWorkerLaunchCountForQualification == launchesAfterNestedScope,
            "All Folders rescanned instead of restoring the checked ranking")
        checks.append("Largest Folders can rank a narrower branch and return to the previous scope or entire catalog without rescanning")
        model.rankFoldersInside(movies.id, presentation: model.folderRankingPresentation)
        try await wait("Jump from all folders directly into the nested ranking") {
            if case .directFiles(let current) = model.folderRankingPanel { return current.folders.map(\.id) == [movies.id] }
            return false
        }
        model.copyFolderRanking(presentation: model.folderRankingPresentation, to: clipboard)
        let nestedCopy = clipboard.string(forType: .string)
        try UIVerification.require(model.folderRankingScopeLabel == "Archive/Movies"
            && nestedCopy?.contains("Within Archive/Movies · All File Types") == true
            && nestedCopy?.contains(source.path) == false,
            "The direct jump omitted a checked ancestor or exposed an absolute path")
        model.rankFoldersEverywhere()
        try await wait("Restore the same ranking after a direct jump") {
            if case .directFiles(let current) = model.folderRankingPanel { return current.folders.map(\.id) == report.folders.map(\.id) }
            return false
        }
        try UIVerification.require(result.queryWorkerLaunchCountForQualification == launchesAfterNestedScope,
            "The relative scope label started another recorded query")
        checks.append("A direct jump into a nested ranked folder preserves its recorded path in the heading and copy.")
        let suffixPresentation = model.folderRankingPresentation
        model.changeFolderRankingExtension(suffix, presentation: suffixPresentation)
        model.changeFolderRankingExtension(AnalysisFileExtension("txt")!, presentation: suffixPresentation)
        try await wait("Rank folders using only the current extension") {
            if case .directFiles(let current) = model.folderRankingPanel { return current.fileExtension == suffix }
            return false
        }
        guard case .directFiles(let extensionReport) = model.folderRankingPanel else {
            throw UIVerification.Failure(message: "The checked extension report did not load")
        }
        model.copyFolderRanking(presentation: model.folderRankingPresentation, to: clipboard)
        try UIVerification.require(extensionReport.folders.map(\.id) == [movies.id, archive]
            && extensionReport.total.counts.regularFiles == 4 && extensionReport.total.bytes.dataLogical.knownBytes == 270_336
            && clipboard.string(forType: .string)?.contains("Entire scan · Extension .bin") == true,
            "The .bin folder report included sibling types or lost the extension title")
        model.changeFolderRankingScope(.topLevel)
        try UIVerification.require(!model.showsPreviousFolderRanking && model.folderRankingTiles.isEmpty,
            "Top Level displayed Direct Files totals while the new ranking loaded")
        try await wait("Retain the extension in Top Level") {
            if case .topLevel(let current) = model.folderRankingPanel { return current.fileExtension == suffix }
            return false
        }
        guard case .topLevel(let top) = model.folderRankingPanel else {
            throw UIVerification.Failure(message: "The inclusive extension report did not load")
        }
        model.copyFolderRanking(presentation: model.folderRankingPresentation, to: clipboard)
        try UIVerification.require(top.rows.map(\.folder) == [archive]
            && top.value.counts.regularFiles == 4 && top.value.bytes.dataLogical.knownBytes == 270_336
            && top.target(for: archive) == .matchingExtension(folder: archive, suffix)
            && clipboard.string(forType: .string)?.contains("Top Level · Logical Size") == true
            && clipboard.string(forType: .string)?.contains("Entire scan · Extension .bin") == true,
            "Inclusive extension ranking lost descendants, mixed filters or omitted the extension from the clipboard")
        let textSuffix = try await result.breakdown(.matchingExtension(folder: 0, AnalysisFileExtension("txt")!))
        let rootText = textSuffix.rows.first { $0.folder == nil }
        try UIVerification.require(rootText?.value.counts.regularFiles == 1 && rootText?.value.bytes.dataLogical.knownBytes == 1_024,
            "A matching file at the scan root disappeared from the Top Level report")
        checks.append("Top Level includes recorded subtree bytes for the same extension and keeps its scope in the report.")
        model.changeFolderRankingScope(.directFiles)
        try UIVerification.require(!model.showsPreviousFolderRanking && model.folderRankingTiles.isEmpty,
            "Direct Files displayed Top Level totals while the new ranking loaded")
        try await wait("Reuse the direct extension ranking") {
            if case .directFiles(let current) = model.folderRankingPanel { return current.fileExtension == suffix }
            return false
        }
        model.rankFoldersInside(archive, presentation: model.folderRankingPresentation)
        try await wait("Rank the filtered branch before switching scope") {
            if case .directFiles(let current) = model.folderRankingPanel {
                return current.folders.map(\.id) == [movies.id, archive]
            }
            return false
        }
        model.changeFolderRankingScope(.topLevel)
        try await wait("Switch to the inclusive rank inside the same branch") {
            if case .topLevel(let current) = model.folderRankingPanel {
                return current.filter == .matchingExtension(folder: archive, suffix)
                    && current.rows.contains(where: { $0.folder == movies.id })
            }
            return false
        }
        try UIVerification.require(model.folderRankingRoot?.id == archive,
            "Top Level reset the selected branch to the whole analysis")
        model.changeFolderRankingScope(.directFiles)
        try await wait("Return to direct files inside that branch") {
            if case .directFiles(let current) = model.folderRankingPanel {
                return current.folders.map(\.id) == [movies.id, archive] && current.fileExtension == suffix
            }
            return false
        }
        try UIVerification.require(model.folderRankingRoot?.id == archive, "Direct Files lost the current branch")
        model.rankFoldersEverywhere()
        try await wait("Return to the complete filtered ranking") {
            if case .directFiles(let current) = model.folderRankingPanel {
                return model.folderRankingRoot == nil && current.fileExtension == suffix
            }
            return false
        }
        checks.append("Top Level and Direct Files keep the same selected branch and extension until All Folders.")

        let noUnsupportedFiles = "No files without a supported extension were recorded here."
        let unclassified = AnalysisFileExtension.withoutSupportedSuffix
        model.changeFolderRankingExtension(unclassified, presentation: model.folderRankingPresentation)
        try await wait("Explain the absent unsupported extensions in Direct Files") {
            guard case .directFiles(let current) = model.folderRankingPanel, current.fileExtension == unclassified else { return false }
            return UIVerification.ownedAccessibilityTexts(in: content).contains(noUnsupportedFiles)
        }
        model.changeFolderRankingScope(.topLevel)
        try await wait("Explain the same empty extension filter in Top Level") {
            guard case .topLevel(let current) = model.folderRankingPanel, current.fileExtension == unclassified else { return false }
            return UIVerification.ownedAccessibilityTexts(in: content).contains(noUnsupportedFiles)
        }
        model.changeFolderRankingScope(.directFiles)
        model.changeFolderRankingExtension(suffix, presentation: model.folderRankingPresentation)
        try await wait("Restore the filtered folder ranking before opening it") {
            if case .directFiles(let current) = model.folderRankingPanel { return current.fileExtension == suffix }
            return false
        }
        checks.append("Folder scope changes hide the previous scope’s totals and an empty extensionless filter has an explicit label in both rankings.")
        model.rankFiles(fromFolderRanking: archive, presentation: model.folderRankingPresentation)
        try await settled(model)
        try UIVerification.require(model.folderRankingPanel == nil && !controller.largestFoldersVisibleForVerification
            && model.title == "Archive" && model.isRankingFolder && model.largestDirectOnly
            && model.largestFileExtension == suffix && model.rows.map(\.title) == ["Top.bin"],
            "The selected Direct Files tile dropped its extension or included nested file rows")
        checks.append("Filter by Extension ranks exact direct sizes and keeps that extension in clipboard text and file drill-down.")
        let search = AnalysisFilenameQuery("clip")!
        model.changeLargestFilenameQuery(search)
        try await settled(model)
        try UIVerification.require(model.rows.isEmpty && model.largestDirectOnly,
            "A filename filter escaped the immediate folder")
        model.changeLargestFilenameQuery(nil)
        model.changeLargestFileExtension(AnalysisFileExtension(".bin")!)
        try await settled(model)
        try UIVerification.require(model.rows.map(\.title) == ["Top.bin"] && model.largestDirectOnly,
            "An extension filter changed the immediate folder scope")
        try UIVerification.require(model.canShowFileBreakdown(.fileTypes), "File Type Breakdown is missing from the direct file list")
        model.showFileBreakdown(.fileTypes)
        try await wait("Read the direct file type report") {
            if case .types = model.fileBreakdownPanel { return true }
            return false
        }
        guard case .types(let directTypes) = model.fileBreakdownPanel else { throw UIVerification.Failure(message: "Missing direct file types") }
        try UIVerification.require(directTypes.total.names == 1 && directTypes.total.knownBytes == 8_192
            && directTypes.rows.map(\.type) == [.other], "The direct file type report included the entire branch")
        model.limitLargestFiles(to: .other)
        try await settled(model)
        try UIVerification.require(model.largestDirectOnly && model.rows.map(\.title) == ["Top.bin"],
            "Filtering from direct file type totals included children")
        try openRanking()
        try await wait("Restore the direct folder ranking for suffixes") {
            if case .directFiles = model.folderRankingPanel { return true }
            return false
        }
        model.showRankedFileBreakdown(.extensions, folder: archive, presentation: model.folderRankingPresentation)
        try await wait("Read direct suffixes for Archive") {
            if case .report(.exact) = model.fileBreakdownPanel { return true }
            return false
        }
        guard let directFolder = model.rankedFolderBreakdownSelection,
              case .report(.exact(let directSuffixes)) = model.fileBreakdownPanel else {
            throw UIVerification.Failure(message: "Missing direct suffix totals")
        }
        try UIVerification.require(directFolder.directFilesOnly && directSuffixes.total.names == 1
            && directSuffixes.rows.map(\.fileExtension) == [suffix] && directSuffixes.total.knownBytes == 8_192,
            "The direct suffix report reused the inclusive report for the same folder")
        model.limitLargestFiles(to: suffix, in: directFolder)
        try await settled(model)
        try UIVerification.require(model.largestDirectOnly && model.rows.map(\.title) == ["Top.bin"],
            "A suffix from the direct folder menu included descendants")
        checks.append("File Type and Extension breakdowns keep the immediate folder scope through totals and drill-down.")
        let rootOnly = try await result.largestDirectFiles(in: 0, metric: .logical, filter: nil)
        try UIVerification.require(rootOnly.files.map(\.row.title) == ["Readme.txt"] && rootOnly.measuredBytes == 1_024,
            "The physical scan root was mistaken for an unrestricted ranking")
        model.rankAllFiles()
        try await settled(model)
        try UIVerification.require(!model.largestDirectOnly && model.rows.contains { $0.title == "Clip.bin" },
            "All Folders did not reopen the wider ranking")
        model.showFileBreakdown(.extensions)
        try await wait("Read all recorded extension sizes") {
            if case .report(.exact) = model.fileBreakdownPanel { return true }
            return false
        }
        guard case .report(.exact(let allExtensions)) = model.fileBreakdownPanel,
              let buildExtension = allExtensions.rows.first(where: { $0.fileExtension.value == "out" })?.fileExtension else {
            throw UIVerification.Failure(message: "Missing measured extension groups")
        }
        try UIVerification.require(allExtensions.rows.map(\.totals.knownBytes) == [270_336, 65_536, 1_024]
            && allExtensions.total.knownBytes == 336_896,
            "The composition groups did not fill the recorded scope")
        model.limitLargestFiles(to: buildExtension)
        try await settled(model)
        try UIVerification.require(model.rows.count == 1 && model.rows.first?.title.hasSuffix(".out") == true,
            "A composition group did not open its exact extension scope")
        model.clearLargestFilters()
        try await settled(model)
        try openRanking()
        model.changeFolderRankingMetric(.allocated)
        model.changeFolderRankingScope(.topLevel)
        controller.selectOverviewForVerification()
        try openRanking()
        try await wait("The reopened folder ranking did not settle with the latest metric") {
            if case .topLevel(let report) = model.folderRankingPanel {
                return model.folderRankingMetric == .allocated && report.rankingMetric == .allForkAllocated
            }
            return false
        }
        model.showRankedFileBreakdown(.fileTypes, folder: archive, presentation: model.folderRankingPresentation)
        controller.selectOverviewForVerification()
        await model.waitUntilQueriesDrained()
        try UIVerification.require(model.folderRankingPanel == nil && model.rankedFolderBreakdownSelection == nil
            && model.fileBreakdownPanel == nil && !model.hasWork,
            "Changing views left a stale folder report or worker active")
        checks.append("Size Map uses measured folder totals without another query. Direct Files opens only immediate children, including name and suffix filters, and a stale tile is ignored.")

        try openRanking()
        model.changeFolderRankingMetric(.logical)
        model.changeFolderRankingType(.textAndSource)
        try await wait("Rank only text and source files in top-level branches") {
            if case .topLevel = model.folderRankingPanel { return model.displayedFolderRankingType == .textAndSource }
            return false
        }
        guard case .topLevel(let text) = model.folderRankingPanel else { throw UIVerification.Failure(message: "The type ranking did not settle") }
        try UIVerification.require(text.rows.filter { $0.value.counts.regularFiles > 0 }.map(\.id) == ["direct"]
            && text.value.counts.regularFiles == 1 && text.value.bytes.dataLogical.knownBytes == 1_024,
            "Top Level did not keep the root text file separate from unrelated branches")
        let rootReport = model.folderRankingPresentation
        try UIVerification.require(model.canOpenDirectFilesFromFolderRanking && model.folderRankingTiles.contains {
            if case .directFiles? = $0.target { return $0.slice.canOpen }
            return false
        }, "Top Level offered the direct-only action from the measured bucket")
        model.rankDirectFilesFromFolderRanking(presentation: UUID())
        try UIVerification.require(model.folderRankingPresentation == rootReport && model.showsFolderRanking,
            "An earlier presentation opened a newer report")
        try UIVerification.require(!model.isRankingFolder && model.rows.contains { $0.title == "Clip.bin" },
            "The preceding whole-scan ranking did not include a nested file")
        model.rankDirectFilesFromFolderRanking(presentation: rootReport)
        try UIVerification.require(model.loading && model.largestDirectOnly && model.rows.isEmpty
            && model.largestMapRows.isEmpty && model.largestMeasuredShare == nil,
            "The direct-root ranking displayed the whole-scan ranking while loading")
        try await settled(model)
        try UIVerification.require(model.largestDirectOnly && model.largestFileType == .textAndSource
            && model.rows.map(\.title) == ["Readme.txt"], "The Top Level bucket opened only matching files in the current root")
        try openRanking()
        model.changeFolderRankingScope(.directFiles)
        try await wait("Rank direct folder totals using the same file type") {
            if case .directFiles(let checked) = model.folderRankingPanel { return checked.fileType == .textAndSource }
            return false
        }
        guard case .directFiles(let checked) = model.folderRankingPanel else { throw UIVerification.Failure(message: "No checked folder report") }
        let typedLaunches = result.queryWorkerLaunchCountForQualification
        let sameText = try await result.largestDirectFolders(in: 0, metric: .logical, matching: .textAndSource)
        try UIVerification.require(checked.total.bytes.dataLogical.knownBytes == 1_024 && checked.folders.map(\.id) == [0]
            && sameText.folders.map(\.id) == [0] && result.queryWorkerLaunchCountForQualification == typedLaunches,
            "Filtered direct totals included another type or did not reuse the checked query")
        let archiveOnly = try await result.largestDirectFolders(in: archive, metric: .logical, matching: .other)
        try UIVerification.require(archiveOnly.folders.map(\.id) == [movies.id, archive] && archiveOnly.total.counts.regularFiles == 4
            && archiveOnly.total.bytes.dataLogical.knownBytes == 270_336, "The type filter lost the selected branch or counted an outside folder")
        model.rankFiles(fromFolderRanking: 0, presentation: model.folderRankingPresentation)
        try await settled(model)
        try UIVerification.require(model.largestDirectOnly && model.largestFileType == .textAndSource
            && model.rows.map(\.title) == ["Readme.txt"], "Opening a ranked folder discarded the selected file type")
        model.clearLargestFilters()
        try await settled(model)
        try openRanking()
        model.changeFolderRankingType(nil)
        model.changeFolderRankingScope(.topLevel)
        controller.selectOverviewForVerification()
        await model.waitUntilQueriesDrained()
        checks.append("The native folder rankings select one file type, retain direct and branch scope, and open matching files without rescanning")
    }
    private static func verifySizeMap(window: NSWindow, result: StorageAnalysisResult, root: URL) async throws {
        let size = CGSize(width: 360, height: 160)
        let bounds = CGRect(origin: .zero, size: size)
        let tiles = StorageTileMapLayout(bytes: [10, nil, 0, 30, 60], size: size).tiles
        let fractions = tiles.map { $0.rect.width * $0.rect.height / (size.width * size.height) }
        try UIVerification.require(tiles.map(\.id) == [4, 3, 0]
            && zip(fractions, [0.6, 0.3, 0.1]).allSatisfy { abs($0 - $1) < 0.0001 }
            && tiles.allSatisfy { bounds.contains($0.rect) }
            && tiles[0].rect.intersection(tiles[1].rect).isEmpty && tiles[1].rect.intersection(tiles[2].rect).isEmpty
            && StorageTileMapLayout(bytes: [UInt64.max, UInt64.max], size: size).tiles.count == 2
            && StorageTileMapLayout(bytes: [1], size: .zero).tiles.isEmpty,
            "The map overflows, loses an observed group, or invents area for an unmeasured size")
        window.contentView?.layoutSubtreeIfNeeded()
        let launches = result.queryWorkerLaunchCountForQualification
        let controls = window.contentView.map(UIVerification.viewTree(from:)) ?? []
        if let picker = controls.compactMap({ $0 as? NSSegmentedControl }).first(where: { $0.segmentCount == 2 && $0.label(forSegment: 1) == "Map" }),
           let action = picker.action {
            picker.selectedSegment = 1
            try UIVerification.require(NSApp.sendAction(action, to: picker.target, from: picker), "The native Chart view picker refused Map")
        } else {
            let map = UIVerification.ownedAccessibilityControls(in: window, roles: ["AXRadioButton", "AXButton"]).first { $0.name == "Map" }
            try UIVerification.require(map?.accessibilityPerformPress() == true, "Map was missing from the native Chart view picker")
        }
        try await wait("The map did not become accessible in the Overview") {
            UIVerification.ownedAccessibilityControls(in: window, roles: ["AXGroup", "AXStaticText", "AXUnknown"])
                .contains { $0.name.contains("Area by observed size") }
        }
        try UIVerification.require(result.queryWorkerLaunchCountForQualification == launches, "The map started another read of the catalog")
        try await UIVerification.snapshot(window, to: root.appendingPathComponent("evidence/size-map.png"))
    }
    private static func settled(_ model: PagedAnalysisBrowserModel) async throws {
        try await wait("Stored page failed to settle") { !model.loading && !model.hasWork }
    }
    private static func wait(_ message: String, _ condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 12
        while !condition(), ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try UIVerification.require(condition(), message)
    }
}
#endif
