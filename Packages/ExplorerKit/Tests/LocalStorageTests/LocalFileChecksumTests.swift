import Darwin
import FileOperations
import Foundation
import LocalStorage
import Testing

@Suite("LocalFileChecksum")
struct LocalFileChecksumTests {
    @Test func computesAllAlgorithmsInSinglePinnedPassAndRejectsSymlinksAndTOCTOU() async throws {
        let dir = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("sample.txt")
        try Data("abc".utf8).write(to: file)

        var info = stat()
        try #require(file.withUnsafeFileSystemRepresentation { $0.map { lstat($0, &info) } ?? -1 } == 0)
        let selection = try #require(LocalFileChecksumSelection(matching: file, observed: info))

        let fs = LocalFileSystem()
        let report = try await fs.checksums(for: selection)
        let shaOnly = try await fs.sha256(for: selection)

        #expect(report.byteCount == 3)
        #expect(report.digests[.sha256] == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(report.digests[.sha256] == shaOnly)
        #expect(report.digests[.sha512] == "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f")
        #expect(report.digests[.md5] == "900150983cd24fb0d6963f7d28e17f72")
        #expect(report.digests[.crc32] == "352441c2")

        // Symlink must be refused at selection time
        let link = dir.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        var linkInfo = stat()
        try #require(link.withUnsafeFileSystemRepresentation { $0.map { lstat($0, &linkInfo) } ?? -1 } == 0)
        #expect(LocalFileChecksumSelection(matching: link, observed: linkInfo) == nil)

        // Modifying the file after observation must trigger TOCTOU refusal
        try Data("abcd".utf8).write(to: file)
        await #expect(throws: Error.self) {
            _ = try await fs.checksums(for: selection)
        }
    }
}
