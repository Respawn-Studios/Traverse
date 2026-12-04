import CryptoKit
@_spi(ApplicationOwnership) @testable import DiskImages
import ExplorerCore
import Foundation
import Testing
@_spi(ApplicationOwnership) import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

struct DetachedExt4ResizeTests {
    enum Scenario: Sendable, CaseIterable { case grow, shrink, occupied, nonzeroTail, changedBitmap }

    @Test(arguments: Scenario.allCases)
    func resizesOneCheckedExt4GroupWithTheSameFileBlocks(_ scenario: Scenario) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let engine = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("History"))
        let payload = directory.appendingPathComponent("Keep.txt")
        let empty = directory.appendingPathComponent("Empty.txt")
        let bytes = Data(repeating: 0xae, count: 5_179)
        try bytes.write(to: payload, options: .withoutOverwriting)
        try Data().write(to: empty, options: .withoutOverwriting)
        let files = LocalFileSystem()
        let entries = try await files.boundedEntries(in: directory, within: directory).entries
        let selected = try [empty, payload].map { url in try #require(entries.first { $0.url == url }) }
        let originalSize = BlankDiskImageOptions.Size.minimumMiB
        let size = try #require(BlankDiskImageOptions.Size(rawValue: originalSize))
        let options = BlankDiskImageOptions(layout: .volumeExt4, size: size, volumeLabel: "Checked ext4", trailingUnallocatedMiB: 0)
        let selection = try await engine.observeSelection([directory, empty, payload], preventingMaterialization: true)
        let original = try await engine.prepareBlankDiskImage(options, named: "Original.img", in: directory,
            observing: selection, including: selected, chosenCloudRoots: [])
        #expect(await engine.performReceivedFile(original).result.disposition == .succeeded)
        let source = original.destination
        let copy = directory.appendingPathComponent("Resized.img")
        let marker = Data("Keep the existing destination".utf8)
        if scenario == .nonzeroTail || scenario == .changedBitmap {
            let file = try FileHandle(forWritingTo: source)
            defer { try? file.close() }
            try file.seek(toOffset: scenario == .nonzeroTail ? 20 << 20 : 8_192 + 200)
            try file.write(contentsOf: Data([0xa3]))
        } else if scenario == .occupied { try marker.write(to: copy, options: .withoutOverwriting) }
        let row = try #require(try await files.boundedEntries(in: directory, within: directory).entries.first { $0.url == source })
        let initial = try Data(contentsOf: source, options: .mappedIfSafe)
        let digest = SHA256.hash(data: initial)
        if scenario == .changedBitmap {
            await #expect(throws: FileOperationFailure.unsupported) {
                try await RawDiskImageLayout.inspectExt4VolumeResize(row, excluding: [])
            }
            #expect(!FileManager.default.fileExists(atPath: copy.path))
            return
        }
        let resize = try await RawDiskImageLayout.inspectExt4VolumeResize(row, excluding: [])
        #expect(resize.fileCount == 2 && resize.sizesMiB == 16...128)
        let expected = try await engine.observeSelection([directory, source], preventingMaterialization: true)
        let requested = scenario == .grow ? 128 : 16
        await #expect(throws: FileOperationFailure.invalidRequest) {
            try await resize.prepareCopy(of: row, sizeMiB: originalSize, named: "Unchanged.img", observing: expected,
                excluding: [], using: engine)
        }
        if scenario == .nonzeroTail || scenario == .occupied {
            await #expect(throws: scenario == .nonzeroTail ? FileOperationFailure.sourceChanged : FileOperationFailure.conflict) {
                try await resize.prepareCopy(of: row, sizeMiB: requested, named: copy.lastPathComponent,
                    observing: expected, excluding: [], using: engine)
            }
            if scenario == .occupied { #expect(try Data(contentsOf: copy) == marker) }
            else { #expect(!FileManager.default.fileExists(atPath: copy.path)) }
            #expect(try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == digest)
            return
        }
        let plan = try await resize.prepareCopy(of: row, sizeMiB: requested, named: copy.lastPathComponent,
            observing: expected, excluding: [], using: engine)
        let result = await engine.performReceivedFile(plan)
        #expect(result.result.disposition == .succeeded)
        let targetRow = try #require(try await files.boundedEntries(in: directory, within: directory).entries.first { $0.url == copy })
        let before = try await RawDiskImageLayout.inspect(row, excluding: [])
        let after = try await RawDiskImageLayout.inspect(targetRow, excluding: [])
        let old = try #require(before.partitions.first?.ext4Superblock)
        let new = try #require(after.partitions.first?.ext4Superblock)
        let data = try Data(contentsOf: copy, options: .mappedIfSafe)
        let shared = min(initial.count, data.count)
        let metadataEnd = 3 * 4_096
        #expect(data.count == requested << 20 && after.scheme == .volumeOnly && new.uuid == old.uuid && new.volumeLabel == old.volumeLabel)
        #expect(new.capacity - new.reportedFreeBytes == old.capacity - old.reportedFreeBytes)
        #expect(data[metadataEnd..<shared] == initial[metadataEnd..<shared])
        #expect(data[shared...].allSatisfy { $0 == 0 })
        #expect(data.range(of: bytes)?.lowerBound == initial.range(of: bytes)?.lowerBound)
        #expect(try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == digest)
        let cold = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("History"))
        let record = try #require(result.recordID)
        #expect(await cold.undo(recordID: record).result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        #expect(try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == digest)
    }

    @Test func refusesExt4GrowthAcrossTheNextPartitionAndKeepsItDuringShrink() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let engine = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("History"))
        let files = LocalFileSystem()
        func row(at url: URL) async throws -> FileEntry {
            try #require(try await files.boundedEntries(in: directory, within: directory).entries.first { $0.url == url })
        }
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 160))
        let seed = try await engine.prepareBlankDiskImage(.init(layout: .mbrExt4, size: size, volumeLabel: "One", trailingUnallocatedMiB: 92),
            named: "First.img", in: directory, observing: try await engine.observeSelection([directory], preventingMaterialization: true),
            including: [], chosenCloudRoots: [])
        try #require(await engine.performReceivedFile(seed).result.disposition == .succeeded)
        let seedRow = try await row(at: seed.destination)
        let addition = try await RawDiskImageLayout.inspectPartitionAddition(seedRow, excluding: [])
        let space = try #require(addition.spaces.first { addition.sizes(for: .fat16, in: $0)?.contains(64) == true })
        let neighbor = try await addition.prepareCopy(of: seedRow, in: space, format: .fat16, label: "NEIGHBOR", sizeMiB: 64,
            named: "Neighbor.img", observing: try await engine.observeSelection([directory, seed.destination], preventingMaterialization: true),
            excluding: [], using: engine)
        try #require(await engine.performReceivedFile(neighbor).result.disposition == .succeeded)
        let selected = try await row(at: neighbor.destination)
        let original = try await RawDiskImageLayout.inspect(selected, excluding: [])
        let first = try #require(original.partitions.first { $0.kind == .linuxData })
        let second = try #require(original.partitions.first { $0.id != first.id })
        try #require(first.bytes.upperBound == second.bytes.lowerBound)
        await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
            try await RawDiskImageLayout.inspectPartitionResize(selected, format: .ext4, direction: .grow, excluding: [])
        }
        let shrink = try await RawDiskImageLayout.inspectPartitionResize(selected, format: .ext4, direction: .shrink, excluding: [])
        let output = try await shrink.prepareCopy(of: selected, partition: first.id, sizeMiB: 32, named: "Shrunk.img",
            observing: try await engine.observeSelection([directory, neighbor.destination], preventingMaterialization: true),
            excluding: [], using: engine)
        try #require(await engine.performReceivedFile(output).result.disposition == .succeeded)
        let checked = try await RawDiskImageLayout.inspect(try await row(at: output.destination), excluding: [])
        let resized = try #require(checked.partitions.first { $0.id == first.id })
        #expect(checked.byteCount == original.byteCount && checked.partitions.last == second)
        #expect(resized.ext4Superblock?.capacity == 32 << 20 && resized.ext4Superblock?.uuid == first.ext4Superblock?.uuid)
        let before = try Data(contentsOf: neighbor.destination, options: .mappedIfSafe)
        let after = try Data(contentsOf: output.destination, options: .mappedIfSafe)
        let neighborBytes = Int(second.bytes.lowerBound)..<Int(second.bytes.upperBound)
        #expect(after[neighborBytes] == before[neighborBytes])
    }

    enum VirtualDiskResize: Sendable, CaseIterable {
        case shrinkVHDXExFAT, shrinkQCOW2FAT32, shrinkQCOW2Ext4, growQCOW2Ext4, shrinkVHDFAT32, growVHDExt4
        case growVHDXExFAT, growQCOW2FAT32, growVHDFAT32

        var grows: Bool {
            switch self {
            case .growVHDXExFAT, .growQCOW2FAT32, .growVHDFAT32, .growQCOW2Ext4, .growVHDExt4: true
            default: false
            }
        }
    }

    @Test(arguments: VirtualDiskResize.allCases)
    func resizesOnlyTheCheckedPartitionInsideAVirtualDisk(_ variant: VirtualDiskResize) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = root.appendingPathComponent("History")
        let engine = RecoverableFileOperations(journalDirectory: journal)
        let payload = root.appendingPathComponent("KEEP.TXT")
        let file = Data("Retain these generated partition bytes.\n".utf8)
        try file.write(to: payload, options: .withoutOverwriting)
        func row(_ url: URL) async throws -> FileEntry {
            try #require(try await LocalFileSystem().boundedEntries(in: root, within: root).entries.first { $0.url == url })
        }
        func selection(_ url: URL) async throws -> FileOperationSelection {
            try await engine.observeSelection([root, url], preventingMaterialization: true)
        }
        let format: RawDiskImageLayout.PartitionResize.Format = switch variant {
        case .shrinkVHDXExFAT, .growVHDXExFAT: .exFAT
        case .shrinkQCOW2FAT32, .shrinkVHDFAT32, .growQCOW2FAT32, .growVHDFAT32: .fat32
        case .shrinkQCOW2Ext4, .growQCOW2Ext4, .growVHDExt4: .ext4
        }
        let layout: BlankDiskImageOptions.Layout = switch format {
        case .exFAT: .guidExFAT
        case .fat16: .guidFAT16
        case .fat32: .guidFAT32
        case .ext4: .mbrExt4
        }
        let fourKiB = variant == .shrinkVHDXExFAT || variant == .growVHDXExFAT
        let fixedVHD = variant == .shrinkVHDFAT32 || variant == .growVHDExt4 || variant == .growVHDFAT32
        let size = try #require(BlankDiskImageOptions.Size(rawValue: format == .fat32 ? 128 : 160))
        let seed = try await engine.prepareBlankDiskImage(.init(layout: layout, size: size, volumeLabel: "KEPT",
            trailingUnallocatedMiB: format == .ext4 ? 92 : 48, logicalSectorSize: fourKiB ? .fourKiB : .bytes512),
            named: "Guest.img", in: root, observing: selection(payload), including: [try await row(payload)], chosenCloudRoots: [])
        try #require(await engine.performReceivedFile(seed).result.disposition == .succeeded)
        let raw = try await row(seed.destination)
        let reference = try #require(try? await RawDiskImageLayout.inspect(raw, excluding: []), "Inspect the generated guest layout")
        let first = try #require(reference.partitions.first)
        let captured = try await selection(raw.url)
        let wrapper: ReceivedFilePlan
        if fixedVHD {
            let wrap = try await RawDiskImageLayout.inspectFixedVHDConversion(raw, excluding: [])
            wrapper = try await wrap.prepareCopy(of: raw, named: "Guest.vhd", observing: captured, excluding: [], using: engine)
        } else if fourKiB {
            let wrap = try await VHDXDiskImage.inspectFixedCopy(raw, excluding: [])
            wrapper = try await wrap.prepareCopy(of: raw, named: "Guest.vhdx", observing: captured, excluding: [], using: engine)
        } else {
            let wrap = try #require(try? await QCOW2Conversion.inspect(raw, excluding: []), "Inspect the guest before wrapping")
            wrapper = try await wrap.prepareCopy(of: raw, named: "Guest.qcow2", observing: captured, excluding: [], using: engine)
        }
        try #require(await engine.performReceivedFile(wrapper).result.disposition == .succeeded)
        let source = try await row(wrapper.destination)
        let originalContainer = try Data(contentsOf: source.url, options: .mappedIfSafe)
        let originalDigest = SHA256.hash(data: originalContainer)
        let direction: RawDiskImageLayout.ExFATVolumeResize.Direction = variant.grows ? .grow : .shrink
        let originalOffer = try #require(try? await RawDiskImageLayout.inspectPartitionResize(raw, format: format,
            direction: direction, excluding: []), "Inspect the raw guest resize")
        let resize = try #require(try? await RawDiskImageLayout.inspectPartitionResize(source, format: format, direction: direction,
            excluding: []), "Inspect the virtual disk resize")
        let choice = try #require(resize.choices.first)
        #expect(choice.sizesMiB == originalOffer.choices.first?.sizesMiB && resize.isFixedVHD == fixedVHD)
        let proposed = direction == .grow ? choice.sizesMiB.lowerBound + 4 : choice.sizesMiB.upperBound - 1
        let end = first.bytes.lowerBound + (UInt64(proposed) << 20)
        try #require(choice.sizesMiB.contains(proposed) && choice.partition == first)
        let output = try await resize.prepareCopy(of: source, partition: first.id, sizeMiB: proposed, named: fixedVHD ? "Result.vhd" : "Result.img",
            observing: selection(source.url), excluding: [], using: engine)
        let result = await engine.performReceivedFile(output)
        try #require(result.result.disposition == .succeeded)
        let complete = try await RawDiskImageLayout.inspect(try await row(output.destination), excluding: [])
        let resized = try #require(complete.partitions.first)
        let before = try Data(contentsOf: raw.url, options: .mappedIfSafe)
        let after = try Data(contentsOf: output.destination, options: .mappedIfSafe)
        if fixedVHD {
            #expect(after.count == before.count + 512 && after.suffix(512).elementsEqual(originalContainer.suffix(512)))
        }
        let preservedPrefix = (format == .ext4 ? 512 : 2 * (fourKiB ? 4_096 : 512) + 16_384)..<Int(first.bytes.lowerBound)
        let preservedSuffix = Int(max(first.bytes.upperBound, end))..<(before.count - (format == .ext4 ? 0 : (fourKiB ? 4_096 : 512) + 16_384))
        #expect(complete.scheme == reference.scheme && complete.byteCount == reference.byteCount)
        #expect(resized.guidEntry == first.guidEntry && resized.bytes == first.bytes.lowerBound..<end)
        #expect(after[preservedPrefix] == before[preservedPrefix] && after[preservedSuffix] == before[preservedSuffix])
        #expect(after.range(of: file, in: Int(resized.bytes.lowerBound)..<Int(end)) != nil)
        let record = try #require(result.recordID)
        let cold = RecoverableFileOperations(journalDirectory: journal)
        #expect(await cold.undo(recordID: record).result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: output.destination.path))
        #expect(try SHA256.hash(data: Data(contentsOf: source.url, options: .mappedIfSafe)) == originalDigest)
    }

    @Test func virtualDiskPartitionResizeRefusesOtherPrimaryRecordsAndFooterPatches() throws {
        let capacity: UInt64 = 160 << 20
        let old: Range<UInt64> = (1 << 20)..<(65 << 20), end: UInt64 = 33 << 20
        var empty = Data(count: 512)
        empty.replaceSubrange(510..<512, with: [0x55, 0xaa])
        let sector = try DiskImageCopyLayout.insertPrimaryMBRPartition(.ext4, at: old, slot: 1, in: empty).bytes
        let map = try DiskImageCopyLayout.resizePrimaryMBRPartition(old, endingAt: end, slot: 1, in: sector)
        let volume: [DiskImageCopyLayout.Replacement] = [(1024, 1024), (4096, 4096), (8192, 4096)].map { offset, size in
            .init(offset: old.lowerBound + UInt64(offset), bytes: Data(count: size))
        }
        let mapping = DiskImageCopyLayout(virtualBytes: capacity, blockBytes: 1 << 20, backingOffsets: .init(repeating: nil, count: 160))
        let source = DiskImageCopyLayout.PartitionVolumeResize(format: .ext4, table: .primaryMBR, sector: 512, original: old, end: end)
        let accepted = DiskImageCopyLayout(range: 0..<capacity, replacements: [map] + volume, partitionSource: .resizePartition(source))
        _ = try mapping.applyingMappedPartitionEdit(accepted)
        _ = try accepted.retainingFixedVHDFooter(after: capacity)
        var other = map.bytes
        other[466] = 0x0c
        let collateral = DiskImageCopyLayout.Replacement(offset: 0, expecting: sector, bytes: other)
        #expect(throws: FileOperationFailure.invalidRequest) {
            try mapping.applyingMappedPartitionEdit(.init(range: 0..<capacity, replacements: [collateral] + volume,
                partitionSource: .resizePartition(source)))
        }
        #expect(throws: FileOperationFailure.invalidRequest) {
            try DiskImageCopyLayout(range: 0..<capacity, replacements: [collateral] + volume,
                partitionSource: .resizePartition(source)).retainingFixedVHDFooter(after: capacity)
        }
        #expect(throws: FileOperationFailure.invalidRequest) {
            try DiskImageCopyLayout(range: 0..<capacity, replacements: [map] + volume + [.init(offset: capacity, bytes: Data([0]))],
                partitionSource: .resizePartition(source)).retainingFixedVHDFooter(after: capacity)
        }
    }
}
