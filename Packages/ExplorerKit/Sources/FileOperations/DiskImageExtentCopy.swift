import CryptoKit
import Darwin
import ExplorerCore
import Foundation

package struct DiskImageCopyLayout: Equatable, Sendable {
    package enum OutputFormat: Sendable {
        case raw, fixedVHD, editedFixedVHD, resizedFixedVHD, reformattedFixedVHD, readOnlyDMG, fixedVHDX, qcow2

        var suffix: String {
            switch self {
            case .raw: ".img"
            case .fixedVHD, .editedFixedVHD, .resizedFixedVHD, .reformattedFixedVHD: ".vhd"
            case .readOnlyDMG: ".dmg"
            case .fixedVHDX: ".vhdx"
            case .qcow2: ".qcow2"
            }
        }

        package func accepts(_ name: String) -> Bool {
            guard name.lowercased().hasSuffix(suffix) else { return false }
            if self == .fixedVHDX || self == .qcow2 {
                return name.utf8.count > suffix.utf8.count && (try? validateName(name)) != nil
            }
            return BlankDiskImageOptions.maximumSizeMiB(forFilename: name) != nil
        }
    }

    package enum StandaloneImageTrailer: Equatable, Sendable {
        case none, fixedVHD, readOnlyDMG(bytes: UInt64)

        func matches(byteCount: UInt64) -> Bool {
            switch self {
            case .none: byteCount == 0
            case .fixedVHD: byteCount == UInt64(FixedVHDFooter.size)
            case .readOnlyDMG(let bytes):
                byteCount == bytes && bytes > UInt64(UDIFImageFooter.trailerBytes)
                    && bytes <= UInt64(UDIFImageFooter.trailerBytes + UDIFImageFooter.maximumPropertyListBytes)
            }
        }
    }

    package enum PartitionSource: Equatable, Sendable {
        case vacant(Range<UInt64>)
        case blankAllocatedPartition(Range<UInt64>)
        case discard(Range<UInt64>)
        case formatStandaloneVolume(Range<UInt64>, discardingTrailer: StandaloneImageTrailer)
        case trimEmptyTail(Range<UInt64>)
        case trimPrimaryMBRTail(Range<UInt64>)
        case resizeAppleMapMedia(Range<UInt64>)
        case trimVolumeTail(Range<UInt64>)
        case trimExFATVolumeTail(Range<UInt64>)
        case rebasedVolume(Range<UInt64>)
        case rebasedNTFS(Range<UInt64>)
        case growFAT32VolumeData(Range<UInt64>)
        case growExFATVolumeData(Range<UInt64>, trailingPadding: Range<UInt64>)
        case resizePartition(PartitionVolumeResize)
        case relocatePartition(PartitionRelocation)
        case renameExFATVolume(Range<UInt64>, sector: UInt64)
        case renameFATVolume(Range<UInt64>, sector: UInt64)
        case renameNTFSVolume(Range<UInt64>)
        case renameExt4Volume(Range<UInt64>)
        case renameHFSVolume(HFSImageVolume.LabelSlot, name: String)
        case renameAPFSVolume(Range<UInt64>)
        case rebuildAPFSHeader(Range<UInt64>)
        case rebuildExt4Superblock(Range<UInt64>, group: Int)

        var extent: Range<UInt64> {
            switch self {
            case .vacant(let bytes), .blankAllocatedPartition(let bytes), .discard(let bytes), .trimEmptyTail(let bytes),
                 .trimPrimaryMBRTail(let bytes), .resizeAppleMapMedia(let bytes), .trimVolumeTail(let bytes),
                 .trimExFATVolumeTail(let bytes), .rebasedVolume(let bytes), .rebasedNTFS(let bytes),
                 .renameNTFSVolume(let bytes), .renameExt4Volume(let bytes), .renameAPFSVolume(let bytes), .rebuildAPFSHeader(let bytes): bytes
            case .growFAT32VolumeData(let bytes), .growExFATVolumeData(let bytes, _): bytes
            case .renameHFSVolume(let slot, _): slot.partition
            case .resizePartition(let change): change.original
            case .relocatePartition(let change): change.original
            case .renameExFATVolume(let bytes, _), .renameFATVolume(let bytes, _), .formatStandaloneVolume(let bytes, _): bytes
            case .rebuildExt4Superblock(let bytes, _): bytes
            }
        }
    }

    package struct PartitionRelocation: Equatable, Sendable {
        package enum Format: Equatable, Sendable { case volume(WrappedFilesystem), ntfs }
        package enum Table: Equatable, Sendable { case guid, primaryMBR(slot: Int), appleMap(volume: Int, free: Int) }

        let original: Range<UInt64>
        let destination: Range<UInt64>
        let sector: UInt64
        let format: Format
        let table: Table

        package init(original: Range<UInt64>, destination: Range<UInt64>, sector: UInt64, format: Format, table: Table = .guid) {
            self.original = original
            self.destination = destination
            self.sector = sector
            self.format = format
            self.table = table
        }

        func fits(_ patches: [Replacement], guestBytes: UInt64) -> Bool {
            guard [512, 4_096].contains(sector), guestBytes.isMultiple(of: sector),
                  original.count == destination.count, original.count >= 1 << 20, !original.overlaps(destination),
                  destination.lowerBound.isMultiple(of: 1 << 20), destination.upperBound <= guestBytes,
                  [original, destination].allSatisfy({ span in
                      span.lowerBound.isMultiple(of: sector) && span.upperBound.isMultiple(of: sector)
                  }) else { return false }
            let before: [(UInt64, UInt64)], after: [(UInt64, UInt64)]
            switch table {
            case .guid:
                let entries: UInt64 = 16_384
                guard guestBytes >= 2 * entries + 4 * sector,
                      [original, destination].allSatisfy({ $0.lowerBound >= 2 * sector + entries
                          && $0.upperBound <= guestBytes - entries - sector }) else { return false }
                before = [(sector, sector), (2 * sector, entries)]
                after = [(guestBytes - entries - sector, entries), (guestBytes - sector, sector)]
            case .primaryMBR(let slot):
                guard sector == 512, let first = patches.first, let old = first.expected,
                      (try? DiskImageCopyLayout.relocatePrimaryMBRPartition(original, to: destination, slot: slot,
                          format: format, mediaBytes: guestBytes, in: old)) == first else { return false }
                before = [(0, 512)]
                after = []
            case .appleMap(let volume, let free):
                guard sector == 512, format == .volume(.hfs), patches.count == 1,
                      let patch = patches.first, let originalRecords = patch.expected,
                      (try? DiskImageCopyLayout.relocateAppleMapPartition(original, to: destination, volume: volume,
                          free: free, mediaBytes: guestBytes, records: originalRecords)) == patch else { return false }
                before = [(512, UInt64(originalRecords.count))]
                after = []
            }
            let start = destination.lowerBound
            let bootOffsets: [UInt64], bootSize: UInt64
            switch format {
            case .volume(.apfs) where original.lowerBound.isMultiple(of: 4_096) && original.count.isMultiple(of: 4_096),
                 .volume(.hfs), .volume(.ext4):
                bootOffsets = []
                bootSize = 0
            case .volume(.fat16) where sector == 512: bootOffsets = [start]; bootSize = sector
            case .volume(.fat32): bootOffsets = [start, start + 6 * sector]; bootSize = sector
            case .volume(.exFAT): bootOffsets = [start, start + 12 * sector]; bootSize = 12 * sector
            case .ntfs where sector == 512: bootOffsets = [start + 28, destination.upperBound - sector + 28]; bootSize = 4
            default: return false
            }
            let shapes = before + bootOffsets.map { ($0, bootSize) } + after
            guard patches.map(\.offset) == shapes.map(\.0), patches.map({ UInt64($0.bytes.count) }) == shapes.map(\.1),
                  patches.allSatisfy({ $0.expected?.count == $0.bytes.count }) else { return false }
            if format == .ntfs { return adjustsNTFSOffsets(patches[before.count], patches[before.count + 1]) }
            return true
        }

        private func adjustsNTFSOffsets(_ first: Replacement, _ backup: Replacement) -> Bool {
            guard first.expected == backup.expected, first.bytes == backup.bytes,
                  let originalLBA = UInt32(exactly: original.lowerBound / sector),
                  let destinationLBA = UInt32(exactly: destination.lowerBound / sector) else { return false }
            let zeros = Data(count: 4)
            if first.expected == zeros { return first.bytes == zeros }
            let originalOffset = withUnsafeBytes(of: originalLBA.littleEndian) { Data($0) }
            let newOffset = withUnsafeBytes(of: destinationLBA.littleEndian) { Data($0) }
            return first.expected == originalOffset && first.bytes == newOffset
        }
    }

    package struct PartitionVolumeResize: Equatable, Sendable {
        package enum Format: Equatable, Sendable { case fat16, fat32, exFAT, ext4 }
        package enum Table: Equatable, Sendable { case guid, primaryMBR }
        package struct Relocation: Equatable, Sendable {
            let originalData: Range<UInt64>
            let destination: UInt64

            package init(originalData: Range<UInt64>, destination: UInt64) {
                self.originalData = originalData
                self.destination = destination
            }
        }

        let format: Format
        let table: Table
        let sector: UInt64
        let original: Range<UInt64>
        let end: UInt64
        let relocating: Relocation?

        package init(format: Format, table: Table, sector: UInt64, original: Range<UInt64>, end: UInt64, relocating: Relocation? = nil) {
            self.format = format
            self.table = table
            self.sector = sector
            self.original = original
            self.end = end
            self.relocating = relocating
        }

        var blankSource: Range<UInt64> { min(original.upperBound, end)..<max(original.upperBound, end) }

        func fits(_ replacements: [Replacement], in bytes: UInt64) -> Bool {
            guard [512, 4_096].contains(sector), original.lowerBound.isMultiple(of: sector), end.isMultiple(of: sector),
                  original.lowerBound < end, end <= bytes, original.upperBound <= bytes else { return false }
            let volume = replacements.filter { original.lowerBound <= $0.offset && $0.offset < end }
            let map = replacements.filter { $0.offset < original.lowerBound || $0.offset >= end }
            guard mapFits(map, imageBytes: bytes),
                  volume.allSatisfy({ UInt64($0.bytes.count) <= end - $0.offset }) else { return false }

            if format == .fat16 { return fitsFAT16Resize(volume) }
            if format == .ext4 {
                let sizes = [original.upperBound - original.lowerBound, end - original.lowerBound]
                return relocating == nil && end != original.upperBound
                    && sizes.allSatisfy { (16 << 20...128 << 20).contains($0) && $0.isMultiple(of: 4_096) }
                    && volume.map(\.offset) == [1_024, 4_096, 8_192].map { original.lowerBound + $0 }
                    && volume.map({ $0.bytes.count }) == [1_024, 4_096, 4_096]
            }

            if let relocation = relocating {
                let data = relocation.originalData
                guard original.upperBound < end, original.lowerBound < data.lowerBound,
                      !data.isEmpty, data.upperBound <= original.upperBound, data.lowerBound <= relocation.destination,
                      relocation.destination < end, UInt64(data.count) < end - relocation.destination else { return false }
                if format == .fat32 {
                    return data.upperBound == original.upperBound && (3...28).contains(volume.count)
                        && volume.first?.offset == original.lowerBound
                        && volume.allSatisfy { $0.offset < relocation.destination && UInt64($0.bytes.count) <= relocation.destination - $0.offset }
                }
                return (4...32).contains(volume.count) && hasExFATBootPair(volume)
            }
            guard end < original.upperBound else { return false }
            if format == .fat32 {
                return volume.map(\.offset) == [0, 1, 6, 7].map { original.lowerBound + UInt64($0) * sector }
                    && volume.allSatisfy { $0.bytes.count == Int(sector) }
            }
            return volume.count == 3 && hasExFATBootPair(volume)
                && volume[2].offset >= original.lowerBound + 24 * sector && volume[2].bytes.count == 32
        }

        private func fitsFAT16Resize(_ volume: [Replacement]) -> Bool {
            guard sector == 512, relocating == nil, end != original.upperBound,
                  volume.count == 1, let patch = volume.first, patch.offset == original.lowerBound,
                  let old = patch.expected, old.startIndex == 0, old.count == 512, patch.bytes.count == 512,
                  old[510..<512].elementsEqual([0x55, 0xaa]) else { return false }
            func field<T: FixedWidthInteger>(_ offset: Int, _ type: T.Type) -> T {
                old.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: type)) }
            }
            let oldCount = (original.upperBound - original.lowerBound) / sector
            let newCount = (end - original.lowerBound) / sector
            guard field(11, UInt16.self) == sector,
                  [0, original.lowerBound / sector].contains(UInt64(field(28, UInt32.self))) else { return false }
            let small = field(19, UInt16.self), large = field(32, UInt32.self)
            var expected = old
            if small == 0 {
                guard UInt64(large) == oldCount, let count = UInt32(exactly: newCount) else { return false }
                withUnsafeBytes(of: count.littleEndian) { expected.replaceSubrange(32..<36, with: $0) }
            } else {
                guard large == 0, UInt64(small) == oldCount, let count = UInt16(exactly: newCount) else { return false }
                withUnsafeBytes(of: count.littleEndian) { expected.replaceSubrange(19..<21, with: $0) }
            }
            return patch.bytes == expected
        }

        private func mapFits(_ map: [Replacement], imageBytes: UInt64) -> Bool {
            switch table {
            case .primaryMBR:
                return sector == 512 && original.lowerBound >= 512 && map.count == 1
                    && map[0].offset == 0 && map[0].bytes.count == 512
            case .guid:
                guard imageBytes >= 2 * sector + 2 * 16_384 else { return false }
                let backup = imageBytes - sector - 16_384
                return map.map(\.offset) == [sector, 2 * sector, backup, imageBytes - sector]
                    && map.map({ $0.bytes.count }) == [Int(sector), 16_384, 16_384, Int(sector)]
                    && 2 * sector + 16_384 <= original.lowerBound && end <= backup
            }
        }

        private func hasExFATBootPair(_ patches: [Replacement]) -> Bool {
            let boot = Int(12 * sector)
            return patches[0].offset == original.lowerBound && patches[0].bytes.count == boot
                && patches[1].offset == original.lowerBound + 12 * sector && patches[1].bytes.count == boot
        }
    }

    let range: Range<UInt64>
    let outputByteCount: UInt64
    let outputOffset: UInt64
    let replacements: [Replacement]
    let partitionSource: PartitionSource?
    let sourcePayloadIntegrity: PayloadIntegrity?
    let authoredAPFSVolume: APFSImageVolume?
    private let blockMap: BlockMap?
    fileprivate var copiedOutputRange: Range<UInt64> { outputOffset..<(outputOffset + (range.upperBound - range.lowerBound)) }
    private var blankSource: Range<UInt64>? {
        switch partitionSource {
        case .vacant(let extent), .blankAllocatedPartition(let extent), .trimEmptyTail(let extent), .trimPrimaryMBRTail(let extent),
             .trimVolumeTail(let extent), .trimExFATVolumeTail(let extent): extent
        case .resizeAppleMapMedia(let free):
            // A fixed VHD output appends a footer outside guest capacity.
            range.upperBound < free.upperBound ? range.upperBound..<free.upperBound : nil
        case .growExFATVolumeData(_, let tail): tail.isEmpty ? nil : tail
        case .resizePartition(let change): change.blankSource
        case .relocatePartition(let change): change.destination
        default: nil
        }
    }
    fileprivate var discardedSource: Range<UInt64>? {
        switch partitionSource {
        case .discard(let extent): extent
        case .formatStandaloneVolume: copiedOutputRange
        case .relocatePartition(let change): change.original
        default: nil
        }
    }

    package init(range: Range<UInt64>, outputByteCount: UInt64? = nil, outputOffset: UInt64 = 0, replacements: [Replacement] = [],
                 partitionSource: PartitionSource? = nil, sourcePayloadIntegrity: PayloadIntegrity? = nil,
                 authoredAPFSVolume: APFSImageVolume? = nil) {
        self.range = range
        self.outputByteCount = outputByteCount ?? range.upperBound - range.lowerBound
        self.outputOffset = outputOffset
        self.replacements = replacements
        self.partitionSource = partitionSource
        self.sourcePayloadIntegrity = sourcePayloadIntegrity
        self.authoredAPFSVolume = authoredAPFSVolume
        blockMap = nil
    }

    package func retainingFixedVHDFooter(after guestBytes: UInt64) throws -> Self {
        guard range == 0..<guestBytes, outputByteCount == guestBytes, outputOffset == 0,
              fitsFixedVHDGuest(guestBytes), sourcePayloadIntegrity == nil, blockMap == nil,
              guestBytes <= UInt64(1 << 30) - UInt64(FixedVHDFooter.size) else { throw FileOperationFailure.invalidRequest }
        return .init(range: 0..<(guestBytes + UInt64(FixedVHDFooter.size)), replacements: replacements,
            partitionSource: partitionSource, authoredAPFSVolume: authoredAPFSVolume)
    }

    private var allowsReadOnlyDMGPartitionEdit: Bool {
        switch partitionSource {
        case .vacant, .discard, .blankAllocatedPartition: true
        case .relocatePartition(let change): change.table == .guid && change.sector == 512
        case .resizePartition(let change): change.table == .guid && change.sector == 512 && change.relocating == nil
        case nil: authoredAPFSVolume == nil && isGUIDNamePatch(allowingFourKiB: false)
        default: isReadOnlyDMGVolumeLabelEdit
        }
    }

    private var isReadOnlyDMGVolumeLabelEdit: Bool {
        switch partitionSource {
        case .renameFATVolume(_, sector: 512), .renameExFATVolume(_, sector: 512), .renameNTFSVolume,
             .renameExt4Volume, .renameHFSVolume, .renameAPFSVolume: true
        default: false
        }
    }

    package func checkingReadOnlyDMGPartitionEdit(_ payload: PayloadIntegrity, sourceBytes: UInt64) throws -> Self {
        guard blockMap == nil, sourcePayloadIntegrity == nil, allowsReadOnlyDMGPartitionEdit else {
            throw FileOperationFailure.invalidRequest
        }
        let copy = Self(range: range, outputByteCount: outputByteCount, outputOffset: outputOffset, replacements: replacements,
            partitionSource: partitionSource, sourcePayloadIntegrity: payload, authoredAPFSVolume: authoredAPFSVolume)
        try copy.validate(sourceByteCount: sourceBytes)
        return copy
    }

    func validateCompressedEdit(guestBytes: UInt64) throws {
        guard blockMap == nil, sourcePayloadIntegrity == nil, outputOffset == 0 else {
            throw FileOperationFailure.invalidRequest
        }
        if outputByteCount != guestBytes {
            if convertsLegacyMapToGUID(from: guestBytes) { try validate(sourceByteCount: guestBytes) }
            else { try validateGUIDCapacityChange(from: guestBytes, allowingFourKiB: false) }
            return
        }
        guard range == 0..<guestBytes else { throw FileOperationFailure.invalidRequest }
        if case .formatStandaloneVolume(_, discardingTrailer: .none) = partitionSource {
            try validate(sourceByteCount: guestBytes)
        } else if case .relocatePartition(let move) = partitionSource {
            try validateGUIDPartitionMove(move, allowingFourKiB: false)
        } else if case .resizePartition(let change) = partitionSource {
            guard change.table == .guid, change.relocating == nil else { throw FileOperationFailure.invalidRequest }
            try validateVirtualDiskPartitionResize(change, guestBytes: guestBytes, allowingFourKiB: false)
        } else if isReadOnlyDMGVolumeLabelEdit {
            try validate(sourceByteCount: guestBytes)
        } else if partitionSource != nil {
            try validateGUIDPartitionEntryEdit(allowingFourKiB: false)
        } else {
            guard authoredAPFSVolume == nil, isGUIDNamePatch(allowingFourKiB: false) || isGUIDToPrimaryMBRPatch else {
                throw FileOperationFailure.invalidRequest
            }
            try validate(sourceByteCount: guestBytes)
        }
    }

    package func appendingResizedFixedVHDFooter(_ footer: Data) throws -> Self {
        guard blockMap == nil, footer.count == FixedVHDFooter.size,
              outputByteCount <= UInt64(1 << 30) - UInt64(FixedVHDFooter.size) else { throw FileOperationFailure.invalidRequest }
        return .init(range: range, outputByteCount: outputByteCount + UInt64(footer.count), outputOffset: outputOffset,
              replacements: replacements + [.init(offset: outputByteCount, bytes: footer)], partitionSource: partitionSource,
              sourcePayloadIntegrity: sourcePayloadIntegrity, authoredAPFSVolume: authoredAPFSVolume)
    }

    package static func resizingPrimaryMBRMedia(byteCount: UInt64, to capacity: UInt64, retaining sector: Data) throws -> Self {
        let retained = min(byteCount, capacity)
        let tail: PartitionSource? = capacity < byteCount ? .trimPrimaryMBRTail(capacity..<byteCount) : nil
        let proof = Replacement(offset: 0, expecting: sector, bytes: sector)
        let copy = Self(range: 0..<retained, outputByteCount: capacity, replacements: [proof], partitionSource: tail)
        try copy.validatePrimaryMBRMediaChange(from: byteCount, to: capacity)
        return copy
    }

    package static func resizingAppleMapMedia(byteCount: UInt64, to capacity: UInt64, descriptor: Data,
        free: Range<UInt64>, freeSlot: Int, freeRecord: Data) throws -> Self {
        let patches = try appleMapCapacityPatches(byteCount: byteCount, to: capacity, descriptor: descriptor,
            free: free, freeSlot: freeSlot, freeRecord: freeRecord)
        return .init(range: 0..<min(byteCount, capacity), outputByteCount: capacity,
            replacements: patches, partitionSource: .resizeAppleMapMedia(free))
    }

    /// The only mutable fields are the driver descriptor's device count and
    /// the physical and data counts of the same explicit trailing free entry.
    private static func appleMapCapacityPatches(byteCount: UInt64, to capacity: UInt64, descriptor: Data,
        free: Range<UInt64>, freeSlot: Int, freeRecord: Data) throws -> [Replacement] {
        let sector: UInt64 = 512
        let minimum = UInt64(BlankDiskImageOptions.Size.minimumMiB) << 20
        func field(_ bytes: Data, at offset: Int) -> UInt32 {
            bytes.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
        }
        guard descriptor.startIndex == 0, freeRecord.startIndex == 0, descriptor.count == 512, freeRecord.count == 512,
              descriptor.prefix(4).elementsEqual([0x45, 0x52, 0x02, 0]),
              descriptor[8...].allSatisfy({ $0 == 0 }),
              freeRecord.prefix(4).elementsEqual([0x50, 0x4d, 0, 0]),
              freeRecord[48..<80] == Data("Apple_Free".utf8) + Data(count: 22),
              field(freeRecord, at: 80) == 0, field(freeRecord, at: 88) == 0x31,
              freeRecord[92...].allSatisfy({ $0 == 0 }), (1...128).contains(freeSlot),
              (UInt32(freeSlot)...128).contains(field(freeRecord, at: 4)),
              byteCount == UInt64(field(descriptor, at: 4)) * sector, byteCount <= 1 << 30, byteCount != capacity,
              (minimum...UInt64(1 << 30)).contains(capacity), capacity.isMultiple(of: 1 << 20),
              !free.isEmpty, free.lowerBound >= UInt64(freeSlot + 1) * sector,
              free.lowerBound == UInt64(field(freeRecord, at: 8)) * sector,
              free.upperBound == free.lowerBound + UInt64(field(freeRecord, at: 12)) * sector,
              field(freeRecord, at: 12) == field(freeRecord, at: 84), free.upperBound == byteCount,
              capacity > free.lowerBound else { throw FileOperationFailure.invalidRequest }
        func bytes(_ value: UInt64) -> Data { withUnsafeBytes(of: UInt32(value).bigEndian) { Data($0) } }
        var updatedDescriptor = descriptor
        updatedDescriptor.replaceSubrange(4..<8, with: bytes(capacity / sector))
        var updatedFree = freeRecord
        let count = bytes((capacity - free.lowerBound) / sector)
        updatedFree.replaceSubrange(12..<16, with: count)
        updatedFree.replaceSubrange(84..<88, with: count)
        return [.init(offset: 0, expecting: descriptor, bytes: updatedDescriptor),
                .init(offset: UInt64(freeSlot) * sector, expecting: freeRecord, bytes: updatedFree)]
    }

    private func validateAppleMapMediaChange(from original: UInt64, to capacity: UInt64,
                                             free: Range<UInt64>, patches: ArraySlice<Replacement>) throws {
        guard outputOffset == 0, authoredAPFSVolume == nil, sourcePayloadIntegrity == nil,
              range == 0..<min(original, capacity), patches.count == 2,
              let descriptor = patches.first?.expected, let freePatch = patches.last, let freeRecord = freePatch.expected,
              freePatch.offset.isMultiple(of: 512), let slot = Int(exactly: freePatch.offset / 512),
              try Self.appleMapCapacityPatches(byteCount: original, to: capacity, descriptor: descriptor,
                free: free, freeSlot: slot, freeRecord: freeRecord).elementsEqual(patches) else {
            throw FileOperationFailure.invalidRequest
        }
    }

    private func validatePrimaryMBRMediaChange(from byteCount: UInt64, to capacity: UInt64) throws {
        let retained = min(byteCount, capacity)
        let minimum = UInt64(BlankDiskImageOptions.Size.minimumMiB) << 20
        let tail: PartitionSource? = capacity < byteCount ? .trimPrimaryMBRTail(capacity..<byteCount) : nil
        guard byteCount != capacity, byteCount.isMultiple(of: 512), byteCount <= 1 << 30,
              capacity.isMultiple(of: 1 << 20), (minimum...UInt64(1 << 30)).contains(capacity),
              range == 0..<retained, partitionSource == tail,
              let proof = replacements.first, proof.offset == 0, proof.expected == proof.bytes,
              Self.preservesPrimaryRecords(in: proof.bytes, within: retained) else { throw FileOperationFailure.invalidRequest }
    }

    private static func preservesPrimaryRecords(in sector: Data, within retained: UInt64) -> Bool {
        guard sector.count == 512, sector.startIndex == 0, sector[..<440].allSatisfy({ $0 == 0 }),
              sector[444..<446].allSatisfy({ $0 == 0 }), sector[510..<512].elementsEqual([0x55, 0xaa])
        else { return false }
        let dataTypes: Set<UInt8> = [0x04, 0x06, 0x07, 0x0b, 0x0c, 0x0e, 0x83, 0xaf]
        let ranges: [Range<UInt64>]? = sector.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var result: [Range<UInt64>] = []
            for slot in stride(from: 446, to: 510, by: 16) where sector[slot..<(slot + 16)].contains(where: { $0 != 0 }) {
                guard sector[slot] == 0, dataTypes.contains(sector[slot + 4]) else { return nil }
                let start = UInt64(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: slot + 8, as: UInt32.self))) * 512
                let length = UInt64(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: slot + 12, as: UInt32.self))) * 512
                guard start >= 512, length > 0, start + length <= retained else { return nil }
                result.append(start..<(start + length))
            }
            return result.sorted { $0.lowerBound < $1.lowerBound }
        }
        guard let ranges, !ranges.isEmpty else { return false }
        return zip(ranges, ranges.dropFirst()).allSatisfy { $0.upperBound <= $1.lowerBound }
    }

    private func fitsFixedVHDGuest(_ capacity: UInt64) -> Bool {
        guard capacity.isMultiple(of: 512), !replacements.isEmpty,
              replacements.allSatisfy({ $0.offset < capacity && UInt64($0.bytes.count) <= capacity - $0.offset })
        else { return false }
        switch partitionSource {
        case nil: return authoredAPFSVolume == nil
        case .vacant(let extent), .blankAllocatedPartition(let extent), .discard(let extent):
            if editsAppleMapRecord {
                return fitsAppleMapPartitionEdit(in: extent, capacity: capacity)
            }
            return !extent.isEmpty && extent.lowerBound >= 1 << 20 && extent.lowerBound.isMultiple(of: 1 << 20)
                && extent.upperBound.isMultiple(of: 512) && extent.upperBound <= capacity
                && (authoredAPFSVolume?.extent == extent || authoredAPFSVolume == nil)
        case .relocatePartition(let change):
            return authoredAPFSVolume == nil && change.sector == 512 && change.fits(replacements, guestBytes: capacity)
        case .resizePartition(let change):
            return (try? validateVirtualDiskPartitionResize(change, guestBytes: capacity, allowingFourKiB: false)) != nil
        case .renameAPFSVolume(let extent):
            return extent.upperBound <= capacity
        default: return false
        }
    }

    private var editsAppleMapRecord: Bool {
        replacements.first?.expected?.prefix(4).elementsEqual([0x50, 0x4d, 0, 0]) == true
    }

    private func fitsAppleMapPartitionEdit(in extent: Range<UInt64>, capacity: UInt64) -> Bool {
        let sector: UInt64 = 512
        let signature: [UInt8] = [0x50, 0x4d, 0, 0]
        guard let map = replacements.first, let before = map.expected, map.offset.isMultiple(of: sector),
              (2...128).contains(map.offset / sector), before.startIndex == 0, before.count == Int(sector),
              map.bytes.startIndex == 0, map.bytes.count == Int(sector), before.prefix(4).elementsEqual(signature),
              !extent.isEmpty, extent.lowerBound.isMultiple(of: 4_096), extent.upperBound.isMultiple(of: 4_096),
              extent.upperBound <= capacity, authoredAPFSVolume == nil else { return false }
        func field(_ offset: Int) -> UInt64 {
            before.withUnsafeBytes { UInt64(UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self))) }
        }
        func type(_ name: String) -> Data { Data(name.utf8) + Data(count: 32 - name.utf8.count) }
        let count = field(4), start = field(8) * sector, length = field(12) * sector
        guard (map.offset / sector...128).contains(count), start >= (count + 1) * sector,
              extent == start..<(start + length), field(80) == 0, field(84) == field(12),
              before[92...].allSatisfy({ $0 == 0 }) else { return false }
        let hfs = [type("Apple_HFS"), type("Apple_HFSX")]
        let free = type("Apple_Free")
        let oldType = Data(before[48..<80]), newType = Data(map.bytes[48..<80])
        var expected = before
        switch partitionSource {
        case .vacant:
            guard oldType == free, hfs.contains(newType), field(88) == 0x31 else { return false }
            expected.replaceSubrange(16..<48, with: map.bytes[16..<48])
            expected.replaceSubrange(88..<92, with: [0, 0, 0, 0x37])
        case .discard:
            guard hfs.contains(oldType), [UInt64(0x33), 0x37].contains(field(88)) else { return false }
            if newType == free {
                guard replacements.count == 1 else { return false }
                expected.replaceSubrange(16..<48, with: type("Extra"))
                expected.replaceSubrange(88..<92, with: [0, 0, 0, 0x31])
            } else if !hfs.contains(newType) { return false }
        default: return false
        }
        expected.replaceSubrange(48..<80, with: newType)
        return expected == map.bytes && replacements.dropFirst().allSatisfy {
            $0.offset >= extent.lowerBound && $0.offset < extent.upperBound && UInt64($0.bytes.count) <= extent.upperBound - $0.offset
        }
    }

    package init(virtualBytes: UInt64, blockBytes: UInt64, backingOffsets: [UInt64?]) {
        self.init(mappedOutputBytes: virtualBytes,
            mapping: .init(kind: .vhdx, guestBytes: virtualBytes, blockBytes: blockBytes, offsets: backingOffsets))
    }

    package init(qcow2VirtualBytes: UInt64, clusterBytes: UInt64, guestOffsets: [UInt64?]) {
        self.init(mappedOutputBytes: qcow2VirtualBytes,
            mapping: .init(kind: .qcow2, guestBytes: qcow2VirtualBytes, blockBytes: clusterBytes, offsets: guestOffsets))
    }

    private init(mappedOutputBytes: UInt64, mapping: BlockMap, replacements: [Replacement] = [],
                 partitionSource: PartitionSource? = nil, authoredAPFSVolume: APFSImageVolume? = nil,
                 guestRange: Range<UInt64>? = nil, outputOffset: UInt64 = 0) {
        range = guestRange ?? 0..<min(mappedOutputBytes, mapping.guestBytes)
        outputByteCount = mappedOutputBytes
        self.outputOffset = outputOffset
        self.replacements = replacements
        self.partitionSource = partitionSource
        sourcePayloadIntegrity = nil
        self.authoredAPFSVolume = authoredAPFSVolume
        blockMap = mapping
    }

    package func applyingMappedPartitionNameChange(_ change: Self) throws -> Self {
        guard let blockMap, replacements.isEmpty, partitionSource == nil, change.blockMap == nil,
              change.range == range, change.outputOffset == 0, change.outputByteCount == outputByteCount,
              change.partitionSource == nil, change.sourcePayloadIntegrity == nil, change.authoredAPFSVolume == nil,
              change.isGUIDNamePatch(allowingFourKiB: blockMap.kind == .vhdx) || change.isAppleMapNamePatch else {
            throw FileOperationFailure.invalidRequest
        }
        return .init(mappedOutputBytes: outputByteCount, mapping: blockMap, replacements: change.replacements)
    }

    package func applyingMappedVolumeCopy(_ copy: Self) throws -> Self {
        guard let blockMap, range == 0..<blockMap.guestBytes, outputByteCount == blockMap.guestBytes,
              replacements.isEmpty, partitionSource == nil else { throw FileOperationFailure.invalidRequest }
        try copy.validateStandaloneCopy(guestBytes: blockMap.guestBytes)
        return .init(mappedOutputBytes: copy.outputByteCount, mapping: blockMap, replacements: copy.replacements,
            partitionSource: copy.partitionSource, guestRange: copy.range)
    }

    func validateStandaloneCopy(guestBytes: UInt64) throws {
        guard blockMap == nil, authoredAPFSVolume == nil, sourcePayloadIntegrity == nil, outputOffset == 0,
              range.lowerBound >= 512, range.lowerBound.isMultiple(of: 512), range.upperBound.isMultiple(of: 512),
              range.upperBound - range.lowerBound == outputByteCount else { throw FileOperationFailure.invalidRequest }
        switch partitionSource {
        case nil where replacements.isEmpty, .rebasedVolume, .rebasedNTFS: break
        default: throw FileOperationFailure.invalidRequest
        }
        try validate(sourceByteCount: guestBytes)
    }

    private func isGUIDNamePatch(allowingFourKiB: Bool) -> Bool {
        guard let metadata = checkedGUIDMetadata(replacements, allowingFourKiB: allowingFourKiB) else { return false }
        var changedEntry: Int?
        for (offset, pair) in zip(metadata.before, metadata.after).enumerated() where pair.0 != pair.1 {
            let entry = offset / 128
            guard offset % 128 >= 56, changedEntry == nil || changedEntry == entry else { return false }
            changedEntry = entry
        }
        return changedEntry != nil
    }

    package static func appleMapPartitionName(in record: Data) -> String? {
        guard record.startIndex == 0, record.count == 512 else { return nil }
        let field = record[16..<48]
        guard let terminator = field.firstIndex(of: 0), field[terminator...].allSatisfy({ $0 == 0 }),
              field[..<terminator].allSatisfy({ (0x20...0x7e).contains($0) }) else { return nil }
        return String(decoding: field[..<terminator], as: UTF8.self)
    }

    package static func appleMapPartitionNameField(_ name: String) -> Data? {
        let bytes = Data(name.utf8)
        guard (1...31).contains(bytes.count), bytes.allSatisfy({ (0x20...0x7e).contains($0) }),
              bytes.first != 0x20, bytes.last != 0x20 else { return nil }
        return bytes + Data(count: 32 - bytes.count)
    }

    private var isAppleMapNamePatch: Bool {
        guard range == 0..<outputByteCount, replacements.count == 1, let patch = replacements.first,
              (1_024...65_536).contains(patch.offset), patch.offset.isMultiple(of: 512),
              let old = patch.expected, let oldName = Self.appleMapPartitionName(in: old),
              let newName = Self.appleMapPartitionName(in: patch.bytes),
              Self.appleMapPartitionNameField(newName) != nil, oldName != newName,
              old.prefix(4).elementsEqual([0x50, 0x4d, 0, 0]),
              ["Apple_HFS", "Apple_HFSX"].contains(where: { spelling in
                  let type = Data(spelling.utf8)
                  return old[48..<80] == type + Data(count: 32 - type.count)
              }) else { return false }
        return old[..<16] == patch.bytes[..<16] && old[48...] == patch.bytes[48...]
    }

    package func applyingMappedPartitionEdit(_ change: Self) throws -> Self {
        guard let blockMap, replacements.isEmpty, partitionSource == nil,
              change.blockMap == nil, change.range == range, change.outputOffset == 0,
              change.outputByteCount == outputByteCount, change.sourcePayloadIntegrity == nil
        else { throw FileOperationFailure.invalidRequest }
        try change.validateMappedPartitionEdit(for: blockMap.kind)
        return .init(mappedOutputBytes: outputByteCount, mapping: blockMap, replacements: change.replacements,
            partitionSource: change.partitionSource, authoredAPFSVolume: change.authoredAPFSVolume)
    }

    package func formattingMappedStandaloneVolume(_ change: Self) throws -> Self {
        guard let blockMap, replacements.isEmpty, partitionSource == nil,
              change.blockMap == nil, change.range == range, change.outputOffset == 0,
              change.outputByteCount == outputByteCount,
              change.partitionSource == .formatStandaloneVolume(range, discardingTrailer: .none)
        else { throw FileOperationFailure.invalidRequest }
        try change.validate(sourceByteCount: blockMap.guestBytes)
        return .init(mappedOutputBytes: outputByteCount, mapping: blockMap, replacements: change.replacements,
            partitionSource: change.partitionSource, authoredAPFSVolume: change.authoredAPFSVolume)
    }

    /// Reuse the checked source geometry and the established writer's
    /// contiguous output mapping. Every guest byte is newly formatted.
    package func formattingMappedStandaloneVolume(_ change: Self, in wrapper: Self, as format: OutputFormat) throws -> Self {
        let guest = try formattingMappedStandaloneVolume(change)
        guard let blockMap = guest.blockMap, wrapper.range == guest.range, wrapper.blockMap == nil,
              wrapper.partitionSource == nil, wrapper.authoredAPFSVolume == nil else { throw FileOperationFailure.invalidRequest }
        try wrapper.validate(sourceByteCount: blockMap.guestBytes, outputFormat: format)
        let translated = guest.replacements.map { patch in
            Replacement(offset: wrapper.outputOffset + patch.offset, bytes: patch.bytes)
        }
        let volume = guest.authoredAPFSVolume.map {
            APFSImageVolume(extent: wrapper.copiedOutputRange, label: $0.label, caseSensitive: $0.caseSensitive,
                allocation: $0.allocation)
        }
        let output = Self(mappedOutputBytes: wrapper.outputByteCount, mapping: blockMap,
            replacements: wrapper.replacements + translated, partitionSource: guest.partitionSource,
            authoredAPFSVolume: volume, guestRange: guest.range, outputOffset: wrapper.outputOffset)
        try output.validateWrappedStandaloneVolume(for: blockMap, outputFormat: format)
        return output
    }

    private func validateWrappedStandaloneVolume(for map: BlockMap, outputFormat: OutputFormat) throws {
        guard (map.kind == .vhdx && outputFormat == .fixedVHDX) || (map.kind == .qcow2 && outputFormat == .qcow2),
              range == 0..<map.guestBytes, partitionSource == .formatStandaloneVolume(range, discardingTrailer: .none),
              outputOffset > 0, outputOffset <= outputByteCount, map.guestBytes <= outputByteCount - outputOffset,
              authoredAPFSVolume.map({ $0.extent == copiedOutputRange && $0.fits(in: outputByteCount) }) ?? true
        else { throw FileOperationFailure.invalidRequest }
        let prefix = replacements.prefix { $0.offset < outputOffset }
        let wrapper = Self(range: range, outputByteCount: outputByteCount, outputOffset: outputOffset, replacements: Array(prefix))
        try wrapper.validate(sourceByteCount: map.guestBytes, outputFormat: outputFormat)
        let patches = try replacements.dropFirst(prefix.count).map { patch in
            guard patch.offset >= outputOffset, patch.expected == nil else { throw FileOperationFailure.invalidRequest }
            return Replacement(offset: patch.offset - outputOffset, bytes: patch.bytes)
        }
        let volume = authoredAPFSVolume.map {
            APFSImageVolume(extent: range, label: $0.label, caseSensitive: $0.caseSensitive, allocation: $0.allocation)
        }
        let guest = Self(range: range, replacements: patches, partitionSource: partitionSource, authoredAPFSVolume: volume)
        try guest.validate(sourceByteCount: map.guestBytes)
    }

    package func applyingMappedGUIDToPrimaryMBR(_ change: Self) throws -> Self {
        guard let blockMap, replacements.isEmpty, partitionSource == nil, change.blockMap == nil,
              change.range == range, change.outputByteCount == outputByteCount, change.isGUIDToPrimaryMBRPatch
        else { throw FileOperationFailure.invalidRequest }
        return .init(mappedOutputBytes: outputByteCount, mapping: blockMap, replacements: change.replacements)
    }

    private var isGUIDToPrimaryMBRPatch: Bool {
        let frontBytes = Self.standardGUIDFirstUsableByte, backupBytes = Self.standardGUIDBackupBytes
        guard range == 0..<outputByteCount, outputOffset == 0, outputByteCount > frontBytes + backupBytes,
              partitionSource == nil, sourcePayloadIntegrity == nil, authoredAPFSVolume == nil,
              replacements.count == 2, let primary = replacements.first, let secondary = replacements.last,
              primary.offset == 0, secondary.offset == outputByteCount - backupBytes,
              let front = primary.expected, let backup = secondary.expected,
              front.startIndex == 0, backup.startIndex == 0, primary.bytes.startIndex == 0,
              UInt64(front.count) == frontBytes, UInt64(backup.count) == backupBytes, primary.bytes.count == front.count,
              front[512..<520].elementsEqual("EFI PART".utf8), backup.suffix(512).prefix(8).elementsEqual("EFI PART".utf8),
              front[1_024...] == backup.prefix(16_384), front[(1_024 + 4 * 128)...].allSatisfy({ $0 == 0 })
        else { return false }
        var partitions: [(slot: Int, bytes: Range<UInt64>, type: UInt8)] = []
        for slot in 0..<4 {
            let entry = 1_024 + slot * 128
            guard !front[entry..<(entry + 128)].allSatisfy({ $0 == 0 }) else { continue }
            let (first, last, attributes): (UInt64, UInt64, UInt64) = front.withUnsafeBytes { bytes in
                (UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: entry + 32, as: UInt64.self)),
                 UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: entry + 40, as: UInt64.self)),
                 UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: entry + 48, as: UInt64.self)))
            }
            guard first <= last, last < (outputByteCount - backupBytes) / 512, attributes == 0 else { return false }
            partitions.append((slot + 1, (first * 512)..<((last + 1) * 512), primary.bytes[450 + slot * 16]))
        }
        return (try? Self.replacingGUIDWithPrimaryMBR(front: front, backup: backup, size: outputByteCount,
            partitions: partitions).replacements) == replacements
    }

    private func validateMappedPartitionEdit(for kind: BlockMap.Kind) throws {
        guard sourcePayloadIntegrity == nil else { throw FileOperationFailure.invalidRequest }
        if case .renameExFATVolume(let extent, let sector) = partitionSource {
            guard sector == 512 || kind == .vhdx && sector == 4_096,
                  isExFATLabelEdit(in: extent, sector: sector) else { throw FileOperationFailure.invalidRequest }
        } else if case .renameFATVolume(let extent, let sector) = partitionSource {
            guard sector == 512 || kind == .vhdx && sector == 4_096,
                  isFATLabelEdit(in: extent, sector: sector) else { throw FileOperationFailure.invalidRequest }
        } else if case .renameNTFSVolume(let extent) = partitionSource {
            guard isNTFSLabelEdit(in: extent) else { throw FileOperationFailure.invalidRequest }
        } else if case .renameAPFSVolume(let extent) = partitionSource {
            guard isAPFSLabelEdit(in: extent) else { throw FileOperationFailure.invalidRequest }
        } else if case .rebuildAPFSHeader(let extent) = partitionSource {
            guard extent.lowerBound > 0, isAPFSHeaderRebuild(in: extent) else { throw FileOperationFailure.invalidRequest }
        } else if case .rebuildExt4Superblock(let extent, let group) = partitionSource {
            guard extent.lowerBound > 0, isExt4SuperblockRebuild(in: extent, group: group)
            else { throw FileOperationFailure.invalidRequest }
        } else if case .resizePartition(let change) = partitionSource {
            guard range == 0..<outputByteCount, outputOffset == 0 else { throw FileOperationFailure.invalidRequest }
            try validateVirtualDiskPartitionResize(change, guestBytes: outputByteCount, allowingFourKiB: kind == .vhdx)
        } else if case .relocatePartition(let move) = partitionSource, case .appleMap = move.table {
            guard range == 0..<outputByteCount, outputOffset == 0, authoredAPFSVolume == nil,
                  move.fits(replacements, guestBytes: outputByteCount) else { throw FileOperationFailure.invalidRequest }
            try Self(range: range, replacements: replacements, partitionSource: partitionSource)
                .validate(sourceByteCount: outputByteCount)
        } else if editsAppleMapRecord {
            let extent: Range<UInt64>
            switch partitionSource {
            case .vacant(let span), .discard(let span): extent = span
            default: throw FileOperationFailure.invalidRequest
            }
            guard range == 0..<outputByteCount, outputOffset == 0, outputByteCount.isMultiple(of: 512),
                  fitsAppleMapPartitionEdit(in: extent, capacity: outputByteCount) else {
                throw FileOperationFailure.invalidRequest
            }
            try Self(range: range, replacements: replacements, partitionSource: partitionSource)
                .validate(sourceByteCount: outputByteCount)
        } else if replacements.first?.offset == 0 {
            try validatePrimaryMBRPartitionEdit()
        } else {
            try validateMappedGUIDPartitionEdit(for: kind)
        }
    }

    private func isFATLabelEdit(in extent: Range<UInt64>, sector: UInt64) -> Bool {
        let fat32 = replacements.count == 3
        guard sector == 512 || fat32 && sector == 4_096, replacements.count == 2 || fat32,
              range == 0..<outputByteCount, outputByteCount <= 1 << 30, outputOffset == 0,
              authoredAPFSVolume == nil,
              extent.lowerBound >= sector, extent.upperBound <= outputByteCount,
              extent.lowerBound.isMultiple(of: sector), extent.upperBound.isMultiple(of: sector),
              let main = replacements.first, let root = replacements.last, let before = main.expected, let oldEntry = root.expected,
              main.offset == extent.lowerBound, before.count == Int(sector), main.bytes.count == before.count,
              before.startIndex == 0, main.bytes.startIndex == 0, oldEntry.startIndex == 0, root.bytes.startIndex == 0,
              oldEntry.count == 32, root.bytes.count == 32, oldEntry[11] == 0x08,
              root.offset.isMultiple(of: 32), root.offset <= extent.upperBound, extent.upperBound - root.offset >= 32
        else { return false }
        func field<T: FixedWidthInteger>(_ offset: Int, _: T.Type) -> UInt64 {
            before.withUnsafeBytes { UInt64(T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self))) }
        }
        let nameOffset = fat32 ? 71 : 43
        let name = nameOffset..<(nameOffset + 11)
        let newName = main.bytes[name], oldName = before[name]
        let format: BlankDiskImageOptions.PartitionFormat = fat32 ? .fat32 : .fat16
        let label = String(decoding: newName, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        guard before[nameOffset - 5] == 0x29, before[16] == 2, field(11, UInt16.self) == sector,
              field(28, UInt32.self) == extent.lowerBound / sector,
              format.volumeName(label) == label, label != "NO NAME", (1...11).contains(label.utf8.count),
              newName.elementsEqual(Array(label.utf8) + Array(repeating: UInt8(32), count: 11 - label.utf8.count)),
              oldName.elementsEqual(oldEntry.prefix(11)), newName.elementsEqual(root.bytes.prefix(11)), newName != oldName,
              before.prefix(name.lowerBound) == main.bytes.prefix(name.lowerBound),
              before.suffix(from: name.upperBound) == main.bytes.suffix(from: name.upperBound),
              oldEntry.suffix(from: 11) == root.bytes.suffix(from: 11) else { return false }
        let reserved = field(14, UInt16.self)
        let table = fat32 ? field(36, UInt32.self) : field(22, UInt16.self)
        let afterTables = extent.lowerBound + (reserved + 2 * table) * sector
        guard reserved > 0, table > 0, afterTables <= root.offset else { return false }
        if fat32 {
            let backup = field(50, UInt16.self)
            return backup > 0 && backup < reserved && field(17, UInt16.self) == 0 && field(22, UInt16.self) == 0
                && replacements[1].offset == extent.lowerBound + backup * sector
                && replacements[1].expected == before && replacements[1].bytes == main.bytes
        }
        let fixedRootBytes = field(17, UInt16.self) * 32
        return root.offset - afterTables + 32 <= fixedRootBytes && fixedRootBytes <= extent.upperBound - afterTables
    }

    private func isExFATLabelEdit(in extent: Range<UInt64>, sector: UInt64) -> Bool {
        guard [512, 4_096].contains(sector), range == 0..<outputByteCount, outputOffset == 0,
              authoredAPFSVolume == nil,
              extent.lowerBound >= sector, extent.upperBound <= outputByteCount,
              extent.lowerBound.isMultiple(of: sector), extent.upperBound.isMultiple(of: sector),
              extent.upperBound - extent.lowerBound >= 24 * sector + 32,
              replacements.count == 1, let patch = replacements.first, let previous = patch.expected,
              patch.offset.isMultiple(of: 32), patch.offset >= extent.lowerBound + 24 * sector,
              patch.offset <= extent.upperBound - 32, patch.bytes != previous
        else { return false }
        func isLabelEntry(_ entry: Data) -> Bool {
            guard entry.startIndex == 0, entry.count == 32, entry[0] == 0x83, entry[1] <= 11 else { return false }
            let nameEnd = 2 + Int(entry[1]) * 2
            return entry[nameEnd...].allSatisfy { $0 == 0 }
        }
        return isLabelEntry(previous) && isLabelEntry(patch.bytes)
    }

    private func isNTFSLabelEdit(in extent: Range<UInt64>) -> Bool {
        guard range == 0..<outputByteCount, outputOffset == 0,
              authoredAPFSVolume == nil,
              extent.lowerBound >= 512, extent.upperBound <= outputByteCount,
              extent.lowerBound.isMultiple(of: 512), extent.upperBound.isMultiple(of: 512),
              replacements.count == 2, let first = replacements.first, let last = replacements.last,
              let before = first.expected, last.expected == before, first.bytes == last.bytes, first.bytes != before,
              [512, 1_024, 2_048, 4_096].contains(before.count), before.count == first.bytes.count,
              first.offset >= extent.lowerBound + 512, first.offset.isMultiple(of: 512), last.offset.isMultiple(of: 512),
              first.offset < last.offset, UInt64(before.count) <= last.offset - first.offset,
              last.offset < extent.upperBound, UInt64(before.count) + 512 <= extent.upperBound - last.offset
        else { return false }
        // Both patches address the $Volume FILE record. The checked NTFS reader
        // binds their positions to $MFT/$MFTMirr and re-parses both labels.
        func isVolumeRecord(_ bytes: Data) -> Bool {
            bytes.prefix(4).elementsEqual("FILE".utf8)
                && bytes.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 44, as: UInt32.self)) } == 3
        }
        return isVolumeRecord(before) && isVolumeRecord(first.bytes)
    }

    private func isAPFSLabelEdit(in extent: Range<UInt64>, checkedDMG: Bool = false) -> Bool {
        let block: UInt64 = 4_096
        guard range == 0..<outputByteCount, outputOffset == 0,
              authoredAPFSVolume == nil, sourcePayloadIntegrity == nil || checkedDMG,
              extent.lowerBound >= block, extent.upperBound <= outputByteCount,
              extent.lowerBound.isMultiple(of: block), extent.upperBound.isMultiple(of: block),
              extent.upperBound - extent.lowerBound >= 64 << 20,
              replacements.count == 1, let patch = replacements.first, let before = patch.expected,
              patch.offset.isMultiple(of: block), extent.contains(patch.offset),
              extent.upperBound - patch.offset >= block,
              before.startIndex == 0, patch.bytes.startIndex == 0,
              before.count == Int(block), patch.bytes.count == Int(block),
              before[32..<36].elementsEqual("APSB".utf8) else { return false }
        let after = patch.bytes
        let label = after[704..<960]
        guard let end = label.firstIndex(of: 0), label[end...].allSatisfy({ $0 == 0 }),
              let name = String(bytes: label[..<end], encoding: .utf8),
              BlankDiskImageOptions.normalizedVolumeLabel(name, for: .volumeAPFS) == name else { return false }
        return before[704..<960] != label && before[8..<256] == after[8..<256]
            && before[264..<320] == after[264..<320] && before[960...] == after[960...]
            && before[320..<656] == after[368..<704]
    }

    private func isExt4LabelEdit(in extent: Range<UInt64>) -> Bool {
        let block: UInt64 = 4_096, superblock = 1_024
        let size = extent.upperBound - extent.lowerBound
        let label = 0x78..<0x88, checksum = 0x3fc..<0x400
        guard range == 0..<outputByteCount, outputOffset == 0, authoredAPFSVolume == nil,
              extent.lowerBound >= block, extent.lowerBound.isMultiple(of: block), extent.upperBound <= outputByteCount,
              size.isMultiple(of: block), (16 << 20...1 << 30).contains(size) else { return false }
        let groups = Ext4ImageVolume.sparseSuperblockGroups.filter { UInt64($0) * Ext4ImageVolume.groupBytes < size }
        let offsets = groups.compactMap { Ext4ImageVolume.superblockOffset(in: $0) }.map { extent.lowerBound + $0 }
        guard replacements.map(\.offset) == offsets, let primary = replacements.first, let before = primary.expected,
              before.startIndex == 0, before.count == superblock, primary.bytes.startIndex == 0, primary.bytes.count == superblock
        else { return false }
        let originalLabel = before[label], newLabel = primary.bytes[label]
        let nameBytes = newLabel.prefix { $0 != 0 }
        let name = String(decoding: nameBytes, as: UTF8.self)
        guard newLabel != originalLabel, Ext4ImageVolume.label(name) == name,
              newLabel.dropFirst(nameBytes.count).allSatisfy({ $0 == 0 }) else { return false }

        func wire<T: FixedWidthInteger>(_ field: Int, _ value: T, in bytes: Data) -> Bool {
            bytes.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: field, as: T.self)) == value }
        }
        func hasChecksum(_ bytes: Data) -> Bool {
            wire(checksum.lowerBound, Ext4Checksum.compute(bytes.prefix(checksum.lowerBound)), in: bytes)
        }
        guard wire(0x04, UInt32(size / block), in: before), wire(0x14, UInt32(0), in: before),
              wire(0x18, UInt32(2), in: before), wire(0x20, UInt32(32_768), in: before),
              wire(0x38, UInt16(0xef53), in: before), wire(0x3a, UInt16(1), in: before),
              wire(0x4c, UInt32(1), in: before), wire(0x150, UInt32(0), in: before), before[0x175] == 1,
              before[0x5c..<0x68].elementsEqual([0, 0, 0, 0, 0x42, 0, 0, 0, 0x41, 0x04, 0, 0]) else { return false }
        return zip(groups, replacements).allSatisfy { group, patch in
            guard let old = patch.expected, old.startIndex == 0, old.count == superblock,
                  patch.bytes.startIndex == 0, patch.bytes.count == superblock else { return false }
            let new = patch.bytes
            return wire(0x5a, UInt16(group), in: old) && old[..<0x5a] == before[..<0x5a]
                && old[0x5c..<checksum.lowerBound] == before[0x5c..<checksum.lowerBound]
                && new[label] == newLabel && old[..<label.lowerBound] == new[..<label.lowerBound]
                && old[label.upperBound..<checksum.lowerBound] == new[label.upperBound..<checksum.lowerBound]
                && hasChecksum(old) && hasChecksum(new)
        }
    }

    private func isAPFSHeaderRebuild(in extent: Range<UInt64>) -> Bool {
        let block: UInt64 = 4_096
        guard range == 0..<outputByteCount, outputOffset == 0,
              authoredAPFSVolume == nil, sourcePayloadIntegrity == nil,
              extent.upperBound <= outputByteCount, (1 << 20...1 << 30).contains(extent.count),
              extent.lowerBound.isMultiple(of: block), extent.upperBound.isMultiple(of: block),
              replacements.count == 1, let patch = replacements.first, patch.offset == extent.lowerBound,
              patch.expected == Data(count: Int(block)), patch.bytes.count == Int(block), patch.bytes.startIndex == 0,
              patch.bytes[32..<36].elementsEqual("NXSB".utf8),
              patch.bytes[128..<152].allSatisfy({ $0 == 0 }) else { return false }
        return patch.bytes.withUnsafeBytes { bytes in
            UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 36, as: UInt32.self)) == UInt32(block)
                && UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: 40, as: UInt64.self)) == UInt64(extent.count) / block
        }
    }

    private func isExt4SuperblockRebuild(in extent: Range<UInt64>, group: Int) -> Bool {
        let block: UInt64 = 4_096, superblock: UInt64 = 1_024
        let size = extent.upperBound - extent.lowerBound
        guard range == 0..<outputByteCount, outputOffset == 0, authoredAPFSVolume == nil, sourcePayloadIntegrity == nil,
              extent.upperBound <= outputByteCount, size > Ext4ImageVolume.groupBytes, size <= 1 << 30,
              size.isMultiple(of: block), extent.lowerBound.isMultiple(of: block),
              let relative = Ext4ImageVolume.superblockOffset(in: group), relative <= size - superblock,
              replacements.count == 1, let patch = replacements.first, patch.offset == extent.lowerBound + relative,
              patch.expected == Data(count: Int(superblock)), patch.bytes.count == Int(superblock), patch.bytes.startIndex == 0,
              patch.bytes[0x38..<0x3a].elementsEqual([0x53, 0xef]) else { return false }
        let checksum = Ext4Checksum.compute(patch.bytes.prefix(0x3fc))
        return patch.bytes.withUnsafeBytes { bytes in
            UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 0x04, as: UInt32.self)) == UInt32(size / block)
                && UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 0x150, as: UInt32.self)) == 0
                && UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 0x18, as: UInt32.self)) == 2
                && UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: 0x5a, as: UInt16.self)) == UInt16(group)
                && UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 0x3fc, as: UInt32.self)) == checksum
        }
    }

    private func validateVirtualDiskPartitionResize(_ change: PartitionVolumeResize, guestBytes: UInt64,
                                                    allowingFourKiB: Bool) throws {
        guard authoredAPFSVolume == nil, sourcePayloadIntegrity == nil,
              change.sector == 512 || allowingFourKiB else { throw FileOperationFailure.invalidRequest }
        // Check the same volume patch shapes as a detached raw image. The
        // extra container check below also binds the one changed map slot.
        let guest = Self(range: 0..<guestBytes, replacements: replacements, partitionSource: .resizePartition(change))
        try guest.validate(sourceByteCount: guestBytes)
        switch change.table {
        case .primaryMBR:
            guard let first = replacements.first, first.offset == 0, let sector = first.expected,
                  sector.count == 512, sector.startIndex == 0, sector[510..<512].elementsEqual([0x55, 0xaa])
            else { throw FileOperationFailure.invalidRequest }
            let matchingSlots = (1...4).filter { slot in
                (try? Self.resizePrimaryMBRPartition(change.original, endingAt: change.end, slot: slot, in: sector).bytes) == first.bytes
            }
            guard matchingSlots.count == 1 else { throw FileOperationFailure.invalidRequest }
        case .guid:
            let volume = change.original.lowerBound..<change.end
            guard let metadata = guest.checkedGUIDMetadata(replacements.filter { !volume.contains($0.offset) },
                      allowingFourKiB: allowingFourKiB),
                  metadata.sector == change.sector, change.original.upperBound <= guestBytes - 16_384 - metadata.sector
            else { throw FileOperationFailure.invalidRequest }
            let oldBounds = guidEntryBounds(of: change.original, sector: metadata.sector)
            let newBounds = guidEntryBounds(of: volume, sector: metadata.sector)
            let slots = stride(from: 0, to: metadata.before.count, by: 128).filter {
                metadata.before[($0 + 32)..<($0 + 48)] == oldBounds
            }
            guard slots.count == 1, let slot = slots.first,
                  metadata.before[slot..<(slot + 16)].contains(where: { $0 != 0 }),
                  metadata.before[(slot + 16)..<(slot + 32)].contains(where: { $0 != 0 }),
                  metadata.before[(slot + 48)..<(slot + 56)].allSatisfy({ $0 == 0 })
            else { throw FileOperationFailure.invalidRequest }
            var expected = metadata.before
            expected.replaceSubrange((slot + 32)..<(slot + 48), with: newBounds)
            guard expected == metadata.after else { throw FileOperationFailure.invalidRequest }
        }
    }

    package func validatePrimaryMBRPartitionEdit() throws {
        if case .relocatePartition(let move) = partitionSource {
            guard case .primaryMBR = move.table, authoredAPFSVolume == nil, sourcePayloadIntegrity == nil,
                  range == 0..<outputByteCount, outputOffset == 0, move.fits(replacements, guestBytes: outputByteCount)
            else { throw FileOperationFailure.invalidRequest }
            return
        }
        if case .resizePartition(let change) = partitionSource {
            guard change.table == .primaryMBR, range == 0..<outputByteCount, outputOffset == 0
            else { throw FileOperationFailure.invalidRequest }
            try validateVirtualDiskPartitionResize(change, guestBytes: outputByteCount, allowingFourKiB: false)
            return
        }
        let extent: Range<UInt64>, adding: Bool
        switch partitionSource {
        case .vacant(let region):
            extent = region
            adding = true
        case .discard(let region), .blankAllocatedPartition(let region):
            extent = region
            adding = false
        default: throw FileOperationFailure.invalidRequest
        }
        guard authoredAPFSVolume == nil, sourcePayloadIntegrity == nil, range == 0..<outputByteCount, outputOffset == 0,
              !extent.isEmpty, extent.lowerBound >= 1 << 20, extent.lowerBound.isMultiple(of: 1 << 20),
              extent.upperBound.isMultiple(of: 512), extent.upperBound <= outputByteCount,
              let sector = replacements.first, sector.offset == 0, let before = sector.expected, before.count == 512,
              before.startIndex == 0, sector.bytes.count == 512, sector.bytes.startIndex == 0,
              before[510..<512].elementsEqual([0x55, 0xaa])
        else { throw FileOperationFailure.invalidRequest }
        let after = sector.bytes
        let dataTypes: Set<UInt8> = [0x04, 0x06, 0x07, 0x0b, 0x0c, 0x0e, 0x83, 0xaf]
        func matchesExtent(_ sector: Data, at slot: Int) -> Bool {
            guard sector[slot] == 0, dataTypes.contains(sector[slot + 4]) else { return false }
            return sector.withUnsafeBytes { bytes in
                let start = UInt64(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: slot + 8, as: UInt32.self))) * 512
                let count = UInt64(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: slot + 12, as: UInt32.self))) * 512
                return start == extent.lowerBound && count == extent.upperBound - extent.lowerBound
            }
        }
        let slots = stride(from: 446, to: 510, by: 16).filter { matchesExtent(adding ? after : before, at: $0) }
        guard slots.count == 1, let slot = slots.first else { throw FileOperationFailure.invalidRequest }
        let record = slot..<(slot + 16)
        let volumePatches = replacements.dropFirst()
        guard zip(before, after).enumerated().allSatisfy({ record.contains($0.offset) || $0.element.0 == $0.element.1 }),
              volumePatches.allSatisfy({ extent.contains($0.offset) && UInt64($0.bytes.count) <= extent.upperBound - $0.offset })
        else { throw FileOperationFailure.invalidRequest }
        if adding {
            guard before[record].allSatisfy({ $0 == 0 }), !volumePatches.isEmpty else { throw FileOperationFailure.invalidRequest }
        } else if after[record].allSatisfy({ $0 == 0 }) {
            guard volumePatches.isEmpty else { throw FileOperationFailure.invalidRequest }
        } else {
            guard matchesExtent(after, at: slot), !volumePatches.isEmpty,
                  record.allSatisfy({ $0 == slot + 4 || before[$0] == after[$0] }) else { throw FileOperationFailure.invalidRequest }
        }
        try Self(range: range, replacements: replacements, partitionSource: partitionSource).validate(sourceByteCount: outputByteCount)
    }

    package func applyingMappedCapacityChange(_ change: Self) throws -> Self {
        guard let blockMap, blockMap.guestBytes == outputByteCount, replacements.isEmpty, partitionSource == nil,
              change.blockMap == nil, change.outputOffset == 0,
              change.range == 0..<min(change.outputByteCount, blockMap.guestBytes),
              change.outputByteCount != blockMap.guestBytes, change.sourcePayloadIntegrity == nil, change.authoredAPFSVolume == nil
        else { throw FileOperationFailure.invalidRequest }
        let result = Self(mappedOutputBytes: change.outputByteCount, mapping: blockMap, replacements: change.replacements,
            partitionSource: change.partitionSource)
        try result.validateMappedCapacityChange(from: blockMap)
        return result
    }

    private func validateMappedCapacityChange(from mapping: BlockMap) throws {
        let oldSize = mapping.guestBytes, newSize = outputByteCount
        if convertsLegacyMapToGUID(from: oldSize) { return }
        if case .resizeAppleMapMedia(let free) = partitionSource {
            try validateAppleMapMediaChange(from: oldSize, to: newSize, free: free, patches: replacements[...])
            return
        }
        if replacements.count == 1 {
            guard authoredAPFSVolume == nil else { throw FileOperationFailure.invalidRequest }
            try validatePrimaryMBRMediaChange(from: oldSize, to: newSize)
            return
        }
        try validateGUIDCapacityChange(from: oldSize, allowingFourKiB: mapping.kind == .vhdx)
    }

    private func validateGUIDCapacityChange(from oldSize: UInt64, allowingFourKiB: Bool) throws {
        let newSize = outputByteCount
        guard let primary = replacements.dropFirst().first, [512, 4_096].contains(primary.offset),
              primary.offset == 512 || allowingFourKiB,
              newSize != oldSize,
              oldSize <= 1 << 30, newSize <= 1 << 30, newSize.isMultiple(of: 1 << 20),
              oldSize.isMultiple(of: primary.offset), authoredAPFSVolume == nil
        else { throw FileOperationFailure.invalidRequest }
        let sector = primary.offset, mirrorBytes = 16_384 + sector
        guard min(oldSize, newSize) > 2 * mirrorBytes,
              max(oldSize, newSize) - min(oldSize, newSize) >= mirrorBytes else { throw FileOperationFailure.invalidRequest }
        let shrinking = newSize < oldSize
        let oldMirror = oldSize - mirrorBytes, newMirror = newSize - mirrorBytes
        let trim: PartitionSource? = shrinking ? .trimEmptyTail(newMirror..<oldMirror) : nil
        let offsets: [UInt64] = shrinking ? [0, sector, newMirror] : [0, sector, oldMirror, newMirror]
        let sizes = [sector, sector] + Array(repeating: mirrorBytes, count: shrinking ? 1 : 2)
        guard range == 0..<min(oldSize, newSize), partitionSource == trim,
              replacements.map(\.offset) == offsets, replacements.map({ UInt64($0.bytes.count) }) == sizes,
              replacements[0].expected?.count == Int(sector), primary.expected?.count == Int(sector),
              replacements.last?.expected == nil,
              shrinking || (replacements[2].expected?.count == Int(mirrorBytes) && replacements[2].bytes.allSatisfy { $0 == 0 })
        else { throw FileOperationFailure.invalidRequest }
        try Self(range: range, outputByteCount: newSize, replacements: replacements, partitionSource: trim).validate(sourceByteCount: oldSize)
    }

    func convertsLegacyMapToGUID(from oldSize: UInt64) -> Bool {
        let firstUsable = Self.standardGUIDFirstUsableByte, backupSize = Self.standardGUIDBackupBytes
        guard outputOffset == 0, range == 0..<oldSize, oldSize > firstUsable, oldSize.isMultiple(of: 512),
              outputByteCount > oldSize, outputByteCount - oldSize >= backupSize,
              outputByteCount <= 1 << 30, outputByteCount.isMultiple(of: 1 << 20), partitionSource == nil,
              sourcePayloadIntegrity == nil, authoredAPFSVolume == nil,
              (5...21).contains(replacements.count),
              replacements.prefix(3).map(\.offset) == [0, 512, 1_024],
              replacements.suffix(2).map(\.offset) == [outputByteCount - backupSize, outputByteCount - 512],
              replacements.prefix(3).map({ $0.bytes.count }) == [512, 512, 16_384],
              replacements.suffix(2).map({ $0.bytes.count }) == [16_384, 512],
              replacements.allSatisfy({ $0.bytes.startIndex == 0 }),
              let first = replacements[0].expected, first.startIndex == 0, first.count == 512,
              let backup = replacements.last, let backupTable = replacements.dropLast().last,
              replacements[0].bytes[450] == 0xee,
              replacements[1].bytes.prefix(8).elementsEqual("EFI PART".utf8),
              backup.bytes.prefix(8).elementsEqual("EFI PART".utf8), backup.expected == nil, backupTable.expected == nil,
              replacements[2].bytes == backupTable.bytes else { return false }
        let table = replacements[2].bytes
        let retainedRecords = replacements.dropFirst(3).dropLast(2)
        if first.prefix(4).elementsEqual([0x45, 0x52, 0x02, 0x00]) {
            guard retainedRecords.isEmpty, let second = replacements[1].expected, second.count == 512,
                  let entries = replacements[2].expected, entries.count == 16_384 else { return false }
            return convertsAppleMapToGUID(first + second + entries, table: table, inputSize: oldSize)
        }
        let mbr = first
        guard mbr[..<440].allSatisfy({ $0 == 0 }), mbr[444..<446].allSatisfy({ $0 == 0 }),
              mbr[510..<512].elementsEqual([0x55, 0xaa]),
              replacements[1].expected == Data(count: 512), replacements[2].expected == Data(count: 16_384)
        else { return false }
        if !retainedRecords.isEmpty {
            return Self.extendedMBRMatchesGUID(mbr, retaining: retainedRecords, table: table, guestSectors: oldSize / 512)
        }
        guard table[(4 * 128)...].allSatisfy({ $0 == 0 }) else { return false }
        func field<T: FixedWidthInteger>(_ data: Data, at offset: Int, as _: T.Type) -> UInt64 {
            data.withUnsafeBytes { UInt64(T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self))) }
        }
        var occupied = false
        for slot in 0..<4 {
            let old = 446 + slot * 16, new = slot * 128
            let type = mbr[old + 4]
            if type == 0 {
                guard mbr[old..<(old + 16)].allSatisfy({ $0 == 0 }),
                      table[new..<(new + 128)].allSatisfy({ $0 == 0 }) else { return false }
            } else {
                let first = field(mbr, at: old + 8, as: UInt32.self), count = field(mbr, at: old + 12, as: UInt32.self)
                guard mbr[old] == 0, [0x04, 0x06, 0x07, 0x0b, 0x0c, 0x0e, 0x83, 0xaf].contains(type),
                      count > 0, first * 512 >= firstUsable, (first + count) * 512 <= oldSize,
                      field(table, at: new + 32, as: UInt64.self) == first,
                      field(table, at: new + 40, as: UInt64.self) == first + count - 1 else { return false }
                occupied = true
            }
        }
        return occupied
    }

    /// Unchanged boot records bind an extended map across a wrapper conversion.
    /// Each link is relative to the original container, and each volume is
    /// relative to its own record. No extra logical range may appear in GPT.
    private static func extendedMBRMatchesGUID(_ mbr: Data, retaining records: ArraySlice<Replacement>,
                                              table: Data, guestSectors: UInt64) -> Bool {
        struct Entry {
            let type: UInt8
            let start: UInt64
            let count: UInt64
            var end: UInt64 { start + count }
            var range: Range<UInt64> { start..<end }
        }
        func readEntry(_ sector: Data, at offset: Int) -> Entry? {
            let type = sector[offset + 4], start = field(sector, at: offset + 8, as: UInt32.self)
            let count = field(sector, at: offset + 12, as: UInt32.self)
            guard sector[offset] == 0, type != 0, start > 0, count > 0 else { return nil }
            return .init(type: type, start: start, count: count)
        }
        func field<T: FixedWidthInteger>(_ data: Data, at offset: Int, as _: T.Type) -> UInt64 {
            data.withUnsafeBytes { UInt64(T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self))) }
        }
        let types: Set<UInt8> = [0x07, 0x0b, 0x0c]
        let extended: Set<UInt8> = [0x05, 0x0f, 0x85]
        let firstUsable = standardGUIDFirstUsableByte / 512
        var slots: [Int: Range<UInt64>] = [:]
        var primary: [Range<UInt64>] = []
        var container: Entry?
        for slot in 0..<4 {
            let offset = 446 + slot * 16
            if mbr[offset..<(offset + 16)].allSatisfy({ $0 == 0 }) { continue }
            guard let entry = readEntry(mbr, at: offset), entry.start >= firstUsable, entry.end <= guestSectors,
                  !primary.contains(where: { $0.overlaps(entry.range) }) else { return false }
            primary.append(entry.range)
            if extended.contains(entry.type) {
                guard container == nil else { return false }
                container = entry
            } else {
                guard types.contains(entry.type) else { return false }
                slots[slot] = entry.range
            }
        }
        guard let container, records.allSatisfy({ $0.offset.isMultiple(of: 512) }),
              Set(records.map(\.offset)).count == records.count else { return false }
        let witnesses = Dictionary(uniqueKeysWithValues: records.map { ($0.offset / 512, $0) })
        var seen = Set<UInt64>(), current = container.start, limit = container.end
        for index in 0..<records.count {
            guard container.range.contains(current), seen.insert(current).inserted,
                  let record = witnesses[current], record.bytes.count == 512, record.expected == record.bytes else { return false }
            let sector = record.bytes
            guard sector[..<446].allSatisfy({ $0 == 0 }), sector[478..<510].allSatisfy({ $0 == 0 }),
                  sector[510..<512].elementsEqual([0x55, 0xaa]),
                  let entry = readEntry(sector, at: 446), types.contains(entry.type),
                  current + entry.end <= limit else { return false }
            let range = (current + entry.start)..<(current + entry.end)
            guard !slots.values.contains(where: { $0.overlaps(range) }),
                  !witnesses.keys.contains(where: { range.contains($0) }) else { return false }
            slots[index + 4] = range
            if index + 1 == records.count {
                guard sector[462..<478].allSatisfy({ $0 == 0 }) else { return false }
            } else {
                guard let link = readEntry(sector, at: 462), extended.contains(link.type), link.end <= container.count else { return false }
                current = container.start + link.start
                limit = container.start + link.end
            }
        }
        let basicData = Data([0xa2, 0xa0, 0xd0, 0xeb, 0xe5, 0xb9, 0x33, 0x44, 0x87, 0xc0, 0x68, 0xb6, 0xb7, 0x26, 0x99, 0xc7])
        for entry in 0..<128 {
            let offset = entry * 128
            if let span = slots[entry] {
                guard table[offset..<(offset + 16)] == basicData,
                      field(table, at: offset + 32, as: UInt64.self) == span.lowerBound,
                      field(table, at: offset + 40, as: UInt64.self) == span.upperBound - 1 else { return false }
            } else if !table[offset..<(offset + 128)].allSatisfy({ $0 == 0 }) { return false }
        }
        return true
    }

    private func convertsAppleMapToGUID(_ front: Data, table: Data, inputSize: UInt64) -> Bool {
        func field(_ offset: Int) -> UInt64 {
            front.withUnsafeBytes { UInt64(UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self))) }
        }
        let count = Int(field(516))
        let firstUsable = Self.standardGUIDFirstUsableByte
        guard (2...32).contains(count), field(4) * 512 == inputSize,
              front[8..<512].allSatisfy({ $0 == 0 }),
              front[((count + 1) * 512)...].allSatisfy({ $0 == 0 }),
              table[(count * 128)...].allSatisfy({ $0 == 0 }) else { return false }
        var occupied: [Range<UInt64>] = []
        var dataVolumes = 0
        for number in 1...count {
            let record = number * 512, entry = (number - 1) * 128
            let name = front[(record + 16)..<(record + 48)].prefix { $0 != 0 }
            let type = String(decoding: front[(record + 48)..<(record + 80)].prefix { $0 != 0 }, as: UTF8.self).lowercased()
            let start = field(record + 8) * 512, length = field(record + 12) * 512
            let state = field(record + 88)
            guard field(record) == 0x504d0000, field(record + 4) == UInt64(count),
                  start >= 512, length > 0, start + length <= inputSize,
                  field(record + 80) == 0, field(record + 84) * 512 == length,
                  front[(record + 92)..<(record + 512)].allSatisfy({ $0 == 0 }) else { return false }
            let extent = start..<(start + length)
            occupied.append(extent)
            switch type {
            case "apple_partition_map" where number == 1 && start == 512 && length >= UInt64(count) * 512 && state == 0x33,
                 "apple_free" where number > 1 && state == 0x31:
                guard table[entry..<(entry + 128)].allSatisfy({ $0 == 0 }) else { return false }
            case "apple_hfs", "apple_hfsx":
                guard number > 1, state == 0x33 || state == 0x37, start >= firstUsable, start.isMultiple(of: 4_096),
                      !name.isEmpty, name.allSatisfy({ (0x20...0x7e).contains($0) }),
                      table[entry..<(entry + 16)].elementsEqual(BlankDiskImageOptions.PartitionFormat.hfsPlus.guidType),
                      table[(entry + 16)..<(entry + 32)].contains(where: { $0 != 0 }),
                      table[(entry + 32)..<(entry + 48)] == guidEntryBounds(of: extent, sector: 512),
                      table[(entry + 48)..<(entry + 56)].allSatisfy({ $0 == 0 }) else { return false }
                let utf16 = Data(name.flatMap { [$0, 0] }) + Data(count: 72 - name.count * 2)
                guard table[(entry + 56)..<(entry + 128)] == utf16 else { return false }
                dataVolumes += 1
            default: return false
            }
        }
        let extents = occupied.sorted { $0.lowerBound < $1.lowerBound }
        return dataVolumes > 0 && zip(extents, extents.dropFirst()).allSatisfy { $0.upperBound <= $1.lowerBound }
    }

    private func validateMappedGUIDPartitionEdit(for kind: BlockMap.Kind) throws {
        if case .relocatePartition(let move) = partitionSource {
            try validateGUIDPartitionMove(move, allowingFourKiB: kind == .vhdx)
        } else {
            try validateGUIDPartitionEntryEdit(allowingFourKiB: kind == .vhdx)
        }
    }

    private func validateGUIDPartitionEntryEdit(allowingFourKiB: Bool) throws {
        let extent: Range<UInt64>, adding: Bool, requiresBlank: Bool
        switch partitionSource {
        case .vacant(let region):
            extent = region
            adding = true
            requiresBlank = false
        case .blankAllocatedPartition(let region):
            extent = region
            adding = false
            requiresBlank = true
        case .discard(let region):
            extent = region
            adding = false
            requiresBlank = false
        default: throw FileOperationFailure.invalidRequest
        }
        guard !extent.isEmpty, extent.lowerBound >= 1 << 20,
              extent.lowerBound.isMultiple(of: 1 << 20), outputByteCount > 16_384 + 4_096,
              let metadata = checkedGUIDMetadata(replacements.filter { !extent.contains($0.offset) }, allowingFourKiB: allowingFourKiB),
              extent.upperBound <= outputByteCount - 16_384 - metadata.sector,
              extent.lowerBound.isMultiple(of: metadata.sector), extent.upperBound.isMultiple(of: metadata.sector)
        else { throw FileOperationFailure.invalidRequest }
        let bounds = guidEntryBounds(of: extent, sector: metadata.sector)
        let occupied = adding ? metadata.after : metadata.before
        let entries = stride(from: 0, to: occupied.count, by: 128).filter {
            occupied[($0 + 32)..<($0 + 48)] == bounds
        }
        guard entries.count == 1, let entry = entries.first else { throw FileOperationFailure.invalidRequest }
        let slot = entry..<(entry + 128)
        let volumePatches = replacements.filter { extent.contains($0.offset) }
        let old = Data(metadata.before[slot]), new = Data(metadata.after[slot])
        let removing = !adding && new.allSatisfy { $0 == 0 }
        guard occupied[(entry + 48)..<(entry + 56)].allSatisfy({ $0 == 0 }),
              occupied[entry..<(entry + 16)].contains(where: { $0 != 0 }),
              occupied[(entry + 16)..<(entry + 32)].contains(where: { $0 != 0 }),
              zip(metadata.before, metadata.after).enumerated().allSatisfy({ offset, pair in
                  pair.0 == pair.1 || slot.contains(offset)
              }),
              volumePatches.allSatisfy({ UInt64($0.bytes.count) <= extent.upperBound - $0.offset })
        else { throw FileOperationFailure.invalidRequest }
        if requiresBlank {
            let previousTypes = [BlankDiskImageOptions.PartitionFormat.exFAT.guidType, BlankDiskImageOptions.PartitionFormat.ext4.guidType]
            guard previousTypes.contains(where: { old.prefix(16).elementsEqual($0) }),
                  removing || !volumePatches.isEmpty || authoredAPFSVolume != nil else { throw FileOperationFailure.invalidRequest }
        }
        if adding {
            guard old.allSatisfy({ $0 == 0 }) else { throw FileOperationFailure.invalidRequest }
        } else if removing {
            guard volumePatches.isEmpty, authoredAPFSVolume == nil else { throw FileOperationFailure.invalidRequest }
        } else {
            guard new[16..<56] == old[16..<56], new[0..<16].contains(where: { $0 != 0 })
            else { throw FileOperationFailure.invalidRequest }
        }
        let rawEdit = Self(range: range, outputByteCount: outputByteCount, replacements: replacements,
            partitionSource: partitionSource, authoredAPFSVolume: authoredAPFSVolume)
        try rawEdit.validate(sourceByteCount: outputByteCount)
    }

    private func validateGUIDPartitionMove(_ move: PartitionRelocation, allowingFourKiB: Bool) throws {
        guard move.table == .guid, authoredAPFSVolume == nil, move.fits(replacements, guestBytes: outputByteCount),
              let metadata = checkedGUIDMetadata(replacements.filter { !move.destination.contains($0.offset) }, allowingFourKiB: allowingFourKiB),
              metadata.sector == move.sector else { throw FileOperationFailure.invalidRequest }
        let oldBounds = guidEntryBounds(of: move.original, sector: metadata.sector)
        let newBounds = guidEntryBounds(of: move.destination, sector: metadata.sector)
        let slots = stride(from: 0, to: metadata.before.count, by: 128).filter {
            metadata.before[($0 + 32)..<($0 + 48)] == oldBounds
        }
        guard slots.count == 1, let slot = slots.first,
              metadata.before[slot..<(slot + 16)].contains(where: { $0 != 0 }),
              metadata.before[(slot + 16)..<(slot + 32)].contains(where: { $0 != 0 }),
              metadata.before[(slot + 48)..<(slot + 56)].allSatisfy({ $0 == 0 }) else {
            throw FileOperationFailure.invalidRequest
        }
        var expected = metadata.before
        expected.replaceSubrange((slot + 32)..<(slot + 48), with: newBounds)
        guard expected == metadata.after else { throw FileOperationFailure.invalidRequest }
    }

    private func guidEntryBounds(of extent: Range<UInt64>, sector: UInt64) -> Data {
        let first = extent.lowerBound / sector, last = extent.upperBound / sector - 1
        return withUnsafeBytes(of: first.littleEndian) { Data($0) }
            + withUnsafeBytes(of: last.littleEndian) { Data($0) }
    }

    private func checkedGUIDMetadata(_ changes: [Replacement], allowingFourKiB: Bool)
        -> (sector: UInt64, before: Data, after: Data)? {
        let table: UInt64 = 16_384
        guard let sector = changes.first?.offset, [512, 4_096].contains(sector), outputByteCount > 2 * table + 4 * sector,
              sector == 512 || allowingFourKiB,
              changes.map(\.offset) == [sector, 2 * sector, outputByteCount - table - sector, outputByteCount - sector],
              changes.map({ UInt64($0.bytes.count) }) == [sector, table, table, sector],
              changes.allSatisfy({ $0.expected?.count == $0.bytes.count }) else { return nil }
        let primary = changes[1], backup = changes[2]
        let headersMatch = [changes[0], changes[3]].allSatisfy { header in
            guard let original = header.expected else { return false }
            return zip(original, header.bytes).enumerated().allSatisfy { offset, pair in
                pair.0 == pair.1 || (16..<20).contains(offset) || (88..<92).contains(offset)
            }
        }
        guard headersMatch, let original = primary.expected, original == backup.expected, primary.bytes == backup.bytes
        else { return nil }
        return (sector, original, primary.bytes)
    }

    private struct BlockMap: Equatable, Sendable {
        enum Kind: Equatable, Sendable { case vhdx, qcow2 }
        let kind: Kind
        let guestBytes: UInt64
        let blockBytes: UInt64
        let offsets: [UInt64?]

        func fits(sourceBytes: UInt64) -> Bool {
            let blockSizes: ClosedRange<UInt64> = kind == .qcow2 ? (4 << 10...1 << 20) : (1 << 20...256 << 20)
            guard blockSizes.contains(blockBytes), blockBytes.nonzeroBitCount == 1,
                  (1...(1 << 30)).contains(guestBytes), guestBytes.isMultiple(of: 512),
                  UInt64(offsets.count) == (guestBytes - 1) / blockBytes + 1 else { return false }
            if kind == .qcow2 {
                var checked = Set<UInt64>()
                for (index, offset) in offsets.enumerated() {
                    guard let offset else { continue }
                    let needed = min(blockBytes, guestBytes - UInt64(index) * blockBytes)
                    guard offset >= blockBytes, offset.isMultiple(of: blockBytes), offset <= sourceBytes,
                          needed <= sourceBytes - offset, checked.insert(offset).inserted else { return false }
                }
                return true
            }
            let alignment: UInt64 = 1 << 20
            let allocated = offsets.compactMap { $0 }.sorted()
            guard allocated.allSatisfy({
                $0 >= alignment && $0.isMultiple(of: alignment) && $0 <= sourceBytes && blockBytes <= sourceBytes - $0
            }) else { return false }
            return zip(allocated, allocated.dropFirst()).allSatisfy { $0 + blockBytes <= $1 }
        }

        func read(at offset: UInt64, count: Int, using read: (UInt64, Int) throws -> Data) throws -> Data {
            guard count >= 0, offset <= guestBytes, UInt64(count) <= guestBytes - offset else { throw FileOperationFailure.sourceChanged }
            if count == 0 { return Data() }
            let index = Int(offset / blockBytes), position = offset % blockBytes
            let length = min(count, Int(blockBytes - position))
            let first = try offsets[index].map { try read($0 + position, length) } ?? Data(count: length)
            guard first.count == length else { throw FileOperationFailure.sourceChanged }
            if count == length { return first }
            var result = first
            while result.count < count {
                let cursor = offset + UInt64(result.count)
                guard cursor.isMultiple(of: blockBytes) else { throw FileOperationFailure.sourceChanged }
                let size = min(count - result.count, Int(blockBytes))
                let next = try offsets[Int(cursor / blockBytes)].map { try read($0, size) } ?? Data(count: size)
                guard next.count == size else { throw FileOperationFailure.sourceChanged }
                result.append(next)
            }
            return result
        }
    }

    package struct PayloadIntegrity: Equatable, Sendable {
        package let crc32: UInt32
        package let sha256: Data

        package init(crc32: UInt32, sha256: Data) {
            self.crc32 = crc32
            self.sha256 = sha256
        }
    }

    package struct Replacement: Equatable, Sendable {
        package let offset: UInt64
        fileprivate let expected: Data?
        package let bytes: Data

        package init(offset: UInt64, expecting expected: Data? = nil, bytes: Data) {
            self.offset = offset
            self.expected = expected
            self.bytes = bytes
        }

        /// Change only the checked metadata or zero bytes at this output offset.
        func apply(to buffer: inout Data, startingAt position: UInt64) -> Bool {
            let (patchEnd, patchOverflow) = offset.addingReportingOverflow(UInt64(bytes.count))
            let (bufferEnd, bufferOverflow) = position.addingReportingOverflow(UInt64(buffer.count))
            guard !patchOverflow, !bufferOverflow, expected.map({ $0.count == bytes.count }) ?? true else { return false }
            let first = max(offset, position), end = min(patchEnd, bufferEnd)
            guard first < end else { return true }
            let target = (buffer.startIndex + Int(first - position))..<(buffer.startIndex + Int(end - position))
            let region = Int(first - offset)..<Int(end - offset)
            if let expected {
                let proof = (expected.startIndex + region.lowerBound)..<(expected.startIndex + region.upperBound)
                guard buffer[target] == expected[proof] else { return false }
            } else if !buffer[target].allSatisfy({ $0 == 0 }) { return false }
            let change = (bytes.startIndex + region.lowerBound)..<(bytes.startIndex + region.upperBound)
            buffer.replaceSubrange(target, with: bytes[change])
            return true
        }
    }

    package func apply(to bytes: inout Data, startingAt offset: UInt64) -> Bool {
        if let discarded = discardedSource {
            let (next, overflow) = offset.addingReportingOverflow(UInt64(bytes.count))
            guard !overflow else { return false }
            let first = max(offset, discarded.lowerBound), end = min(next, discarded.upperBound)
            if first < end {
                bytes.resetBytes(in: (bytes.startIndex + Int(first - offset))..<(bytes.startIndex + Int(end - offset)))
            }
        }
        for replacement in replacements where !replacement.apply(to: &bytes, startingAt: offset) { return false }
        return true
    }

    package func readProjection(at offset: UInt64, count: Int,
                                readingSource read: (UInt64, Int) throws -> Data) throws -> Data {
        guard count >= 0, offset <= outputByteCount, UInt64(count) <= outputByteCount - offset,
              outputOffset <= outputByteCount, range.upperBound - range.lowerBound <= outputByteCount - outputOffset else {
            throw FileOperationFailure.invalidRequest
        }
        var result = Data(count: count)
        let overlap = (offset..<(offset + UInt64(count))).clamped(to: copiedOutputRange)
        if !overlap.isEmpty {
            let contents = try readSource(at: overlap.lowerBound, count: Int(overlap.count), using: read)
            guard contents.count == overlap.count else { throw FileOperationFailure.sourceChanged }
            result.replaceSubrange(Int(overlap.lowerBound - offset)..<Int(overlap.upperBound - offset), with: contents)
        }
        guard apply(to: &result, startingAt: offset) else { throw FileOperationFailure.sourceChanged }
        return result
    }

    fileprivate func readSource(at output: UInt64, count: Int, observingOriginal observe: ((Data) -> Void)? = nil,
                                using read: (UInt64, Int) throws -> Data) throws -> Data {
        func readGuest(_ position: UInt64, _ length: Int) throws -> Data {
            let source = range.lowerBound + (position - outputOffset)
            if let blockMap { return try blockMap.read(at: source, count: length, using: read) }
            return try read(source, length)
        }
        if case .resizePartition(let change) = partitionSource, let data = change.relocating {
            var bytes = Data(count: count)
            let request = output..<(output + UInt64(count))
            func copy(_ placement: Range<UInt64>, from source: UInt64) throws {
                let part = request.clamped(to: placement)
                guard !part.isEmpty else { return }
                let length = Int(part.count)
                let original = try readGuest(source + (part.lowerBound - placement.lowerBound), length)
                guard original.count == length else { throw FileOperationFailure.sourceChanged }
                let start = Int(part.lowerBound - output)
                bytes.replaceSubrange(start..<(start + length), with: original)
            }
            // Preserve the other partition extents and non-volume bytes in place.
            // The relocated heap is the only surviving portion of the old volume.
            try copy(0..<change.original.lowerBound, from: 0)
            try copy(data.destination..<(data.destination + UInt64(data.originalData.count)), from: data.originalData.lowerBound)
            try copy(change.end..<outputByteCount, from: change.end)
            return bytes
        }
        var bytes = try readGuest(output, count)
        observe?(bytes)
        if case .relocatePartition(let change) = partitionSource {
            let overlap = (output..<(output + UInt64(count))).clamped(to: change.destination)
            if !overlap.isEmpty {
                let first = Int(overlap.lowerBound - output), start = overlap.lowerBound - change.destination.lowerBound
                let portion = first..<(first + overlap.count)
                guard bytes.count == count, bytes[portion].allSatisfy({ $0 == 0 }) else { throw FileOperationFailure.sourceChanged }
                let moved = try readGuest(change.original.lowerBound + start, overlap.count)
                guard moved.count == overlap.count else { throw FileOperationFailure.sourceChanged }
                bytes.replaceSubrange(portion, with: moved)
            }
        }
        return bytes
    }

    func validate(sourceByteCount: UInt64, outputFormat: OutputFormat = .raw) throws {
        if outputFormat == .resizedFixedVHD {
            try validateResizedFixedVHD(sourceByteCount: sourceByteCount)
            return
        }
        if outputFormat == .reformattedFixedVHD {
            let footerBytes = UInt64(FixedVHDFooter.size)
            guard blockMap == nil, outputOffset == 0, sourcePayloadIntegrity == nil,
                  range.lowerBound == 0, sourceByteCount == outputByteCount, sourceByteCount > footerBytes,
                  sourceByteCount <= 1 << 30, range.upperBound == sourceByteCount - footerBytes,
                  partitionSource == .formatStandaloneVolume(range, discardingTrailer: .fixedVHD),
                  let footer = replacements.last, footer.offset == range.upperBound, footer.expected == nil,
                  footer.bytes.count == FixedVHDFooter.size, footer.bytes[84] == 0,
                  (try? FixedVHDFooter(checking: footer.bytes, fileBytes: outputByteCount))?.capacity == range.upperBound
            else { throw FileOperationFailure.invalidRequest }
            let standalone = Self(range: range, replacements: Array(replacements.dropLast()),
                partitionSource: partitionSource, authoredAPFSVolume: authoredAPFSVolume)
            try standalone.validate(sourceByteCount: sourceByteCount)
            return
        }
        if let blockMap {
            guard blockMap.fits(sourceBytes: sourceByteCount) else { throw FileOperationFailure.invalidRequest }
            if outputFormat != .raw {
                try validateWrappedStandaloneVolume(for: blockMap, outputFormat: outputFormat)
                return
            }
            if case .formatStandaloneVolume = partitionSource {
                let guest = Self(range: range, outputByteCount: outputByteCount, outputOffset: outputOffset,
                    replacements: replacements, partitionSource: partitionSource,
                    sourcePayloadIntegrity: sourcePayloadIntegrity, authoredAPFSVolume: authoredAPFSVolume)
                guard range == 0..<blockMap.guestBytes else { throw FileOperationFailure.invalidRequest }
                try guest.validate(sourceByteCount: blockMap.guestBytes)
            } else if range.lowerBound != 0 {
                let copy = Self(range: range, outputByteCount: outputByteCount, outputOffset: outputOffset,
                    replacements: replacements, partitionSource: partitionSource,
                    sourcePayloadIntegrity: sourcePayloadIntegrity, authoredAPFSVolume: authoredAPFSVolume)
                try copy.validateStandaloneCopy(guestBytes: blockMap.guestBytes)
            } else if outputByteCount != blockMap.guestBytes {
                try validateMappedCapacityChange(from: blockMap)
            } else if partitionSource != nil {
                try validateMappedPartitionEdit(for: blockMap.kind)
            } else {
                guard replacements.isEmpty || isGUIDNamePatch(allowingFourKiB: blockMap.kind == .vhdx)
                    || isAppleMapNamePatch || isGUIDToPrimaryMBRPatch else {
                    throw FileOperationFailure.invalidRequest
                }
            }
            return
        }
        let copiedBytes = range.upperBound - range.lowerBound
        guard copiedBytes > 0, range.upperBound <= sourceByteCount,
              copiedBytes <= outputByteCount, outputByteCount <= 1 << 30,
              outputOffset <= outputByteCount - copiedBytes else { throw FileOperationFailure.invalidRequest }
        let editsReadOnlyDMGPartition: Bool
        if allowsReadOnlyDMGPartitionEdit, sourcePayloadIntegrity?.crc32 != nil,
           outputFormat == .raw, outputOffset == 0, range == 0..<outputByteCount, sourceByteCount > outputByteCount {
            let trailer = sourceByteCount - outputByteCount
            editsReadOnlyDMGPartition = StandaloneImageTrailer.readOnlyDMG(bytes: trailer).matches(byteCount: trailer)
        } else { editsReadOnlyDMGPartition = false }
        let formatsWholeVolume: Bool
        if case .formatStandaloneVolume(let extent, let trailer) = partitionSource {
            guard outputFormat == .raw, extent == 0..<outputByteCount, range == extent, outputOffset == 0,
                  sourceByteCount >= outputByteCount, trailer.matches(byteCount: sourceByteCount - outputByteCount),
                  (UInt64(64 << 20)...UInt64(1 << 30)).contains(outputByteCount), sourcePayloadIntegrity == nil else {
                throw FileOperationFailure.invalidRequest
            }
            formatsWholeVolume = true
        } else { formatsWholeVolume = false }
        let rebuildsWholeVolume: Bool
        switch partitionSource {
        case .rebuildAPFSHeader(let extent), .rebuildExt4Superblock(let extent, _):
            rebuildsWholeVolume = outputFormat == .raw && range == 0..<sourceByteCount && extent == range
        default: rebuildsWholeVolume = false
        }
        if let partitionSource {
            let extent = partitionSource.extent
            guard !extent.isEmpty, extent.lowerBound >= 512 || formatsWholeVolume || rebuildsWholeVolume,
                  extent.upperBound <= sourceByteCount else {
                throw FileOperationFailure.invalidRequest
            }
            switch partitionSource {
            case .growFAT32VolumeData, .growExFATVolumeData: break
            case .resizeAppleMapMedia:
                guard outputOffset == 0 else { throw FileOperationFailure.invalidRequest }
            default:
                guard outputOffset == 0, copiedBytes == outputByteCount else { throw FileOperationFailure.invalidRequest }
            }
        }
        if let volume = authoredAPFSVolume {
            guard (outputFormat == .raw || outputFormat == .editedFixedVHD),
                  sourcePayloadIntegrity == nil || editsReadOnlyDMGPartition, volume.fits(in: outputByteCount),
                  partitionSource == .vacant(volume.extent) || partitionSource == .blankAllocatedPartition(volume.extent)
                    || partitionSource == .discard(volume.extent) || (formatsWholeVolume && volume.extent == range) else {
                throw FileOperationFailure.invalidRequest
            }
        }
        if formatsWholeVolume, authoredAPFSVolume != nil, replacements.isEmpty { return }
        if outputFormat == .fixedVHD {
            let footerBytes = UInt64(FixedVHDFooter.size)
            guard range == 0..<sourceByteCount, outputOffset == 0, outputByteCount == sourceByteCount + footerBytes,
                  partitionSource == nil, replacements.count == 1, let footer = replacements.first,
                  footer.offset == sourceByteCount, footer.bytes.count == FixedVHDFooter.size, footer.bytes[84] == 0,
                  (try? FixedVHDFooter(checking: footer.bytes, fileBytes: outputByteCount)) != nil else {
                throw FileOperationFailure.invalidRequest
            }
        }
        if outputFormat == .editedFixedVHD {
            let footerBytes = UInt64(FixedVHDFooter.size)
            guard sourceByteCount > footerBytes, range == 0..<sourceByteCount, outputOffset == 0,
                  outputByteCount == sourceByteCount, sourcePayloadIntegrity == nil,
                  fitsFixedVHDGuest(sourceByteCount - footerBytes)
            else { throw FileOperationFailure.invalidRequest }
        }
        if let sourcePayloadIntegrity {
            guard sourcePayloadIntegrity.sha256.count == 32, range.lowerBound == 0, outputOffset == 0,
                  editsReadOnlyDMGPartition || partitionSource == nil && replacements.allSatisfy({ $0.offset >= range.upperBound })
            else { throw FileOperationFailure.invalidRequest }
        }
        if outputFormat == .readOnlyDMG {
            guard range == 0..<sourceByteCount, replacements.count == 1, let footer = replacements.first,
                  footer.offset == sourceByteCount, outputByteCount - sourceByteCount == UInt64(footer.bytes.count),
                  let checksum = sourcePayloadIntegrity?.crc32,
                  UDIFImageFooter.appendix(footer.bytes, covers: sourceByteCount, checksum: checksum)
            else { throw FileOperationFailure.invalidRequest }
        }
        if outputFormat == .fixedVHDX {
            let block: UInt64 = 1 << 20
            let padded = (sourceByteCount + block - 1) / block * block
            guard range == 0..<sourceByteCount, outputOffset == 4 * block, outputByteCount == outputOffset + padded,
                  sourceByteCount.isMultiple(of: 512), partitionSource == nil, sourcePayloadIntegrity == nil,
                  replacements.count == 8, replacements.first?.offset == 0,
                  replacements.first?.bytes.prefix(8).elementsEqual("vhdxfile".utf8) == true,
                  replacements.allSatisfy({ $0.offset < outputOffset && UInt64($0.bytes.count) <= outputOffset - $0.offset })
            else { throw FileOperationFailure.invalidRequest }
        }
        if outputFormat == .qcow2 {
            let cluster: UInt64 = 64 << 10
            let dataClusters = (sourceByteCount + cluster - 1) / cluster
            let slots = cluster / 8
            let metadata = 4 + (dataClusters + slots - 1) / slots
            guard range == 0..<sourceByteCount, sourceByteCount >= 1 << 20, sourceByteCount.isMultiple(of: 512),
                  outputOffset == metadata * cluster, outputByteCount == (metadata + dataClusters) * cluster,
                  partitionSource == nil, sourcePayloadIntegrity == nil, replacements.count == Int(metadata),
                  replacements.first?.bytes.prefix(8).elementsEqual([0x51, 0x46, 0x49, 0xfb, 0, 0, 0, 3]) == true,
                  replacements.enumerated().allSatisfy({
                      $0.element.offset == UInt64($0.offset) * cluster && UInt64($0.element.bytes.count) == cluster
                  }) else { throw FileOperationFailure.invalidRequest }
        }
        if replacements.isEmpty && copiedBytes == outputByteCount && partitionSource == nil { return }
        let sourceMatches: Bool
        let maximumPatches: Int
        switch partitionSource {
        case .trimEmptyTail(let vacant):
            sourceMatches = range.lowerBound == 0 && range.upperBound < sourceByteCount && copiedBytes == outputByteCount
                && vacant.lowerBound < range.upperBound && vacant.upperBound >= range.upperBound && vacant.upperBound < sourceByteCount
            maximumPatches = 32
        case .trimPrimaryMBRTail:
            try validatePrimaryMBRMediaChange(from: sourceByteCount, to: outputByteCount)
            sourceMatches = outputFormat == .raw
            maximumPatches = 1
        case .resizeAppleMapMedia(let free):
            guard outputFormat == .raw else { throw FileOperationFailure.invalidRequest }
            try validateAppleMapMediaChange(from: sourceByteCount, to: outputByteCount, free: free, patches: replacements[...])
            sourceMatches = true
            maximumPatches = 2
        case .trimVolumeTail(let vacant):
            sourceMatches = outputFormat == .raw && range.lowerBound == 0 && copiedBytes == outputByteCount
                && vacant.lowerBound == range.upperBound && vacant.upperBound == sourceByteCount
                && replacements.allSatisfy { $0.offset < 8 * 4_096 && $0.bytes.count <= 4_096 }
            maximumPatches = 4
        case .trimExFATVolumeTail(let vacant):
            let bootSize = replacements.first?.bytes.count ?? 0
            sourceMatches = outputFormat == .raw && range.lowerBound == 0 && copiedBytes == outputByteCount
                && vacant.lowerBound == range.upperBound && vacant.upperBound == sourceByteCount
                && replacements.count == 3 && [12 * 512, 12 * 4_096].contains(bootSize)
                && replacements[0].offset == 0 && replacements[1].offset == UInt64(bootSize)
                && replacements[1].bytes.count == bootSize && replacements[2].offset >= UInt64(2 * bootSize)
                && replacements[2].bytes.count == 32
            maximumPatches = 3
        case .rebasedVolume(let extent):
            // Only a raw standalone copy can change the two bounded boot regions of a retained slice.
            sourceMatches = outputFormat == .raw && range == extent && range.lowerBound >= 512
                && copiedBytes == outputByteCount && replacements.allSatisfy {
                    $0.offset <= 24 * 4_096 && UInt64($0.bytes.count) <= 24 * 4_096 - $0.offset
                }
            maximumPatches = 2
        case .rebasedNTFS(let extent):
            // A checked 512-byte-sector NTFS copy only clears the hidden-sector field in both boot records.
            sourceMatches = outputFormat == .raw && range == extent && extent.lowerBound >= 512
                && extent.lowerBound.isMultiple(of: 512) && copiedBytes >= 1 << 20 && copiedBytes.isMultiple(of: 512)
                && copiedBytes == outputByteCount && replacements.map(\.offset) == [28, copiedBytes - 512 + 28]
                && replacements.allSatisfy { $0.bytes == Data(count: 4) }
            maximumPatches = 2
        case .growFAT32VolumeData(let extent):
            // Preserve the original data and cluster numbering, with room for larger mirrored FATs.
            sourceMatches = outputFormat == .raw && range == extent && range.upperBound == sourceByteCount
                && outputOffset >= range.lowerBound && outputOffset + copiedBytes < outputByteCount
                && replacements.allSatisfy { $0.offset < outputOffset && UInt64($0.bytes.count) <= outputOffset - $0.offset }
            maximumPatches = 28
        case .growExFATVolumeData(let extent, let tail):
            let bootSize = replacements.first?.bytes.count ?? 0
            sourceMatches = outputFormat == .raw && range == extent && tail.lowerBound == extent.upperBound
                && tail.upperBound == sourceByteCount && tail.upperBound - tail.lowerBound <= 64 << 10
                && outputOffset >= extent.lowerBound && outputOffset + copiedBytes < outputByteCount
                && replacements.count >= 4 && [12 * 512, 12 * 4_096].contains(bootSize)
                && replacements[0].offset == 0 && replacements[1].offset == UInt64(bootSize)
                && replacements[1].bytes.count == bootSize
            maximumPatches = 32
        case .resizePartition(let change):
            let footer = outputFormat == .editedFixedVHD ? UInt64(FixedVHDFooter.size) : 0
            let preservesContainer = range == 0..<sourceByteCount && outputByteCount == sourceByteCount
            sourceMatches = (outputFormat == .raw || outputFormat == .editedFixedVHD)
                && (preservesContainer || editsReadOnlyDMGPartition) && outputByteCount > footer
                && change.fits(replacements, in: outputByteCount - footer)
            maximumPatches = 36
        case .relocatePartition(let change):
            let footer = outputFormat == .editedFixedVHD ? UInt64(FixedVHDFooter.size) : 0
            let preservesContainer = range == 0..<sourceByteCount && outputByteCount == sourceByteCount
            sourceMatches = (outputFormat == .raw || outputFormat == .editedFixedVHD)
                && (preservesContainer || editsReadOnlyDMGPartition) && outputByteCount >= footer
                && change.fits(replacements, guestBytes: outputByteCount - footer)
            maximumPatches = 6
        case .renameExFATVolume(let extent, let sector):
            sourceMatches = outputFormat == .raw && (outputByteCount == sourceByteCount || editsReadOnlyDMGPartition)
                && isExFATLabelEdit(in: extent, sector: sector)
            maximumPatches = 1
        case .renameFATVolume(let extent, let sector):
            sourceMatches = outputFormat == .raw && (outputByteCount == sourceByteCount || editsReadOnlyDMGPartition)
                && isFATLabelEdit(in: extent, sector: sector)
            maximumPatches = 3
        case .renameNTFSVolume(let extent):
            sourceMatches = outputFormat == .raw && (outputByteCount == sourceByteCount || editsReadOnlyDMGPartition)
                && isNTFSLabelEdit(in: extent)
            maximumPatches = 2
        case .renameExt4Volume(let extent):
            sourceMatches = outputFormat == .raw && (outputByteCount == sourceByteCount || editsReadOnlyDMGPartition)
                && isExt4LabelEdit(in: extent)
            maximumPatches = Ext4ImageVolume.sparseSuperblockGroups.count
        case .renameHFSVolume(let slot, let name):
            let authoredPatch = try slot.replacement(with: name)
            sourceMatches = outputFormat == .raw && (outputByteCount == sourceByteCount || editsReadOnlyDMGPartition)
                && range == 0..<outputByteCount && outputOffset == 0 && authoredAPFSVolume == nil
                && slot.partition.lowerBound > 0 && slot.partition.upperBound <= outputByteCount
                && authoredPatch.bytes != authoredPatch.expected && replacements == [authoredPatch]
            maximumPatches = 1
        case .renameAPFSVolume(let extent):
            sourceMatches = (outputFormat == .raw || outputFormat == .editedFixedVHD)
                && (outputByteCount == sourceByteCount || editsReadOnlyDMGPartition)
                && isAPFSLabelEdit(in: extent, checkedDMG: editsReadOnlyDMGPartition)
            maximumPatches = 1
        case .rebuildAPFSHeader(let extent):
            sourceMatches = outputFormat == .raw && outputByteCount == sourceByteCount && isAPFSHeaderRebuild(in: extent)
            maximumPatches = 1
        case .rebuildExt4Superblock(let extent, let group):
            sourceMatches = outputFormat == .raw && outputByteCount == sourceByteCount
                && isExt4SuperblockRebuild(in: extent, group: group)
            maximumPatches = 1
        case .formatStandaloneVolume:
            sourceMatches = formatsWholeVolume && authoredAPFSVolume == nil
                && replacements.allSatisfy { $0.expected == nil && $0.offset < outputByteCount }
            maximumPatches = 32
        default:
            let footer = UInt64(FixedVHDFooter.size)
            let legacyGuest = range.upperBound
            let convertsLegacy = outputFormat == .raw && sourceByteCount >= legacyGuest
                && (sourceByteCount - legacyGuest == footer || replacements.count > 5 && sourceByteCount == legacyGuest)
                && convertsLegacyMapToGUID(from: legacyGuest)
            sourceMatches = range == 0..<sourceByteCount || convertsLegacy || editsReadOnlyDMGPartition
            // A new ext4 volume can carry metadata patches for eight block groups.
            maximumPatches = partitionSource == nil ? (convertsLegacy ? 21 : 12) : 32
        }
        guard sourceMatches, (1...maximumPatches).contains(replacements.count) else {
            throw FileOperationFailure.invalidRequest
        }
        var previousEnd: UInt64 = 0
        let extent = copiedOutputRange
        for replacement in replacements {
            let length = UInt64(replacement.bytes.count), start = replacement.offset
            guard (1...(64 << 10)).contains(length), start >= previousEnd, start < outputByteCount,
                  length <= outputByteCount - start else {
                throw FileOperationFailure.invalidRequest
            }
            let end = start + length
            if let volume = authoredAPFSVolume, volume.extent.overlaps(start..<end) { throw FileOperationFailure.invalidRequest }
            guard end <= extent.lowerBound || start >= extent.upperBound
                || (extent.contains(start) && end <= extent.upperBound) else { throw FileOperationFailure.invalidRequest }
            previousEnd = end
        }
    }

    private func validateResizedFixedVHD(sourceByteCount: UInt64) throws {
        let span = UInt64(FixedVHDFooter.size)
        let mirrorBytes: UInt64 = 16_384 + 512
        guard (UInt64(1 << 20) + span...UInt64(1 << 30)).contains(sourceByteCount), sourceByteCount.isMultiple(of: 512),
              (UInt64(64 << 20) + span...UInt64(1 << 30)).contains(outputByteCount),
              outputOffset == 0, blockMap == nil, sourcePayloadIntegrity == nil, authoredAPFSVolume == nil else {
            throw FileOperationFailure.invalidRequest
        }
        let oldGuest = sourceByteCount - span, newGuest = outputByteCount - span
        guard let footer = replacements.last, footer.offset == newGuest, footer.expected == nil,
              footer.bytes.count == Int(span), footer.bytes[84] == 0,
              (try? FixedVHDFooter(checking: footer.bytes, fileBytes: outputByteCount))?.capacity == newGuest
        else { throw FileOperationFailure.invalidRequest }
        if case .resizeAppleMapMedia(let free) = partitionSource {
            try validateAppleMapMediaChange(from: oldGuest, to: newGuest, free: free, patches: replacements.dropLast())
            return
        }
        if replacements.count == 2 {
            try validatePrimaryMBRMediaChange(from: oldGuest, to: newGuest)
            return
        }
        let oldMirror = oldGuest - mirrorBytes, newMirror = newGuest - mirrorBytes
        let shrinks = newGuest < oldGuest
        let tail: PartitionSource? = shrinks && newMirror < oldMirror ? .trimEmptyTail(newMirror..<oldMirror) : nil
        let offsets: [UInt64] = shrinks ? [0, 512, newMirror, newGuest] : [0, 512, oldMirror, newMirror, newGuest]
        let sizes = shrinks ? [512, 512, Int(mirrorBytes), Int(span)] : [512, 512, Int(mirrorBytes), Int(mirrorBytes), Int(span)]
        guard (max(newGuest, oldGuest) - min(newGuest, oldGuest)) >= mirrorBytes,
              newGuest.isMultiple(of: UInt64(1 << 20)), range == 0..<min(newGuest, oldGuest), partitionSource == tail,
              replacements.map(\.offset) == offsets, replacements.map({ $0.bytes.count }) == sizes,
              replacements[0].expected?.count == 512, replacements[1].expected?.count == 512,
              replacements.suffix(2).allSatisfy({ $0.expected == nil }),
              shrinks || (replacements[2].expected?.count == Int(mirrorBytes) && replacements[2].bytes.allSatisfy({ $0 == 0 }))
        else { throw FileOperationFailure.invalidRequest }
    }

    fileprivate func checkBlankSource(_ descriptor: Int32, check: () throws -> Void) throws {
        guard let blankSource else { return }
        func read(_ offset: UInt64, _ length: Int) throws -> Data {
            try readImageChunk(descriptor, at: offset, count: length, check: check)
        }
        let zeros = Data(count: 64 << 10)
        var offset = blankSource.lowerBound
        while offset < blankSource.upperBound {
            let count = Int(min(blankSource.upperBound - offset, UInt64(zeros.count)))
            let bytes = if let blockMap { try blockMap.read(at: offset, count: count, using: read) }
                else { try read(offset, count) }
            guard bytes == zeros.prefix(count) else { throw FileOperationFailure.sourceChanged }
            offset += UInt64(count)
        }
    }

    func preservesBlankSource(_ bytes: Data, at offset: UInt64, zeros: Data) -> Bool {
        // An embedded volume's output offset can map to preserved heap bytes.
        // The new extent is checked directly on the original descriptor.
        if case .resizePartition(let change) = partitionSource, change.relocating != nil { return true }
        // Relocation checks the original target bytes before overlaying its data.
        if case .relocatePartition = partitionSource { return true }
        guard let blankSource else { return true }
        let first = max(offset, blankSource.lowerBound)
        let end = min(offset + UInt64(bytes.count), blankSource.upperBound)
        guard end > first else { return true }
        return bytes[Int(first - offset)..<Int(end - offset)] == zeros.prefix(Int(end - first))
    }
}

extension RecoverableFileOperations {
    /// Resolve the derived layout from the checked source descriptor and publish beside the source.
    package func prepareDiskImageCopy(_ row: FileEntry, named name: String, observing expected: FileOperationSelection,
        chosenCloudRoots: [URL], outputFormat: DiskImageCopyLayout.OutputFormat = .raw,
        checkingOutput: (@Sendable (Int32, UInt64, @Sendable () throws -> Void) throws -> Void)? = nil,
        checkingReadOnlyOutput: (@Sendable (Int32, UInt64, @Sendable () throws -> Void) throws -> Void)? = nil,
        checkingLayout: @escaping @Sendable (Int32, Int, @Sendable () throws -> Void) throws -> DiskImageCopyLayout)
        async throws -> ReceivedFilePlan {
        let needsOutputCheck = [.fixedVHDX, .editedFixedVHD, .resizedFixedVHD, .reformattedFixedVHD, .qcow2].contains(outputFormat)
        guard outputFormat.accepts(name), !needsOutputCheck || checkingOutput != nil else {
            throw FileOperationFailure.invalidRequest
        }
        let target = try await observeLocalPublicationDirectory(row.url.deletingLastPathComponent(), chosenCloudRoots: chosenCloudRoots)
        guard expected.urls == [target.url, row.url], expected.identities.count == 2,
              let parent = expected.identities.first, parent.isDirectory, target.identity.sameObject(as: parent) else {
            throw FileOperationFailure.destinationChanged
        }
        let source = FileOperationSelection(urls: [row.url], identities: Array(expected.identities.dropFirst()))
        return try await prepareDiskImageFile(target, name: name, sources: source) { check in
            let anchor = try target.validate()
            let selected = try ResidentLocalFileSource.observe(row.url, maximumBytes: (1 << 30) + 512, excluding: chosenCloudRoots,
                matching: source, listedRow: row, matchingParent: anchor.identity, check: check)
            return try selected.withRegularFile(check: check) { fd in
                let protection = try ResidentLocalFileSource.plainDataProtection(fd)
                let layout = try checkingLayout(fd, selected.byteCount, check)
                try layout.validate(sourceByteCount: UInt64(selected.byteCount), outputFormat: outputFormat)
                guard layout.authoredAPFSVolume == nil || checkingOutput != nil else { throw FileOperationFailure.invalidRequest }
                if case .renameAPFSVolume = layout.partitionSource, checkingReadOnlyOutput == nil {
                    throw FileOperationFailure.invalidRequest
                }
                try layout.checkBlankSource(fd, check: check)
                return DiskImageExtentProducer(source: selected, directory: target, layout: layout, protection: protection,
                    checkingLayout: checkingLayout, checkingOutput: checkingOutput, checkingReadOnlyOutput: checkingReadOnlyOutput)
            }
        }
    }
}

private struct DiskImageExtentProducer: DiskImageFileProducer {
    let source: ResidentLocalFileSource
    let directory: LocalFilePublicationDirectory
    let layout: DiskImageCopyLayout
    let protection: CopySecurity
    let checkingLayout: @Sendable (Int32, Int, @Sendable () throws -> Void) throws -> DiskImageCopyLayout
    let checkingOutput: (@Sendable (Int32, UInt64, @Sendable () throws -> Void) throws -> Void)?
    let checkingReadOnlyOutput: (@Sendable (Int32, UInt64, @Sendable () throws -> Void) throws -> Void)?
    var containedSourceURLs: [URL] { [source.url] }
    var preview: ArchiveProductionPreview { .init(files: 1, folders: 0, logicalBytes: layout.outputByteCount, longestPathBytes: 0) }

    func validate(check: @Sendable () throws -> Void) throws {
        try check()
        try directory.validate()
        try source.validate(check: check) { try requireSource($0, check: check) }
    }

    private func requireSource(_ descriptor: Int32, check: @Sendable () throws -> Void) throws {
        guard try ResidentLocalFileSource.plainDataProtection(descriptor) == protection,
              try checkingLayout(descriptor, source.byteCount, check) == layout else {
            throw FileOperationFailure.sourceChanged
        }
    }

    func requirePrivateOutputProtection(_ descriptor: Int32) throws {
        try requirePrivateImageProtection(descriptor, preservingProvenance: protection.provenance != nil)
    }

    func verifyStagedImage(in parent: DirectoryAnchor, expecting identity: EntrySnapshot,
                           check: @Sendable () throws -> Void) throws {
        guard let checkingReadOnlyOutput else { return }
        try verifyReadOnlyStagedImage(in: parent, expecting: identity, check: check) {
            try checkingReadOnlyOutput($0, layout.outputByteCount, check)
        }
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
        try directory.validate()
        let length = layout.outputByteCount, placement = layout.copiedOutputRange
        let authored = layout.authoredAPFSVolume
        let digest = try source.withRegularFile(check: check) { input -> Data in
            try requireSource(input, check: check)
            if let authored {
                try authored.create(in: descriptor, outputBytes: length, comparing: empty,
                    preservingProvenance: protection.provenance != nil, check: check)
            } else if ftruncate(descriptor, off_t(length)) != 0 { throw posixFailure() }
            // Write the separate map extents before streaming the input bytes.
            for replacement in layout.replacements where !placement.contains(replacement.offset) {
                try writeImageChunk(replacement.bytes, to: descriptor, at: replacement.offset, check: check)
            }
            let blank = Data(count: 64 << 10)
            var offset: UInt64 = 0, hash = SHA256()
            // Check the original payload separately when this copy edits it.
            let editsPayload = layout.partitionSource != nil || layout.replacements.contains { placement.contains($0.offset) }
            var originalHash: SHA256? = layout.sourcePayloadIntegrity != nil && editsPayload ? SHA256() : nil
            while offset < length {
                try check()
                let inSource = placement.contains(offset)
                var end = offset < placement.lowerBound ? placement.lowerBound : inSource ? placement.upperBound : length
                let inAuthoredVolume = authored?.extent.contains(offset) == true
                if let authored {
                    if offset < authored.extent.lowerBound { end = min(end, authored.extent.lowerBound) }
                    else if inAuthoredVolume { end = min(end, authored.extent.upperBound) }
                }
                let limit = Int(min(end - offset, UInt64(blank.count)))
                let willDiscard = layout.discardedSource.map { $0.lowerBound <= offset && offset + UInt64(limit) <= $0.upperBound } == true
                // A checked DMG digest covers every original guest byte, even
                // when this output drops or replaces the selected partition.
                var chunk = inSource && (!willDiscard || originalHash != nil)
                    ? try layout.readSource(at: offset, count: limit, observingOriginal: { originalHash?.update(data: $0) }) {
                        try readImageChunk(input, at: $0, count: $1, check: check)
                    }
                    : Data(count: limit)
                guard layout.preservesBlankSource(chunk, at: offset, zeros: blank) else { throw FileOperationFailure.sourceChanged }
                if inAuthoredVolume {
                    chunk = try readImageChunk(descriptor, at: offset, count: limit, check: check)
                } else {
                    guard layout.apply(to: &chunk, startingAt: offset) else { throw FileOperationFailure.sourceChanged }
                    if inSource && chunk != blank.prefix(limit) {
                        try writeImageChunk(chunk, to: descriptor, at: offset, check: check)
                    }
                }
                hash.update(data: chunk)
                offset += UInt64(limit)
                if offset == placement.upperBound, let expected = layout.sourcePayloadIntegrity {
                    let actual = Data((originalHash ?? hash).finalize())
                    guard actual == expected.sha256 else { throw FileOperationFailure.sourceChanged }
                }
                progress(UInt64(limit), 0)
            }
            // The stream cannot check omitted bytes.
            switch layout.partitionSource {
            case .trimEmptyTail, .trimVolumeTail, .trimExFATVolumeTail, .growExFATVolumeData, .resizeAppleMapMedia:
                try layout.checkBlankSource(input, check: check)
            case .resizePartition(let change) where change.relocating != nil:
                try layout.checkBlankSource(input, check: check)
            default: break
            }
            try requireSource(input, check: check)
            return Data(hash.finalize())
        }
        try requirePrivateOutputProtection(descriptor)
        let image = try EntrySnapshot(fd: descriptor)
        guard image.sameObject(as: empty), image.size == Int64(length), image.mode == empty.mode,
              fstat(descriptor, &info) == 0, info.st_flags == 0 else { throw FileOperationFailure.destinationChanged }
        if let checkingOutput {
            try checkingOutput(descriptor, length, check)
            guard try EntrySnapshot(fd: descriptor) == image else { throw FileOperationFailure.destinationChanged }
        }
        progress(0, 1)
        return .init(relative: "", device: image.device, inode: image.inode, kind: image.type,
            birthSeconds: image.birthSeconds, birthNanoseconds: image.birthNanos,
            changedSeconds: image.changedSeconds, changedNanoseconds: image.changedNanos,
            size: image.size, contentSHA256: digest)
    }
}

internal func readImageChunk(_ descriptor: Int32, at offset: UInt64, count: Int, check: () throws -> Void) throws -> Data {
    var bytes = Data(count: count), consumed = 0
    while consumed < count {
        try check()
        let read = bytes.withUnsafeMutableBytes { buffer in
            pread(descriptor, buffer.baseAddress?.advanced(by: consumed), count - consumed, off_t(offset) + off_t(consumed))
        }
        if read < 0, errno == EINTR { continue }
        guard read > 0 else { throw FileOperationFailure.sourceChanged }
        consumed += read
    }
    return bytes
}

internal func writeImageChunk(_ bytes: Data, to descriptor: Int32, at offset: UInt64, check: () throws -> Void) throws {
    var written = 0
    while written < bytes.count {
        try check()
        let count = bytes.withUnsafeBytes { buffer in
            pwrite(descriptor, buffer.baseAddress?.advanced(by: written), bytes.count - written, off_t(offset) + off_t(written))
        }
        if count < 0, errno == EINTR { continue }
        guard count > 0 else { throw posixFailure(count == 0 ? EIO : errno) }
        written += count
    }
}
