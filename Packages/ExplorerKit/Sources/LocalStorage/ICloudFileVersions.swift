import Darwin
import FileOperations
import Foundation
import os

@_spi(ApplicationOwnership)
public enum ICloudVersionReport: Equatable, Sendable {
    public struct Version: Equatable, Sendable {
        public let modifiedAt: Date?
        public let hasLocalContents: Bool
        public let originatorName: String?

        init(modifiedAt: Date?, hasLocalContents: Bool, originator: PersonNameComponents? = nil) {
            self.modifiedAt = modifiedAt
            self.hasLocalContents = hasLocalContents
            originatorName = originator.flatMap(Self.originatorLabel)
        }

        private static func originatorLabel(_ name: PersonNameComponents) -> String? {
            let parts = [name.givenName, name.middleName, name.familyName, name.namePrefix, name.nameSuffix, name.nickname]
            guard parts.compactMap({ $0 }).allSatisfy({ $0.utf8.count <= 128 && $0.unicodeScalars.allSatisfy {
                !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0)
                    && ![0x061c, 0x200e, 0x200f].contains($0.value) && !(0x202a...0x202e).contains($0.value)
                    && !(0x2066...0x2069).contains($0.value)
            } }) else { return nil }
            let label = PersonNameComponentsFormatter.localizedString(from: name, style: .medium)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (1...192).contains(label.utf8.count) ? label : nil
        }
    }

    case noConflictReported
    case reported(current: Version?, earlier: [Version], conflicts: [Version], hasConflicts: Bool, isPartial: Bool)
}

@_spi(ApplicationOwnership)
public struct ICloudOnlineVersionReport: Equatable, Sendable {
    public let earlier: [ICloudVersionReport.Version]
    public let isPartial: Bool

    init<Version>(versions: [Version], metadata: (Version) -> ICloudVersionReport.Version?) {
        let limit = 16
        earlier = versions.prefix(limit).compactMap(metadata)
            .sorted { ($0.modifiedAt ?? .distantPast) > ($1.modifiedAt ?? .distantPast) }
        isPartial = versions.count > limit
    }
}

/// A metadata observation for one Properties row. This value has no
/// version URL or identifier and cannot open, resolve or remove a version.
@_spi(ApplicationOwnership)
public struct ICloudVersionSelection: Equatable, Sendable {
    struct NativeState: Equatable {
        let hasConflicts: Bool
        let isCurrent: Bool
    }

    public let url: URL
    public var canCheckOnlineHistory: Bool { includesEarlierVersions }
    private let parent: EntrySnapshot
    private let entry: EntrySnapshot
    private let flags: UInt32
    private let includesEarlierVersions: Bool
    private static let maximumVersions = 16

    init(url: URL, parent: DirectoryAnchor, observing facts: stat, includesEarlierVersions: Bool) {
        self.url = url
        self.parent = parent.identity
        entry = EntrySnapshot(facts)
        flags = facts.st_flags
        self.includesEarlierVersions = includesEarlierVersions
    }

    func report(using coordinator: NSFileCoordinator, check: () throws -> Void) throws -> ICloudVersionReport {
        try coordinated(using: coordinator, check: check) { admittedURL, anchor in
            try observeCoordinated(at: admittedURL, in: anchor, check: check, nativeState: Self.nativeVersionState,
                                   readVersions: Self.readVersionMetadata)
        }
    }

    func withCurrentHistory<Value>(using coordinator: NSFileCoordinator, check: () throws -> Void,
                                   _ read: (URL) throws -> Value) throws -> Value {
        try coordinated(using: coordinator, check: check) { admittedURL, anchor in
            try observeOnlineHistory(at: admittedURL, in: anchor, check: check, nativeState: Self.nativeVersionState, read)
        }
    }

    private func coordinated<Value>(using coordinator: NSFileCoordinator, check: () throws -> Void,
                                    _ read: (URL, DirectoryAnchor) throws -> Value) throws -> Value {
        try withoutMaterialization {
            try check()
            let anchor = try DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
            try requireSelectedFile(in: anchor)
            var error: NSError?
            var observed: Result<Value, Error>?
            coordinator.coordinate(readingItemAt: url, options: [.withoutChanges, .immediatelyAvailableMetadataOnly],
                                   error: &error) { admittedURL in
                observed = Result { try read(admittedURL, anchor) }
            }
            try check()
            guard error == nil, let observed else { throw LocalStorageError.unavailable }
            let value = try observed.get()
            try requireSelectedFile(in: anchor)
            return value
        }
    }

    func observeOnlineHistory<Value>(at admittedURL: URL, in anchor: DirectoryAnchor, check: () throws -> Void,
                                     nativeState: (URL) throws -> NativeState?, _ read: (URL) throws -> Value) throws -> Value {
        guard includesEarlierVersions, flags & UInt32(SF_DATALESS) == 0 else { throw LocalStorageError.unavailable }
        return try withObservedState(at: admittedURL, in: anchor, check: check, nativeState: nativeState) { live, state in
            guard state.isCurrent, !state.hasConflicts else { throw LocalStorageError.unavailable }
            return try read(live)
        }
    }

    func observeCoordinated(at admittedURL: URL, in anchor: DirectoryAnchor, check: () throws -> Void,
                            nativeState: (URL) throws -> NativeState?,
                            readVersions: (URL, Bool, Bool) throws -> ICloudVersionReport) throws -> ICloudVersionReport {
        try withObservedState(at: admittedURL, in: anchor, check: check, nativeState: nativeState) { live, state in
            guard !includesEarlierVersions || state.isCurrent && flags & UInt32(SF_DATALESS) == 0
            else { throw LocalStorageError.unavailable }
            guard state.hasConflicts || includesEarlierVersions else { return .noConflictReported }
            return try readVersions(live, includesEarlierVersions, state.hasConflicts)
        }
    }

    private func withObservedState<Value>(at admittedURL: URL, in anchor: DirectoryAnchor, check: () throws -> Void,
                                          nativeState: (URL) throws -> NativeState?,
                                          _ read: (URL, NativeState) throws -> Value) throws -> Value {
        try withoutMaterialization {
            try check()
            guard admittedURL.isFileURL, admittedURL.host == nil || admittedURL.host == "" || admittedURL.host == "localhost",
                  admittedURL.query == nil, admittedURL.fragment == nil,
                  admittedURL.path.utf8.elementsEqual(url.path.utf8) else { throw LocalStorageError.unavailable }
            try requireSelectedFile(in: anchor)
            guard let state = try nativeState(admittedURL) else { throw LocalStorageError.unavailable }
            try requireSelectedFile(in: anchor)
            try check()
            let result = try read(admittedURL, state)
            try check()
            try requireSelectedFile(in: anchor)
            guard try nativeState(admittedURL) == state else { throw LocalStorageError.unavailable }
            try requireSelectedFile(in: anchor)
            return result
        }
    }

    private func requireSelectedFile(in anchor: DirectoryAnchor) throws {
        try anchor.validate()
        var live = stat()
        guard anchor.identity.sameObject(as: parent), anchor.isOnLocalVolume,
              fstatat(anchor.fd, url.lastPathComponent, &live, AT_SYMLINK_NOFOLLOW) == 0,
              live.st_dev == anchor.device, live.st_mode & S_IFMT == S_IFREG,
              live.st_flags == flags, flags & UInt32(SF_FIRMLINK) == 0,
              EntrySnapshot(live) == entry else { throw LocalStorageError.unavailable }
    }

    private static func nativeVersionState(_ url: URL) throws -> NativeState? {
        // The coordinator grants metadata-only access to promised items.
        // Reobserve instead of reusing metadata cached on the first URL read.
        var fresh = url
        fresh.removeAllCachedResourceValues()
        let values = try fresh.promisedItemResourceValues(forKeys: [
            .isUbiquitousItemKey, .ubiquitousItemIsExcludedFromSyncKey, .ubiquitousItemHasUnresolvedConflictsKey,
            .ubiquitousItemDownloadingStatusKey,
        ])
        guard values.isUbiquitousItem == true, values.ubiquitousItemIsExcludedFromSync != true,
              let hasConflicts = values.ubiquitousItemHasUnresolvedConflicts else { return nil }
        return .init(hasConflicts: hasConflicts, isCurrent: values.ubiquitousItemDownloadingStatus == .current)
    }

    private static func readVersionMetadata(_ url: URL, includingEarlier: Bool, hasConflicts: Bool) throws -> ICloudVersionReport {
        let current = NSFileVersion.currentVersionOfItem(at: url).map(metadata)
        let earlier = includingEarlier ? NSFileVersion.otherVersionsOfItem(at: url) ?? [] : []
        let reportedConflicts = hasConflicts ? NSFileVersion.unresolvedConflictVersionsOfItem(at: url) : []
        guard let conflicts = reportedConflicts else {
            throw LocalStorageError.unavailable
        }
        let visibleConflicts = conflicts.prefix(maximumVersions).filter { $0.isConflict && !$0.isResolved }.map(metadata)
        let visibleEarlier = earlier.prefix(maximumVersions).filter { !$0.isConflict }.map(metadata)
            .sorted { ($0.modifiedAt ?? .distantPast) > ($1.modifiedAt ?? .distantPast) }
        return .reported(current: current, earlier: visibleEarlier, conflicts: visibleConflicts, hasConflicts: hasConflicts,
            isPartial: conflicts.count > maximumVersions || earlier.count > maximumVersions)
    }

    fileprivate static func metadata(_ version: NSFileVersion) -> ICloudVersionReport.Version {
        .init(modifiedAt: version.modificationDate, hasLocalContents: version.hasLocalContents,
              originator: version.originatorNameComponents)
    }
}

/// The system version lookup has no cancellation API. Retire the reply on Stop
/// or timeout and hold the selected-file access until macOS finishes its query.
struct ICloudOnlineVersionInquiry: Sendable {
    private final class PendingQuery: Sendable {
        private static let count = OSAllocatedUnfairLock(initialState: 0)

        private init() {}

        static func acquire() throws -> PendingQuery {
            try count.withLock { pending in
                guard pending < 2 else { throw LocalStorageError.busy }
                pending += 1
                return PendingQuery()
            }
        }

        deinit { Self.count.withLock { $0 -= 1 } }
    }

    private let reply = AsyncThrowingStream<ICloudOnlineVersionReport, any Error>
        .makeStream(bufferingPolicy: .bufferingNewest(1))

    func start(at url: URL, retaining lifetime: (any Sendable)?) throws {
        let query = try PendingQuery.acquire()
        let continuation = reply.continuation
        NSFileVersion.getNonlocalVersionsOfItem(at: url) { versions, error in
            defer { withExtendedLifetime((query, lifetime)) {} }
            guard error == nil, let versions else {
                continuation.finish(throwing: LocalStorageError.unavailable)
                return
            }
            do {
                let report = try withoutMaterialization {
                    ICloudOnlineVersionReport(versions: versions) {
                        $0.isConflict ? nil : ICloudVersionSelection.metadata($0)
                    }
                }
                continuation.yield(report)
                continuation.finish()
            } catch {
                continuation.finish(throwing: LocalStorageError.unavailable)
            }
        }
    }

    func result() async throws -> ICloudOnlineVersionReport {
        let timeout = Task {
            try await Task.sleep(for: .seconds(12))
            reply.continuation.finish(throwing: LocalStorageError.unavailable)
        }
        defer { timeout.cancel(); retire() }
        var results = reply.stream.makeAsyncIterator()
        let report = try await results.next()
        try Task.checkCancellation()
        guard let report else { throw LocalStorageError.unavailable }
        return report
    }

    func retire() { reply.continuation.finish() }
}
