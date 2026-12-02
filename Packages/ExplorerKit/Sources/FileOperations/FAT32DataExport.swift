import CryptoKit
import Darwin
import ExplorerCore
import Foundation

/// Candidate for one explicit, data-only export. There is deliberately no App
/// SPI or public native-FAT admission while the generated filesystem contract
/// remains unqualified. This never enters ordinary Copy, Move or Undo history.
internal enum FAT32DataExportAdmission: Sendable {
    /// Only for the owned APFS controls. The test runner may stamp newly
    /// made fixtures with its own process provenance before they are read.
    case generatedAPFS(GroupedCopyQualification, permitsFixtureProvenance: Bool = false)

    var permitsFixtureProvenance: Bool {
        switch self { case .generatedAPFS(_, let permitted): permitted }
    }
}

internal struct FAT32DataExportPlan: Sendable {
    let id: UUID
    let source: URL
    let destination: URL
    let sourceParent: EntrySnapshot
    let targetParent: EntrySnapshot
    let sourceEvidence: FAT32DataExportSourceEvidence
    let admission: FAT32DataExportAdmission
    let engine: UUID
    let claim = TextPlanClaimV2()
}

internal enum FAT32DataExportOutcome: Sendable {
    /// A historical, exact local readback. It does not attest later device state.
    case locallyVerified(id: UUID, destination: URL)
    /// An exclusive create returned EEXIST; Traverse made no output in that call.
    case occupied(id: UUID, destination: URL)
    /// The destination is only an intended-location lead, never an owned output.
    case needsReview(id: UUID, intendedDestination: URL)
}

internal struct FAT32DataExportReview: Sendable {
    enum State: Equatable, Sendable { case unknownIntent, unsettled, historicallyVerified, exclusiveConflict, retired }
    let id: UUID
    let intendedDestination: URL?
    let state: State
}

internal struct FAT32DataExportSourceEvidence: Sendable, Equatable {
    let entry: EntrySnapshot
    let plain: RevisionDigest
    let security: RevisionDigest
    let bytes: Int
}

internal enum FAT32DataExportBoundary: Sendable {
    case beforeExclusiveCreate(URL)
    case firstChunkWritten
    case afterReadbackRecorded(URL)
}

private enum FAT32DataExport {
    static let maximumBytes = 32 << 20
    static let maximumReceipts = 32
    static let maximumStorageEntries = maximumReceipts * 2 + 1
    static let maximumDirectoryEntries = 4_096
    static let receiptPrefix = ".fat32-data-export-"
    static let retiredPrefix = ".retired-fat32-data-export-"
    static let storageName = "fat32-data-exports"
    static let storageMarker = ".traverse-fat32-data-export-v1"
    static let markerValue = Data("Traverse private FAT32 data export custody v1\n".utf8)
    static let locale = Locale(identifier: "en_US_POSIX")
    static let receiptDirectory = PrivateReceiptDirectory(activePrefix: receiptPrefix, retiredPrefix: retiredPrefix,
        payloadNames: ["intent.json", "locally-verified.json", "no-create.txt"], maximumPayloadBytes: 8_192)

    struct Intent: Codable {
        let version: Int
        let id: UUID
        let source: URL
        let destination: URL
        let sourceParent: EntrySnapshot
        let targetParent: EntrySnapshot
        let sourceEntry: EntrySnapshot
        let bytes: Int
        let sha256: Data
    }

    struct LocalReadback: Codable {
        let entry: EntrySnapshot
        let bytes: Int
        let sha256: Data
    }

    static func nameKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: locale)
    }

    static func validateOutputName(_ name: String) throws {
        try validateName(name)
        // This first profile avoids FAT spelling aliases and leaves room for
        // the two-byte AppleDouble prefix in the same directory.
        guard name.utf8.count <= 64, !name.hasPrefix("."), !name.hasSuffix("."),
              name.unicodeScalars.allSatisfy({ scalar in
                  let value = scalar.value
                  return (48...57).contains(value) || (65...90).contains(value) ||
                      (97...122).contains(value) || value == 45 || value == 95 || value == 46
              }) else { throw FileOperationFailure.invalidRequest }
    }

    static func openSourceParent(_ url: URL, expecting identity: EntrySnapshot? = nil) throws -> DirectoryAnchor {
        guard url.isFileURL, url == url.standardizedFileURL, url.baseURL == nil,
              url.query == nil, url.fragment == nil, url.path != "/",
              !KnownCloudLocation.contains(url), !AutomaticMetadataPolicy.excludes(url) else {
            throw FileOperationFailure.unsupported
        }
        try validateName(url.lastPathComponent)
        let parent = try DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
        if let identity, !parent.identity.sameObject(as: identity) { throw FileOperationFailure.sourceChanged }
        try parent.validate()
        return parent
    }

    static func sourceEvidence(_ fd: Int32, url: URL, parent: DirectoryAnchor,
                               admission: FAT32DataExportAdmission) throws -> FAT32DataExportSourceEvidence {
        let before = try EntrySnapshot(fd: fd)
        var facts = stat(), filesystem = statfs()
        guard fstat(fd, &facts) == 0, fstatfs(fd, &filesystem) == 0 else { throw posixFailure() }
        let kind = withUnsafeBytes(of: filesystem.f_fstypename) {
            String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        guard kind == "apfs", filesystem.f_flags & UInt32(MNT_LOCAL) != 0,
              facts.st_dev == parent.device, facts.st_mode & S_IFMT == S_IFREG,
              facts.st_uid == geteuid(), facts.st_nlink == 1,
              facts.st_size >= 0, facts.st_size <= off_t(maximumBytes),
              facts.st_flags == 0, facts.st_mode & 0o111 == 0 else {
            throw FileOperationFailure.unsupported
        }
        // Ordinary sources must carry no extended attributes. The generated
        // APFS control may exercise data I/O with its runner's provenance.
        let marks = try CopySecurity.read(fd)
        try marks.requireOnlyProvenanceAttributes(on: fd, allowProvenance: admission.permitsFixtureProvenance)
        try requireNoExtendedACL(fd, failure: .copyMetadataMismatch)
        try parent.validate()
        guard try EntrySnapshot(parent: parent.fd, name: url.lastPathComponent) == before else {
            throw FileOperationFailure.sourceChanged
        }
        let values = try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.isAliasFileKey, .isRegularFileKey,
            .isUbiquitousItemKey, .quarantinePropertiesKey])
        guard values.isAliasFile == false, values.isRegularFile == true,
              values.isUbiquitousItem != true, values.quarantineProperties == nil else {
            throw FileOperationFailure.unsupported
        }
        try parent.validate()
        guard try EntrySnapshot(fd: fd) == before,
              try EntrySnapshot(parent: parent.fd, name: url.lastPathComponent) == before else {
            throw FileOperationFailure.sourceChanged
        }
        let native = try TextNativeMetadataV2(fd)
        guard try EntrySnapshot(fd: fd) == before else { throw FileOperationFailure.sourceChanged }
        return .init(entry: before, plain: native.plain, security: native.security, bytes: Int(facts.st_size))
    }

    /// Production must later supply a separately qualified, explicit policy.
    /// Merely seeing `msdos` is not proof of FAT32, FSKit, or image ownership.
    static func requireNativeWritableMSDOS(_ parent: DirectoryAnchor) throws {
        var filesystem = statfs(), facts = stat()
        guard fstatfs(parent.fd, &filesystem) == 0, fstat(parent.fd, &facts) == 0 else { throw posixFailure() }
        let kind = withUnsafeBytes(of: filesystem.f_fstypename) {
            String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        guard kind == "msdos", filesystem.f_flags & UInt32(MNT_LOCAL | MNT_RDONLY) == UInt32(MNT_LOCAL),
              facts.st_mode & S_IFMT == S_IFDIR,
              facts.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0,
              faccessat(parent.fd, ".", W_OK | X_OK, 0) == 0 else {
            throw FileOperationFailure.fatTransferDestinationUnsupported
        }
        try parent.validate()
    }

    static func openTarget(_ url: URL, expecting identity: EntrySnapshot? = nil,
                           admission: FAT32DataExportAdmission, source: URL, journal: URL) throws -> DirectoryAnchor {
        guard url.isFileURL, url == url.standardizedFileURL, url.baseURL == nil,
              url.query == nil, url.fragment == nil, !KnownCloudLocation.contains(url),
              !AutomaticMetadataPolicy.excludes(url) else { throw FileOperationFailure.unsupported }
        let parent = try DirectoryAnchor(url, resolve: false)
        if let identity, !parent.identity.sameObject(as: identity) { throw FileOperationFailure.destinationChanged }
        switch admission {
        case .generatedAPFS(let fixture, _):
            guard fixture.production == nil else { throw FileOperationFailure.unsupported }
            try fixture.validate(locations: [source, url, journal])
            var filesystem = statfs(), facts = stat()
            guard fstatfs(parent.fd, &filesystem) == 0, fstat(parent.fd, &facts) == 0 else { throw posixFailure() }
            let kind = withUnsafeBytes(of: filesystem.f_fstypename) {
                String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            guard kind == "apfs", filesystem.f_flags & UInt32(MNT_LOCAL | MNT_RDONLY) == UInt32(MNT_LOCAL),
                  facts.st_mode & S_IFMT == S_IFDIR, facts.st_uid == geteuid(),
                  facts.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0,
                  faccessat(parent.fd, ".", W_OK | X_OK, 0) == 0 else {
                throw FileOperationFailure.unsupported
            }
        }
        try parent.validate()
        return parent
    }

    static func namespace(_ parent: DirectoryAnchor, name: String, cancellation: OperationCancellation,
                          expectingCreated created: EntrySnapshot? = nil) throws {
        try cancellation.check(); try parent.validate()
        let payload = nameKey(name), companion = nameKey("._" + name)
        let names = try GroupedCopyFilesystemEvidence.children(in: parent, cancellation: cancellation,
                                                               limit: maximumDirectoryEntries)
        let matchingPayload = names.filter { nameKey($0) == payload }
        let matchingCompanion = names.filter { nameKey($0) == companion }
        guard matchingCompanion.isEmpty else { throw FileOperationFailure.conflict }
        if let created {
            guard matchingPayload == [name],
                  try EntrySnapshot(parent: parent.fd, name: name).sameObject(as: created) else {
                throw FileOperationFailure.destinationChanged
            }
        } else {
            guard matchingPayload.isEmpty else { throw FileOperationFailure.conflict }
            try requireAbsent(name, in: parent.fd)
            try requireAbsent("._" + name, in: parent.fd)
        }
        try parent.validate()
    }

    static func outputSecurity(_ fd: Int32) throws -> CopySecurity {
        var facts = stat()
        guard fstat(fd, &facts) == 0 else { throw posixFailure() }
        guard facts.st_mode & S_IFMT == S_IFREG, facts.st_nlink == 1,
              facts.st_mode & 0o111 == 0, facts.st_flags == 0 else {
            throw FileOperationFailure.copyMetadataMismatch
        }
        let marks = try CopySecurity.read(fd)
        try marks.requireOnlyProvenanceAttributes(on: fd, allowProvenance: true)
        try requireNoExtendedACL(fd, failure: .copyMetadataMismatch)
        return marks
    }

    static func requireNoPublicOutputMark(_ url: URL, parent: DirectoryAnchor,
                                          name: String, held: EntrySnapshot) throws {
        try parent.validate()
        guard try EntrySnapshot(parent: parent.fd, name: name).sameObject(as: held) else {
            throw FileOperationFailure.destinationChanged
        }
        let publicMark = try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
        guard publicMark == nil,
              try EntrySnapshot(parent: parent.fd, name: name).sameObject(as: held) else {
            throw FileOperationFailure.copyMetadataMismatch
        }
        try parent.validate()
    }

    static func hash(_ fd: Int32, bytes: Int, cancellation: OperationCancellation) throws -> Data {
        var digest = SHA256(), buffer = [UInt8](repeating: 0, count: 65_536), offset = 0
        while offset < bytes {
            try cancellation.check()
            let amount = buffer.withUnsafeMutableBytes { raw in
                pread(fd, raw.baseAddress!, min(raw.count, bytes - offset), off_t(offset))
            }
            if amount < 0 && errno == EINTR { continue }
            guard amount > 0 else { throw FileOperationFailure.sourceChanged }
            digest.update(data: Data(buffer.prefix(amount)))
            offset += amount
        }
        return Data(digest.finalize())
    }

    static func stream(_ source: Int32, to destination: Int32, bytes: Int, expected: Data,
                       cancellation: OperationCancellation, firstChunkWritten: () throws -> Void) throws {
        var digest = SHA256(), buffer = [UInt8](repeating: 0, count: 65_536), offset = 0
        while offset < bytes {
            try cancellation.check()
            let amount = buffer.withUnsafeMutableBytes { raw in
                pread(source, raw.baseAddress!, min(raw.count, bytes - offset), off_t(offset))
            }
            if amount < 0 && errno == EINTR { continue }
            guard amount > 0 else { throw FileOperationFailure.sourceChanged }
            digest.update(data: Data(buffer.prefix(amount)))
            var written = 0
            while written < amount {
                try cancellation.check()
                let sent = buffer.withUnsafeBytes { raw in
                    pwrite(destination, raw.baseAddress!.advanced(by: written), amount - written, off_t(offset + written))
                }
                if sent < 0 && errno == EINTR { continue }
                guard sent > 0 else { throw posixFailure() }
                written += sent
                cancellation.progress?.advance(bytes: Int64(sent))
            }
            if offset == 0 { try firstChunkWritten() }
            offset += amount
        }
        guard Data(digest.finalize()) == expected else { throw FileOperationFailure.sourceChanged }
    }

    static func storage(in journal: URL, create: Bool) throws -> DirectoryAnchor? {
        let profile = try DirectoryAnchor(journal.deletingLastPathComponent(), resolve: false)
        try textRequirePrivateDirectory(profile)
        var filesystem = statfs()
        guard fstatfs(profile.fd, &filesystem) == 0,
              withUnsafeBytes(of: filesystem.f_fstypename, { $0.prefix(while: { $0 != 0 }).elementsEqual("apfs".utf8) }),
              filesystem.f_flags & UInt32(MNT_LOCAL | MNT_RDONLY) == UInt32(MNT_LOCAL),
              !KnownCloudLocation.contains(profile.url),
              try profile.url.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem != true else {
            throw FileOperationFailure.unsupported
        }
        let path = profile.url.appendingPathComponent(storageName, isDirectory: true)
        var created = false
        if create {
            if mkdirat(profile.fd, storageName, 0o700) == 0 { created = true }
            else if errno != EEXIST { throw posixFailure() }
        }
        let area: DirectoryAnchor
        do { area = try profile.openDescendant(path) }
        catch let failure as FileOperationFailure where failure == .notFound && !create { return nil }
        try textRequirePrivateDirectory(area)
        let marker: Data?
        do { marker = try OperationJournal.read(name: storageMarker, anchor: area) }
        catch let failure as FileOperationFailure where failure == .notFound { marker = nil }
        if marker == nil, created {
            // An existing unmarked directory is foreign; only an empty directory
            // made by this invocation can acquire this namespace marker.
            guard try GroupedCopyFilesystemEvidence.children(in: area, cancellation: .init(), limit: 1).isEmpty else {
                throw FileOperationFailure.recoveryUncertain
            }
            try OperationJournal.writeExclusive(markerValue, name: storageMarker, anchor: area)
        } else if marker != markerValue { throw FileOperationFailure.recoveryUncertain }
        try textRequirePrivateDirectory(area)
        return area
    }

    static func intent(_ id: UUID, in receipt: DirectoryAnchor) throws -> Intent? {
        let data: Data
        do { data = try OperationJournal.read(name: "intent.json", anchor: receipt) }
        catch let failure as FileOperationFailure where failure == .notFound { return nil }
        guard data.count <= 8_192 else { throw FileOperationFailure.recoveryUncertain }
        let value = try JSONDecoder().decode(Intent.self, from: data)
        try OperationJournal.validateLocation(value.source)
        try OperationJournal.validateLocation(value.destination)
        guard value.version == 1, value.id == id, value.source.isFileURL, value.destination.isFileURL,
              value.source.path.hasPrefix("/"), value.destination.path.hasPrefix("/"),
              value.sourceParent.isDirectory, value.targetParent.isDirectory,
              value.sourceEntry.type == S_IFREG, value.bytes >= 0, value.bytes <= maximumBytes,
              value.sourceEntry.size == off_t(value.bytes), value.sha256.count == 32 else {
            throw FileOperationFailure.recoveryUncertain
        }
        try validateOutputName(value.destination.lastPathComponent)
        return value
    }

    static func receipt(_ id: UUID, in storage: DirectoryAnchor) throws -> DirectoryAnchor {
        let name = receiptPrefix + id.uuidString
        let area = try storage.openDescendant(storage.url.appendingPathComponent(name, isDirectory: true))
        try textRequirePrivateDirectory(area)
        guard try OperationJournal.read(name: ".traverse-text-owner", anchor: area) == Data(id.uuidString.utf8) else {
            throw FileOperationFailure.recoveryUncertain
        }
        return area
    }

    static func receiptNames(in storage: DirectoryAnchor, cancellation: OperationCancellation) throws -> [String] {
        let names = try GroupedCopyFilesystemEvidence.children(in: storage, cancellation: cancellation,
                                                               limit: maximumStorageEntries)
        guard names.contains(storageMarker) else { throw FileOperationFailure.recoveryUncertain }
        for name in names where name != storageMarker {
            guard PrivateReceiptDirectory.identifier(in: name, prefix: receiptPrefix) != nil
                    || PrivateReceiptDirectory.identifier(in: name, prefix: retiredPrefix) != nil else {
                throw FileOperationFailure.recoveryUncertain
            }
        }
        return names.filter { $0 != storageMarker }
    }

    static func ensureNoPendingDestination(_ destination: URL, parent: DirectoryAnchor,
                                           in storage: DirectoryAnchor, cancellation: OperationCancellation) throws {
        let names = try receiptNames(in: storage, cancellation: cancellation)
        let active = names.filter { $0.hasPrefix(receiptPrefix) }
        var remaining = names.count + 1
        for name in names where name.hasPrefix(retiredPrefix) {
            try cancellation.check()
            if (try? receiptDirectory.removeRetired(name, in: storage)) != nil { remaining -= 1 }
        }
        guard active.count < maximumReceipts, remaining < maximumStorageEntries else {
            throw FileOperationFailure.recoveryUncertain
        }
        for name in active {
            try cancellation.check()
            guard let id = PrivateReceiptDirectory.identifier(in: name, prefix: receiptPrefix) else {
                throw FileOperationFailure.recoveryUncertain
            }
            let record = try receipt(id, in: storage)
            let report = try review(id, in: record)
            if report.state == .historicallyVerified || report.state == .exclusiveConflict { continue }
            guard let saved = try intent(id, in: record) else { throw FileOperationFailure.recoveryUncertain }
            let samePath = nameKey(saved.destination.path) == nameKey(destination.path)
            let sameFolderAndName = saved.targetParent.sameObject(as: parent.identity)
                && nameKey(saved.destination.lastPathComponent) == nameKey(destination.lastPathComponent)
            if samePath || sameFolderAndName { throw FileOperationFailure.recoveryUncertain }
        }
    }

    static func review(_ id: UUID, in receipt: DirectoryAnchor) throws -> FAT32DataExportReview {
        guard let intent = try intent(id, in: receipt) else {
            return .init(id: id, intendedDestination: nil, state: .unknownIntent)
        }
        func optionalRead(_ file: String) throws -> Data? {
            do { return try OperationJournal.read(name: file, anchor: receipt) }
            catch let failure as FileOperationFailure where failure == .notFound { return nil }
        }
        let noCreate = try optionalRead("no-create.txt")
        let readback = try optionalRead("locally-verified.json")
        guard noCreate == nil || readback == nil else { throw FileOperationFailure.recoveryUncertain }
        let state: FAT32DataExportReview.State
        if let noCreate {
            guard noCreate == Data("EEXIST\n".utf8) else { throw FileOperationFailure.recoveryUncertain }
            state = .exclusiveConflict
        } else if let readback {
            guard readback.count <= 4_096,
                  let proof = try? JSONDecoder().decode(LocalReadback.self, from: readback),
                  proof.entry.type == S_IFREG, proof.entry.size == off_t(intent.bytes),
                  proof.bytes == intent.bytes, proof.sha256 == intent.sha256 else {
                throw FileOperationFailure.recoveryUncertain
            }
            state = .historicallyVerified
        } else { state = .unsettled }
        return .init(id: id, intendedDestination: intent.destination, state: state)
    }
}

extension RecoverableFileOperations {
    /// Generated APFS admission is marker-bound and cannot reach a user FAT
    /// volume. Native-FAT admission has no callable entry point in this slice.
    internal func prepareFAT32DataExport(source: URL, selected: EntrySnapshot,
                                        destinationDirectory: URL, name: String,
                                        admission: FAT32DataExportAdmission,
                                        retaining access: (any Sendable)? = nil) async throws -> FAT32DataExportPlan {
        try FAT32DataExport.validateOutputName(name)
        return try await worker(preventingMaterialization: true) { cancellation in
            defer { withExtendedLifetime(access) {} }
            try cancellation.check()
            let sourceParent = try FAT32DataExport.openSourceParent(source)
            let destination = destinationDirectory.appendingPathComponent(name)
            let target = try FAT32DataExport.openTarget(destinationDirectory, admission: admission,
                                                        source: source, journal: self.directory)
            let protection = try HistoryProtection(self.directory, cancellation: cancellation,
                                                   protecting: self.protectedLocations)
            try protection.requireEntry(parent: sourceParent, name: source.lastPathComponent, snapshot: selected)
            try protection.requireEntry(parent: target, name: name)
            try FAT32DataExport.namespace(target, name: name, cancellation: cancellation)
            let evidence = try LocalTextComparisonRead.withRegularFile(at: source, within: sourceParent,
                expecting: selected, requiresUnquarantinedSource: true,
                checkCancellation: cancellation.check) { fd in
                    try FAT32DataExport.sourceEvidence(fd, url: source, parent: sourceParent, admission: admission)
                }
            return FAT32DataExportPlan(id: UUID(), source: source, destination: destination,
                sourceParent: sourceParent.identity, targetParent: target.identity, sourceEvidence: evidence,
                admission: admission, engine: self.continuationSession)
        }
    }

    internal func performFAT32DataExport(_ plan: FAT32DataExportPlan,
                                        progress: (@Sendable (OperationProgress) -> Void)? = nil,
                                        retaining access: (any Sendable)? = nil) async throws -> FAT32DataExportOutcome {
        let reporter = OperationProgressReporter(jobID: plan.id, callback: progress)
        do {
            let outcome = try await worker(progress: reporter, preventingMaterialization: true) { cancellation in
                defer { withExtendedLifetime(access) {} }
                guard plan.engine == self.continuationSession, plan.claim.claim() else {
                    throw FileOperationFailure.invalidRequest
                }
                return try self.performFAT32DataExportOnWorker(plan, cancellation: cancellation)
            }
            if case .locallyVerified = outcome { reporter.finish(success: true) }
            else { reporter.finish(success: false) }
            return outcome
        } catch {
            reporter.finish(success: false)
            throw error
        }
    }

    private func performFAT32DataExportOnWorker(_ plan: FAT32DataExportPlan,
                                                cancellation: OperationCancellation) throws -> FAT32DataExportOutcome {
        try cancellation.check()
        let sourceParent = try FAT32DataExport.openSourceParent(plan.source, expecting: plan.sourceParent)
        let target = try FAT32DataExport.openTarget(plan.destination.deletingLastPathComponent(),
            expecting: plan.targetParent, admission: plan.admission, source: plan.source, journal: directory)
        let name = plan.destination.lastPathComponent
        try FAT32DataExport.validateOutputName(name)
        let protection = try HistoryProtection(directory, cancellation: cancellation, protecting: protectedLocations)
        try protection.requireEntry(parent: sourceParent, name: plan.source.lastPathComponent,
                                    snapshot: plan.sourceEvidence.entry)
        try protection.requireEntry(parent: target, name: name)
        try FAT32DataExport.namespace(target, name: name, cancellation: cancellation)
        guard let storage = try FAT32DataExport.storage(in: directory, create: true) else {
            throw FileOperationFailure.recoveryUncertain
        }
        try FAT32DataExport.ensureNoPendingDestination(plan.destination, parent: target,
                                                       in: storage, cancellation: cancellation)
        var submitted = false
        do {
            return try LocalTextComparisonRead.withRegularFile(at: plan.source, within: sourceParent,
                expecting: plan.sourceEvidence.entry, requiresUnquarantinedSource: true,
                // After the one final-name submission, the worker still drains
                // and reports its result even if Stop arrives during return.
                checkCancellation: { if !submitted { try cancellation.check() } }) { sourceFD in
                    guard try FAT32DataExport.sourceEvidence(sourceFD, url: plan.source, parent: sourceParent, admission: plan.admission)
                        == plan.sourceEvidence else { throw FileOperationFailure.sourceChanged }
                    let expected = try FAT32DataExport.hash(sourceFD, bytes: plan.sourceEvidence.bytes,
                                                            cancellation: cancellation)
                    guard try FAT32DataExport.sourceEvidence(sourceFD, url: plan.source, parent: sourceParent, admission: plan.admission)
                        == plan.sourceEvidence else { throw FileOperationFailure.sourceChanged }
                    try FAT32DataExport.namespace(target, name: name, cancellation: cancellation)
                    let id = plan.id
                    let receipt = try textCreatePrivateDirectory(parent: storage,
                        name: FAT32DataExport.receiptPrefix + id.uuidString, owner: id)
                    let intent = FAT32DataExport.Intent(version: 1, id: id, source: plan.source,
                        destination: plan.destination, sourceParent: plan.sourceParent,
                        targetParent: plan.targetParent, sourceEntry: plan.sourceEvidence.entry,
                        bytes: plan.sourceEvidence.bytes, sha256: expected)
                    try OperationJournal.writeExclusive(try JSONEncoder().encode(intent), name: "intent.json", anchor: receipt)
                    try sourceParent.validate(); try target.validate(); try receipt.validate()
                    try FAT32DataExport.namespace(target, name: name, cancellation: cancellation)
                    guard try FAT32DataExport.sourceEvidence(sourceFD, url: plan.source, parent: sourceParent, admission: plan.admission)
                        == plan.sourceEvidence else { throw FileOperationFailure.sourceChanged }
                    try cancellation.check()
                    try self.hooks.fat32DataExportBoundary?(.beforeExclusiveCreate(plan.destination))
                    // The only final-name creation in this route. A failed call
                    // is never retried; later output is never automatically unlinked.
                    submitted = true
                    let outputFD = openat(target.fd, name,
                        O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                    if outputFD < 0 {
                        let code = errno
                        if code == EEXIST {
                            do {
                                try OperationJournal.writeExclusive(Data("EEXIST\n".utf8),
                                                                    name: "no-create.txt", anchor: receipt)
                                return .occupied(id: id, destination: plan.destination)
                            } catch { return .needsReview(id: id, intendedDestination: plan.destination) }
                        }
                        return .needsReview(id: id, intendedDestination: plan.destination)
                    }
                    defer { close(outputFD) }
                    do {
                        let initial = try EntrySnapshot(fd: outputFD)
                        let initialMarks = try FAT32DataExport.outputSecurity(outputFD)
                        guard initial.type == S_IFREG, initial.size == 0, initial.device == target.device,
                              try EntrySnapshot(parent: target.fd, name: name).sameObject(as: initial) else {
                            throw FileOperationFailure.destinationChanged
                        }
                        cancellation.progress?.begin(.copying, source: plan.source, destination: plan.destination,
                                                     count: 1, bytes: Int64(plan.sourceEvidence.bytes), items: 1)
                        try FAT32DataExport.stream(sourceFD, to: outputFD, bytes: plan.sourceEvidence.bytes,
                                                   expected: expected, cancellation: cancellation) {
                            try self.hooks.fat32DataExportBoundary?(.firstChunkWritten)
                        }
                        guard try FAT32DataExport.sourceEvidence(sourceFD, url: plan.source, parent: sourceParent, admission: plan.admission)
                            == plan.sourceEvidence else { throw FileOperationFailure.sourceChanged }
                        cancellation.progress?.transition(.verifying)
                        guard fsync(outputFD) == 0 else { throw posixFailure() }
                        let readback = try FAT32DataExport.hash(outputFD, bytes: plan.sourceEvidence.bytes,
                                                                 cancellation: cancellation)
                        let installed = try EntrySnapshot(fd: outputFD)
                        guard readback == expected, installed.sameObject(as: initial),
                              installed.size == off_t(plan.sourceEvidence.bytes),
                              try FAT32DataExport.outputSecurity(outputFD) == initialMarks else {
                            throw FileOperationFailure.copyContentMismatch
                        }
                        try FAT32DataExport.namespace(target, name: name, cancellation: cancellation,
                                                     expectingCreated: installed)
                        try FAT32DataExport.requireNoPublicOutputMark(plan.destination, parent: target,
                            name: name, held: installed)
                        guard try FAT32DataExport.outputSecurity(outputFD) == initialMarks else {
                            throw FileOperationFailure.copyMetadataMismatch
                        }
                        cancellation.progress?.transition(.syncing)
                        try syncDirectory(target)
                        try target.validate(); try receipt.validate(); try sourceParent.validate()
                        guard try EntrySnapshot(parent: target.fd, name: name) == installed,
                              try FAT32DataExport.sourceEvidence(sourceFD, url: plan.source, parent: sourceParent, admission: plan.admission)
                                  == plan.sourceEvidence else { throw FileOperationFailure.destinationChanged }
                        guard try EntrySnapshot(fd: outputFD) == installed,
                              try FAT32DataExport.hash(outputFD, bytes: plan.sourceEvidence.bytes,
                                                       cancellation: cancellation) == expected,
                              try FAT32DataExport.outputSecurity(outputFD) == initialMarks else {
                            throw FileOperationFailure.copyContentMismatch
                        }
                        try FAT32DataExport.requireNoPublicOutputMark(plan.destination, parent: target,
                            name: name, held: installed)
                        try FAT32DataExport.namespace(target, name: name, cancellation: cancellation,
                                                     expectingCreated: installed)
                        try cancellation.check()
                        let proof = FAT32DataExport.LocalReadback(entry: installed,
                            bytes: plan.sourceEvidence.bytes, sha256: readback)
                        try OperationJournal.writeExclusive(try JSONEncoder().encode(proof),
                                                            name: "locally-verified.json", anchor: receipt)
                        try self.hooks.fat32DataExportBoundary?(.afterReadbackRecorded(plan.destination))
                        try target.validate()
                        guard try EntrySnapshot(parent: target.fd, name: name) == installed,
                              try EntrySnapshot(fd: outputFD) == installed,
                              try FAT32DataExport.outputSecurity(outputFD) == initialMarks else {
                            throw FileOperationFailure.destinationChanged
                        }
                        try FAT32DataExport.requireNoPublicOutputMark(plan.destination, parent: target,
                            name: name, held: installed)
                        try FAT32DataExport.namespace(target, name: name, cancellation: cancellation,
                                                     expectingCreated: installed)
                        return .locallyVerified(id: id, destination: plan.destination)
                    } catch { return .needsReview(id: id, intendedDestination: plan.destination) }
                }
        } catch {
            if submitted { return .needsReview(id: plan.id, intendedDestination: plan.destination) }
            throw error
        }
    }

    /// Local custody only: a historical success marker grants no current FAT
    /// identity, automatic cleanup, retry, or Undo.
    internal func pendingFAT32DataExports() async throws -> [FAT32DataExportReview] {
        try await worker(preventingMaterialization: true) { cancellation in
            guard let storage = try FAT32DataExport.storage(in: self.directory, create: false) else { return [] }
            let names = try FAT32DataExport.receiptNames(in: storage, cancellation: cancellation)
            return try names.sorted().map { name in
                try cancellation.check()
                if let id = PrivateReceiptDirectory.identifier(in: name, prefix: FAT32DataExport.retiredPrefix) {
                    return .init(id: id, intendedDestination: nil, state: .retired)
                }
                guard let id = PrivateReceiptDirectory.identifier(in: name, prefix: FAT32DataExport.receiptPrefix) else {
                    throw FileOperationFailure.recoveryUncertain
                }
                let receipt = try FAT32DataExport.receipt(id, in: storage)
                return try FAT32DataExport.review(id, in: receipt)
            }
        }
    }

    internal func clearFAT32DataExportRecord(_ review: FAT32DataExportReview) async throws {
        guard review.state != .unsettled else { throw FileOperationFailure.recoveryUncertain }
        try await worker(preventingMaterialization: true) { cancellation in
            try cancellation.check()
            guard let storage = try FAT32DataExport.storage(in: self.directory, create: false) else {
                throw FileOperationFailure.notFound
            }
            let directory = FAT32DataExport.receiptDirectory
            if review.state == .retired {
                try directory.removeRetired(FAT32DataExport.retiredPrefix + review.id.uuidString, in: storage)
                return
            }
            let receipt = try FAT32DataExport.receipt(review.id, in: storage)
            let current = try FAT32DataExport.review(review.id, in: receipt)
            guard current.state == review.state && current.intendedDestination == review.intendedDestination else {
                throw FileOperationFailure.recoveryUncertain
            }
            try directory.retire(receipt, in: storage, id: review.id)
        }
    }
}
