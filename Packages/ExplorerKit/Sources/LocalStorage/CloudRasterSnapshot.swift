import Foundation
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) import ArchiveStorage

/// In-memory presentation of one checked provider revision.
@_spi(ApplicationOwnership)
public struct CloudRasterSnapshot: Sendable {
    package static let maximumBytes = Int(ArchiveImagePreview.maximumSourceBytes)
    public let raster: ArchiveImagePreview
    public let pdf: RasterPDFSnapshot?

    package static func supports(_ name: String, byteCount: Int64?) -> Bool {
        guard let byteCount, (1...Int64(maximumBytes)).contains(byteCount) else { return false }
        return ArchiveImagePreview.supportsFilename(name)
    }

    package static func decode(_ data: Data, named name: String) async throws -> Self {
        let worker = Task.detached(priority: .userInitiated) {
            try decode(data, named: name, check: Task.checkCancellation)
        }
        return try await withTaskCancellationHandler {
            let artefact = try await worker.value
            try Task.checkCancellation()
            return artefact
        } onCancel: { worker.cancel() }
    }

    package static func decode(_ data: Data, named name: String, check: () throws -> Void) throws -> Self {
        let image = try ArchiveImagePreview.decode(data, filename: name, check: check)
        return Self(raster: image, pdf: RasterPDFSnapshot(bytes: data, preview: image))
    }
}
