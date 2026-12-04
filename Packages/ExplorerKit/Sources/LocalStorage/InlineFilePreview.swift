import CoreGraphics
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) import ArchiveStorage
import Darwin
import ExplorerCore
import FileOperations
import Foundation

public enum InlineFilePreview: Sendable {
    case nativeQuickLook
    case raster(ArchiveImagePreview)
    @_spi(ApplicationOwnership) case syncedDriveRaster(CloudRasterSnapshot)
    case embeddedDocumentThumbnail(CGImage)
    case sourceText(TextDocumentValue, editingSelection: LocalTextOpenSelection? = nil, copySelection: LocalTextPreviewCopySource? = nil)
    case binaryPropertyList(String, copySelection: LocalTextPreviewCopySource? = nil)
    case onlineOnly(InlineOnlineFile? = nil)
    case metadataOnly(String)

    private static let quickLookExtensions: Set<String> = [
        "txt", "png", "jpg", "jpeg", "gif", "tif", "tiff", "heic", "heif", "webp", "bmp", "pdf", "docx", "pptx", "xlsx"
    ]
    private static let rasterExtensions: Set<String> = ["avif", "ico", "icns", "psd"]
    private static let maximumSourceTextBytes = LocalTextPreviewCopySource.maximumBytes
    private static let resourceKeys: Set<URLResourceKey> = [.isAliasFileKey, .isPackageKey, .isRegularFileKey,
        .isReadableKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]

    static func isLocalURL(_ url: URL) -> Bool {
        url.isFileURL && (url.host == nil || url.host == "" || url.host == "localhost")
            && url.user == nil && url.password == nil && url.query == nil && url.fragment == nil
            && url.pathComponents.first == "/"
    }

    static func isProviderPath(_ url: URL) -> Bool {
        KnownCloudLocation.contains(url)
    }

    static func prepareChosenCloudText(_ entry: FileEntry, asSourceText: Bool, offersLocalCopy: Bool,
                                       folder: CloudFolderObservation, check: () throws -> Void) throws -> Self {
        guard asSourceText || entry.filenameExtension?.lowercased() == "txt" else {
            return .metadataOnly("Preview shows available text in this cloud folder. Open other file types in their app.")
        }
        guard !AutomaticMetadataPolicy.excludesProjectText(entry.url) else {
            return .metadataOnly("This file shows metadata in Preview.")
        }
        return try folder.withCurrentFile(entry, check: check) { parent, observed in
            guard !entry.isDataless, observed.st_flags & UInt32(SF_DATALESS) == 0 else {
                return .metadataOnly("This file needs to be available on this Mac before it can be previewed.")
            }
            guard observed.st_size <= maximumSourceTextBytes else {
                return .metadataOnly("Source preview supports files up to 64 KiB.")
            }
            let url = entry.url
            guard try metadataAllowsChosenCloudRead(url, in: parent, matching: observed) else {
                return .metadataOnly("Preview could not confirm resident text here. Use Properties to check availability, or open the file in its app.")
            }
            do {
                let identity = EntrySnapshot(observed)
                let bytes = try LocalTextComparisonRead.fileBytes(at: url, within: parent, maximumBytes: maximumSourceTextBytes,
                    expecting: identity, checkCancellation: check)
                guard try metadataAllowsChosenCloudRead(url, in: parent, matching: observed) else { throw LocalStorageError.unavailable }
                let text = try TextDocumentValue.original(bytes)
                let copy = offersLocalCopy && LocalTextComparisonRead.allowsFreshTextCopy(at: url, within: parent, expecting: identity)
                    ? folder.textCopySelection(at: url, parent: parent, file: identity) : nil
                return .sourceText(text, copySelection: copy)
            } catch is TextDocumentFailure {
                return .metadataOnly("This file could not be read as supported UTF-8 source text.")
            }
        }
    }

    @_spi(ApplicationOwnership)
    public static func supportsSyncedDriveRaster(_ entry: FileEntry) -> Bool {
        entry.kind == .file && ArchiveImagePreview.supportsFilename(entry.url.lastPathComponent)
    }

    static func prepareSyncedDriveRaster(_ entry: FileEntry, folder: CloudFolderObservation,
                                        check: () throws -> Void) throws -> Self {
        guard supportsSyncedDriveRaster(entry), !folder.isICloudDriveRoot else {
            return .metadataOnly("This file shows metadata in Preview.")
        }
        return try folder.withCurrentFile(entry, check: check) { parent, observed in
            guard !entry.isDataless, observed.st_flags & UInt32(SF_DATALESS) == 0 else {
                return .metadataOnly("Make this file available in Finder before previewing it.")
            }
            let limit = Int(ArchiveImagePreview.maximumSourceBytes)
            guard observed.st_size <= limit else { return .metadataOnly("Picture and PDF previews in this drive support files up to 16 MiB.") }
            var filesystem = statfs()
            guard fstatfs(parent.fd, &filesystem) == 0,
                  withUnsafeBytes(of: &filesystem.f_fstypename, { $0.prefix { $0 != 0 }.elementsEqual("apfs".utf8) }),
                  try metadataAllowsChosenCloudRead(entry.url, in: parent, matching: observed) else {
                return .metadataOnly("Preview could not confirm an available file at this location.")
            }
            let bytes = try LocalTextComparisonRead.fileBytes(at: entry.url, within: parent, maximumBytes: limit,
                expecting: EntrySnapshot(observed), checkCancellation: check)
            guard try metadataAllowsChosenCloudRead(entry.url, in: parent, matching: observed)
            else { throw LocalStorageError.unavailable }
            do { return .syncedDriveRaster(try CloudRasterSnapshot.decode(bytes, named: entry.url.lastPathComponent, check: check)) }
            catch is ArchiveImagePreviewFailure { return .metadataOnly("This file could not be previewed here. Open it in its app.") }
        }
    }

    private static func metadataAllowsChosenCloudRead(_ url: URL, in parent: DirectoryAnchor, matching observed: stat) throws -> Bool {
        let name = url.lastPathComponent
        try CloudFolderObservation.validateChild(named: name, in: parent, matching: observed)
        let metadata = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: resourceKeys)
        try CloudFolderObservation.validateChild(named: name, in: parent, matching: observed)
        guard let metadata, isRegularReadableFile(metadata) else { return false }
        // These pathname properties are not a current-version witness for
        // this descriptor. Reported iCloud versions use the existing iCloud flow.
        return metadata.isUbiquitousItem != true && metadata.ubiquitousItemDownloadingStatus == nil
    }

    private static func isRegularReadableFile(_ metadata: URLResourceValues) -> Bool {
        metadata.isAliasFile == false && metadata.isPackage != true && metadata.isRegularFile == true && metadata.isReadable == true
    }

    static func prepare(_ entry: FileEntry, asSourceText: Bool, expecting availableFile: InlineOnlineFile.AvailableFile? = nil,
                        inICloudDrive folder: CloudFolderObservation? = nil, check: () throws -> Void) throws -> Self {
        guard let folder else {
            return try prepareContent(entry, asSourceText: asSourceText, expecting: availableFile, inICloudDrive: nil, check: check)
        }
        guard folder.isICloudDriveRoot else { throw LocalStorageError.unavailable }
        guard !AutomaticMetadataPolicy.excludesProjectText(entry.url) else {
            return .metadataOnly("This file shows metadata in Preview.")
        }
        return try folder.withCurrentFile(availableFile?.entry ?? entry, check: check) { parent, _ in
            try prepareContent(entry, asSourceText: asSourceText, expecting: availableFile,
                inICloudDrive: (folder, parent), check: check)
        }
    }

    private static func prepareContent(_ entry: FileEntry, asSourceText: Bool, expecting availableFile: InlineOnlineFile.AvailableFile?,
                                       inICloudDrive drive: (folder: CloudFolderObservation, parent: DirectoryAnchor)?,
                                       check: () throws -> Void) throws -> Self {
        let url = entry.url
        guard isLocalURL(url) else {
            return .metadataOnly("Only local file paths are eligible for inline preview.")
        }
        guard entry.kind == .file else {
            return .metadataOnly("Folders, packages, links and special items show metadata only.")
        }
        func onlinePreview() throws -> Self {
            do {
                return .onlineOnly(try InlineOnlineFile.prepare(entry, inICloudDrive: drive?.folder, check: check))
            } catch is CancellationError { throw CancellationError() }
            catch { }
            return .onlineOnly()
        }
        guard !entry.isDataless || availableFile != nil else { return try onlinePreview() }
        if let availableFile { try validate(availableFile.parent) }

        let suffix = url.pathExtension.lowercased()
        let isPropertyList = suffix == "plist"
        let isWebAssembly = suffix == "wasm"
        let compressed = ArchiveFilename.standaloneCompression(for: url.lastPathComponent)
        let readsSource = asSourceText || isPropertyList || isWebAssembly || compressed != nil
        let identifyExtensionless = suffix.isEmpty && !readsSource && drive == nil && availableFile == nil
            && entry.listedIdentity != nil && !isProviderPath(url) && !AutomaticMetadataPolicy.excludesProjectText(url)
        let isQuickLookType = quickLookExtensions.contains(suffix)
        let isRasterType = ArchiveImagePreview.supportsFilename(entry.name)
        let package = LocalFileThumbnail.packageLayout(for: entry.name)
        guard readsSource || identifyExtensionless || isQuickLookType || isRasterType || package != nil else {
            return .metadataOnly(availableFile == nil ? "This type of file shows metadata in Preview."
                : "The file is available. Open it to view this file type.")
        }
        var path = URL(fileURLWithPath: "/", isDirectory: true)
        var observed = stat()
        for component in url.pathComponents.dropFirst() {
            try check()
            path.appendPathComponent(component)
            let result = path.withUnsafeFileSystemRepresentation { $0.map { lstat($0, &observed) } ?? -1 }
            guard result == 0, observed.st_mode & S_IFMT != S_IFLNK else {
                return .metadataOnly("This item is unavailable or has a symbolic link in its path.")
            }
        }
        guard observed.st_mode & S_IFMT == S_IFREG else { return .metadataOnly("This item is no longer an ordinary file.") }
        let identity = EntrySnapshot(observed)
        if let availableFile, availableFile.identity != identity { throw LocalStorageError.unavailable }
        if availableFile == nil, !entry.matchesListedFile(observed) {
            return .metadataOnly("This item changed. Refresh the folder before previewing it.")
        }
        guard observed.st_flags & UInt32(SF_DATALESS) == 0 else {
            if availableFile != nil { throw LocalStorageError.unavailable }
            return try onlinePreview()
        }

        let metadata: URLResourceValues
        var resourceKeys = Self.resourceKeys
        if readsSource || identifyExtensionless { resourceKeys.formUnion([.volumeIsLocalKey, .volumeIsReadOnlyKey, .volumeTypeNameKey]) }
        do {
            metadata = try URL(fileURLWithPath: url.path).resourceValues(forKeys: resourceKeys)
        } catch { return .metadataOnly("This item's preview eligibility could not be verified.") }
        guard isRegularReadableFile(metadata) else { return .metadataOnly("Aliases, packages and inaccessible items show metadata only.") }
        if drive != nil, metadata.isUbiquitousItem != true, metadata.ubiquitousItemDownloadingStatus != nil {
            return .metadataOnly("Preview couldn’t confirm whether this file is available. Use Properties to check its status.")
        }
        if metadata.isUbiquitousItem == true, metadata.ubiquitousItemDownloadingStatus != .current {
            if availableFile != nil { throw LocalStorageError.unavailable }
            return try onlinePreview()
        }
        // Keep known cloud items inside this no-materialization worker. Quick
        // Look receives a URL and may reopen it after this check returns.
        let bounded = availableFile != nil || metadata.isUbiquitousItem == true || drive != nil || isProviderPath(url)

        try check()
        if let availableFile { try validate(availableFile.parent) }
        var latest = stat()
        let result = url.withUnsafeFileSystemRepresentation { $0.map { lstat($0, &latest) } ?? -1 }
        guard result == 0, identity == EntrySnapshot(latest), latest.st_flags & UInt32(SF_DATALESS) == 0 else {
            return .metadataOnly("This item changed while its preview was being prepared. Select it again to retry.")
        }
        func validateScopedResidency() throws {
            guard let drive else { return }
            try CloudFolderObservation.validateChild(named: url.lastPathComponent, in: drive.parent, matching: latest)
            let current = try URL(fileURLWithPath: url.path).resourceValues(forKeys: Self.resourceKeys)
            try CloudFolderObservation.validateChild(named: url.lastPathComponent, in: drive.parent, matching: latest)
            guard isRegularReadableFile(current), current.isUbiquitousItem == metadata.isUbiquitousItem,
                  current.ubiquitousItemDownloadingStatus == metadata.ubiquitousItemDownloadingStatus
            else { throw LocalStorageError.unavailable }
        }
        if let compressed {
            let payloadURL = url.deletingLastPathComponent().appendingPathComponent(compressed.name)
            guard !bounded, entry.listedIdentity != nil, !AutomaticMetadataPolicy.excludesProjectText(url),
                  !AutomaticMetadataPolicy.excludesProjectText(payloadURL) else {
                return .metadataOnly("This compressed file shows metadata in Preview.")
            }
            return try prepareCompressedText(url, format: compressed.format, identity: identity, packedSize: latest.st_size, check: check)
        }
        if isWebAssembly {
            guard !bounded, entry.listedIdentity != nil, metadata.volumeIsLocal == true,
                  !AutomaticMetadataPolicy.excludesProjectText(url) else {
                return .metadataOnly("This WebAssembly file shows metadata in Preview.")
            }
            return try prepareWebAssembly(url, identity: identity, fileSize: latest.st_size, check: check)
        }
        let inspectsContent = identifyExtensionless && !bounded && metadata.volumeIsLocal == true && latest.st_size >= 0
        if inspectsContent {
            do {
                let count = Int(min(latest.st_size, Int64(FileContentSignature.sampleBytes)))
                let head = try LocalTextComparisonRead.withRegularFile(at: url, expecting: identity, checkCancellation: check) { fd in
                    var buffer = Data(count: count)
                    let readCount = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, 0) }
                    guard readCount == count else { throw TextComparisonReadFailure.changed }
                    return buffer
                }
                if let format = FileContentSignature.identify(head, byteCount: latest.st_size) {
                    let suggestion = format.suggestedExtension.map { " You can use the .\($0) extension." } ?? ""
                    return .metadataOnly("\(format.name) detected from the file header." + suggestion)
                }
            } catch TextComparisonReadFailure.changed {
                return .metadataOnly("This item changed while its type was being checked. Select it again to retry.")
            }
        }
        if readsSource || inspectsContent || (bounded && suffix == "txt") {
            guard latest.st_size <= maximumSourceTextBytes else { return .metadataOnly("Source preview supports files up to 64 KiB.") }
            do {
                let root = try drive?.parent ?? availableFile?.parent ?? DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
                try validateScopedResidency()
                let bytes = try LocalTextComparisonRead.fileBytes(at: url, within: root, maximumBytes: maximumSourceTextBytes,
                    expecting: identity, checkCancellation: check)
                try validateScopedResidency()
                let eligibleName = !AutomaticMetadataPolicy.excludesProjectText(url)
                if isPropertyList, bytes.starts(with: "bplist00".utf8) {
                    switch try BinaryPropertyListText.prepare(bytes, check: check) {
                    case .unavailable(let message): return .metadataOnly(message)
                    case .converted(let conversion):
                        let qualifies = conversion.canMakeEditableCopy && eligibleName && !bounded
                            && entry.listedIdentity != nil && metadata.volumeIsLocal == true
                            && metadata.volumeTypeName?.lowercased() == "apfs" && latest.st_nlink == 1 && latest.st_uid == geteuid()
                            && LocalTextComparisonRead.allowsFreshTextCopy(at: url, within: root, expecting: identity)
                        let copy = qualifies ? LocalTextPreviewCopySource(url: url, parent: root.identity, file: identity,
                            binaryPropertyList: conversion) : nil
                        return .binaryPropertyList(conversion.visibleXML, copySelection: copy)
                    }
                }
                let document = try bounded ? TextDocumentValue.original(bytes) : TextDocumentValue.originalLocal(bytes)
                let canOfferEdit = eligibleName && !bounded && metadata.volumeIsLocal == true
                    && metadata.volumeIsReadOnly == false && metadata.volumeTypeName?.lowercased() == "apfs"
                    && latest.st_nlink == 1
                let selection = canOfferEdit ? LocalTextOpenSelection(url: url, parent: root.identity, file: identity) : nil
                let canOfferCopy = eligibleName && bounded && LocalTextComparisonRead.allowsFreshTextCopy(at: url, within: root, expecting: identity)
                let copy = canOfferCopy ? (drive?.folder.textCopySelection(at: url, parent: root, file: identity)
                    ?? LocalTextPreviewCopySource(url: url, parent: root.identity, file: identity)) : nil
                return .sourceText(document, editingSelection: selection, copySelection: copy)
            } catch is TextDocumentFailure {
                let message = bounded ? "This file could not be read as supported UTF-8 source text."
                    : "This file needs UTF-8 source text, or UTF-16 or UTF-32 with a byte order mark."
                return .metadataOnly(message)
            } catch TextComparisonReadFailure.changed {
                return .metadataOnly("This item changed while its preview was being prepared. Select it again to retry.")
            }
        }
        if let package, bounded || !package.isOffice {
            try validateScopedResidency()
            let thumbnail = try documentThumbnail(entry, layout: package, identity: identity, availableFile: availableFile, check: check)
            try validateScopedResidency()
            return thumbnail
        }
        guard rasterExtensions.contains(suffix) || (bounded && isRasterType) else {
            return isQuickLookType && !bounded ? .nativeQuickLook : .metadataOnly("Open this file to view its contents.")
        }

        let maximumBytes = Int(ArchiveImagePreview.maximumSourceBytes)
        guard latest.st_size > 0 else { return .metadataOnly("This image is empty.") }
        guard latest.st_size <= maximumBytes else { return .metadataOnly("This image exceeds the 16 MiB preview limit.") }
        do {
            let root = try drive?.parent ?? availableFile?.parent ?? DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
            try validateScopedResidency()
            let bytes = try LocalTextComparisonRead.fileBytes(at: url, within: root, maximumBytes: maximumBytes,
                expecting: identity, checkCancellation: check)
            if drive != nil, suffix == "pdf" {
                let snapshot = try CloudRasterSnapshot.decode(bytes, named: url.lastPathComponent, check: check)
                try validateScopedResidency()
                return .syncedDriveRaster(snapshot)
            }
            let image = try ArchiveImagePreview.decode(bytes, filename: url.lastPathComponent, check: check)
            try validateScopedResidency()
            return .raster(image)
        } catch ArchiveImagePreviewFailure.invalidImage {
            return .metadataOnly("This file could not be decoded as the indicated image type.")
        } catch ArchiveImagePreviewFailure.dimensionsTooLarge {
            return .metadataOnly("This image's dimensions or representations exceed the preview limit.")
        } catch TextComparisonReadFailure.changed {
            return .metadataOnly("This item changed while its preview was being prepared. Select it again to retry.")
        }
    }

    private static func prepareWebAssembly(_ url: URL, identity: EntrySnapshot, fileSize: Int64,
                                           check: () throws -> Void) throws -> Self {
        guard fileSize <= InlineWebAssembly.maximumBytes else {
            return .metadataOnly("WebAssembly Preview supports modules up to 256 MiB.")
        }
        do {
            let root = try DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
            let summary = try LocalTextComparisonRead.withRegularFile(at: url, within: root, expecting: identity,
                checkCancellation: check) { descriptor in
                var volume = statfs()
                guard fstatfs(descriptor, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
                    throw LocalStorageError.unavailable
                }
                return try InlineWebAssembly.summary(from: descriptor, byteCount: Int(fileSize), check: check)
            }
            return .sourceText(try TextDocumentValue.original(Data(summary.utf8)))
        } catch InlineWebAssembly.Failure.header, InlineWebAssembly.Failure.layout {
            return .metadataOnly("The WebAssembly section layout could not be read.")
        } catch InlineWebAssembly.Failure.unsupportedVersion {
            return .metadataOnly("Preview supports WebAssembly version 1 core modules.")
        } catch InlineWebAssembly.Failure.limit {
            return .metadataOnly("WebAssembly Preview supports up to 128 sections.")
        } catch TextComparisonReadFailure.changed {
            return .metadataOnly("This item changed while its preview was being prepared. Select it again to retry.")
        }
    }

    private static func prepareCompressedText(_ url: URL, format: ArchiveFilename.StandaloneCompression,
                                               identity: EntrySnapshot, packedSize: Int64, check: () throws -> Void) throws -> Self {
        let codec: TARCompressedCodec? = switch format {
        case .gzip: .gzip
        case .bzip2: .bzip2
        case .xz: .xz
        case .brotli: nil
        }
        let maximumStreams: UInt32 = format == .xz || format == .brotli ? 1 : 16
        let streams = maximumStreams == 1 ? "one stream" : "16 streams"
        let limit = "Preview supports up to 128 KiB compressed, 64 KiB expanded and \(streams)."
        guard packedSize <= 128 << 10 else { return .metadataOnly(limit) }
        guard packedSize > 0 else { return .metadataOnly("This compressed file is empty.") }
        do {
            let parent = try DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
            let decoded = try LocalTextComparisonRead.withRegularFile(at: url, within: parent, expecting: identity,
                                                                         checkCancellation: check) { descriptor in
                guard let codec else {
                    var volume = statfs()
                    guard fstatfs(descriptor, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
                        throw TAROutputStream.Failure.mismatch
                    }
                    let packed = try boundedRegularFileBytes(descriptor, maximumBytes: Int(packedSize), checkCancellation: check)
                    guard packed.count == Int(packedSize) else { throw TAROutputStream.Failure.mismatch }
                    return try InlineBrotliText.decode(packed, maximumBytes: maximumSourceTextBytes, check: check)
                }
                return try withoutActuallyEscaping(check) { poll in
                    var bytes = Data()
                    let result = try CompressedArchiveEncoder.consume(descriptor, codec: codec,
                        maximumEncoded: UInt64(packedSize), maximumRaw: UInt64(maximumSourceTextBytes),
                        maximumMembers: maximumStreams, check: poll) { chunk in
                        guard chunk.count <= maximumSourceTextBytes - bytes.count else { throw TAROutputStream.Failure.limit }
                        if let start = chunk.baseAddress { bytes.append(start.assumingMemoryBound(to: UInt8.self), count: chunk.count) }
                    }
                    guard result.read_bytes == UInt64(packedSize), result.written_bytes == UInt64(bytes.count) else {
                        throw TAROutputStream.Failure.mismatch
                    }
                    return bytes
                }
            }
            return .sourceText(try TextDocumentValue.original(decoded))
        } catch TAROutputStream.Failure.limit {
            return .metadataOnly(limit)
        } catch is TextDocumentFailure {
            return .metadataOnly("This compressed file could not be read as supported UTF-8 text.")
        } catch TAROutputStream.Failure.mismatch {
            return .metadataOnly("The compressed stream could not be verified.")
        }
    }

    private static func validate(_ parent: DirectoryAnchor) throws {
        do { try parent.validate() }
        catch { throw LocalStorageError.unavailable }
    }

    private static func documentThumbnail(_ entry: FileEntry, layout: LocalFileThumbnail.PackageLayout,
                                          identity: EntrySnapshot, availableFile: InlineOnlineFile.AvailableFile?,
                                          check: () throws -> Void) throws -> Self {
        do {
            let parent = try availableFile?.parent ?? DirectoryAnchor(entry.url.deletingLastPathComponent(), resolve: false)
            if let image = try LocalFileThumbnail.readPackageImage(entry, layout: layout,
                expecting: (parent, identity), maximumSide: 512, check: check) {
                return .embeddedDocumentThumbnail(image)
            }
        } catch is CancellationError { throw CancellationError() }
        catch ZIPArchiveFailure.changed, TextComparisonReadFailure.changed, FileOperationFailure.destinationChanged {
            return .metadataOnly("This document changed while its preview was being prepared. Select it again to retry.")
        } catch {
            try check()
        }
        return .metadataOnly("This document has no usable embedded preview.")
    }
}
