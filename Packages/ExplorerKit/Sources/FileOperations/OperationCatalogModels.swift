import Foundation

/// Catalog format and operation semantics are independent version spaces.
internal enum OperationCatalogProtocol: String, Codable, Sendable {
    case treeV1, nameRenameV2, treeV3, nameRenameV4, archiveUpdateV5, archiveStrictCloneV6
    case downloadAdoptionV7, ownedTrashV8, treeTrashRootAddV9, ownedTrashRootAddDeleteV10, treeNativeTrashV11, treeNativeTrashV12
    case archiveNativeUpdateV13, receivedPublicDownloadV14, publicZIPExtractionFileV15, publicProducedTreeV16
    case publicTARExtractionFileV17, tarNativeUpdateV18, tarGzipNativeUpdateV19, tarBzip2NativeUpdateV20, tarXZNativeUpdateV21
    case groupedCopyV1, selectionGroupV2, textRevisionV3
    var version: Int {
        switch self {
        case .treeV1, .groupedCopyV1: 1
        case .nameRenameV2, .selectionGroupV2: 2
        case .treeV3, .textRevisionV3: 3
        case .nameRenameV4: 4
        case .archiveUpdateV5: 5
        case .archiveStrictCloneV6: 6
        case .downloadAdoptionV7: 7
        case .ownedTrashV8: 8
        case .treeTrashRootAddV9: 9
        case .ownedTrashRootAddDeleteV10: 10
        case .treeNativeTrashV11: 11
        case .treeNativeTrashV12: 12
        case .archiveNativeUpdateV13: 13
        case .receivedPublicDownloadV14: 14
        case .publicZIPExtractionFileV15: 15
        case .publicProducedTreeV16: 16
        case .publicTARExtractionFileV17: 17
        case .tarNativeUpdateV18: 18
        case .tarGzipNativeUpdateV19: 19
        case .tarBzip2NativeUpdateV20: 20
        case .tarXZNativeUpdateV21: 21
        }
    }
    static func ordinary(version: Int) throws -> Self {
        switch version {
        case 1: .treeV1
        case 2: .nameRenameV2
        case 3: .treeV3
        case 4: .nameRenameV4
        case 5: .archiveUpdateV5
        case 6: .archiveStrictCloneV6
        case 7: .downloadAdoptionV7
        case 8: .ownedTrashV8
        case 9: .treeTrashRootAddV9
        case 10: .ownedTrashRootAddDeleteV10
        case 11: .treeNativeTrashV11
        case 12: .treeNativeTrashV12
        case 13: .archiveNativeUpdateV13
        case 14: .receivedPublicDownloadV14
        case 15: .publicZIPExtractionFileV15
        case 16: .publicProducedTreeV16
        case 17: .publicTARExtractionFileV17
        case 18: .tarNativeUpdateV18
        case 19: .tarGzipNativeUpdateV19
        case 20: .tarBzip2NativeUpdateV20
        case 21: .tarXZNativeUpdateV21
        default: throw FileOperationFailure.recoveryUncertain
        }
    }
}

internal enum OperationCatalogRecord: Sendable {
    case treeV1(JournalRecord)
    case nameRenameV2(JournalRecord)
    case treeV3(JournalRecord)
    case nameRenameV4(JournalRecord)
    case archiveUpdateV5(JournalRecord)
    case archiveStrictCloneV6(JournalRecord)
    case downloadAdoptionV7(JournalRecord)
    case ownedTrashV8(JournalRecord)
    case treeTrashRootAddV9(JournalRecord)
    case ownedTrashRootAddDeleteV10(JournalRecord)
    case treeNativeTrashV11(JournalRecord)
    case treeNativeTrashV12(JournalRecord)
    case nativeArchiveUpdate(JournalRecord)
    case receivedPublicDownloadV14(JournalRecord)
    case publicZIPExtractionFileV15(JournalRecord)
    case publicProducedTreeV16(JournalRecord)
    case publicTARExtractionFileV17(JournalRecord)
    case groupedCopyV1(GroupedCopyRecord)
    case selectionGroupV2(SelectionGroupRecord)
    case textRevisionV3(TextRevisionRecordV2)

    var id: UUID {
        switch self {
        case .treeV1(let record), .nameRenameV2(let record), .treeV3(let record), .nameRenameV4(let record),
             .archiveUpdateV5(let record), .archiveStrictCloneV6(let record), .nativeArchiveUpdate(let record),
             .downloadAdoptionV7(let record), .ownedTrashV8(let record), .treeTrashRootAddV9(let record),
             .treeNativeTrashV11(let record), .treeNativeTrashV12(let record), .receivedPublicDownloadV14(let record),
             .publicZIPExtractionFileV15(let record), .publicProducedTreeV16(let record), .publicTARExtractionFileV17(let record),
             .ownedTrashRootAddDeleteV10(let record): record.id
        case .groupedCopyV1(let record): record.head.id
        case .selectionGroupV2(let record): record.manifest.id
        case .textRevisionV3(let record): record.id
        }
    }
    var legacy: JournalRecord? {
        switch self {
        case .treeV1(let record), .nameRenameV2(let record), .treeV3(let record), .nameRenameV4(let record),
             .archiveUpdateV5(let record), .archiveStrictCloneV6(let record), .nativeArchiveUpdate(let record),
             .downloadAdoptionV7(let record), .ownedTrashV8(let record), .treeTrashRootAddV9(let record),
             .treeNativeTrashV11(let record), .treeNativeTrashV12(let record), .receivedPublicDownloadV14(let record),
             .publicZIPExtractionFileV15(let record), .publicProducedTreeV16(let record), .publicTARExtractionFileV17(let record),
             .ownedTrashRootAddDeleteV10(let record): record
        case .groupedCopyV1, .selectionGroupV2, .textRevisionV3: nil
        }
    }
    var treeRecord: JournalRecord? {
        switch self { case .treeV1(let r), .treeV3(let r): r; default: nil }
    }
}

extension TransferMetadataPolicy: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let value = Self(rawValue: raw) else { throw FileOperationFailure.recoveryUncertain }
        self = value
    }
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer(); try container.encode(rawValue)
    }
}

/// Version-specific archive topology. New formats cannot borrow old inverse
/// authority by changing an operation title or filename suffix.
internal enum ArchiveUpdateProfile {
    private static let nativeProfiles: [(format: AuthoredArchiveFormat, kind: OperationCatalogProtocol)] = [
        (.zip, .archiveNativeUpdateV13),
        (.strictPortableTAR, .tarNativeUpdateV18),
        (.strictPortableTARGzip, .tarGzipNativeUpdateV19),
        (.strictPortableTARBzip2, .tarBzip2NativeUpdateV20),
        (.strictPortableTARXZ, .tarXZNativeUpdateV21),
    ]

    static func isUpdate(_ version: Int) -> Bool { format(version: version) != nil }
    /// Topology only. Format-specific engine admission is still mandatory.
    /// Keep earlier native versions here when a future writer profile changes.
    static func isNativeUpdate(_ version: Int) -> Bool {
        nativeProfiles.contains { $0.kind.version == version }
    }
    static func currentNativeProtocol(for format: AuthoredArchiveFormat) -> OperationCatalogProtocol? {
        nativeProfiles.first { $0.format == format }?.kind
    }
    static func format(version: Int) -> AuthoredArchiveFormat? {
        switch version {
        case 5, 6: .zip
        default: nativeProfiles.first { $0.kind.version == version }?.format
        }
    }
    static func admittedNativeVersions(allowing format: (AuthoredArchiveFormat) -> Bool) -> Set<Int> {
        Set(nativeProfiles.compactMap { format($0.format) ? $0.kind.version : nil })
    }
    static func title(version: Int) -> String? {
        format(version: version).map { "Update " + $0.displayName }
    }
    static func acceptsSource(_ url: URL, version: Int) -> Bool {
        format(version: version)?.acceptsFilename(url.lastPathComponent) == true
    }
}
