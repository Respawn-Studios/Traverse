import CoreFoundation
import Foundation

public enum AnalysisLargestFileMetric: Int, CaseIterable, Sendable {
    case logical, allocated
    public var title: String { self == .logical ? "Logical file size" : "Allocated data + resource forks" }
    @_spi(ApplicationOwnership) public var byteMetric: AnalysisByteMetric { self == .logical ? .dataLogical : .allForkAllocated }
    var order: StoredAnalysisSortOrder { self == .logical ? .logicalDescending : .allocatedDescending }
}

/// Matches the last filename suffix. It does not classify file contents.
public struct AnalysisFileExtension: Hashable, Sendable {
    public let value: String

    private init(value: String) { self.value = value }

    @_spi(ApplicationOwnership) public static let withoutSupportedSuffix = Self(value: "")
    @_spi(ApplicationOwnership) public var isWithoutSupportedSuffix: Bool { value.isEmpty }
    @_spi(ApplicationOwnership) public var displayName: String { isWithoutSupportedSuffix ? "No supported extension" : "." + value }
    var wireValue: String { isWithoutSupportedSuffix ? "~" : value }

    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = trimmed.hasPrefix(".") ? trimmed.dropFirst().utf8 : trimmed[...].utf8
        guard Self.isSupported(suffix) else { return nil }
        value = String(decoding: suffix.map(Self.lowercase), as: UTF8.self)
    }

    internal func includes(_ name: Data) -> Bool {
        guard let suffix = Self.supportedSuffix(in: name) else { return isWithoutSupportedSuffix }
        return suffix.count == value.utf8.count && zip(suffix, value.utf8).allSatisfy { Self.lowercase($0.0) == $0.1 }
    }

    fileprivate static func supportedSuffix(in name: Data) -> Data.SubSequence? {
        guard let dot = name.lastIndex(of: 46), dot > name.startIndex else { return nil }
        let suffix = name.suffix(from: dot + 1)
        return isSupported(suffix) ? suffix : nil
    }

    private static func isSupported(_ suffix: some Collection<UInt8>) -> Bool {
        (1...16).contains(suffix.count) && suffix.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    private static func lowercase(_ unit: UInt8) -> UInt8 { (65...90).contains(unit) ? unit + 32 : unit }
}

/// A transient search of recorded filename metadata.
@_spi(ApplicationOwnership)
public struct AnalysisFilenameQuery: Equatable, Sendable, CustomReflectable {
    public let value: String

    public init?(_ text: String) {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...128).contains(name.utf8.count), !name.contains("/"),
              name.unicodeScalars.allSatisfy({ $0.properties.generalCategory != .control }) else { return nil }
        value = name
    }

    func includes(_ name: Data) -> Bool {
        guard let text = String(data: name, encoding: .utf8) else { return false }
        return CFStringFind(text as CFString, value as CFString, [.compareCaseInsensitive, .compareNonliteral]).location != kCFNotFound
    }

    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public enum AnalysisFileRankingFilter: Sendable {
    case type(AnalysisFileType), suffix(AnalysisFileExtension), name(AnalysisFilenameQuery), minimumBytes(UInt64)
}

/// Stored metadata, never an URL, access grant or current-file identity proof.
public struct StoredLargestFile: Identifiable, Sendable {
    public let row: StoredAnalysisRow
    public let rawRelativePath: Data
    public let source: UInt64
    let containingFolderID: UInt64?
    public var id: UInt64 { row.id }
    @_spi(ApplicationOwnership)
    public var containingFolder: (id: UInt64, title: String)? {
        guard let containingFolderID else { return nil }
        guard let name = rawRelativePath.split(separator: 47).dropLast().last else {
            return (containingFolderID, sourceTitle)
        }
        return (containingFolderID, String(bytes: name, encoding: .utf8) ?? "Name cannot be displayed as UTF-8")
    }
    @_spi(ApplicationOwnership)
    public var fileExtension: AnalysisFileExtension? {
        let nameStart = rawRelativePath.lastIndex(of: 47).map { $0 + 1 } ?? rawRelativePath.startIndex
        let filename = Data(rawRelativePath[nameStart...])
        guard let suffix = AnalysisFileExtension.supportedSuffix(in: filename) else { return nil }
        return AnalysisFileExtension(String(decoding: suffix, as: UTF8.self))
    }
    @_spi(ApplicationOwnership)
    public func classifiedType(in revision: AnalysisClassificationRevision) -> AnalysisFileType {
        AnalysisFileType.match(row.rawName, revision: revision)
    }
    public var recordedFolder: String {
        let folder = rawRelativePath.split(separator: 47).dropLast().map { Data($0) }
        let path = String(data: folder.reduce(into: Data()) { value, part in
            if !value.isEmpty { value.append(47) }; value.append(part)
        }, encoding: .utf8) ?? "Folder name cannot be displayed as UTF-8"
        return path.isEmpty ? sourceTitle : sourceTitle + " / " + path
    }
    private var sourceTitle: String { source == 1 ? "Data" : source == 2 ? "System" : "Analysis root" }
}

public struct StoredLargestFiles: Sendable {
    @_spi(ApplicationOwnership) public static let standardLimit = 32
    @_spi(ApplicationOwnership) public static let expandedLimit = 128
    public let metric: AnalysisLargestFileMetric
    public let fileType: AnalysisFileType?
    public let fileExtension: AnalysisFileExtension?
    public let files: [StoredLargestFile]
    public let rankableFileNames: UInt64
    public let unknownSizeFileNames: UInt64
    /// Recorded bytes for every measurable name in the requested scope, including names below the ranking limit.
    public let measuredBytes: UInt64?
    public let isStartupPair: Bool

    static func decode(_ frames: [[String: Any]], metric: AnalysisLargestFileMetric, startup: Bool, maximumPathComponents: Int = 64,
                       fileType: AnalysisFileType? = nil, fileExtension: AnalysisFileExtension? = nil,
                       filenameQuery: AnalysisFilenameQuery? = nil, minimumBytes: UInt64? = nil,
                       folder: UInt64 = 0, direct: Bool = false, expanded: Bool = false,
                       sizeBand: AnalysisFileSizeBand? = nil) throws -> Self {
        guard fileType == nil || fileExtension == nil,
              minimumBytes.map({ (1...UInt64(Int64.max)).contains($0) }) != false
        else { throw StorageScanFailure.invalidOutput }
        var endKeys: Set<String> = ["kind", "largest_files_revision", "metric", "count", "rankable", "unknown", "startup"]
        let limit = expanded ? expandedLimit : standardLimit
        if expanded { endKeys.insert("rank_limit") }
        if fileType != nil { endKeys.insert("file_type") }
        if fileExtension != nil { endKeys.insert("file_extension") }
        if filenameQuery != nil { endKeys.insert("filename_filter") }
        if minimumBytes != nil { endKeys.insert("minimum_bytes") }
        if sizeBand != nil { endKeys.insert("size_band") }
        if folder != 0 || direct { endKeys.formUnion(["folder", "folder_source", "folder_path"]) }
        if direct { endKeys.insert("direct_files") }
        if frames.last?["measured_bytes"] != nil { endKeys.insert("measured_bytes") }
        let hasParentLinks = frames.last?["parent_links"] != nil
        if hasParentLinks { endKeys.insert("parent_links") }
        guard [64,128].contains(maximumPathComponents), (1...(limit / 4 + 1)).contains(frames.count), let end = frames.last,
              Set(end.keys) == endKeys, strictInteger(end["file_type"]) == fileType?.rawValue,
              strictInteger(end["size_band"]) == sizeBand?.rawValue,
              !expanded || strictInteger(end["rank_limit"]) == limit,
              (end["file_extension"] as? String) == fileExtension?.wireValue,
              end["kind"] as? String == "largest_end", strictInteger(end["largest_files_revision"]) == 1,
              strictInteger(end["metric"]) == metric.byteMetric.rawValue,
              let flag = end["startup"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(), flag.boolValue == startup,
              let count = strictInteger(end["count"]), (0...limit).contains(count) else { throw StorageScanFailure.invalidOutput }
        if hasParentLinks {
            guard let flag = end["parent_links"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(), flag.boolValue
            else { throw StorageScanFailure.invalidOutput }
        }
        if direct {
            guard hasParentLinks, let flag = end["direct_files"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(), flag.boolValue
            else { throw StorageScanFailure.invalidOutput }
        }
        if filenameQuery != nil {
            guard let flag = end["filename_filter"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(), flag.boolValue
            else { throw StorageScanFailure.invalidOutput }
        }
        if let minimumBytes, try storedNumber(end["minimum_bytes"]) != minimumBytes { throw StorageScanFailure.invalidOutput }
        let scope: (path: Data, source: Int)?
        if folder != 0 || direct {
            guard folder < Int64.max, try storedNumber(end["folder"]) == folder,
                  let source = strictInteger(end["folder_source"]), startup ? (1...2).contains(source) : source == 0 else {
                throw StorageScanFailure.invalidOutput
            }
            let sourceRoot = (startup || direct) && folder == UInt64(source)
            let path = try rawPath(end["folder_path"], depth: maximumPathComponents, allowsEmpty: sourceRoot)
            guard path.isEmpty == sourceRoot, !startup || sourceRoot || folder > 2 else { throw StorageScanFailure.invalidOutput }
            scope = (path, source)
        } else { scope = nil }
        let known = try storedNumber(end["rankable"]), unknown = try storedNumber(end["unknown"])
        let (total, overflow) = known.addingReportingOverflow(unknown)
        guard !overflow, total < Int64.max, sizeBand == nil || unknown == 0,
              UInt64(count) == min(UInt64(limit), known) else { throw StorageScanFailure.invalidOutput }
        var files: [StoredLargestFile] = [], ids = Set<UInt64>(), locations = Set<Data>()
        var knownParents: [UInt64: Data] = [:], knownFolderLocations: [Data: UInt64] = [:]
        var rowKeys: Set<String> = ["id", "name", "payload", "source", "path"]
        if hasParentLinks { rowKeys.insert("parent") }
        for frame in frames.dropLast() {
            guard Set(frame.keys) == ["kind", "rows"], frame["kind"] as? String == "largest_rows",
                  let rows = frame["rows"] as? [[String: Any]], (1...4).contains(rows.count), files.count + rows.count <= count else {
                throw StorageScanFailure.invalidOutput
            }
            for encoded in rows {
                guard Set(encoded.keys) == rowKeys else { throw StorageScanFailure.invalidOutput }
                let id = try storedNumber(encoded["id"]), name = try storedBlob(encoded["name"])
                guard id > (startup ? 2 : 0), id > folder, id < Int64.max, ids.insert(id).inserted, StoredAnalysisPage.validName(name),
                      fileType.map({ AnalysisFileType.match(name, revision: .v4) == $0 }) ?? true,
                      fileExtension.map({ $0.includes(name) }) ?? true,
                      filenameQuery.map({ $0.includes(name) }) ?? true,
                      let source = strictInteger(encoded["source"]), startup ? (1...2).contains(source) : source == 0 else {
                    throw StorageScanFailure.invalidOutput
                }
                let path = try rawPath(encoded["path"], depth: maximumPathComponents)
                guard path.split(separator: 47).last?.elementsEqual(name) == true else { throw StorageScanFailure.invalidOutput }
                if let scope {
                    guard source == scope.source, scope.path.isEmpty || path.count > scope.path.count + 1
                        && path.starts(with: scope.path) && path[scope.path.count] == 47 else { throw StorageScanFailure.invalidOutput }
                }
                var location = Data([UInt8(source)]); location.append(path)
                guard locations.insert(location).inserted else { throw StorageScanFailure.invalidOutput }
                var containingFolderID: UInt64?
                if hasParentLinks {
                    let parent = try storedNumber(encoded["parent"])
                    let parentPath = path.lastIndex(of: 47).map { Data(path.prefix(upTo: $0)) } ?? Data()
                    guard parent < id, !direct || parent == folder,
                          parentPath.isEmpty ? parent == UInt64(source) : parent > (startup ? 2 : 0),
                          scope.map({ parent >= folder && (parent == folder) == (parentPath == $0.path) }) ?? true else {
                        throw StorageScanFailure.invalidOutput
                    }
                    var parentLocation = Data([UInt8(source)]); parentLocation.append(parentPath)
                    guard knownParents[parent].map({ $0 == parentLocation }) ?? true,
                          knownFolderLocations[parentLocation].map({ $0 == parent }) ?? true else {
                        throw StorageScanFailure.invalidOutput
                    }
                    knownParents[parent] = parentLocation; knownFolderLocations[parentLocation] = parent
                    containingFolderID = parent
                }
                let value = try StoredAnalysisValue(kind: 0, payload: storedBlob(encoded["payload"], length: 52))
                let size = value.bytes[metric.byteMetric]
                guard let amount = size.knownBytes, minimumBytes.map({ amount >= $0 }) != false,
                      sizeBand.map({ $0.range.contains(amount) }) != false,
                      !size.overflowed, size.notReturnedCount == 0, size.failedCount == 0 else {
                    throw StorageScanFailure.invalidOutput
                }
                let row = StoredAnalysisRow(id: id, rawName: name, kind: .regularFile, value: value)
                if let previous = files.last {
                    guard metric.order.precedes(metric.order.key(previous.row), metric.order.key(row)) else { throw StorageScanFailure.invalidOutput }
                }
                files.append(.init(row: row, rawRelativePath: path, source: UInt64(source), containingFolderID: containingFolderID))
            }
        }
        guard files.count == count else { throw StorageScanFailure.invalidOutput }
        let measured: UInt64?
        if let field = end["measured_bytes"] {
            var visibleBytes: UInt64? = 0
            for file in files {
                guard let bytes = file.row.value.bytes[metric.byteMetric].knownBytes else { throw StorageScanFailure.invalidOutput }
                visibleBytes = visibleBytes.flatMap { total in
                    let (next, overflow) = total.addingReportingOverflow(bytes)
                    return overflow ? nil : next
                }
            }
            if field is NSNull {
                guard visibleBytes == nil || known > UInt64(count) else { throw StorageScanFailure.invalidOutput }
                measured = nil
            } else {
                let total = try storedNumber(field)
                guard let visibleBytes, total >= visibleBytes, known != UInt64(count) || total == visibleBytes else {
                    throw StorageScanFailure.invalidOutput
                }
                measured = total
            }
        } else { measured = nil }
        return .init(metric: metric, fileType: fileType, fileExtension: fileExtension, files: files, rankableFileNames: known,
            unknownSizeFileNames: unknown, measuredBytes: measured, isStartupPair: startup)
    }

    static func rawPath(_ field: Any?, depth: Int, allowsEmpty: Bool = false) throws -> Data {
        guard let text = field as? String, text.utf8.count <= 10_924, let path = Data(base64Encoded: text),
              path.base64EncodedString() == text, path.count <= 8_192 else { throw StorageScanFailure.invalidOutput }
        if path.isEmpty && allowsEmpty { return path }
        let components = path.split(separator: 47, omittingEmptySubsequences: false)
        guard !path.isEmpty, components.count <= depth,
              components.allSatisfy({ StoredAnalysisPage.validName(Data($0)) }) else { throw StorageScanFailure.invalidOutput }
        return path
    }
}

extension StorageAnalysisResult {
    public var supportsLargestFiles: Bool { largestFilesRevision == 1 }
    @_spi(ApplicationOwnership)
    public var supportsLargestFilesByName: Bool { supportsLargestFilesByExtension }
    @_spi(ApplicationOwnership)
    public var supportsLargestFilesByMinimumSize: Bool { supportsLargestFilesByExtension }
    public func largestFiles(metric: AnalysisLargestFileMetric = .logical) async throws -> StoredLargestFiles {
        try await largestFiles(metric: metric, fileType: nil)
    }
    public func largestFiles(metric: AnalysisLargestFileMetric, fileType: AnalysisFileType?) async throws -> StoredLargestFiles {
        try await largestFiles(in: 0, metric: metric, fileType: fileType)
    }
    public func largestFiles(in folder: UInt64, metric: AnalysisLargestFileMetric, fileType: AnalysisFileType?) async throws -> StoredLargestFiles {
        try await queryLargestFiles(in: folder, metric: metric, fileType: fileType, fileExtension: nil)
    }
    public func largestFiles(in folder: UInt64, metric: AnalysisLargestFileMetric, fileExtension: AnalysisFileExtension) async throws -> StoredLargestFiles {
        guard supportsLargestFilesByExtension else { throw StorageScanFailure.invalidOutput }
        return try await queryLargestFiles(in: folder, metric: metric, fileType: nil, fileExtension: fileExtension)
    }
    @_spi(ApplicationOwnership)
    public func largestFiles(in folder: UInt64, metric: AnalysisLargestFileMetric,
                             matching filenameQuery: AnalysisFilenameQuery) async throws -> StoredLargestFiles {
        guard supportsLargestFilesByName else { throw StorageScanFailure.invalidOutput }
        return try await queryLargestFiles(in: folder, metric: metric, fileType: nil, fileExtension: nil, filenameQuery: filenameQuery)
    }
    @_spi(ApplicationOwnership)
    public func largestFiles(in folder: UInt64, metric: AnalysisLargestFileMetric, minimumBytes: UInt64) async throws -> StoredLargestFiles {
        guard supportsLargestFilesByMinimumSize else { throw StorageScanFailure.invalidOutput }
        return try await queryLargestFiles(in: folder, metric: metric, fileType: nil, fileExtension: nil, minimumBytes: minimumBytes)
    }
    @_spi(ApplicationOwnership)
    public func largestFiles(in folder: UInt64, metric: AnalysisLargestFileMetric, filter: AnalysisFileRankingFilter,
                             minimumBytes: UInt64, direct: Bool, expanded: Bool) async throws -> StoredLargestFiles {
        guard supportsLargestFilesByMinimumSize, !expanded || supportsExpandedLargestFiles else { throw StorageScanFailure.invalidOutput }
        return try await filteredLargestFiles(in: folder, metric: metric, filter: filter, direct: direct, expanded: expanded,
            additionalMinimum: minimumBytes)
    }
    @_spi(ApplicationOwnership)
    public func largestFiles(in folder: UInt64, metric: AnalysisLargestFileMetric, matching name: AnalysisFilenameQuery,
                             classifiedBy filter: AnalysisFileRankingFilter, minimumBytes: UInt64?, direct: Bool,
                             expanded: Bool) async throws -> StoredLargestFiles {
        guard supportsCombinedLargestFilters, !direct || supportsLargestDirectFolders,
              !expanded || supportsExpandedLargestFiles else { throw StorageScanFailure.invalidOutput }
        return try await filteredLargestFiles(in: folder, metric: metric, filter: filter, direct: direct, expanded: expanded,
            additionalMinimum: minimumBytes, additionalName: name)
    }
    @_spi(ApplicationOwnership)
    public func largestDirectFiles(in folder: UInt64, metric: AnalysisLargestFileMetric,
                                   filter: AnalysisFileRankingFilter?) async throws -> StoredLargestFiles {
        try await filteredLargestFiles(in: folder, metric: metric, filter: filter, direct: true, expanded: false)
    }
    @_spi(ApplicationOwnership)
    public func expandedLargestFiles(in folder: UInt64, metric: AnalysisLargestFileMetric,
                                    filter: AnalysisFileRankingFilter?, direct: Bool) async throws -> StoredLargestFiles {
        guard supportsExpandedLargestFiles else { throw StorageScanFailure.invalidOutput }
        return try await filteredLargestFiles(in: folder, metric: metric, filter: filter, direct: direct, expanded: true)
    }
    @_spi(ApplicationOwnership)
    public func largestFiles(in folder: UInt64, metric: AnalysisLargestFileMetric, inSizeBand band: AnalysisFileSizeBand,
                             fileType: AnalysisFileType?, fileExtension: AnalysisFileExtension?, matching name: AnalysisFilenameQuery?,
                             minimumBytes: UInt64?, direct: Bool, expanded: Bool) async throws -> StoredLargestFiles {
        guard supportsFolderFileTypes, fileType == nil || fileExtension == nil,
              !direct || supportsLargestDirectFolders, !expanded || supportsExpandedLargestFiles else {
            throw StorageScanFailure.invalidOutput
        }
        return try await queryLargestFiles(in: folder, metric: metric, fileType: fileType, fileExtension: fileExtension,
            filenameQuery: name, minimumBytes: minimumBytes, direct: direct, expanded: expanded, sizeBand: band)
    }
    private func filteredLargestFiles(in folder: UInt64, metric: AnalysisLargestFileMetric, filter: AnalysisFileRankingFilter?,
                                      direct: Bool, expanded: Bool, additionalMinimum: UInt64? = nil,
                                      additionalName: AnalysisFilenameQuery? = nil) async throws -> StoredLargestFiles {
        guard !direct || supportsLargestDirectFolders else { throw StorageScanFailure.invalidOutput }
        let type = if case .type(let type) = filter { type } else { nil as AnalysisFileType? }
        let suffix = if case .suffix(let suffix) = filter { suffix } else { nil as AnalysisFileExtension? }
        let name = if case .name(let name) = filter { name } else { nil as AnalysisFilenameQuery? }
        let minimum = if case .minimumBytes(let minimum) = filter { minimum } else { nil as UInt64? }
        guard minimum == nil || additionalMinimum == nil,
              additionalName == nil || type != nil || suffix != nil else { throw StorageScanFailure.invalidOutput }
        return try await queryLargestFiles(in: folder, metric: metric, fileType: type, fileExtension: suffix,
            filenameQuery: name ?? additionalName,
            minimumBytes: minimum ?? additionalMinimum, direct: direct, expanded: expanded)
    }
    private func queryLargestFiles(in folder: UInt64, metric: AnalysisLargestFileMetric, fileType: AnalysisFileType?,
                                   fileExtension: AnalysisFileExtension?,
                                   filenameQuery: AnalysisFilenameQuery? = nil, minimumBytes: UInt64? = nil, direct: Bool = false,
                                   expanded: Bool = false, sizeBand: AnalysisFileSizeBand? = nil) async throws -> StoredLargestFiles {
        guard supportsLargestFiles, folder == 0 || supportsFolderLargestFiles && folder < Int64.max,
              fileType == nil || classificationRevision == .v4 else {
            throw StorageScanFailure.invalidOutput
        }
        let startup = isStartupPairForQueries
        let depth = maximumPathComponentsForQueries
        @Sendable func decode(_ frames: [[String: Any]]) throws -> StoredLargestFiles {
            try .decode(frames, metric: metric, startup: startup, maximumPathComponents: depth,
                fileType: fileType, fileExtension: fileExtension, filenameQuery: filenameQuery, minimumBytes: minimumBytes,
                folder: folder, direct: direct, expanded: expanded, sizeBand: sizeBand)
        }
        let hasMetadataFilter = fileType != nil || fileExtension != nil || filenameQuery != nil
        let sizeOnly = minimumBytes != nil && !hasMetadataFilter
        let mode = if filenameQuery != nil, fileType != nil || fileExtension != nil {
            direct ? ScannerWorkerProcess.directCombinedFilenameQueryMode : ScannerWorkerProcess.combinedFilenameQueryMode
        } else if filenameQuery != nil {
            direct ? ScannerWorkerProcess.directFilenameQueryMode : ScannerWorkerProcess.filenameQueryMode
        } else if sizeOnly {
            direct ? ScannerWorkerProcess.directMinimumSizeRankingMode : ScannerWorkerProcess.minimumSizeRankingMode
        } else { direct ? ScannerWorkerProcess.directRankingMode : "largest-files" }
        let frames = try await query(mode, parent: folder, cursor: expanded ? UInt64(StoredLargestFiles.expandedLimit) : 0,
            facet: metric.rawValue, filterKey: sizeOnly ? minimumBytes : fileType.map { UInt64($0.rawValue) },
            fileExtension: fileExtension, filenameQuery: filenameQuery, rankMinimum: hasMetadataFilter ? minimumBytes : nil,
            rankSizeBand: sizeBand,
            onFrames: { frames, _ in _ = try decode(frames) })
        return try decode(frames)
    }
}
