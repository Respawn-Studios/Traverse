import CryptoKit
import FileOperations
import Foundation

@_spi(ApplicationOwnership)
public enum KoofrRESTOriginalTextFailure: Error, Equatable, Sendable {
    case unavailable, changed, invalidText, unchanged, activityUnavailable, awaitingReview

    public var userMessage: String {
        switch self {
        case .unavailable: "Connect with original text saving enabled for this part of your primary Koofr storage."
        case .changed: "The checked Koofr file changed. Open a fresh draft before saving to it."
        case .invalidText: "Save Changes supports up to 64 KiB of UTF-8 text in the opened file’s encoding."
        case .unchanged: "The draft already matches the opened Koofr file."
        case .activityUnavailable: "Traverse couldn’t store or access the local Koofr backup."
        case .awaitingReview: "Check the earlier request for this file in Koofr Activity."
        }
    }
}

struct KoofrRESTTextRevision: Codable, Equatable, Sendable {
    let bytes: Int
    let modified: Int64
    let md5: String

    static func acceptsName(_ name: String) -> Bool {
        KoofrRESTFileCopyIntent.validName(name) && (name as NSString).pathExtension.lowercased() == "txt"
    }

    var isValid: Bool {
        (0...KoofrRESTSession.maximumEditorDraftBytes).contains(bytes) && modified > 0
            && md5.utf8.count == 32 && md5.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func md5(of data: Data) -> String {
        Insecure.MD5.hash(data: data).map { String(format: "%02x", Int($0)) }.joined()
    }
}

struct KoofrRESTOriginalTextIntent: PrivateProviderIntent {
    static let maximumBytes = 96 << 10
    let version: Int
    let id: UUID
    let account: Data
    let nameBytes: Data
    private let folder: [String]?
    let originalRevision: KoofrRESTTextRevision
    let original: Data
    let submittedSize: Int
    let submittedMD5: String
    let submittedDigest: Data

    init(account: Data, name: String, folderNames: [String] = [], revision: KoofrRESTTextRevision, original: Data, submitted: Data) {
        version = folderNames.isEmpty ? 1 : 2
        id = UUID()
        self.account = account
        nameBytes = Data(name.utf8)
        folder = folderNames.isEmpty ? nil : folderNames
        originalRevision = revision
        self.original = original
        submittedSize = submitted.count
        submittedMD5 = KoofrRESTTextRevision.md5(of: submitted)
        submittedDigest = Data(SHA256.hash(data: submitted))
    }

    var name: String { String(decoding: nameBytes, as: UTF8.self) }
    var folderNames: [String] { folder ?? [] }
    var folderPath: String { KoofrRESTPath.absolute(folderNames) }
    var itemPath: String { KoofrRESTPath.absolute(folderNames + [name]) }
    var recordName: String { "save-text-" + id.uuidString + ".json" }

    func validate() throws {
        let validFolder = switch version {
        case 1: folder == nil
        case 2: !folderNames.isEmpty && KoofrRESTPath.validFolderNames(folderNames)
        default: false
        }
        let submitted = KoofrRESTTextRevision(bytes: submittedSize, modified: originalRevision.modified, md5: submittedMD5)
        guard validFolder, itemPath.utf8.count <= KoofrRESTPath.maximumBytes,
              account.count == 32, Data(name.utf8) == nameBytes, KoofrRESTTextRevision.acceptsName(name),
              originalRevision.isValid && submitted.isValid, original.count == originalRevision.bytes,
              KoofrRESTTextRevision.md5(of: original) == originalRevision.md5, submittedDigest.count == 32,
              let text = try? TextDocumentValue.original(original), text.format.encoding == .utf8,
              text.encoded == original else { throw KoofrRESTOriginalTextFailure.activityUnavailable }
    }

    func overlaps(_ other: Self) -> Bool {
        folderNames.map(KoofrRESTFileCopyIntent.comparisonName) == other.folderNames.map(KoofrRESTFileCopyIntent.comparisonName)
            && KoofrRESTFileCopyIntent.comparisonName(name) == KoofrRESTFileCopyIntent.comparisonName(other.name)
    }

    func matchesSubmission(_ data: Data) -> Bool {
        data.count == submittedSize && Data(SHA256.hash(data: data)) == submittedDigest
    }
}

@_spi(ApplicationOwnership)
public struct KoofrRESTOriginalTextReview: Identifiable, Sendable, CustomReflectable {
    let intent: KoofrRESTOriginalTextIntent
    public var id: UUID { intent.id }
    public var name: String { intent.name }
    public var displayName: String { (intent.folderNames + [name]).joined(separator: " › ") }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public enum KoofrRESTOriginalTextState: Sendable, Equatable {
    case matchesSavedText, matchesPreviousText, different, unavailable
}

@_spi(ApplicationOwnership)
public enum KoofrRESTOriginalTextOutcome: Sendable, Equatable {
    case verified(localBackupRetained: Bool), conflict(localBackupRetained: Bool)
    case notSubmittedWithBackup, needsReview
}

@_spi(ApplicationOwnership)
public struct KoofrRESTOriginalTextSaveResult: Sendable {
    public let outcome: KoofrRESTOriginalTextOutcome
    public let refreshedPage: KoofrRESTFolderPage?
    public let nextDraft: KoofrRESTEditorDraft?
}

@_spi(ApplicationOwnership)
public struct KoofrRESTOriginalTextHistory: Sendable {
    typealias Reservation = ProviderRecordReservation<KoofrRESTOriginalTextIntent>
    let stateDirectory: URL
    let journal: ProviderIntentJournal<KoofrRESTOriginalTextIntent, KoofrRESTOriginalTextFailure>

    public init(stateDirectory: URL) {
        self.stateDirectory = stateDirectory
        journal = .init(stateDirectory: stateDirectory, namespace: .init(leaf: "koofr-text-saves",
            marker: ".traverse-koofr-text-v1", markerBytes: Data("Traverse Koofr text save v1\n".utf8)),
            overlapping: .awaitingReview, unavailable: .activityUnavailable)
    }

    func add(_ intent: KoofrRESTOriginalTextIntent) async throws -> Reservation { try await journal.add(intent) }
    func pending(_ account: Data) async throws -> [KoofrRESTOriginalTextReview] {
        try await journal.pending(account: account).map { .init(intent: $0) }
    }
    func overlaps(_ rename: KoofrRESTFileRenameIntent) async throws -> Bool {
        try await journal.contains(account: rename.account) { rename.touches($0.name, beneath: $0.folderNames) }
    }
    func overlaps(_ copy: KoofrRESTFileCopyIntent) async throws -> Bool {
        try await journal.contains(account: copy.account) { copy.matchesTarget(named: $0.name, beneath: $0.folderNames) }
    }
    func reserve(_ review: KoofrRESTOriginalTextReview) async throws -> Reservation { try await journal.reserve(review.intent) }
    func revalidate(_ held: Reservation) async throws { try await journal.revalidate(held) }
    func retire(_ held: Reservation) async throws { try await journal.retire(held) }
    func retireSettled(_ held: Reservation) async -> Bool { await journal.retireSettled(held) }
}
