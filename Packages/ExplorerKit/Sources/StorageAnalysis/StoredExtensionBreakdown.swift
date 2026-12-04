import CoreFoundation
import Foundation

private func matchesBreakdownScope(_ frame: [String: Any], directFilesOnly: Bool) -> Bool {
    guard directFilesOnly else { return frame["direct_files"] == nil }
    guard let direct = frame["direct_files"] as? NSNumber, CFGetTypeID(direct) == CFBooleanGetTypeID() else { return false }
    return direct.boolValue
}

/// A bounded accounting of recorded file names. The report has no path or
/// access authority, and allocated bytes may share underlying blocks.
@_spi(ApplicationOwnership)
public enum StoredExtensionBreakdown: Sendable {
    case exact(Report)
    case distinctLimit

    public struct Totals: Equatable, Sendable {
        public let names: UInt64
        public let unknown: UInt64
        public let knownBytes: UInt64

        fileprivate init(_ raw: Any?) throws {
            guard let fields = raw as? [String: Any], Set(fields.keys) == ["names", "unknown", "bytes"] else {
                throw StorageScanFailure.invalidOutput
            }
            names = try storedNumber(fields["names"])
            unknown = try storedNumber(fields["unknown"])
            knownBytes = try storedNumber(fields["bytes"])
            guard names < Int64.max, unknown <= names, names != unknown || knownBytes == 0 else {
                throw StorageScanFailure.invalidOutput
            }
        }

        fileprivate init(names: UInt64, unknown: UInt64, knownBytes: UInt64) {
            self.names = names
            self.unknown = unknown
            self.knownBytes = knownBytes
        }

        fileprivate func adding(_ other: Self) throws -> Self {
            let (names, namesOverflow) = names.addingReportingOverflow(other.names)
            let (unknown, unknownOverflow) = unknown.addingReportingOverflow(other.unknown)
            let (bytes, bytesOverflow) = knownBytes.addingReportingOverflow(other.knownBytes)
            guard !namesOverflow, !unknownOverflow, !bytesOverflow else { throw StorageScanFailure.invalidOutput }
            return Self(names: names, unknown: unknown, knownBytes: bytes)
        }
    }

    public struct Row: Identifiable, Sendable {
        public let fileExtension: AnalysisFileExtension
        public let totals: Totals
        public var id: AnalysisFileExtension { fileExtension }
    }

    public struct Report: Sendable {
        public let rows: [Row]
        public let withoutExtension: Totals
        public let remainingExtensions: Totals
        public let total: Totals
    }

    static func decode(_ frames: [[String: Any]], folder: UInt64, metric: AnalysisLargestFileMetric, directFilesOnly: Bool = false) throws -> Self {
        var base: Set<String> = ["kind", "revision", "folder", "metric", "distinct_limit_reached"]
        if directFilesOnly { base.insert("direct_files") }
        guard frames.count == 1, let frame = frames.first, frame["kind"] as? String == "extension-breakdown",
              strictInteger(frame["revision"]) == 1, strictInteger(frame["metric"]) == metric.byteMetric.rawValue,
              try storedNumber(frame["folder"]) == folder, let limited = frame["distinct_limit_reached"] as? NSNumber,
              CFGetTypeID(limited) == CFBooleanGetTypeID(), matchesBreakdownScope(frame, directFilesOnly: directFilesOnly)
        else { throw StorageScanFailure.invalidOutput }
        let keys = Set(frame.keys)
        if limited.boolValue {
            guard keys == base else { throw StorageScanFailure.invalidOutput }
            return .distinctLimit
        }
        guard keys == base.union(["rows", "without_extension", "remainder", "total"]),
              let rawRows = frame["rows"] as? [[String: Any]], rawRows.count <= 16 else { throw StorageScanFailure.invalidOutput }
        var rows = [Row](), observed = Set<AnalysisFileExtension>()
        let withoutExtension = try Totals(frame["without_extension"])
        let remainder = try Totals(frame["remainder"])
        let total = try Totals(frame["total"])
        var combined = try withoutExtension.adding(remainder)
        for raw in rawRows {
            guard Set(raw.keys) == ["suffix", "totals"], let suffix = raw["suffix"] as? String,
                  let fileExtension = AnalysisFileExtension(suffix), fileExtension.value == suffix,
                  observed.insert(fileExtension).inserted else { throw StorageScanFailure.invalidOutput }
            let totals = try Totals(raw["totals"])
            guard totals.names > totals.unknown else { throw StorageScanFailure.invalidOutput }
            if let previous = rows.last {
                guard previous.totals.knownBytes > totals.knownBytes
                        || previous.totals.knownBytes == totals.knownBytes && previous.fileExtension.value < suffix
                else { throw StorageScanFailure.invalidOutput }
            }
            combined = try combined.adding(totals)
            rows.append(.init(fileExtension: fileExtension, totals: totals))
        }
        guard combined == total else { throw StorageScanFailure.invalidOutput }
        return .exact(.init(rows: rows, withoutExtension: withoutExtension, remainingExtensions: remainder, total: total))
    }
}

/// An exact partition of regular-file names in one recorded folder or branch.
@_spi(ApplicationOwnership)
public struct StoredFolderFileTypes: Sendable {
    public struct Row: Identifiable, Sendable {
        public let type: AnalysisFileType
        public let totals: StoredExtensionBreakdown.Totals
        public var id: AnalysisFileType { type }
    }
    public let rows: [Row]
    public let total: StoredExtensionBreakdown.Totals

    static func decode(_ frames: [[String: Any]], folder: UInt64, metric: AnalysisLargestFileMetric, directFilesOnly: Bool = false) throws -> Self {
        var keys: Set<String> = ["kind", "revision", "classification_revision", "folder", "metric", "rows", "total"]
        if directFilesOnly { keys.insert("direct_files") }
        let supportedTypes = AnalysisClassificationRevision.v4.fileTypes
        guard frames.count == 1, let frame = frames.first, Set(frame.keys) == keys,
              frame["kind"] as? String == "folder-file-types", strictInteger(frame["revision"]) == 1,
              strictInteger(frame["classification_revision"]) == AnalysisClassificationRevision.v4.rawValue,
              strictInteger(frame["metric"]) == metric.byteMetric.rawValue, try storedNumber(frame["folder"]) == folder,
              matchesBreakdownScope(frame, directFilesOnly: directFilesOnly),
              let rawRows = frame["rows"] as? [[String: Any]], rawRows.count <= supportedTypes.count
        else { throw StorageScanFailure.invalidOutput }
        let total = try StoredExtensionBreakdown.Totals(frame["total"])
        var rows = [Row](), observed = Set<AnalysisFileType>()
        var combined = StoredExtensionBreakdown.Totals(names: 0, unknown: 0, knownBytes: 0)
        for raw in rawRows {
            guard Set(raw.keys) == ["type", "totals"], let key = strictInteger(raw["type"]),
                  let type = AnalysisFileType(rawValue: key), supportedTypes.contains(type), observed.insert(type).inserted
            else { throw StorageScanFailure.invalidOutput }
            let totals = try StoredExtensionBreakdown.Totals(raw["totals"])
            guard totals.names > 0 else { throw StorageScanFailure.invalidOutput }
            if let previous = rows.last {
                guard previous.totals.knownBytes > totals.knownBytes
                    || previous.totals.knownBytes == totals.knownBytes && previous.type.rawValue < key
                else { throw StorageScanFailure.invalidOutput }
            }
            combined = try combined.adding(totals)
            rows.append(.init(type: type, totals: totals))
        }
        guard combined == total else { throw StorageScanFailure.invalidOutput }
        return .init(rows: rows, total: total)
    }
}

@_spi(ApplicationOwnership)
public enum AnalysisFileSizeBand: Int, CaseIterable, Sendable {
    case empty, belowOneMiB, belowHundredMiB, belowOneGiB, atLeastOneGiB

    public var title: String {
        switch self {
        case .empty: "0 bytes"
        case .belowOneMiB: "1 byte to under 1 MiB"
        case .belowHundredMiB: "1 MiB to under 100 MiB"
        case .belowOneGiB: "100 MiB to under 1 GiB"
        case .atLeastOneGiB: "1 GiB or more"
        }
    }

    var range: ClosedRange<UInt64> {
        switch self {
        case .empty: 0...0
        case .belowOneMiB: 1...((1 << 20) - 1)
        case .belowHundredMiB: (1 << 20)...((100 << 20) - 1)
        case .belowOneGiB: (100 << 20)...((1 << 30) - 1)
        case .atLeastOneGiB: (1 << 30)...UInt64.max
        }
    }
}

/// Groups the recorded byte metric without re-enumerating the source.
@_spi(ApplicationOwnership)
public struct StoredSizeBreakdown: Sendable {
    public struct Row: Sendable {
        public let band: AnalysisFileSizeBand
        public let totals: StoredExtensionBreakdown.Totals
    }
    public let rows: [Row]
    public let unmeasured: StoredExtensionBreakdown.Totals
    public let total: StoredExtensionBreakdown.Totals
    public let usesFilters: Bool

    static func decode(_ frames: [[String: Any]], folder: UInt64, metric: AnalysisLargestFileMetric, directFilesOnly: Bool,
                       fileType: AnalysisFileType? = nil, fileExtension: AnalysisFileExtension? = nil,
                       filename: AnalysisFilenameQuery? = nil, minimumBytes: UInt64? = nil) throws -> Self {
        var keys: Set<String> = ["kind", "revision", "folder", "metric", "rows", "unmeasured", "total"]
        if directFilesOnly { keys.insert("direct_files") }
        if fileType != nil { keys.insert("file_type") }
        if fileExtension != nil { keys.insert("file_extension") }
        if filename != nil { keys.insert("filename_filter") }
        if minimumBytes != nil { keys.insert("minimum_bytes") }
        guard frames.count == 1, let frame = frames.first, Set(frame.keys) == keys, frame["kind"] as? String == "size-breakdown",
              strictInteger(frame["revision"]) == 1, strictInteger(frame["metric"]) == metric.byteMetric.rawValue,
              strictInteger(frame["file_type"]) == fileType?.rawValue, frame["file_extension"] as? String == fileExtension?.wireValue,
              try storedNumber(frame["folder"]) == folder, matchesBreakdownScope(frame, directFilesOnly: directFilesOnly),
              let rawRows = frame["rows"] as? [[String: Any]], rawRows.count <= AnalysisFileSizeBand.allCases.count
        else { throw StorageScanFailure.invalidOutput }
        if filename != nil {
            guard let flag = frame["filename_filter"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(), flag.boolValue
            else { throw StorageScanFailure.invalidOutput }
        }
        if let minimumBytes, try storedNumber(frame["minimum_bytes"]) != minimumBytes { throw StorageScanFailure.invalidOutput }
        let total = try StoredExtensionBreakdown.Totals(frame["total"])
        let unmeasured = try StoredExtensionBreakdown.Totals(frame["unmeasured"])
        guard unmeasured.names == unmeasured.unknown else { throw StorageScanFailure.invalidOutput }
        var rows: [Row] = [], combined = unmeasured
        for raw in rawRows {
            guard Set(raw.keys) == ["band", "totals"], let index = strictInteger(raw["band"]),
                  let band = AnalysisFileSizeBand(rawValue: index), rows.last.map({ $0.band.rawValue < index }) != false
            else { throw StorageScanFailure.invalidOutput }
            let totals = try StoredExtensionBreakdown.Totals(raw["totals"])
            guard totals.names > 0, totals.unknown == 0 else { throw StorageScanFailure.invalidOutput }
            let range = band.range
            let floor = max(range.lowerBound, minimumBytes ?? 0)
            let minimum = totals.names.multipliedReportingOverflow(by: floor)
            let maximum = totals.names.multipliedReportingOverflow(by: range.upperBound)
            guard floor <= range.upperBound, !minimum.overflow, totals.knownBytes >= minimum.partialValue,
                  maximum.overflow || totals.knownBytes <= maximum.partialValue else { throw StorageScanFailure.invalidOutput }
            combined = try combined.adding(totals)
            rows.append(.init(band: band, totals: totals))
        }
        guard combined == total else { throw StorageScanFailure.invalidOutput }
        return .init(rows: rows, unmeasured: unmeasured, total: total,
                     usesFilters: fileType != nil || fileExtension != nil || filename != nil || minimumBytes != nil)
    }
}

@_spi(ApplicationOwnership)
extension StorageAnalysisResult {
    public var supportsFolderFileTypes: Bool { supportsExtensionBreakdown && classificationRevision == .v4 }

    public func sizeBreakdown(in folder: UInt64, metric: AnalysisLargestFileMetric, directFilesOnly: Bool = false,
                              fileType: AnalysisFileType? = nil, fileExtension: AnalysisFileExtension? = nil,
                              matching name: AnalysisFilenameQuery? = nil, minimumBytes: UInt64? = nil) async throws -> StoredSizeBreakdown {
        guard supportsFolderFileTypes, !directFilesOnly || supportsLargestDirectFolders,
              fileType == nil || fileExtension == nil, name == nil || supportsLargestFilesByName,
              folder == 0 || supportsFolderLargestFiles && folder < Int64.max else { throw StorageScanFailure.invalidOutput }
        @Sendable func decode(_ frames: [[String: Any]]) throws -> StoredSizeBreakdown {
            try .decode(frames, folder: folder, metric: metric, directFilesOnly: directFilesOnly,
                        fileType: fileType, fileExtension: fileExtension, filename: name, minimumBytes: minimumBytes)
        }
        let mode = if name != nil {
            directFilesOnly ? ScannerWorkerProcess.namedDirectSizeBreakdownMode : ScannerWorkerProcess.namedSizeBreakdownMode
        } else {
            directFilesOnly ? ScannerWorkerProcess.directSizeBreakdownMode : ScannerWorkerProcess.sizeBreakdownMode
        }
        let frames = try await query(mode, parent: folder, facet: metric.rawValue,
                                    filterKey: fileType.map { UInt64($0.rawValue) }, fileExtension: fileExtension, filenameQuery: name,
                                    rankMinimum: minimumBytes,
                                    onFrames: { frames, _ in _ = try decode(frames) })
        return try decode(frames)
    }

    public func folderFileTypes(in folder: UInt64, metric: AnalysisLargestFileMetric, directFilesOnly: Bool = false) async throws -> StoredFolderFileTypes {
        guard supportsFolderFileTypes, !directFilesOnly || supportsLargestDirectFolders,
              folder == 0 || supportsFolderLargestFiles && folder < Int64.max else {
            throw StorageScanFailure.invalidOutput
        }
        @Sendable func decode(_ frames: [[String: Any]]) throws -> StoredFolderFileTypes {
            try .decode(frames, folder: folder, metric: metric, directFilesOnly: directFilesOnly)
        }
        let mode = directFilesOnly ? "folder-file-types-direct-v1" : "folder-file-types-v1"
        let frames = try await query(mode, parent: folder, facet: metric.rawValue,
                                    onFrames: { frames, _ in _ = try decode(frames) })
        return try decode(frames)
    }

    public func extensionBreakdown(in folder: UInt64, metric: AnalysisLargestFileMetric, directFilesOnly: Bool = false) async throws -> StoredExtensionBreakdown {
        guard supportsExtensionBreakdown, !directFilesOnly || supportsLargestDirectFolders,
              folder == 0 || supportsFolderLargestFiles && folder < Int64.max else {
            throw StorageScanFailure.invalidOutput
        }
        @Sendable func decode(_ frames: [[String: Any]]) throws -> StoredExtensionBreakdown {
            try .decode(frames, folder: folder, metric: metric, directFilesOnly: directFilesOnly)
        }
        let mode = directFilesOnly ? "extension-breakdown-direct-v1" : "extension-breakdown-v1"
        let frames = try await query(mode, parent: folder, facet: metric.rawValue,
                                     onFrames: { frames, _ in _ = try decode(frames) })
        return try decode(frames)
    }
}
