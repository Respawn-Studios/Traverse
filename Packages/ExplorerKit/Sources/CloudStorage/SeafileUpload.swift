@_spi(ApplicationOwnership) import ExplorerCore
import FileOperations
import Foundation

@_spi(ApplicationOwnership)
public struct SeafileUploadSelection: Sendable, CustomReflectable {
    public static let maximumBytes = 4 << 20
    private let source: ResidentLocalFileSource
    private let access: any Sendable
    public var name: String { source.url.lastPathComponent }
    public var byteCount: Int { source.byteCount }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    public static func observe(_ url: URL, excluding roots: [URL], retaining access: any Sendable,
                               matching observation: FileOperationSelection? = nil, listedRow: FileEntry? = nil) async throws -> Self {
        try await work {
            let source = try ResidentLocalFileSource.observe(url, maximumBytes: maximumBytes, excluding: roots,
                matching: observation, listedRow: listedRow, check: { try Task.checkCancellation() })
            guard source.byteCount >= 0 else { throw SeafileFailure.localUploadUnavailable }
            return .init(source: source, access: access)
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

    fileprivate static func work<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        let worker = Task.detached(priority: .userInitiated) {
            do { return try DatalessFilePolicy.withoutMaterialization { try operation() } }
            catch ResidentLocalFileSource.Failure.changed { throw SeafileFailure.localUploadChanged }
            catch ResidentLocalFileSource.Failure.tooLarge { throw SeafileFailure.responseLimit }
            catch ResidentUploadFolder.Failure.changed { throw SeafileFailure.localUploadChanged }
            catch let failure as SeafileFailure { throw failure }
            catch is CancellationError { throw CancellationError() }
            catch { throw SeafileFailure.localUploadUnavailable }
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}

@_spi(ApplicationOwnership)
public struct SeafileUploadFolder: Sendable, CustomReflectable {
    private let folder: ResidentUploadFolder
    var files: [CloudUploadGroup.File<ResidentLocalFileSource>] { folder.files }
    public var name: String { folder.name }
    public var fileNames: [String] { folder.fileNames }
    public var byteCount: Int { files.reduce(0) { $0 + $1.bytes } }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    public static func observe(_ url: URL, excluding roots: [URL], retaining access: any Sendable,
                               matching selection: FileOperationSelection? = nil) async throws -> Self {
        try await SeafileUploadSelection.work {
            do {
                return .init(folder: try ResidentUploadFolder.observe(url, excluding: roots, retaining: access,
                    acceptsName: SeafileUploadIntent.acceptsName, matches: SeafileUploadRoot.namesMatch, allowsEmptyFiles: false,
                    matching: selection))
            } catch ResidentUploadFolder.Failure.changed { throw SeafileFailure.localUploadChanged }
            catch is CancellationError { throw CancellationError() }
            catch { throw SeafileFailure.invalidUploadFolder }
        }
    }

    func validate(excluding roots: [URL]) async throws {
        try await SeafileUploadSelection.work { try folder.validate(excluding: roots) }
    }

    func read(_ file: ResidentLocalFileSource, excluding roots: [URL]) async throws -> Data {
        try await SeafileUploadSelection.work { try folder.read(file, excluding: roots) }
    }
}

@_spi(ApplicationOwnership)
public struct SeafileFolderUploadReport: Sendable {
    public let folder: SeafileUploadOutcome
    public let files: CloudUploadGroupReport?
}

/// A complete folder listing lets a reviewed group distinguish its own addition
/// from a concurrent change before it considers the next file.
struct SeafileUploadRoot: Equatable, Sendable {
    private enum Entry: Equatable, Sendable {
        case directory(version: String)
        case file(SeafileItem.StoredFile)

        init(_ item: SeafileItem) throws {
            // The enclosing folder receives a new version after a write. An
            // unchanged child keeps its own content-addressed version.
            if let version = item.folder?.directories.last?.version { self = .directory(version: version) }
            else if let file = item.storedFile { self = .file(file) }
            else { throw SeafileFailure.changed }
        }
    }

    private let folder: SeafileLocation
    let version: String
    private let entries: [Data: Entry]

    init(_ page: SeafilePage) throws {
        guard page.canUploadNewFile, !page.isIncomplete, let version = page.directoryVersion
        else { throw SeafileFailure.uploadUnavailable }
        self.folder = page.folder
        self.version = version
        var entries: [Data: Entry] = [:]
        for item in page.items {
            try Task.checkCancellation()
            guard entries.updateValue(try Entry(item), forKey: Data(item.name.utf8)) == nil else {
                throw SeafileFailure.changed
            }
        }
        self.entries = entries
    }

    static func namesMatch(_ first: String, _ second: String) -> Bool {
        first.compare(second, options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX")) == .orderedSame
    }

    func requireVacant(_ name: String) throws {
        guard !entries.keys.contains(where: { Self.namesMatch(String(decoding: $0, as: UTF8.self), name) })
        else { throw SeafileFailure.nameInUse }
    }

    func checkAdding(_ item: SeafileItem, in observed: SeafilePage) throws -> Self {
        try requireVacant(item.name)
        let next = try Self(observed)
        var expected = entries
        expected[Data(item.name.utf8)] = try Entry(item)
        guard next.folder.matchesNamedFolder(folder), next.version != version, next.entries == expected else { throw SeafileFailure.changed }
        return next
    }
}

@_spi(ApplicationOwnership)
public enum SeafileNewItemKind: String, Codable, Sendable {
    case folder, textFile

    var operation: String { self == .folder ? "mkdir" : "create" }
    var endpoint: String { self == .folder ? "dir" : "file" }

    func acceptsName(_ name: String) -> Bool {
        SeafileUploadIntent.acceptsName(name)
    }
}

struct SeafileUploadIntent: PrivateProviderIntent {
    static let maximumBytes = 8_192
    private static let maximumNameBytes = 180
    let version: Int
    let id: UUID
    let account: Data
    let libraryID: String
    let libraryName: String
    let name: String
    let byteCount: Int
    let digest: Data
    var newItem: SeafileNewItemKind?
    var parent: [String]? = nil
    var recordName: String { "upload-" + id.uuidString + ".json" }
    var directories: [String] { parent ?? [] }
    var path: String { "/" + directories.joined(separator: "/") }
    var itemPath: String { "/" + (directories + [name]).joined(separator: "/") }

    func matchesFolder(_ folder: SeafileLocation, connectionID: UUID) -> Bool {
        folder.connectionID == connectionID && folder.nameSearch == nil
            && folder.library == .init(id: libraryID, name: libraryName) && folder.directories.count == directories.count
            && zip(folder.directories, directories).allSatisfy { $0.name.utf8.elementsEqual($1.utf8) }
    }

    func validate() throws {
        let payloadIsValid: Bool
        if let newItem {
            let validLocation = (version == 2 && parent == nil) || (version == 4 && parent.map(Self.validParent) == true)
            payloadIsValid = validLocation && newItem.acceptsName(name) && byteCount == 0 && digest.isEmpty
                && (newItem != .folder || directories.count < SeafileLocation.maximumDirectoryDepth)
        } else {
            let validLocation = (version == 1 && parent == nil) || (version == 3 && parent.map(Self.validParent) == true)
            payloadIsValid = validLocation && (1...SeafileUploadSelection.maximumBytes).contains(byteCount) && digest.count == 32
        }
        guard payloadIsValid, account.count == 32, UUID(uuidString: libraryID)?.uuidString.lowercased() == libraryID,
              WebDAVServer.validCredential(libraryName, limit: 512), Self.acceptsName(name)
        else { throw SeafileFailure.activityUnavailable }
    }

    func overlaps(_ other: Self) -> Bool {
        libraryID == other.libraryID && path.utf8.elementsEqual(other.path.utf8) && (SeafileUploadRoot.namesMatch(name, other.name)
            || acceptsResultName(other.name) || other.acceptsResultName(name))
    }

    static func validParent(_ names: [String]) -> Bool {
        (1...SeafileLocation.maximumDirectoryDepth).contains(names.count) && names.joined(separator: "/").utf8.count < 4_096
            && names.allSatisfy { WebDAVServer.wireSegment($0) != nil && $0.utf8.count <= 255 }
    }

    static func acceptsName(_ name: String) -> Bool {
        name.utf8.count <= maximumNameBytes && WebDAVServer.wireSegment(name) != nil
            && !name.hasPrefix(".") && !name.hasSuffix(".")
            && !name.contains("\"") && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func acceptsResultName(_ offered: String) -> Bool {
        if offered.utf8.elementsEqual(name.utf8) { return true }
        let path = name as NSString
        let ext = path.pathExtension
        let prefix = (ext.isEmpty ? name : path.deletingPathExtension) + " ("
        let suffix = ext.isEmpty ? ")" : ")." + ext
        let bytes = offered.utf8
        guard bytes.starts(with: prefix.utf8), bytes.reversed().starts(with: suffix.utf8.reversed()),
              bytes.count > prefix.utf8.count + suffix.utf8.count else { return false }
        let digits = bytes.dropFirst(prefix.utf8.count).dropLast(suffix.utf8.count)
        return (1...4).contains(digits.count) && digits.first != 48 && digits.allSatisfy { (48...57).contains($0) }
    }
}

struct SeafileUploadAcknowledgement: Codable, Equatable, Sendable {
    static let maximumBytes = 2_048
    let id: UUID
    let account: Data
    let name: String
    let objectID: String
    let byteCount: Int

    static func recordName(for id: UUID) -> String { "accepted-" + id.uuidString + ".json" }

    func validate(for intent: SeafileUploadIntent) throws {
        guard intent.newItem == nil, id == intent.id, account == intent.account,
              byteCount == intent.byteCount, intent.acceptsResultName(name),
              name.utf8.count <= 255, WebDAVServer.wireSegment(name) != nil,
              objectID.utf8.count == 40, objectID.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw SeafileFailure.activityUnavailable }
    }

    func matches(_ item: SeafileItem) -> Bool {
        item.name.utf8.elementsEqual(name.utf8)
            && item.storedFile?.objectID == objectID && item.storedFile?.bytes == Int64(byteCount)
    }
}

@_spi(ApplicationOwnership)
public enum SeafileUploadOutcome: Sendable, Equatable {
    case created(name: String, localRecordRetained: Bool)
    case needsReview, stoppedWithLocalRecord
}

@_spi(ApplicationOwnership)
public enum SeafileUploadState: Sendable, Equatable {
    case acknowledgedCopy(name: String)
    case unverifiedAcknowledgedCopy(name: String)
    case matchingCopy(name: String)
    case noMatchingCopy, cannotIdentifyCopy
}

@_spi(ApplicationOwnership)
public struct SeafileUploadReview: Identifiable, Sendable, CustomReflectable {
    let intent: SeafileUploadIntent
    public var id: UUID { intent.id }
    public var title: String { ([intent.libraryName] + intent.directories + [intent.name]).joined(separator: " / ") }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

struct SeafileLibraryIntent: PrivateProviderIntent {
    struct Rename: Codable, Equatable, Sendable {
        let libraryID: String
        let originalName: String
        let root: String
        let head: String

        func isValid(for name: String) -> Bool {
            UUID(uuidString: libraryID)?.uuidString.lowercased() == libraryID
                && SeafileUploadIntent.acceptsName(originalName) && !SeafileUploadRoot.namesMatch(originalName, name)
                && [root, head].allSatisfy { id in
                    id.utf8.count == 40 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
                }
        }
    }

    static let maximumBytes = 2_048
    let version: Int
    let id: UUID
    let account: Data
    let name: String
    let rename: Rename?
    var recordName: String { "library-" + id.uuidString + ".json" }

    init(id: UUID, account: Data, name: String, rename: Rename? = nil) {
        version = rename == nil ? 1 : 2
        self.id = id
        self.account = account
        self.name = name
        self.rename = rename
    }

    func validate() throws {
        guard account.count == 32, SeafileUploadIntent.acceptsName(name),
              (version == 1 && rename == nil) || (version == 2 && rename?.isValid(for: name) == true)
        else { throw SeafileFailure.activityUnavailable }
    }

    func overlaps(_ other: Self) -> Bool {
        if let rename, other.rename?.libraryID == rename.libraryID { return true }
        let names = [name, rename?.originalName].compactMap { $0 }
        let others = [other.name, other.rename?.originalName].compactMap { $0 }
        return names.contains { name in others.contains { SeafileUploadRoot.namesMatch(name, $0) } }
    }
}

@_spi(ApplicationOwnership)
public struct SeafileLibraryCreationReview: Identifiable, Sendable, CustomReflectable {
    let intent: SeafileLibraryIntent
    public var id: UUID { intent.id }
    public var name: String { intent.name }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct SeafileLibraryRenameReview: Identifiable, Sendable, CustomReflectable {
    let intent: SeafileLibraryIntent
    public var id: UUID { intent.id }
    public var name: String { intent.name }
    public var originalName: String { intent.rename?.originalName ?? "" }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public enum SeafileLibraryReview: Sendable {
    case creation(SeafileLibraryCreationReview), rename(SeafileLibraryRenameReview)
}

@_spi(ApplicationOwnership)
public enum SeafileLibraryRenameState: Equatable, Sendable {
    case originalNameVisible, newNameVisible, cannotIdentifyLibrary
}

@_spi(ApplicationOwnership)
public enum SeafileLibraryCreationState: Equatable, Sendable {
    case matchingEmptyLibrary, nameVacant, cannotIdentifyLibrary
}

@_spi(ApplicationOwnership)
public struct SeafileUploadHistory: Sendable {
    typealias Reservation = ProviderRecordReservation<SeafileUploadIntent>
    typealias LibraryReservation = ProviderRecordReservation<SeafileLibraryIntent>
    private typealias AcknowledgementReservation = ProviderRecordReservation<SeafileUploadAcknowledgement>
    private static let namespace = PrivateProviderRecords.Namespace(leaf: "seafile-upload-activity",
        marker: ".traverse-seafile-upload-v1", markerBytes: Data("Traverse Seafile upload records v1\n".utf8))
    private static let libraryNamespace = PrivateProviderRecords.Namespace(leaf: "seafile-library-activity",
        marker: ".traverse-seafile-library-v1", markerBytes: Data("Traverse Seafile library creation v1\n".utf8))
    private static let acknowledgementNamespace = PrivateProviderRecords.Namespace(leaf: "seafile-upload-acknowledgements",
        marker: ".traverse-seafile-accepted-v1", markerBytes: Data("Traverse Seafile upload acknowledgements v1\n".utf8))
    private let records: PrivateProviderIntents<SeafileUploadIntent>
    private let libraries: PrivateProviderIntents<SeafileLibraryIntent>
    private let acknowledgements: PrivateProviderRecords

    public init(stateDirectory: URL) {
        records = .init(stateDirectory: stateDirectory, namespace: Self.namespace)
        libraries = .init(stateDirectory: stateDirectory, namespace: Self.libraryNamespace)
        acknowledgements = .init(stateDirectory: stateDirectory, namespace: Self.acknowledgementNamespace)
    }

    func add(_ intent: SeafileUploadIntent) async throws -> Reservation {
        try await perform { try await records.add(intent) }
    }

    func pending(account: Data) async throws -> [SeafileUploadReview] {
        try await perform { try await records.pending(account: account).map { .init(intent: $0) } }
    }

    func reserve(_ review: SeafileUploadReview) async throws -> Reservation {
        try await perform { try await records.reserve(review.intent) }
    }

    func revalidate(_ reservation: Reservation) async throws {
        try await perform { try await records.revalidate(reservation) }
    }

    func acknowledge(_ result: SeafileUploadAcknowledgement, for reservation: Reservation) async throws {
        try await perform {
            try await records.revalidate(reservation)
            try result.validate(for: reservation.intent)
            try await acknowledgements.locked(create: true) { area in
                guard let area,
                      try OperationJournal.privateDirectoryEntries(in: area, limit: 64)
                          .filter({ !Self.acknowledgementNamespace.isInfrastructure($0) }).count < 32
                else { throw SeafileFailure.activityUnavailable }
                let encoded = try JSONEncoder().encode(result)
                guard encoded.count <= SeafileUploadAcknowledgement.maximumBytes else { throw SeafileFailure.activityUnavailable }
                try OperationJournal.writePrivateRecord(encoded, name: SeafileUploadAcknowledgement.recordName(for: result.id), anchor: area)
            }
        }
    }

    func acknowledgement(for reservation: Reservation) async throws -> SeafileUploadAcknowledgement? {
        guard reservation.intent.newItem == nil else { return nil }
        return try await perform {
            try await records.revalidate(reservation)
            return try await acknowledgements.locked(create: false) { area in
                guard let area else { return nil }
                return try Self.reserveAcknowledgement(for: reservation.intent, in: area)?.intent
            }
        }
    }

    func retire(_ reservation: Reservation) async throws {
        try await perform {
            if reservation.intent.newItem == nil {
                try await records.revalidate(reservation)
                try await acknowledgements.locked(create: false) { area in
                    let intent = reservation.intent
                    guard let area, let result = try Self.reserveAcknowledgement(for: intent, in: area) else { return }
                    let name = SeafileUploadAcknowledgement.recordName(for: intent.id)
                    // Keep the intent recoverable if interrupted while clearing local evidence.
                    try result.retire(name, in: area) { try Self.readAcknowledgement(for: intent, in: area) }
                }
            }
            try await records.retire(reservation)
        }
    }

    private static func reserveAcknowledgement(for intent: SeafileUploadIntent, in area: DirectoryAnchor) throws -> AcknowledgementReservation? {
        let name = SeafileUploadAcknowledgement.recordName(for: intent.id)
        do {
            guard let reservation = try AcknowledgementReservation.open(name, in: area, read: {
                try readAcknowledgement(for: intent, in: area)
            }) else { throw SeafileFailure.activityUnavailable }
            return reservation
        } catch FileOperationFailure.notFound { return nil }
    }

    private static func readAcknowledgement(for intent: SeafileUploadIntent, in area: DirectoryAnchor) throws -> SeafileUploadAcknowledgement {
        let name = SeafileUploadAcknowledgement.recordName(for: intent.id)
        let data = try OperationJournal.readPrivateRecord(name: name, anchor: area, maximumBytes: SeafileUploadAcknowledgement.maximumBytes)
        let result = try JSONDecoder().decode(SeafileUploadAcknowledgement.self, from: data)
        try result.validate(for: intent)
        return result
    }

    func addLibrary(_ intent: SeafileLibraryIntent) async throws -> LibraryReservation {
        try await perform { try await libraries.add(intent) }
    }

    func pendingLibraries(account: Data) async throws -> [SeafileLibraryReview] {
        try await perform {
            try await libraries.pending(account: account).map { intent in
                intent.rename == nil ? .creation(.init(intent: intent)) : .rename(.init(intent: intent))
            }
        }
    }

    func reserveLibrary(_ intent: SeafileLibraryIntent) async throws -> LibraryReservation {
        try await perform { try await libraries.reserve(intent) }
    }

    func retireLibrary(_ reservation: LibraryReservation) async throws {
        try await perform { try await libraries.retire(reservation) }
    }

    private func perform<Value>(_ work: () async throws -> Value) async throws -> Value {
        do { return try await work() }
        catch PrivateProviderIntentFailure.overlapping { throw SeafileFailure.uploadNeedsReview }
        catch is CancellationError { throw CancellationError() }
        catch { throw SeafileFailure.activityUnavailable }
    }
}
