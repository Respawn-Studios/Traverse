import Foundation
@_spi(ApplicationOwnership) import StorageAnalysis
import SwiftUI

struct AnalysisRefreshComparison: Equatable {
    enum Direction: String, CaseIterable, Sendable {
        case all = "All Changes", increases = "Increases", decreases = "Decreases"

        var rankingTitle: String {
            switch self {
            case .all: "Largest changes"
            case .increases: "Largest increases"
            case .decreases: "Largest decreases"
            }
        }
    }

    struct Change: Equatable, Sendable {
        let magnitude: UInt64
        let grew: Bool

        init(from before: UInt64, to after: UInt64) {
            grew = after > before
            magnitude = grew ? after - before : before - after
        }

        var sizeText: String { magnitude == 0 ? "No change" : sign + FileSizeText.unsigned(magnitude) }
        var countText: String { magnitude == 0 ? "No change" : sign + magnitude.formatted() }
        private var sign: String { grew ? "+" : "−" }
    }

    struct Ranks<Row: Equatable & Sendable>: Equatable, Sendable {
        struct Slice: Equatable, Sendable {
            let entries: [Row]
            let total: Int
        }

        private let all: Slice
        private let increases: Slice
        private let decreases: Slice

        init(_ sorted: [Row] = [], limit: Int = 4, change: KeyPath<Row, Change>) {
            func slice(_ rows: [Row]) -> Slice { .init(entries: Array(rows.prefix(limit)), total: rows.count) }
            all = slice(sorted)
            increases = slice(sorted.filter { $0[keyPath: change].magnitude > 0 && $0[keyPath: change].grew })
            decreases = slice(sorted.filter { $0[keyPath: change].magnitude > 0 && !$0[keyPath: change].grew })
        }

        func rows(for direction: Direction) -> Slice {
            switch direction {
            case .all: all
            case .increases: increases
            case .decreases: decreases
            }
        }

        func contains(_ value: Row) -> Bool {
            all.entries.contains(value) || increases.entries.contains(value) || decreases.entries.contains(value)
        }
    }

    struct FileTypeChange: Identifiable, Equatable, Sendable {
        let id: AnalysisFileType
        let size: Change
    }

    struct FolderChange: Identifiable, Equatable, Sendable {
        let id: Data
        let size: Change
        let currentFolder: UInt64?
        var title: String { String(decoding: id, as: UTF8.self) }
    }

    struct FolderChanges: Equatable {
        let catalog: UUID
        let ranks: Ranks<FolderChange>
        let sameSize: [FolderChange]
        var rows: [FolderChange] { ranks.rows(for: .all).entries }

        func contains(_ folder: FolderChange) -> Bool { ranks.contains(folder) || sameSize.contains(folder) }
    }

    struct RootFileChange: Identifiable, Equatable, Sendable {
        let id: Data
        let size: Change
        var currentFile: UInt64? = nil
        var title: String { String(decoding: id, as: UTF8.self) }
    }

    struct SizeChanges: Equatable {
        let total: Change
        var fileTypeRanks = Ranks<FileTypeChange>(change: \.size)
        var folders: FolderChanges?
        var rootFileRanks = Ranks<RootFileChange>(change: \.size)
        var fileTypes: [FileTypeChange] { fileTypeRanks.rows(for: .all).entries }
        var rootFiles: [RootFileChange] { rootFileRanks.rows(for: .all).entries }
        var hasRankedChanges: Bool {
            !fileTypes.isEmpty || !rootFiles.isEmpty || folders?.rows.isEmpty == false || folders?.sameSize.isEmpty == false
        }
    }

    struct TopLevelSizes: Sendable {
        struct Folder: Sendable {
            let id: UInt64
            let bytes: UInt64
            var allocatedBytes: UInt64? = nil
            var regularFiles: UInt64? = nil
        }

        let catalog: UUID
        let sizes: [Data: Folder]
        var files: [Data: UInt64]? = [:]
        var allocatedFiles: [Data: UInt64]? = nil
        var fileNodes: [Data: UInt64] = [:]

        static func read(from view: any AnalysisStoredReadView, within parent: UInt64 = 0) async throws -> Self? {
            let pageSize = 256
            var rows = try await view.page(parent: parent, after: 0)
            if rows.count == pageSize, let cursor = rows.last?.id {
                let tail = try await view.page(parent: parent, after: cursor)
                // A full second page does not prove that the namespace ended.
                guard tail.count < pageSize else { return nil }
                rows.append(contentsOf: tail)
            }
            try Task.checkCancellation()
            var sizes: [Data: Folder] = [:], files: [Data: UInt64] = [:], allocatedFiles: [Data: UInt64] = [:]
            var fileNodes: [Data: UInt64] = [:]
            var filesAreComparable = true, allocationsAreComparable = true
            for row in rows where row.kind == .directory || row.kind == .regularFile {
                let named = row.id != 0 && String(bytes: row.rawName, encoding: .utf8) != nil
                let size = named ? AnalysisRefreshComparison.exactSize(row.value.bytes.dataLogical) : nil
                let allocation = named ? AnalysisRefreshComparison.exactSize(row.value.bytes.allForkAllocated) : nil
                if row.kind == .directory {
                    guard let size, sizes.updateValue(.init(id: row.id, bytes: size, allocatedBytes: allocation,
                        regularFiles: row.value.counts.regularFiles),
                        forKey: row.rawName) == nil else { return nil }
                } else {
                    if named { fileNodes[row.rawName] = row.id }
                    if let size {
                        if files.updateValue(size, forKey: row.rawName) != nil { filesAreComparable = false }
                    } else { filesAreComparable = false }
                    if let allocation {
                        if allocatedFiles.updateValue(allocation, forKey: row.rawName) != nil { allocationsAreComparable = false }
                    } else { allocationsAreComparable = false }
                }
            }
            return .init(catalog: view.catalogID, sizes: sizes, files: filesAreComparable ? files : nil,
                allocatedFiles: allocationsAreComparable ? allocatedFiles : nil, fileNodes: fileNodes)
        }
    }

    struct BranchEntry: Equatable, Identifiable, Sendable {
        struct ID: Hashable, Sendable { let name: Data; let isFolder: Bool }
        let id: ID
        let previous: UInt64?
        let current: UInt64?
        let currentNode: UInt64?
        var currentFile: UInt64? { id.isFolder ? nil : currentNode }
        var currentFolder: UInt64? { id.isFolder ? currentNode : nil }
        var title: String { String(decoding: id.name, as: UTF8.self) }
        var size: Change { .init(from: previous ?? 0, to: current ?? 0) }
    }

    struct BranchChanges: Equatable, Sendable {
        static let initialCount = 6
        static let maximumCount = 32
        typealias Rows = Ranks<BranchEntry>.Slice

        let logical: Ranks<BranchEntry>?
        let allocated: Ranks<BranchEntry>?

        func rows(for metric: AnalysisLargestFileMetric, direction: Direction = .all) -> Rows? {
            ranks(for: metric)?.rows(for: direction)
        }

        func ranks(for metric: AnalysisLargestFileMetric) -> Ranks<BranchEntry>? { metric == .logical ? logical : allocated }

        init(from before: TopLevelSizes, to after: TopLevelSizes) {
            func compare(files beforeFiles: [Data: UInt64]?, _ afterFiles: [Data: UInt64]?,
                         folderSize: (TopLevelSizes.Folder) -> UInt64?) -> Ranks<BranchEntry>? {
                guard let beforeFiles, let afterFiles,
                      before.sizes.values.allSatisfy({ folderSize($0) != nil }),
                      after.sizes.values.allSatisfy({ folderSize($0) != nil }) else { return nil }
                func changes(from previous: [Data: UInt64], to current: [Data: UInt64], folder: Bool) -> [BranchEntry] {
                    Set(previous.keys).union(current.keys).compactMap { name in
                        guard previous[name] != current[name] else { return nil }
                        return .init(id: .init(name: name, isFolder: folder), previous: previous[name], current: current[name],
                            currentNode: folder ? after.sizes[name]?.id : after.fileNodes[name])
                    }
                }
                let entries = changes(from: beforeFiles, to: afterFiles, folder: false)
                    + changes(from: before.sizes.compactMapValues(folderSize), to: after.sizes.compactMapValues(folderSize), folder: true)
                guard !entries.isEmpty else { return nil }
                let sorted = entries.sorted {
                    if $0.size.magnitude != $1.size.magnitude { return $0.size.magnitude > $1.size.magnitude }
                    if $0.id.name != $1.id.name { return $0.id.name.lexicographicallyPrecedes($1.id.name) }
                    return $0.id.isFolder && !$1.id.isFolder
                }
                return .init(sorted, limit: Self.maximumCount, change: \.size)
            }
            logical = compare(files: before.files, after.files, folderSize: { $0.bytes })
            allocated = compare(files: before.allocatedFiles, after.allocatedFiles, folderSize: { $0.allocatedBytes })
        }
    }

    struct NestedBranch: Equatable, Sendable {
        let branch: Data
        let currentFolder: UInt64
        let changes: BranchChanges
    }

    struct BranchSnapshot: Sendable {
        let priorCatalog: UUID
        let current: TopLevelSizes
        let branches: [Data: BranchChanges]
        var nestedBranch: NestedBranch? = nil

        private struct NestedPair: Sendable {
            let branch: Data
            let previous: UInt64
            let current: UInt64

            init?(in branch: Data, before: TopLevelSizes, changes: BranchChanges) {
                for ranks in [changes.logical, changes.allocated] {
                    guard let entry = ranks?.rows(for: .all).entries.first(where: {
                        $0.previous != nil && $0.currentFolder != nil
                    }), let previous = before.sizes[entry.id.name]?.id, let current = entry.currentFolder else { continue }
                    self.branch = branch
                    self.previous = previous
                    self.current = current
                    return
                }
                return nil
            }
        }

        private enum Read: Sendable {
            case current(TopLevelSizes?)
            case branch(BranchChanges?, NestedPair?)
            case nested(BranchChanges?)
            case deadline
        }

        static func read(prior: TopLevelSizes, from baseline: any AnalysisStoredReadView,
                         to result: StorageAnalysisResult) async -> Self? {
            guard prior.catalog == baseline.catalogID, prior.catalog != result.id else { return nil }
            return await prepare(prior: prior, currentCatalog: result.id, budget: .seconds(2), previous: { parent in
                try await TopLevelSizes.read(from: baseline, within: parent)
            }, updated: { parent in
                try await TopLevelSizes.read(from: result, within: parent)
            })
        }

        static func prepare(prior: TopLevelSizes, currentCatalog: UUID, budget: Duration,
                            previous: @escaping @Sendable (UInt64) async throws -> TopLevelSizes?,
                            updated: @escaping @Sendable (UInt64) async throws -> TopLevelSizes?) async -> Self? {
            let deadline = ContinuousClock.now + budget
            let snapshot: Self? = await withTaskGroup(of: Read.self) { group in
                defer { group.cancelAll() }
                group.addTask { .current(try? await updated(0)) }
                group.addTask {
                    try? await ContinuousClock().sleep(until: deadline)
                    return .deadline
                }
                guard case .current(let current?) = await group.next(), current.catalog == currentCatalog else { return nil }
                let candidates = prior.sizes.compactMap { name, old
                    -> (name: Data, old: UInt64, new: UInt64, change: UInt64, size: UInt64, countChanged: Bool)? in
                    guard let new = current.sizes[name] else { return nil }
                    let logical = Change(from: old.bytes, to: new.bytes).magnitude
                    let allocated = if let before = old.allocatedBytes, let after = new.allocatedBytes {
                        Change(from: before, to: after).magnitude
                    } else { UInt64(0) }
                    let countChanged = if let before = old.regularFiles, let after = new.regularFiles { before != after }
                        else { false }
                    let size = max(old.bytes, new.bytes, old.allocatedBytes ?? 0, new.allocatedBytes ?? 0)
                    return (name, old.id, new.id, max(logical, allocated), size, countChanged)
                }
                let changed = candidates.filter { $0.change > 0 }.sorted {
                    $0.change == $1.change ? $0.name.lexicographicallyPrecedes($1.name) : $0.change > $1.change
                }
                // A folder's net total can hide additions, removals or files
                // changing by opposite amounts. Look at a few candidates within the same deadline.
                let sameSize = candidates.filter { $0.change == 0 && ($0.size > 0 || $0.countChanged) }.sorted {
                    if $0.countChanged != $1.countChanged { return $0.countChanged }
                    return $0.size == $1.size ? $0.name.lexicographicallyPrecedes($1.name) : $0.size > $1.size
                }
                var branches: [Data: BranchChanges] = [:]
                var nestedPair: NestedPair?
                for candidate in Array(changed.prefix(2)) + sameSize.prefix(2) {
                    guard !Task.isCancelled, ContinuousClock.now < deadline else { break }
                    group.addTask {
                        guard let before = try? await previous(candidate.old), before.catalog == prior.catalog,
                              !Task.isCancelled,
                              let after = try? await updated(candidate.new), after.catalog == currentCatalog else { return .branch(nil, nil) }
                        let changes = BranchChanges(from: before, to: after)
                        return .branch(changes, NestedPair(in: candidate.name, before: before, changes: changes))
                    }
                    // Keep the complete root and earlier branches if a later
                    // query misses the budget. The task group still drains it.
                    guard case .branch(let comparison, let child) = await group.next() else { break }
                    branches[candidate.name] = comparison
                    nestedPair = nestedPair ?? child
                }
                var snapshot = Self(priorCatalog: prior.catalog, current: current, branches: branches)
                // Adoption retires the prior catalog. Prepare at most one deeper
                // pair here, using the same deadline and bounded page reader.
                if let nestedPair, !Task.isCancelled, ContinuousClock.now < deadline {
                    group.addTask {
                        guard let before = try? await previous(nestedPair.previous), before.catalog == prior.catalog,
                              !Task.isCancelled,
                              let after = try? await updated(nestedPair.current), after.catalog == currentCatalog else { return .nested(nil) }
                        return .nested(.init(from: before, to: after))
                    }
                    if case .nested(let changes?) = await group.next(), ContinuousClock.now < deadline {
                        snapshot.nestedBranch = .init(branch: nestedPair.branch, currentFolder: nestedPair.current, changes: changes)
                    }
                }
                return snapshot
            }
            return Task.isCancelled ? nil : snapshot
        }
    }

    let previousDate: Date
    let fileCount: Change
    private(set) var logical: SizeChanges
    private(set) var allocated: SizeChanges?
    private(set) var currentCatalog: UUID?
    private(set) var branches: [Data: BranchChanges] = [:]
    private var nestedBranch: NestedBranch?
    var totalSize: Change { logical.total }
    var fileTypes: [FileTypeChange] { logical.fileTypes }
    var folderChanges: FolderChanges? { logical.folders }
    var rootFileChanges: [RootFileChange] { logical.rootFiles }

    func sizes(for metric: AnalysisLargestFileMetric) -> SizeChanges? { metric == .logical ? logical : allocated }

    func nestedRows(for folder: BranchEntry, in branch: Data, metric: AnalysisLargestFileMetric,
                    direction: Direction) -> BranchChanges.Rows? {
        guard let nestedBranch, nestedBranch.branch == branch, nestedBranch.currentFolder == folder.currentFolder,
              branches[branch]?.ranks(for: metric)?.contains(folder) == true,
              let rows = nestedBranch.changes.rows(for: metric, direction: direction), !rows.entries.isEmpty else { return nil }
        return rows
    }

    func containsBranchItem(_ item: BranchEntry, in branch: Data, metric: AnalysisLargestFileMetric) -> Bool {
        if branches[branch]?.ranks(for: metric)?.contains(item) == true { return true }
        return nestedBranch?.branch == branch && nestedBranch?.changes.ranks(for: metric)?.contains(item) == true
    }

    func reportText(metric: AnalysisLargestFileMetric, direction: Direction,
                    expandedBranch: Data? = nil, showsMore: Bool = false, showsNested: Bool = false) -> String? {
        guard let sizes = sizes(for: metric) else { return nil }
        func exactBytes(_ count: UInt64) -> String { count == 1 ? "1 byte" : "\(count) bytes" }
        func bytes(_ value: Change) -> String {
            if value.magnitude == 0 { return "0 bytes" }
            return (value.grew ? "+" : "−") + exactBytes(value.magnitude)
        }
        var lines = [
            "Change Since Previous Scan · \(metric.title) · \(direction.rawValue)",
            "Previous scan · \(previousDate.formatted(date: .abbreviated, time: .shortened))",
            "Measured change · \(bytes(sizes.total))", "File count change · \(fileCount.countText)"
        ]
        if metric == .allocated { lines.append("Hard links and shared blocks can overlap across files.") }
        func add<Row: Equatable & Sendable>(_ title: String, rows: Ranks<Row>.Slice?, line: (Row) -> String) {
            guard let rows, !rows.entries.isEmpty else { return }
            lines += ["", title + " · \(rows.entries.count) of \(rows.total)"] + rows.entries.map { "• " + line($0) }
        }
        let folders = sizes.folders?.ranks.rows(for: direction)
        add("Top-level folders", rows: folders) { "\(StorageScanPresentation.reportName($0.title)) · \(bytes($0.size))" }
        let sameSize = sizes.folders?.sameSize.filter {
            branches[$0.id]?.rows(for: metric, direction: direction)?.entries.isEmpty == false
        } ?? []
        if !sameSize.isEmpty {
            lines += ["", "Changes inside folders of the same size"] + sameSize.map { "• " + StorageScanPresentation.reportName($0.title) }
        }
        add("Files here", rows: sizes.rootFileRanks.rows(for: direction)) {
            "\(StorageScanPresentation.reportName($0.title)) · \(bytes($0.size))"
        }
        add("File types", rows: sizes.fileTypeRanks.rows(for: direction)) { "\($0.id.title) · \(bytes($0.size))" }
        if let expandedBranch,
           sameSize.contains(where: { $0.id == expandedBranch }) || folders?.entries.contains(where: { $0.id == expandedBranch }) == true,
           let branch = branches[expandedBranch]?.rows(for: metric, direction: direction), !branch.entries.isEmpty {
            let title = StorageScanPresentation.reportName(String(decoding: expandedBranch, as: UTF8.self))
            let limit = showsMore ? BranchChanges.maximumCount : BranchChanges.initialCount
            func addBranch(_ rows: BranchChanges.Rows, titled title: String, limit: Int) {
                let entries = rows.entries.prefix(limit)
                lines += ["", "Changes inside \(title) · \(entries.count) of \(rows.total)"]
                for entry in entries {
                    let label = StorageScanPresentation.reportName(entry.title)
                    let before = entry.previous.map(exactBytes) ?? "Absent"
                    let after = entry.current.map(exactBytes) ?? "Absent"
                    let change = entry.previous == nil ? "Added" : entry.current == nil ? "Removed" : bytes(entry.size)
                    lines.append("• \(label) · \(before) → \(after) · \(change)")
                }
            }
            addBranch(branch, titled: title, limit: limit)
            if showsNested, let nestedBranch,
               let folder = branch.entries.prefix(limit).first(where: { $0.currentFolder == nestedBranch.currentFolder }),
               let rows = nestedRows(for: folder, in: expandedBranch, metric: metric, direction: direction) {
                let folderName = StorageScanPresentation.reportName(folder.title)
                addBranch(rows, titled: "\(title)/\(folderName)", limit: BranchChanges.initialCount)
            }
        }
        return lines.joined(separator: "\n")
    }

    init?(from previous: StoredAnalysisSummary, priorReport: AnalysisAttributionReport,
          to current: StoredAnalysisSummary, report: AnalysisAttributionReport?, date: Date,
          previousCoverage: AnalysisScanCoverage, coverage: AnalysisScanCoverage) {
        guard previous.complete, current.complete, Self.isComparable(previousCoverage), Self.isComparable(coverage),
              let before = Self.exactSize(previous.value.bytes.dataLogical),
              let after = Self.exactSize(current.value.bytes.dataLogical) else { return nil }
        previousDate = date
        fileCount = .init(from: previous.value.counts.regularFiles, to: current.value.counts.regularFiles)
        logical = Self.compareSizes(from: before, to: after, prior: priorReport, current: report, metric: .dataLogical)
        if let priorAllocation = Self.exactSize(previous.value.bytes.allForkAllocated),
           let allocation = Self.exactSize(current.value.bytes.allForkAllocated) {
            allocated = Self.compareSizes(from: priorAllocation, to: allocation, prior: priorReport,
                current: report, metric: .allForkAllocated)
        }
    }

    private static func compareSizes(from before: UInt64, to after: UInt64, prior: AnalysisAttributionReport,
                                     current: AnalysisAttributionReport?, metric: AnalysisByteMetric) -> SizeChanges {
        let delta = Change(from: before, to: after)
        guard let current, let oldTypes = typeSizes(in: prior, total: before, metric: metric),
              let newTypes = typeSizes(in: current, total: after, metric: metric) else { return .init(total: delta) }
        let ranked = AnalysisFileType.allCases.compactMap { type -> FileTypeChange? in
            let change = Change(from: oldTypes[type, default: 0], to: newTypes[type, default: 0])
            return change.magnitude == 0 ? nil : .init(id: type, size: change)
        }.sorted {
            $0.size.magnitude == $1.size.magnitude ? $0.id.rawValue < $1.id.rawValue : $0.size.magnitude > $1.size.magnitude
        }
        return .init(total: delta, fileTypeRanks: .init(ranked, change: \.size))
    }

    mutating func compareTopLevelItems(from prior: TopLevelSizes, to current: TopLevelSizes,
                                       branchSnapshot: BranchSnapshot? = nil) {
        guard prior.catalog != current.catalog else { return }
        currentCatalog = current.catalog
        let matchedSnapshot = branchSnapshot.flatMap {
            $0.priorCatalog == prior.catalog && $0.current.catalog == current.catalog ? $0 : nil
        }
        branches = matchedSnapshot?.branches ?? [:]
        nestedBranch = matchedSnapshot?.nestedBranch
        func folders(for metric: AnalysisLargestFileMetric, size: (TopLevelSizes.Folder) -> UInt64?) -> FolderChanges? {
            guard prior.sizes.values.allSatisfy({ size($0) != nil }),
                  current.sizes.values.allSatisfy({ size($0) != nil }) else { return nil }
            let changes = Set(prior.sizes.keys).union(current.sizes.keys).compactMap { name -> FolderChange? in
                let folder = current.sizes[name]
                let change = Change(from: prior.sizes[name].flatMap(size) ?? 0, to: folder.flatMap(size) ?? 0)
                return change.magnitude > 0 ? .init(id: name, size: change, currentFolder: folder?.id) : nil
            }.sorted {
                $0.size.magnitude == $1.size.magnitude ? $0.id.lexicographicallyPrecedes($1.id)
                    : $0.size.magnitude > $1.size.magnitude
            }
            let sameSize = branches.compactMap { name, branch -> FolderChange? in
                guard let old = prior.sizes[name].flatMap(size), let folder = current.sizes[name], old == size(folder),
                      branch.rows(for: metric)?.entries.isEmpty == false else { return nil }
                return .init(id: name, size: .init(from: old, to: old), currentFolder: folder.id)
            }.sorted { $0.id.lexicographicallyPrecedes($1.id) }
            return .init(catalog: current.catalog, ranks: .init(changes, change: \.size), sameSize: sameSize)
        }
        logical.folders = folders(for: .logical, size: { $0.bytes })
        logical.rootFileRanks = Self.changedFiles(from: prior.files, to: current.files, nodes: current.fileNodes)
        if allocated != nil {
            allocated?.folders = folders(for: .allocated, size: { $0.allocatedBytes })
            allocated?.rootFileRanks = Self.changedFiles(from: prior.allocatedFiles, to: current.allocatedFiles, nodes: current.fileNodes)
        }
    }

    private static func changedFiles(from prior: [Data: UInt64]?, to current: [Data: UInt64]?, nodes: [Data: UInt64]) -> Ranks<RootFileChange> {
        guard let previousFiles = prior, let currentFiles = current else { return .init(change: \.size) }
        let changedFiles = Set(previousFiles.keys).union(currentFiles.keys).compactMap { name -> RootFileChange? in
            let change = Change(from: previousFiles[name, default: 0], to: currentFiles[name, default: 0])
            return change.magnitude == 0 ? nil : .init(id: name, size: change, currentFile: nodes[name])
        }.sorted {
            $0.size.magnitude == $1.size.magnitude ? $0.id.lexicographicallyPrecedes($1.id)
                : $0.size.magnitude > $1.size.magnitude
        }
        return .init(changedFiles, change: \.size)
    }

    static func isComparable(_ coverage: AnalysisScanCoverage) -> Bool {
        guard coverage.terminalReason == nil, coverage.uncategorizedNotices == 0,
              let notices = coverage.workerNotices else { return false }
        return notices == 0 || coverage.reasonCountsAreComplete && notices == coverage[.policyExclusion]
    }

    private static func exactSize(_ size: AnalysisMetricSubtotal) -> UInt64? {
        !size.overflowed && size.failedCount == 0 && size.notReturnedCount == 0 ? size.knownBytes : nil
    }

    private static func typeSizes(in report: AnalysisAttributionReport, total: UInt64,
                                  metric: AnalysisByteMetric) -> [AnalysisFileType: UInt64]? {
        guard report.isComplete, !report.isProvisional, report.fileTypes.count <= AnalysisFileType.allCases.count else { return nil }
        var values: [AnalysisFileType: UInt64] = [:], sum: UInt64 = 0
        for row in report.fileTypes {
            guard case .filtered(0, .fileTypes, let key) = row.storedTarget,
                  let value = Int(exactly: key), let type = AnalysisFileType(rawValue: value),
                  let size = exactSize(row.bytes[metric]), size <= total - sum,
                  values.updateValue(size, forKey: type) == nil else { return nil }
            sum += size
        }
        return sum == total ? values : nil
    }
}

struct StorageRefreshComparisonView: View {
    let comparison: AnalysisRefreshComparison
    let onRankFolder: ((AnalysisRefreshComparison.FolderChange, AnalysisLargestFileMetric) -> Void)?
    let onRankBranchFolder: ((Data, AnalysisRefreshComparison.BranchEntry, AnalysisLargestFileMetric) -> Void)?
    let onOpenFile: ((AnalysisRefreshComparison.RootFileChange, AnalysisLargestFileMetric, StoredLocationAction) -> Void)?
    let onOpenFolder: ((AnalysisRefreshComparison.FolderChange, AnalysisLargestFileMetric, StoredLocationAction) -> Void)?
    let onOpenBranchItem: ((Data, AnalysisRefreshComparison.BranchEntry, AnalysisLargestFileMetric, StoredLocationAction) -> Void)?
    let onCopy: ((String) -> Bool)?
    let allowsMotion: () -> Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var metric = AnalysisLargestFileMetric.logical
    @State private var direction = AnalysisRefreshComparison.Direction.all
    @State private var expandedBranch: Data?
    @State private var showsMoreChanges = false
    @State private var showsNestedChanges = false
    @State private var copyFeedback: String?
    private var disclosureAnimation: Animation? { reduceMotion || !allowsMotion() ? nil : .easeInOut(duration: 0.17) }

    var body: some View {
        let visibleMetric: AnalysisLargestFileMetric = comparison.allocated == nil ? .logical : metric
        let sizes = comparison.sizes(for: visibleMetric) ?? comparison.logical
        let folders = sizes.folders?.ranks.rows(for: direction).entries ?? []
        let sameSizeFolders = (sizes.folders?.sameSize ?? []).filter {
            comparison.branches[$0.id]?.rows(for: visibleMetric, direction: direction)?.entries.isEmpty == false
        }
        let files = sizes.rootFileRanks.rows(for: direction).entries
        let types = sizes.fileTypeRanks.rows(for: direction).entries
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text("Change Since Previous Scan").interfaceFont(.headline)
                Button("Copy Changes") {
                    guard let onCopy, let text = comparison.reportText(metric: visibleMetric, direction: direction,
                        expandedBranch: expandedBranch, showsMore: showsMoreChanges, showsNested: showsNestedChanges) else { return }
                    copyFeedback = onCopy(text) ? "Copied" : "Clipboard unavailable"
                }.buttonStyle(.link).disabled(onCopy == nil)
                    .accessibilityIdentifier("analysis-copy-changes")
                if let copyFeedback { Text(copyFeedback).foregroundStyle(.secondary) }
            }
            Text(comparison.previousDate.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
            if comparison.allocated != nil {
                Picker("Compare file sizes", selection: $metric) {
                    Text("Logical").tag(AnalysisLargestFileMetric.logical)
                    Text("Allocated").tag(AnalysisLargestFileMetric.allocated)
                }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 240)
            }
            if sizes.hasRankedChanges {
                Picker("Filter measured changes", selection: $direction) {
                    ForEach(AnalysisRefreshComparison.Direction.allCases, id: \.self) { value in
                        Text(value.rawValue).tag(value)
                    }
                }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 300)
                    .accessibilityIdentifier("analysis-change-direction")
            }
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                GridRow {
                    Text(visibleMetric.title)
                    let totalColor = deltaColor(for: sizes.total)
                    Text(sizes.total.sizeText)
                        .monospacedDigit()
                        .fontWeight(sizes.total.magnitude > 0 ? .semibold : .regular)
                        .foregroundStyle(totalColor)
                        .padding(.horizontal, sizes.total.magnitude > 0 ? 6 : 0)
                        .padding(.vertical, sizes.total.magnitude > 0 ? 1 : 0)
                        .background {
                            if sizes.total.magnitude > 0 {
                                Capsule().fill(totalColor.opacity(0.11))
                            }
                        }
                }
                GridRow {
                    Text("Files counted")
                    Text(comparison.fileCount.countText)
                        .monospacedDigit()
                        .foregroundStyle(deltaColor(for: comparison.fileCount))
                }
                if !folders.isEmpty {
                    Text(direction.rankingTitle + " in top-level folders").foregroundStyle(.secondary).gridCellColumns(2)
                    folderRows(folders, metric: visibleMetric)
                }
                if !sameSizeFolders.isEmpty {
                    Text("Changes inside folders of the same size").foregroundStyle(.secondary).gridCellColumns(2)
                    folderRows(sameSizeFolders, metric: visibleMetric)
                }
                if !files.isEmpty {
                    Text(direction.rankingTitle + " in files here").foregroundStyle(.secondary).gridCellColumns(2)
                    ForEach(files) { row in
                        GridRow {
                            if row.currentFile != nil, let onOpenFile {
                                locationLink(row.title, kind: "file", perform: { onOpenFile(row, visibleMetric, $0) }) { Text(row.title) }
                            } else { Text(row.title).lineLimit(1).help(row.title) }
                            Text(row.size.sizeText).monospacedDigit().foregroundStyle(deltaColor(for: row.size))
                        }
                    }
                }
                if !types.isEmpty {
                    Text(direction.rankingTitle + " by file type").foregroundStyle(.secondary).gridCellColumns(2)
                    ForEach(types) { row in
                        GridRow { Text(row.id.title); Text(row.size.sizeText).monospacedDigit().foregroundStyle(deltaColor(for: row.size)) }
                    }
                }
                if direction != .all && sizes.hasRankedChanges && folders.isEmpty && sameSizeFolders.isEmpty && files.isEmpty && types.isEmpty {
                    Text("No recorded \(direction.rawValue.lowercased()) in these groups.").foregroundStyle(.secondary).gridCellColumns(2)
                }
            }
        }.interfaceFont(.caption).textSelection(.enabled)
            .onChange(of: comparison.currentCatalog) { _, _ in
                expandedBranch = nil
                showsMoreChanges = false
                copyFeedback = nil
            }
            .onChange(of: visibleMetric) { _, _ in showsMoreChanges = false; showsNestedChanges = false; copyFeedback = nil }
            .onChange(of: direction) { _, _ in
                expandedBranch = nil
                showsMoreChanges = false
                copyFeedback = nil
            }
            .onChange(of: expandedBranch) { _, _ in showsNestedChanges = false; copyFeedback = nil }
            .onChange(of: showsMoreChanges) { _, _ in showsNestedChanges = false; copyFeedback = nil }
            .onChange(of: showsNestedChanges) { _, _ in copyFeedback = nil }
    }

    private func folderRows(_ folders: [AnalysisRefreshComparison.FolderChange], metric: AnalysisLargestFileMetric) -> some View {
        ForEach(folders) { row in
            let branch = comparison.branches[row.id]?.rows(for: metric, direction: direction)
            GridRow {
                HStack(spacing: 9) {
                    let actions = onOpenFolder.map { open in
                        { (action: StoredLocationAction) in open(row, metric, action) }
                    }
                    if row.currentFolder != nil, let onRankFolder {
                        Button(action: { onRankFolder(row, metric) }) { Text(row.title).lineLimit(1) }
                            .buttonStyle(.link).help("Show largest files in \(row.title)")
                            .accessibilityHint("Show largest files in this folder")
                            .contextMenu { locationCommands(actions) }
                    } else if row.currentFolder != nil, let actions {
                        locationLink(row.title, kind: "folder", perform: actions) { Text(row.title) }
                    } else { Text(row.title).lineLimit(1).help(row.title) }
                    if branch?.entries.isEmpty == false {
                        Button(expandedBranch == row.id ? "Hide Changes" : "Show Changes") {
                            withAnimation(disclosureAnimation) {
                                expandedBranch = expandedBranch == row.id ? nil : row.id
                                showsMoreChanges = false
                            }
                        }.buttonStyle(.link).accessibilityHint("Compare recorded items in \(row.title)")
                    }
                }
                Text(row.size.magnitude == 0 ? "Same total" : row.size.sizeText)
                    .monospacedDigit()
                    .foregroundStyle(deltaColor(for: row.size))
            }
            if expandedBranch == row.id, let branch, !branch.entries.isEmpty {
                GridRow {
                    branchChanges(in: row.id, rows: branch, metric: metric).gridCellColumns(2)
                }
            }
        }
    }

    private func locationLink<Caption: View>(_ title: String, kind: String, perform: @escaping (StoredLocationAction) -> Void,
                                             @ViewBuilder caption: () -> Caption) -> some View {
        Button(action: { perform(.showInExplorer) }) { caption().lineLimit(1) }
            .buttonStyle(.link).help("Show \(title) in Explorer")
            .accessibilityHint("Show this \(kind) in Explorer")
            .contextMenu { locationCommands(perform) }
    }

    @ViewBuilder private func locationCommands(_ perform: ((StoredLocationAction) -> Void)?) -> some View {
        if let perform {
            Button(StoredLocationAction.showInExplorer.rawValue) { perform(.showInExplorer) }
            Button(StoredLocationAction.properties.rawValue) { perform(.properties) }
            Button(StoredLocationAction.copyPath.rawValue) { perform(.copyPath) }
        }
    }

    private func branchChanges(in branch: Data, rows: AnalysisRefreshComparison.BranchChanges.Rows,
                               metric: AnalysisLargestFileMetric) -> some View {
        typealias Changes = AnalysisRefreshComparison.BranchChanges
        let name = String(decoding: branch, as: UTF8.self)
        let visible = rows.entries.prefix(showsMoreChanges ? Changes.maximumCount : Changes.initialCount)
        return VStack(alignment: .leading, spacing: 6) {
            Text("Changes inside \(name)").fontWeight(.semibold).lineLimit(1).help(name)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                changeHeader
                ForEach(visible) { entry in
                    let nested = comparison.nestedRows(for: entry, in: branch, metric: metric, direction: direction)
                    changeRow(entry) {
                        HStack(spacing: 9) {
                            changeItem(entry, in: branch, metric: metric, canRankFolder: true)
                            if nested != nil {
                                Button(showsNestedChanges ? "Hide Changes" : "Show Changes") {
                                    withAnimation(disclosureAnimation) { showsNestedChanges.toggle() }
                                }.buttonStyle(.link)
                                    .accessibilityLabel(showsNestedChanges ? "Hide Changes in \(entry.title)" : "Show Changes in \(entry.title)")
                            }
                        }
                    }
                    if showsNestedChanges, let nested {
                        GridRow {
                            nestedChanges(nested, titled: "\(name)/\(entry.title)", in: branch, metric: metric)
                                .gridCellColumns(4)
                        }
                    }
                }
            }
            if rows.entries.count > Changes.initialCount {
                Button(showsMoreChanges ? "Show Fewer Changes" : "Show \(rows.entries.count) Changes") {
                    withAnimation(disclosureAnimation) { showsMoreChanges.toggle() }
                }.buttonStyle(.link)
            }
            if rows.total > visible.count {
                Text("Showing \(visible.count) of \(rows.total) changes").foregroundStyle(.secondary)
            }
        }.padding(.vertical, 5)
    }

    private func nestedChanges(_ rows: AnalysisRefreshComparison.BranchChanges.Rows, titled title: String,
                               in branch: Data, metric: AnalysisLargestFileMetric) -> some View {
        let visible = rows.entries.prefix(AnalysisRefreshComparison.BranchChanges.initialCount)
        return VStack(alignment: .leading, spacing: 6) {
            Text("Changes inside \(title)").fontWeight(.semibold).lineLimit(1).help(title)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                changeHeader
                ForEach(visible) { entry in
                    changeRow(entry) { changeItem(entry, in: branch, metric: metric, canRankFolder: false) }
                }
            }
            if rows.total > visible.count {
                Text("Showing \(visible.count) of \(rows.total) changes").foregroundStyle(.secondary)
            }
        }.padding(.leading, 14).padding(.vertical, 4)
    }

    private var changeHeader: some View {
        GridRow {
            Text("Item")
            Text("Previous").gridColumnAlignment(.trailing)
            Text("Current").gridColumnAlignment(.trailing)
            Text("Change").gridColumnAlignment(.trailing)
        }.foregroundStyle(.secondary)
    }

    private func changeRow<Item: View>(_ entry: AnalysisRefreshComparison.BranchEntry, @ViewBuilder item: () -> Item) -> some View {
        let changeColor: Color = if entry.previous == nil {
            InterfaceStatusTone.warning.textColor
        } else if entry.current == nil {
            InterfaceStatusTone.success.textColor
        } else {
            deltaColor(for: entry.size)
        }
        return GridRow {
            item()
            Text(entry.previous.map(FileSizeText.unsigned) ?? "—").monospacedDigit()
            Text(entry.current.map(FileSizeText.unsigned) ?? "—").monospacedDigit()
            Text(entry.previous == nil ? "Added" : entry.current == nil ? "Removed" : entry.size.sizeText)
                .monospacedDigit()
                .foregroundStyle(changeColor)
        }
    }

    private func deltaColor(for change: AnalysisRefreshComparison.Change) -> Color {
        guard change.magnitude > 0 else { return .secondary }
        return change.grew ? InterfaceStatusTone.warning.textColor : InterfaceStatusTone.success.textColor
    }

    @ViewBuilder private func changeItem(_ entry: AnalysisRefreshComparison.BranchEntry, in branch: Data,
                                         metric: AnalysisLargestFileMetric, canRankFolder: Bool) -> some View {
        let actions = onOpenBranchItem.map { open in
            { (action: StoredLocationAction) in open(branch, entry, metric, action) }
        }
        let icon = entry.id.isFolder ? "folder" : "doc"
        if canRankFolder, entry.currentFolder != nil, let onRankBranchFolder {
            Button { onRankBranchFolder(branch, entry, metric) } label: {
                Label(entry.title, systemImage: icon).lineLimit(1)
            }.buttonStyle(.link).help("Show largest files in \(entry.title)")
                .accessibilityLabel("Largest Files in \(entry.title)")
                .contextMenu { locationCommands(actions) }
        } else if entry.currentNode != nil, let actions {
            locationLink(entry.title, kind: entry.id.isFolder ? "folder" : "file", perform: actions) {
                Label(entry.title, systemImage: icon).lineLimit(1)
            }
        } else {
            Label(entry.title, systemImage: icon).lineLimit(1).help(entry.title)
        }
    }
}

/// Display policy only. Scan state, cancellation and stored-result ownership
/// remain with the coordinator. Never infer completion from a byte count.
struct StorageScanPresentation {
    static let refreshHelp = "Check for changes here. Saved observations are reused when enabled; a full scan runs when needed."
    static let fullScanHelp = "Check every folder here, including folders that have not changed. Your files are untouched."
    static func location(_ root: URL) -> String { "Location: " + root.path }

    static func reportName(_ value: String) -> String {
        String(String.UnicodeScalarView(value.unicodeScalars.map { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: "�"
            default: scalar
            }
        }))
    }

    static func scanTime(_ duration: TimeInterval?, working: Bool = false, previous: Bool = false) -> String? {
        guard let duration else { return nil }
        let title = previous ? "Previous scan time: " : working ? "Elapsed: " : "Scan time: "
        return title + elapsed(duration)
    }

    static func retainedObservation(_ date: Date, complete: Bool, refreshing: Bool = false,
                                    refresh: AnalysisRefreshCheckpoint? = nil) -> String {
        (refreshing ? "Refreshing… · " : "") + recordedObservation(date, refresh: refresh)
            + (complete ? "" : " · Partial result")
    }
    static func recordedObservation(_ date: Date, refresh: AnalysisRefreshCheckpoint?) -> String {
        let latest = date.formatted(date: .abbreviated, time: .shortened)
        if let refresh, refresh.mayContainEarlierObservations {
            let original = refresh.originalObservedThrough.formatted(date: .abbreviated, time: .shortened)
            return "Changes refreshed \(latest) · Other observations from \(original) · May have changed"
        }
        return "Last analyzed \(latest) · May be out of date"
    }

    static func refreshResult(_ result: StorageAnalysisResult) -> String? {
        if let refresh = result.refreshCheckpoint, refresh.isIncremental {
            guard refresh.mayContainEarlierObservations else {
                return "Folders refreshed · No earlier observations reused"
            }
            let original = refresh.originalObservedThrough.formatted(date: .abbreviated, time: .shortened)
            return "Changed folders updated · Other observations reused from \(original)"
        }
        return result.refreshFallbackReason == nil ? nil : "A full scan was needed to update this folder."
    }

    let title: String
    let guidance: String
    let isWorking: Bool

    init(status: StorageScanStatus?, working: Bool, coverage: AnalysisScanCoverage = .init(), hasCurrentResults: Bool = true, fallback: String = "Ready to scan") {
        isWorking = working
        switch status {
        case .preparing: title = "Getting ready…"; guidance = "Preparing access to your chosen location."
        case .scanning: title = "Scanning…"; guidance = "Results appear as files are counted. You can keep browsing."
        case .completed:
            title = working ? "Finishing your results…" : "Scan complete"
            guidance = working ? "Organizing the breakdown." : "Choose a group or folder to explore its size."
        case .partial:
            title = working ? "Finishing your results…" : "Some items weren’t included"
            guidance = StorageAnalysisCoverageText.guidance(coverage)
        case .cancelled:
            title = working ? "Stopping…" : "Scan stopped"
            guidance = working ? "Waiting for scanning to finish safely."
                : hasCurrentResults ? "These results cover only the files already counted."
                : "No results are available from this stopped scan. Choose Refresh when you’re ready."
        case .failed(let failure):
            title = working ? "Stopping…" : "Couldn’t finish this scan"
            switch failure {
            case .accessDenied: guidance = "Check this location in Review Access. Its permissions may still limit which files you can read."
            case .busy: guidance = "Let the current file operation finish, then try again."
            case .unavailable: guidance = "Reconnect this drive or choose another folder."
            case .unsupportedLocation: guidance = "Choose a local folder or drive to analyze."
            case .changed: guidance = "This location changed during the scan. Scan again for a fresh result."
            case .resourceLimit: guidance = "Try scanning a smaller folder. Results already counted may still be available."
            default: guidance = "Try scanning again. If this continues, export App Logs from Help."
            }
        case nil: title = working ? "Getting ready…" : fallback; guidance = working ? "Preparing your chosen location." : ""
        }
    }

    init(_ value: FolderSummaryValue) {
        self.init(status: value.scanStatus, working: value.isRunning, coverage: value.coverage,
            hasCurrentResults: !value.observationIsPrevious && value.counts != nil && value.bytes != nil, fallback: value.message)
    }

    static func size(_ bytes: AnalysisByteSubtotals, files: UInt64, live: Bool) -> String {
        if hasObservedSize(bytes.dataLogical, files: files), hasObservedSize(bytes.allForkAllocated, files: files) {
            return "File size: " + storageMetricText(bytes.dataLogical, files: files)
                + " · Size on disk: " + storageMetricText(bytes.allForkAllocated, files: files)
                + (live ? " counted so far" : "")
        }
        return storageMetricText(bytes.dataLogical, files: files) + (live ? " counted so far" : " in files")
    }

    private static func hasObservedSize(_ subtotal: AnalysisMetricSubtotal, files: UInt64) -> Bool {
        guard subtotal.knownBytes != nil, !subtotal.overflowed else { return false }
        let missing = subtotal.notReturnedCount.addingReportingOverflow(subtotal.failedCount)
        // Empty folders have genuine zero totals. For nonempty observations,
        // an all-missing metric's initial zero is not an observed allocation.
        return !missing.overflow && (files == 0 ? missing.partialValue == 0 : missing.partialValue < files)
    }

    static func sizeHelp(_ details: String? = nil) -> String {
        let explanation = "File size counts logical file data. Size on disk is reported allocation, including resource forks. Sparse files, compression, hard links and APFS clones can make these totals differ; hard-linked names can overlap. Allocation is not exclusive physical usage, drive used space or space guaranteed to be freed by deletion. Partial totals cover only observed files and returned metadata."
        guard let details, !details.isEmpty else { return explanation }
        return explanation + "\n\n" + details
    }

    static func counts(_ counts: AnalysisEntryCounts) -> String {
        "\(counts.regularFiles.formatted()) files · \(counts.directories.formatted()) folders"
    }

    static func elapsed(_ elapsed: TimeInterval) -> String {
        guard elapsed.isFinite, elapsed >= 0, elapsed < Double(Int.max) else { return "Time unavailable" }
        if elapsed < 60 { return String(format: "%.1f s", elapsed) }
        let seconds = Int(elapsed)
        return seconds < 3600 ? "\(seconds / 60)m \(seconds % 60)s" : "\(seconds / 3600)h \((seconds % 3600) / 60)m"
    }
}

/// A real preparing state, not an empty capacity ring or fabricated chart.
struct StorageScanPlaceholder: View {
    var working: Bool
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "chart.pie").interfaceFont(.title).foregroundStyle(.secondary)
            Text(working ? "Building your storage picture" : "Your storage breakdown appears here")
                .interfaceFont(.callout.weight(.medium))
            Text(working ? "The chart fills in as files are counted." : "Scan a folder or drive to see what takes up space.")
                .interfaceFont(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, minHeight: 150).padding(12)
            .background(.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 12))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("storage-analysis-chart-placeholder")
    }
}
