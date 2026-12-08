import Darwin
import ExplorerCore
import Foundation

/// Identifies the last unresolved rename in one selected journal revision.
public struct OperationRecoveryLocationRequest: Equatable, Hashable, Sendable {
    let recordID: UUID
    let owner: UUID
    let revision: Int

    func matches(_ record: JournalRecord) -> Bool {
        // Loaded edit snapshots carry the next write revision.
        record.id == recordID && record.owner == owner && record.revision - 1 == revision
    }
}

public struct OperationRecoveryLocationReport: Equatable, Sendable {
    public enum Verification: Equatable, Sendable {
        case publishedOutput, finishSaving, keepNewName, keepOriginalName

        /// True only for journal-only settlement proofs where the filesystem
        /// already holds the confirmed outcome and zero user files are moved,
        /// overwritten, created, or deleted.
        public var isNonMutatingSettlement: Bool {
            switch self {
            case .publishedOutput, .keepNewName, .keepOriginalName: true
            case .finishSaving: false
            }
        }
    }

    public struct Location: Equatable, Sendable {
        public enum Status: Equatable, Sendable {
            case recordedItem, recordedItemWithChangedMetadata, recordedItemAtAnotherSpelling, differentItem, vacant, unavailable
        }

        public let url: URL
        public let status: Status
        public let isRecoveryStorage: Bool
    }

    public let from: Location
    public let to: Location
    public let verification: Verification?
    public var canVerifyPublishedOutput: Bool { verification == .publishedOutput }
    /// Exact observed public items. The historical paths remain report details.
    public var foundItemURLs: [URL] {
        [from, to].compactMap { location in
            guard !location.isRecoveryStorage,
                  location.status == .recordedItem || location.status == .recordedItemWithChangedMetadata else { return nil }
            return location.url
        }
    }

    init(from: Location, to: Location, verification: Verification? = nil) {
        self.from = from
        self.to = to
        self.verification = verification
    }
}

extension RecoverableFileOperations {
    /// Checks only the two recorded slots. No leaf contents, provider fetch,
    /// reconciliation, writable journal or authority to proceed is involved.
    public func checkRecoveryLocations(_ request: OperationRecoveryLocationRequest,
        excluding cloudRoots: [URL] = []) async throws -> OperationRecoveryLocationReport {
        try await worker(archiveAction: .read, preventingMaterialization: true) { cancellation in
            let cloud = OrdinaryCloudAccess(chosenCloudRoots: cloudRoots)
            func selectedRecord() throws -> JournalRecord {
                let record: JournalRecord
                switch try OperationHistoryInspector.record(self.directory, id: request.recordID, cancellation: cancellation) {
                case .treeV3(let item), .nameRenameV4(let item), .receivedPublicDownloadV14(let item),
                    .publicZIPExtractionFileV15(let item), .publicProducedTreeV16(let item),
                    .publicTARExtractionFileV17(let item): record = item
                default: throw FileOperationFailure.sourceChanged
                }
                guard request.matches(record),
                      JournalRecord.canCheckLocations(version: record.version, operation: record.operation,
                          state: record.state, stepCount: record.steps.count)
                else { throw FileOperationFailure.sourceChanged }
                return record
            }

            let record = try selectedRecord()
            try ExternalCopyStorage.validateRecordedAreas(record, journalDirectory: self.directory)
            if let rename = record.nameRename {
                let report = try rename.checkRecoveryLocations(excluding: cloud, cancellation: cancellation)
                _ = try selectedRecord()
                return report
            }
            guard let step = record.steps.last(where: { !$0.undone }),
                  step.after.map({ record.matchesRecorded(step.before.identity, $0.identity) }) ?? true
            else { throw FileOperationFailure.unavailable }
            let canResolveOutput = self.canVerifyPublishedOutput(record)
            let checksStorage = JournalRecord.isPublicProduction(record.version) || canResolveOutput
            let validateStorage: (() throws -> Void)? = checksStorage ? { try self.validatePublishedOutputStorage(record) } : nil
            let from = try recoveryLocation(step.source, expectedParent: step.sourceParent,
                expectedItem: step.before.identity, record: record, excluding: cloud, cancellation: cancellation,
                validateStorage: validateStorage)
            let to = try recoveryLocation(step.destination, expectedParent: step.destinationParent,
                expectedItem: step.after?.identity ?? step.before.identity, record: record, excluding: cloud, cancellation: cancellation)
            _ = try selectedRecord()
            let verification: OperationRecoveryLocationReport.Verification?
            if canResolveOutput, from.status == .vacant, to.status == .recordedItem {
                verification = .publishedOutput
            } else if canResolveOutput, from.status == .recordedItem, to.status == .vacant, self.canFinishStagedOutput(record) {
                verification = .finishSaving
            } else { verification = nil }
            return .init(from: from, to: to, verification: verification)
        }
    }
}

private func recoveryLocation(_ url: URL, expectedParent: EntrySnapshot, expectedItem: EntrySnapshot,
                              record: JournalRecord, excluding cloud: OrdinaryCloudAccess, cancellation: OperationCancellation,
                              validateStorage: (() throws -> Void)? = nil) throws -> OperationRecoveryLocationReport.Location {
    try cancellation.check()
    let parentURL = url.deletingLastPathComponent()
    let storage = record.areas.contains { OperationJournal.sameURLRepresentation($0.url, parentURL) }
    let status: OperationRecoveryLocationReport.Location.Status
    do {
        try cloud.requirePath(url)
        try validateStorage?()
        let parent = try DirectoryAnchor(parentURL, resolve: false)
        guard parent.isOnLocalVolume,
              try record.matchesPersisted(expectedParent, parent.identity, in: parent)
        else { throw FileOperationFailure.unavailable }
        try cloud.requireDirectory(parent)
        let name = url.lastPathComponent
        func observe() throws -> EntrySnapshot? {
            var entry = stat()
            if fstatat(parent.fd, name, &entry, AT_SYMLINK_NOFOLLOW) == 0 { return EntrySnapshot(entry) }
            if errno == ENOENT { return nil }
            throw FileOperationFailure.unavailable
        }
        let snapshot = try observe()
        if let snapshot {
            try cloud.requireItem(in: parent, name: name, matching: snapshot)
            if try record.matchesPersisted(expectedItem, snapshot, in: parent) {
                status = recordedItemStatus(expected: expectedItem, observed: snapshot)
            } else { status = .differentItem }
        } else { status = .vacant }
        try validateStorage?()
        try parent.validate()
        guard try observe() == snapshot else { throw FileOperationFailure.sourceChanged }
    } catch {
        try cancellation.check()
        return .init(url: url, status: .unavailable, isRecoveryStorage: storage)
    }
    return .init(url: url, status: status, isRecoveryStorage: storage)
}

func recordedItemStatus(expected: EntrySnapshot, observed: EntrySnapshot) -> OperationRecoveryLocationReport.Location.Status {
    expected.size == observed.size && expected.mode == observed.mode
        && expected.modifiedSeconds == observed.modifiedSeconds && expected.modifiedNanos == observed.modifiedNanos
        ? .recordedItem : .recordedItemWithChangedMetadata
}
