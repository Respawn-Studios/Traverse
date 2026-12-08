import CryptoKit
import Darwin
import Foundation

/// Cryptographic and integrity checksum algorithms computed in a single streaming pass.
public enum FileChecksumAlgorithm: String, CaseIterable, Hashable, Sendable {
    case sha256
    case sha512
    case md5
    case crc32

    public var title: String {
        switch self {
        case .sha256: "SHA-256"
        case .sha512: "SHA-512"
        case .md5: "MD5"
        case .crc32: "CRC32"
        }
    }

    public var expectedHexLength: Int {
        switch self {
        case .sha256: 64
        case .sha512: 128
        case .md5: 32
        case .crc32: 8
        }
    }
}

/// Result of verifying a user-pasted checksum string against a `FileChecksumReport`.
public enum FileChecksumVerification: Equatable, Sendable {
    case empty
    case matched(FileChecksumAlgorithm)
    case mismatched(FileChecksumAlgorithm)
    case invalid
}

/// Completed checksum digest report for one regular local file.
public struct FileChecksumReport: Equatable, Sendable {
    public let byteCount: Int64
    public let digests: [FileChecksumAlgorithm: String]
    public let elapsedSeconds: Double

    public init(byteCount: Int64, digests: [FileChecksumAlgorithm: String], elapsedSeconds: Double) {
        self.byteCount = byteCount
        self.digests = digests
        self.elapsedSeconds = elapsedSeconds
    }

    /// Matches a user-pasted hash (case-insensitive, ignoring surrounding whitespace
    /// and optional algorithm prefixes like `"sha256:"`, `"md5:"`, `"crc32:"`) against
    /// any computed digest in this report.
    public func matches(expectedHash: String) -> FileChecksumAlgorithm? {
        if case .matched(let algorithm) = verify(expectedHash: expectedHash) {
            return algorithm
        }
        return nil
    }

    /// Classifies a user-pasted hash against this report's computed digests.
    public func verify(expectedHash: String) -> FileChecksumVerification {
        guard expectedHash.utf8.prefix(257).count <= 256 else { return .invalid }
        var cleaned = expectedHash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleaned.isEmpty else { return .empty }

        let prefixes: [(String, FileChecksumAlgorithm)] = [
            ("sha256:", .sha256), ("sha-256:", .sha256),
            ("sha512:", .sha512), ("sha-512:", .sha512),
            ("md5:", .md5), ("crc32:", .crc32),
        ]
        var explicitAlgorithm: FileChecksumAlgorithm?
        for (prefix, algorithm) in prefixes where cleaned.hasPrefix(prefix) {
            cleaned = String(cleaned.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            explicitAlgorithm = algorithm
            break
        }
        guard !cleaned.isEmpty,
              cleaned.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            return .invalid
        }
        let target: FileChecksumAlgorithm?
        if let explicitAlgorithm {
            guard cleaned.utf8.count == explicitAlgorithm.expectedHexLength else { return .invalid }
            target = explicitAlgorithm
        } else {
            target = FileChecksumAlgorithm.allCases.first { $0.expectedHexLength == cleaned.utf8.count }
        }
        guard let target, let actual = digests[target] else { return .invalid }
        return actual.lowercased() == cleaned ? .matched(target) : .mismatched(target)
    }
}

/// Single-pass, non-blocking, symlink-safe streaming file checksum engine.
/// Computes SHA-256, SHA-512, MD5, and IEEE 802.3 CRC32 simultaneously in one
/// sequential POSIX descriptor read with `F_RDAHEAD` and `fstat` revalidation.
public enum StreamingFileChecksum {
    public enum Failure: Error, Equatable, Sendable {
        case unsupported
        case unavailable
        case fileChanged
        case exceededLimit
    }

    /// Reusable single-pass multi-algorithm hash accumulator shared by direct
    /// streaming reads and pinned local-file checksum reads.
    public struct Accumulator: Sendable {
        private let wantSHA256: Bool
        private let wantSHA512: Bool
        private let wantMD5: Bool
        private let wantCRC32: Bool
        private var sha256 = SHA256()
        private var sha512 = SHA512()
        private var md5 = Insecure.MD5()
        private var crc: UInt32 = 0xFFFF_FFFF

        public init(algorithms: Set<FileChecksumAlgorithm> = Set(FileChecksumAlgorithm.allCases)) {
            wantSHA256 = algorithms.contains(.sha256)
            wantSHA512 = algorithms.contains(.sha512)
            wantMD5 = algorithms.contains(.md5)
            wantCRC32 = algorithms.contains(.crc32)
        }

        public mutating func update(_ data: Data) {
            data.withUnsafeBytes { update($0) }
        }

        public mutating func update(_ slice: UnsafeRawBufferPointer) {
            if wantSHA256 { sha256.update(bufferPointer: slice) }
            if wantSHA512 { sha512.update(bufferPointer: slice) }
            if wantMD5 { md5.update(bufferPointer: slice) }
            if wantCRC32 {
                StreamingFileChecksum.crc32Table.withUnsafeBufferPointer { table in
                    var c = crc
                    for byte in slice {
                        c = table[Int((c ^ UInt32(byte)) & 0xFF)] ^ (c >> 8)
                    }
                    crc = c
                }
            }
        }

        public func finalize(byteCount: Int64, elapsedSeconds: Double) -> FileChecksumReport {
            var digests: [FileChecksumAlgorithm: String] = [:]
            if wantSHA256 { digests[.sha256] = StreamingFileChecksum.hexString(sha256.finalize()) }
            if wantSHA512 { digests[.sha512] = StreamingFileChecksum.hexString(sha512.finalize()) }
            if wantMD5 { digests[.md5] = StreamingFileChecksum.hexString(md5.finalize()) }
            if wantCRC32 { digests[.crc32] = String(format: "%08x", crc ^ 0xFFFF_FFFF) }
            return FileChecksumReport(byteCount: byteCount, digests: digests, elapsedSeconds: elapsedSeconds)
        }
    }

    private static let crc32Table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    public static func compute(
        at url: URL,
        algorithms: Set<FileChecksumAlgorithm> = Set(FileChecksumAlgorithm.allCases),
        maximumBytes: Int64? = nil,
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> FileChecksumReport {
        guard url.isFileURL, !algorithms.isEmpty else { throw Failure.unsupported }
        let worker = Task.detached(priority: .userInitiated) { () throws -> FileChecksumReport in
            try computeSync(at: url, algorithms: algorithms, maximumBytes: maximumBytes, onProgress: onProgress)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func computeSync(
        at url: URL,
        algorithms: Set<FileChecksumAlgorithm>,
        maximumBytes: Int64?,
        onProgress: (@Sendable (Int64, Int64) -> Void)?
    ) throws -> FileChecksumReport {
        try Task.checkCancellation()
        let start = CFAbsoluteTimeGetCurrent()
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            let code = errno
            if code == ELOOP || code == EISDIR { throw Failure.unsupported }
            throw Failure.unavailable
        }
        defer { close(fd) }

        var before = stat()
        guard fstat(fd, &before) == 0 else { throw Failure.unavailable }
        guard (before.st_mode & S_IFMT) == S_IFREG,
              (before.st_flags & UInt32(SF_DATALESS)) == 0 else {
            throw Failure.unsupported
        }
        let expectedSize = before.st_size
        if let maximumBytes, expectedSize > maximumBytes {
            throw Failure.exceededLimit
        }
        if expectedSize >= 1_048_576 {
            _ = fcntl(fd, F_RDAHEAD, 1)
        }

        var accumulator = Accumulator(algorithms: algorithms)

        let bufferCapacity = expectedSize >= 1_048_576
            ? 1_048_576
            : Int(min(max(expectedSize, 4_096), 262_144))
        var buffer = [UInt8](repeating: 0, count: bufferCapacity)
        var totalRead: Int64 = 0
        var lastReported: Int64 = 0
        let reportStride: Int64 = 4_194_304

        while true {
            try Task.checkCancellation()
            let received = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if received < 0 {
                if errno == EINTR { continue }
                throw Failure.unavailable
            }
            if received == 0 { break }
            totalRead += Int64(received)
            guard totalRead <= expectedSize else { throw Failure.fileChanged }
            buffer.withUnsafeBytes { raw in
                accumulator.update(UnsafeRawBufferPointer(rebasing: raw.prefix(received)))
            }
            if let onProgress, totalRead - lastReported >= reportStride {
                lastReported = totalRead
                onProgress(totalRead, expectedSize)
            }
        }

        var after = stat()
        guard fstat(fd, &after) == 0,
              totalRead == expectedSize,
              after.st_dev == before.st_dev,
              after.st_ino == before.st_ino,
              after.st_size == before.st_size,
              after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec else {
            throw Failure.fileChanged
        }

        onProgress?(totalRead, expectedSize)

        let elapsed = max(0, CFAbsoluteTimeGetCurrent() - start)
        return accumulator.finalize(byteCount: totalRead, elapsedSeconds: elapsed)
    }

    private static func hexString<D: Digest>(_ digest: D) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
