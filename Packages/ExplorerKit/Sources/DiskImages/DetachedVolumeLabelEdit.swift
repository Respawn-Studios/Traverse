import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
import Foundation

extension RawDiskImageLayout {
    @_spi(ApplicationOwnership)
    public struct VolumeLabelEdit: Sendable, Equatable, CustomReflectable {
        fileprivate struct MappedSource: Sendable, Equatable {
            let container: MappedGUIDImage
            let table: PartitionAddition.Table
        }

        fileprivate struct ReadOnlyDMGSource: Sendable, Equatable {
            let container: PartitionAddition.CheckedReadOnlyDMG
            let table: GUIDImageResize
        }

        fileprivate enum Slot: Sendable, Equatable {
            case exFAT(ExFATRootDirectory.EntrySlot)
            case fat(DetachedFATVolumeLabel)
            case ext4(DetachedExt4VolumeLabel)
            case hfs(HFSImageVolume.LabelSlot)
            case ntfs(NTFSVolumeLabel)
            case apfs(APFSVolumeLabelBlock)

            func replacements(with label: String) throws -> [DiskImageCopyLayout.Replacement] {
                switch self {
                case .exFAT(let slot):
                    var entry = Data(count: 32)
                    entry[0] = 0x83
                    entry[1] = UInt8(label.utf16.count)
                    for (index, unit) in label.utf16.enumerated() {
                        entry[2 + 2 * index] = UInt8(truncatingIfNeeded: unit)
                        entry[3 + 2 * index] = UInt8(unit >> 8)
                    }
                    return [.init(offset: slot.offset, expecting: slot.bytes, bytes: entry)]
                case .fat(let slots):
                    return slots.replacements(with: label)
                case .ext4(let slots):
                    return slots.replacements(with: label)
                case .hfs(let slot):
                    return [try slot.replacement(with: label)]
                case .ntfs(let slot):
                    return try slot.replacements(with: label)
                case .apfs(let slot):
                    return [try slot.rename(to: label, at: .now)]
                }
            }
        }

        fileprivate let image: RawDiskImageLayout
        fileprivate let container: DetachedFixedVHD?
        fileprivate let mapped: MappedSource?
        fileprivate let readOnlyDMG: ReadOnlyDMGSource?
        fileprivate let slots: [Int: Slot]
        fileprivate let apfsVerificationDirectory: URL?
        fileprivate var verifiedAPFS: Set<Int> = []
        public var partitions: [Partition] {
            image.partitions.filter { partition in
                if case .apfs? = slots[partition.id] { return verifiedAPFS.contains(partition.id) }
                guard let wrappedSectorBytes else { return slots[partition.id] != nil }
                switch slots[partition.id] {
                case .exFAT?, .fat?: return true
                case .ntfs?: return wrappedSectorBytes == 512
                case .ext4?, .hfs?: return readOnlyDMG != nil && wrappedSectorBytes == 512
                default: return false
                }
            }
        }
        public var isFixedVHD: Bool { container != nil }
        public var rawSourceFormat: String? { readOnlyDMG == nil ? mapped?.container.formatName : "DMG" }
        private var wrappedSectorBytes: UInt64? { readOnlyDMG == nil ? mapped?.container.logicalSectorBytes : 512 }
        private var fileByteCount: UInt64 {
            readOnlyDMG?.container.fileBytes ?? mapped?.container.sourceBytes ?? container?.fileBytes ?? image.byteCount
        }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func currentName(for partition: Partition) -> String? {
            if case .hfs(let slot)? = slots[partition.id] { return slot.name }
            if case .ntfs(let slot)? = slots[partition.id] { return slot.name }
            if case .apfs? = slots[partition.id] { return partition.apfsHeader?.volumes?.first?.name }
            return partition.exFATBootRecord?.rootMetadata?.volumeLabel
                ?? partition.fat32BootRecord?.volumeLabel ?? partition.fat16BootRecord?.volumeLabel
                ?? partition.ext4Superblock?.volumeLabel
        }

        public func format(for partition: Partition) -> BlankDiskImageOptions.PartitionFormat? {
            switch slots[partition.id] {
            case .exFAT: .exFAT
            case .fat: partition.fat32BootRecord != nil ? .fat32 : .fat16
            case .ext4: .ext4
            case .hfs: partition.hfsVolumeHeader?.format == .hfsX ? .hfsX : .hfsPlus
            case .apfs: partition.apfsHeader?.volumes?.first?.caseSensitive == true ? .apfsCaseSensitive : .apfs
            case .ntfs, nil: nil
            }
        }

        public func formatName(for partition: Partition) -> String? {
            if case .ntfs? = slots[partition.id] { return "NTFS" }
            return format(for: partition)?.rawValue
        }

        public func volumeNameValidationMessage(for partition: Partition) -> String {
            if case .ntfs(let slot)? = slots[partition.id] {
                return "Enter a different NTFS name of up to \(slot.maximumUTF16Units) UTF-16 units without Windows filename separators."
            }
            if case .apfs? = slots[partition.id] {
                return "Enter a different APFS name of up to 64 UTF-8 bytes without filename separators."
            }
            if format(for: partition) == .exFAT { return "Enter a different exFAT name of up to 11 UTF-16 units." }
            let limit = switch format(for: partition) {
            case .ext4: 16
            case .hfsPlus, .hfsX: 31
            default: 11
            }
            return "Use up to \(limit) ASCII letters, digits, spaces, hyphens, or underscores."
        }

        public func volumeName(_ proposed: String, for partition: Int) -> String? {
            guard let original = partitions.first(where: { $0.id == partition }) else { return nil }
            if case .ntfs(let slot)? = slots[partition] {
                guard let label = slot.volumeName(proposed), !slot.name.utf16.elementsEqual(label.utf16) else { return nil }
                return label
            }
            if case .apfs? = slots[partition] {
                guard let label = BlankDiskImageOptions.normalizedVolumeLabel(proposed, for: .volumeAPFS),
                      currentName(for: original)?.utf8.elementsEqual(label.utf8) != true else { return nil }
                return label
            }
            guard let format = format(for: original),
                  let label = format.volumeName(proposed), (format != .fat16 && format != .fat32) || label != "NO NAME",
                  currentName(for: original)?.utf16.elementsEqual(label.utf16) != true else { return nil }
            return label
        }

        public func prepareCopy(of row: FileEntry, partition id: Int, label proposed: String, named name: String,
            observing selection: FileOperationSelection, excluding roots: [URL], using operations: RecoverableFileOperations)
            async throws -> ReceivedFilePlan {
            guard let label = volumeName(proposed, for: id), let slot = slots[id],
                  let partition = partitions.first(where: { $0.id == id }) else { throw FileOperationFailure.invalidRequest }
            let suffix = row.url.pathExtension.lowercased()
            guard RawDiskImageLayout.supportsVolumeLabelEdit(row), row.byteCount == Int64(fileByteCount),
                  (suffix == "vhd") == isFixedVHD, (mapped != nil) == MappedGUIDImage.supports(row),
                  (readOnlyDMG != nil) == RawDiskImageLayout.supportsReadOnlyDMGPartitionEdit(row),
                  mapped.map({ $0.container.fileExtension == suffix }) != false else { throw FileOperationFailure.sourceChanged }
            let bytes = container?.fileBytes ?? image.byteCount
            let wrappedEdit = try wrappedSectorBytes.map { sector -> DiskImageCopyLayout.PartitionSource in
                switch slot {
                case .exFAT: return .renameExFATVolume(partition.bytes, sector: sector)
                case .fat: return .renameFATVolume(partition.bytes, sector: sector)
                case .ntfs where sector == 512: return .renameNTFSVolume(partition.bytes)
                case .ext4 where sector == 512 && readOnlyDMG != nil: return .renameExt4Volume(partition.bytes)
                case .hfs(let checked) where sector == 512 && readOnlyDMG != nil:
                    return .renameHFSVolume(checked, name: label)
                case .apfs: return .renameAPFSVolume(partition.bytes)
                default: throw FileOperationFailure.invalidRequest
                }
            }
            let editSource: DiskImageCopyLayout.PartitionSource?
            if isFixedVHD, case .apfs = slot { editSource = .renameAPFSVolume(partition.bytes) }
            else { editSource = wrappedEdit }
            let replacements = try slot.replacements(with: label)
            let mutation = DiskImageCopyLayout(range: 0..<bytes, replacements: replacements, partitionSource: editSource)
            @Sendable func checkedMutation(_ read: (UInt64, Int) throws -> Data) throws -> DiskImageCopyLayout {
                let fresh = try RawDiskImageLayout.volumeLabels(byteCount: bytes, fixedVHD: isFixedVHD,
                    apfsVerificationDirectory: apfsVerificationDirectory, read: read)
                guard fresh.image == image, fresh.slots == slots, fresh.container == container else {
                    throw FileOperationFailure.sourceChanged
                }
                let projected = try RawDiskImageLayout.volumeLabels(byteCount: bytes, fixedVHD: isFixedVHD,
                    apfsVerificationDirectory: apfsVerificationDirectory) {
                    try mutation.readProjection(at: $0, count: $1, readingSource: read)
                }
                try verify(projected, replacing: partition, label: label)
                return mutation
            }
            let checkingOutput: (@Sendable (Int32, UInt64, @Sendable () throws -> Void) throws -> Void)?
            let verifiesRegularOutput: Bool = switch slot {
            case .apfs: false
            case .ntfs: true
            default: wrappedSectorBytes != nil
            }
            if verifiesRegularOutput {
                checkingOutput = { fd, count, check in
                    let output = try RawDiskImageLayout.volumeLabels(byteCount: count, fixedVHD: isFixedVHD) { offset, length in
                        try check()
                        return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                    }
                    try verify(output, replacing: partition, label: label)
                }
            } else if let container {
                checkingOutput = { fd, count, check in
                    try container.checkOutput(fd, fileBytes: count, check: check)
                }
            } else { checkingOutput = nil }
            let checkingReadOnlyOutput: (@Sendable (Int32, UInt64, @Sendable () throws -> Void) throws -> Void)?
            if case .apfs = slot, let patch = replacements.first {
                checkingReadOnlyOutput = { fd, count, check in
                    let output = try RawDiskImageLayout.volumeLabels(byteCount: count, fixedVHD: isFixedVHD,
                        apfsVerificationDirectory: apfsVerificationDirectory) { offset, length in
                        try check()
                        return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                    }
                    guard case .apfs(let updated)? = output.slots[id], updated.offset == patch.offset,
                          updated.bytes == patch.bytes else { throw FileOperationFailure.destinationChanged }
                    try verify(output, replacing: partition, label: label)
                    guard try output.verifyAPFSVolume(fd, in: partition, excluding: roots, check: check) else {
                        throw FileOperationFailure.unsupported
                    }
                }
            } else { checkingReadOnlyOutput = nil }
            if let readOnlyDMG {
                return try await PartitionAddition.prepareEditedCopy(of: row, named: name, in: .guid(readOnlyDMG.table),
                    observing: selection, excluding: roots, using: operations, readOnlyDMG: readOnlyDMG.container,
                    checkingOutput: checkingOutput, checkingReadOnlyOutput: checkingReadOnlyOutput) { read, _ in try checkedMutation(read) }
            }
            if let mapped {
                return try await PartitionAddition.prepareEditedCopy(of: row, named: name, in: mapped.table,
                    observing: selection, excluding: roots, using: operations, mapped: mapped.container,
                    checkingOutput: checkingReadOnlyOutput == nil ? checkingOutput : nil,
                    checkingReadOnlyOutput: checkingReadOnlyOutput) { read, _ in try checkedMutation(read) }
            }
            do {
                return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots,
                    outputFormat: isFixedVHD ? .editedFixedVHD : .raw, checkingOutput: checkingOutput,
                    checkingReadOnlyOutput: checkingReadOnlyOutput) {
                    fd, count, check in
                    func read(_ offset: UInt64, _ length: Int) throws -> Data {
                        try check()
                        return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                    }
                    guard UInt64(count) == bytes else { throw FileOperationFailure.sourceChanged }
                    return try checkedMutation(read)
                }
            } catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
            catch ResidentLocalFileSource.Failure.unavailable { throw FileOperationFailure.unsupported }
            catch ResidentLocalFileSource.Failure.tooLarge { throw FileOperationFailure.unsupported }
            catch is Failure { throw FileOperationFailure.sourceChanged }
        }

        fileprivate func verifyAPFSVolume(_ descriptor: Int32, in partition: Partition, excluding roots: [URL],
            check: @Sendable () throws -> Void) throws -> Bool {
            if let apfsVerificationDirectory {
                if let readOnlyDMG {
                    return try readOnlyDMG.container.verifyAPFSPartition(descriptor, extent: partition.bytes,
                        scratch: apfsVerificationDirectory, excluding: roots, check: check)
                }
                return try APFSImageVolume.verifyReadOnlyPartition(descriptor, extent: partition.bytes,
                    scratchDirectory: apfsVerificationDirectory, excluding: roots, projecting: mapped?.container.layout, check: check)
            }
            return try APFSImageVolume.verifyReadOnly(descriptor, check: check)
        }

        private func verify(_ offer: VolumeLabelEdit, replacing part: Partition, label: String) throws {
            let projected = offer.image
            guard offer.container == container, projected.imageFormat == image.imageFormat,
                  projected.byteCount == image.byteCount, projected.scheme == image.scheme,
                  projected.logicalSectorBytes == image.logicalSectorBytes,
                  projected.diskGUID == image.diskGUID, projected.guidUnallocatedRanges == image.guidUnallocatedRanges,
                  projected.partitions.filter({ $0.id != part.id }) == image.partitions.filter({ $0.id != part.id }),
                  let next = projected.partitions.first(where: { $0.id == part.id }),
                  next.guidEntry == part.guidEntry, next.bytes == part.bytes, next.kind == part.kind,
                  offer.slots[part.id] != nil, offer.currentName(for: next)?.utf16.elementsEqual(label.utf16) == true
            else { throw Failure.invalidLayout }
            if case .apfs(let before)? = slots[part.id] {
                guard case .apfs(let after)? = offer.slots[part.id], before.offset == after.offset,
                      let previous = part.apfsHeader, let current = next.apfsHeader, previous.uuid == current.uuid,
                      previous.checkpoint == current.checkpoint, previous.capacity == current.capacity,
                      previous.volumes?.first?.uuid == current.volumes?.first?.uuid else { throw Failure.invalidLayout }
            } else if case .ntfs? = slots[part.id] {
                guard case .ntfs? = offer.slots[part.id], let before = part.ntfsBootRecord, let after = next.ntfsBootRecord,
                      after.matchesBootGeometry(before)
                else { throw Failure.invalidLayout }
            } else if let before = part.exFATBootRecord, let after = next.exFATBootRecord,
               let old = before.rootMetadata, let new = after.rootMetadata {
                guard before.clusterBytes == after.clusterBytes, before.capacity == after.capacity,
                      !after.markedDirty, !after.reportsMediaFailure, old.freeBytes == new.freeBytes,
                      old.allocatedClusters == new.allocatedClusters else { throw Failure.invalidLayout }
            } else if let before = part.ext4Superblock, let after = next.ext4Superblock, case .ext4? = slots[part.id] {
                guard before.uuid == after.uuid, before.blockBytes == after.blockBytes, before.capacity == after.capacity,
                      before.reportedFreeBytes == after.reportedFreeBytes, !after.reportsJournal,
                      !after.reportsErrors, !after.needsJournalRecovery, !after.markedReadOnly else { throw Failure.invalidLayout }
            } else if let before = part.hfsVolumeHeader, case .hfs? = slots[part.id] {
                guard let after = next.hfsVolumeHeader, case .hfs? = offer.slots[part.id],
                      before.format == after.format, before.blockBytes == after.blockBytes, before.capacity == after.capacity,
                      before.reportedFreeBytes == after.reportedFreeBytes, before.reportsJournal == after.reportsJournal,
                      before.catalogComparison == after.catalogComparison,
                      before.checkedCatalog?.fileCount == after.checkedCatalog?.fileCount,
                      after.checkedCatalog?.volumeLabel == label else { throw Failure.invalidLayout }
            } else {
                guard let before = part.fat32BootRecord ?? part.fat16BootRecord,
                      let after = next.fat32BootRecord ?? next.fat16BootRecord, before.capacity == after.capacity,
                      before.clusterBytes == after.clusterBytes, before.allocationCheck == after.allocationCheck
                else { throw Failure.invalidLayout }
            }
        }
    }

    @_spi(ApplicationOwnership)
    public static func supportsVolumeLabelEdit(_ row: FileEntry) -> Bool {
        if MappedGUIDImage.supports(row) || supportsReadOnlyDMGPartitionEdit(row) { return true }
        return supports(row) && ["raw", "img", "vhd", "apfs"].contains(row.url.pathExtension.lowercased())
            && row.byteCount.map { (Int64(1 << 20)...Int64(1 << 30)).contains($0) && $0.isMultiple(of: 512) } == true
    }

    @_spi(ApplicationOwnership)
    public static func inspectVolumeLabels(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil,
        apfsVerificationDirectory: URL? = nil)
        async throws -> VolumeLabelEdit {
        guard supportsVolumeLabelEdit(row) else { throw Failure.unsupported }
        let suffix = row.url.pathExtension.lowercased()
        let isMapped = MappedGUIDImage.supports(row)
        let isReadOnlyDMG = supportsReadOnlyDMGPartitionEdit(row)
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, bytes in
            func readFile(_ offset: UInt64, _ length: Int) throws -> Data {
                try Task.checkCancellation()
                return try read(fd, offset: offset, length: length)
            }
            if isReadOnlyDMG {
                let (table, container) = try checkedReadOnlyDMGCapacity(fileBytes: bytes, read: readFile)
                var wrapper = try container.reopen(fd, check: { try Task.checkCancellation() })
                let scratch = table.geometry.partitions.filter { $0.apfsHeader != nil }.count == 1 ? apfsVerificationDirectory : nil
                let raw = try volumeLabels(byteCount: container.guestBytes, fixedVHD: false, apfsVerificationDirectory: scratch) {
                    try wrapper.readMetadata(at: $0, length: $1, read: readFile)
                }
                guard raw.image == table.geometry else { throw Failure.unsupported }
                var offer = VolumeLabelEdit(image: raw.image, container: nil, mapped: nil,
                    readOnlyDMG: .init(container: container, table: table), slots: raw.slots, apfsVerificationDirectory: scratch)
                try qualifyAPFSLabels(in: &offer, descriptor: fd, excluding: roots)
                guard !offer.partitions.isEmpty else { throw Failure.unsupported }
                return offer
            }
            guard isMapped else {
                var offer = try volumeLabels(byteCount: bytes, fixedVHD: suffix == "vhd",
                    apfsVerificationDirectory: apfsVerificationDirectory, read: readFile)
                try qualifyAPFSLabels(in: &offer, descriptor: fd, excluding: roots)
                guard !offer.partitions.isEmpty, suffix != "apfs" || !offer.verifiedAPFS.isEmpty else { throw Failure.unsupported }
                return offer
            }
            let (table, _, container) = try checkedPartitionEditTable(byteCount: bytes, extension: suffix, read: readFile)
            guard let mapped = container else { throw Failure.unsupported }
            let guest = mapped.layout
            func readGuest(_ offset: UInt64, _ length: Int) throws -> Data {
                try guest.readProjection(at: offset, count: length, readingSource: readFile)
            }
            let raw = try volumeLabels(byteCount: mapped.capacity, fixedVHD: false,
                apfsVerificationDirectory: apfsVerificationDirectory, read: readGuest)
            guard raw.image == table.layout else { throw Failure.unsupported }
            var offer = VolumeLabelEdit(image: raw.image, container: nil, mapped: .init(container: mapped, table: table), readOnlyDMG: nil,
                slots: raw.slots, apfsVerificationDirectory: raw.apfsVerificationDirectory)
            try qualifyAPFSLabels(in: &offer, descriptor: fd, excluding: roots)
            guard !offer.partitions.isEmpty else { throw Failure.unsupported }
            return offer
        }
    }

    private static func qualifyAPFSLabels(in offer: inout VolumeLabelEdit, descriptor: Int32, excluding roots: [URL]) throws {
        for partition in offer.image.partitions {
            if case .apfs? = offer.slots[partition.id],
               try offer.verifyAPFSVolume(descriptor, in: partition, excluding: roots, check: { try Task.checkCancellation() }) {
                offer.verifiedAPFS.insert(partition.id)
            }
        }
    }

    private static func volumeLabels(byteCount: UInt64, fixedVHD: Bool,
                                     apfsVerificationDirectory: URL? = nil,
                                     read: (UInt64, Int) throws -> Data) throws -> VolumeLabelEdit {
        guard (1 << 20...1 << 30).contains(byteCount), byteCount.isMultiple(of: 512) else { throw Failure.unsupported }
        let container: DetachedFixedVHD?
        if fixedVHD {
            container = try DetachedFixedVHD(fileBytes: byteCount, read: read)
        } else {
            guard try !read(byteCount - UInt64(FixedVHDFooter.size), 8).elementsEqual("conectix".utf8) else { throw Failure.unsupported }
            container = nil
        }
        let image = try readImage(byteCount: byteCount, checkingOpticalVolume: true, checkingFixedVHD: fixedVHD) { offset, length in
            if let container, offset == container.capacity, length == container.footer.count { return container.footer }
            return try read(offset, length)
        }
        if fixedVHD, try iso9660Volume(byteCount: image.byteCount, read: read) != nil { throw Failure.unsupported }
        let sector = image.logicalSectorBytes
        let apfsScratch = image.scheme == .guid ? apfsVerificationDirectory : nil
        let checksAPFSLabels = apfsScratch != nil || (!fixedVHD && image.scheme == .volumeOnly)
        let standaloneWithoutSectorSize = image.scheme == .volumeOnly && image.partitions.contains {
            $0.ext4Superblock != nil || $0.hfsVolumeHeader != nil || checksAPFSLabels && $0.apfsHeader != nil
        }
        guard image.imageFormat == (fixedVHD ? .fixedVHD : .raw),
              !fixedVHD || (image.byteCount >= 1 << 20 && (image.scheme == .guid || image.scheme == .masterBootRecord)),
              standaloneWithoutSectorSize || sector == 512 || sector == 4_096, image.opticalVolume == nil,
              !image.hasUnverifiedEmbeddedMap, !image.hasUnverifiedExtendedPartition,
              image.scheme == .guid || image.scheme == .volumeOnly
                || (sector == 512 && image.scheme == .applePartitionMap)
                || (sector == 512 && image.scheme == .masterBootRecord && image.partitions.allSatisfy { (1...4).contains($0.id) })
        else { throw Failure.unsupported }
        let standaloneNTFS = !fixedVHD && image.scheme == .volumeOnly && sector == 512
        let supported = image.partitions.filter {
            let checkedNTFS = standaloneNTFS && $0.ntfsBootRecord != nil || image.checkedNTFSPartition(of: $0) != nil
            return $0.exFATBootRecord?.rootMetadata != nil
                || $0.fat32BootRecord?.allocation?.checkedMirror == true
                || (sector == 512 && $0.fat16BootRecord?.allocation?.checkedMirror == true)
                || $0.ext4Superblock != nil || $0.hfsVolumeHeader != nil || checkedNTFS
                || (checksAPFSLabels && $0.apfsHeader != nil)
        }
        var slots: [Int: VolumeLabelEdit.Slot] = [:]
        for partition in supported {
            if checksAPFSLabels, partition.apfsHeader != nil,
               let slot = try checkedAPFSVolumeLabelBlock(in: image, partitionID: partition.id, read: read) {
                slots[partition.id] = .apfs(slot)
            } else if let sector, partition.exFATBootRecord != nil {
                slots[partition.id] = try exFATLabelSlot(in: partition.bytes, sector: sector, read: read).map(VolumeLabelEdit.Slot.exFAT)
            } else if let sector, partition.fat32BootRecord != nil || partition.fat16BootRecord != nil {
                slots[partition.id] = try DetachedFATVolumeLabel.inspect(partition, sector: UInt64(sector), read: read).map(VolumeLabelEdit.Slot.fat)
            } else if partition.hfsVolumeHeader != nil {
                slots[partition.id] = try HFSImageVolume.inspectLabel(in: partition.bytes, read: read).map(VolumeLabelEdit.Slot.hfs)
            } else if partition.ntfsBootRecord != nil {
                slots[partition.id] = try checkedNTFSVolumeLabel(in: partition.bytes, read: read).map(VolumeLabelEdit.Slot.ntfs)
            } else {
                slots[partition.id] = try DetachedExt4VolumeLabel.inspect(partition, read: read).map(VolumeLabelEdit.Slot.ext4)
            }
            guard slots.count <= 8 else { throw Failure.unsupported }
        }
        guard !slots.isEmpty else { throw Failure.unsupported }
        return .init(image: image, container: container, mapped: nil, readOnlyDMG: nil, slots: slots, apfsVerificationDirectory: apfsScratch)
    }
}
