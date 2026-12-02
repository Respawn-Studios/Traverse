import Darwin
import ExplorerCore
import Foundation

/// One freshly observed, resident name in a selected writable iCloud folder.
@_spi(ApplicationOwnership)
public struct ICloudRenameSelection: Sendable {
    public var name: String { object.entry.name }
    public var url: URL { folder.url.appendingPathComponent(name, isDirectory: isFolder) }
    public var isFolder: Bool { object.entry.identity.isDirectory }
    fileprivate let folder: ICloudTextCopyFolder
    fileprivate let object: ICloudRenameObject
    fileprivate let volume: NativeRenameVolume
    fileprivate let claim = TextPlanClaimV2()

    public func issue(with newName: String) -> String? {
        iCloudRenameNameIssue(newName, replacing: name, isFolder: isFolder)
    }
}

private func iCloudRenameNameIssue(_ newName: String, replacing name: String, isFolder: Bool) -> String? {
    guard (try? validateName(newName)) != nil else { return isFolder ? "Enter a valid folder name." : "Enter a valid file name." }
    guard newName.caseInsensitiveCompare(name) != .orderedSame else { return "Choose a distinct new name." }
    guard isFolder || (name as NSString).pathExtension.utf8.elementsEqual((newName as NSString).pathExtension.utf8) else {
        return "Keep the existing file extension."
    }
    return nil
}

@_spi(ApplicationOwnership)
public enum ICloudRenameOutcome: Sendable, Equatable {
    case renamedLocally(URL, privateReviewPending: Bool)
    case notRenamedNeedsReview(UUID)
    case needsReview(UUID)
}

@_spi(ApplicationOwnership)
public struct ICloudRenameReview: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        case interruptedPreparation, didNotRename, atOriginalName, atNewName, uncertain, retirementPending
    }
    public let id: UUID
    public let originalName: String?
    public let intendedName: String?
    public let state: State
    public var canRetire: Bool { state != .uncertain }
}

internal struct ICloudResidentAdmission: Sendable {
    let folder: ICloudTextCopyFolder.NativeAdmission
    let currentFile: @Sendable (URL) throws -> Bool
    let emptyFolder: @Sendable (URL) throws -> Bool

    init(folder: @escaping ICloudTextCopyFolder.NativeAdmission, currentFile: @escaping @Sendable (URL) throws -> Bool,
         emptyFolder: @escaping @Sendable (URL) throws -> Bool = ICloudEmptyFolderRename.nativeAdmission) {
        self.folder = folder
        self.currentFile = currentFile
        self.emptyFolder = emptyFolder
    }

    static let native = Self(folder: ICloudTextCopyFolder.nativeAdmission, currentFile: ICloudResidentFile.nativeCurrent)
}

private enum ICloudRenameObject: Sendable {
    case file(ICloudResidentFile)
    case emptyFolder(ICloudEmptyFolderRename)

    var entry: NativeRenameEntry {
        switch self { case .file(let file): file.entry; case .emptyFolder(let folder): folder.entry }
    }

    func requireCurrent(in parent: DirectoryAnchor, admitting admission: ICloudResidentAdmission,
                        cancellation: OperationCancellation) throws {
        switch self {
        case .file(let file): try file.requireCurrent(in: parent, admitting: admission.currentFile)
        case .emptyFolder(let folder):
            try folder.requireCurrent(in: parent, admitting: admission.emptyFolder, cancellation: cancellation)
        }
    }

    func isUnchanged(in parent: DirectoryAnchor, cancellation: OperationCancellation) throws -> Bool {
        switch self {
        case .file(let file):
            try ICloudResidentFile.observe(in: parent, named: entry.name) == file
        case .emptyFolder(let folder):
            try ICloudEmptyFolderRename.observe(in: parent, named: entry.name, cancellation: cancellation) == folder
        }
    }

    func verifyInstalled(in parent: DirectoryAnchor, name: String, pin: Int32, cancellation: OperationCancellation) throws {
        let installed: EntrySnapshot
        switch self {
        case .file(let file):
            let current = try ICloudResidentFile.observe(in: parent, named: name)
            guard current.preservesFile(file) else { throw FileOperationFailure.recoveryUncertain }
            installed = current.entry.identity
        case .emptyFolder(let folder):
            let current = try ICloudEmptyFolderRename.observe(in: parent, named: name, cancellation: cancellation)
            guard current.preservesFolder(folder) else { throw FileOperationFailure.recoveryUncertain }
            installed = current.entry.identity
        }
        guard try EntrySnapshot(fd: pin) == installed else { throw FileOperationFailure.recoveryUncertain }
    }
}

internal struct ICloudRelocationMetadata: Codable, Equatable, Sendable {
    let metadata: RevisionDigest
    let security: RevisionDigest
    let hasPublicQuarantine: Bool

    init(fd: Int32, url: URL) throws {
        let facts = try TextNativeMetadataV2(fd)
        metadata = facts.plain
        security = facts.security
        let fresh = URL(fileURLWithPath: url.path, isDirectory: url.hasDirectoryPath)
        hasPublicQuarantine = try fresh.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil
    }
}

/// A native spelling and exact local revision of one regular iCloud file.
/// Used by checked rename and read-only snapshot operations.
internal struct ICloudResidentFile: Codable, Equatable, Sendable {
    let entry: NativeRenameEntry
    let flags: UInt32
    let owner: uid_t
    let group: gid_t

    static func nativeCurrent(_ url: URL) throws -> Bool {
        let values = try url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemIsExcludedFromSyncKey,
            .ubiquitousItemDownloadingStatusKey, .ubiquitousItemHasUnresolvedConflictsKey, .isAliasFileKey, .isPackageKey])
        return values.isUbiquitousItem == true && values.ubiquitousItemIsExcludedFromSync == false
            && values.ubiquitousItemDownloadingStatus == .current && values.ubiquitousItemHasUnresolvedConflicts == false
            && values.isAliasFile == false && values.isPackage == false
    }

    static func facts(in parent: DirectoryAnchor, named name: String) throws -> stat {
        try validateName(name)
        try parent.validate()
        var facts = stat()
        guard fstatat(parent.fd, name, &facts, AT_SYMLINK_NOFOLLOW) == 0 else { throw posixFailure() }
        guard facts.st_mode & S_IFMT == S_IFREG, facts.st_dev == parent.identity.device, facts.st_nlink == 1,
              facts.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0 else { throw FileOperationFailure.unsupported }
        return facts
    }

    static func observe(in parent: DirectoryAnchor, named name: String) throws -> Self {
        let facts = try facts(in: parent, named: name)
        let entry = try NativeRenameEntry.observe(parent: parent, name: name)
        guard entry.identity == EntrySnapshot(facts), entry.nameBytes.elementsEqual(name.utf8) else {
            throw FileOperationFailure.sourceChanged
        }
        return Self(entry: entry, flags: facts.st_flags, owner: facts.st_uid, group: facts.st_gid)
    }

    static func observe(_ row: FileEntry, in parent: DirectoryAnchor) throws -> Self {
        let listed = try facts(in: parent, named: row.name)
        let revision = try observe(in: parent, named: row.name)
        guard revision.entry.identity == EntrySnapshot(listed), row.matchesListedFile(listed) else {
            throw FileOperationFailure.sourceChanged
        }
        return revision
    }

    func requireCurrent(in parent: DirectoryAnchor, admitting isCurrent: (URL) throws -> Bool) throws {
        guard try Self.observe(in: parent, named: entry.name) == self else { throw FileOperationFailure.sourceChanged }
        let url = parent.url.appendingPathComponent(entry.name)
        let allowed = try isCurrent(url)
        guard try Self.observe(in: parent, named: entry.name) == self else { throw FileOperationFailure.sourceChanged }
        guard allowed else { throw FileOperationFailure.unsupported }
    }

    func preservesFile(_ previous: Self) -> Bool {
        entry.parentID == previous.entry.parentID && preservesObject(previous)
    }

    func preservesObject(_ previous: Self, onVerifiedRemount: Bool = false) -> Bool {
        let current = entry.identity, original = previous.entry.identity
        return (onVerifiedRemount || current.device == original.device) && current.inode == original.inode
            && current.type == original.type && current.birthSeconds == original.birthSeconds && current.birthNanos == original.birthNanos
            && entry.fileID == previous.entry.fileID
            && entry.linkID == previous.entry.linkID && entry.identity.mode == previous.entry.identity.mode
            && entry.identity.size == previous.entry.identity.size && entry.identity.modifiedSeconds == previous.entry.identity.modifiedSeconds
            && entry.identity.modifiedNanos == previous.entry.identity.modifiedNanos
            && owner == previous.owner && group == previous.group && flags == previous.flags
    }
}

internal func coordinateICloudRelocation(from source: URL, to destination: URL, coordinator: NSFileCoordinator,
                                        cancellation: OperationCancellation, perform: (URL, URL) throws -> Void) throws {
    try cancellation.check()
    var coordinationError: NSError?
    var work: Result<Void, Error>?
    coordinator.coordinate(writingItemAt: source, options: .forMoving, writingItemAt: destination, options: [],
                           error: &coordinationError) { oldURL, newURL in
        work = Result {
            try withoutMaterialization {
                guard OperationJournal.sameURLRepresentation(oldURL, source),
                      OperationJournal.sameURLRepresentation(newURL, destination) else { throw FileOperationFailure.destinationChanged }
                try cancellation.check()
                try perform(oldURL, newURL)
            }
        }
    }
    if let work { try work.get() }
    if let coordinationError { throw coordinationError }
    guard work != nil else { throw FileOperationFailure.unavailable }
}

private struct ICloudRenameIntent: Codable {
    let version: Int
    let root: URL
    let rootIdentity: EntrySnapshot
    let rename: JournalNameRename

    func validate() throws {
        try OperationJournal.validateLocation(root)
        try rename.validate(state: "mutating")
        let isFolder = rename.entry.identity.isDirectory
        guard (version == 1 && rename.entry.identity.type == S_IFREG || version == 2 && isFolder),
              rootIdentity.isDirectory, rootIdentity.device == rename.volume.device, rename.phase == .forwardIntent,
              iCloudRenameNameIssue(String(decoding: rename.newName, as: UTF8.self), replacing: rename.entry.name,
                  isFolder: isFolder) == nil,
              rename.parent.pathComponents.starts(with: root.pathComponents, by: { $0.utf8.elementsEqual($1.utf8) }) else {
            throw FileOperationFailure.recoveryUncertain
        }
    }
}

extension RecoverableFileOperations {
    @_spi(ApplicationOwnership)
    public func observeICloudRename(_ row: FileEntry, in folder: ICloudTextCopyFolder,
                                   retaining access: (any Sendable)? = nil) async throws -> ICloudRenameSelection {
        try await observeICloudRename(row, in: folder, retaining: access, admission: .native)
    }

    @_spi(ApplicationOwnership)
    public func observeICloudEmptyFolderRename(_ row: FileEntry, in folder: ICloudTextCopyFolder,
                                              retaining access: (any Sendable)? = nil) async throws -> ICloudRenameSelection {
        try await observeICloudRename(row, in: folder, retaining: access, admission: .native, emptyFolder: true)
    }

    internal func observeICloudRename(_ row: FileEntry, in folder: ICloudTextCopyFolder,
                                     retaining access: (any Sendable)? = nil,
                                     admission: ICloudResidentAdmission, emptyFolder: Bool = false) async throws -> ICloudRenameSelection {
        guard folder.engine == continuationSession, (emptyFolder ? row.kind == .directory : row.kind == .file),
              !row.isDataless, row.listedIdentity != nil, row.url.lastPathComponent.utf8.elementsEqual(row.name.utf8),
              OperationJournal.sameURLRepresentation(row.url.deletingLastPathComponent(), folder.url) else {
            throw FileOperationFailure.invalidRequest
        }
        return try await worker(preventingMaterialization: true) { cancellation in
            defer { withExtendedLifetime(access) {} }
            let parent = try folder.openCurrent(admittedBy: admission.folder)
            guard let volume = try NativeRenameVolume.qualified(in: parent) else { throw FileOperationFailure.sourceChanged }
            let object: ICloudRenameObject
            if emptyFolder {
                object = .emptyFolder(try ICloudEmptyFolderRename.observe(in: parent, named: row.name,
                    matching: row, cancellation: cancellation))
            } else {
                object = .file(try ICloudResidentFile.observe(row, in: parent))
            }
            try object.requireCurrent(in: parent, admitting: admission, cancellation: cancellation)
            try folder.validate(parent, admittedBy: admission.folder)
            try cancellation.check()
            return .init(folder: folder, object: object, volume: volume)
        }
    }

    @_spi(ApplicationOwnership)
    public func renameICloudFile(_ selection: ICloudRenameSelection, to newName: String,
                                retaining access: (any Sendable)? = nil) async throws -> ICloudRenameOutcome {
        try await renameICloudFile(selection, to: newName, retaining: access, admission: .native)
    }

    @_spi(ApplicationOwnership)
    public func renameICloudEmptyFolder(_ selection: ICloudRenameSelection, to newName: String,
                                       retaining access: (any Sendable)? = nil) async throws -> ICloudRenameOutcome {
        try await renameICloudEmptyFolder(selection, to: newName, retaining: access, admission: .native)
    }

    internal func renameICloudFile(_ selection: ICloudRenameSelection, to newName: String,
                                 retaining access: (any Sendable)? = nil,
                                 admission: ICloudResidentAdmission) async throws -> ICloudRenameOutcome {
        guard !selection.isFolder else { throw FileOperationFailure.invalidRequest }
        return try await renameICloudItem(selection, to: newName, retaining: access, admission: admission)
    }

    internal func renameICloudEmptyFolder(_ selection: ICloudRenameSelection, to newName: String,
                                         retaining access: (any Sendable)? = nil,
                                         admission: ICloudResidentAdmission) async throws -> ICloudRenameOutcome {
        guard selection.isFolder else { throw FileOperationFailure.invalidRequest }
        return try await renameICloudItem(selection, to: newName, retaining: access, admission: admission)
    }

    private func renameICloudItem(_ selection: ICloudRenameSelection, to newName: String,
                                  retaining access: (any Sendable)?, admission: ICloudResidentAdmission) async throws -> ICloudRenameOutcome {
        guard selection.folder.engine == continuationSession, selection.issue(with: newName) == nil else {
            throw FileOperationFailure.invalidRequest
        }
        let coordination = ICloudFileCoordination()
        return try await withTaskCancellationHandler {
            try await worker(preventingMaterialization: true) { cancellation in
                defer { withExtendedLifetime(access) {} }
                guard selection.claim.claim() else { throw FileOperationFailure.invalidRequest }
                return try self.performICloudRename(selection, to: newName, admission: admission,
                    coordinator: coordination.native, cancellation: cancellation)
            }
        } onCancel: { coordination.cancel() }
    }

    private func performICloudRename(_ selection: ICloudRenameSelection, to newName: String, admission: ICloudResidentAdmission,
                                   coordinator: NSFileCoordinator, cancellation: OperationCancellation) throws -> ICloudRenameOutcome {
        let parent = try selection.folder.openCurrent(admittedBy: admission.folder)
        let original = selection.object.entry
        let destination = parent.url.appendingPathComponent(newName, isDirectory: selection.isFolder)
        try selection.volume.validate(in: parent)
        try selection.object.requireCurrent(in: parent, admitting: admission, cancellation: cancellation)
        let protection = try HistoryProtection(directory, cancellation: cancellation, protecting: protectedLocations)
        try protection.requireEntry(parent: parent, name: selection.name, snapshot: original.identity)
        try protection.requireEntry(parent: parent, name: newName)
        try requireAbsent(newName, in: parent.fd)
        let pin = try selection.isFolder ? ICloudEmptyFolderRename.pin(original, in: parent)
            : pinEntry(parent: parent.fd, name: selection.name, matching: original.identity)
        defer { close(pin) }
        let custody = try openICloudRenameCustody(creating: true, outside: parent)
        let intent = ICloudRenameIntent(version: selection.isFolder ? 2 : 1, root: selection.folder.rootURL, rootIdentity: selection.folder.rootIdentity,
            rename: .init(protocolVersion: 1, parent: parent.url, parentIdentity: parent.identity, volume: selection.volume,
                entry: original, oldName: original.nameBytes, newName: Data(newName.utf8), phase: .forwardIntent))
        // Persist the exact intent before the coordinator can enter the mutation accessor.
        let (id, receipt) = try Self.reserveICloudRename(intent, in: custody, cancellation: cancellation)
        var submitted = false
        do {
            try coordinateICloudRename(selection, name: newName, from: parent, to: destination, pin: pin,
                admission: admission, coordinator: coordinator, cancellation: cancellation, protection: protection, submitted: &submitted)
            try OperationJournal.writeExclusive(Self.iCloudRenameAcknowledgment, name: "renamed", anchor: receipt)
            try verifyICloudRenamedItem(selection, name: newName, in: parent, pin: pin, cancellation: cancellation.draining())
        } catch {
            if submitted { return .needsReview(id) }
            do {
                try OperationJournal.writeExclusive(Self.iCloudRenameAcknowledgment, name: "no-change", anchor: receipt)
                try Self.iCloudRenameReceipts.retire(receipt, in: custody, id: id)
            } catch { return .notRenamedNeedsReview(id) }
            throw error
        }
        let retired = (try? Self.iCloudRenameReceipts.retire(receipt, in: custody, id: id)) != nil
        return .renamedLocally(destination, privateReviewPending: !retired)
    }

    private func coordinateICloudRename(_ selection: ICloudRenameSelection, name: String, from parent: DirectoryAnchor,
                                       to destination: URL, pin: Int32, admission: ICloudResidentAdmission,
                                       coordinator: NSFileCoordinator, cancellation: OperationCancellation,
                                       protection: HistoryProtection, submitted: inout Bool) throws {
        let source = selection.url
        try coordinateICloudRelocation(from: source, to: destination, coordinator: coordinator, cancellation: cancellation) { oldURL, newURL in
            try requireAbsent(name, in: parent.fd)
            try self.hooks.beforeExclusiveRename?(source, destination)
            try selection.folder.validate(parent, admittedBy: admission.folder)
            try selection.volume.validate(in: parent)
            try selection.object.requireCurrent(in: parent, admitting: admission, cancellation: cancellation)
            guard try EntrySnapshot(fd: pin) == selection.object.entry.identity else { throw FileOperationFailure.sourceChanged }
            try protection.requireEntry(parent: parent, name: selection.name)
            try protection.requireEntry(parent: parent, name: name)
            try parent.validate()
            guard try EntrySnapshot(parent: parent.fd, name: selection.name) == EntrySnapshot(fd: pin) else {
                throw FileOperationFailure.sourceChanged
            }
            try cancellation.beginMutation()
            submitted = true
            let verification = cancellation.draining()
            do { try exclusiveRename(from: parent.fd, name: selection.name, to: parent.fd, name: name) }
            catch let failure as FileOperationFailure where failure == .conflict {
                let unchanged = try selection.object.isUnchanged(in: parent, cancellation: verification)
                let occupied = try NativeRenameEntry.optional(parent: parent, name: name) != nil
                if unchanged && occupied { submitted = false }
                throw failure
            }
            coordinator.item(at: oldURL, willMoveTo: newURL)
            coordinator.item(at: oldURL, didMoveTo: newURL)
            self.hooks.afterRename?()
            try self.verifyICloudRenamedItem(selection, name: name, in: parent, pin: pin, cancellation: verification)
            try self.hooks.beforeSync?(destination)
            try syncDirectory(parent)
            try self.verifyICloudRenamedItem(selection, name: name, in: parent, pin: pin, cancellation: verification)
        }
    }

    private func verifyICloudRenamedItem(_ selection: ICloudRenameSelection, name: String, in parent: DirectoryAnchor,
                                       pin: Int32, cancellation: OperationCancellation) throws {
        try selection.volume.validate(in: parent)
        try requireAbsent(selection.name, in: parent.fd)
        try selection.object.verifyInstalled(in: parent, name: name, pin: pin, cancellation: cancellation)
        try parent.validate()
    }

    private static let iCloudRenameAcknowledgment = Data("1\n".utf8)
    private static let iCloudRenameReceipts = PrivateReceiptDirectory(activePrefix: ".icloud-rename-",
        retiredPrefix: ".retired-icloud-rename-", payloadNames: ["intent.json", "renamed", "no-change"], maximumPayloadBytes: 16 << 10)

    private func openICloudRenameCustody(creating: Bool, outside parent: DirectoryAnchor? = nil) throws -> DirectoryAnchor {
        let profile = try DirectoryAnchor(directory.deletingLastPathComponent(), resolve: false)
        try textRequirePrivateDirectory(profile)
        if let parent, profile.contains(parent) || parent.contains(profile) { throw FileOperationFailure.unsupported }
        guard (!creating || parent != nil), !KnownCloudLocation.contains(profile.url),
              try profile.url.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem != true,
              try NativeRenameVolume.qualified(in: profile) != nil else { throw FileOperationFailure.unsupported }
        try profile.validate()
        let name = "icloud-renames"
        if creating, mkdirat(profile.fd, name, 0o700) != 0, errno != EEXIST { throw posixFailure() }
        let custody = try profile.openDescendant(profile.url.appendingPathComponent(name, isDirectory: true))
        try textRequirePrivateDirectory(custody)
        if creating {
            // A receipt is durable only once the directory containing it is
            // itself durable. A previous first-use attempt may have stopped here.
            try hooks.beforeSync?(profile.url)
            try syncDirectory(profile)
            try custody.validate()
        }
        try profile.validate()
        return custody
    }

    private static func reserveICloudRename(_ intent: ICloudRenameIntent, in custody: DirectoryAnchor,
                                           cancellation: OperationCancellation) throws -> (UUID, DirectoryAnchor) {
        try intent.validate()
        let names = try GroupedCopyFilesystemEvidence.children(in: custody, cancellation: cancellation, limit: 64)
        var active = 0, retained = names.count
        for name in names {
            try cancellation.check()
            if name.hasPrefix(iCloudRenameReceipts.retiredPrefix) {
                if (try? iCloudRenameReceipts.removeRetired(name, in: custody)) != nil { retained -= 1 }
                continue
            }
            let (id, receipt, prior) = try readICloudRename(name, in: custody)
            if try iCloudRenameDidNotMove(in: receipt) {
                if (try? iCloudRenameReceipts.retire(receipt, in: custody, id: id)) != nil { retained -= 1; continue }
            }
            active += 1
            guard let prior else { continue }
            if prior.rename.volume.uuid == intent.rename.volume.uuid,
               samePersistentICloudEntry(prior.rename.entry.identity, intent.rename.entry.identity) {
                throw FileOperationFailure.recoveryUncertain
            }
            let sameParent = OperationJournal.sameURLRepresentation(prior.rename.parent, intent.rename.parent)
                || (prior.rename.volume.uuid == intent.rename.volume.uuid
                    && samePersistentICloudEntry(prior.rename.parentIdentity, intent.rename.parentIdentity))
            if sameParent, [prior.rename.source.lastPathComponent, prior.rename.destination.lastPathComponent].contains(where: { name in
                [intent.rename.source.lastPathComponent, intent.rename.destination.lastPathComponent].contains {
                    $0.caseInsensitiveCompare(name) == .orderedSame
                }
            }) { throw FileOperationFailure.recoveryUncertain }
        }
        guard active < 32, retained < 64 else { throw FileOperationFailure.outOfSpace }
        try cancellation.check()
        let data = try JSONEncoder().encode(intent)
        guard data.count <= iCloudRenameReceipts.maximumPayloadBytes else { throw FileOperationFailure.invalidRequest }
        let id = UUID()
        // Only a fully written intent becomes an active record. The existing
        // retirement path can reclaim a prepared receipt after interruption.
        let prepared = iCloudRenameReceipts.retiredPrefix + id.uuidString
        let activeName = iCloudRenameReceipts.activePrefix + id.uuidString
        let receipt = try textCreatePrivateDirectory(parent: custody, name: prepared, owner: id)
        try OperationJournal.writeExclusive(data, name: "intent.json", anchor: receipt)
        try custody.validate()
        guard try EntrySnapshot(parent: custody.fd, name: prepared).sameObject(as: receipt.identity) else {
            throw FileOperationFailure.recoveryUncertain
        }
        try cancellation.check()
        try exclusiveRename(from: custody.fd, name: prepared, to: custody.fd, name: activeName)
        try syncDirectory(custody)
        let activeReceipt = try iCloudRenameReceipts.openActive(id, in: custody)
        guard activeReceipt.identity.sameObject(as: receipt.identity) else { throw FileOperationFailure.recoveryUncertain }
        return (id, activeReceipt)
    }

    private static func readICloudRename(_ name: String, in custody: DirectoryAnchor) throws -> (UUID, DirectoryAnchor, ICloudRenameIntent?) {
        guard let id = PrivateReceiptDirectory.identifier(in: name, prefix: iCloudRenameReceipts.activePrefix) else {
            throw FileOperationFailure.recoveryUncertain
        }
        let receipt = try iCloudRenameReceipts.openActive(id, in: custody)
        let data: Data
        do { data = try OperationJournal.readPrivateRecord(name: "intent.json", anchor: receipt, maximumBytes: iCloudRenameReceipts.maximumPayloadBytes) }
        catch FileOperationFailure.notFound { return (id, receipt, nil) }
        let intent = try JSONDecoder().decode(ICloudRenameIntent.self, from: data)
        try intent.validate()
        return (id, receipt, intent)
    }

    private static func iCloudRenameDidNotMove(in receipt: DirectoryAnchor) throws -> Bool {
        let data: Data
        do { data = try OperationJournal.readPrivateRecord(name: "no-change", anchor: receipt, maximumBytes: iCloudRenameAcknowledgment.count) }
        catch FileOperationFailure.notFound { return false }
        guard data == iCloudRenameAcknowledgment else { throw FileOperationFailure.recoveryUncertain }
        try requireAbsent("renamed", in: receipt.fd)
        return true
    }

    private static func samePersistentICloudEntry(_ stored: EntrySnapshot, _ live: EntrySnapshot) -> Bool {
        stored.inode == live.inode && stored.type == live.type
            && stored.birthSeconds == live.birthSeconds && stored.birthNanos == live.birthNanos
    }

    /// This check prepares the footer only. Inspecting either live filename
    /// is reserved for an explicit request to review the rename.
    @_spi(ApplicationOwnership)
    public func hasICloudRenameReview(in folder: ICloudTextCopyFolder) async throws -> Bool {
        guard folder.engine == continuationSession else { throw FileOperationFailure.invalidRequest }
        return try await worker(preventingMaterialization: true) { cancellation in
            let custody: DirectoryAnchor
            do { custody = try self.openICloudRenameCustody(creating: false) }
            catch FileOperationFailure.notFound { return false }
            let names = try GroupedCopyFilesystemEvidence.children(in: custody, cancellation: cancellation, limit: 64)
            return try names.contains { name in
                try cancellation.check()
                if PrivateReceiptDirectory.identifier(in: name, prefix: Self.iCloudRenameReceipts.retiredPrefix) != nil { return false }
                let (_, _, intent) = try Self.readICloudRename(name, in: custody)
                return intent.map { Self.matchesICloudRenameFolder($0, folder: folder) } ?? false
            }
        }
    }

    @_spi(ApplicationOwnership)
    public func pendingICloudRenames(in folder: ICloudTextCopyFolder,
                                   retaining access: (any Sendable)? = nil) async throws -> [ICloudRenameReview] {
        try await pendingICloudRenames(in: folder, retaining: access, admission: .native)
    }

    internal func pendingICloudRenames(in folder: ICloudTextCopyFolder, retaining access: (any Sendable)? = nil,
                                      admission: ICloudResidentAdmission) async throws -> [ICloudRenameReview] {
        guard folder.engine == continuationSession else { throw FileOperationFailure.invalidRequest }
        return try await worker(preventingMaterialization: true) { cancellation in
            defer { withExtendedLifetime(access) {} }
            let parent = try folder.openCurrent(admittedBy: admission.folder)
            let custody: DirectoryAnchor
            do { custody = try self.openICloudRenameCustody(creating: false, outside: parent) }
            catch FileOperationFailure.notFound { return [] }
            let names = try GroupedCopyFilesystemEvidence.children(in: custody, cancellation: cancellation, limit: 64)
            return try names.sorted().compactMap { name in
                try cancellation.check()
                if let retired = PrivateReceiptDirectory.identifier(in: name, prefix: Self.iCloudRenameReceipts.retiredPrefix) {
                    return .init(id: retired, originalName: nil, intendedName: nil, state: .retirementPending)
                }
                let (id, record, intent) = try Self.readICloudRename(name, in: custody)
                return try Self.iCloudRenameReview(id, record: record, intent: intent, folder: folder, parent: parent)
            }
        }
    }

    @_spi(ApplicationOwnership)
    public func retireICloudRename(_ review: ICloudRenameReview, in folder: ICloudTextCopyFolder,
                                  retaining access: (any Sendable)? = nil) async throws {
        try await retireICloudRename(review, in: folder, retaining: access, admission: .native)
    }

    internal func retireICloudRename(_ review: ICloudRenameReview, in folder: ICloudTextCopyFolder,
                                     retaining access: (any Sendable)? = nil, admission: ICloudResidentAdmission) async throws {
        guard review.canRetire, folder.engine == continuationSession else { throw FileOperationFailure.invalidRequest }
        try await worker(preventingMaterialization: true) { cancellation in
            defer { withExtendedLifetime(access) {} }
            let parent = try folder.openCurrent(admittedBy: admission.folder)
            let custody = try self.openICloudRenameCustody(creating: false, outside: parent)
            if review.state == .retirementPending {
                try cancellation.check()
                try Self.iCloudRenameReceipts.removeRetired(Self.iCloudRenameReceipts.retiredPrefix + review.id.uuidString, in: custody)
                return
            }
            let (id, record, intent) = try Self.readICloudRename(Self.iCloudRenameReceipts.activePrefix + review.id.uuidString, in: custody)
            guard try Self.iCloudRenameReview(id, record: record, intent: intent, folder: folder, parent: parent) == review else {
                throw FileOperationFailure.recoveryUncertain
            }
            try cancellation.check()
            try Self.iCloudRenameReceipts.retire(record, in: custody, id: id)
        }
    }

    private static func iCloudRenameReview(_ id: UUID, record: DirectoryAnchor, intent: ICloudRenameIntent?,
                                          folder: ICloudTextCopyFolder, parent: DirectoryAnchor) throws -> ICloudRenameReview? {
        guard let intent else { return .init(id: id, originalName: nil, intendedName: nil, state: .interruptedPreparation) }
        guard matchesICloudRenameFolder(intent, folder: folder) else { return nil }
        let state: ICloudRenameReview.State
        if try iCloudRenameDidNotMove(in: record) { state = .didNotRename }
        else if let mounted = try NativeRenameVolume.qualified(in: parent), mounted.uuid == intent.rename.volume.uuid,
            samePersistentICloudEntry(intent.rootIdentity, folder.rootIdentity),
            samePersistentICloudEntry(intent.rename.parentIdentity, parent.identity),
            let location = try? intent.rename.location(in: parent, currentVolume: mounted) {
            state = location == .old ? .atOriginalName : .atNewName
        } else { state = .uncertain }
        return .init(id: id, originalName: intent.rename.source.lastPathComponent, intendedName: intent.rename.destination.lastPathComponent, state: state)
    }

    private static func matchesICloudRenameFolder(_ intent: ICloudRenameIntent, folder: ICloudTextCopyFolder) -> Bool {
        OperationJournal.sameURLRepresentation(folder.url, intent.rename.parent)
            && OperationJournal.sameURLRepresentation(folder.rootURL, intent.root)
    }
}
