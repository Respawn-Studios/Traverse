import CryptoKit
import ExplorerCore
import FileOperations
import Foundation

@_spi(ApplicationOwnership)
public enum PCloudRESTFileUploadFailure: Error, Equatable, Sendable {
    case unavailable, invalidName, nameInUse, changed, localFileUnavailable, localFileChanged, tooLarge, singleFileTooLarge
    case activityUnavailable, awaitingReview, invalidFolder

    public var userMessage: String {
        switch self {
        case .unavailable: "Uploads aren’t available in this pCloud folder."
        case .invalidName: "Enter a valid pCloud filename."
        case .nameInUse: "That name is already in use."
        case .changed: "The checked pCloud folder or selection changed."
        case .localFileUnavailable: "Choose a resident file stored on this Mac."
        case .localFileChanged: "The selected local file changed. Choose it again."
        case .tooLarge: "Choose a file up to 4 MiB."
        case .singleFileTooLarge: "Choose a file up to 16 MiB."
        case .activityUnavailable: "The local pCloud Activity store is unavailable."
        case .awaitingReview: "Check the previous upload for this file name in pCloud Activity."
        case .invalidFolder: "Choose an empty local folder or one with up to eight resident files of at most 4 MiB each."
        }
    }
}

@_spi(ApplicationOwnership)
public struct PCloudRESTFileUploadSelection: Sendable, CustomReflectable {
    public static let maximumBytes = 4 << 20
    public static let maximumSingleFileBytes = 16 << 20
    fileprivate let source: ResidentLocalFileSource
    fileprivate let access: any Sendable
    public var name: String { source.url.lastPathComponent }
    public var byteCount: Int { source.byteCount }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    public static func observe(_ file: URL, excluding roots: [URL], retaining access: any Sendable,
                               matching: FileOperationSelection? = nil, listedRow: FileEntry? = nil,
                               allowingLargerSingleFile: Bool = false) async throws -> Self {
        let limit = allowingLargerSingleFile ? maximumSingleFileBytes : maximumBytes
        do {
            return try await work {
                let source = try ResidentLocalFileSource.observe(file, maximumBytes: limit, excluding: roots,
                    matching: matching, listedRow: listedRow, check: { try Task.checkCancellation() })
                return .init(source: source, access: access)
            }
        } catch PCloudRESTFileUploadFailure.tooLarge where allowingLargerSingleFile {
            throw PCloudRESTFileUploadFailure.singleFileTooLarge
        }
    }

    func read(excluding roots: [URL]) async throws -> Data {
        try await Self.work {
            defer { withExtendedLifetime(access) {} }
            return try source.read(excluding: roots, requiresUnquarantinedSource: false, check: { try Task.checkCancellation() })
        }
    }

    func validate(excluding roots: [URL]) async throws {
        try await Self.work {
            defer { withExtendedLifetime(access) {} }
            try source.validate(excluding: roots, requiresUnquarantinedSource: false, check: { try Task.checkCancellation() })
        }
    }

    fileprivate static func work<Value: Sendable>(_ use: @escaping @Sendable () throws -> Value) async throws -> Value {
        let worker = Task.detached(priority: .userInitiated) {
            do { return try DatalessFilePolicy.withoutMaterialization { try use() } }
            catch ResidentLocalFileSource.Failure.changed { throw PCloudRESTFileUploadFailure.localFileChanged }
            catch ResidentLocalFileSource.Failure.tooLarge { throw PCloudRESTFileUploadFailure.tooLarge }
            catch is CancellationError { throw CancellationError() }
            catch let failure as PCloudRESTFileUploadFailure { throw failure }
            catch { throw PCloudRESTFileUploadFailure.localFileUnavailable }
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}

@_spi(ApplicationOwnership)
public struct PCloudRESTUploadFolder: Sendable, CustomReflectable {
    private let folder: ResidentUploadFolder
    private let access: any Sendable
    public var name: String { folder.name }
    public var fileNames: [String] { folder.fileNames }
    public var byteCount: Int { folder.files.reduce(0) { $0 + $1.bytes } }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    public static func observe(_ url: URL, excluding roots: [URL], retaining access: any Sendable,
                               matching selection: FileOperationSelection? = nil) async throws -> Self {
        try await PCloudRESTFileUploadSelection.work {
            do {
                let folder = try ResidentUploadFolder.observe(url, excluding: roots, retaining: access,
                    acceptsName: PCloudRESTSession.acceptsFileUploadName,
                    matches: { !PCloudRESTSession.acceptsFileCopyName($0, differingFrom: $1) },
                    allowsEmptyFiles: true, matching: selection)
                return .init(folder: folder, access: access)
            } catch ResidentUploadFolder.Failure.changed { throw PCloudRESTFileUploadFailure.localFileChanged }
            catch is CancellationError { throw CancellationError() }
            catch { throw PCloudRESTFileUploadFailure.invalidFolder }
        }
    }

    var files: [CloudUploadGroup.File<PCloudRESTFileUploadSelection>] {
        folder.files.map { .init(name: $0.name, bytes: $0.bytes, source: .init(source: $0.source, access: access)) }
    }

    func validate(excluding roots: [URL]) async throws {
        try await PCloudRESTFileUploadSelection.work {
            do { try folder.validate(excluding: roots) }
            catch ResidentUploadFolder.Failure.changed { throw PCloudRESTFileUploadFailure.localFileChanged }
        }
    }
}

@_spi(ApplicationOwnership)
public struct PCloudRESTFolderUploadReport: Sendable {
    public let folder: PCloudRESTFolderCreateOutcome
    public let files: CloudUploadGroupReport?
}

enum PCloudFileUploadName {
    static func isValidRequest(_ name: String) -> Bool { name.utf8.count <= 220 && isSafeFilename(name) }

    private static func isSafeFilename(_ name: String) -> Bool {
        PCloudFolderCreationRules.validName(name) && !name.hasPrefix(".") && !name.hasSuffix(".")
            && !name.contains("\"") && !name.contains("%")
            && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
            && !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .format })
    }

    static func alias(_ name: String) -> Data {
        let folded = name.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        return Data(folded.precomposedStringWithCanonicalMapping.utf8)
    }

    static func sameFamily(_ offered: String, as requested: String) -> Bool {
        if alias(offered) == alias(requested) { return true }
        return hasNumberedSuffix(String(decoding: alias(offered), as: UTF8.self),
                                 of: String(decoding: alias(requested), as: UTF8.self), maximumDigits: nil)
    }

    static func accepts(_ offered: String, for requested: String) -> Bool {
        guard isSafeFilename(offered) else { return false }
        return offered.utf8.elementsEqual(requested.utf8) || hasNumberedSuffix(offered, of: requested, maximumDigits: 4)
    }

    private static func hasNumberedSuffix(_ offered: String, of requested: String, maximumDigits: Int?) -> Bool {
        let base = requested as NSString
        let ext = base.pathExtension
        let prefix = (ext.isEmpty ? requested : base.deletingPathExtension) + " ("
        let suffix = ext.isEmpty ? ")" : ")." + ext
        let bytes = offered.utf8
        guard bytes.count > prefix.utf8.count + suffix.utf8.count,
              bytes.starts(with: prefix.utf8), bytes.reversed().starts(with: suffix.utf8.reversed()) else { return false }
        let digits = bytes.dropFirst(prefix.utf8.count).dropLast(suffix.utf8.count)
        return (maximumDigits.map { digits.count <= $0 } ?? true) && digits.first != 48
            && !(digits.count == 1 && digits.first == 49) && digits.allSatisfy { (48...57).contains($0) }
    }
}

struct PCloudRESTFileCopySelection: Sendable {
    let session: PCloudRESTSession
    let page: PCloudRESTFolderPage
    let file: PCloudRESTListedItem
    let byteCount: Int
    let earlierVersion: PCloudRESTRevisionWitness?
}

enum PCloudRESTFileUploadContent: Sendable {
    case resident(PCloudRESTFileUploadSelection)
    case empty
    case textCopy(TextDocumentValue, original: PCloudRESTEditorDraft)
    case earlierVersion(PCloudRESTRevisionWitness)
    case duplicate(PCloudRESTFileCopySelection)
    case accountCopy(PCloudRESTCopySource)
    case accountVersionCopy(PCloudRESTFileCopySelection)

    var byteCount: Int {
        switch self {
        case .resident(let source): source.byteCount
        case .empty: 0
        case .textCopy(let document, _): document.encoded.count
        case .earlierVersion(let version): Int(version.revision.byteCount)
        case .duplicate(let copy), .accountVersionCopy(let copy): copy.byteCount
        case .accountCopy(let copy): copy.byteCount
        }
    }

    var isLocalFile: Bool {
        switch self {
        case .resident, .empty: true
        default: false
        }
    }
}

/// Earlier intents stored only the root or a direct child. A nested upload
/// keeps each ancestor's exact spelling so cold review can check the same route.
struct PCloudRecordedFolder: Codable, Equatable, Sendable {
    let id: UInt64
    let parentID: UInt64?
    let name: Data
    private let ancestors: [Directory]?

    private struct Directory: Codable, Equatable, Sendable {
        let id: UInt64
        let name: Data

        init(_ folder: PCloudFolderLocation.Directory) {
            id = folder.id
            name = Data(folder.name.utf8)
        }

        var location: PCloudFolderLocation.Directory { .init(id: id, name: String(decoding: name, as: UTF8.self)) }
    }

    init?(page: PCloudRESTFolderPage) {
        guard let id = page.folder.folderID, let selected = page.location.trail.last,
              selected.id == id, selected.name.utf8.elementsEqual(page.folder.name.utf8) else { return nil }
        self.id = id
        parentID = page.folder.parentFolderID
        name = Data(page.folder.name.utf8)
        ancestors = page.location.trail.count > 2 ? page.location.trail.dropLast().map(Directory.init) : nil
        guard isValid else { return nil }
    }

    var version: Int { ancestors == nil ? 1 : 2 }
    var ancestorTrail: [PCloudFolderLocation.Directory]? { ancestors?.map(\.location) }
    var trail: [PCloudFolderLocation.Directory] {
        let root = PCloudFolderLocation.Directory(id: 0, name: "/")
        if id == 0 { return [root] }
        return (ancestorTrail ?? [root]) + [.init(id: id, name: String(decoding: name, as: UTF8.self))]
    }

    var isValid: Bool {
        if let ancestors {
            return ancestors.count >= 2 && id > 0 && parentID == ancestors.last?.id
                && ancestors.allSatisfy { String(data: $0.name, encoding: .utf8) != nil }
                && String(data: name, encoding: .utf8) != nil && PCloudFolderRoute.isValid(trail)
        }
        if id == 0 { return (parentID == nil || parentID == 0) && name == Data("/".utf8) }
        return parentID == 0 && String(data: name, encoding: .utf8).map(PCloudFolderCreationRules.validName) == true
    }

    func matches(_ item: PCloudRESTListedItem) -> Bool {
        item.folderID == id && item.parentFolderID == parentID && name == Data(item.name.utf8)
    }
}

@_spi(ApplicationOwnership)
public struct PCloudRESTFileUploadOffer: Sendable, CustomReflectable {
    let id: UUID
    let pageID: UUID
    let account: Data
    let parent: PCloudRecordedFolder
    let source: PCloudRESTFileUploadContent
    public let name: String
    public var byteCount: Int { source.byteCount }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

struct PCloudFileUploadIntent: PrivateProviderIntent {
    // The full route can contain fifteen 255-byte folder names. The JSON
    // encoder can escape slashes in their base64 data and in the filename.
    static let maximumBytes = 12 << 10
    let version: Int
    let id: UUID
    let account: Data
    let parent: PCloudRecordedFolder
    let nameBytes: Data
    let byteCount: Int
    let digest: Data
    let isDuplicate: Bool?

    init(account: Data, parent: PCloudRecordedFolder, name: String, body: Data, isDuplicate: Bool = false) {
        version = parent.version
        id = UUID()
        self.account = account
        self.parent = parent
        nameBytes = Data(name.utf8)
        byteCount = body.count
        digest = Data(SHA256.hash(data: body))
        self.isDuplicate = isDuplicate ? true : nil
    }

    static func account(region: PCloudRESTRegion, userID: UInt64) -> Data {
        let location = region == .europe ? "2" : "1"
        return Data(SHA256.hash(data: Data("Traverse pCloud file upload v1\n\(location)\n\(userID)\n".utf8)))
    }

    var recordName: String { "upload-" + id.uuidString + ".json" }
    var name: String { String(decoding: nameBytes, as: UTF8.self) }

    func validate() throws {
        let limit = isDuplicate == true ? PCloudRESTFileUploadSelection.maximumBytes
            : PCloudRESTFileUploadSelection.maximumSingleFileBytes
        guard version == parent.version, account.count == 32, parent.isValid, digest.count == 32,
              version == 1 || isDuplicate == nil,
              (0...limit).contains(byteCount),
              String(data: nameBytes, encoding: .utf8).map(PCloudFileUploadName.isValidRequest) == true
        else { throw PCloudRESTFileUploadFailure.activityUnavailable }
    }

    func overlaps(_ other: Self) -> Bool {
        parent.id == other.parent.id
            && (PCloudFileUploadName.sameFamily(name, as: other.name) || PCloudFileUploadName.sameFamily(other.name, as: name))
    }

    func matches(_ body: Data) -> Bool { body.count == byteCount && Data(SHA256.hash(data: body)) == digest }
}

struct PCloudFileUploadAcknowledgement: Codable, Equatable, Sendable {
    static let maximumBytes = 2_048
    let version: Int
    let intentID: UUID
    let account: Data
    let parentID: UInt64
    let fileID: UInt64
    let nameBytes: Data
    let byteCount: Int
    let contentHash: UInt64
    let modified: String

    var name: String { String(decoding: nameBytes, as: UTF8.self) }

    static func recordName(_ id: UUID) -> String { "acknowledged-" + id.uuidString + ".json" }

    func validate(for intent: PCloudFileUploadIntent) throws {
        guard version == 1, intentID == intent.id, account == intent.account, parentID == intent.parent.id,
              fileID > 0, byteCount == intent.byteCount, String(data: nameBytes, encoding: .utf8) != nil,
              (intent.isDuplicate == true ? nameBytes == intent.nameBytes : PCloudFileUploadName.accepts(name, for: intent.name)),
              (1...96).contains(modified.utf8.count),
              !modified.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw PCloudRESTFileUploadFailure.activityUnavailable }
    }

    func matches(_ file: PCloudRESTListedItem) -> Bool {
        file.fileID == fileID && file.parentFolderID == parentID && file.byteCount == UInt64(byteCount)
            && file.contentHash == contentHash && file.modified == modified && nameBytes == Data(file.name.utf8)
    }
}

@_spi(ApplicationOwnership)
public struct PCloudRESTFileUploadReview: Identifiable, Sendable, CustomReflectable {
    let intent: PCloudFileUploadIntent
    public var id: UUID { intent.id }
    public var name: String { intent.name }
    public var title: String {
        let title = (intent.isDuplicate == true ? "File Copy · " : "File Upload · ") + name
        guard intent.parent.ancestorTrail != nil else { return title }
        return title + " · " + intent.parent.trail.dropFirst().map(\.name).joined(separator: " › ")
    }
    public var parentName: String { String(decoding: intent.parent.name, as: UTF8.self) }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct PCloudRESTFileUploadActivity: Sendable, CustomReflectable {
    public let entries: [PCloudRESTFileUploadReview]
    public let isAtCapacity: Bool
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public enum PCloudRESTFileUploadOutcome: Sendable {
    case verified(PCloudRESTListedItem, pendingReview: PCloudRESTFileUploadReview?)
    case differentNameRequired(PCloudRESTFileUploadReview?)
    case notSubmitted(PCloudRESTFileUploadReview?)
    case needsReview(PCloudRESTFileUploadReview)
}

@_spi(ApplicationOwnership)
public enum PCloudRESTFileUploadStatus: Equatable, Sendable {
    case verified(name: String)
    case acknowledgedButUnverified(name: String)
    case matchingCurrentFile(name: String)
    case unconfirmed
}

@_spi(ApplicationOwnership)
public struct PCloudRESTFileUploadHistory: Sendable {
    typealias Reservation = ProviderRecordReservation<PCloudFileUploadIntent>
    private typealias AcknowledgementReservation = ProviderRecordReservation<PCloudFileUploadAcknowledgement>
    private static let acknowledgementNamespace = PrivateProviderRecords.Namespace(leaf: "pcloud-file-upload-acknowledgements",
        marker: ".traverse-pcloud-file-upload-acknowledgements-v1", markerBytes: Data("Traverse pCloud upload acknowledgements v1\n".utf8))
    private let records: PrivateProviderIntents<PCloudFileUploadIntent>
    private let acknowledgements: PrivateProviderRecords

    public init(stateDirectory: URL) {
        records = .init(stateDirectory: stateDirectory, namespace: .init(leaf: "pcloud-file-uploads",
            marker: ".traverse-pcloud-file-uploads-v1", markerBytes: Data("Traverse pCloud file uploads v1\n".utf8)))
        acknowledgements = .init(stateDirectory: stateDirectory, namespace: Self.acknowledgementNamespace)
    }

    func add(_ intent: PCloudFileUploadIntent) async throws -> Reservation {
        try await access { try await records.add(intent) }
    }

    func activity(account: Data) async throws -> PCloudRESTFileUploadActivity {
        try await access {
            let result = try await records.pendingWithCapacity(account: account, allowingMissingState: true)
            return .init(entries: result.entries.map { .init(intent: $0) }, isAtCapacity: result.isAtCapacity)
        }
    }

    func reserve(_ review: PCloudRESTFileUploadReview) async throws -> Reservation {
        try await access { try await records.reserve(review.intent) }
    }

    func revalidate(_ reservation: Reservation) async throws {
        try await access { try await records.revalidate(reservation) }
    }

    func acknowledge(_ result: PCloudFileUploadAcknowledgement, for reservation: Reservation) async throws {
        try await access {
            try await records.revalidate(reservation)
            try result.validate(for: reservation.intent)
            try await acknowledgements.locked(create: true) { area in
                guard let area,
                      try OperationJournal.privateDirectoryEntries(in: area, limit: 64)
                          .filter({ !Self.acknowledgementNamespace.isInfrastructure($0) }).count < 32
                else { throw PCloudRESTFileUploadFailure.activityUnavailable }
                let bytes = try JSONEncoder().encode(result)
                guard bytes.count <= PCloudFileUploadAcknowledgement.maximumBytes else { throw PCloudRESTFileUploadFailure.activityUnavailable }
                let name = PCloudFileUploadAcknowledgement.recordName(result.intentID)
                try OperationJournal.writePrivateRecord(bytes, name: name, anchor: area)
                guard try Self.reserveAcknowledgement(for: reservation.intent, in: area)?.intent == result
                else { throw PCloudRESTFileUploadFailure.activityUnavailable }
            }
        }
    }

    func acknowledgement(for reservation: Reservation) async throws -> PCloudFileUploadAcknowledgement? {
        try await access {
            try await records.revalidate(reservation)
            return try await acknowledgements.locked(create: false) { area in
                guard let area else { return nil }
                return try Self.reserveAcknowledgement(for: reservation.intent, in: area)?.intent
            }
        }
    }

    func retire(_ reservation: Reservation) async throws {
        try await access {
            try await records.revalidate(reservation)
            try await acknowledgements.locked(create: false) { area in
                let intent = reservation.intent
                guard let area, let result = try Self.reserveAcknowledgement(for: intent, in: area) else { return }
                // A stop during private cleanup leaves the more conservative intent visible.
                let name = PCloudFileUploadAcknowledgement.recordName(intent.id)
                try result.retire(name, in: area) { try Self.readAcknowledgement(for: intent, in: area) }
            }
            try await records.retire(reservation)
        }
    }

    func retireIfPossible(_ reservation: Reservation) async -> PCloudRESTFileUploadReview? {
        // This cleanup follows a known outcome. Drain it even if the user
        // stopped the network task, while retaining the exact reservation.
        await Task.detached(priority: .utility) {
            do { try await retire(reservation); return nil }
            catch { return PCloudRESTFileUploadReview(intent: reservation.intent) }
        }.value
    }

    private static func reserveAcknowledgement(for intent: PCloudFileUploadIntent, in area: DirectoryAnchor) throws
        -> AcknowledgementReservation? {
        let name = PCloudFileUploadAcknowledgement.recordName(intent.id)
        do {
            guard let result = try AcknowledgementReservation.open(name, in: area, read: {
                try readAcknowledgement(for: intent, in: area)
            }) else { throw PCloudRESTFileUploadFailure.activityUnavailable }
            return result
        } catch FileOperationFailure.notFound { return nil }
    }

    private static func readAcknowledgement(for intent: PCloudFileUploadIntent, in area: DirectoryAnchor) throws
        -> PCloudFileUploadAcknowledgement {
        let bytes = try OperationJournal.readPrivateRecord(name: PCloudFileUploadAcknowledgement.recordName(intent.id), anchor: area,
                                                           maximumBytes: PCloudFileUploadAcknowledgement.maximumBytes)
        let result = try JSONDecoder().decode(PCloudFileUploadAcknowledgement.self, from: bytes)
        try result.validate(for: intent)
        return result
    }

    private func access<Value: Sendable>(_ use: () async throws -> Value) async throws -> Value {
        do { return try await use() }
        catch PrivateProviderIntentFailure.overlapping { throw PCloudRESTFileUploadFailure.awaitingReview }
        catch is CancellationError { throw CancellationError() }
        catch { throw PCloudRESTFileUploadFailure.activityUnavailable }
    }
}
