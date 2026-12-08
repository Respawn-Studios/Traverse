import ExplorerCore
import FileOperations
import Foundation

@_spi(ApplicationOwnership)
public enum DropboxNewItemKind: String, Codable, Equatable, Sendable {
    case folder, textFile, uploadedFile
}

@_spi(ApplicationOwnership)
public enum DropboxStagedUploadProgress: Sendable {
    case transmitting(Int, total: Int)
    case verifying(total: Int)
}

typealias DropboxUploadProgressHandler = @MainActor @Sendable (DropboxStagedUploadProgress) -> Void

struct DropboxStagedUpload: Sendable {
    let body: ProviderStagedTransferBody
    let hash: String
}

/// One explicit local-file copy offer. Reading it cannot remove, rename,
/// materialize or overwrite the source.
@_spi(ApplicationOwnership)
public struct DropboxUploadSelection: Sendable, CustomStringConvertible, CustomReflectable {
    public static let maximumBytes = 4 << 20
    public static let maximumSingleFileBytes = 64 << 20
    static let stagedSizes = (maximumBytes + 1)...maximumSingleFileBytes
    private let source: ResidentLocalFileSource
    private let access: any Sendable
    public var name: String { source.url.lastPathComponent }
    public var byteCount: Int { source.byteCount }
    public var description: String { "<Dropbox upload selection>" }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    public static func observe(_ url: URL, excluding cloudRoots: [URL], retaining access: any Sendable,
                               matching observation: FileOperationSelection? = nil, listedRow: FileEntry? = nil,
                               allowsStagedFile: Bool = false) async throws -> Self {
        try await work {
            let maximum = allowsStagedFile ? maximumSingleFileBytes : maximumBytes
            let source = try ResidentLocalFileSource.observe(url, maximumBytes: maximum, excluding: cloudRoots,
                matching: observation, listedRow: listedRow, check: { try Task.checkCancellation() })
            return .init(source: source, access: access)
        }
    }

    func read(excluding cloudRoots: [URL]) async throws -> Data {
        guard byteCount <= Self.maximumBytes else { throw DropboxFailure.responseLimit }
        return try await Self.work {
            defer { withExtendedLifetime(access) {} }
            return try source.read(excluding: cloudRoots, requiresUnquarantinedSource: false, check: { try Task.checkCancellation() })
        }
    }

    func stage(excluding roots: [URL], into spool: ProviderTransferSpool) async throws -> DropboxStagedUpload {
        try await Self.work {
            defer { withExtendedLifetime(access) {} }
            let check: () throws -> Void = { try Task.checkCancellation() }
            let body = try source.withRegularFile(excluding: roots, requiresUnquarantinedSource: false, check: check) { try spool.capture($0, check: check) }
            return .init(body: body, hash: try DropboxContentHash.compute(body, check: check))
        }
    }

    func validate(excluding cloudRoots: [URL]) async throws {
        try await Self.work {
            defer { withExtendedLifetime(access) {} }
            try source.validate(excluding: cloudRoots, requiresUnquarantinedSource: false, check: { try Task.checkCancellation() })
        }
    }

    fileprivate static func work<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        let worker = Task.detached(priority: .userInitiated) {
            do { return try DatalessFilePolicy.withoutMaterialization { try operation() } }
            catch ResidentLocalFileSource.Failure.changed { throw DropboxFailure.localUploadChanged }
            catch ResidentLocalFileSource.Failure.tooLarge { throw DropboxFailure.responseLimit }
            catch ResidentUploadFolder.Failure.changed { throw DropboxFailure.localUploadChanged }
            catch let failure as DropboxFailure { throw failure }
            catch is CancellationError { throw CancellationError() }
            catch { throw DropboxFailure.localUploadUnavailable }
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}

@_spi(ApplicationOwnership)
public struct DropboxUploadFolder: Sendable, CustomReflectable {
    private let folder: ResidentUploadFolder
    var files: [CloudUploadGroup.File<ResidentLocalFileSource>] { folder.files }
    public var name: String { folder.name }
    public var fileCount: Int { files.count }
    public var fileNames: [String] { folder.fileNames }
    public var byteCount: Int { files.reduce(0) { $0 + $1.bytes } }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    public static func observe(_ url: URL, excluding roots: [URL], retaining access: any Sendable,
                               matching selection: FileOperationSelection? = nil) async throws -> Self {
        try await DropboxUploadSelection.work {
            do {
                return .init(folder: try ResidentUploadFolder.observe(url, excluding: roots, retaining: access,
                    acceptsName: { DropboxPublicationIntent.validName($0) }, matches: DropboxPublicationIntent.matchesName,
                    allowsEmptyFiles: true, matching: selection))
            } catch is CancellationError { throw CancellationError() }
            catch ResidentUploadFolder.Failure.changed { throw DropboxFailure.localUploadChanged }
            catch { throw DropboxFailure.invalidUploadFolder }
        }
    }

    func validate(excluding roots: [URL]) async throws {
        try await DropboxUploadSelection.work { try folder.validate(excluding: roots) }
    }

    func read(_ file: ResidentLocalFileSource, excluding roots: [URL]) async throws -> Data {
        try await DropboxUploadSelection.work { try folder.read(file, excluding: roots) }
    }
}

@_spi(ApplicationOwnership)
public struct DropboxFolderUploadReport: Sendable {
    public let folder: DropboxPublicationOutcome
    public let files: CloudUploadGroupReport?
}

/// Exact parent for a new child upload or a checked file change.
struct DropboxPublicationFolder: Codable, Equatable, Sendable {
    let id: String
    let name: String
    let wirePath: String

    init?(_ folder: DropboxFolderLocation) {
        guard let segment = folder.segments.last else { return nil }
        self.init(id: segment.fileID, name: segment.displayName, wirePath: segment.wirePath)
    }

    init?(_ entry: DropboxEntry) {
        guard entry.hasWritableFolderShape else { return nil }
        self.init(id: entry.id, name: entry.name, wirePath: entry.wirePath)
    }

    init?(id: String, name: String, wirePath: String) {
        self.id = id
        self.name = name
        self.wirePath = wirePath
        guard isValid else { return nil }
    }

    var isValid: Bool {
        let parts = wirePath.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        return DropboxEntry.validIdentifier(id, prefix: "id:") && DropboxPublicationIntent.validName(name)
            && wirePath.hasPrefix("/") && wirePath.utf8.count <= 1_024 && (1...12).contains(parts.count)
            && parts.allSatisfy { DropboxPublicationIntent.validName(String($0)) }
            && parts.last.map { DropboxPublicationIntent.matchesName(String($0), name) } == true
    }

    var isDirectChildOfRoot: Bool { isValid && !wirePath.dropFirst().contains("/") }

    func matches(_ row: DropboxEntry) -> Bool {
        row.isFolder && !row.hasSharingOrLock && row.id == id && row.name.utf8.elementsEqual(name.utf8)
            && row.wirePath.utf8.elementsEqual(wirePath.utf8)
    }

    func belongs(in ancestor: Self) -> Bool {
        if id == ancestor.id { return true }
        return Self.includes(wirePath, in: ancestor.wirePath)
    }

    static func includes(_ path: String, in ancestor: String) -> Bool {
        let components = path.split(separator: "/"), base = ancestor.split(separator: "/")
        return base.count <= components.count && zip(base, components).allSatisfy {
            DropboxPublicationIntent.matchesName(String($0), String($1))
        }
    }
}

struct DropboxPublicationIntent: PrivateProviderIntent {
    private static let stagedUploadVersion = 11
    private static let deletedVersionCopy = 12
    private static let emptyFolderMove = 15
    private static let checkedVersionRestore = 16
    private static let nestedPersonalTextUpdate = 17
    private static let personalTextVersionRestore = 18
    enum Kind: String, Codable, Sendable { case folder, textFile, uploadedFile, rename, update, trash, move }
    // A nested text save holds up to eleven additional ancestor IDs and names.
    static let maximumBytes = 16 << 10
    static let emptyContentHash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    let version: Int
    let id: UUID
    let account: Data
    let kind: Kind
    let name: String
    let uploadedByteCount: Int?
    let uploadedHash: String?
    let rename: DropboxFileVersion?
    let folderRename: DropboxPublicationFolder?
    let update: DropboxContentUpdate?
    let trash: DropboxFileVersion?
    let folder: DropboxPublicationFolder?
    let moveFrom: DropboxPublicationFolder?
    let excludedOriginalID: String?

    var recordName: String {
        let prefix = switch kind {
        case .rename: "rename-"
        case .update: "update-"
        case .trash: "trash-"
        case .move: "move-"
        default: "new-"
        }
        return prefix + id.uuidString + ".json"
    }
    var path: String { "/" + name }
    var isStagedUpload: Bool { version == Self.stagedUploadVersion }
    var destination: String { (folder?.id ?? "") + path }
    var relocationFrom: DropboxPublicationFolder? { kind == .move ? moveFrom : folder }
    var relocationSource: DropboxRenameSource? {
        if let rename, folderRename == nil { return .file(rename) }
        if let folderRename, rename == nil {
            return .folder(folderRename, requiresEmpty: version == 8 || version == 9 || version == Self.emptyFolderMove)
        }
        return nil
    }

    init(account: Data, kind: DropboxNewItemKind, name: String, uploadedByteCount: Int?, uploadedHash: String?,
         folder: DropboxPublicationFolder? = nil, excludedOriginalID: String? = nil) {
        version = if excludedOriginalID != nil {
            Self.deletedVersionCopy
        } else if kind == .uploadedFile, let uploadedByteCount, DropboxUploadSelection.stagedSizes.contains(uploadedByteCount) {
            Self.stagedUploadVersion
        } else { folder == nil ? 1 : 4 }
        id = UUID()
        self.account = account
        self.kind = switch kind {
        case .folder: .folder
        case .textFile: .textFile
        case .uploadedFile: .uploadedFile
        }
        self.name = name
        self.uploadedByteCount = uploadedByteCount
        self.uploadedHash = uploadedHash
        rename = nil
        folderRename = nil
        update = nil
        trash = nil
        self.folder = folder
        moveFrom = nil
        self.excludedOriginalID = excludedOriginalID
    }

    init(account: Data, name: String, rename source: DropboxRenameSource, in folder: DropboxPublicationFolder? = nil) {
        version = source.recordVersion(in: folder)
        switch source {
        case .file(let file):
            rename = file
            folderRename = nil
        case .folder(let entry, _):
            rename = nil
            folderRename = entry
        }
        id = UUID()
        self.account = account
        kind = .rename
        self.name = name
        uploadedByteCount = nil
        uploadedHash = nil
        update = nil
        trash = nil
        self.folder = folder
        moveFrom = nil
        excludedOriginalID = nil
    }

    init(account: Data, moving source: DropboxRenameSource, from: DropboxPublicationFolder?, to: DropboxPublicationFolder?) {
        switch source {
        case .file(let file):
            version = 10
            rename = file
            folderRename = nil
        case .folder(let folder, _):
            version = Self.emptyFolderMove
            rename = nil
            folderRename = folder
        }
        id = UUID()
        self.account = account
        kind = .move
        name = source.name
        uploadedByteCount = nil
        uploadedHash = nil
        update = nil
        trash = nil
        folder = to
        moveFrom = from
        excludedOriginalID = nil
    }

    init(account: Data, update: DropboxContentUpdate, in folder: DropboxPublicationFolder? = nil) {
        version = Self.updateVersion(for: update, in: folder)
        id = UUID()
        self.account = account
        kind = .update
        name = update.original.name
        uploadedByteCount = nil
        uploadedHash = nil
        rename = nil
        folderRename = nil
        self.update = update
        trash = nil
        self.folder = folder
        moveFrom = nil
        excludedOriginalID = nil
    }

    private static func updateVersion(for update: DropboxContentUpdate, in folder: DropboxPublicationFolder?) -> Int {
        if update.personalVersionRestore == true { return personalTextVersionRestore }
        if update.earlierRevision != nil { return checkedVersionRestore }
        if update.personalAncestry != nil { return nestedPersonalTextUpdate }
        return folder == nil ? 3 : 6
    }

    init(account: Data, trash: DropboxFileVersion, folder: DropboxPublicationFolder? = nil) {
        version = 5
        id = UUID()
        self.account = account
        kind = .trash
        name = trash.name
        uploadedByteCount = nil
        uploadedHash = nil
        rename = nil
        folderRename = nil
        update = nil
        self.trash = trash
        self.folder = folder
        moveFrom = nil
        excludedOriginalID = nil
    }

    func validate() throws {
        guard account.count == 32, Self.validName(name) else {
            throw DropboxFailure.activityUnavailable
        }
        if version == Self.deletedVersionCopy {
            guard kind == .uploadedFile, let excludedOriginalID, DropboxEntry.validIdentifier(excludedOriginalID, prefix: "id:"),
                  excludedOriginalID != folder?.id, folder?.isValid != false, let uploadedByteCount,
                  (1...DropboxUploadSelection.maximumBytes).contains(uploadedByteCount),
                  let uploadedHash, DropboxEntry.validDigest(uploadedHash), rename == nil, folderRename == nil,
                  update == nil, trash == nil, moveFrom == nil else { throw DropboxFailure.activityUnavailable }
            return
        }
        guard excludedOriginalID == nil else { throw DropboxFailure.activityUnavailable }
        if kind == .move {
            guard let source = relocationSource, source.isValid(in: moveFrom), source.name.utf8.elementsEqual(name.utf8),
                  version == (source.isFolder ? Self.emptyFolderMove : 10),
                  folder?.isValid != false, moveFrom?.isValid != false, folder?.id != moveFrom?.id,
                  !Self.matchesName(folder?.wirePath ?? "", moveFrom?.wirePath ?? ""),
                  source.id != folder?.id, source.id != moveFrom?.id,
                  uploadedByteCount == nil, uploadedHash == nil, update == nil, trash == nil else {
                throw DropboxFailure.activityUnavailable
            }
            if let folderRename, let folder, folder.belongs(in: folderRename) { throw DropboxFailure.activityUnavailable }
            return
        }
        guard moveFrom == nil else { throw DropboxFailure.activityUnavailable }
        if kind == .trash {
            guard version == 5, let trash, trash.isValid, trash.name.utf8.elementsEqual(name.utf8),
                  folder?.isValid != false,
                  uploadedByteCount == nil, uploadedHash == nil, rename == nil, folderRename == nil, update == nil
            else { throw DropboxFailure.activityUnavailable }
            return
        }
        guard trash == nil else { throw DropboxFailure.activityUnavailable }
        if kind == .rename {
            guard folder?.isValid != false, let source = relocationSource, source.isValid(in: folder),
                  version == source.recordVersion(in: folder), source.id != folder?.id, !Self.matchesName(source.name, name),
                  uploadedByteCount == nil, uploadedHash == nil, update == nil else { throw DropboxFailure.activityUnavailable }
            return
        }
        guard folderRename == nil else { throw DropboxFailure.activityUnavailable }
        if kind == .update {
            guard let update, update.isValid, update.original.name.utf8.elementsEqual(name.utf8), folder?.isValid != false,
                  version == Self.updateVersion(for: update, in: folder),
                  uploadedByteCount == nil, uploadedHash == nil, rename == nil else { throw DropboxFailure.activityUnavailable }
            if let ancestry = update.personalAncestry {
                guard let folder, let parents = ancestry.folders(endingAt: folder),
                      !parents.contains(where: { $0.id == update.original.fileID }) else {
                    throw DropboxFailure.activityUnavailable
                }
            }
            return
        }
        guard rename == nil, update == nil else { throw DropboxFailure.activityUnavailable }
        if isStagedUpload {
            guard kind == .uploadedFile, folder?.isValid != false, let uploadedByteCount,
                  DropboxUploadSelection.stagedSizes.contains(uploadedByteCount),
                  let uploadedHash, DropboxEntry.validDigest(uploadedHash) else { throw DropboxFailure.activityUnavailable }
            return
        } else if let folder {
            guard version == 4, folder.isValid, kind == .textFile || kind == .uploadedFile else {
                throw DropboxFailure.activityUnavailable
            }
        } else if version != 1 { throw DropboxFailure.activityUnavailable }
        if kind == .uploadedFile {
            guard let uploadedByteCount, (0...DropboxUploadSelection.maximumBytes).contains(uploadedByteCount),
                  let uploadedHash, DropboxEntry.validDigest(uploadedHash) else {
                throw DropboxFailure.activityUnavailable
            }
        } else if uploadedByteCount != nil || uploadedHash != nil { throw DropboxFailure.activityUnavailable }
    }

    static func validName(_ name: String) -> Bool {
        guard (1...255).contains(name.utf8.count), !name.contains("/"), !name.contains("\\"),
              name != ".", name != "..", name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return false }
        return true
    }

    func overlaps(_ other: Self) -> Bool {
        let fileID = relocationSource?.id ?? update?.original.fileID ?? trash?.fileID
        let otherFileID = other.relocationSource?.id ?? other.update?.original.fileID ?? other.trash?.fileID
        if let fileID, fileID == otherFileID { return true }
        if relocatesFolderContaining(other) || other.relocatesFolderContaining(self) { return true }
        return nameSlots.contains { slot in
            other.nameSlots.contains { candidate in
                (slot.folder?.id == candidate.folder?.id || Self.matchesName(slot.folder?.wirePath ?? "", candidate.folder?.wirePath ?? ""))
                    && Self.matchesName(slot.name, candidate.name)
            }
        }
    }

    private func relocatesFolderContaining(_ record: Self) -> Bool {
        guard let moving = folderRename else { return false }
        let destination = (folder?.wirePath ?? "") + path
        return [record.folder, record.relocationFrom].compactMap { $0 }.contains { parent in
            parent.belongs(in: moving) || DropboxPublicationFolder.includes(parent.wirePath, in: destination)
        }
    }

    private var nameSlots: [(folder: DropboxPublicationFolder?, name: String)] {
        guard let source = relocationSource else { return [(folder, name)] }
        return [(folder, name), (relocationFrom, source.name)]
    }

    static func matchesName(_ first: String, _ second: String) -> Bool {
        first.compare(second, options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX")) == .orderedSame
    }

    func matchesPublishedShape(_ candidate: DropboxEntry) -> Bool {
        let parent = folder?.wirePath ?? ""
        guard candidate.parent.utf8.elementsEqual(parent.utf8), candidate.name.utf8.elementsEqual(name.utf8),
              Self.matchesName(candidate.wirePath, parent + path), candidate.id != excludedOriginalID else { return false }
        switch kind {
        case .folder: return candidate.isFolder
        case .textFile:
            return candidate.canReadFile(upTo: 0) && candidate.byteCount == 0 && candidate.contentHash == Self.emptyContentHash
        case .uploadedFile:
            let maximum = isStagedUpload ? DropboxUploadSelection.maximumSingleFileBytes : DropboxUploadSelection.maximumBytes
            return candidate.canReadFile(upTo: maximum)
                && uploadedByteCount.map { Int64($0) } == candidate.byteCount && uploadedHash == candidate.contentHash
        case .rename, .update, .trash, .move: return false
        }
    }
}

@_spi(ApplicationOwnership)
public struct DropboxPublicationReview: Identifiable, Sendable, CustomReflectable {
    let intent: DropboxPublicationIntent
    public var id: UUID { intent.id }
    public var name: String { intent.name }
    public var title: String {
        if intent.kind == .move {
            return "Move \(intent.name) · \(intent.moveFrom?.name ?? "App Folder") → \(intent.folder?.name ?? "App Folder")"
        }
        if let rename = intent.relocationSource {
            return (intent.folder.map { $0.name + " / " } ?? "") + "\(rename.name) → \(intent.name)"
        }
        if let update = intent.update {
            let action = update.earlierRevision == nil ? "Save changes in " : "Restore Earlier Version · "
            guard let folder = intent.folder else { return action + intent.name }
            let parents = update.personalAncestry?.folders(endingAt: folder) ?? [folder]
            return action + (parents.map(\.name) + [intent.name]).joined(separator: " / ")
        }
        if intent.trash != nil { return "Move to Deleted Files · \(intent.name)" }
        if let folder = intent.folder { return "\(intent.name) in \(folder.name)" }
        return intent.name
    }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public enum DropboxPublicationState: Sendable, Equatable {
    case requestedShapeVisible, differentItemVisible, nameVacant
    case renamedFileVisible, originalFileStillVisible, locationUnconfirmed
    case renamedFolderVisible, originalFolderStillVisible
    case movedFileVisible, movedFolderVisible, originalParentStillVisible
    case updatedRevisionVisible, originalRevisionStillVisible, matchingEarlierRevision
    case folderUnconfirmed, trashSourceAbsent
}

@_spi(ApplicationOwnership)
public enum DropboxPublicationOutcome: Sendable, Equatable {
    case created
    case createdWithLocalRecord
    case nameInUse
    case refusedWithLocalRecord
    case needsReview
}

@_spi(ApplicationOwnership)
public struct DropboxPublicationHistory: Sendable {
    typealias Reservation = ProviderRecordReservation<DropboxPublicationIntent>
    private static let namespace = PrivateProviderRecords.Namespace(leaf: "dropbox-publication-records",
        marker: ".traverse-dropbox-publication-v1", markerBytes: Data("Traverse Dropbox publication records v1\n".utf8))
    private let journal: ProviderIntentJournal<DropboxPublicationIntent, DropboxFailure>
    private let stateDirectory: URL

    public init(stateDirectory: URL) {
        self.stateDirectory = stateDirectory
        journal = .init(stateDirectory: stateDirectory, namespace: Self.namespace,
            overlapping: .publicationNeedsReview, unavailable: .activityUnavailable)
    }

    func stage(_ selection: DropboxUploadSelection, excluding roots: [URL]) async throws -> DropboxStagedUpload {
        let spool = try await ProviderTransferSpool.openDropboxUpload(in: stateDirectory, expectedBytes: selection.byteCount)
        do { return try await selection.stage(excluding: roots, into: spool) }
        catch {
            await spool.closeAndDrain()
            throw error
        }
    }

    func add(_ intent: DropboxPublicationIntent) async throws -> Reservation { try await journal.add(intent) }

    func pending(account: Data) async throws -> [DropboxPublicationReview] {
        try await journal.pending(account: account, allowingMissingState: false).map { .init(intent: $0) }
    }

    func reserve(_ review: DropboxPublicationReview) async throws -> Reservation { try await journal.reserve(review.intent) }

    func revalidate(_ reservation: Reservation) async throws { try await journal.revalidate(reservation) }

    func retire(_ reservation: Reservation) async throws { try await journal.retire(reservation) }
}

extension DropboxClient {
    private struct MetadataArgument: Encodable {
        let path: String
        let include_has_explicit_shared_members: Bool?
    }
    struct PathError: Decodable {
        struct Detail: Decodable {
            struct Reason: Decodable {
                enum CodingKeys: String, CodingKey { case tag = ".tag" }
                let tag: String
            }
            enum CodingKeys: String, CodingKey { case tag = ".tag", reason }
            let tag: String?
            let reason: Reason?
        }
        struct Failure: Decodable {
            enum CodingKeys: String, CodingKey { case tag = ".tag", path }
            let tag: String
            let path: Detail?
        }
        let error: Failure
        var isNotFound: Bool { error.tag == "path" && error.path?.tag == "not_found" }
        var isConflict: Bool { error.tag == "path" && (error.path?.tag == "conflict" || error.path?.reason?.tag == "conflict") }
    }

    private struct FolderArgument: Encodable {
        let path: String
        let autorename = false
    }

    private struct FolderReply: Decodable { let metadata: DropboxEntry.Wire }

    private struct NewFileArgument: Encodable {
        struct Mode: Encodable {
            enum CodingKeys: String, CodingKey { case tag = ".tag" }
            let tag = "add"
        }
        let path: String
        let mode = Mode()
        let autorename = false
        let strict_conflict = true
        let content_hash: String
    }

    func observed(_ reference: String, checkingExplicitMembers: Bool = false) async throws -> DropboxEntry? {
        let body = try JSONEncoder().encode(MetadataArgument(path: reference,
            include_has_explicit_shared_members: checkingExplicitMembers ? true : nil))
        let reply = try await request(.metadata, body: body, maximum: 256 << 10)
        if reply.status == 409, (try? JSONDecoder().decode(PathError.self, from: reply.body))?.isNotFound == true {
            return nil
        }
        guard reply.status == 200, let row = try? JSONDecoder().decode(DropboxEntry.Wire.self, from: reply.body),
              let entry = DropboxEntry(row) else { throw DropboxFailure.apiStatus(reply.status) }
        return entry
    }

    enum PublicationReply: Sendable { case accepted(DropboxEntry), occupied }

    struct PreparedUpload: Sendable {
        let intent: DropboxPublicationIntent
        let request: URLRequest
        let input: ProviderStagedUploadInput
        let progress: DropboxUploadProgressHandler?
    }

    func prepareUpload(_ intent: DropboxPublicationIntent, staged: DropboxStagedUpload, progress: DropboxUploadProgressHandler?)
        throws -> PreparedUpload {
        guard allowsNewItems, account == intent.account, intent.kind == .uploadedFile, intent.isStagedUpload,
              intent.uploadedByteCount == staged.body.length, intent.uploadedHash == staged.hash else {
            throw DropboxFailure.localUploadChanged
        }
        let argument = try JSONEncoder().encode(NewFileArgument(path: intent.destination, content_hash: staged.hash))
        var request = try authorizedRequest(.upload, argument: Self.httpArgument(argument), sendingBody: true)
        let reporting: ProviderStagedUploadInput.Progress? = if let progress {
            { sent, total in progress(.transmitting(sent, total: total)) }
        } else { nil }
        let input = try ProviderStagedUploadInput(staged.body, unavailable: DropboxFailure.uploadStagingUnavailable, progress: reporting)
        request.setValue(String(input.length), forHTTPHeaderField: "Content-Length")
        request.httpBodyStream = try input.stream()
        return .init(intent: intent, request: request, input: input, progress: progress)
    }

    func submit(_ upload: PreparedUpload) async throws -> PublicationReply {
        let reply = try await deliverStagedUpload(upload.request, input: upload.input, maximum: 256 << 10)
        if reply.status == 200 { await upload.progress?(.verifying(total: upload.input.length)) }
        return try Self.checkedPublicationReply(reply, intent: upload.intent)
    }

    func allowsPersonalFilePublication(_ intent: DropboxPublicationIntent) -> Bool {
        access == .personalDropbox && intent.account == account && !intent.isStagedUpload
            && personalFileAccess.allowsNewFiles(inRoot: intent.folder == nil)
            && (intent.kind == .textFile || intent.kind == .uploadedFile)
    }

    func submit(_ intent: DropboxPublicationIntent, bytes: Data?) async throws -> PublicationReply {
        let personalFile = allowsPersonalFilePublication(intent)
        guard intent.kind == .folder ? allowsFolderCreation : allowsNewItems || personalFile,
              account == intent.account, !intent.isStagedUpload else { throw DropboxFailure.newItemsUnavailable }
        let reply: DropboxHTTP.Reply
        switch intent.kind {
        case .folder:
            guard bytes == nil, intent.folder == nil else { throw DropboxFailure.changed }
            let body = try JSONEncoder().encode(FolderArgument(path: intent.path))
            reply = try await request(.newFolder, body: body, maximum: 256 << 10)
        case .textFile:
            guard bytes == nil else { throw DropboxFailure.changed }
            let body = try JSONEncoder().encode(NewFileArgument(path: intent.destination, content_hash: DropboxPublicationIntent.emptyContentHash))
            reply = try await request(.upload, body: Data(), maximum: 256 << 10, argument: Self.httpArgument(body),
                personalPublication: personalFile ? intent : nil)
        case .uploadedFile:
            guard let bytes, let expected = intent.uploadedHash, bytes.count == intent.uploadedByteCount,
                  !personalFile || bytes.count <= DropboxUploadSelection.maximumBytes else {
                throw DropboxFailure.localUploadChanged
            }
            let body = try JSONEncoder().encode(NewFileArgument(path: intent.destination, content_hash: expected))
            reply = try await request(.upload, body: bytes, maximum: 256 << 10, argument: Self.httpArgument(body),
                personalPublication: personalFile ? intent : nil)
        case .rename, .update, .trash, .move: throw DropboxFailure.changed
        }
        return try Self.checkedPublicationReply(reply, intent: intent)
    }

    func verifyPersonalNewFile(_ item: DropboxEntry, intent: DropboxPublicationIntent, in folder: DropboxFolderLocation) async throws -> Data? {
        guard access == .personalDropbox, account == intent.account, DropboxPublicationFolder(folder) == intent.folder,
              !intent.isStagedUpload,
              intent.kind == .textFile || intent.kind == .uploadedFile,
              intent.matchesPublishedShape(item), !item.hasSharingOrLock else { return nil }
        let bytes = try await read(item, in: folder, upTo: DropboxUploadSelection.maximumBytes, requiringUnshared: true)
        guard let named = try await observed(intent.destination, checkingExplicitMembers: true), named.matchesFileVersion(item),
              !named.hasSharingOrLock, named.hasExplicitSharedMembers == false else { return nil }
        try await checkUploadFolder(intent.folder, in: folder)
        return bytes
    }

    private static func checkedPublicationReply(_ reply: DropboxHTTP.Reply, intent: DropboxPublicationIntent) throws -> PublicationReply {
        if reply.status == 409, (try? JSONDecoder().decode(PathError.self, from: reply.body))?.isConflict == true {
            return .occupied
        }
        guard reply.status == 200 else { throw DropboxFailure.apiStatus(reply.status) }
        let decoder = JSONDecoder()
        let confirmed: DropboxEntry?
        switch intent.kind {
        case .folder:
            let response = try? decoder.decode(FolderReply.self, from: reply.body)
            confirmed = response.flatMap { DropboxEntry($0.metadata, expecting: .folder) }
        case .textFile, .uploadedFile:
            let response = try? decoder.decode(DropboxEntry.Wire.self, from: reply.body)
            confirmed = response.flatMap { DropboxEntry($0, expecting: .file) }
        case .rename, .update, .trash, .move: throw DropboxFailure.changed
        }
        guard let confirmed, intent.matchesPublishedShape(confirmed) else { throw DropboxFailure.changed }
        return .accepted(confirmed)
    }

    static func httpArgument(_ data: Data) -> String {
        // Dropbox's content endpoints require an ASCII-safe JSON header.
        var result = ""
        for unit in String(decoding: data, as: UTF8.self).utf16 {
            if unit < 127, let scalar = Unicode.Scalar(unit) { result.unicodeScalars.append(scalar) }
            else { result += String(format: "\\u%04x", unit) }
        }
        return result
    }
}
