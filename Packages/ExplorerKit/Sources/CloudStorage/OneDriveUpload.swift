import CryptoKit
import ExplorerCore
import FileOperations
import Foundation

@_spi(ApplicationOwnership)
public struct OneDriveUploadSelection: Sendable, CustomReflectable {
    public static let maximumBytes = 4 << 20
    public static let maximumSingleFileBytes = 64 << 20
    static let stagedSizes = (maximumBytes + 1)...maximumSingleFileBytes
    private let source: ResidentLocalFileSource
    private let access: any Sendable
    public var name: String { source.url.lastPathComponent }
    public var byteCount: Int { source.byteCount }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    public static func observe(_ url: URL, excluding cloudRoots: [URL], retaining access: any Sendable,
                               matching observation: FileOperationSelection? = nil, listedRow: FileEntry? = nil,
                               allowsStagedFile: Bool = false) async throws -> Self {
        try await work {
            let maximum = allowsStagedFile ? maximumSingleFileBytes : maximumBytes
            let source = try ResidentLocalFileSource.observe(url, maximumBytes: maximum, excluding: cloudRoots,
                matching: observation, listedRow: listedRow, check: { try Task.checkCancellation() })
            guard source.byteCount >= 0 else { throw OneDriveFailure.localUploadUnavailable }
            return .init(source: source, access: access)
        }
    }

    func read(excluding cloudRoots: [URL]) async throws -> Data {
        guard byteCount <= Self.maximumBytes else { throw OneDriveFailure.responseLimit }
        return try await Self.work {
            defer { withExtendedLifetime(access) {} }
            return try source.read(excluding: cloudRoots, requiresUnquarantinedSource: false, check: { try Task.checkCancellation() })
        }
    }

    func stage(excluding roots: [URL], into spool: ProviderTransferSpool) async throws -> OneDriveStagedUpload {
        try await Self.work {
            defer { withExtendedLifetime(access) {} }
            let check: () throws -> Void = { try Task.checkCancellation() }
            let body = try source.withRegularFile(excluding: roots, requiresUnquarantinedSource: false, check: check) { try spool.capture($0, check: check) }
            return .init(body: body, fingerprint: try OneDriveUploadFingerprint(body, check: check))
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
            catch ResidentLocalFileSource.Failure.changed { throw OneDriveFailure.localUploadChanged }
            catch ResidentLocalFileSource.Failure.tooLarge { throw OneDriveFailure.fileTooLarge }
            catch ResidentUploadFolder.Failure.changed { throw OneDriveFailure.localUploadChanged }
            catch let failure as OneDriveFailure { throw failure }
            catch is CancellationError { throw CancellationError() }
            catch { throw OneDriveFailure.localUploadUnavailable }
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}

@_spi(ApplicationOwnership)
public struct OneDriveUploadFolder: Sendable, CustomReflectable {
    private let folder: ResidentUploadFolder
    var files: [CloudUploadGroup.File<ResidentLocalFileSource>] { folder.files }
    public var name: String { folder.name }
    public var fileNames: [String] { folder.fileNames }
    public var byteCount: Int { files.reduce(0) { $0 + $1.bytes } }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    public static func observe(_ url: URL, excluding roots: [URL], retaining access: any Sendable,
                               matching selection: FileOperationSelection? = nil) async throws -> Self {
        try await OneDriveUploadSelection.work {
            do {
                return .init(folder: try ResidentUploadFolder.observe(url, excluding: roots, retaining: access,
                    acceptsName: OneDrivePublicationIntent.validName, matches: OneDrivePublicationIntent.matches,
                    allowsEmptyFiles: true, matching: selection))
            } catch ResidentUploadFolder.Failure.changed { throw OneDriveFailure.localUploadChanged }
            catch is CancellationError { throw CancellationError() }
            catch { throw OneDriveFailure.invalidUploadFolder }
        }
    }

    func validate(excluding roots: [URL]) async throws {
        try await OneDriveUploadSelection.work { try folder.validate(excluding: roots) }
    }

    func read(_ file: ResidentLocalFileSource, excluding roots: [URL]) async throws -> Data {
        try await OneDriveUploadSelection.work { try folder.read(file, excluding: roots) }
    }
}

@_spi(ApplicationOwnership)
public struct OneDriveFolderUploadReport: Sendable {
    public let folder: OneDrivePublicationOutcome
    public let files: CloudUploadGroupReport?
}

@_spi(ApplicationOwnership)
public enum OneDriveStagedUploadProgress: Sendable {
    case receiving(Int, total: Int)
    case transmitting(Int, total: Int)
    case verifying(total: Int)
}

struct OneDriveStagedUpload: Sendable {
    let body: ProviderStagedTransferBody
    let fingerprint: OneDriveUploadFingerprint

    static func seal(_ spool: ProviderTransferSpool) async throws -> Self {
        let body = try await spool.seal(expectedSHA256: nil)
        return try await OneDriveUploadSelection.work {
            .init(body: body, fingerprint: try OneDriveUploadFingerprint(body, check: { try Task.checkCancellation() }))
        }
    }

    func publishing(_ submit: (Self) async throws -> OneDrivePublicationOutcome) async throws -> OneDrivePublicationOutcome {
        let result: Result<OneDrivePublicationOutcome, Error>
        do { result = .success(try await submit(self)) }
        catch { result = .failure(error) }
        await body.closeAndDrain()
        return try result.get()
    }
}

struct OneDriveUploadFingerprint: Codable, Equatable, Sendable {
    let length: Int
    let sha256: Data
    let quickXor: Data
    let sha1: String

    static let emptyText = Self(empty: ())

    private init(empty _: Void) {
        let bytes = Data()
        length = 0
        sha256 = Data(SHA256.hash(data: bytes))
        quickXor = OneDriveQuickXor.Accumulator().value()
        sha1 = Insecure.SHA1.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    init(_ data: Data) throws {
        guard (0...OneDriveUploadSelection.maximumBytes).contains(data.count) else { throw OneDriveFailure.localUploadUnavailable }
        length = data.count
        sha256 = Data(SHA256.hash(data: data))
        quickXor = try OneDriveQuickXor.compute(data)
        sha1 = Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    init(_ body: ProviderStagedTransferBody, check: () throws -> Void) throws {
        guard OneDriveUploadSelection.stagedSizes.contains(body.length) else { throw OneDriveFailure.responseLimit }
        var xor = OneDriveQuickXor.Accumulator()
        var legacy = Insecure.SHA1()
        try body.readChunks(check: check) { chunk, _ in
            try xor.update(chunk)
            legacy.update(data: chunk)
        }
        length = body.length
        sha256 = body.digest
        quickXor = xor.value()
        sha1 = legacy.finalize().map { String(format: "%02x", $0) }.joined()
    }

    var isValid: Bool {
        (0...OneDriveUploadSelection.maximumBytes).contains(length) && hasValidDigests
    }

    var isValidStaged: Bool { OneDriveUploadSelection.stagedSizes.contains(length) && hasValidDigests }

    private var hasValidDigests: Bool {
        sha256.count == 32 && quickXor.count == 20
            && sha1.utf8.count == 40 && sha1.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}
