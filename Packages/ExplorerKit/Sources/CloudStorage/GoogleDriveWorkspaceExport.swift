import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) import ArchiveStorage

@_spi(ApplicationOwnership)
public enum GoogleDriveWorkspaceExport: Equatable, Sendable {
    case pdf, word, excel, powerPoint

    public var filenameExtension: String {
        switch self {
        case .pdf: "pdf"
        case .word: "docx"
        case .excel: "xlsx"
        case .powerPoint: "pptx"
        }
    }

    public var displayName: String {
        switch self {
        case .pdf: "PDF"
        case .word: "Word"
        case .excel: "Excel"
        case .powerPoint: "PowerPoint"
        }
    }

    public func matchesFilename(_ filename: String) -> Bool {
        let suffix = "." + filenameExtension
        return filename.utf8.count > suffix.utf8.count && filename.lowercased().hasSuffix(suffix)
    }

    var mediaType: String {
        let prefix = "application/vnd.openxmlformats-officedocument."
        return switch self {
        case .pdf: "application/pdf"
        case .word: prefix + "wordprocessingml.document"
        case .excel: prefix + "spreadsheetml.sheet"
        case .powerPoint: prefix + "presentationml.presentation"
        }
    }

    /// Validate the package structure without instantiating an Office document.
    func checkOfficePackage(_ bytes: Data, verifyingExpansion maximumExpandedBytes: UInt64? = nil) async throws {
        guard let required = OfficeDocumentPackage.requiredParts(for: filenameExtension) else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let validation = Task.detached(priority: .userInitiated) {
            let length = UInt64(bytes.count)
            func read(_ start: UInt64, _ count: Int) throws -> Data {
                try Task.checkCancellation()
                guard count >= 0, start <= length, UInt64(count) <= length - start else {
                    throw GoogleDriveFailure.workspaceExportUnavailable
                }
                return bytes.subdata(in: Int(start)..<(Int(start) + count))
            }
            do {
                var records: [ZIPPayloadRecord] = []
                var limits = ZIPReadLimits()
                limits.members = 8_192; limits.nodes = 12_288
                _ = try ZIPMetadataParser.parse(length: length, limits: limits, capture: { records.append($0) },
                    cancelled: { Task.isCancelled }, read: read)
                var found = Set<String>()
                for entry in records where required.contains(entry.name) {
                    guard entry.kind == .file, entry.logical > 0, found.insert(entry.name).inserted else {
                        throw GoogleDriveFailure.workspaceExportUnavailable
                    }
                }
                guard found == required else { throw GoogleDriveFailure.workspaceExportUnavailable }
                var contentLimits = ZIPContentLimits()
                if let maximumExpandedBytes {
                    contentLimits.jobBytes = maximumExpandedBytes
                    contentLimits.memberBytes = maximumExpandedBytes
                    contentLimits.seconds = 15
                    _ = try ZIPContentVerifier.verify(records, limits: contentLimits, check: Task.checkCancellation, read: read, progress: nil)
                } else {
                    _ = try ZIPContentVerifier.prepare(records, limits: contentLimits, check: Task.checkCancellation, read: read)
                }
            } catch {
                try Task.checkCancellation()
                throw GoogleDriveFailure.workspaceExportUnavailable
            }
        }
        try await withTaskCancellationHandler { try await validation.value } onCancel: { validation.cancel() }
    }
}
