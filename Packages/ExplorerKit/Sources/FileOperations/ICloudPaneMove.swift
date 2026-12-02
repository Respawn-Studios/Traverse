import Darwin
import ExplorerCore
import Foundation

@_spi(ApplicationOwnership)
public struct ICloudPaneMoveSelection: Sendable {
    fileprivate let source: ICloudTextCopyFolder
    fileprivate let destination: ICloudTextCopyFolder
    fileprivate let intent: ICloudPaneMoveIntent
    fileprivate let claim = TextPlanClaimV2()
    public var name: String { intent.file.entry.name }
    public var sourceURL: URL { intent.source.appendingPathComponent(name) }
    public var destinationURL: URL { intent.destination.appendingPathComponent(name) }
}

@_spi(ApplicationOwnership)
public enum ICloudPaneMoveOutcome: Equatable, Sendable {
    case movedLocally(URL, privateReviewPending: Bool)
    case notMovedNeedsReview(UUID)
    case needsReview(UUID)
}

@_spi(ApplicationOwnership)
public struct ICloudPaneMoveReview: Equatable, Sendable {
    public enum State: Equatable, Sendable { case notMoved, atSource, atDestination, uncertain, retirementPending }
    public let id: UUID
    public let name: String?
    public let source: String?
    public let destination: String?
    public let state: State
    public var canRetire: Bool { state != .uncertain }
}

internal struct ICloudPaneMoveAdmission: Sendable {
    let resident: ICloudResidentAdmission
    let isUnshared: @Sendable (URL) throws -> Bool

    static let native = Self(resident: .native, isUnshared: { url in
        let values = try url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemIsSharedKey])
        return values.isUbiquitousItem == true && values.ubiquitousItemIsShared == false
    })

    func checkFolder(_ folder: DirectoryAnchor) throws {
        let value = try EntrySnapshot(fd: folder.fd)
        try folder.validate()
        guard try resident.folder(folder.url), try isUnshared(folder.url),
              try EntrySnapshot(fd: folder.fd).sameObject(as: value) else { throw FileOperationFailure.unsupported }
        try folder.validate()
    }
}

private struct ICloudPaneMoveIntent: Codable, Sendable {
    let version: Int
    let root: URL
    let rootIdentity: EntrySnapshot
    let source: URL
    let sourceIdentity: EntrySnapshot
    let destination: URL
    let destinationIdentity: EntrySnapshot
    let volume: NativeRenameVolume
    let file: ICloudResidentFile
    let security: ICloudRelocationMetadata

    static func isOneFolderFromRoot(_ folder: URL, root: URL) -> Bool {
        OperationJournal.sameURLRepresentation(folder, root)
            || OperationJournal.sameURLRepresentation(folder.deletingLastPathComponent(), root)
    }

    func validate() throws {
        for location in [root, source, destination] { try OperationJournal.validateLocation(location) }
        try volume.validateRepresentation()
        try file.entry.validateRepresentation()
        guard version == 1, !OperationJournal.sameURLRepresentation(source, destination),
              Self.isOneFolderFromRoot(source, root: root), Self.isOneFolderFromRoot(destination, root: root),
              [rootIdentity, sourceIdentity, destinationIdentity].allSatisfy({ $0.isDirectory && $0.device == volume.device }),
              file.entry.identity.type == S_IFREG, file.entry.identity.device == volume.device,
              file.entry.parentID == sourceIdentity.inode, file.entry.identity.mode & 0o7777 == 0o600,
              file.owner == geteuid(), file.flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0 else {
            throw FileOperationFailure.recoveryUncertain
        }
    }

    func matches(_ folder: ICloudTextCopyFolder) -> Bool {
        OperationJournal.sameURLRepresentation(root, folder.rootURL)
            && [root, source, destination].contains { OperationJournal.sameURLRepresentation($0, folder.url) }
    }

    func overlaps(_ other: Self) -> Bool {
        let sameVolume = volume.uuid == other.volume.uuid
        if sameVolume, Self.samePersistentObject(file.entry.identity, other.file.entry.identity) { return true }
        guard file.entry.name.caseInsensitiveCompare(other.file.entry.name) == .orderedSame else { return false }
        if [source, destination].contains(where: { endpoint in
            [other.source, other.destination].contains { OperationJournal.sameURLRepresentation(endpoint, $0) }
        }) { return true }
        guard sameVolume else { return false }
        return [sourceIdentity, destinationIdentity].contains { endpoint in
            [other.sourceIdentity, other.destinationIdentity].contains { Self.samePersistentObject(endpoint, $0) }
        }
    }

    static func samePersistentObject(_ first: EntrySnapshot, _ second: EntrySnapshot) -> Bool {
        first.inode == second.inode && first.type == second.type
            && first.birthSeconds == second.birthSeconds && first.birthNanos == second.birthNanos
    }
}

extension RecoverableFileOperations {
    @_spi(ApplicationOwnership)
    public func observeICloudPaneMove(_ row: FileEntry, from source: ICloudTextCopyFolder, to destination: ICloudTextCopyFolder,
                                     retaining access: (any Sendable)? = nil) async throws -> ICloudPaneMoveSelection {
        try await observeICloudPaneMove(row, from: source, to: destination, retaining: access, admitting: .native)
    }

    internal func observeICloudPaneMove(_ row: FileEntry, from source: ICloudTextCopyFolder, to destination: ICloudTextCopyFolder,
                                       retaining access: (any Sendable)? = nil, admitting admission: ICloudPaneMoveAdmission)
        async throws -> ICloudPaneMoveSelection {
        guard source.engine == continuationSession, source.supportsPaneMove(to: destination), source.url != destination.url,
              row.kind == .file, row.listedIdentity != nil, !row.isDataless,
              row.url.lastPathComponent.utf8.elementsEqual(row.name.utf8),
              OperationJournal.sameURLRepresentation(row.url.deletingLastPathComponent(), source.url) else {
            throw FileOperationFailure.invalidRequest
        }
        return try await worker(preventingMaterialization: true) { cancellation in
            defer { withExtendedLifetime(access) {} }
            let origin = try source.openCurrent(admittedBy: admission.resident.folder)
            let target = try destination.openCurrent(admittedBy: admission.resident.folder)
            let root = try DirectoryAnchor(source.rootURL, resolve: false)
            guard root.identity.sameObject(as: source.rootIdentity), let volume = try NativeRenameVolume.qualified(in: origin),
                  !origin.identity.sameObject(as: target.identity) else { throw FileOperationFailure.destinationChanged }
            try volume.validate(in: target)
            try admission.checkFolder(root)
            try admission.checkFolder(origin)
            try admission.checkFolder(target)
            let file = try ICloudResidentFile.observe(row, in: origin)
            guard file.owner == geteuid(), file.entry.identity.mode & 0o7777 == 0o600 else {
                throw FileOperationFailure.unsupported
            }
            let pin = try pinEntry(parent: origin.fd, name: row.name, matching: file.entry.identity)
            defer { close(pin) }
            let security = try Self.checkedMoveFile(file, parent: origin, pin: pin, requireResident: true, admission: admission)
            try requireAbsent(row.name, in: target.fd)
            try cancellation.check()
            let intent = ICloudPaneMoveIntent(version: 1, root: root.url, rootIdentity: root.identity,
                source: origin.url, sourceIdentity: origin.identity, destination: target.url, destinationIdentity: target.identity,
                volume: volume, file: file, security: security)
            try intent.validate()
            return .init(source: source, destination: destination, intent: intent)
        }
    }

    @_spi(ApplicationOwnership)
    public func moveICloudFile(_ selection: ICloudPaneMoveSelection, retaining access: (any Sendable)? = nil) async throws -> ICloudPaneMoveOutcome {
        try await moveICloudFile(selection, retaining: access, admitting: .native)
    }

    internal func moveICloudFile(_ selection: ICloudPaneMoveSelection, retaining access: (any Sendable)? = nil,
                               admitting admission: ICloudPaneMoveAdmission) async throws -> ICloudPaneMoveOutcome {
        guard selection.source.engine == continuationSession else { throw FileOperationFailure.invalidRequest }
        let coordination = ICloudFileCoordination()
        return try await withTaskCancellationHandler {
            try await worker(preventingMaterialization: true) { cancellation in
                defer { withExtendedLifetime(access) {} }
                guard selection.claim.claim() else { throw FileOperationFailure.invalidRequest }
                return try self.performICloudPaneMove(selection, coordinator: coordination.native, admission: admission,
                    cancellation: cancellation)
            }
        } onCancel: { coordination.cancel() }
    }

    private func performICloudPaneMove(_ selection: ICloudPaneMoveSelection, coordinator: NSFileCoordinator,
                                     admission: ICloudPaneMoveAdmission, cancellation: OperationCancellation) throws -> ICloudPaneMoveOutcome {
        let intent = selection.intent, name = selection.name
        let origin = try selection.source.openCurrent(admittedBy: admission.resident.folder)
        let target = try selection.destination.openCurrent(admittedBy: admission.resident.folder)
        let root = try DirectoryAnchor(intent.root, resolve: false)
        let pin = try pinEntry(parent: origin.fd, name: name, matching: intent.file.entry.identity)
        defer { close(pin) }
        let protection = try HistoryProtection(directory, cancellation: cancellation, protecting: protectedLocations)
        func checkBeforeMove() throws {
            try selection.source.validate(origin, admittedBy: admission.resident.folder)
            try selection.destination.validate(target, admittedBy: admission.resident.folder)
            try Self.checkMoveFolders(intent, root: root, origin: origin, target: target, admission: admission, cold: false)
            try protection.requireEntry(parent: origin, name: name, snapshot: intent.file.entry.identity)
            try protection.requireEntry(parent: target, name: name)
            guard try Self.checkedMoveFile(intent.file, parent: origin, pin: pin, requireResident: true, admission: admission) == intent.security else {
                throw FileOperationFailure.sourceChanged
            }
            try target.validate()
            try requireAbsent(name, in: target.fd)
            try origin.validate()
            guard try EntrySnapshot(parent: origin.fd, name: name) == EntrySnapshot(fd: pin) else {
                throw FileOperationFailure.sourceChanged
            }
        }
        func checkAfterMove() throws {
            try Self.checkMoveFolders(intent, root: root, origin: origin, target: target, admission: admission, cold: false)
            try requireAbsent(name, in: origin.fd)
            let installed = try ICloudResidentFile.observe(in: target, named: name)
            guard installed.preservesObject(intent.file),
                  try Self.checkedMoveFile(installed, parent: target, pin: pin, requireResident: false, admission: admission) == intent.security else {
                throw FileOperationFailure.recoveryUncertain
            }
            try origin.validate()
            try requireAbsent(name, in: origin.fd)
        }
        try checkBeforeMove()
        return try withICloudMoveCustody(creating: true, outside: root) { custody in
            guard let custody else { throw FileOperationFailure.recoveryUncertain }
            let (id, receipt) = try Self.reserveICloudMove(intent, in: custody, cancellation: cancellation)
            var submitted = false
            do {
                try coordinateICloudRelocation(from: selection.sourceURL, to: selection.destinationURL, coordinator: coordinator,
                    cancellation: cancellation) { oldURL, newURL in
                    try self.hooks.beforeExclusiveRename?(selection.sourceURL, selection.destinationURL)
                    try checkBeforeMove()
                    try cancellation.beginMutation()
                    submitted = true
                    try exclusiveRename(from: origin.fd, name: name, to: target.fd, name: name)
                    coordinator.item(at: oldURL, willMoveTo: newURL)
                    coordinator.item(at: oldURL, didMoveTo: newURL)
                    self.hooks.afterRename?()
                    try checkAfterMove()
                    try self.hooks.beforeSync?(selection.destinationURL)
                    try syncDirectory(origin)
                    try syncDirectory(target)
                    try checkAfterMove()
                }
                try checkAfterMove()
            } catch {
                if submitted { return .needsReview(id) }
                do {
                    try OperationJournal.writeExclusive(Self.iCloudMoveNoChange, name: "no-change", anchor: receipt)
                    try Self.iCloudMoveReceipts.retire(receipt, in: custody, id: id)
                } catch { return .notMovedNeedsReview(id) }
                throw error
            }
            let retired = (try? Self.iCloudMoveReceipts.retire(receipt, in: custody, id: id)) != nil
            return .movedLocally(selection.destinationURL, privateReviewPending: !retired)
        }
    }

    private static func checkedMoveFile(_ file: ICloudResidentFile, parent: DirectoryAnchor, pin: Int32,
                                        requireResident: Bool, admission: ICloudPaneMoveAdmission) throws -> ICloudRelocationMetadata {
        let name = file.entry.name, url = parent.url.appendingPathComponent(name)
        guard try ICloudResidentFile.observe(in: parent, named: name) == file,
              try EntrySnapshot(fd: pin) == file.entry.identity else { throw FileOperationFailure.sourceChanged }
        if requireResident { try file.requireCurrent(in: parent, admitting: admission.resident.currentFile) }
        guard try admission.isUnshared(url) else { throw FileOperationFailure.unsupported }
        try requireNoExtendedACL(pin, failure: .unsupported)
        let security = try ICloudRelocationMetadata(fd: pin, url: url)
        guard try ICloudResidentFile.observe(in: parent, named: name) == file,
              try EntrySnapshot(fd: pin) == file.entry.identity else { throw FileOperationFailure.sourceChanged }
        return security
    }

    private static func checkMoveFolders(_ intent: ICloudPaneMoveIntent, root: DirectoryAnchor, origin: DirectoryAnchor,
                                         target: DirectoryAnchor, admission: ICloudPaneMoveAdmission, cold: Bool) throws {
        func matches(_ observed: EntrySnapshot, _ recorded: EntrySnapshot) -> Bool {
            if !cold { return observed.sameObject(as: recorded) }
            return ICloudPaneMoveIntent.samePersistentObject(observed, recorded)
        }
        guard matches(root.identity, intent.rootIdentity), matches(origin.identity, intent.sourceIdentity),
              matches(target.identity, intent.destinationIdentity),
              let volume = try NativeRenameVolume.qualified(in: origin), cold ? volume.uuid == intent.volume.uuid : volume == intent.volume else {
            throw FileOperationFailure.destinationChanged
        }
        try volume.validate(in: root)
        try volume.validate(in: target)
        try admission.checkFolder(root)
        try admission.checkFolder(origin)
        try admission.checkFolder(target)
        try root.validate()
    }

    private static let iCloudMoveNoChange = Data("1\n".utf8)
    private static let iCloudMoveLockName = ".move-lock"
    private static let iCloudMoveReceipts = PrivateReceiptDirectory(activePrefix: ".icloud-move-",
        retiredPrefix: ".retired-icloud-move-", payloadNames: ["intent.json", "no-change"], maximumPayloadBytes: 16 << 10)

    private func withICloudMoveCustody<Value>(creating: Bool, outside root: DirectoryAnchor? = nil,
                                             _ work: (DirectoryAnchor?) throws -> Value) throws -> Value {
        let profile = try DirectoryAnchor(directory.deletingLastPathComponent(), resolve: false)
        try textRequirePrivateDirectory(profile)
        if let root, profile.contains(root) || root.contains(profile) { throw FileOperationFailure.unsupported }
        guard (!creating || root != nil), !KnownCloudLocation.contains(profile.url),
              try profile.url.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem != true,
              try NativeRenameVolume.qualified(in: profile) != nil else { throw FileOperationFailure.unsupported }
        let name = "icloud-moves"
        if creating, mkdirat(profile.fd, name, 0o700) != 0, errno != EEXIST { throw posixFailure() }
        let custody: DirectoryAnchor
        do { custody = try profile.openDescendant(profile.url.appendingPathComponent(name, isDirectory: true)) }
        catch FileOperationFailure.notFound where !creating { return try work(nil) }
        try textRequirePrivateDirectory(custody)
        let lockName = Self.iCloudMoveLockName
        let flags = O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        let fd = creating ? openat(custody.fd, lockName, flags | O_CREAT, 0o600) : openat(custody.fd, lockName, flags)
        if fd < 0, errno == ENOENT, !creating {
            // The first writer can stop between making the namespace and opening its lock.
            guard try GroupedCopyFilesystemEvidence.children(in: custody, cancellation: .init(), limit: 1).isEmpty else {
                throw FileOperationFailure.recoveryUncertain
            }
            return try work(nil)
        }
        guard fd >= 0 else { throw posixFailure() }
        defer { close(fd) }
        var stat = stat()
        guard fstat(fd, &stat) == 0, stat.st_mode == S_IFREG | 0o600, stat.st_uid == geteuid(),
              stat.st_nlink == 1, stat.st_size == 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw FileOperationFailure.unavailable
        }
        guard try EntrySnapshot(parent: custody.fd, name: lockName) == EntrySnapshot(stat) else {
            throw FileOperationFailure.recoveryUncertain
        }
        if creating {
            try hooks.beforeSync?(profile.url)
            try syncDirectory(profile)
            try syncDirectory(custody)
        }
        try profile.validate()
        try custody.validate()
        return try work(custody)
    }

    private static func iCloudMoveNames(in custody: DirectoryAnchor, cancellation: OperationCancellation) throws -> [String] {
        try GroupedCopyFilesystemEvidence.children(in: custody, cancellation: cancellation, limit: 65)
            .filter { $0 != iCloudMoveLockName }
    }

    private static func reserveICloudMove(_ intent: ICloudPaneMoveIntent, in custody: DirectoryAnchor,
                                         cancellation: OperationCancellation) throws -> (UUID, DirectoryAnchor) {
        let names = try iCloudMoveNames(in: custody, cancellation: cancellation)
        var active = 0, retained = names.count
        for name in names {
            try cancellation.check()
            if PrivateReceiptDirectory.identifier(in: name, prefix: iCloudMoveReceipts.retiredPrefix) != nil {
                if (try? iCloudMoveReceipts.removeRetired(name, in: custody)) != nil { retained -= 1 }
                continue
            }
            let (id, receipt, prior) = try readICloudMove(name, in: custody)
            if try iCloudMoveDidNotSubmit(in: receipt) {
                if (try? iCloudMoveReceipts.retire(receipt, in: custody, id: id)) != nil { retained -= 1; continue }
            } else if intent.overlaps(prior) { throw FileOperationFailure.recoveryUncertain }
            active += 1
        }
        guard active < 32, retained < 64 else { throw FileOperationFailure.outOfSpace }
        try cancellation.check()
        let data = try JSONEncoder().encode(intent)
        guard data.count <= iCloudMoveReceipts.maximumPayloadBytes else { throw FileOperationFailure.invalidRequest }
        let id = UUID(), prepared = iCloudMoveReceipts.retiredPrefix + id.uuidString
        let receipt = try textCreatePrivateDirectory(parent: custody, name: prepared, owner: id)
        try OperationJournal.writeExclusive(data, name: "intent.json", anchor: receipt)
        try custody.validate()
        guard try EntrySnapshot(parent: custody.fd, name: prepared).sameObject(as: receipt.identity) else {
            throw FileOperationFailure.recoveryUncertain
        }
        try cancellation.check()
        try exclusiveRename(from: custody.fd, name: prepared, to: custody.fd, name: iCloudMoveReceipts.activePrefix + id.uuidString)
        try syncDirectory(custody)
        let installed = try iCloudMoveReceipts.openActive(id, in: custody)
        guard installed.identity.sameObject(as: receipt.identity) else { throw FileOperationFailure.recoveryUncertain }
        return (id, installed)
    }

    private static func readICloudMove(_ name: String, in custody: DirectoryAnchor) throws -> (UUID, DirectoryAnchor, ICloudPaneMoveIntent) {
        guard let id = PrivateReceiptDirectory.identifier(in: name, prefix: iCloudMoveReceipts.activePrefix) else {
            throw FileOperationFailure.recoveryUncertain
        }
        let receipt = try iCloudMoveReceipts.openActive(id, in: custody)
        let data = try OperationJournal.readPrivateRecord(name: "intent.json", anchor: receipt, maximumBytes: iCloudMoveReceipts.maximumPayloadBytes)
        return try (id, receipt, decodeICloudMoveIntent(data))
    }

    private static func decodeICloudMoveIntent(_ data: Data) throws -> ICloudPaneMoveIntent {
        let intent = try JSONDecoder().decode(ICloudPaneMoveIntent.self, from: data)
        try intent.validate()
        return intent
    }

    private static func retiredICloudMoveMatches(_ id: UUID, in custody: DirectoryAnchor, folder: ICloudTextCopyFolder) throws -> Bool {
        guard let data = try iCloudMoveReceipts.readRetiredPayload("intent.json", for: id, in: custody) else {
            // An interrupted preparation or cleanup may leave no folder information.
            return true
        }
        return try decodeICloudMoveIntent(data).matches(folder)
    }

    private static func iCloudMoveDidNotSubmit(in receipt: DirectoryAnchor) throws -> Bool {
        let expected = iCloudMoveNoChange
        let data: Data
        do { data = try OperationJournal.readPrivateRecord(name: "no-change", anchor: receipt, maximumBytes: expected.count) }
        catch FileOperationFailure.notFound { return false }
        guard data == expected else { throw FileOperationFailure.recoveryUncertain }
        return true
    }

    /// A footer check reads only private records. Checking the actual folders
    /// is deferred until the user opens Move Activity.
    @_spi(ApplicationOwnership)
    public func hasICloudMoveReview(in folder: ICloudTextCopyFolder) async throws -> Bool {
        guard folder.engine == continuationSession else { throw FileOperationFailure.invalidRequest }
        return try await worker(preventingMaterialization: true) { cancellation in
            try self.withICloudMoveCustody(creating: false) { custody in
                guard let custody else { return false }
                return try Self.iCloudMoveNames(in: custody, cancellation: cancellation).contains { name in
                    try cancellation.check()
                    // Retired records only need private cleanup. Their explicit
                    // Review action stays available without a move warning.
                    if PrivateReceiptDirectory.identifier(in: name, prefix: Self.iCloudMoveReceipts.retiredPrefix) != nil { return false }
                    let (_, receipt, intent) = try Self.readICloudMove(name, in: custody)
                    guard intent.matches(folder) else { return false }
                    return try !Self.iCloudMoveDidNotSubmit(in: receipt)
                }
            }
        }
    }

    @_spi(ApplicationOwnership)
    public func pendingICloudMoves(in folder: ICloudTextCopyFolder, retaining access: (any Sendable)? = nil) async throws -> [ICloudPaneMoveReview] {
        try await pendingICloudMoves(in: folder, retaining: access, admission: .native)
    }

    internal func pendingICloudMoves(in folder: ICloudTextCopyFolder, retaining access: (any Sendable)? = nil,
                                     admission: ICloudPaneMoveAdmission) async throws -> [ICloudPaneMoveReview] {
        guard folder.engine == continuationSession else { throw FileOperationFailure.invalidRequest }
        return try await worker(preventingMaterialization: true) { cancellation in
            defer { withExtendedLifetime(access) {} }
            let parent = try folder.openCurrent(admittedBy: admission.resident.folder)
            let root = try DirectoryAnchor(folder.rootURL, resolve: false)
            guard root.identity.sameObject(as: folder.rootIdentity) else { throw FileOperationFailure.destinationChanged }
            return try self.withICloudMoveCustody(creating: false, outside: root) { custody in
                guard let custody else { return [] }
                return try Self.iCloudMoveNames(in: custody, cancellation: cancellation).sorted().compactMap { name in
                    try cancellation.check()
                    if let id = PrivateReceiptDirectory.identifier(in: name, prefix: Self.iCloudMoveReceipts.retiredPrefix) {
                        guard try Self.retiredICloudMoveMatches(id, in: custody, folder: folder) else { return nil }
                        return .init(id: id, name: nil, source: nil, destination: nil, state: .retirementPending)
                    }
                    let (id, receipt, intent) = try Self.readICloudMove(name, in: custody)
                    guard intent.matches(folder) else { return nil }
                    try parent.validate()
                    return try Self.reviewICloudMove(id, receipt: receipt, intent: intent, root: root, admission: admission)
                }
            }
        }
    }

    @_spi(ApplicationOwnership)
    public func retireICloudMove(_ review: ICloudPaneMoveReview, in folder: ICloudTextCopyFolder,
                                 retaining access: (any Sendable)? = nil) async throws {
        try await retireICloudMove(review, in: folder, retaining: access, admission: .native)
    }

    internal func retireICloudMove(_ review: ICloudPaneMoveReview, in folder: ICloudTextCopyFolder,
                                   retaining access: (any Sendable)? = nil, admission: ICloudPaneMoveAdmission) async throws {
        guard review.canRetire, folder.engine == continuationSession else { throw FileOperationFailure.invalidRequest }
        try await worker(preventingMaterialization: true) { cancellation in
            defer { withExtendedLifetime(access) {} }
            let parent = try folder.openCurrent(admittedBy: admission.resident.folder)
            let root = try DirectoryAnchor(folder.rootURL, resolve: false)
            guard root.identity.sameObject(as: folder.rootIdentity) else { throw FileOperationFailure.destinationChanged }
            try self.withICloudMoveCustody(creating: false, outside: root) { custody in
                guard let custody else { throw FileOperationFailure.notFound }
                if review.state == .retirementPending {
                    guard try Self.retiredICloudMoveMatches(review.id, in: custody, folder: folder) else {
                        throw FileOperationFailure.recoveryUncertain
                    }
                    try cancellation.beginMutation()
                    try Self.iCloudMoveReceipts.removeRetired(Self.iCloudMoveReceipts.retiredPrefix + review.id.uuidString, in: custody)
                    return
                }
                let (id, receipt, intent) = try Self.readICloudMove(Self.iCloudMoveReceipts.activePrefix + review.id.uuidString, in: custody)
                guard intent.matches(folder) else { throw FileOperationFailure.recoveryUncertain }
                try parent.validate()
                guard try Self.reviewICloudMove(id, receipt: receipt, intent: intent, root: root, admission: admission) == review else {
                    throw FileOperationFailure.recoveryUncertain
                }
                try cancellation.beginMutation()
                try Self.iCloudMoveReceipts.retire(receipt, in: custody, id: id)
            }
        }
    }

    private static func reviewICloudMove(_ id: UUID, receipt: DirectoryAnchor, intent: ICloudPaneMoveIntent, root: DirectoryAnchor,
                                         admission: ICloudPaneMoveAdmission) throws -> ICloudPaneMoveReview {
        let state: ICloudPaneMoveReview.State
        if try iCloudMoveDidNotSubmit(in: receipt) { state = .notMoved }
        else { state = (try? iCloudMoveLocation(intent, root: root, admission: admission)) ?? .uncertain }
        return .init(id: id, name: intent.file.entry.name, source: intent.source.lastPathComponent,
                     destination: intent.destination.lastPathComponent, state: state)
    }

    private static func iCloudMoveLocation(_ intent: ICloudPaneMoveIntent, root: DirectoryAnchor,
                                          admission: ICloudPaneMoveAdmission) throws -> ICloudPaneMoveReview.State {
        let origin = try root.openDescendant(intent.source)
        let target = try root.openDescendant(intent.destination)
        try checkMoveFolders(intent, root: root, origin: origin, target: target, admission: admission, cold: true)
        let name = intent.file.entry.name
        let old = try NativeRenameEntry.optional(parent: origin, name: name)
        let new = try NativeRenameEntry.optional(parent: target, name: name)
        let location: DirectoryAnchor, empty: DirectoryAnchor, state: ICloudPaneMoveReview.State
        switch (old, new) {
        case (.some, nil): (location, empty, state) = (origin, target, .atSource)
        case (nil, .some): (location, empty, state) = (target, origin, .atDestination)
        default: return .uncertain
        }
        let current = try ICloudResidentFile.observe(in: location, named: name)
        guard current.preservesObject(intent.file, onVerifiedRemount: true) else { return .uncertain }
        let pin = try pinEntry(parent: location.fd, name: name, matching: current.entry.identity)
        defer { close(pin) }
        guard try checkedMoveFile(current, parent: location, pin: pin, requireResident: false, admission: admission) == intent.security else {
            return .uncertain
        }
        try root.validate()
        try empty.validate()
        try requireAbsent(name, in: empty.fd)
        return state
    }
}
