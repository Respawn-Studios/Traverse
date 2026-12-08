import AppKit
import StorageAnalysis
import SwiftUI

@MainActor
final class SmartCleanupModel: ObservableObject {
    enum Tab: String, CaseIterable, Identifiable {
        case cleanup = "Smart Cleanup"
        case duplicates = "Rust Duplicates"
        case spaceAnalyzer = "Space Analyzer"
        var id: Self { self }
    }
    enum ChartKind: String, CaseIterable, Identifiable {
        case treemap = "WizTree Treemap"
        case sunburst = "Sunburst"
        var id: Self { self }
    }

    let scopeURL: URL
    @Published var tab = Tab.cleanup
    @Published var chartKind = ChartKind.treemap
    @Published var candidates: [SmartCleanupCandidate] = []
    @Published var duplicateReport: DuplicateScanReport?
    @Published var spaceReport: SpaceTreeReport?
    @Published var drillStack: [SpaceTreeNode] = []
    @Published var hoveredSpaceNode: TreemapNode?
    @Published var trayURLs: [URL] = []
    @Published var isScanning = false
    @Published var statusMessage = ""
    @Published var statusIsError = false

    private var activeTask: Task<Void, Never>?

    init(scopeURL: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.scopeURL = scopeURL
    }

    var totalCandidateBytes: Int64 {
        candidates.reduce(0) { $0 + $1.bytes }
    }

    var currentSpaceNode: SpaceTreeNode? {
        drillStack.last ?? spaceReport?.tree
    }

    private static let palette: [Color] = [.blue, .purple, .orange, .teal, .pink, .green, .indigo, .mint]

    var treemapNodes: [TreemapNode] {
        candidates.enumerated().map { idx, item in
            TreemapNode(id: item.id, label: item.title, bytes: item.bytes, color: Self.palette[idx % Self.palette.count], url: item.url)
        }
    }

    var spaceTreemapNodes: [TreemapNode] {
        guard let current = currentSpaceNode else { return [] }
        return current.children.enumerated().map { idx, child in
            let color = Self.palette[idx % Self.palette.count]
            let grandChildren = child.children.prefix(10).map { grand in
                TreemapNode(
                    id: grand.path,
                    label: grand.name,
                    bytes: Int64(min(grand.size_bytes, UInt64(Int64.max))),
                    color: color,
                    url: grand.url,
                    isDirectory: grand.is_dir,
                    fileCount: Int(min(grand.file_count, UInt64(Int.max)))
                )
            }
            return TreemapNode(
                id: child.path,
                label: child.name,
                bytes: Int64(min(child.size_bytes, UInt64(Int64.max))),
                color: color,
                url: child.url,
                isDirectory: child.is_dir,
                fileCount: Int(min(child.file_count, UInt64(Int.max))),
                children: grandChildren
            )
        }
    }

    func drillInto(nodeID: String) {
        guard let current = currentSpaceNode else { return }
        hoveredSpaceNode = nil
        if let direct = current.children.first(where: { $0.path == nodeID && $0.is_dir }) {
            if !direct.children.isEmpty {
                drillStack.append(direct)
            } else {
                // Re-scan deeper at this directory while preserving ancestor breadcrumbs
                runSpaceAnalyzer(root: direct.url, preservingStack: true)
            }
            return
        }
        // Check grandchildren (e.g. clicking outer ring in Sunburst)
        for child in current.children {
            if let grand = child.children.first(where: { $0.path == nodeID && $0.is_dir }) {
                drillStack.append(child)
                if !grand.children.isEmpty {
                    drillStack.append(grand)
                } else {
                    runSpaceAnalyzer(root: grand.url, preservingStack: true)
                }
                return
            }
        }
    }

    func popToBreadcrumb(index: Int) {
        guard index >= 0, index < drillStack.count else { return }
        drillStack = Array(drillStack.prefix(index + 1))
        hoveredSpaceNode = nil
    }

    func stepUpSpaceTree() {
        guard drillStack.count > 1 else { return }
        drillStack.removeLast()
        hoveredSpaceNode = nil
    }

    private var isClosed = false
    @Published var isTrashing = false

    func stopCurrentScan(closing: Bool = false) {
        if closing { isClosed = true }
        guard !isTrashing || closing else { return }
        activeTask?.cancel()
        activeTask = nil
        if !isTrashing { isScanning = false }
        statusMessage = "Scan stopped."
    }

    func scanSmartCleanup() {
        guard !isClosed else { return }
        activeTask?.cancel()
        isScanning = true
        statusMessage = "Inspecting developer caches, logs, and old installers…"
        statusIsError = false
        activeTask = Task { @MainActor [weak self] in
            let found = await SmartCleanupCatalog.discoverCandidates()
            guard let self, !self.isClosed, !Task.isCancelled else { return }
            self.candidates = found
            self.isScanning = false
            let totalText = ByteCountFormatter.string(fromByteCount: self.totalCandidateBytes, countStyle: .file)
            self.statusMessage = "Found \(found.count) reclaimable locations (\(totalText))."
        }
    }

    func runRustDuplicateFinder() {
        guard !isClosed else { return }
        guard let workerURL = resolveScannerWorker() else {
            statusMessage = "Rust storage-scanner-worker helper is not bundled in this build."
            statusIsError = true
            return
        }
        activeTask?.cancel()
        isScanning = true
        statusMessage = "Running parallel Rust SHA-256 duplicate finder in “\(scopeURL.lastPathComponent)”…"
        statusIsError = false
        let scope = scopeURL
        activeTask = Task { @MainActor [weak self] in
            do {
                let report = try await SmartCleanupCatalog.findDuplicates(in: scope, workerURL: workerURL, minBytes: 64 * 1024)
                guard let self, !self.isClosed, !Task.isCancelled else { return }
                self.duplicateReport = report
                let reclaim = ByteCountFormatter.string(fromByteCount: Int64(report.total_reclaimable), countStyle: .file)
                self.statusMessage = "Scanned \(report.scanned_files) files · \(report.groups.count) duplicate groups (\(reclaim) reclaimable)."
            } catch is CancellationError {
                guard let self, !self.isClosed else { return }
                self.statusMessage = "Duplicate scan cancelled."
            } catch {
                guard let self, !self.isClosed else { return }
                self.statusMessage = error.localizedDescription
                self.statusIsError = true
            }
            self?.isScanning = false
        }
    }

    func runSpaceAnalyzer(root: URL? = nil, preservingStack: Bool = false) {
        guard !isClosed, !isTrashing else { return }
        guard let workerURL = resolveScannerWorker() else {
            statusMessage = "Rust storage-scanner-worker helper is not bundled in this build."
            statusIsError = true
            return
        }
        activeTask?.cancel()
        let target = root ?? scopeURL
        isScanning = true
        statusMessage = "Analyzing disk space in “\(target.lastPathComponent)” with parallel Rust scanner…"
        statusIsError = false
        activeTask = Task { @MainActor [weak self] in
            do {
                let report = try await SmartCleanupCatalog.analyzeSpaceTree(in: target, workerURL: workerURL, maxDepth: 3, maxChildren: 32)
                guard let self, !self.isClosed, !Task.isCancelled else { return }
                self.spaceReport = report
                if preservingStack, !self.drillStack.isEmpty {
                    if self.drillStack.last?.path == report.tree.path {
                        self.drillStack[self.drillStack.count - 1] = report.tree
                    } else {
                        self.drillStack.append(report.tree)
                    }
                } else {
                    self.drillStack = [report.tree]
                }
                self.hoveredSpaceNode = nil
                let totalText = ByteCountFormatter.string(fromByteCount: Int64(min(report.total_bytes, UInt64(Int64.max))), countStyle: .file)
                self.statusMessage = "Analyzed \(report.total_files.formatted()) files across \(report.total_dirs.formatted()) folders (\(totalText)) in \(report.elapsed_ms) ms."
            } catch is CancellationError {
                guard let self, !self.isClosed else { return }
                self.statusMessage = "Space analysis cancelled."
            } catch {
                guard let self, !self.isClosed else { return }
                self.statusMessage = error.localizedDescription
                self.statusIsError = true
            }
            self?.isScanning = false
        }
    }

    func toggleTray(_ url: URL) {
        let std = url.standardizedFileURL
        if let idx = trayURLs.firstIndex(of: std) {
            trayURLs.remove(at: idx)
        } else {
            trayURLs.append(std)
        }
    }

    func revealInFinder(_ url: URL) {
        SystemFinderReveal.reveal([url])
    }

    func copyPath(_ url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.path, forType: .string)
        statusMessage = "Copied path: \(url.lastPathComponent)"
    }

    func selectDuplicateCopiesKeepingShortestPath() {
        guard let report = duplicateReport else { return }
        for group in report.groups {
            let sorted = group.paths.sorted { $0.count < $1.count }
            for copyPath in sorted.dropFirst() {
                let url = URL(fileURLWithPath: copyPath).standardizedFileURL
                if !trayURLs.contains(url) { trayURLs.append(url) }
            }
        }
    }

    /// Moves all staged Cleanup Tray items safely to macOS Trash off the main actor (NEVER permanent delete).
    func moveTrayToTrash() {
        guard !isClosed, !trayURLs.isEmpty, !isScanning, !isTrashing else { return }
        let items = trayURLs
        isTrashing = true
        isScanning = true
        statusMessage = "Moving \(items.count) item\(items.count == 1 ? "" : "s") to Trash…"
        Task { @MainActor [weak self] in
            let (trashed, failedURLs) = await Task.detached(priority: .userInitiated) {
                var moved: [URL] = []
                var failed: [URL] = []
                for url in items {
                    do {
                        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                        moved.append(url)
                    } catch {
                        failed.append(url)
                    }
                }
                return (moved, failed)
            }.value
            guard let self, !self.isClosed else { return }
            self.isTrashing = false
            self.isScanning = false
            // Retain only failed URLs in the tray so they can be inspected or retried.
            self.trayURLs = failedURLs
            let trashedPaths = Set(trashed.map { $0.standardizedFileURL.path })
            if let existing = self.duplicateReport, !trashedPaths.isEmpty {
                self.duplicateReport = existing.pruning(removedStandardizedPaths: trashedPaths)
            }
            let movedCount = trashed.count
            let failedCount = failedURLs.count
            self.statusIsError = failedCount > 0 && movedCount == 0
            self.statusMessage = failedCount == 0
                ? "Moved \(movedCount) item\(movedCount == 1 ? "" : "s") to Trash (recoverable)."
                : "Moved \(movedCount) to Trash; \(failedCount) could not be trashed and remain in Tray."
            if self.tab == .cleanup {
                self.scanSmartCleanup()
            } else if self.tab == .spaceAnalyzer {
                self.runSpaceAnalyzer(root: self.currentSpaceNode?.url, preservingStack: self.drillStack.count > 1)
            }
        }
    }

    private func resolveScannerWorker() -> URL? {
        if let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/storage-scanner-worker") as URL?,
           FileManager.default.isExecutableFile(atPath: bundled.path) {
            return bundled
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        #if arch(x86_64)
        let archDev = cwd.appendingPathComponent(".build/storage-scanner/x86_64/storage-scanner-worker")
        if FileManager.default.isExecutableFile(atPath: archDev.path) { return archDev }
        #endif
        let dev = cwd.appendingPathComponent(".build/storage-scanner/storage-scanner-worker")
        return FileManager.default.isExecutableFile(atPath: dev.path) ? dev : nil
    }
}

struct SmartCleanupAndDuplicatesView: View {
    @ObservedObject var model: SmartCleanupModel
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Smart Storage Cleanup & Space Analyzer")
                        .interfaceFont(.title3.weight(.semibold))
                    Text("All cleanup actions move items safely to macOS Trash, never permanent deletion.")
                        .interfaceFont(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Picker("", selection: $model.tab) {
                    ForEach(SmartCleanupModel.Tab.allCases) { t in Text(t.rawValue).tag(t) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 340)
                Button("Close", action: onClose).keyboardShortcut(.cancelAction)
            }

            Divider()

            switch model.tab {
            case .cleanup:
                cleanupTabView
            case .duplicates:
                duplicatesTabView
            case .spaceAnalyzer:
                spaceAnalyzerTabView
            }

            Divider()

            // Persistent Cleanup Tray Footer
            HStack(spacing: 10) {
                Text(model.statusMessage)
                    .interfaceFont(.caption)
                    .foregroundStyle(model.statusIsError ? InterfaceStatusTone.error.textColor : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if !model.trayURLs.isEmpty {
                    Text("\(model.trayURLs.count) staged in Cleanup Tray")
                        .interfaceFont(.caption.weight(.semibold))
                    Button("Clear Tray") { model.trayURLs.removeAll() }
                    Button("Move Tray to Trash") { model.moveTrayToTrash() }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.isScanning)
                }
            }
        }
        .padding(16)
        .frame(minWidth: 780, minHeight: 560)
        .onAppear {
            if model.candidates.isEmpty { model.scanSmartCleanup() }
        }
        .onDisappear {
            model.stopCurrentScan()
        }
    }

    @ViewBuilder
    private var cleanupTabView: some View {
        HStack {
            Picker("Chart", selection: $model.chartKind) {
                ForEach(SmartCleanupModel.ChartKind.allCases) { k in Text(k.rawValue).tag(k) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 220)
            Spacer()
            if model.isScanning { ProgressView().controlSize(.small) }
            Button("Rescan") { model.scanSmartCleanup() }.disabled(model.isScanning)
        }
        if !model.treemapNodes.isEmpty {
            Group {
                if model.chartKind == .treemap {
                    StorageTreemapView(nodes: model.treemapNodes) { node in
                        if let url = node.url { model.toggleTray(url) }
                    }
                } else {
                    StorageSunburstView(
                        nodes: model.treemapNodes,
                        centerTitle: ByteCountFormatter.string(fromByteCount: model.totalCandidateBytes, countStyle: .file),
                        centerSubtitle: "\(model.candidates.count) items"
                    ) { node in
                        if let url = node.url { model.toggleTray(url) }
                    }
                }
            }
            .frame(height: 190)
        }
        List(model.candidates) { item in
            let inTray = model.trayURLs.contains(item.url.standardizedFileURL)
            HStack(spacing: 10) {
                Button {
                    model.toggleTray(item.url)
                } label: {
                    Image(systemName: inTray ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(inTray ? Color.accentColor : .secondary)
                }
                .buttonStyle(.plain)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.title).interfaceFont(.callout.weight(.medium))
                        Text(item.safety.rawValue)
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(.quaternary, in: Capsule())
                    }
                    Text(item.detail).interfaceFont(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Text(ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file))
                    .font(.system(.callout, design: .monospaced))
            }
        }
        .listStyle(.inset)
    }

    @ViewBuilder
    private var duplicatesTabView: some View {
        HStack {
            Text("Scope: \(model.scopeURL.path)").interfaceFont(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            if model.duplicateReport != nil {
                Button("Auto-Select Copies (Keep Shortest Path)") { model.selectDuplicateCopiesKeepingShortestPath() }
            }
            if model.isScanning {
                Button("Stop") { model.stopCurrentScan() }
            }
            Button(model.isScanning ? "Scanning…" : "Find Duplicates (Rust)") { model.runRustDuplicateFinder() }
                .buttonStyle(.borderedProminent)
                .disabled(model.isScanning)
        }
        if let report = model.duplicateReport {
            List(report.groups) { group in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("\(group.paths.count) identical files · \(ByteCountFormatter.string(fromByteCount: Int64(group.size), countStyle: .file)) each")
                            .interfaceFont(.callout.weight(.semibold))
                        Spacer()
                        Text("Reclaimable: \(ByteCountFormatter.string(fromByteCount: Int64(group.reclaimable), countStyle: .file))")
                            .interfaceFont(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(group.paths, id: \.self) { path in
                        let url = URL(fileURLWithPath: path).standardizedFileURL
                        let inTray = model.trayURLs.contains(url)
                        HStack(spacing: 8) {
                            Button { model.toggleTray(url) } label: {
                                Image(systemName: inTray ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(inTray ? Color.accentColor : .secondary)
                            }
                            .buttonStyle(.plain)
                            Text(path)
                                .font(.system(.caption, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
                .padding(.vertical, 3)
            }
            .listStyle(.inset)
        } else {
            ContentUnavailableView(
                "Ready to Scan for Exact Duplicates",
                systemImage: "doc.on.doc",
                description: Text("Uses parallel Rust size grouping, 4 KiB partial hashing, and streaming SHA-256 verification.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var spaceAnalyzerTabView: some View {
        HStack(spacing: 8) {
            Picker("Chart", selection: $model.chartKind) {
                ForEach(SmartCleanupModel.ChartKind.allCases) { k in Text(k.rawValue).tag(k) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 220)

            if model.drillStack.count > 1 {
                Button { model.stepUpSpaceTree() } label: {
                    Label("Up", systemImage: "chevron.left")
                }
            }

            // Clickable Breadcrumb Trail
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Array(model.drillStack.enumerated()), id: \.offset) { idx, node in
                        if idx > 0 {
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        Button(node.name) { model.popToBreadcrumb(index: idx) }
                            .buttonStyle(.plain)
                            .interfaceFont(.caption.weight(idx == model.drillStack.count - 1 ? .semibold : .regular))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(idx == model.drillStack.count - 1 ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.06), in: Capsule())
                    }
                }
            }

            Spacer()
            if model.isScanning {
                ProgressView().controlSize(.small)
                Button("Stop") { model.stopCurrentScan() }
            }
            Button(model.spaceReport == nil ? "Analyze Folder (Rust)" : "Rescan") {
                model.runSpaceAnalyzer(root: model.currentSpaceNode?.url ?? model.scopeURL)
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.isScanning)
        }

        if let current = model.currentSpaceNode {
            let totalBytes = max(1, Int64(min(current.size_bytes, UInt64(Int64.max))))
            // Interactive WizTree Treemap or Multi-Ring DaisyDisk Sunburst
            Group {
                if model.chartKind == .treemap {
                    StorageTreemapView(
                        nodes: model.spaceTreemapNodes,
                        onHover: { model.hoveredSpaceNode = $0 }
                    ) { node in
                        if node.isDirectory {
                            model.drillInto(nodeID: node.id)
                        } else if let url = node.url {
                            model.toggleTray(url)
                        }
                    }
                } else {
                    StorageSunburstView(
                        nodes: model.spaceTreemapNodes,
                        centerTitle: ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file),
                        centerSubtitle: "\(current.file_count.formatted()) files",
                        onHover: { model.hoveredSpaceNode = $0 }
                    ) { node in
                        if node.isDirectory {
                            model.drillInto(nodeID: node.id)
                        } else if let url = node.url {
                            model.toggleTray(url)
                        }
                    }
                }
            }
            .frame(height: 215)

            // Hover Inspector Bar
            HStack(spacing: 10) {
                if let hover = model.hoveredSpaceNode {
                    let pct = (Double(hover.bytes) / Double(totalBytes)) * 100.0
                    Image(systemName: hover.isDirectory ? "folder.fill" : "doc.fill")
                        .foregroundStyle(hover.color)
                    Text(hover.label).interfaceFont(.caption.weight(.semibold)).lineLimit(1)
                    Text(ByteCountFormatter.string(fromByteCount: hover.bytes, countStyle: .file))
                        .font(.system(.caption, design: .monospaced))
                    Text(String(format: "%.1f%%", pct))
                        .interfaceFont(.caption)
                        .foregroundStyle(.secondary)
                    if hover.isDirectory {
                        Text("· \(hover.fileCount.formatted()) files · Click to drill down")
                            .interfaceFont(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("Hover a block or ring to inspect · Click a folder to drill down · Right-click rows below for actions.")
                        .interfaceFont(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .frame(height: 18)

            // Sorted Folder/File Breakdown Table with Right-Click Context Menu
            List(current.children) { child in
                let inTray = model.trayURLs.contains(child.url.standardizedFileURL)
                let size = Int64(min(child.size_bytes, UInt64(Int64.max)))
                let pct = (Double(size) / Double(totalBytes)) * 100.0
                HStack(spacing: 8) {
                    Button { model.toggleTray(child.url) } label: {
                        Image(systemName: inTray ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(inTray ? Color.accentColor : .secondary)
                    }
                    .buttonStyle(.plain)
                    Image(systemName: child.is_dir ? "folder.fill" : "doc.text")
                        .foregroundStyle(child.is_dir ? Color.accentColor : .secondary)
                    Text(child.name)
                        .interfaceFont(.callout.weight(child.is_dir ? .medium : .regular))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    if child.is_dir {
                        Text("\(child.file_count.formatted()) files")
                            .interfaceFont(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text(String(format: "%.1f%%", pct))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 48, alignment: .trailing)
                    Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                        .font(.system(.callout, design: .monospaced))
                        .frame(width: 82, alignment: .trailing)
                    if child.is_dir {
                        Button { model.drillInto(nodeID: child.path) } label: {
                            Image(systemName: "chevron.right")
                        }
                        .buttonStyle(.plain)
                        .help("Open folder in Space Analyzer")
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    if child.is_dir { model.drillInto(nodeID: child.path) }
                }
                .contextMenu {
                    if child.is_dir {
                        Button("Drill Into Folder") { model.drillInto(nodeID: child.path) }
                    }
                    Button("Reveal in Finder") { model.revealInFinder(child.url) }
                    Button("Copy Path") { model.copyPath(child.url) }
                    Divider()
                    Button(inTray ? "Remove from Cleanup Tray" : "Stage in Cleanup Tray (Trash)") {
                        model.toggleTray(child.url)
                    }
                }
            }
            .listStyle(.inset)
        } else {
            ContentUnavailableView(
                "Interactive Disk Space Analyzer",
                systemImage: "chart.pie.fill",
                description: Text("Click “Analyze Folder (Rust)” to map disk usage with interactive WizTree Treemap and multi-ring Sunburst drill-down.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

@MainActor
final class SmartCleanupWindowController: NSWindowController, NSWindowDelegate {
    private let model: SmartCleanupModel

    init(scopeURL: URL, settings: BrowserSettings?) {
        let model = SmartCleanupModel(scopeURL: scopeURL)
        self.model = model
        var closeHandler: (() -> Void)?
        let view = SmartCleanupAndDuplicatesView(model: model) { closeHandler?() }
        let window = ToolWindowChrome.makeWindow(
            title: "Smart Storage Cleanup & Space Analyzer",
            size: NSSize(width: 820, height: 600),
            minimumSize: NSSize(width: 720, height: 500),
            content: InterfaceHostingController(rootView: view)
        )
        super.init(window: window)
        window.delegate = self
        closeHandler = { [weak window] in window?.close() }
        ToolWindowChrome.install(in: window, settings: settings)
    }
    required init?(coder: NSCoder) { nil }

    func windowWillClose(_ notification: Notification) {
        model.stopCurrentScan(closing: true)
    }
}
