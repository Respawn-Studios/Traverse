import CryptoKit
import Darwin
import ExplorerCore
import Foundation

package typealias UDIFPayloadStream = @Sendable (
    Int32, @Sendable () throws -> Void, (Data) throws -> Void
) throws -> Void

package struct UDIFCopyEdit: Sendable {
    let layout: DiskImageCopyLayout
    let checkOutput: @Sendable (Int32, @Sendable () throws -> Void) throws -> Void
    let checkReadOnlyOutput: (@Sendable (Int32, UInt64, @Sendable () throws -> Void) throws -> Void)?

    package init(layout: DiskImageCopyLayout,
        checkReadOnlyOutput: (@Sendable (Int32, UInt64, @Sendable () throws -> Void) throws -> Void)? = nil,
        checkOutput: @escaping @Sendable (Int32, @Sendable () throws -> Void) throws -> Void) {
        self.layout = layout
        self.checkOutput = checkOutput
        self.checkReadOnlyOutput = checkReadOnlyOutput
    }
}

extension RecoverableFileOperations {
    /// Only a new raw file can receive the checked guest data. The selected
    /// DMG and its parent remain read-only throughout publication.
    package func prepareUDIFPayloadCopy(_ row: FileEntry, named name: String,
        observing expected: FileOperationSelection, chosenCloudRoots: [URL], guestBytes: UInt64,
        guestSHA256: Data, validateEnvelope: @escaping @Sendable (Int32, @Sendable () throws -> Void) throws -> Void,
        readPayload: @escaping UDIFPayloadStream,
        prepareEdit: (@Sendable (Int32, @Sendable () throws -> Void) throws -> UDIFCopyEdit)? = nil
    ) async throws -> ReceivedFilePlan {
        guard ["dmg", "udif"].contains(row.url.pathExtension.lowercased()), DiskImageCopyLayout.OutputFormat.raw.accepts(name),
              (1 << 20...1 << 30).contains(guestBytes), guestBytes.isMultiple(of: 512),
              guestSHA256.count == SHA256.Digest.byteCount else { throw FileOperationFailure.invalidRequest }
        let target = try await observeLocalPublicationDirectory(row.url.deletingLastPathComponent(), chosenCloudRoots: chosenCloudRoots)
        guard expected.urls == [target.url, row.url], expected.identities.count == 2,
              let parent = expected.identities.first, parent.isDirectory, target.identity.sameObject(as: parent) else {
            throw FileOperationFailure.destinationChanged
        }
        let selection = FileOperationSelection(urls: [row.url], identities: Array(expected.identities.dropFirst()))
        return try await prepareDiskImageFile(target, name: name, sources: selection) { check in
            let anchor = try target.validate()
            let source = try ResidentLocalFileSource.observe(row.url, maximumBytes: 1 << 30, excluding: chosenCloudRoots,
                matching: selection, listedRow: row, matchingParent: anchor.identity, check: check)
            return try source.withRegularFile(check: check) { descriptor in
                let protection = try ResidentLocalFileSource.plainDataProtection(descriptor)
                try validateEnvelope(descriptor, check)
                let edit = try prepareEdit?(descriptor, check)
                if let layout = edit?.layout {
                    if case .renameAPFSVolume = layout.partitionSource, edit?.checkReadOnlyOutput == nil {
                        throw FileOperationFailure.invalidRequest
                    }
                    if layout.range.lowerBound == 0 { try layout.validateCompressedEdit(guestBytes: guestBytes) }
                    else { try layout.validateStandaloneCopy(guestBytes: guestBytes) }
                }
                return UDIFPayloadCopy(source: source, target: target, protection: protection, guestBytes: guestBytes,
                    guestSHA256: guestSHA256, validateEnvelope: validateEnvelope, readPayload: readPayload, edit: edit)
            }
        }
    }
}

private struct UDIFPayloadCopy: DiskImageFileProducer {
    let source: ResidentLocalFileSource
    let target: LocalFilePublicationDirectory
    let protection: CopySecurity
    let guestBytes: UInt64
    let guestSHA256: Data
    let validateEnvelope: @Sendable (Int32, @Sendable () throws -> Void) throws -> Void
    let readPayload: UDIFPayloadStream
    let edit: UDIFCopyEdit?

    var containedSourceURLs: [URL] { [source.url] }
    var outputBytes: UInt64 { edit?.layout.outputByteCount ?? guestBytes }
    var preview: ArchiveProductionPreview { .init(files: 1, folders: 0, logicalBytes: outputBytes, longestPathBytes: 0) }

    func validate(check: @Sendable () throws -> Void) throws {
        try target.validate()
        try source.validate(check: check) { try checkSource($0, check: check) }
    }

    private func checkSource(_ descriptor: Int32, check: @Sendable () throws -> Void) throws {
        guard try ResidentLocalFileSource.plainDataProtection(descriptor) == protection else {
            throw FileOperationFailure.sourceChanged
        }
        try validateEnvelope(descriptor, check)
    }

    func requirePrivateOutputProtection(_ descriptor: Int32) throws {
        try requirePrivateImageProtection(descriptor, preservingProvenance: protection.provenance != nil)
    }

    func verifyStagedImage(in parent: DirectoryAnchor, expecting identity: EntrySnapshot,
                           check: @Sendable () throws -> Void) throws {
        guard let verify = edit?.checkReadOnlyOutput else { return }
        try verifyReadOnlyStagedImage(in: parent, expecting: identity, check: check) { try verify($0, outputBytes, check) }
    }

    func produce(into descriptor: Int32, check: @Sendable () throws -> Void,
                 progress: @Sendable (UInt64, Int) -> Void) throws -> ArchiveProducedNode {
        let empty = try EntrySnapshot(fd: descriptor)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1, info.st_flags == 0,
              empty.type == S_IFREG, empty.size == 0, empty.mode & 0o7777 == 0o600 else {
            throw FileOperationFailure.destinationChanged
        }
        try requirePrivateOutputProtection(descriptor)
        try target.validate()
        let outputSHA256 = try source.withRegularFile(check: check) { input in
            try checkSource(input, check: check)
            let authored = edit?.layout.authoredAPFSVolume
            if let authored {
                try authored.create(in: descriptor, outputBytes: outputBytes, comparing: empty,
                    preservingProvenance: protection.provenance != nil, check: check)
            } else if ftruncate(descriptor, off_t(outputBytes)) != 0 {
                throw posixFailure()
            }
            var offset: UInt64 = 0, hash = SHA256()
            var editedHash = edit == nil ? nil : SHA256()
            var relocation: CompressedPartitionRelocation?
            if let layout = edit?.layout, case .relocatePartition(let move) = layout.partitionSource {
                relocation = .init(layout: layout, move: move)
            }
            let zero = Data(count: 64 << 10)
            let preserved = edit?.layout.range ?? 0..<guestBytes
            try readPayload(input, check) { bytes in
                try check()
                guard (1...zero.count).contains(bytes.count), UInt64(bytes.count) <= guestBytes - offset else {
                    throw FileOperationFailure.sourceChanged
                }
                hash.update(data: bytes)
                let span = offset..<(offset + UInt64(bytes.count))
                offset = span.upperBound
                if let edit, !edit.layout.preservesBlankSource(bytes, at: span.lowerBound, zeros: zero) {
                    throw FileOperationFailure.sourceChanged
                }
                let retained = span.clamped(to: preserved)
                guard !retained.isEmpty else { return }
                let outputOffset = retained.lowerBound - preserved.lowerBound
                if relocation != nil {
                    try relocation?.write(bytes, at: outputOffset, to: descriptor, zeros: zero, check: check)
                } else {
                    let start = Int(retained.lowerBound - span.lowerBound)
                    var output = retained == span ? bytes : Data(bytes[start..<(start + retained.count)])
                    var alreadyWritten = false
                    if let edit {
                        guard edit.layout.apply(to: &output, startingAt: outputOffset) else { throw FileOperationFailure.sourceChanged }
                        if let authored {
                            let wrote = outputOffset..<(outputOffset + UInt64(output.count))
                            let region = wrote.clamped(to: authored.extent)
                            if !region.isEmpty {
                                let volume = try readImageChunk(descriptor, at: region.lowerBound, count: Int(region.count), check: check)
                                output.replaceSubrange(Int(region.lowerBound - outputOffset)..<Int(region.upperBound - outputOffset), with: volume)
                                alreadyWritten = region == wrote
                            }
                        }
                        editedHash?.update(data: output)
                    }
                    if !alreadyWritten && output != zero.prefix(output.count) {
                        try writeImageChunk(output, to: descriptor, at: outputOffset, check: check)
                    }
                }
                progress(UInt64(retained.count), 0)
            }
            guard offset == guestBytes, Data(hash.finalize()) == guestSHA256 else { throw FileOperationFailure.sourceChanged }
            if let edit {
                // New capacity is zero-filled except for the relocated GPT
                // mirror. Include those bytes in the checked output stream.
                var appended = guestBytes
                while appended < outputBytes {
                    try check()
                    let length = Int(min(outputBytes - appended, UInt64(zero.count)))
                    var output = Data(zero.prefix(length))
                    guard edit.layout.apply(to: &output, startingAt: appended) else { throw FileOperationFailure.sourceChanged }
                    editedHash?.update(data: output)
                    if output != zero.prefix(length) { try writeImageChunk(output, to: descriptor, at: appended, check: check) }
                    progress(UInt64(length), 0)
                    appended += UInt64(length)
                }
            }
            try checkSource(input, check: check)
            if let relocation { return try relocation.verify(in: descriptor, check: check) }
            return editedHash.map { Data($0.finalize()) } ?? guestSHA256
        }
        try requirePrivateOutputProtection(descriptor)
        let image = try EntrySnapshot(fd: descriptor)
        guard image.sameObject(as: empty), image.size == Int64(outputBytes), image.mode == empty.mode,
              fstat(descriptor, &info) == 0, info.st_flags == 0, info.st_nlink == 1 else {
            throw FileOperationFailure.destinationChanged
        }
        if let edit {
            try edit.checkOutput(descriptor, check)
            guard try EntrySnapshot(fd: descriptor) == image else { throw FileOperationFailure.destinationChanged }
        }
        progress(0, 1)
        return .init(relative: "", device: image.device, inode: image.inode, kind: image.type,
            birthSeconds: image.birthSeconds, birthNanoseconds: image.birthNanos,
            changedSeconds: image.changedSeconds, changedNanoseconds: image.changedNanos,
            size: image.size, contentSHA256: outputSHA256)
    }
}

private struct CompressedPartitionRelocation {
    let layout: DiskImageCopyLayout
    let move: DiskImageCopyLayout.PartitionRelocation
    private var moved = SHA256()
    private var remaining = SHA256()

    init(layout: DiskImageCopyLayout, move: DiskImageCopyLayout.PartitionRelocation) {
        self.layout = layout
        self.move = move
    }

    mutating func write(_ input: Data, at offset: UInt64, to descriptor: Int32, zeros: Data, check: () throws -> Void) throws {
        let span = offset..<(offset + UInt64(input.count))
        let destination = span.clamped(to: move.destination)
        if !destination.isEmpty {
            let first = Int(destination.lowerBound - offset)
            guard input[first..<(first + destination.count)] == zeros.prefix(destination.count) else {
                throw FileOperationFailure.sourceChanged
            }
        }

        func write(_ region: Range<UInt64>, at newOffset: UInt64) throws -> Data {
            let first = Int(region.lowerBound - offset)
            var bytes = Data(input[first..<(first + region.count)])
            guard layout.apply(to: &bytes, startingAt: newOffset) else { throw FileOperationFailure.sourceChanged }
            if bytes != zeros.prefix(bytes.count) { try writeImageChunk(bytes, to: descriptor, at: newOffset, check: check) }
            return bytes
        }

        let source = span.clamped(to: move.original)
        if !source.isEmpty {
            let newOffset = move.destination.lowerBound + (source.lowerBound - move.original.lowerBound)
            let bytes = try write(source, at: newOffset)
            moved.update(data: bytes)
        }
        // Never write the old target bytes over the relocated partition, even
        // when they are decoded later than the corresponding source bytes.
        let retained = destination.isEmpty ? [span] : [span.lowerBound..<destination.lowerBound, destination.upperBound..<span.upperBound]
        for region in retained where !region.isEmpty {
            let bytes = try write(region, at: region.lowerBound)
            remaining.update(data: bytes)
        }
    }

    func verify(in descriptor: Int32, check: () throws -> Void) throws -> Data {
        // The two expected hashes come from the checked input, in ascending
        // order within each section. Compare both before using the full digest.
        var whole = SHA256(), movedReadback = SHA256(), remainingReadback = SHA256()
        let destination = move.destination
        for region in [0..<destination.lowerBound, destination, destination.upperBound..<layout.outputByteCount] {
            var offset = region.lowerBound
            while offset < region.upperBound {
                let count = Int(min(64 << 10, region.upperBound - offset))
                let bytes = try readImageChunk(descriptor, at: offset, count: count, check: check)
                whole.update(data: bytes)
                if region == destination { movedReadback.update(data: bytes) }
                else { remainingReadback.update(data: bytes) }
                offset += UInt64(count)
            }
        }
        guard movedReadback.finalize() == moved.finalize(), remainingReadback.finalize() == remaining.finalize() else {
            throw FileOperationFailure.destinationChanged
        }
        return Data(whole.finalize())
    }
}
