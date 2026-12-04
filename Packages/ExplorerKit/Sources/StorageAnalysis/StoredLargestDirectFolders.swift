import CoreFoundation
import Foundation

/// Ranks each folder's directly contained file names in the sealed scan.
/// Allocated sizes can overlap when observed files share underlying blocks.
@_spi(ApplicationOwnership)
public struct StoredLargestDirectFolders: Sendable {
    public static let standardLimit = 12
    public static let expandedLimit = 48

    public struct Folder: Identifiable, Sendable {
        public let id: UInt64
        public let source: UInt64
        public let relativePath: Data
        public let value: StoredAnalysisValue

        public var title: String? {
            guard let leaf = relativePath.split(separator: 47).last else { return nil }
            return String(decoding: leaf, as: UTF8.self)
        }
    }

    public let folders: [Folder]
    public let rankableFolders: UInt64
    public let fileType: AnalysisFileType?
    public let fileExtension: AnalysisFileExtension?
    public let total: StoredAnalysisValue
    public let remainder: StoredAnalysisValue

    static func decode(_ frames: [[String: Any]], metric: AnalysisLargestFileMetric,
                       startup: Bool, pathDepth: Int, root: UInt64 = 0, fileType: AnalysisFileType? = nil,
                       fileExtension: AnalysisFileExtension? = nil, limit: Int = standardLimit) throws -> Self {
        var endFields: Set<String> = ["kind", "revision", "metric", "startup", "count", "rankable", "total", "remainder"]
        if root != 0 { endFields.formUnion(["folder", "folder_source", "folder_path"]) }
        if fileType != nil { endFields.insert("file_type") }
        if fileExtension != nil { endFields.insert("file_extension") }
        guard fileType == nil || fileExtension == nil,
              [standardLimit, expandedLimit].contains(limit), (1...(limit / 4 + 1)).contains(frames.count), let end = frames.last,
              Set(end.keys) == endFields,
              end["kind"] as? String == "largest_folder_end", strictInteger(end["revision"]) == 1,
              strictInteger(end["metric"]) == metric.byteMetric.rawValue,
              strictInteger(end["file_type"]) == fileType?.rawValue,
              end["file_extension"] as? String == fileExtension?.wireValue,
              let pair = end["startup"] as? NSNumber, CFGetTypeID(pair) == CFBooleanGetTypeID(), pair.boolValue == startup,
              let count = strictInteger(end["count"]), (0...limit).contains(count) else { throw StorageScanFailure.invalidOutput }
        let scope: (source: Int, path: Data, descendantPrefix: Data)?
        if root == 0 { scope = nil }
        else {
            guard try storedNumber(end["folder"]) == root, root < Int64.max,
                  let source = strictInteger(end["folder_source"]), startup ? (1...2).contains(source) : source == 0
            else { throw StorageScanFailure.invalidOutput }
            let atSourceRoot = startup && root == UInt64(source)
            let path = try StoredLargestFiles.rawPath(end["folder_path"], depth: pathDepth, allowsEmpty: atSourceRoot)
            guard path.isEmpty == atSourceRoot, !startup || atSourceRoot || root > 2 else { throw StorageScanFailure.invalidOutput }
            scope = (source, path, path + Data([47]))
        }
        let rankable = try storedNumber(end["rankable"])
        let total = try directFiles(end["total"])
        let remainder = try directFiles(end["remainder"])
        guard rankable <= total.counts.regularFiles, count == Int(min(UInt64(limit), rankable)) else { throw StorageScanFailure.invalidOutput }
        if UInt64(count) == rankable, let bytes = remainder.bytes[metric.byteMetric].knownBytes, bytes != 0 {
            throw StorageScanFailure.invalidOutput
        }

        var folders = [Folder](), ids = Set<UInt64>(), locations = Set<Data>()
        var files = remainder.counts.regularFiles, combined = remainder.bytes
        var previous: (bytes: UInt64, id: UInt64)?
        for frame in frames.dropLast() {
            guard Set(frame.keys) == ["kind", "rows"], frame["kind"] as? String == "largest_folder_rows",
                  let rows = frame["rows"] as? [[String: Any]], (1...4).contains(rows.count),
                  folders.count + rows.count <= count else { throw StorageScanFailure.invalidOutput }
            for row in rows {
                let id = try storedNumber(row["id"])
                guard Set(row.keys) == ["id", "source", "path", "value"], id < Int64.max, ids.insert(id).inserted,
                      let source = strictInteger(row["source"]), startup ? (1...2).contains(source) : source == 0 else {
                    throw StorageScanFailure.invalidOutput
                }
                let path = try StoredLargestFiles.rawPath(row["path"], depth: pathDepth, allowsEmpty: true)
                guard startup ? id != 0 && (id <= 2 ? UInt64(source) == id && path.isEmpty : !path.isEmpty)
                    : (id == 0) == path.isEmpty else { throw StorageScanFailure.invalidOutput }
                if let scope {
                    guard source == scope.source, id >= root,
                          id == root ? path == scope.path : scope.path.isEmpty || path.starts(with: scope.descendantPrefix)
                    else { throw StorageScanFailure.invalidOutput }
                }
                var location = Data([UInt8(source)])
                location.append(path)
                guard locations.insert(location).inserted else { throw StorageScanFailure.invalidOutput }
                let value = try directFiles(row["value"])
                guard let bytes = value.bytes[metric.byteMetric].knownBytes, bytes > 0,
                      previous.map({ $0.bytes > bytes || $0.bytes == bytes && $0.id < id }) != false else {
                    throw StorageScanFailure.invalidOutput
                }
                let (next, overflow) = files.addingReportingOverflow(value.counts.regularFiles)
                guard !overflow, next <= total.counts.regularFiles else { throw StorageScanFailure.invalidOutput }
                files = next
                combined.merge(value.bytes)
                previous = (bytes, id)
                folders.append(.init(id: id, source: UInt64(source), relativePath: path, value: value))
            }
        }
        guard folders.count == count, files == total.counts.regularFiles, combined == total.bytes else {
            throw StorageScanFailure.invalidOutput
        }
        return .init(folders: folders, rankableFolders: rankable, fileType: fileType, fileExtension: fileExtension,
            total: total, remainder: remainder)
    }

    private static func directFiles(_ field: Any?) throws -> StoredAnalysisValue {
        let value = try StoredAnalysisValue(encoded: storedBlob(field, length: 140))
        guard value.counts.total == value.counts.regularFiles else { throw StorageScanFailure.invalidOutput }
        for metric in AnalysisByteMetric.allCases {
            let subtotal = value.bytes[metric]
            if subtotal.notReturnedCount + subtotal.failedCount == value.counts.regularFiles, subtotal.knownBytes != 0 {
                throw StorageScanFailure.invalidOutput
            }
        }
        return value
    }
}

extension StorageAnalysisResult {
    @_spi(ApplicationOwnership)
    public func largestDirectFolders(metric: AnalysisLargestFileMetric) async throws -> StoredLargestDirectFolders {
        try await largestDirectFolders(in: 0, metric: metric)
    }

    @_spi(ApplicationOwnership)
    public func largestDirectFolders(in root: UInt64, metric: AnalysisLargestFileMetric) async throws -> StoredLargestDirectFolders {
        try await readLargestDirectFolders(in: root, metric: metric, fileType: nil)
    }

    @_spi(ApplicationOwnership)
    public func largestDirectFolders(in root: UInt64, metric: AnalysisLargestFileMetric, matching fileType: AnalysisFileType)
        async throws -> StoredLargestDirectFolders {
        guard supportsLargestFolderTypeFilter, classificationRevision.fileTypes.contains(fileType) else { throw StorageScanFailure.invalidOutput }
        return try await readLargestDirectFolders(in: root, metric: metric, fileType: fileType)
    }

    @_spi(ApplicationOwnership)
    public func expandedLargestDirectFolders(in root: UInt64, metric: AnalysisLargestFileMetric, matching fileType: AnalysisFileType?)
        async throws -> StoredLargestDirectFolders {
        guard fileType.map({ supportsLargestFolderTypeFilter && classificationRevision.fileTypes.contains($0) }) != false else {
            throw StorageScanFailure.invalidOutput
        }
        return try await readLargestDirectFolders(in: root, metric: metric, fileType: fileType, expanded: true)
    }

    @_spi(ApplicationOwnership)
    public func largestDirectFolders(in root: UInt64, metric: AnalysisLargestFileMetric,
                                     matchingExtension fileExtension: AnalysisFileExtension, expanded: Bool = false)
        async throws -> StoredLargestDirectFolders {
        guard supportsLargestFolderExtensionFilter else { throw StorageScanFailure.invalidOutput }
        return try await readLargestDirectFolders(in: root, metric: metric, fileExtension: fileExtension, expanded: expanded)
    }

    private func readLargestDirectFolders(in root: UInt64, metric: AnalysisLargestFileMetric,
                                          fileType: AnalysisFileType? = nil, fileExtension: AnalysisFileExtension? = nil,
                                          expanded: Bool = false)
        async throws -> StoredLargestDirectFolders {
        guard supportsLargestDirectFolders, root < Int64.max else { throw StorageScanFailure.invalidOutput }
        let startup = isStartupPairForQueries, depth = maximumPathComponentsForQueries
        let limit = expanded ? StoredLargestDirectFolders.expandedLimit : StoredLargestDirectFolders.standardLimit
        @Sendable func decode(_ frames: [[String: Any]]) throws -> StoredLargestDirectFolders {
            try .decode(frames, metric: metric, startup: startup, pathDepth: depth, root: root, fileType: fileType,
                fileExtension: fileExtension, limit: limit)
        }
        let mode: String
        if fileExtension != nil { mode = ScannerWorkerProcess.folderExtensionRankingMode }
        else if fileType != nil { mode = ScannerWorkerProcess.folderTypeRankingMode }
        else { mode = ScannerWorkerProcess.directFolderRankingMode }
        let frames = try await query(mode, parent: root, cursor: expanded ? UInt64(limit) : 0,
            facet: metric.rawValue, filterKey: fileType.map { UInt64($0.rawValue) }, fileExtension: fileExtension,
            onFrames: { frames, _ in _ = try decode(frames) })
        return try decode(frames)
    }
}
