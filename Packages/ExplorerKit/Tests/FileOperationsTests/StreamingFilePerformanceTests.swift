import FileOperations
import Foundation
import Testing

@Suite("StreamingFilePerformance")
struct StreamingFilePerformanceTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("traverse-stream-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func computesExactRFCAndNISTVectorsInSinglePass() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let vectors: [(String, sha256: String, sha512: String, md5: String, crc32: String)] = [
            (
                "",
                "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
                "cf83e1357eefb8bdf1542850d66d8007d620e4050b5715dc83f4a921d36ce9ce47d0d13c5d85f2b0ff8318d2877eec2f63b931bd47417a81a538327af927da3e",
                "d41d8cd98f00b204e9800998ecf8427e",
                "00000000"
            ),
            (
                "abc",
                "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
                "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f",
                "900150983cd24fb0d6963f7d28e17f72",
                "352441c2"
            ),
            (
                "The quick brown fox jumps over the lazy dog",
                "d7a8fbb307d7809469ca9abcb0082e4f8d5651e46d3cdb762d02d0bf37c9e592",
                "07e547d9586f6a73f73fbac0435ed76951218fb7d0c8d788a309d785436bbb642e93a252a954f23912547d1e8a3b5ed6e1bfd7097821233fa0538f3db854fee6",
                "9e107d9d372bb6826bd81d3542a419d6",
                "414fa339"
            ),
        ]

        for (index, vector) in vectors.enumerated() {
            let file = dir.appendingPathComponent("vec-\(index).txt")
            try Data(vector.0.utf8).write(to: file)
            let report = try await StreamingFileChecksum.compute(at: file)
            #expect(report.byteCount == Int64(vector.0.utf8.count))
            #expect(report.digests[.sha256] == vector.sha256)
            #expect(report.digests[.sha512] == vector.sha512)
            #expect(report.digests[.md5] == vector.md5)
            #expect(report.digests[.crc32] == vector.crc32)
            #expect(report.matches(expectedHash: "  SHA256: \(vector.sha256.uppercased())  ") == .sha256)
            #expect(report.matches(expectedHash: vector.crc32.uppercased()) == .crc32)
            #expect(report.matches(expectedHash: "0000deadbeef") == nil)
        }
    }

    @Test func refusesSymlinksAndEnforcesByteLimit() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let target = dir.appendingPathComponent("real.bin")
        try Data(repeating: 0xAB, count: 1024).write(to: target)
        let link = dir.appendingPathComponent("link.bin")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        await #expect(throws: StreamingFileChecksum.Failure.unsupported) {
            _ = try await StreamingFileChecksum.compute(at: link)
        }
        await #expect(throws: StreamingFileChecksum.Failure.exceededLimit) {
            _ = try await StreamingFileChecksum.compute(at: target, maximumBytes: 512)
        }
    }

    @Test func streamsMultiMiBPayloadAccurately() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("large.bin")
        let payload = Data(repeating: 0x5A, count: 2 * 1024 * 1024)
        try payload.write(to: file)

        let report = try await StreamingFileChecksum.compute(at: file, algorithms: [.sha256, .crc32])
        #expect(report.byteCount == Int64(payload.count))
        #expect(report.digests[.sha256]?.count == 64)
        #expect(report.digests[.crc32]?.count == 8)
        #expect(report.digests[.md5] == nil)
    }

    @Test func serialTransferQueuePromotesSelectedJobsToFront() {
        var queue = SerialTransferQueue()
        let a = UUID(), b = UUID(), c = UUID(), d = UUID()
        for id in [a, b, c, d] {
            let reserved = queue.reserve(id)
            let ready = queue.markReady(id)
            #expect(reserved)
            #expect(ready)
        }

        // Promote [c, d] to front while preserving their relative order
        let moved = queue.moveWaitingToFront([c, d], expectedOrder: [a, b, c, d])
        #expect(moved)
        #expect(queue.snapshot.waiting.map(\.id) == [c, d, a, b])

        // Already at front -> returns false (no-op)
        let noop = queue.moveWaitingToFront([c], expectedOrder: [c, d, a, b])
        #expect(!noop)

        // Stale order -> refused
        let stale = queue.moveWaitingToFront([a], expectedOrder: [a, b, c, d])
        #expect(!stale)
    }

    @Test func verifiesExpectedHashesAcrossAllAlgorithms() {
        let report = FileChecksumReport(
            byteCount: 3,
            digests: [
                .sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
                .sha512: "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f",
                .md5: "900150983cd24fb0d6963f7d28e17f72",
                .crc32: "352441c2",
            ],
            elapsedSeconds: 0.001
        )
        #expect(report.verify(expectedHash: "   ") == .empty)
        #expect(report.verify(expectedHash: "  BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD  ") == .matched(.sha256))
        #expect(report.verify(expectedHash: "sha-512: ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f") == .matched(.sha512))
        #expect(report.verify(expectedHash: "md5:900150983cd24fb0d6963f7d28e17f72") == .matched(.md5))
        #expect(report.verify(expectedHash: "CRC32: 352441C2") == .matched(.crc32))
        #expect(report.verify(expectedHash: String(repeating: "0", count: 64)) == .mismatched(.sha256))
        #expect(report.verify(expectedHash: String(repeating: "f", count: 32)) == .mismatched(.md5))
        #expect(report.verify(expectedHash: "deadbeef") == .mismatched(.crc32))
        #expect(report.verify(expectedHash: "sha256:deadbeef") == .invalid)
        #expect(report.verify(expectedHash: "not-hex-at-all") == .invalid)
        #expect(report.verify(expectedHash: String(repeating: "a", count: 300)) == .invalid)
    }
}
