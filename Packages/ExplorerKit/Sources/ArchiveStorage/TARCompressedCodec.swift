import Foundation
import ExplorerCore
@_spi(ArchiveProduction) import FileOperations

/// Concrete wrapper identity is part of the prepared source proof/cache key.
/// A filename admits a candidate; the codec still verifies its complete bytes.
package enum TARCompressedCodec: String, Sendable {
    case gzip, bzip2, xz
    package static func filename(_ name: String) -> Self? {
        switch ArchiveFilename(name)?.kind {
        case .tarGzip: .gzip
        case .tarBzip2: .bzip2
        case .tarXZ: .xz
        default: nil
        }
    }
    package var headerByteLimit: Int { self == .xz ? 6 : 4 }

    package func accepts(_ header: Data) -> Bool {
        switch self {
        case .gzip: header.count >= 3 && header.prefix(3) == Data([0x1f, 0x8b, 8])
        case .bzip2: header.count >= 4 && header.prefix(3) == Data("BZh".utf8) && (49...57).contains(header[3])
        case .xz: header.starts(with: [0xfd, 0x37, 0x7a, 0x58, 0x5a, 0])
        }
    }
    package var authoredFormat: AuthoredArchiveFormat {
        switch self {
        case .gzip: .strictPortableTARGzip
        case .bzip2: .strictPortableTARBzip2
        case .xz: .strictPortableTARXZ
        }
    }
}
