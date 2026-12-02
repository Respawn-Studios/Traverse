import Darwin
import Foundation

/// A concrete one-file import plan. Source bytes/authority stay in its qualified
/// adapter, separate from generic private-state Copy access and native views.
public final class ReceivedFilePlan: Sendable {
    public var destination: URL { production.destination }
    public var logicalBytes: UInt64 { production.logicalBytes }
    internal let production: ArchiveCreationPlan
    internal init(_ production: ArchiveCreationPlan) { self.production = production }
}

extension RecoverableFileOperations {
    /// Capture the directory chosen before receiving any bytes. The observation
    /// has no access authority; final preparation still repeats all checks.
    @discardableResult public func checkReceivedFileDestination(parent: URL, name: String,
        observing expectedParent: FileOperationSelection? = nil) async throws -> FileOperationSelection {
        try await checkReceivedFileDestinations(parent: parent, names: [name], observing: expectedParent)
    }

    package func checkLocalDownloadDestinations(_ target: LocalFilePublicationDirectory, names: [String],
                                                observing expectedParent: FileOperationSelection? = nil) async throws {
        guard receivedDownloadPublicQuarantinePolicy == .sourceQualification else { throw FileOperationFailure.unsupported }
        _ = try await checkReceivedFileDestinations(parent: target.url, names: names,
            observing: expectedParent ?? target.selection, archiveAction: nil, archiveSource: nil, localDownload: target)
    }

    @_spi(ApplicationOwnership) public func observeLocalDownloadGroup(parent: URL, names: [String], chosenCloudRoots: [URL])
        async throws -> FileOperationSelection {
        let target = try await observeLocalPublicationDirectory(parent, chosenCloudRoots: chosenCloudRoots)
        try await checkLocalDownloadDestinations(target, names: names)
        return target.selection
    }
    /// A single observed parent for a bounded group. Check the entire target
    /// namespace before receiving bodies; every final publication still repeats
    /// its own absent-name and live-parent checks and has independent Undo.
    @discardableResult public func checkReceivedFileDestinations(parent: URL, names: [String],
        observing expectedParent: FileOperationSelection? = nil) async throws -> FileOperationSelection {
        try await checkReceivedFileDestinations(parent: parent, names: names,
            observing: expectedParent, archiveAction: nil, archiveSource: nil)
    }
    /// Check the exact receiver name in an ordinary local output folder.
    public func checkArchivePromiseDestination(parent: URL, name: String, observing expectedParent: FileOperationSelection? = nil,
        chosenCloudRoots: [URL]) async throws -> FileOperationSelection {
        try await checkReceivedFileDestinations(parent: parent, names: [name], observing: expectedParent,
            archiveAction: nil, archiveSource: nil, ordinaryArchive: .init(chosenCloudRoots: chosenCloudRoots))
    }

    /// A signed TAR promise may preflight only its selected archive and exact
    /// callback leaf inside the generated fixture.
    @_spi(ArchiveFixtureOperations) public func checkTARPromiseDestination(
        source: URL, parent: URL, name: String,
        observing expectedParent: FileOperationSelection? = nil, chosenCloudRoots: [URL] = []
    ) async throws -> FileOperationSelection {
        try await checkReceivedFileDestinations(parent: parent, names: [name],
            observing: expectedParent, archiveAction: .tarRead, archiveSource: source,
            ordinaryArchive: .init(chosenCloudRoots: chosenCloudRoots))
    }
    internal func checkReceivedFileDestinations(parent: URL, names: [String],
        observing expectedParent: FileOperationSelection?, archiveAction: ArchiveFixtureAction?,
        archiveSource: URL?, localDownload: LocalFilePublicationDirectory? = nil,
        ordinaryArchive: OrdinaryCloudAccess? = nil) async throws -> FileOperationSelection {
        try await worker(archiveAction: archiveAction, preventingMaterialization: localDownload != nil || ordinaryArchive != nil) { cancellation in
            guard !names.isEmpty, names.count <= 16 else { throw FileOperationFailure.invalidRequest }
            try ordinaryArchive?.requirePath(parent)
            if archiveAction == .tarRead {
                guard self.archiveFixtureOperations == .publicTARExtraction,
                      let archiveSource, names.count == 1 else { throw FileOperationFailure.unsupported }
                try self.requireArchiveFixturePaths([archiveSource, parent.appendingPathComponent(names[0])])
            }
            let target = try localDownload?.validate() ?? DirectoryAnchor(parent)
            try ordinaryArchive?.requireDirectory(target)
            if let expectedParent {
                guard expectedParent.urls.count == 1, expectedParent.identities.count == 1,
                      expectedParent.urls[0] == target.url, expectedParent.identities[0].isDirectory else { throw FileOperationFailure.invalidRequest }
                guard target.identity.sameObject(as: expectedParent.identities[0]) else { throw FileOperationFailure.destinationChanged }
            }
            guard try NativeRenameVolume.qualified(in: target) != nil else { throw FileOperationFailure.unsupported }
            let protection = try HistoryProtection(self.directory, cancellation: cancellation, protecting: self.protectedLocations)
            // APFS treats canonically equivalent names as the same entry even
            // on a case-sensitive volume. Match this held destination's policy.
            let sensitive = fpathconf(target.fd, _PC_CASE_SENSITIVE) == 1
            var reserved = Set<String>()
            for name in names {
                try cancellation.check(); try validateName(name)
                let normalized = name.precomposedStringWithCanonicalMapping
                let key = sensitive ? normalized : normalized.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
                guard reserved.insert(key).inserted else { throw FileOperationFailure.conflict }
                guard target.url.path.utf8.count + max(name.utf8.count + 2, 74) < PATH_MAX else { throw FileOperationFailure.unsupported }
                try protection.requireEntry(parent: target, name: name); try requireAbsent(name, in: target.fd)
            }
            try target.validate(); try cancellation.check()
            return .init(urls: [target.url], identities: [target.identity])
        }
    }
    @_spi(ArchiveProduction) public func prepareReceivedFile(parent: URL, name: String,
        observing destination: FileOperationSelection? = nil,
        origin: ReceivedItemOrigin = .download,
        publicQuarantineV1: Bool = false,
        publicZIPExtractionV1: Bool = false,
        publicTARExtractionV17: Bool = false,
        archiveSource: URL? = nil,
        chosenCloudRoots: [URL] = [],
        makeProducer: @escaping @Sendable (@Sendable () throws -> Void) throws -> any ArchiveFileProducer) async throws -> ReceivedFilePlan {
        try await prepareReceivedFile(parent: parent, name: name, observing: destination, origin: origin,
            publicQuarantineV1: publicQuarantineV1, publicZIPExtractionV1: publicZIPExtractionV1,
            publicTARExtractionV17: publicTARExtractionV17, archiveSource: archiveSource, localDownload: nil,
            chosenCloudRoots: chosenCloudRoots, makeProducer: makeProducer)
    }

    package func prepareLocalDownload(_ target: LocalFilePublicationDirectory, name: String,
        makeProducer: @escaping @Sendable (@Sendable () throws -> Void) throws -> any PublicQuarantineReceivedFileProducer) async throws -> ReceivedFilePlan {
        try await prepareReceivedFile(parent: target.url, name: name, observing: target.selection, origin: .download,
            publicQuarantineV1: true, publicZIPExtractionV1: false, publicTARExtractionV17: false,
            archiveSource: nil, localDownload: target, makeProducer: makeProducer)
    }

    internal func prepareDiskImageFile(_ target: LocalFilePublicationDirectory, name: String,
        sources: FileOperationSelection?,
        makeProducer: @escaping @Sendable (@Sendable () throws -> Void) throws -> any DiskImageFileProducer) async throws -> ReceivedFilePlan {
        try await prepareReceivedFile(parent: target.url, name: name, observing: target.selection, origin: .diskImageCreation,
            publicQuarantineV1: false, publicZIPExtractionV1: false, publicTARExtractionV17: false, archiveSource: nil,
            localDownload: nil, chosenCloudRoots: target.chosenCloudRoots, diskImageSources: sources, makeProducer: makeProducer)
    }

    /// An explicit coordinated iCloud read has a fresh native stage whose
    /// complete security fingerprint must remain in the v3 recovery record.
    internal func prepareLocalICloudSnapshot(_ target: LocalFilePublicationDirectory, name: String,
        makeProducer: @escaping @Sendable (@Sendable () throws -> Void) throws -> ICloudResidentCopyProducer) async throws -> ReceivedFilePlan {
        guard receivedDownloadPublicQuarantinePolicy == .sourceQualification else { throw FileOperationFailure.unsupported }
        return try await prepareReceivedFile(parent: target.url, name: name, observing: target.selection, origin: .download,
            publicQuarantineV1: false, publicZIPExtractionV1: false, publicTARExtractionV17: false,
            archiveSource: nil, localDownload: target, makeProducer: makeProducer)
    }

    private func prepareReceivedFile(parent: URL, name: String, observing destination: FileOperationSelection?,
        origin: ReceivedItemOrigin, publicQuarantineV1: Bool, publicZIPExtractionV1: Bool, publicTARExtractionV17: Bool,
        archiveSource: URL?, localDownload: LocalFilePublicationDirectory?, chosenCloudRoots: [URL] = [],
        diskImageSources: FileOperationSelection? = nil,
        makeProducer: @escaping @Sendable (@Sendable () throws -> Void) throws -> any ArchiveFileProducer) async throws -> ReceivedFilePlan {
        let ordinary = origin.isArchiveExtraction || origin == .diskImageCreation
            ? OrdinaryCloudAccess(chosenCloudRoots: chosenCloudRoots) : nil
        return try await worker(archiveAction: publicTARExtractionV17 ? .tarRead : nil,
                         preventingMaterialization: localDownload != nil || ordinary != nil || origin.publishesBoundedLocalFile) { cancellation in
            if case .generatedFixture = self.copyExecutionAuthorization { throw FileOperationFailure.unsupported }
            guard publicTARExtractionV17 == (archiveSource != nil) else { throw FileOperationFailure.invalidRequest }
            if let archiveSource {
                try self.requireArchiveFixturePaths([archiveSource, parent.appendingPathComponent(name)])
            }
            if publicQuarantineV1 {
                guard origin == .download,
                      self.receivedDownloadPublicQuarantinePolicy == .sourceQualification else {
                    throw FileOperationFailure.unsupported
                }
            }
            if publicZIPExtractionV1 {
                guard !publicQuarantineV1, !publicTARExtractionV17, origin == .zipExtraction,
                      self.zipOneFilePublicExtractionPolicy == .sourceQualification else {
                    throw FileOperationFailure.unsupported
                }
            }
            if publicTARExtractionV17 {
                guard !publicQuarantineV1, !publicZIPExtractionV1, origin == .tarExtraction,
                      self.tarOneFilePublicExtractionPolicy == .sourceQualification else {
                    throw FileOperationFailure.unsupported
                }
            }
            try validateName(name)
            try ordinary?.requirePath(parent)
            let target = if let localDownload {
                try localDownload.validate()
            } else if origin.publishesBoundedLocalFile && destination != nil {
                try DirectoryAnchor(parent, resolve: false)
            } else { try DirectoryAnchor(parent) }
            try ordinary?.requireDirectory(target)
            if let destination {
                guard destination.urls.count == 1, destination.identities.count == 1,
                      destination.urls[0] == target.url, destination.identities[0].isDirectory else {
                    throw FileOperationFailure.invalidRequest
                }
                guard target.identity.sameObject(as: destination.identities[0]) else {
                    throw FileOperationFailure.destinationChanged
                }
            }
            guard try NativeRenameVolume.qualified(in: target) != nil,
                  target.url.path.utf8.count + max(name.utf8.count + 2, 74) < PATH_MAX else { throw FileOperationFailure.unsupported }
            let protection = try HistoryProtection(self.directory, cancellation: cancellation, protecting: self.protectedLocations)
            try protection.requireEntry(parent: target, name: name); try requireAbsent(name, in: target.fd); try cancellation.check()
            let sources = diskImageSources?.urls ?? []
            let snapshots = diskImageSources?.identities ?? []
            if diskImageSources != nil {
                guard origin == .diskImageCreation, (1...DiskImageInput.maximumFiles).contains(sources.count),
                      snapshots.count == sources.count else { throw FileOperationFailure.invalidRequest }
                for (url, observed) in zip(sources, snapshots) {
                    try cancellation.check()
                    guard url.deletingLastPathComponent() == target.url, observed.type == S_IFREG,
                          try EntrySnapshot(parent: target.fd, name: url.lastPathComponent) == observed else {
                        throw FileOperationFailure.sourceChanged
                    }
                    try protection.requireEntry(parent: target, name: url.lastPathComponent, snapshot: observed)
                }
            }
            let producer = try makeProducer({ try cancellation.check() }), preview = producer.preview
            guard (origin == .diskImageCreation) == (producer is any DiskImageFileProducer) else {
                producer.finished()
                throw FileOperationFailure.invalidRequest
            }
            guard (origin == .syncedMediaCopy) == ((producer as? BoundedLocalFileProducer)?.isSyncedMediaCopy == true) else {
                producer.finished()
                throw FileOperationFailure.invalidRequest
            }
            if let image = producer as? any DiskImageFileProducer,
               image.containedSourceURLs.map({ Data($0.path.utf8) }) != sources.map({ Data($0.path.utf8) }) {
                throw FileOperationFailure.invalidRequest
            }
            do { try self.requireTARFixturePreview(preview) }
            catch { producer.finished(); throw error }
            if publicQuarantineV1 && !(producer is any PublicQuarantineReceivedFileProducer) {
                throw FileOperationFailure.unsupported
            }
            if publicZIPExtractionV1 && !(producer is any PublicQuarantineZIPExtractionFileProducer) {
                throw FileOperationFailure.unsupported
            }
            if publicTARExtractionV17 {
                guard let producer = producer as? any PublicQuarantineTARExtractionFileProducer,
                      let archiveSource,
                      producer.archiveSourceURL == archiveSource else { throw FileOperationFailure.unsupported }
            }
            guard preview.files == 1, preview.folders == 0, preview.longestPathBytes == 0,
                  preview.logicalBytes <= 1 << 30 else { throw FileOperationFailure.unsupported }
            let plan = ArchiveCreationPlan(sources: sources, destination: target.url.appendingPathComponent(name), sourcesIdentity: snapshots,
                sourceParents: sources.isEmpty ? [:] : [target.url: target.identity], parentIdentity: target.identity,
                producer: producer, engine: self.continuationSession,
                authoredFormat: nil, receivedFile: true, receivedOrigin: origin,
                publicQuarantineReceivedFile: publicQuarantineV1, publicZIPExtractionFile: publicZIPExtractionV1,
                publicTARExtractionFile: publicTARExtractionV17, archiveSourceURL: archiveSource, localDownload: localDownload,
                ordinaryArchiveAccess: ordinary)
            try self.validateArchiveCreation(plan, cancellation: cancellation); return ReceivedFilePlan(plan)
        }
    }
    public func performReceivedFile(_ plan: ReceivedFilePlan,
        progress: (@Sendable (OperationProgress) -> Void)? = nil) async -> RecoverableOperationResult {
        let result = await performArchiveCreation(plan.production, progress: progress)
        // Cancellation/capacity can refuse submission before the worker consumes
        // its plan. Retire only this engine's still-unused receipt off-main;
        // foreign-engine attempts cannot release another engine's source.
        await discardUnusedReceivedFile(plan)
        return result
    }

    /// Retires a captured download when its presentation loses the selection
    /// after preparation. An already consumed or foreign plan stays with its
    /// operation owner.
    public func discardUnusedReceivedFile(_ plan: ReceivedFilePlan) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { [self] in
                if plan.production.consume(by: self.continuationSession) { plan.production.producer.finished() }
                continuation.resume()
            }
        }
    }
}
