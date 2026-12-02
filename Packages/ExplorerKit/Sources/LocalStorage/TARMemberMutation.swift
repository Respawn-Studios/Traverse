import Foundation
@_spi(ArchiveProduction) import FileOperations

/// A source-bound set of member roots. Descendants covered by a selected
/// folder occur once; display paths never become local filesystem locations.
public struct TARMemberSelection: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    internal let binding: TARSourceBinding
    internal let roots: [TARExtractionSelection.Root]
    public let coveredSelectionCount: Int
    public var archiveURL: URL { binding.source }
    public var isCompressed: Bool { binding.compressed != nil }
    public var formatName: String { binding.formatName }
    public var archivePaths: [String] { roots.map(\.path) }
    public var folderPaths: [String] { roots.filter { $0.kind == .directory }.map(\.path) }
    public var description: String { "<checked TAR member set>" }
    public var debugDescription: String { description }
}

public struct TARMemberDestination: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    internal let binding: TARSourceBinding
    public let virtualFolder: String
    internal let copyAddsOneRegularFile: Bool
    internal init(binding: TARSourceBinding, virtualFolder: String, copyAddsOneRegularFile: Bool = false) {
        self.binding = binding; self.virtualFolder = virtualFolder; self.copyAddsOneRegularFile = copyAddsOneRegularFile
    }
    public var archiveURL: URL { binding.source }
    public var description: String { "<checked TAR destination>" }
    public var debugDescription: String { description }
}

/// Concrete TAR changes share one checked rewrite. Names and local additions
/// are captured at Review; mutation authority still belongs to FileOperations.
public enum TARMemberMutation: Sendable {
    case rename(TARMemberSelection, to: String)
    case batchRename(TARMemberSelection, to: [String])
    case remove(TARMemberSelection)
    case duplicate(TARMemberSelection, into: TARMemberDestination?)
    case move(TARMemberSelection, into: TARMemberDestination)
    case newFile(TARMemberDestination, name: String)
    case newFolder(TARMemberDestination, name: String)
    case add(TARMemberDestination, sources: [URL])
    case group(TARMemberSelection, name: String)
    case replace(TARTextEditDocument, contents: TextDocumentValue)

    internal var binding: TARSourceBinding {
        switch self {
        case .rename(let value, _), .batchRename(let value, _), .remove(let value), .duplicate(let value, _), .move(let value, _), .group(let value, _): value.binding
        case .newFile(let value, _), .newFolder(let value, _), .add(let value, _): value.binding
        case .replace(let value, _): value.selection.binding
        }
    }
    public var archiveURL: URL { binding.source }
    internal var addedSources: [URL] { if case .add(_, let sources) = self { sources } else { [] } }
    public var isCompressed: Bool { binding.compressed != nil }
    public var usesXZ: Bool { binding.usesXZ }
    public var formatName: String { binding.formatName }
    public var isSingleXZFileRename: Bool {
        if case .singleFileRename = xzCreationSource { return true }
        return false
    }
    public var isSingleXZFileRemoval: Bool {
        if case .singleFileRemoval = xzCreationSource { return true }
        return false
    }
    public var addsOneFileToXZCopy: Bool {
        if case .add(let destination, _) = self { return destination.copyAddsOneRegularFile }
        return false
    }

    internal var xzCreationSource: TARXZCreationSource {
        let selected: TARMemberSelection
        switch self {
        case .replace(let document, _): return document.xzCreationSource
        case .add(let destination, let sources) where destination.copyAddsOneRegularFile && sources.count == 1:
            return .singleFileAddition(archive: destination.archiveURL, source: sources[0])
        case .rename(let value, _), .remove(let value): selected = value
        default: return .other
        }
        guard selected.binding.usesXZ, selected.coveredSelectionCount == 0, selected.roots.count == 1,
              selected.roots.first?.kind == .file else { return .other }
        if case .remove = self { return .singleFileRemoval(archive: selected.archiveURL) }
        return .singleFileRename(archive: selected.archiveURL)
    }

    internal func validateXZAdditionDestination(collisions: ZIPMemberAdditionCollisionPolicy, updatesOriginal: Bool) throws {
        let restricted = switch self {
        case .add(let destination, _), .move(_, let destination), .newFile(let destination, _), .newFolder(let destination, _):
            destination.copyAddsOneRegularFile
        case .duplicate(_, let destination): destination?.copyAddsOneRegularFile == true
        default: false
        }
        guard !restricted || (addsOneFileToXZCopy && binding.usesXZ && addedSources.count == 1
            && collisions == .keepBoth && !updatesOriginal) else { throw FileOperationFailure.unsupported }
    }
}

extension RecoverableFileOperations {
    public func prepareTARMemberMutationOriginal(_ mutation: TARMemberMutation,
        compression: TARCompression? = nil, additionCollisions: ZIPMemberAdditionCollisionPolicy = .keepBoth,
        observing source: FileOperationSelection) async throws -> ArchiveUpdatePlan {
        try mutation.validateXZAdditionDestination(collisions: additionCollisions, updatesOriginal: true)
        if case .replace(let document, _) = mutation, !document.allowsOriginalUpdate {
            throw TARMemberEditFailure.compressedArchive
        }
        let format = mutation.binding.authoredFormat
        return try await prepareArchiveOriginalUpdate(sources: [mutation.archiveURL] + mutation.addedSources,
            original: mutation.archiveURL, observing: source, authoredFormat: format) { check in
            try PreparedTARMemberMutation(mutation, compression: compression, additionCollisions: additionCollisions,
                check: check, updatesOriginal: true, chosenCloudRoots: source.archiveWriteCloudRoots)
        }
    }
    public func prepareTARMemberMutationCopy(_ mutation: TARMemberMutation, outputName: String,
        compression: TARCompression? = nil, additionCollisions: ZIPMemberAdditionCollisionPolicy = .keepBoth,
        observing source: FileOperationSelection) async throws -> ArchiveCreationPlan {
        let format = mutation.binding.authoredFormat
        guard format.acceptsFilename(outputName) else { throw TARMemberEditFailure.invalidName }
        try mutation.validateXZAdditionDestination(collisions: additionCollisions, updatesOriginal: false)
        let sources = [mutation.archiveURL] + mutation.addedSources
        if format == .strictPortableTARXZ { try requireTARXZCreation(mutation.xzCreationSource, sources: sources) }
        return try await prepareArchiveCreation(sources: sources,
            parent: mutation.archiveURL.deletingLastPathComponent(), name: outputName,
            observing: source, authoredFormat: format, preventingMaterialization: mutation.addsOneFileToXZCopy) { check in
            try PreparedTARMemberMutation(mutation, compression: compression, additionCollisions: additionCollisions,
                check: check, chosenCloudRoots: source.archiveWriteCloudRoots)
        }
    }
}
