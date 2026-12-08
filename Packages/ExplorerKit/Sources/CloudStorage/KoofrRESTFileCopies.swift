import CryptoKit
import ExplorerCore
import FileOperations
import Foundation

@_spi(ApplicationOwnership)
public enum KoofrRESTFileCopyFailure: Error, Equatable, Sendable {
    case unavailable, invalidName, nameInUse, activityUnavailable, awaitingReview, localFileUnavailable, localFileChanged, unsupportedText
    case localFileTooLarge, singleFileTooLarge

    public var userMessage: String {
        switch self {
        case .unavailable: "Open the root of your primary Koofr storage with file creation enabled."
        case .invalidName: "Enter a valid Koofr filename."
        case .nameInUse: "A file or folder in Koofr already uses this name."
        case .activityUnavailable: "Traverse couldn’t access its local Koofr Activity."
        case .awaitingReview: "Check the pending file in Koofr Activity before trying again."
        case .localFileUnavailable: "Choose a file stored on this Mac."
        case .localFileTooLarge: "Choose files of up to 4 MiB each."
        case .singleFileTooLarge: "Choose a file up to 16 MiB."
        case .localFileChanged: "The selected local file changed. Choose it again before uploading."
        case .unsupportedText: "Choose a UTF-8 text file of up to 64 KiB in the Koofr storage root."
        }
    }
}

@_spi(ApplicationOwnership)
public struct KoofrRESTUploadSelection: Sendable, CustomReflectable {
    public static let maximumBytes = 4 << 20
    public static let maximumSingleFileBytes = 16 << 20
    private let source: ResidentLocalFileSource
    private let access: any Sendable

    public var name: String { source.url.lastPathComponent }
    public var byteCount: Int { source.byteCount }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    public static func observe(_ url: URL, excluding roots: [URL], retaining access: any Sendable,
                               matching selection: FileOperationSelection? = nil, listedRow: FileEntry? = nil,
                               allowingLargerSingleFile: Bool = false) async throws -> Self {
        let limit = allowingLargerSingleFile ? maximumSingleFileBytes : maximumBytes
        do {
            return try await localWork {
                let source = try ResidentLocalFileSource.observe(url, maximumBytes: limit, excluding: roots,
                    matching: selection, listedRow: listedRow, check: { try Task.checkCancellation() })
                return .init(source: source, access: access)
            }
        } catch KoofrRESTFileCopyFailure.localFileTooLarge where allowingLargerSingleFile {
            throw KoofrRESTFileCopyFailure.singleFileTooLarge
        }
    }

    func read(excluding roots: [URL]) async throws -> Data {
        try await Self.localWork {
            defer { withExtendedLifetime(access) {} }
            return try source.read(excluding: roots, requiresUnquarantinedSource: false, check: { try Task.checkCancellation() })
        }
    }

    private static func localWork<Value: Sendable>(_ use: @escaping @Sendable () throws -> Value) async throws -> Value {
        let worker = Task.detached(priority: .userInitiated) {
            do { return try DatalessFilePolicy.withoutMaterialization { try use() } }
            catch is CancellationError { throw CancellationError() }
            catch ResidentLocalFileSource.Failure.changed { throw KoofrRESTFileCopyFailure.localFileChanged }
            catch ResidentLocalFileSource.Failure.tooLarge { throw KoofrRESTFileCopyFailure.localFileTooLarge }
            catch { throw KoofrRESTFileCopyFailure.localFileUnavailable }
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}

struct KoofrRESTFileCopyIntent: PrivateProviderIntent {
    static let maximumBytes = 4 << 10
    let version: Int
    let id: UUID
    let account: Data
    let name: String
    let byteCount: Int
    let sha256: Data
    let md5: String
    private let kind: Kind?
    private let folder: [String]?
    private enum Kind: String, Codable { case folder }

    init(account: Data, name: String, bytes: Data, creatingFolder: Bool = false, folderNames: [String] = []) {
        version = if folderNames.isEmpty { 1 } else { bytes.isEmpty ? 2 : 3 }
        id = UUID()
        self.account = account
        self.name = name
        byteCount = bytes.count
        sha256 = Data(SHA256.hash(data: bytes))
        md5 = Insecure.MD5.hash(data: bytes).map { String(format: "%02x", Int($0)) }.joined()
        kind = creatingFolder ? .folder : nil
        folder = folderNames.isEmpty ? nil : folderNames
    }

    var recordName: String { "koofr-file-" + id.uuidString + ".json" }
    var createsFolder: Bool { kind == .folder }
    var folderNames: [String] { folder ?? [] }
    var folderPath: String { KoofrRESTPath.absolute(folderNames) }
    var itemPath: String { KoofrRESTPath.absolute(folderNames + [name]) }

    func validate() throws {
        let validDestination = switch version {
        case 1: folder == nil
        case 2: !folderNames.isEmpty && KoofrRESTPath.validFolderNames(folderNames) && !createsFolder && byteCount == 0
        case 3: !folderNames.isEmpty && KoofrRESTPath.validFolderNames(folderNames) && !createsFolder && byteCount > 0
        default: false
        }
        guard validDestination, account.count == 32, Self.validName(name), itemPath.utf8.count <= KoofrRESTPath.maximumBytes,
              (0...KoofrRESTUploadSelection.maximumSingleFileBytes).contains(byteCount), sha256.count == 32,
              !createsFolder || matches(Data()),
              md5.utf8.count == 32, md5.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw KoofrRESTFileCopyFailure.activityUnavailable }
    }

    func overlaps(_ other: Self) -> Bool {
        matchesTarget(named: other.name, beneath: other.folderNames)
    }

    func matchesTarget(named candidate: String, beneath parent: [String]) -> Bool {
        folderNames.map(Self.comparisonName) == parent.map(Self.comparisonName)
            && Self.comparisonName(name) == Self.comparisonName(candidate)
    }

    func isVisible(from displayedFolder: [String]) -> Bool {
        displayedFolder.isEmpty || folderPath.utf8.elementsEqual(KoofrRESTPath.absolute(displayedFolder).utf8)
    }

    func matches(_ bytes: Data) -> Bool { bytes.count == byteCount && Data(SHA256.hash(data: bytes)) == sha256 }

    static func comparisonName(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: .init(identifier: "en_US_POSIX"))
    }

    static func validName(_ name: String) -> Bool {
        (1...255).contains(name.utf8.count) && name != "." && name != ".."
            && name.utf8.elementsEqual(name.precomposedStringWithCanonicalMapping.utf8)
            && name == name.trimmingCharacters(in: .whitespacesAndNewlines) && !name.hasSuffix(".")
            && !name.unicodeScalars.contains {
                $0.value < 0x20 || (0x7f...0x9f).contains($0.value) || $0.value > 0xffff
                    || "\\/:*?\"<>|".unicodeScalars.contains($0)
            }
    }
}

@_spi(ApplicationOwnership)
public struct KoofrRESTFileCopyReview: Sendable, Identifiable, CustomReflectable {
    let intent: KoofrRESTFileCopyIntent
    public var id: UUID { intent.id }
    public var name: String { intent.name }
    public var displayName: String { intent.folderNames.isEmpty ? name : intent.itemPath }
    public var createsFolder: Bool { intent.createsFolder }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public enum KoofrRESTFileCopyOutcome: Sendable, Equatable {
    case verified(localRecordRetained: Bool), nameInUse(localRecordRetained: Bool), notSubmitted, needsReview
}

@_spi(ApplicationOwnership)
public enum KoofrRESTFileCopyState: Sendable, Equatable {
    case matches, folderVisible, missing, different
}

@_spi(ApplicationOwnership)
public struct KoofrRESTFileCopyHistory: Sendable {
    typealias Reservation = ProviderRecordReservation<KoofrRESTFileCopyIntent>
    let stateDirectory: URL
    let journal: ProviderIntentJournal<KoofrRESTFileCopyIntent, KoofrRESTFileCopyFailure>

    public init(stateDirectory: URL) {
        self.stateDirectory = stateDirectory
        journal = .init(stateDirectory: stateDirectory, namespace: .init(leaf: "koofr-file-copies",
            marker: ".traverse-koofr-copy-v1", markerBytes: Data("Traverse Koofr file copy v1\n".utf8)),
            overlapping: .awaitingReview, unavailable: .activityUnavailable)
    }

    func add(_ intent: KoofrRESTFileCopyIntent) async throws -> Reservation { try await journal.add(intent) }
    func pending(_ account: Data) async throws -> [KoofrRESTFileCopyReview] {
        try await journal.pending(account: account).map { .init(intent: $0) }
    }
    func overlaps(_ rename: KoofrRESTFileRenameIntent) async throws -> Bool {
        try await journal.contains(account: rename.account) { rename.touches($0.name, beneath: $0.folderNames) }
    }
    func overlaps(_ save: KoofrRESTOriginalTextIntent) async throws -> Bool {
        try await journal.contains(account: save.account) { $0.matchesTarget(named: save.name, beneath: save.folderNames) }
    }
    func reserve(_ review: KoofrRESTFileCopyReview) async throws -> Reservation { try await journal.reserve(review.intent) }
    func revalidate(_ held: Reservation) async throws { try await journal.revalidate(held) }
    func retire(_ held: Reservation) async throws { try await journal.retire(held) }
}
