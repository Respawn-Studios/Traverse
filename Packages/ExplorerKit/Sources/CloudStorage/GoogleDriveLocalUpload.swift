import FileOperations

@_spi(ApplicationOwnership)
public struct GoogleDriveFilesUploadOutcome: Sendable {
    public let items: [GoogleDriveCopyOutcome]
    public let interruption: (any Error)?
}
import Foundation

/// One explicitly selected resident file. The upload sends its data fork to a
/// new Drive ID and has no local move or removal authority.
@_spi(ApplicationOwnership)
public struct GoogleDriveLocalUpload: Sendable {
    public static let maximumGroupCount = 4
    public static let maximumBytes = 4 << 20
    public static let maximumSingleFileBytes = 64 << 20
    public var name: String { source.url.lastPathComponent }
    public var byteCount: Int { source.byteCount }
    private let source: ResidentLocalFileSource

    init(source: ResidentLocalFileSource) { self.source = source }

    static func observe(_ url: URL, excluding cloudRoots: [URL], allowingLargeFile: Bool,
                        matching expected: FileOperationSelection? = nil,
                        matchingParent: EntrySnapshot? = nil,
                        matchingLeaf: EntrySnapshot? = nil,
                        check: () throws -> Void) throws -> Self {
        guard GoogleDriveCopyHistory.validName(url.lastPathComponent) else { throw GoogleDriveFailure.localUploadUnavailable }
        let maximum = allowingLargeFile ? Self.maximumSingleFileBytes : Self.maximumBytes
        return try withSourceErrors {
            .init(source: try ResidentLocalFileSource.observe(url, maximumBytes: maximum, excluding: cloudRoots,
                matching: expected, matchingParent: matchingParent, matchingLeaf: matchingLeaf, check: check))
        }
    }

    func read(excluding roots: [URL] = [], check: () throws -> Void) throws -> Data {
        guard byteCount <= Self.maximumBytes else { throw GoogleDriveFailure.responseLimit }
        return try Self.withSourceErrors { try source.read(excluding: roots, requiresUnquarantinedSource: false, check: check) }
    }

    func capture(in spool: ProviderTransferSpool, excluding roots: [URL] = [], check: () throws -> Void) throws -> ProviderStagedTransferBody {
        guard byteCount > Self.maximumBytes else { throw GoogleDriveFailure.responseLimit }
        return try Self.withSourceErrors {
            var body: ProviderStagedTransferBody?
            try source.validate(excluding: roots, requiresUnquarantinedSource: false, check: check) { body = try spool.capture($0, check: check) }
            guard let body, body.length == byteCount else { throw GoogleDriveFailure.localUploadChanged }
            return body
        }
    }

    func validate(excluding roots: [URL] = [], check: () throws -> Void) throws {
        try Self.withSourceErrors { try source.validate(excluding: roots, requiresUnquarantinedSource: false, check: check) }
    }

    private static func withSourceErrors<Value>(_ use: () throws -> Value) throws -> Value {
        do { return try use() }
        catch ResidentLocalFileSource.Failure.unavailable { throw GoogleDriveFailure.localUploadUnavailable }
        catch ResidentLocalFileSource.Failure.changed { throw GoogleDriveFailure.localUploadChanged }
        catch ResidentLocalFileSource.Failure.tooLarge { throw GoogleDriveFailure.responseLimit }
        catch let failure as GoogleDriveFailure { throw failure }
        catch is CancellationError { throw CancellationError() }
        catch { throw GoogleDriveFailure.localUploadUnavailable }
    }
}
