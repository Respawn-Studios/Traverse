import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
import ExplorerCore
import FileOperations
import Foundation

@_spi(ApplicationOwnership)
public struct OneDriveChecksumComparison: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable { case matches, differentSize, differentChecksum }

    public let outcome: Outcome
    public let algorithms: [String]

    static func localWork<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await ResidentChecksumRead.run(changed: OneDriveFailure.localChecksumChanged,
            unavailable: .localChecksumUnavailable, operation)
    }
}

/// The provider’s checksum complements checked item and content tags. QuickXor
/// detects ordinary byte changes without making a cryptographic guarantee.
struct OneDriveContentWitness: Equatable, Sendable {
    let itemTag: String
    let contentTag: String
    let length: Int
    private let quickXor: Data?
    private let sha1: String?

    var hasHashes: Bool { quickXor != nil || sha1 != nil }

    func compare(_ source: ResidentLocalFileSource) throws -> OneDriveChecksumComparison {
        let check = { try Task.checkCancellation() }
        let outcome: OneDriveChecksumComparison.Outcome = try source.withRegularFile(requiresUnquarantinedSource: false,
            check: check) { fd in
            guard source.byteCount == length else { return .differentSize }
            let bytes = try boundedRegularFileBytes(fd, maximumBytes: length, checkCancellation: check)
            return try matches(bytes) ? .matches : .differentChecksum
        }
        let algorithms = [quickXor == nil ? nil : "QuickXor", sha1 == nil ? nil : "SHA-1"].compactMap { $0 }
        return .init(outcome: outcome, algorithms: algorithms)
    }

    var contentFingerprint: Data {
        var metadata = Data("\(length)\0\(contentTag)\0\(sha1 ?? "")\0".utf8)
        if let quickXor { metadata.append(quickXor) }
        return Data(SHA256.hash(data: metadata))
    }

    var conditionalItemTag: String? {
        guard let tag = WebDAVETag(itemTag), tag.isStrong else { return nil }
        return tag.value
    }

    init?(itemTag: String?, contentTag: String?, length: Int64?, quickXor: String?, sha1: String?,
          maximumBytes: Int = CloudDownloadProducer.maximumBufferedBytes) {
        guard let itemTag, Self.validTag(itemTag), let contentTag, Self.validTag(contentTag),
              let length, (0...Int64(maximumBytes)).contains(length) else { return nil }
        if let quickXor {
            guard quickXor.utf8.count == 28, let bytes = Data(base64Encoded: quickXor),
                  bytes.count == 20, bytes.base64EncodedString() == quickXor else { return nil }
            self.quickXor = bytes
        } else { self.quickXor = nil }
        if let sha1 {
            let key = sha1.lowercased()
            guard sha1.utf8.count == 40, key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { return nil }
            self.sha1 = key
        } else { self.sha1 = nil }
        guard length == 0 || self.quickXor != nil || self.sha1 != nil else { return nil }
        self.itemTag = itemTag
        self.contentTag = contentTag
        self.length = Int(length)
    }

    static func validTag(_ value: String) -> Bool {
        (1...512).contains(value.utf8.count) && !value.hasPrefix("W/")
            && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    func matches(_ body: Data) throws -> Bool {
        try Task.checkCancellation()
        guard body.count == length else { return false }
        if let quickXor, try OneDriveQuickXor.compute(body) != quickXor { return false }
        if let sha1, Insecure.SHA1.hash(data: body).map({ String(format: "%02x", $0) }).joined() != sha1 { return false }
        try Task.checkCancellation()
        return true
    }

    func matches(_ upload: OneDriveUploadFingerprint) -> Bool {
        length == upload.length && (quickXor == nil || quickXor == upload.quickXor) && (sha1 == nil || sha1 == upload.sha1)
    }

    actor Stream {
        private let expected: OneDriveContentWitness
        private var quickXor = OneDriveQuickXor.Accumulator()
        private var sha1 = Insecure.SHA1()
        private var received = 0

        init(_ expected: OneDriveContentWitness) { self.expected = expected }

        func append(_ chunk: Data, at offset: Int) throws {
            guard offset == received, !chunk.isEmpty, chunk.count <= expected.length - received else {
                throw OneDriveFailure.changed
            }
            try Task.checkCancellation()
            if expected.quickXor != nil { try quickXor.update(chunk) }
            if expected.sha1 != nil { sha1.update(data: chunk) }
            received += chunk.count
        }

        func matches() -> Bool {
            guard received == expected.length else { return false }
            if let digest = expected.quickXor, digest != quickXor.value() { return false }
            if let digest = expected.sha1, digest != sha1.finalize().map({ String(format: "%02x", $0) }).joined() { return false }
            return true
        }
    }
}

enum OneDriveQuickXor {
    static func compute(_ body: Data) throws -> Data {
        var hash = Accumulator()
        try hash.update(body)
        try Task.checkCancellation()
        return hash.value()
    }

    struct Accumulator: Sendable {
        private var digest = [UInt8](repeating: 0, count: 20)
        private var bit = 0
        private var length: UInt64 = 0

        mutating func update(_ body: Data) throws {
            try body.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                for index in bytes.indices {
                    if index.isMultiple(of: 4_096) { try Task.checkCancellation() }
                    let slot = bit / 8, shift = bit % 8
                    let value = bytes[index]
                    digest[slot] ^= value << shift
                    if shift > 0 { digest[(slot + 1) % 20] ^= value >> (8 - shift) }
                    bit = (bit + 11) % 160
                }
            }
            length += UInt64(body.count)
        }

        func value() -> Data {
            var result = digest
            for index in 0..<8 { result[12 + index] ^= UInt8(truncatingIfNeeded: length >> (index * 8)) }
            return Data(result)
        }
    }
}
