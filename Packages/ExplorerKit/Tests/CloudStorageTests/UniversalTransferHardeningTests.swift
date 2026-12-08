import Darwin
@_spi(ApplicationOwnership) import CloudStorage
import FileOperations
import Foundation
import Testing

@testable import CloudStorage

struct UniversalTransferHardeningTests {
    private struct DummyAccess: Sendable {}

    private static func makePhysicalTempDirectory() throws -> URL {
        let raw = FileManager.default.temporaryDirectory
        try FileManager.default.createDirectory(at: raw, withIntermediateDirectories: true)
        guard let resolved = raw.withUnsafeFileSystemRepresentation({ ptr in
            ptr.flatMap { Darwin.realpath($0, nil) }
        }) else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { free(resolved) }
        let root = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
            .appendingPathComponent("traverse-transfer-hardening-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test func physicalRealpathTempFilePassesNoFollowObservation() throws {
        let dir = try Self.makePhysicalTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("sample.txt", isDirectory: false)
        try Data("hello traverse".utf8).write(to: file)
        let observed = try ResidentLocalFileSource.observe(file, maximumBytes: 1024, excluding: [], check: {})
        #expect(observed.byteCount == 14)
    }

    @Test func googleDriveResumableUploadAcceptsRealGoogleLocationTokens() throws {
        let validURL = "https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&fields=id&useContentAsIndexableText=false&supportsAllDrives=true&upload_id=ABPtcPq:abc=123+def/ghi%20_~-."
        let reply = GoogleDriveHTTPTransport.Response(status: 200, body: Data(), location: validURL, range: nil, retryAfter: nil)
        let upload = try GoogleDriveResumableUpload(started: reply)
        let chunk = try upload.put(Data(repeating: 0x41, count: 16), range: 0..<16, total: 16)
        #expect(GoogleDriveResumableUpload.permitsRequest(chunk))

        let badHost = GoogleDriveHTTPTransport.Response(status: 200, body: Data(), location: "https://evil.example/upload/drive/v3/files?upload_id=abc", range: nil, retryAfter: nil)
        #expect(throws: GoogleDriveFailure.copyNeedsReview) {
            _ = try GoogleDriveResumableUpload(started: badHost)
        }
    }

    @Test func oneDriveAllowsZeroByteAndMapsTooLargeToFileTooLarge() async throws {
        let dir = try Self.makePhysicalTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let empty = dir.appendingPathComponent("empty.txt", isDirectory: false)
        try Data().write(to: empty)
        let selected = try await OneDriveUploadSelection.observe(empty, excluding: [], retaining: DummyAccess())
        #expect(selected.byteCount == 0)

        let oversized = dir.appendingPathComponent("oversized.bin", isDirectory: false)
        try Data(repeating: 0x2A, count: OneDriveUploadSelection.maximumBytes + 16).write(to: oversized)
        await #expect(throws: OneDriveFailure.fileTooLarge) {
            _ = try await OneDriveUploadSelection.observe(oversized, excluding: [], retaining: DummyAccess(), allowsStagedFile: false)
        }
    }

    @Test func s3AndSeafileAcceptZeroByteUploads() async throws {
        let dir = try Self.makePhysicalTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let empty = dir.appendingPathComponent("zero.txt", isDirectory: false)
        try Data().write(to: empty)

        let s3 = try await S3UploadSource.observe(empty, excluding: [], retaining: DummyAccess())
        #expect(s3.byteCount == 0)

        let seafile = try await SeafileUploadSelection.observe(empty, excluding: [], retaining: DummyAccess())
        #expect(seafile.byteCount == 0)
    }
}
