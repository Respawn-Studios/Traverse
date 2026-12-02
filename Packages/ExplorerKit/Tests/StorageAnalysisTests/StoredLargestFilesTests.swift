import Foundation
import Testing
@_spi(ApplicationOwnership) @testable import StorageAnalysis

@Suite struct StoredLargestFilesTests {
    private func row(_ id: UInt64, _ name: Data, _ size: UInt64?, path: Data? = nil, source: Int = 0) -> [String: Any] {
        var payload = Data(repeating: 0, count: 52)
        if let size {
            for m in 0..<4 { payload[m * 13] = 1; for b in 0..<8 { payload[m * 13 + b + 1] = UInt8((size >> ((7 - b) * 8)) & 255) } }
        }
        return ["id": String(id), "name": name.base64EncodedString(), "payload": payload.base64EncodedString(),
            "path": (path ?? name).base64EncodedString(), "source": source]
    }
    private func end(_ count: Int, known: UInt64? = nil, unknown: UInt64 = 0,
                     metric: AnalysisLargestFileMetric = .logical, startup: Bool = false) -> [String: Any] {
        ["kind": "largest_end", "largest_files_revision": 1, "metric": metric.byteMetric.rawValue, "count": count,
            "rankable": String(known ?? UInt64(count)), "unknown": String(unknown), "startup": startup]
    }
    private func decode(_ rows: [[String: Any]], _ last: [String: Any],
                        metric: AnalysisLargestFileMetric = .logical, startup: Bool = false,
                        fileType: AnalysisFileType? = nil, fileExtension: AnalysisFileExtension? = nil,
                        filenameQuery: AnalysisFilenameQuery? = nil, minimumBytes: UInt64? = nil,
                        folder: UInt64 = 0, expanded: Bool = false) throws -> StoredLargestFiles {
        let chunks: [[String: Any]] = stride(from: 0, to: rows.count, by: 4).map { ["kind": "largest_rows", "rows": Array(rows[$0..<min($0 + 4, rows.count)])] }
        return try .decode(chunks + [last], metric: metric, startup: startup,
            fileType: fileType, fileExtension: fileExtension, filenameQuery: filenameQuery, minimumBytes: minimumBytes,
            folder: folder, expanded: expanded)
    }
    @Test func unsignedTiesZeroRawNamesAndIndependentUnknownCount() throws {
        let rows = [row(8, Data([65]), .max, path: Data("First/A".utf8)),
            row(9, Data([65]), .max, path: Data("Other/A".utf8)), row(3, Data([255]), 0)]
        let result = try decode(rows, end(3, unknown: 4))
        #expect(result.files.map(\.id) == [8, 9, 3]); #expect(result.unknownSizeFileNames == 4)
        #expect(result.files[2].rawRelativePath == Data([255])); #expect(result.files[2].recordedFolder == "Analysis root")
        #expect(throws: StorageScanFailure.self) { try decode(Array(rows.reversed()), end(3)) }
        #expect(throws: StorageScanFailure.self) { try decode([rows[0], rows[0]], end(2)) }
        #expect(throws: StorageScanFailure.self) { try decode([row(1, Data([65]), 1), row(2, Data([65]), 1)], end(2)) }
        #expect(throws: StorageScanFailure.self) { try decode([row(1, Data([97]), nil)], end(1)) }
    }
    @Test func exactLimitKnownRemainderAndTruncationRefusal() throws {
        let rows = (1...32).map { row(UInt64($0), Data(String(format: "file-%03d", $0).utf8), 1) }
        #expect(try decode(rows, end(32, known: 99)).files.count == 32)
        #expect(throws: StorageScanFailure.self) { try decode(Array(rows.dropLast()), end(31, known: 99)) }
        #expect(throws: StorageScanFailure.self) { try decode(rows + [row(33, Data("z".utf8), 0)], end(33)) }
        #expect(throws: StorageScanFailure.self) { try decode([], end(0, known: .max, unknown: 1)) }
        #expect(try decode([], end(0, unknown: 5)).files.isEmpty)
    }
    @Test func expandedLimitRequiresExactCountAndEcho() throws {
        let rows = (1...129).map { row(UInt64($0), Data(String(format: "file-%03d", $0).utf8), 1) }
        var last = end(128, known: 191, unknown: 2)
        last["rank_limit"] = 128
        last["measured_bytes"] = "191"
        let expected = Array(rows.prefix(128))
        let decoded = try decode(expected, last, expanded: true)
        #expect(decoded.files.map(\.id) == Array(1...128).map(UInt64.init))
        #expect(decoded.rankableFileNames == 191 && decoded.unknownSizeFileNames == 2 && decoded.measuredBytes == 191)
        #expect(throws: StorageScanFailure.self) { try decode(expected, last) }
        #expect(throws: StorageScanFailure.self) { try decode(Array(expected.dropLast()), last, expanded: true) }
        var excessive = end(129)
        excessive["rank_limit"] = 128
        #expect(throws: StorageScanFailure.self) { try decode(rows, excessive, expanded: true) }
        for wrong: Any in ["128", 32, true] {
            last["rank_limit"] = wrong
            #expect(throws: StorageScanFailure.self) { try decode(expected, last, expanded: true) }
        }
        last.removeValue(forKey: "rank_limit")
        #expect(throws: StorageScanFailure.self) { try decode(expected, last, expanded: true) }
    }
    @Test func aMeasuredTotalCoversTheExactRankingAndAllowsOlderResults() throws {
        let rows = (1...32).map { row(UInt64($0), Data(String(format: "file-%03d", $0).utf8), 1) }
        var limited = end(32, known: 99, unknown: 2)
        limited["measured_bytes"] = "90"
        #expect(try decode(rows, limited).measuredBytes == 90)
        limited["measured_bytes"] = "31"
        #expect(throws: StorageScanFailure.self) { try decode(rows, limited) }

        var exact = end(32)
        exact["measured_bytes"] = "32"
        #expect(try decode(rows, exact).measuredBytes == 32)
        for field in ["33", "032", 32, NSNull()] as [Any] {
            exact["measured_bytes"] = field
            #expect(throws: StorageScanFailure.self) { try decode(rows, exact) }
        }
        #expect(try decode(rows, end(32)).measuredBytes == nil)
        var overflow = end(2)
        overflow["measured_bytes"] = NSNull()
        let overflowing = [row(1, Data("a".utf8), .max), row(2, Data("b".utf8), 1)]
        #expect(try decode(overflowing, overflow).measuredBytes == nil)
        overflow["measured_bytes"] = String(UInt64.max)
        #expect(throws: StorageScanFailure.self) { try decode(overflowing, overflow) }
    }
    @Test func recordedContainingFolderRequiresAnExactParentAndAcceptsEarlierFrames() throws {
        var nested = row(6, Data("large.bin".utf8), 20, path: Data("Archive/Movies/large.bin".utf8))
        let direct = row(8, Data("index.txt".utf8), 10, path: Data("Archive/index.txt".utf8))
        #expect(try decode([nested], end(1)).files.first?.containingFolder == nil)
        var frame = end(2)
        frame["parent_links"] = true
        frame["folder"] = "2"; frame["folder_source"] = 0
        frame["folder_path"] = Data("Archive".utf8).base64EncodedString()
        nested["parent"] = "4"
        var checkedDirect = direct
        checkedDirect["parent"] = "2"
        let result = try decode([nested, checkedDirect], frame, folder: 2)
        #expect(result.files.map { $0.containingFolder?.id } == [4, 2])
        #expect(result.files.map { $0.containingFolder?.title } == ["Movies", "Archive"])
        #expect(throws: StorageScanFailure.self) { try decode([nested, direct], frame, folder: 2) }
        for invalid in ["0", "2", "6", "04"] {
            nested["parent"] = invalid
            #expect(throws: StorageScanFailure.self) { try decode([nested, checkedDirect], frame, folder: 2) }
        }
        var rootFrame = end(1, startup: true)
        rootFrame["parent_links"] = true
        var dataFile = row(3, Data("root.bin".utf8), 5, source: 1)
        dataFile["parent"] = "1"
        #expect(try decode([dataFile], rootFrame, startup: true).files.first?.containingFolder?.title == "Data")
        dataFile["parent"] = "2"
        #expect(throws: StorageScanFailure.self) { try decode([dataFile], rootFrame, startup: true) }
    }
    @Test func filterRequiresExactEchoAndEachReturnedFilenameToMatch() throws {
        let video = row(1, Data([0xff] + Array(".MP4".utf8)), 10)
        let text = row(2, Data("Large.txt".utf8), 20)
        var endFrame = end(1, unknown: 3)
        endFrame["file_type"] = AnalysisFileType.video.rawValue
        let result = try decode([video], endFrame, fileType: .video)
        #expect(result.fileType == .video && result.rankableFileNames == 1 && result.unknownSizeFileNames == 3)
        #expect(throws: StorageScanFailure.self) { try decode([text], endFrame, fileType: .video) }
        #expect(throws: StorageScanFailure.self) { try decode([video], endFrame, fileType: .audio) }
        #expect(throws: StorageScanFailure.self) { try decode([video], endFrame) }
        #expect(throws: StorageScanFailure.self) { try decode([video], end(1), fileType: .video) }
    }
    @Test func filenameSearchChecksUnicodeAndOnlyTheActualName() throws {
        let query = try #require(AnalysisFilenameQuery("  RÉSUMÉ  "))
        let name = Data("My re\u{301}sume\u{301}.txt".utf8)
        let matched = row(6, name, 22, path: Data("Letters/".utf8) + name)
        let other = row(7, Data("Photo.txt".utf8), 42, path: Data("Résumé/Photo.txt".utf8))
        var frame = end(1, unknown: 1)
        frame["filename_filter"] = true
        frame["measured_bytes"] = "22"
        let result = try decode([matched], frame, filenameQuery: query)
        #expect(result.files.map(\.id) == [6] && result.measuredBytes == 22 && result.unknownSizeFileNames == 1)
        #expect(throws: StorageScanFailure.self) { try decode([other], frame, filenameQuery: query) }
        #expect(throws: StorageScanFailure.self) { try decode([matched], frame) }
        #expect(throws: StorageScanFailure.self) { try decode([matched], frame, fileType: .documents, filenameQuery: query) }
        frame["filename_filter"] = 1
        #expect(throws: StorageScanFailure.self) { try decode([matched], frame, filenameQuery: query) }
        for bad in ["", "A/B", "\0", "word\nword", String(repeating: "🧭", count: 33)] {
            #expect(AnalysisFilenameQuery(bad) == nil)
        }
    }
    @Test func minimumSizeRequiresBothTheExactEchoAndInclusiveMeasuredRows() throws {
        let selected = row(4, Data("match".utf8), 132), smaller = row(7, Data("smaller".utf8), 131)
        var last = end(1, unknown: 1)
        last["minimum_bytes"] = "132"
        last["measured_bytes"] = "132"
        let page = try decode([selected], last, minimumBytes: 132)
        #expect(page.files.map(\.id) == [4] && page.measuredBytes == 132 && page.unknownSizeFileNames == 1)
        #expect(throws: StorageScanFailure.self) { try decode([smaller], last, minimumBytes: 132) }
        #expect(throws: StorageScanFailure.self) { try decode([selected], last, minimumBytes: 131) }
        #expect(throws: StorageScanFailure.self) { try decode([selected], last, minimumBytes: 0) }
        #expect(throws: StorageScanFailure.self) { try decode([selected], last) }
        last["minimum_bytes"] = 132
        #expect(throws: StorageScanFailure.self) { try decode([selected], last, minimumBytes: 132) }
    }
    @Test func sourcePathMetricAndRealJSONTypesAreBound() throws {
        let rows = [row(4, Data("file".utf8), 9, path: Data("Folder/file".utf8), source: 1)]
        let frames: [[String: Any]] = [["kind": "largest_rows", "rows": rows], end(1, metric: .allocated, startup: true)]
        let json = try JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: frames)) as! [[String: Any]]
        let result = try StoredLargestFiles.decode(json, metric: .allocated, startup: true)
        #expect(result.files[0].recordedFolder == "Data / Folder")
        #expect(try decode([row(4, Data("file".utf8), 9, path: Data("Folder/file".utf8), source: 2)],
            end(1, startup: true), startup: true).files[0].recordedFolder == "System / Folder")
        #expect(throws: StorageScanFailure.self) { try StoredLargestFiles.decode(json, metric: .logical, startup: true) }
        #expect(throws: StorageScanFailure.self) { try StoredLargestFiles.decode(json, metric: .allocated, startup: false) }
        for path in ["/file", "Folder/../file", "Folder//file", "Folder/other", "./file", "file/"] {
            #expect(throws: StorageScanFailure.self) { try decode([row(4, Data("file".utf8), 1, path: Data(path.utf8))], end(1)) }
        }
        for key in ["count", "metric", "largest_files_revision", "startup"] {
            var invalid = end(1); invalid[key] = key == "startup" ? 1 as Any : true as Any
            #expect(throws: StorageScanFailure.self) { try decode([row(4, Data("file".utf8), 1)], invalid) }
        }
    }

    @Test func fileExtensionBindsRawNamesTheExactQueryAndItsEcho() throws {
        let suffix = try #require(AnalysisFileExtension(" .Gz "))
        let sample = row(1, Data([0xff] + Array(".tar.GZ".utf8)), 10)
        var endFrame = end(1, unknown: 2)
        endFrame["file_extension"] = "gz"
        let actual = try decode([sample], endFrame, fileExtension: suffix)
        #expect(suffix.value == "gz" && actual.fileExtension == suffix && actual.fileType == nil)
        #expect(actual.rankableFileNames == 1 && actual.unknownSizeFileNames == 2)
        for name in [".gz", "only.gzip", "wrong.gz.bak", "prefixgz"] {
            #expect(throws: StorageScanFailure.self) {
                try decode([row(2, Data(name.utf8), 10)], endFrame, fileExtension: suffix)
            }
        }
        #expect(throws: StorageScanFailure.self) { try decode([sample], endFrame) }
        #expect(throws: StorageScanFailure.self) { try decode([sample], end(1), fileExtension: suffix) }
        #expect(throws: StorageScanFailure.self) { try decode([sample], endFrame, fileType: .archives, fileExtension: suffix) }
        endFrame["file_extension"] = "GZ"
        #expect(throws: StorageScanFailure.self) { try decode([sample], endFrame, fileExtension: suffix) }
        for input in [".", "", "gz/png", "tar.gz", "héic", String(repeating: "x", count: 17)] {
            #expect(AnalysisFileExtension(input) == nil)
        }
    }

    @Test func extensionBreakdownChecksScopeRankingAndExactTotals() throws {
        let root: [String: Any] = ["kind": "extension-breakdown", "revision": 1, "metric": 3, "folder": "8",
            "distinct_limit_reached": false]
        let first: [String: Any] = ["suffix": "mp4", "totals": ["names": "3", "unknown": "1", "bytes": "40"]]
        let second: [String: Any] = ["suffix": "zip", "totals": ["names": "2", "unknown": "0", "bytes": "1"]]
        var frame = root
        frame["rows"] = [first, second]
        frame["without_extension"] = ["names": "1", "unknown": "0", "bytes": "4"]
        frame["remainder"] = ["names": "1", "unknown": "1", "bytes": "0"]
        frame["total"] = ["names": "7", "unknown": "2", "bytes": "45"]
        guard case let .exact(report) = try StoredExtensionBreakdown.decode([frame], folder: 8, metric: .allocated) else {
            Issue.record("Expected the exact breakdown"); return
        }
        #expect(report.rows.map(\.fileExtension.value) == ["mp4", "zip"])
        #expect(report.total.names == 7 && report.total.unknown == 2 && report.total.knownBytes == 45)
        #expect(throws: StorageScanFailure.self) {
            try StoredExtensionBreakdown.decode([frame], folder: 8, metric: .allocated, directFilesOnly: true)
        }
        var direct = frame; direct["direct_files"] = true
        guard case let .exact(directReport) = try StoredExtensionBreakdown.decode([direct], folder: 8, metric: .allocated, directFilesOnly: true) else {
            Issue.record("Expected a direct breakdown"); return
        }
        #expect(directReport.total == report.total)
        #expect(throws: StorageScanFailure.self) { try StoredExtensionBreakdown.decode([direct], folder: 8, metric: .allocated) }
        #expect(throws: StorageScanFailure.self) { try StoredExtensionBreakdown.decode([frame], folder: 0, metric: .allocated) }
        #expect(throws: StorageScanFailure.self) { try StoredExtensionBreakdown.decode([frame], folder: 8, metric: .logical) }
        for invalid in [[second, first], [first, first]] {
            var wrong = frame; wrong["rows"] = invalid
            #expect(throws: StorageScanFailure.self) { try StoredExtensionBreakdown.decode([wrong], folder: 8, metric: .allocated) }
        }
        frame["total"] = ["names": "7", "unknown": "2", "bytes": "46"]
        #expect(throws: StorageScanFailure.self) { try StoredExtensionBreakdown.decode([frame], folder: 8, metric: .allocated) }

        var limited = root; limited["distinct_limit_reached"] = true
        guard case .distinctLimit = try StoredExtensionBreakdown.decode([limited], folder: 8, metric: .allocated) else {
            Issue.record("Expected an explicit distinct limit"); return
        }
        limited["rows"] = [first]
        #expect(throws: StorageScanFailure.self) { try StoredExtensionBreakdown.decode([limited], folder: 8, metric: .allocated) }
    }
    @Test func folderFileTypesRequireExactScopeMetricAndTotals() throws {
        let first: [String: Any] = ["type": AnalysisFileType.archives.rawValue, "totals": ["names": "2", "unknown": "1", "bytes": "40"]]
        let unknown: [String: Any] = ["type": AnalysisFileType.other.rawValue, "totals": ["names": "1", "unknown": "1", "bytes": "0"]]
        let rows = [first, unknown]
        let frame: [String: Any] = ["kind": "folder-file-types", "revision": 1, "classification_revision": 4,
            "metric": 3, "folder": "8", "rows": rows, "total": ["names": "3", "unknown": "2", "bytes": "40"]]
        let report = try StoredFolderFileTypes.decode([frame], folder: 8, metric: .allocated)
        #expect(report.rows.map(\.type) == [.archives, .other])
        #expect(report.rows.last?.totals.names == 1 && report.rows.last?.totals.unknown == 1)
        #expect(report.total.names == 3 && report.total.unknown == 2 && report.total.knownBytes == 40)
        var direct = frame; direct["direct_files"] = 1
        #expect(throws: StorageScanFailure.self) {
            try StoredFolderFileTypes.decode([direct], folder: 8, metric: .allocated, directFilesOnly: true)
        }
        direct["direct_files"] = true
        #expect(try StoredFolderFileTypes.decode([direct], folder: 8, metric: .allocated, directFilesOnly: true).total == report.total)
        #expect(throws: StorageScanFailure.self) { try StoredFolderFileTypes.decode([frame], folder: 0, metric: .allocated) }
        #expect(throws: StorageScanFailure.self) { try StoredFolderFileTypes.decode([frame], folder: 8, metric: .logical) }
        for invalid in [[unknown, first], [first, first]] {
            var wrong = frame; wrong["rows"] = invalid
            #expect(throws: StorageScanFailure.self) { try StoredFolderFileTypes.decode([wrong], folder: 8, metric: .allocated) }
        }
        var incomplete = frame; incomplete["rows"] = [first]
        #expect(throws: StorageScanFailure.self) { try StoredFolderFileTypes.decode([incomplete], folder: 8, metric: .allocated) }
    }
    @Test func directFolderRankingChecksTotalsOrderAndPhysicalSource() throws {
        func value(_ files: UInt64, _ bytes: UInt64, missing: UInt64 = 0) -> String {
            var data = Data(count: 140)
            func store(_ number: UInt64, at offset: Int) {
                withUnsafeBytes(of: number.bigEndian) { data.replaceSubrange(offset..<(offset + 8), with: $0) }
            }
            store(files, at: 0)
            store(bytes, at: 40)
            store(missing, at: 48)
            return data.base64EncodedString()
        }
        func folder(_ id: UInt64, _ path: String, _ bytes: UInt64, source: Int = 0) -> [String: Any] {
            ["id": String(id), "path": Data(path.utf8).base64EncodedString(), "source": source, "value": value(1, bytes)]
        }
        let first = folder(4, "Project/Exports", 80), second = folder(0, "", 40)
        let end: [String: Any] = ["kind": "largest_folder_end", "revision": 1, "metric": 0, "startup": false,
            "count": 2, "rankable": "2", "total": value(3, 120, missing: 1), "remainder": value(1, 0, missing: 1)]
        func read(_ rows: [[String: Any]], end: [String: Any] = end, startup: Bool = false, root: UInt64 = 0,
                  fileExtension: AnalysisFileExtension? = nil) throws -> StoredLargestDirectFolders {
            try .decode([["kind": "largest_folder_rows", "rows": rows], end], metric: .logical, startup: startup,
                pathDepth: 128, root: root, fileExtension: fileExtension)
        }
        let report = try read([first, second])
        #expect(report.folders.map(\.id) == [4, 0] && report.folders.map(\.title) == ["Exports", nil])
        #expect(report.total.counts.regularFiles == 3 && report.total.bytes.dataLogical.knownBytes == 120)
        #expect(throws: StorageScanFailure.self) { try read([second, first]) }
        #expect(throws: StorageScanFailure.self) { try read([first, first]) }
        #expect(throws: StorageScanFailure.self) { try read([folder(4, "Project/../Exports", 80), second]) }
        #expect(throws: StorageScanFailure.self) { try read([folder(4, "Project/Exports", 81), second]) }
        #expect(throws: StorageScanFailure.self) { try read([folder(4, "Project/Exports", 80, source: 1), second]) }

        let suffix = try #require(AnalysisFileExtension(".XLSX"))
        var filtered = end
        filtered["file_extension"] = "xlsx"
        #expect(try read([first, second], end: filtered, fileExtension: suffix).fileExtension == suffix)
        #expect(throws: StorageScanFailure.self) { try read([first, second], end: filtered) }
        #expect(throws: StorageScanFailure.self) { try read([first, second], fileExtension: suffix) }
        filtered["file_extension"] = "xls"
        #expect(throws: StorageScanFailure.self) { try read([first, second], end: filtered, fileExtension: suffix) }

        var pair = end
        pair["startup"] = true
        #expect(try read([folder(4, "Project/Exports", 80, source: 1), folder(2, "", 40, source: 2)],
            end: pair, startup: true).folders.map(\.source) == [1, 2])
        #expect(throws: StorageScanFailure.self) {
            try read([folder(4, "Project/Exports", 80, source: 1), folder(2, "", 40, source: 1)], end: pair, startup: true)
        }

        var scoped = end
        scoped["folder"] = "3"
        scoped["folder_source"] = 0
        scoped["folder_path"] = Data("Project".utf8).base64EncodedString()
        #expect(try read([first, folder(3, "Project", 40)], end: scoped, root: 3).folders.map(\.id) == [4, 3])
        #expect(throws: StorageScanFailure.self) { try read([first, second], end: scoped, root: 3) }
        #expect(throws: StorageScanFailure.self) { try read([first, folder(3, "Project", 40)], end: scoped, root: 4) }
        #expect(throws: StorageScanFailure.self) {
            try read([folder(4, "Project Again/Exports", 80), folder(3, "Project", 40)], end: scoped, root: 3)
        }
        scoped["startup"] = true
        scoped["folder"] = "1"
        scoped["folder_source"] = 1
        scoped["folder_path"] = ""
        #expect(try read([folder(4, "Project/Exports", 80, source: 1), folder(1, "", 40, source: 1)],
            end: scoped, startup: true, root: 1).folders.map(\.id) == [4, 1])
        #expect(throws: StorageScanFailure.self) {
            try read([folder(4, "Project/Exports", 80, source: 2), folder(1, "", 40, source: 1)], end: scoped, startup: true, root: 1)
        }
    }
    @Test func folderRankingRequiresTheExactScopeAndAFullPathComponent() throws {
        let name = Data("sample".utf8)
        let inside = row(9, name, 10, path: Data("Storage/Nested/sample".utf8))
        let lookalike = row(11, name, 10, path: Data("Storage Other/sample".utf8))
        var folderEnd = end(1)
        folderEnd["folder"] = "4"
        folderEnd["folder_source"] = 0
        folderEnd["folder_path"] = Data("Storage".utf8).base64EncodedString()
        #expect(try decode([inside], folderEnd, folder: 4).files.map(\.id) == [9])
        #expect(throws: StorageScanFailure.self) { try decode([inside], folderEnd) }
        #expect(throws: StorageScanFailure.self) { try decode([inside], folderEnd, folder: 6) }
        #expect(throws: StorageScanFailure.self) { try decode([lookalike], folderEnd, folder: 4) }
        #expect(throws: StorageScanFailure.self) { try decode([row(3, name, 10, path: Data("Storage/sample".utf8))], folderEnd, folder: 4) }

        var startupEnd = end(1, startup: true)
        startupEnd["folder"] = "1"
        startupEnd["folder_source"] = 1
        startupEnd["folder_path"] = ""
        #expect(try decode([row(7, name, 10, source: 1)], startupEnd, startup: true, folder: 1).files.count == 1)
        #expect(throws: StorageScanFailure.self) {
            try decode([row(7, name, 10, source: 2)], startupEnd, startup: true, folder: 1)
        }
    }
    @Test func longStoredPathsAreBoundedAndNoHelperMeansNoCapability() throws {
        let parts = Array(repeating: String(repeating: "x", count: 250), count: 32) + ["file"]
        let path = Data(parts.joined(separator: "/").utf8)
        #expect(try decode([row(3, Data("file".utf8), 1, path: path)], end(1)).files[0].rawRelativePath == path)
        #expect(throws: StorageScanFailure.self) { try decode([row(3, Data("file".utf8), 1, path: Data((Array(repeating: "x", count: 65) + ["file"]).joined(separator: "/").utf8))], end(1)) }
        let header: [String: Any] = ["schema": 11, "policy_revision": "local-metadata-v1", "classification_revision": 3, "profile": "full-result-classification-v3"]
        #expect(try AnalysisPolicyBinding(header: header, startup: false, policy: .standard, classificationRevision: .v3).largestFilesRevision == nil)
        for wrong: Any in [true, "1", 2] {
            var invalid = header; invalid["sorted_page_revision"] = 1; invalid["largest_files_revision"] = wrong
            #expect(throws: StorageScanFailure.self) { try AnalysisPolicyBinding(header: invalid, startup: false, policy: .standard, classificationRevision: .v3) }
        }
        var valid = header; valid["sorted_page_revision"] = 1; valid["largest_files_revision"] = 1
        #expect(try AnalysisPolicyBinding(header: valid, startup: false, policy: .standard, classificationRevision: .v3).largestFilesRevision == 1)
        #expect(try !AnalysisPolicyBinding(header: valid, startup: false, policy: .standard, classificationRevision: .v3).supportsFolderLargestFiles)
        valid["largest_folder_files_revision"] = 1
        #expect(try AnalysisPolicyBinding(header: valid, startup: false, policy: .standard, classificationRevision: .v3).supportsFolderLargestFiles)
    }
    @Test func maximumResponseHasThirtyTwoExactLimitPathsWithoutWideningOtherQueries() throws {
        let parents = (["a"] + Array(repeating: String(repeating: "b", count: 255), count: 31)).joined(separator: "/")
        let rows = (0..<32).map { index -> [String: Any] in
            let name = String(repeating: "c", count: 252) + String(format: "%02d", index)
            let path = Data((parents + "/" + name).utf8)
            #expect(path.count == 8192)
            return row(UInt64(index + 1), Data(name.utf8), 1, path: path)
        }
        let result = try decode(rows, end(32))
        #expect(result.files.count == 32)
        #expect(result.files.allSatisfy { $0.rawRelativePath.count == 8192 })
        let chunks: [[String: Any]] = stride(from: 0, to: 32, by: 4).map { ["kind": "largest_rows", "rows": Array(rows[$0..<($0 + 4)])] }
        #expect(try JSONSerialization.data(withJSONObject: chunks + [end(32)]).count < 512 << 10)
        var invalid = rows[0]
        invalid["path"] = Data((parents + "/" + String(repeating: "c", count: 255)).utf8).base64EncodedString()
        #expect(throws: StorageScanFailure.self) { try decode([invalid], end(1)) }
    }
}
