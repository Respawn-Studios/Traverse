import Foundation

/// The analysis models' read-only surface. Catalog identity describes the
/// stored result; view identity describes one consumer's query authority.
/// Location resolution and native closure deliberately remain outside it.
@_spi(ApplicationOwnership) public protocol AnalysisStoredReadView: AnyObject, Sendable {
    var catalogID: UUID { get }
    var viewID: UUID { get }
    var classificationRevision: AnalysisClassificationRevision { get }
    var metadataPolicy: AnalysisMetadataPolicy { get }
    var maximumStoredHierarchyDepth: Int { get }
    var supportsApplicationLayouts: Bool { get }
    var supportsSortedPages: Bool { get }
    var supportsPurposeJourney: Bool { get }
    var supportsLargestFiles: Bool { get }
    var supportsFolderLargestFiles: Bool { get }
    var supportsLargestFilesByExtension: Bool { get }
    var supportsFilesWithoutSupportedExtension: Bool { get }
    var supportsLargestFilesByName: Bool { get }
    var supportsLargestFilesByMinimumSize: Bool { get }
    var supportsCombinedLargestFilters: Bool { get }
    var supportsExtensionBreakdown: Bool { get }
    var supportsFolderFileTypes: Bool { get }
    var supportsLargestDirectFolders: Bool { get }
    var supportsLargestFolderTypeFilter: Bool { get }
    var supportsLargestFolderExtensionFilter: Bool { get }
    var supportsTopLevelFolderExtensionFilter: Bool { get }
    var supportsExpandedLargestFiles: Bool { get }

    func summary() async throws -> StoredAnalysisSummary
    func page(parent: UInt64, after: UInt64) async throws -> [StoredAnalysisRow]
    func sortedPage(parent: UInt64, after: UInt64,
                    order: StoredAnalysisSortOrder) async throws -> StoredAnalysisSortedPage
    func groups(_ facet: StoredAnalysisFacet) async throws -> StoredAnalysisGroups
    func attribution(scopeName: String, summary: StoredAnalysisSummary) async throws -> AnalysisAttributionReport?
    func breakdown(_ target: StoredAnalysisDrillTarget,
                   metric: AnalysisByteMetric) async throws -> StoredAnalysisBreakdown
    func projectComposition(_ target: StoredAnalysisDrillTarget,
                            metric: AnalysisByteMetric) async throws -> StoredProjectComposition
    func largestFiles(metric: AnalysisLargestFileMetric) async throws -> StoredLargestFiles
    func largestFiles(metric: AnalysisLargestFileMetric, fileType: AnalysisFileType?) async throws -> StoredLargestFiles
    func largestFiles(in folder: UInt64, metric: AnalysisLargestFileMetric, fileType: AnalysisFileType?) async throws -> StoredLargestFiles
    func largestFiles(in folder: UInt64, metric: AnalysisLargestFileMetric, fileExtension: AnalysisFileExtension) async throws -> StoredLargestFiles
    func largestFiles(in folder: UInt64, metric: AnalysisLargestFileMetric, matching name: AnalysisFilenameQuery) async throws -> StoredLargestFiles
    func largestFiles(in folder: UInt64, metric: AnalysisLargestFileMetric, minimumBytes: UInt64) async throws -> StoredLargestFiles
    func largestFiles(in folder: UInt64, metric: AnalysisLargestFileMetric, filter: AnalysisFileRankingFilter,
                      minimumBytes: UInt64, direct: Bool, expanded: Bool) async throws -> StoredLargestFiles
    func largestFiles(in folder: UInt64, metric: AnalysisLargestFileMetric, matching name: AnalysisFilenameQuery,
                      classifiedBy filter: AnalysisFileRankingFilter, minimumBytes: UInt64?, direct: Bool,
                      expanded: Bool) async throws -> StoredLargestFiles
    func largestDirectFiles(in folder: UInt64, metric: AnalysisLargestFileMetric, filter: AnalysisFileRankingFilter?) async throws -> StoredLargestFiles
    func expandedLargestFiles(in folder: UInt64, metric: AnalysisLargestFileMetric,
                              filter: AnalysisFileRankingFilter?, direct: Bool) async throws -> StoredLargestFiles
    func extensionBreakdown(in folder: UInt64, metric: AnalysisLargestFileMetric, directFilesOnly: Bool) async throws -> StoredExtensionBreakdown
    func folderFileTypes(in folder: UInt64, metric: AnalysisLargestFileMetric, directFilesOnly: Bool) async throws -> StoredFolderFileTypes
    func sizeBreakdown(in folder: UInt64, metric: AnalysisLargestFileMetric, directFilesOnly: Bool,
                       fileType: AnalysisFileType?, fileExtension: AnalysisFileExtension?, matching name: AnalysisFilenameQuery?,
                       minimumBytes: UInt64?) async throws -> StoredSizeBreakdown
    func largestFiles(in folder: UInt64, metric: AnalysisLargestFileMetric, inSizeBand band: AnalysisFileSizeBand,
                      fileType: AnalysisFileType?, fileExtension: AnalysisFileExtension?, matching name: AnalysisFilenameQuery?,
                      minimumBytes: UInt64?, direct: Bool, expanded: Bool) async throws -> StoredLargestFiles
    func largestDirectFolders(metric: AnalysisLargestFileMetric) async throws -> StoredLargestDirectFolders
    func largestDirectFolders(in root: UInt64, metric: AnalysisLargestFileMetric) async throws -> StoredLargestDirectFolders
    func largestDirectFolders(in root: UInt64, metric: AnalysisLargestFileMetric,
                              matching fileType: AnalysisFileType) async throws -> StoredLargestDirectFolders
    func expandedLargestDirectFolders(in root: UInt64, metric: AnalysisLargestFileMetric,
                                      matching fileType: AnalysisFileType?) async throws -> StoredLargestDirectFolders
    func largestDirectFolders(in root: UInt64, metric: AnalysisLargestFileMetric,
                              matchingExtension fileExtension: AnalysisFileExtension, expanded: Bool) async throws -> StoredLargestDirectFolders
    func purposeProjects(_ role: AnalysisCategory,
                         metric: AnalysisByteMetric) async throws -> StoredPurposeProjects
    func purposeLocations(role: AnalysisCategory, project: UInt64,
                          metric: AnalysisByteMetric) async throws -> StoredPurposeLocations
    func explainOther(folder: UInt64) async throws -> StoredAnalysisOtherExplanation
}

// Existing live models can consume their result through the same narrow seam.
// For a separately revocable live model use RecordedAnalysisQueries.live(...).
@_spi(ApplicationOwnership) extension StorageAnalysisResult: AnalysisStoredReadView {
    public var catalogID: UUID { id }
    public var viewID: UUID { id }
}

@_spi(ApplicationOwnership) extension RecordedAnalysisQueries: AnalysisStoredReadView {}

@_spi(ApplicationOwnership) public extension AnalysisStoredReadView {
    var supportsFolderLargestFiles: Bool { false }
    var supportsLargestFilesByExtension: Bool { false }
    var supportsFilesWithoutSupportedExtension: Bool { false }
    var supportsLargestFilesByName: Bool { false }
    var supportsLargestFilesByMinimumSize: Bool { false }
    var supportsCombinedLargestFilters: Bool { false }
    var supportsExtensionBreakdown: Bool { false }
    var supportsFolderFileTypes: Bool { false }
    var supportsLargestDirectFolders: Bool { false }
    var supportsLargestFolderTypeFilter: Bool { false }
    var supportsLargestFolderExtensionFilter: Bool { false }
    var supportsTopLevelFolderExtensionFilter: Bool { false }
    var supportsExpandedLargestFiles: Bool { false }

    func largestDirectFolders(metric: AnalysisLargestFileMetric) async throws -> StoredLargestDirectFolders {
        throw StorageScanFailure.invalidOutput
    }
    func largestDirectFolders(in root: UInt64, metric: AnalysisLargestFileMetric) async throws -> StoredLargestDirectFolders {
        guard root == 0 else { throw StorageScanFailure.invalidOutput }
        return try await largestDirectFolders(metric: metric)
    }
    func largestDirectFolders(in root: UInt64, metric: AnalysisLargestFileMetric,
                              matching fileType: AnalysisFileType) async throws -> StoredLargestDirectFolders {
        throw StorageScanFailure.invalidOutput
    }
    func expandedLargestDirectFolders(in root: UInt64, metric: AnalysisLargestFileMetric,
                                      matching fileType: AnalysisFileType?) async throws -> StoredLargestDirectFolders {
        throw StorageScanFailure.invalidOutput
    }
    func largestDirectFolders(in root: UInt64, metric: AnalysisLargestFileMetric,
                              matchingExtension fileExtension: AnalysisFileExtension, expanded: Bool) async throws -> StoredLargestDirectFolders {
        throw StorageScanFailure.invalidOutput
    }
    func largestDirectFiles(in folder: UInt64, metric: AnalysisLargestFileMetric, filter: AnalysisFileRankingFilter?) async throws -> StoredLargestFiles {
        throw StorageScanFailure.invalidOutput
    }
    func expandedLargestFiles(in folder: UInt64, metric: AnalysisLargestFileMetric,
                              filter: AnalysisFileRankingFilter?, direct: Bool) async throws -> StoredLargestFiles {
        throw StorageScanFailure.invalidOutput
    }

    func extensionBreakdown(in folder: UInt64, metric: AnalysisLargestFileMetric, directFilesOnly: Bool) async throws -> StoredExtensionBreakdown {
        throw StorageScanFailure.invalidOutput
    }

    func folderFileTypes(in folder: UInt64, metric: AnalysisLargestFileMetric, directFilesOnly: Bool) async throws -> StoredFolderFileTypes {
        throw StorageScanFailure.invalidOutput
    }

    func sizeBreakdown(in folder: UInt64, metric: AnalysisLargestFileMetric, directFilesOnly: Bool,
                       fileType: AnalysisFileType?, fileExtension: AnalysisFileExtension?, matching name: AnalysisFilenameQuery?,
                       minimumBytes: UInt64?) async throws -> StoredSizeBreakdown {
        throw StorageScanFailure.invalidOutput
    }

    func largestFiles(in folder: UInt64, metric: AnalysisLargestFileMetric, inSizeBand band: AnalysisFileSizeBand,
                      fileType: AnalysisFileType?, fileExtension: AnalysisFileExtension?, matching name: AnalysisFilenameQuery?,
                      minimumBytes: UInt64?, direct: Bool, expanded: Bool) async throws -> StoredLargestFiles {
        throw StorageScanFailure.invalidOutput
    }

    func largestFiles(in folder: UInt64, metric: AnalysisLargestFileMetric, fileExtension: AnalysisFileExtension) async throws -> StoredLargestFiles {
        throw StorageScanFailure.invalidOutput
    }

    func largestFiles(in folder: UInt64, metric: AnalysisLargestFileMetric, matching name: AnalysisFilenameQuery) async throws -> StoredLargestFiles {
        throw StorageScanFailure.invalidOutput
    }
    func largestFiles(in folder: UInt64, metric: AnalysisLargestFileMetric, minimumBytes: UInt64) async throws -> StoredLargestFiles {
        throw StorageScanFailure.invalidOutput
    }
    func largestFiles(in folder: UInt64, metric: AnalysisLargestFileMetric, filter: AnalysisFileRankingFilter,
                      minimumBytes: UInt64, direct: Bool, expanded: Bool) async throws -> StoredLargestFiles {
        throw StorageScanFailure.invalidOutput
    }
    func largestFiles(in folder: UInt64, metric: AnalysisLargestFileMetric, matching name: AnalysisFilenameQuery,
                      classifiedBy filter: AnalysisFileRankingFilter, minimumBytes: UInt64?, direct: Bool,
                      expanded: Bool) async throws -> StoredLargestFiles {
        throw StorageScanFailure.invalidOutput
    }

    func largestFiles(in folder: UInt64, metric: AnalysisLargestFileMetric, fileType: AnalysisFileType?) async throws -> StoredLargestFiles {
        guard folder == 0 else { throw StorageScanFailure.invalidOutput }
        return try await largestFiles(metric: metric, fileType: fileType)
    }
}
