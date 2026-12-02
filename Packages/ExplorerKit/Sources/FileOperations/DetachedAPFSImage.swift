import CryptoKit
import Darwin
import ExplorerCore
import Foundation

extension RecoverableFileOperations {
    /// No device or user path is passed to either Apple tool. Only the private
    /// output descriptor allocated by received-file production can be formatted.
    package func prepareDetachedAPFSImage(named name: String, in parent: URL, observing expected: FileOperationSelection,
        chosenCloudRoots: [URL], capacityMiB: Int, volume: APFSImageVolume, guid: (disk: UUID, partition: UUID)?,
        exchange: AuthoredExchangePartition?, secondAPFS: AuthoredAPFSPartition? = nil, including selectedFiles: [FileEntry],
        logicalSectorSize: BlankDiskImageOptions.LogicalSectorSize,
        verifying: @escaping @Sendable (Int32, UInt64, UInt32?, @Sendable () throws -> Void) throws -> Void) async throws -> ReceivedFilePlan {
        let readOnlyDMG = name.lowercased().hasSuffix(".dmg")
        guard (name.lowercased().hasSuffix(".img") || readOnlyDMG && logicalSectorSize == .bytes512),
              let maximum = BlankDiskImageOptions.maximumSizeMiB(forFilename: name),
              (BlankDiskImageOptions.Size.minimumMiB...maximum).contains(capacityMiB) else {
            throw FileOperationFailure.invalidRequest
        }
        let capacity = UInt64(capacityMiB) << 20
        guard volume.fits(in: capacity),
              guid != nil ? volume.extent.lowerBound == DiskImageCopyLayout.wrappedVolumeOffset
                : logicalSectorSize == .bytes512 && volume.extent == 0..<capacity
        else { throw FileOperationFailure.invalidRequest }
        let envelope = try readOnlyDMG ? UDIFImageFooter(guestBytes: capacity) : nil
        let map: [DiskImageCopyLayout.Replacement]
        if let secondAPFS {
            guard let guid, exchange == nil else { throw FileOperationFailure.invalidRequest }
            map = try DiskImageCopyLayout.authoredTwoAPFSMap(outputBytes: capacity, first: volume, firstID: guid.partition,
                second: secondAPFS, diskID: guid.disk, sectorSize: logicalSectorSize)
        } else if let guid, let exchange {
            map = try DiskImageCopyLayout.authoredAPFSAndExchangeMap(outputBytes: capacity, apfs: volume,
                apfsID: guid.partition, exchange: exchange, diskID: guid.disk, sectorSize: logicalSectorSize)
        } else if let guid {
            map = try DiskImageCopyLayout.wrappingVolume(size: volume.byteCount, outputSize: capacity, filesystem: .apfs,
                name: volume.label, diskID: guid.disk, partitionID: guid.partition, bootPatches: [], sectorSize: logicalSectorSize).replacements
        } else {
            guard exchange == nil else { throw FileOperationFailure.invalidRequest }
            map = []
        }
        if !selectedFiles.isEmpty {
            guard let exchange else { throw FileOperationFailure.invalidRequest }
            try BlankDiskImageOptions.validateIncludedNames(selectedFiles.map { $0.url.lastPathComponent }, in: exchange.contentVolume)
        }
        let target = try await observeLocalPublicationDirectory(parent, chosenCloudRoots: chosenCloudRoots)
        let sources = try DiskImageInput.select(selectedFiles, from: expected, in: target)
        return try await prepareDiskImageFile(target, name: name, sources: sources) { check in
            try check()
            let files = try DiskImageInput.read(selectedFiles, expecting: sources, in: target, excluding: chosenCloudRoots, check: check)
            let exchangeHeaders: [DiskImageCopyLayout.Replacement] = try exchange.map { second in
                let patches = try DiskImageCopyLayout.authoredExchangePartition(second, sectorSize: logicalSectorSize,
                    including: files, check: check)
                guard patches.allSatisfy({ patch in
                    second.extent.contains(patch.offset) && UInt64(patch.bytes.count) <= second.extent.upperBound - patch.offset
                }) else { throw FileOperationFailure.invalidRequest }
                return patches
            } ?? []
            return DetachedAPFSImageProducer(capacity: capacity, volume: volume, second: secondAPFS?.volume,
                layoutPatches: map + exchangeHeaders, envelope: envelope, directory: target, files: files, verify: verifying)
        }
    }
}

private struct DetachedAPFSImageProducer: DiskImageFileProducer {
    let capacity: UInt64
    let volume: APFSImageVolume
    let second: APFSImageVolume?
    let layoutPatches: [DiskImageCopyLayout.Replacement]
    let envelope: UDIFImageFooter?
    let directory: LocalFilePublicationDirectory
    let files: [DiskImageInput]
    let verify: @Sendable (Int32, UInt64, UInt32?, @Sendable () throws -> Void) throws -> Void

    var containedSourceURLs: [URL] { files.map(\.source.url) }
    private var preservingProvenance: Bool { files.contains { $0.protection.provenance != nil } }
    private var byteCount: UInt64 { capacity + (envelope?.byteCount ?? 0) }
    var preview: ArchiveProductionPreview { .init(files: 1, folders: 0, logicalBytes: byteCount, longestPathBytes: 0) }

    func validate(check: @Sendable () throws -> Void) throws {
        try check()
        try directory.validate()
        for file in files { try file.validate(check: check) }
    }

    func requirePrivateOutputProtection(_ descriptor: Int32) throws {
        try requirePrivateImageProtection(descriptor, preservingProvenance: preservingProvenance)
    }

    func produce(into descriptor: Int32, check: @Sendable () throws -> Void,
                 progress: @Sendable (UInt64, Int) -> Void) throws -> ArchiveProducedNode {
        try produce(into: descriptor, privateState: nil, check: check, progress: progress)
    }

    func produceImage(into descriptor: Int32, in privateState: DirectoryAnchor, check: @Sendable () throws -> Void,
                      progress: @Sendable (UInt64, Int) -> Void) throws -> ArchiveProducedNode {
        try produce(into: descriptor, privateState: privateState, check: check, progress: progress)
    }

    private func produce(into descriptor: Int32, privateState: DirectoryAnchor?, check: @Sendable () throws -> Void,
                         progress: @Sendable (UInt64, Int) -> Void) throws -> ArchiveProducedNode {
        guard second == nil || privateState != nil else { throw FileOperationFailure.invalidRequest }
        try validate(check: check)
        let empty = try EntrySnapshot(fd: descriptor)
        try volume.create(in: descriptor, outputBytes: capacity, comparing: empty, preservingProvenance: preservingProvenance, check: check)
        if let second, let privateState {
            try OrdinaryCloudAccess(chosenCloudRoots: directory.chosenCloudRoots).requireDirectory(privateState)
            try second.embedInImage(descriptor, in: privateState, check: check)
        }
        for patch in layoutPatches {
            try writeImageChunk(patch.bytes, to: descriptor, at: patch.offset, check: check)
        }
        let formatted = try EntrySnapshot(fd: descriptor)
        for patch in layoutPatches {
            guard try readImageChunk(descriptor, at: patch.offset, count: patch.bytes.count, check: check) == patch.bytes else {
                throw FileOperationFailure.destinationChanged
            }
        }

        var hash = SHA256()
        var checksum: UInt32 = 0
        var offset: UInt64 = 0
        while offset < capacity {
            let length = Int(min(64 << 10, capacity - offset))
            let data = try readImageChunk(descriptor, at: offset, count: length, check: check)
            hash.update(data: data)
            if envelope != nil { checksum = UDIFImageFooter.checksum(data, updating: checksum) }
            offset += UInt64(length)
            progress(UInt64(length), 0)
        }
        guard try EntrySnapshot(fd: descriptor) == formatted else { throw FileOperationFailure.destinationChanged }
        if let envelope {
            let footer = try envelope.encode(crc: checksum)
            try writeImageChunk(footer, to: descriptor, at: capacity, check: check)
            guard try readImageChunk(descriptor, at: capacity, count: footer.count, check: check) == footer else {
                throw FileOperationFailure.destinationChanged
            }
            hash.update(data: footer)
            progress(UInt64(footer.count), 0)
        }
        let completed = try EntrySnapshot(fd: descriptor)
        try verify(descriptor, byteCount, envelope.map { _ in checksum }, check)
        try validate(check: check)
        try volume.checkStage(descriptor, comparing: empty, size: byteCount, preservingProvenance: preservingProvenance)
        guard try EntrySnapshot(fd: descriptor) == completed else { throw FileOperationFailure.destinationChanged }
        progress(0, 1)
        return .init(relative: "", device: completed.device, inode: completed.inode, kind: completed.type,
            birthSeconds: completed.birthSeconds, birthNanoseconds: completed.birthNanos,
            changedSeconds: completed.changedSeconds, changedNanoseconds: completed.changedNanos,
            size: completed.size, contentSHA256: Data(hash.finalize()))
    }
}

package struct AuthoredAPFSPartition: Sendable {
    package let volume: APFSImageVolume
    package let id: UUID

    package init(volume: APFSImageVolume, id: UUID) {
        self.volume = volume
        self.id = id
    }
}

package struct AuthoredExchangePartition: Sendable {
    package let format: BlankDiskImageOptions.PartitionFormat
    package let extent: Range<UInt64>
    package let label: String
    package let id: UUID

    package var contentVolume: BlankDiskImageOptions.IncludedFilesVolume { format == .fat32 ? .fat32 : .exFAT }

    package init?(format: BlankDiskImageOptions.PartitionFormat, extent: Range<UInt64>, label: String, id: UUID) {
        guard format == .fat32 || format == .exFAT else { return nil }
        self.format = format
        self.extent = extent
        self.label = label
        self.id = id
    }
}

package struct APFSImageVolume: Equatable, Sendable {
    package let extent: Range<UInt64>
    package let label: String
    package let caseSensitive: Bool
    package let allocation: BlankDiskImageOptions.APFSAllocation
    package var byteCount: UInt64 { extent.upperBound - extent.lowerBound }

    package init(extent: Range<UInt64>, label: String, caseSensitive: Bool,
                 allocation: BlankDiskImageOptions.APFSAllocation = .init()) {
        self.extent = extent
        self.label = label
        self.caseSensitive = caseSensitive
        self.allocation = allocation
    }

    func fits(in outputBytes: UInt64) -> Bool {
        outputBytes <= 1 << 30 && extent.upperBound <= outputBytes
            && byteCount >= UInt64(BlankDiskImageOptions.Size.minimumMiB) << 20
            && extent.lowerBound.isMultiple(of: 4_096) && byteCount.isMultiple(of: 4_096)
            && allocation.fits(capacityBytes: byteCount)
            && BlankDiskImageOptions.normalizedVolumeLabel(label, for: .volumeAPFS) == label
    }

    func create(in descriptor: Int32, outputBytes: UInt64, comparing empty: EntrySnapshot,
                preservingProvenance: Bool, check: @Sendable () throws -> Void) throws {
        try create(in: descriptor, outputBytes: outputBytes, comparing: empty, preservingProvenance: preservingProvenance,
            linked: true, check: check)
    }

    private func create(in descriptor: Int32, outputBytes: UInt64, comparing empty: EntrySnapshot,
                        preservingProvenance: Bool, linked: Bool, check: @Sendable () throws -> Void) throws {
        guard fits(in: outputBytes) else { throw FileOperationFailure.invalidRequest }
        try checkStage(descriptor, comparing: empty, size: 0, preservingProvenance: preservingProvenance, linked: linked)
        guard ftruncate(descriptor, off_t(byteCount)) == 0 else { throw posixFailure() }
        try Self.run(.format(self), into: descriptor, check: check)
        try checkStage(descriptor, comparing: empty, size: byteCount, preservingProvenance: preservingProvenance, linked: linked)
        let formatted = try EntrySnapshot(fd: descriptor)
        try Self.run(.check, into: descriptor, check: check)
        guard try EntrySnapshot(fd: descriptor) == formatted else { throw FileOperationFailure.destinationChanged }
        if extent.lowerBound > 0 {
            try relocate(in: descriptor, outputBytes: outputBytes, check: check)
        } else if outputBytes > byteCount {
            // Format and check the exact APFS extent before allocating trailing container metadata.
            try check()
            guard ftruncate(descriptor, off_t(outputBytes)) == 0 else { throw posixFailure() }
        }
        try checkStage(descriptor, comparing: empty, size: outputBytes, preservingProvenance: preservingProvenance, linked: linked)
    }

    /// Format a nameless second container. The formatter never receives the
    /// populated image descriptor, and the scratch name never holds any data.
    fileprivate func embedInImage(_ image: Int32, in state: DirectoryAnchor, check: @Sendable () throws -> Void) throws {
        try check()
        try textRequirePrivateDirectory(state)
        guard state.isOnLocalVolume else { throw FileOperationFailure.accessDenied }
        let output = try EntrySnapshot(fd: image)
        guard output.size >= 0, fits(in: UInt64(output.size)), extent.lowerBound > 0 else {
            throw FileOperationFailure.invalidRequest
        }
        let leaf = ".apfs-scratch-" + UUID().uuidString
        let descriptor = openat(state.fd, leaf, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw posixFailure() }
        defer { close(descriptor) }
        let empty = try EntrySnapshot(fd: descriptor)
        try checkStage(descriptor, comparing: empty, size: 0, preservingProvenance: false)
        try state.validate()
        guard try EntrySnapshot(parent: state.fd, name: leaf) == empty else { throw FileOperationFailure.destinationChanged }
        guard unlinkat(state.fd, leaf, 0) == 0 else { throw posixFailure() }
        try syncDirectory(state)
        let standalone = APFSImageVolume(extent: 0..<byteCount, label: label, caseSensitive: caseSensitive, allocation: allocation)
        try standalone.create(in: descriptor, outputBytes: byteCount, comparing: empty, preservingProvenance: false,
            linked: false, check: check)
        let checked = try EntrySnapshot(fd: descriptor)
        guard try EntrySnapshot(fd: image) == output else { throw FileOperationFailure.destinationChanged }
        let zeros = Data(count: 64 << 10)
        var offset: UInt64 = 0
        while offset < byteCount {
            let length = Int(min(UInt64(zeros.count), byteCount - offset))
            let position = extent.lowerBound + offset
            let bytes = try readImageChunk(descriptor, at: offset, count: length, check: check)
            guard try readImageChunk(image, at: position, count: length, check: check) == zeros.prefix(length) else {
                throw FileOperationFailure.destinationChanged
            }
            if bytes != zeros.prefix(length) {
                try writeImageChunk(bytes, to: image, at: position, check: check)
                guard try readImageChunk(image, at: position, count: length, check: check) == bytes else {
                    throw FileOperationFailure.destinationChanged
                }
            }
            offset += UInt64(length)
        }
        try checkStage(descriptor, comparing: checked, size: byteCount, preservingProvenance: false, linked: false)
        guard try EntrySnapshot(fd: descriptor) == checked else { throw FileOperationFailure.sourceChanged }
        try state.validate()
    }

    private func relocate(in descriptor: Int32, outputBytes: UInt64, check: () throws -> Void) throws {
        guard ftruncate(descriptor, off_t(outputBytes)) == 0 else { throw posixFailure() }
        let blank = Data(count: 64 << 10)
        var end = byteCount
        // Move from the high end so each read precedes any overlapping write.
        while end > 0 {
            let length = Int(min(end, UInt64(blank.count)))
            let start = end - UInt64(length)
            let destination = extent.lowerBound + start
            let bytes = try readImageChunk(descriptor, at: start, count: length, check: check)
            let previouslyBlank = destination >= byteCount
            if !(previouslyBlank && bytes == blank.prefix(length)) {
                let previous = try readImageChunk(descriptor, at: destination, count: length, check: check)
                if previous != bytes {
                    try writeImageChunk(bytes, to: descriptor, at: destination, check: check)
                    guard try readImageChunk(descriptor, at: destination, count: length, check: check) == bytes else {
                        throw FileOperationFailure.destinationChanged
                    }
                }
            }
            end = start
        }
        let obsolete = min(byteCount, extent.lowerBound)
        var offset: UInt64 = 0
        while offset < obsolete {
            let length = Int(min(obsolete - offset, UInt64(blank.count)))
            let zeros = Data(blank.prefix(length))
            if try readImageChunk(descriptor, at: offset, count: length, check: check) != zeros {
                try writeImageChunk(zeros, to: descriptor, at: offset, check: check)
                guard try readImageChunk(descriptor, at: offset, count: length, check: check) == zeros else {
                    throw FileOperationFailure.destinationChanged
                }
            }
            offset += UInt64(length)
        }
    }

    fileprivate func checkStage(_ fd: Int32, comparing original: EntrySnapshot, size: UInt64, preservingProvenance: Bool,
                                linked: Bool = true) throws {
        let current = try EntrySnapshot(fd: fd)
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, current.type == S_IFREG, current.mode & 0o7777 == 0o600,
              metadata.st_uid == geteuid(), metadata.st_nlink == (linked ? 1 : 0), metadata.st_flags == 0,
              current.size == Int64(size), current.sameObject(as: original) else { throw FileOperationFailure.destinationChanged }
        try requirePrivateImageProtection(fd, preservingProvenance: preservingProvenance)
    }

    private enum Tool {
        case format(APFSImageVolume), check

        private static let descriptorPath = "/dev/fd/0"
        private var executable: String {
            let leaf = switch self {
            case .format: "newfs_apfs"
            case .check: "fsck_apfs"
            }
            return "/System/Library/Filesystems/apfs.fs/Contents/Resources/" + leaf
        }

        var sandboxArguments: [String] {
            let profile = """
                (version 1)
                (allow default)
                (deny network*)
                (deny file-mount file-unmount)
                (deny mach-lookup)
                (deny iokit-open)
                (deny file-write*)
                (deny file-read* (subpath "/dev") (subpath "/Users") (subpath "/Volumes"))
                (deny process-fork)
                (deny process-exec)
                (allow process-exec (literal "\(executable)"))
                (allow file-read* (literal "\(Self.descriptorPath)"))
                """
            switch self {
            case .format(let volume):
                let writable = profile + "\n(allow file-write-data (literal \"\(Self.descriptorPath)\"))"
                var arguments = ["-p", writable, executable, "-b", "4096", volume.caseSensitive ? "-e" : "-i", "-v", volume.label]
                if volume.allocation.reserveMiB > 0 { arguments += ["-r", String(volume.allocation.reserveMiB << 20)] }
                if volume.allocation.quotaMiB > 0 { arguments += ["-q", String(volume.allocation.quotaMiB << 20)] }
                return arguments + [Self.descriptorPath]
            case .check:
                return ["-p", profile, executable, "-n", "-W", "-E", "-", Self.descriptorPath]
            }
        }
    }

    package static func verifyReadOnly(_ descriptor: Int32, check: @Sendable () throws -> Void) throws -> Bool {
        let flags = fcntl(descriptor, F_GETFL)
        var info = stat()
        guard flags >= 0, flags & O_ACCMODE == O_RDONLY,
              fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              (Int64(64 << 20)...Int64(1 << 30)).contains(info.st_size) else { throw FileOperationFailure.invalidRequest }
        do {
            try run(.check, into: descriptor, check: check)
            return true
        } catch FileOperationFailure.unsupported { return false }
    }

    /// Apple’s checker needs a zero-based APFS container. Copy only the
    /// reviewed extent to a nameless regular file and pass its read-only handle.
    package static func verifyReadOnlyPartition(_ source: Int32, extent: Range<UInt64>, scratchDirectory: URL,
        excluding chosenCloudRoots: [URL], projecting layout: DiskImageCopyLayout? = nil,
        check: @Sendable () throws -> Void) throws -> Bool {
        let length = extent.upperBound - extent.lowerBound
        var facts = stat()
        let flags = fcntl(source, F_GETFL)
        guard flags >= 0, flags & O_ACCMODE == O_RDONLY, fstat(source, &facts) == 0,
              facts.st_mode & S_IFMT == S_IFREG, facts.st_size >= 0,
              extent.upperBound <= (layout?.outputByteCount ?? UInt64(facts.st_size)),
              extent.lowerBound.isMultiple(of: 4_096), length.isMultiple(of: 4_096),
              (UInt64(64 << 20)...UInt64(1 << 30)).contains(length) else { throw FileOperationFailure.invalidRequest }
        try layout?.validate(sourceByteCount: UInt64(facts.st_size))
        let original = EntrySnapshot(facts)
        let verified = try verifyReadOnlyStream(byteCount: length, scratchDirectory: scratchDirectory,
            excluding: chosenCloudRoots, check: check) { consume in
            func read(_ offset: UInt64, _ count: Int) throws -> Data {
                try readImageChunk(source, at: offset, count: count, check: check)
            }
            var offset = extent.lowerBound
            while offset < extent.upperBound {
                let count = Int(min(64 << 10, extent.upperBound - offset))
                let data = if let layout { try layout.readProjection(at: offset, count: count, readingSource: read) }
                    else { try read(offset, count) }
                guard data.count == count else { throw FileOperationFailure.sourceChanged }
                try consume(data)
                offset += UInt64(count)
            }
            guard try EntrySnapshot(fd: source) == original else { throw FileOperationFailure.sourceChanged }
        }
        guard try EntrySnapshot(fd: source) == original else { throw FileOperationFailure.sourceChanged }
        return verified
    }

    /// Keep verification scratch private even when a detached container is
    /// supplied by a checked, sequential image decoder.
    package static func verifyReadOnlyStream(byteCount: UInt64, scratchDirectory: URL, excluding chosenCloudRoots: [URL],
        check: @Sendable () throws -> Void, feeding feed: (_ consume: (Data) throws -> Void) throws -> Void) throws -> Bool {
        guard (UInt64(64 << 20)...UInt64(1 << 30)).contains(byteCount), byteCount.isMultiple(of: 4_096)
        else { throw FileOperationFailure.invalidRequest }
        let directory = try DirectoryAnchor(scratchDirectory, resolve: false)
        let cloud = OrdinaryCloudAccess(chosenCloudRoots: chosenCloudRoots)
        try textRequirePrivateDirectory(directory)
        guard directory.isOnLocalVolume else { throw FileOperationFailure.accessDenied }
        try cloud.requireDirectory(directory)
        let (input, copied) = try copyForVerification(byteCount: byteCount, in: directory, check: check, feeding: feed)
        defer { close(input) }
        let verified = try verifyReadOnly(input, check: check)
        guard try EntrySnapshot(fd: input) == copied else { throw FileOperationFailure.sourceChanged }
        return verified
    }

    private static func copyForVerification(byteCount: UInt64, in directory: DirectoryAnchor, check: () throws -> Void,
        feeding feed: (_ consume: (Data) throws -> Void) throws -> Void) throws -> (Int32, EntrySnapshot) {
        try check()
        let name = ".apfs-check-" + UUID().uuidString
        let output = openat(directory.fd, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw posixFailure() }
        defer { close(output) }
        let created = try EntrySnapshot(fd: output)
        var facts = stat()
        guard fstat(output, &facts) == 0, facts.st_mode & S_IFMT == S_IFREG, facts.st_mode & 0o7777 == 0o600,
              facts.st_uid == geteuid(), facts.st_nlink == 1, facts.st_flags == 0, facts.st_size == 0
        else { throw FileOperationFailure.destinationChanged }
        try requirePrivateImageProtection(output, preservingProvenance: false)
        let input = openat(directory.fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard input >= 0 else { throw posixFailure() }
        var transferred = false
        defer { if !transferred { close(input) } }
        try directory.validate()
        guard try EntrySnapshot(fd: input) == created, try EntrySnapshot(parent: directory.fd, name: name) == created,
              unlinkat(directory.fd, name, 0) == 0, fsync(directory.fd) == 0,
              fstat(input, &facts) == 0, facts.st_nlink == 0, EntrySnapshot(facts).sameObject(as: created)
        else { throw FileOperationFailure.destinationChanged }
        guard ftruncate(output, off_t(byteCount)) == 0 else { throw posixFailure() }
        let blank = Data(count: 64 << 10)
        var offset: UInt64 = 0
        try withoutActuallyEscaping(check) { checkChunk in
            try feed { chunk in
                try checkChunk()
                let size = chunk.count
                guard (1...blank.count).contains(size), UInt64(size) <= byteCount - offset
                else { throw FileOperationFailure.sourceChanged }
                if chunk != blank.prefix(size) {
                    try writeImageChunk(chunk, to: output, at: offset, check: checkChunk)
                }
                guard try readImageChunk(input, at: offset, count: size, check: checkChunk) == chunk else {
                    throw FileOperationFailure.copyContentMismatch
                }
                offset += UInt64(size)
            }
        }
        try check()
        let stamp = try EntrySnapshot(fd: input)
        guard offset == byteCount, stamp.sameObject(as: created), stamp.size == Int64(byteCount), stamp == (try EntrySnapshot(fd: output)) else {
            throw FileOperationFailure.destinationChanged
        }
        transferred = true
        return (input, stamp)
    }

    private static func run(_ tool: Tool, into descriptor: Int32, check: @Sendable () throws -> Void) throws {
        try check()
        guard lseek(descriptor, 0, SEEK_SET) == 0 else { throw posixFailure() }
        let inherited = fcntl(descriptor, F_DUPFD_CLOEXEC, 3)
        guard inherited >= 0 else { throw posixFailure() }
        let input = FileHandle(fileDescriptor: inherited, closeOnDealloc: true)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        child.arguments = tool.sandboxArguments
        child.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
        child.environment = ["LANG": "C", "LC_ALL": "C"]
        child.standardInput = input
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        child.terminationHandler = { _ in exited.signal() }
        do { try child.run() } catch { throw FileOperationFailure.unsupported }
        do {
            let deadline = ProcessInfo.processInfo.systemUptime + 30
            while exited.wait(timeout: .now() + .milliseconds(50)) != .success {
                try check()
                guard ProcessInfo.processInfo.systemUptime < deadline else { throw FileOperationFailure.unsupported }
            }
            child.waitUntilExit()
            try check()
        } catch {
            if child.isRunning {
                child.terminate()
                if exited.wait(timeout: .now() + .seconds(1)) != .success, child.isRunning { _ = Darwin.kill(child.processIdentifier, SIGKILL) }
            }
            child.waitUntilExit()
            throw error
        }
        guard child.terminationReason == .exit, child.terminationStatus == 0 else { throw FileOperationFailure.unsupported }
    }
}
