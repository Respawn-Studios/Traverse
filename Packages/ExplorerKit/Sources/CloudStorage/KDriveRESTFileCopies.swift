import ExplorerCore
import FileOperations
import Foundation

struct KDriveRESTCopyPayload: Sendable {
    let bytes: Data
    let validate: @Sendable () async throws -> Void

    init(_ bytes: Data, validating validate: @escaping @Sendable () async throws -> Void = {}) {
        self.bytes = bytes
        self.validate = validate
    }
}

@_spi(ApplicationOwnership)
public enum KDriveRESTFileCopyFailure: Error, Equatable, Sendable {
    case unavailable, folderUnavailable, invalidName, invalidText, awaitingReview, activityUnavailable, localFileUnavailable, localFileChanged

    public var userMessage: String {
        switch self {
        case .unavailable: "Open a complete, writable private kDrive folder with creation enabled."
        case .folderUnavailable: "kDrive doesn’t allow creating folders here."
        case .invalidName: "Enter a valid, unused kDrive name."
        case .invalidText: "Publish a UTF-8 draft of up to 64 KiB."
        case .awaitingReview: "Check the earlier request for this name in kDrive Copy Activity."
        case .activityUnavailable: "Traverse couldn’t access its local kDrive Copy Activity."
        case .localFileUnavailable: "Choose a file stored on this Mac, up to 4 MiB."
        case .localFileChanged: "The local file changed. Choose it again before uploading."
        }
    }
}

@_spi(ApplicationOwnership)
public struct KDriveRESTUploadSelection: Sendable, CustomReflectable {
    public static let maximumBytes = 4 << 20
    private let source: ResidentLocalFileSource
    private let access: any Sendable

    public var name: String { source.url.lastPathComponent }
    public var byteCount: Int { source.byteCount }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    public static func observe(_ url: URL, excluding roots: [URL], retaining access: any Sendable,
                               matching selection: FileOperationSelection? = nil, listedRow: FileEntry? = nil) async throws -> Self {
        try await localWork {
            let source = try ResidentLocalFileSource.observe(url, maximumBytes: maximumBytes, excluding: roots,
                matching: selection, listedRow: listedRow, check: { try Task.checkCancellation() })
            return .init(source: source, access: access)
        }
    }

    func read(excluding roots: [URL]) async throws -> Data {
        try await Self.localWork {
            defer { withExtendedLifetime(access) {} }
            return try source.read(excluding: roots, requiresUnquarantinedSource: false, check: { try Task.checkCancellation() })
        }
    }

    func validate(excluding roots: [URL]) async throws {
        try await Self.localWork {
            defer { withExtendedLifetime(access) {} }
            try source.validate(excluding: roots, requiresUnquarantinedSource: false, check: { try Task.checkCancellation() })
        }
    }

    private static func localWork<Value: Sendable>(_ use: @escaping @Sendable () throws -> Value) async throws -> Value {
        let worker = Task.detached(priority: .userInitiated) {
            do { return try DatalessFilePolicy.withoutMaterialization { try use() } }
            catch is CancellationError { throw CancellationError() }
            catch ResidentLocalFileSource.Failure.changed { throw KDriveRESTFileCopyFailure.localFileChanged }
            catch { throw KDriveRESTFileCopyFailure.localFileUnavailable }
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}

struct KDriveRESTFileCopyIntent: PrivateProviderIntent {
    static let maximumBytes = 8 << 10
    let version: Int
    let id: UUID
    let account: Data
    private let storedTrail: [KDriveRESTTextFolder]
    private let nameBytes: Data
    let byteCount: Int
    let sha256: Data
    private let kind: Kind?
    private enum Kind: String, Codable { case folder }

    init(account: KDriveRESTAccount, trail: [KDriveRESTDirectory], name: String, contents: Data, creatingFolder: Bool) {
        version = 1
        id = UUID()
        self.account = KDriveRESTTextRules.accountBinding(account)
        storedTrail = trail.map(KDriveRESTTextFolder.init)
        nameBytes = Data(name.utf8)
        byteCount = contents.count
        sha256 = KDriveRESTTextRules.digest(contents)
        kind = creatingFolder ? .folder : nil
    }

    var recordName: String { "kdrive-copy-" + id.uuidString + ".json" }
    var name: String { String(decoding: nameBytes, as: UTF8.self) }
    var trail: [KDriveRESTDirectory] { storedTrail.map(\.directory) }
    var createsFolder: Bool { kind == .folder }

    func validate() throws {
        guard version == 1, account.count == 32, storedTrail.allSatisfy(\.isValid),
              KDriveRESTTextRules.privateTrail(trail), String(data: nameBytes, encoding: .utf8).map(Self.validName) == true,
              (0...KDriveRESTUploadSelection.maximumBytes).contains(byteCount), sha256.count == 32,
              !createsFolder || matches(Data()) else {
            throw KDriveRESTFileCopyFailure.activityUnavailable
        }
    }

    func overlaps(_ other: Self) -> Bool {
        storedTrail.last?.id == other.storedTrail.last?.id && Self.comparisonName(name) == Self.comparisonName(other.name)
    }

    func matches(_ contents: Data) -> Bool {
        contents.count == byteCount && KDriveRESTTextRules.digest(contents) == sha256
    }

    func belongs(to page: KDriveRESTPage) -> Bool {
        account == KDriveRESTTextRules.accountBinding(page.account)
    }

    static func comparisonName(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: .init(identifier: "en_US_POSIX"))
    }

    static func validName(_ name: String) -> Bool {
        KDriveRESTTextRules.validName(name) && name != "." && name != ".." && !name.contains("\\") && !name.contains(":")
            && name == name.trimmingCharacters(in: .whitespacesAndNewlines) && !name.hasSuffix(".")
            && name.utf8.elementsEqual(name.precomposedStringWithCanonicalMapping.utf8)
    }
}

struct KDriveRESTFileCopyAcknowledgement: Codable, Equatable, Sendable {
    static let maximumBytes = 2 << 10
    let version: Int
    let intentID: UUID
    let fileID: Int64
    let parentID: Int64
    private let nameBytes: Data
    private let account: Data
    private let digest: Data

    init(_ item: KDriveRESTItem, for intent: KDriveRESTFileCopyIntent) throws {
        guard let parent = intent.trail.last, !item.isFolder, item.byteCount == Int64(intent.byteCount) else {
            throw KDriveRESTFileCopyFailure.activityUnavailable
        }
        version = 1
        intentID = intent.id
        fileID = item.id
        parentID = parent.id
        nameBytes = Data(item.name.utf8)
        account = intent.account
        digest = intent.sha256
        try validate(for: intent)
    }

    var name: String { String(decoding: nameBytes, as: UTF8.self) }

    static func recordName(_ intentID: UUID) -> String { "acknowledged-" + intentID.uuidString + ".json" }

    func validate(for intent: KDriveRESTFileCopyIntent) throws {
        guard version == 1, !intent.createsFolder, intentID == intent.id, account == intent.account,
              digest == intent.sha256, parentID == intent.trail.last?.id,
              fileID > 1, !intent.trail.contains(where: { $0.id == fileID }),
              String(data: nameBytes, encoding: .utf8).map(KDriveRESTFileCopyIntent.validName) == true
        else { throw KDriveRESTFileCopyFailure.activityUnavailable }
    }
}

@_spi(ApplicationOwnership)
public struct KDriveRESTFileCopyReview: Identifiable, Sendable, CustomReflectable {
    let intent: KDriveRESTFileCopyIntent
    public var id: UUID { intent.id }
    public var name: String { intent.name }
    public var folderName: String { intent.trail.last?.name ?? "" }
    public var createsFolder: Bool { intent.createsFolder }
    public func canCheck(in page: KDriveRESTPage) -> Bool {
        intent.belongs(to: page) && page.canOfferFileDownload && page.trail.last?.id == intent.trail.last?.id
    }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public enum KDriveRESTFileCopyOutcome: Sendable, Equatable {
    case verified(name: String, localRecordRetained: Bool)
    case nameInUse(localRecordRetained: Bool)
    case notSubmitted(localRecordRetained: Bool)
    case needsReview
}

@_spi(ApplicationOwnership)
public enum KDriveRESTFileCopyState: Sendable, Equatable {
    case matchingContents, folderVisible, missing, different
    case acknowledgedFile(name: String, matches: Bool)
}

@_spi(ApplicationOwnership)
public struct KDriveRESTFileCopyHistory: Sendable {
    typealias Reservation = ProviderRecordReservation<KDriveRESTFileCopyIntent>
    private typealias Acknowledgement = KDriveRESTFileCopyAcknowledgement
    private typealias AcknowledgementReservation = ProviderRecordReservation<Acknowledgement>
    private static let acknowledgementNamespace = PrivateProviderRecords.Namespace(leaf: "kdrive-file-copy-acknowledgements",
        marker: ".traverse-kdrive-file-copy-acknowledgements-v1", markerBytes: Data("Traverse kDrive file copy acknowledgements v1\n".utf8))
    let stateDirectory: URL
    private let store: PrivateProviderIntents<KDriveRESTFileCopyIntent>
    private let acknowledgements: PrivateProviderRecords

    public init(stateDirectory: URL) {
        self.stateDirectory = stateDirectory
        store = .init(stateDirectory: stateDirectory, namespace: .init(leaf: "kdrive-file-copies",
            marker: ".traverse-kdrive-copy-v1", markerBytes: Data("Traverse kDrive file copy v1\n".utf8)))
        acknowledgements = .init(stateDirectory: stateDirectory, namespace: Self.acknowledgementNamespace)
    }

    func add(_ intent: KDriveRESTFileCopyIntent) async throws -> Reservation { try await access { try await store.add(intent) } }
    func overlaps(_ rename: KDriveRESTRenameIntent) async throws -> Bool {
        try await access {
            try await store.contains(account: rename.account) { rename.touches($0.name, in: $0.trail) }
        }
    }
    func overlaps(_ trash: KDriveFileTrashIntent) async throws -> Bool {
        try await access { try await store.contains(account: trash.account) { trash.touches($0.name, in: $0.trail) } }
    }
    func pending(in page: KDriveRESTPage) async throws -> [KDriveRESTFileCopyReview] {
        try await access {
            try await store.pending(account: KDriveRESTTextRules.accountBinding(page.account), allowingMissingState: true)
                .map { .init(intent: $0) }
        }
    }
    func reserve(_ review: KDriveRESTFileCopyReview) async throws -> Reservation { try await access { try await store.reserve(review.intent) } }
    func revalidate(_ held: Reservation) async throws { try await access { try await store.revalidate(held) } }

    func acknowledge(_ item: KDriveRESTItem, for held: Reservation) async throws {
        // Only a complete, checked reply reaches here. Save its identity even
        // if Stop arrived before the reply was returned to the caller.
        try await Task.detached(priority: .utility) {
            try await access {
                let intent = held.intent
                let receipt = try Acknowledgement(item, for: intent)
                try await store.revalidate(held)
                try await acknowledgements.locked(create: true) { area in
                    guard let area, try OperationJournal.privateDirectoryEntries(in: area, limit: 64)
                        .filter({ !Self.acknowledgementNamespace.isInfrastructure($0) }).count < 32
                    else { throw KDriveRESTFileCopyFailure.activityUnavailable }
                    let bytes = try JSONEncoder().encode(receipt)
                    guard bytes.count <= Acknowledgement.maximumBytes else { throw KDriveRESTFileCopyFailure.activityUnavailable }
                    try OperationJournal.writePrivateRecord(bytes, name: Acknowledgement.recordName(intent.id), anchor: area)
                    guard try Self.reserveAcknowledgement(for: intent, in: area)?.intent == receipt
                    else { throw KDriveRESTFileCopyFailure.activityUnavailable }
                }
            }
        }.value
    }

    func acknowledgement(for held: Reservation) async throws -> KDriveRESTFileCopyAcknowledgement? {
        try await access {
            try await store.revalidate(held)
            return try await acknowledgements.locked(create: false) { area in
                guard let area else { return nil }
                return try Self.reserveAcknowledgement(for: held.intent, in: area)?.intent
            }
        }
    }

    func retire(_ held: Reservation) async throws {
        try await access {
            try await store.revalidate(held)
            try await acknowledgements.locked(create: false) { area in
                let intent = held.intent
                guard let area, let receipt = try Self.reserveAcknowledgement(for: intent, in: area) else { return }
                let name = Acknowledgement.recordName(intent.id)
                // If cleanup stops here, the original submitted intent still
                // describes an uncertain copy without a checked result.
                try receipt.retire(name, in: area) { try Self.readAcknowledgement(for: intent, in: area) }
            }
            try await store.retire(held)
        }
    }

    private static func reserveAcknowledgement(for intent: KDriveRESTFileCopyIntent, in area: DirectoryAnchor) throws
        -> AcknowledgementReservation? {
        do {
            guard let receipt = try AcknowledgementReservation.open(Acknowledgement.recordName(intent.id), in: area, read: {
                try readAcknowledgement(for: intent, in: area)
            }) else { throw KDriveRESTFileCopyFailure.activityUnavailable }
            return receipt
        } catch FileOperationFailure.notFound { return nil }
    }

    private static func readAcknowledgement(for intent: KDriveRESTFileCopyIntent, in area: DirectoryAnchor) throws -> Acknowledgement {
        let bytes = try OperationJournal.readPrivateRecord(name: Acknowledgement.recordName(intent.id), anchor: area,
            maximumBytes: Acknowledgement.maximumBytes)
        let receipt = try JSONDecoder().decode(Acknowledgement.self, from: bytes)
        try receipt.validate(for: intent)
        return receipt
    }

    private func access<Value>(_ perform: () async throws -> Value) async throws -> Value {
        do { return try await perform() }
        catch is CancellationError { throw CancellationError() }
        catch PrivateProviderIntentFailure.overlapping { throw KDriveRESTFileCopyFailure.awaitingReview }
        catch { throw KDriveRESTFileCopyFailure.activityUnavailable }
    }
}
