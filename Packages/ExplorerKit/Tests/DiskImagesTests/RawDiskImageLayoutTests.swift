import Compression
@_spi(ApplicationOwnership) @testable import ArchiveStorage
@_spi(ApplicationOwnership) @testable import DiskImages
import CryptoKit
import Darwin
import ExplorerCore
import Foundation
import Testing
import zlib
@_spi(ApplicationOwnership) @testable import FileOperations
@_spi(ApplicationOwnership) @testable import LocalStorage

struct RawDiskImageLayoutTests {
    enum PartitionCopyCase: CaseIterable, Sendable { case raw, fixedVHD, replacedSource, lateConflict, fusion }
    enum GUIDRebuildCase: CaseIterable, Sendable {
        case backup512, backup4096, primary512, primary4096, replacedSource, lateConflict
    }

    enum APFSLabelImage: CaseIterable, Sendable {
        case standalone, sensitiveStandalone, guid512, guid4096, fixedVHD, vhdx4096, qcow2, contiguousDMG, compressedDMG
    }

    @Test(arguments: APFSLabelImage.allCases)
    func verifiesAnUpdatedDetachedAPFSLabelWithoutMounting(_ sample: APFSLabelImage) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = root.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
        let scratch = root.appendingPathComponent("APFS Check", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let history = root.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history, prefersPrivateTransferStorage: true)
        let fs = LocalFileSystem()
        let folder = try await engine.observeSelection([files], preventingMaterialization: true)
        let guid = sample != .standalone && sample != .sensitiveStandalone
        let fourKiB = sample == .guid4096 || sample == .vhdx4096
        let caseSensitive = sample == .sensitiveStandalone || fourKiB
        let format: BlankDiskImageOptions.Layout = switch sample {
        case .standalone: .volumeAPFS
        case .sensitiveStandalone: .volumeAPFSCaseSensitive
        case .guid512, .fixedVHD, .qcow2, .contiguousDMG, .compressedDMG: .guidAPFS
        case .guid4096, .vhdx4096: .guidAPFSCaseSensitive
        }
        let options = BlankDiskImageOptions(layout: format, size: try #require(.init(rawValue: guid ? 66 : 64)),
            volumeLabel: "Original", logicalSectorSize: fourKiB ? .fourKiB : .bytes512)
        let blank = try await RawDiskImageLayout.prepareNewAPFSVolume(options, named: "Before.img", in: files,
            observing: folder, excluding: [], using: engine)
        let created = await engine.performReceivedFile(blank)
        try #require(created.result.disposition == .succeeded)
        let before = files.appendingPathComponent("Before.img")
        let after = files.appendingPathComponent(sample == .fixedVHD ? "Renamed.vhd" : "Renamed.img")
        let original = try Data(contentsOf: before, options: .mappedIfSafe)
        let layout = try Self.read(original)
        let originalPartition = try #require(layout.partitions.first)
        let slot = try #require(try RawDiskImageLayout.checkedAPFSVolumeLabelBlock(in: layout, partitionID: originalPartition.id) { offset, count in
            original.subdata(in: Int(offset)..<(Int(offset) + count))
        })
        func row(at url: URL) async throws -> FileEntry {
            try #require(try await fs.boundedEntries(in: files, within: files).entries.first { $0.url == url })
        }
        let raw = try await row(at: before)
        let input: FileEntry
        let sourceFormat: String?
        if sample == .fixedVHD {
            let url = files.appendingPathComponent("Before.vhd")
            let footer = try FixedVHDFooter.make(capacity: UInt64(original.count))
            try (original + footer).write(to: url, options: .withoutOverwriting)
            input = try await row(at: url)
            sourceFormat = nil
        } else if sample == .vhdx4096 || sample == .qcow2 {
            let selection = try await engine.observeSelection([files, before], preventingMaterialization: true)
            let wrap: ReceivedFilePlan
            if sample == .vhdx4096 {
                let writer = try await VHDXDiskImage.inspectFixedCopy(raw, excluding: [])
                wrap = try await writer.prepareCopy(of: raw, named: "Before.vhdx", observing: selection, excluding: [], using: engine)
                sourceFormat = "VHDX"
            } else {
                let writer = try await QCOW2Conversion.inspect(raw, excluding: [])
                wrap = try await writer.prepareCopy(of: raw, named: "Before.qcow2", observing: selection, excluding: [], using: engine)
                sourceFormat = "QCOW2"
            }
            try #require(await engine.performReceivedFile(wrap).result.disposition == .succeeded)
            input = try await row(at: wrap.destination)
        } else if sample == .contiguousDMG || sample == .compressedDMG {
            let wrapped = if sample == .contiguousDMG {
                try original + UDIFImageFooter(guestBytes: UInt64(original.count))
                    .encode(crc: UDIFImageFooter.checksum(original, updating: 0))
            } else {
                try Self.udif(original, firstRunBytes: 16 << 10, checksummed: true, tables: .split)
            }
            let url = files.appendingPathComponent("Before.dmg")
            try wrapped.write(to: url, options: .withoutOverwriting)
            input = try await row(at: url)
            sourceFormat = "DMG"
        } else {
            input = raw; sourceFormat = nil
        }
        let sourceHash = try SHA256.hash(data: Data(contentsOf: input.url, options: .mappedIfSafe))
        if guid {
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
                try await RawDiskImageLayout.inspectVolumeLabels(input, excluding: [])
            }
        }
        let offer = try await RawDiskImageLayout.inspectVolumeLabels(input, excluding: [], apfsVerificationDirectory: guid ? scratch : nil)
        #expect(offer.rawSourceFormat == sourceFormat && offer.isFixedVHD == (sample == .fixedVHD))
        let partition = try #require(offer.partitions.first)
        #expect(offer.currentName(for: partition) == "Original")
        #expect(partition.guidEntry?.name == (guid ? "Original" : nil))
        #expect(offer.format(for: partition) == (caseSensitive ? .apfsCaseSensitive : .apfs))
        #expect(offer.volumeName(String(repeating: "é", count: 33), for: partition.id) == nil)
        #expect(offer.volumeName("Parent/Child", for: partition.id) == nil)
        let selection = try await engine.observeSelection([files, input.url], preventingMaterialization: true)
        let plan = try await offer.prepareCopy(of: input, partition: partition.id, label: "Renamed ✅", named: after.lastPathComponent,
            observing: selection, excluding: [], using: engine)
        let published = await engine.performReceivedFile(plan)
        try #require(published.result.disposition == .succeeded)
        let publishedBytes = try Data(contentsOf: after, options: .mappedIfSafe)
        let modified: Data
        if sample == .fixedVHD {
            let currentSource = try Data(contentsOf: input.url, options: .mappedIfSafe)
            #expect(publishedBytes.count == currentSource.count
                && publishedBytes.suffix(FixedVHDFooter.size) == currentSource.suffix(FixedVHDFooter.size))
            let checked = try await RawDiskImageLayout.inspectVolumeLabels(try await row(at: after), excluding: [],
                apfsVerificationDirectory: scratch)
            #expect(checked.isFixedVHD && checked.partitions.first.map(checked.currentName(for:)) == "Renamed ✅")
            modified = Data(publishedBytes.dropLast(FixedVHDFooter.size))
        } else { modified = publishedBytes }
        let result = try Self.read(modified)
        #expect(result.scheme == (guid ? .guid : .volumeOnly))
        #expect(result.logicalSectorBytes == layout.logicalSectorBytes && result.diskGUID == layout.diskGUID)
        #expect(result.partitions.first?.guidEntry == partition.guidEntry)
        #expect(result.partitions.first?.apfsHeader?.uuid == layout.partitions.first?.apfsHeader?.uuid)
        #expect(result.partitions.first?.apfsHeader?.volumes?.first?.name == "Renamed ✅")
        let offset = Int(slot.offset)
        #expect(modified[..<offset] == original[..<offset])
        #expect(modified[(offset + slot.bytes.count)...] == original[(offset + slot.bytes.count)...])
        #expect(modified[(offset + 8)..<(offset + 256)] == original[(offset + 8)..<(offset + 256)])
        #expect(modified[(offset + 264)..<(offset + 320)] == original[(offset + 264)..<(offset + 320)])
        #expect(modified[(offset + 960)..<(offset + slot.bytes.count)] == original[(offset + 960)..<(offset + slot.bytes.count)])
        let undone = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(published.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: after.path))
        #expect(try Data(contentsOf: before) == original)
        #expect(try SHA256.hash(data: Data(contentsOf: input.url, options: .mappedIfSafe)) == sourceHash)
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
    }

    @Test func renamesTheSelectedAPFSPartitionAlongsideExFATInADetachedCopy() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = root.appendingPathComponent("Files", isDirectory: true)
        let scratch = root.appendingPathComponent("APFS Check", isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let history = root.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let filesystem = LocalFileSystem()
        func row(for url: URL) async throws -> FileEntry {
            try #require(try await filesystem.boundedEntries(in: files, within: files).entries.first { $0.url == url })
        }
        let options = BlankDiskImageOptions(layout: .guidExFAT, size: try #require(.init(rawValue: 144)),
            volumeLabel: "Neighbor", trailingUnallocatedMiB: 72, logicalSectorSize: .fourKiB)
        let seed = try await engine.prepareBlankDiskImage(options, named: "Seed.img", in: files,
            observing: engine.observeSelection([files], preventingMaterialization: true), chosenCloudRoots: [])
        try #require(await engine.performReceivedFile(seed).result.disposition == .succeeded)
        let prior = try await row(for: seed.destination)
        let offer = try await RawDiskImageLayout.inspectPartitionAddition(prior, excluding: [])
        let space = try #require(offer.spaces.first)
        let addition = try await offer.prepareCopy(of: prior, in: space, format: .apfs, label: "Original", sizeMiB: 64,
            named: "Mixed.img", observing: engine.observeSelection([files, prior.url], preventingMaterialization: true), excluding: [], using: engine)
        try #require(await engine.performReceivedFile(addition).result.disposition == .succeeded)
        let source = try await row(for: addition.destination)
        let initial = try Data(contentsOf: source.url, options: .mappedIfSafe)
        let before = try Self.read(initial)
        try #require(before.partitions.count == 2 && before.partitions.first?.exFATBootRecord != nil)
        let withoutScratch = try await RawDiskImageLayout.inspectVolumeLabels(source, excluding: [])
        #expect(withoutScratch.partitions.map { withoutScratch.currentName(for: $0) } == ["Neighbor"])
        let editable = try await RawDiskImageLayout.inspectVolumeLabels(source, excluding: [], apfsVerificationDirectory: scratch)
        #expect(editable.partitions.map { editable.currentName(for: $0) } == ["Neighbor", "Original"])
        let target = try #require(editable.partitions.last)
        let slot = try #require(try RawDiskImageLayout.checkedAPFSVolumeLabelBlock(in: before, partitionID: target.id) { offset, count in
            initial.subdata(in: Int(offset)..<(Int(offset) + count))
        })
        try #require(slot.offset >= target.bytes.lowerBound && slot.offset + UInt64(slot.bytes.count) <= target.bytes.upperBound)
        let selected = try await engine.observeSelection([files, source.url], preventingMaterialization: true)
        await #expect(throws: FileOperationFailure.invalidRequest) {
            try await withoutScratch.prepareCopy(of: source, partition: target.id, label: "Renamed", named: "Refused.img",
                observing: selected, excluding: [], using: engine)
        }
        let rename = try await editable.prepareCopy(of: source, partition: target.id, label: "Renamed", named: "Separate.img",
            observing: selected, excluding: [], using: engine)
        let changed = await engine.performReceivedFile(rename)
        try #require(changed.result.disposition == .succeeded)
        let bytes = try Data(contentsOf: rename.destination, options: .mappedIfSafe)
        let after = try Self.read(bytes)
        #expect(after.partitions.first == before.partitions.first && after.diskGUID == before.diskGUID)
        #expect(after.partitions.last?.guidEntry == target.guidEntry && after.partitions.last?.apfsHeader?.volumes?.first?.name == "Renamed")
        let offset = Int(slot.offset)
        #expect(bytes[..<offset] == initial[..<offset] && bytes[(offset + slot.bytes.count)...] == initial[(offset + slot.bytes.count)...])
        let undone = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(changed.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: rename.destination.path))
        #expect(try Data(contentsOf: source.url) == initial)
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
    }

    @Test func detachedImageStagesInProtectedAppStateThroughColdUndo() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = root.appendingPathComponent("Files", isDirectory: true)
        let state = root.appendingPathComponent("App State", isDirectory: true)
        for directory in [files, state] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false) }
        let history = state.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history, protecting: [state], prefersPrivateTransferStorage: true)
        let folder = try await engine.observeSelection([files], preventingMaterialization: true)
        let options = BlankDiskImageOptions(layout: .guid, size: try #require(.init(rawValue: 64)))
        let plan = try await engine.prepareBlankDiskImage(options, named: "Empty.img", in: files, observing: folder, chosenCloudRoots: [])
        let published = await engine.performReceivedFile(plan)
        #expect(published.result.disposition == .succeeded)
        let id = try #require(published.recordID)
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.path) == ["Empty.img"])
        let record = try #require(try OperationJournal(history).inspectRecord(id))
        #expect(record.areas.first?.url.deletingLastPathComponent().path == PrivateTransferStorage.url(for: history).path)
        let cold = RecoverableFileOperations(journalDirectory: history, protecting: [state])
        let access = try #require(try await cold.undoAccessRequirement(recordID: id))
        #expect(access.directory.path == files.path)
        #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.path).isEmpty)
    }

    @Test(arguments: [BlankDiskImageOptions.Layout.volumeExt4, .guidExt4, .mbrExt4])
    func authorsChecksummedDetachedExt4WithExactSelectedData(_ layout: BlankDiskImageOptions.Layout) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Files", isDirectory: true)
        let history = root.appendingPathComponent("History", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let payloads = ["Empty.txt": Data(), "Résumé.txt": Data(repeating: 0xa6, count: 5_931)]
        let inputs = try payloads.map { name, bytes in
            let url = directory.appendingPathComponent(name)
            try bytes.write(to: url, options: .withoutOverwriting)
            return url
        }
        let engine = RecoverableFileOperations(journalDirectory: history)
        let listed = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
        let selected = try inputs.map { url in try #require(listed.first { $0.url == url }) }
        let observation = try await engine.observeSelection([directory] + inputs, preventingMaterialization: true)
        let size = try #require(BlankDiskImageOptions.Size(rawValue: layout == .volumeExt4 ? 64 : 160))
        let options = BlankDiskImageOptions(layout: layout, size: size, volumeLabel: "Checked Linux",
            trailingUnallocatedMiB: layout == .guidExt4 ? 8 : 0)
        let plan = try await engine.prepareBlankDiskImage(options, named: "Linux.img", in: directory,
            observing: observation, including: selected, chosenCloudRoots: [])
        let created = await engine.performReceivedFile(plan)
        #expect(created.result.disposition == .succeeded)
        let refreshed = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
        let inspected = try await RawDiskImageLayout.inspect(try #require(refreshed.first { $0.url == plan.destination }), excluding: [])
        #expect(inspected.scheme == (layout == .volumeExt4 ? .volumeOnly : layout == .guidExt4 ? .guid : .masterBootRecord))
        let partition = try #require(inspected.partitions.first)
        let volume = try #require(partition.ext4Superblock)
        let block = volume.blockBytes, start = partition.bytes.lowerBound
        #expect(volume.volumeLabel == "Checked Linux" && volume.capacity == UInt64(partition.bytes.count)
            && volume.uuid != nil && !volume.reportsJournal && !volume.needsJournalRecovery && block == 4_096)
        #expect(volume.capacity == options.volumeCapacities?.first)
        let file = try FileHandle(forReadingFrom: plan.destination)
        defer { try? file.close() }
        func read(_ offset: Int, _ count: Int) throws -> Data {
            try file.seek(toOffset: start + UInt64(offset))
            let bytes = try #require(try file.read(upToCount: count))
            try #require(bytes.count == count)
            return bytes
        }
        func little<T: FixedWidthInteger>(_ bytes: Data, _ at: Int, _: T.Type) -> Int {
            Int(bytes.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: at, as: T.self)) })
        }
        let header = try read(1_024, 1_024), descriptors = try read(block, block)
        let inodeTable = little(descriptors, 8, UInt32.self)
        let rootInode = try read(inodeTable * block + 256, 256)
        let names = try read(little(rootInode, 60, UInt32.self) * block, block)
        let allocation = try read(little(descriptors, 0, UInt32.self) * block, block)
        var offset = 0, seen: [String] = []
        while offset < block - 12 {
            let inodeNumber = little(names, offset, UInt32.self)
            let recordBytes = little(names, offset + 4, UInt16.self)
            try #require(recordBytes >= 12 && offset + recordBytes <= block - 12)
            let count = Int(names[offset + 6]), first = offset + 8
            let name = String(decoding: names[first..<(first + count)], as: UTF8.self)
            offset += recordBytes
            if inodeNumber == 2 { continue }
            let expected = try #require(payloads[name])
            let inode = try read(inodeTable * block + (inodeNumber - 1) * 256, 256)
            #expect(little(inode, 0, UInt16.self) == 0o100600)
            #expect(little(inode, 4, UInt32.self) == expected.count)
            #expect(little(inode, 40, UInt16.self) == 0xf30a)
            let length = little(inode, 56, UInt16.self), firstData = little(inode, 60, UInt32.self)
            #expect(length == (expected.count + block - 1) / block)
            if length > 0 {
                #expect(try read(firstData * block, expected.count) == expected)
                #expect((firstData..<(firstData + length)).allSatisfy { allocation[$0 / 8] & (1 << ($0 % 8)) != 0 })
            }
            seen.append(name)
        }
        #expect(seen == ["Empty.txt", "Résumé.txt"])
        if layout != .volumeExt4 {
            let secondGroup = 32_768 * block
            let backup = try read(secondGroup, 1_024)
            #expect(backup[0x68..<0x78] == header[0x68..<0x78] && little(backup, 0x5a, UInt16.self) == 1)
            #expect(try read(secondGroup + block, block) == descriptors)
        }
        let undo = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(created.recordID))
        #expect(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
        for url in inputs { #expect(try Data(contentsOf: url) == payloads[url.lastPathComponent]) }
    }

    @Test(arguments: [BlankDiskImageOptions.Layout.guid, .guidExt4, .guidHFSPlus, .guidHFSX])
    func createsFourKiBRawGUIDImagesWithCheckedEditableGeometry(_ layout: BlankDiskImageOptions.Layout) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = root.appendingPathComponent("Files", isDirectory: true), history = root.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let folder = try await engine.observeSelection([files], preventingMaterialization: true)
        let size = try #require(BlankDiskImageOptions.Size(rawValue: layout == .guid ? 64 : 130))
        let options = BlankDiskImageOptions(layout: layout, size: size, volumeLabel: "Raw Sector QA",
            trailingUnallocatedMiB: layout == .guid ? 0 : 64, logicalSectorSize: .fourKiB)
        let plan = try await engine.prepareBlankDiskImage(options, named: "Raw Four KiB.img", in: files,
            observing: folder, chosenCloudRoots: [])
        let created = await engine.performReceivedFile(plan)
        #expect(created.result.disposition == .succeeded)
        let listing = try await LocalFileSystem().boundedEntries(in: files, within: files)
        let row = try #require(listing.entries.first { $0.url == plan.destination })
        let image = try await RawDiskImageLayout.inspect(row, excluding: [])
        #expect(image.imageFormat == .raw && image.scheme == .guid && image.logicalSectorBytes == 4_096)
        #expect(image.byteCount == UInt64(size.rawValue) << 20)
        #expect(image.diskGUID != nil && image.partitions.count == (layout == .guid ? 0 : 1))
        let handle = try FileHandle(forReadingFrom: row.url)
        defer { try? handle.close() }
        let pmbr = try #require(try handle.read(upToCount: 4_096))
        let declaredLBA = pmbr.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 458, as: UInt32.self)) }
        #expect(declaredLBA == UInt32(image.byteCount / 4_096 - 1) && pmbr.dropFirst(512).allSatisfy { $0 == 0 })
        if layout != .guid {
            let partition = try #require(image.partitions.first)
            #expect(partition.bytes == (1 << 20)..<(65 << 20) && options.volumeCapacities?.first == 64 << 20)
            switch layout {
            case .guidExt4: #expect(partition.ext4Superblock?.volumeLabel == "Raw Sector QA")
            case .guidHFSPlus: #expect(partition.hfsVolumeHeader?.format == .hfsPlus)
            case .guidHFSX: #expect(partition.hfsVolumeHeader?.format == .hfsX)
            default: Issue.record("Unexpected populated layout")
            }
            let editing = try await RawDiskImageLayout.inspectEditablePartitions(row, excluding: [])
            let formats: [BlankDiskImageOptions.PartitionFormat] = [.exFAT, .hfsPlus, .hfsX, .ext4, .apfs, .apfsCaseSensitive]
            #expect(editing.partitions == [partition] && editing.formats == formats && editing.formats(for: partition.id) == formats)
        }
        try handle.close()
        let undo = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(created.recordID))
        #expect(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: row.url.path))
    }

    @Test func fourKiBGUIDRequestsRefuseUnsupportedFormatsAndEnvelopesBeforePlanning() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = root.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
        let engine = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("History"))
        let folder = try await engine.observeSelection([files], preventingMaterialization: true)
        let small = try #require(BlankDiskImageOptions.Size(rawValue: 65))
        let insufficientStandalone = try #require(BlankDiskImageOptions.Size(rawValue: 256))
        let insufficientGUID = try #require(BlankDiskImageOptions.Size(rawValue: 258))
        let refused: [(BlankDiskImageOptions, String)] = [
            (.init(layout: .volumeFAT32, size: insufficientStandalone, logicalSectorSize: .fourKiB), "Too Small FAT.img"),
            (.init(layout: .guidFAT32, size: insufficientGUID, logicalSectorSize: .fourKiB), "Too Small FAT GUID.img"),
            (.init(layout: .fat32, size: .large, logicalSectorSize: .fourKiB), "FAT MBR.img"),
            (.init(layout: .guidExFATAndFAT32, size: .large, logicalSectorSize: .fourKiB), "Paired FAT.img"),
            (.init(layout: .appleMapHFSX, size: .small, logicalSectorSize: .fourKiB), "Apple.img"),
            (.init(layout: .guid, size: .small, logicalSectorSize: .fourKiB), "Raw.dmg"),
            (.init(layout: .guid, size: .small, logicalSectorSize: .fourKiB), "Raw.vhd"),
            (.init(layout: .guidExt4, size: small, logicalSectorSize: .fourKiB), "Small.img"),
            (.init(layout: .guidHFSPlus, size: .small, trailingUnallocatedMiB: 63, logicalSectorSize: .fourKiB), "Gap.img"),
        ]
        for (options, name) in refused {
            await #expect(throws: FileOperationFailure.invalidRequest) {
                try await engine.prepareBlankDiskImage(options, named: name, in: files, observing: folder, chosenCloudRoots: [])
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.path).isEmpty)
    }

    @Test(arguments: [BlankDiskImageOptions.Layout.guidExFATAndFAT32, .guidHFSX])
    func reformatsExactAuthoredPartitionExtentsWithoutRounding(_ layout: BlankDiskImageOptions.Layout) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = root.appendingPathComponent("Files", isDirectory: true), history = root.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let folder = try await engine.observeSelection([files], preventingMaterialization: true)
        let paired = layout == .guidExFATAndFAT32
        let size = try #require(BlankDiskImageOptions.Size(rawValue: paired ? 136 : 130))
        let original = try await engine.prepareBlankDiskImage(.init(layout: layout, size: size, volumeLabel: "Earlier",
            secondVolumeLabel: "FAT DATA", firstVolumeSizeMiB: paired ? 64 : nil, trailingUnallocatedMiB: paired ? 4 : 0),
            named: "Before.img", in: files, observing: folder, chosenCloudRoots: [])
        #expect(await engine.performReceivedFile(original).result.disposition == .succeeded)
        let listing = try await LocalFileSystem().boundedEntries(in: files, within: files)
        let source = try #require(listing.entries.first { $0.url == original.destination })
        let before = try await RawDiskImageLayout.inspect(source, excluding: [])
        let partition = try #require(before.partitions.last)
        let length = partition.bytes.upperBound - partition.bytes.lowerBound
        #expect(!length.isMultiple(of: 1 << 20) && length.isMultiple(of: 4_096) == !paired)
        let offer = try await RawDiskImageLayout.inspectEditablePartitions(source, excluding: [])
        #expect(offer.partitions == before.partitions)
        let choices: [BlankDiskImageOptions.PartitionFormat] = paired ? [.exFAT, .fat32, .fat16] : BlankDiskImageOptions.PartitionFormat.allCases
        #expect(offer.formats(for: partition.id) == choices)
        let observed = try await engine.observeSelection([files, source.url], preventingMaterialization: true)
        if paired {
            let first = try #require(before.partitions.first)
            #expect(offer.formats(for: first.id) == BlankDiskImageOptions.PartitionFormat.allCases)
            await #expect(throws: FileOperationFailure.invalidRequest) {
                try await offer.prepareCopy(of: source, partition: partition.id, format: .ext4, label: "Refused", named: "Refused.img",
                    observing: observed, excluding: [], using: engine)
            }
        }
        let sourceBytes = try Data(contentsOf: source.url, options: .mappedIfSafe)
        let sourceDigest = SHA256.hash(data: sourceBytes)
        let decoded = try await offer.prepareCopy(of: source, partition: partition.id, format: paired ? .exFAT : .ext4,
            label: "New Data", named: "After.img", observing: observed, excluding: [], using: engine)
        let result = await engine.performReceivedFile(decoded)
        #expect(result.result.disposition == .succeeded)
        let refreshed = try await LocalFileSystem().boundedEntries(in: files, within: files)
        let output = try #require(refreshed.entries.first { $0.url == decoded.destination })
        let after = try await RawDiskImageLayout.inspect(output, excluding: [])
        let changed = try #require(after.partitions.last)
        #expect(after.diskGUID == before.diskGUID && changed.guidEntry?.identity == partition.guidEntry?.identity)
        #expect(changed.bytes == partition.bytes && (changed.exFATBootRecord?.capacity ?? changed.ext4Superblock?.capacity) == length)
        #expect(after.partitions.dropLast() == before.partitions.dropLast())
        let full = try Data(contentsOf: output.url, options: .mappedIfSafe)
        let preceding = 17_408..<Int(partition.bytes.lowerBound), following = Int(partition.bytes.upperBound)..<(full.count - 16_896)
        #expect(full[preceding] == sourceBytes[preceding] && full[following] == sourceBytes[following])
        let undo = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(result.recordID))
        #expect(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.url.path))
        #expect(SHA256.hash(data: try Data(contentsOf: source.url, options: .mappedIfSafe)) == sourceDigest)
    }

    @Test func ext4ExactExtentRequiresARoomyFinalBlockGroup() {
        let start: UInt64 = 1 << 20, boundary: UInt64 = 128 << 20
        #expect(BlankDiskImageOptions.PartitionFormat.ext4.canCreateEmptyPartition(at: start..<(start + boundary)))
        #expect(!BlankDiskImageOptions.PartitionFormat.ext4.canCreateEmptyPartition(at: start..<(start + boundary + 4_096)))
        #expect(BlankDiskImageOptions.PartitionFormat.hfsX.canCreateEmptyPartition(at: start..<(start + boundary + 4_096)))
    }

    enum FixedVHDPartitionEdit: CaseIterable, Sendable { case add, occupiedGap, format, remove }

    @Test(arguments: FixedVHDPartitionEdit.allCases)
    func editsFixedVHDGuestOnlyAndPreservesTheFooter(_ edit: FixedVHDPartitionEdit) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = root.appendingPathComponent("Files", isDirectory: true), history = root.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let folder = try await engine.observeSelection([files], preventingMaterialization: true)
        let adding = edit == .add || edit == .occupiedGap
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 160))
        let options = BlankDiskImageOptions(layout: adding ? .guidExFAT : .guidExFATAndFAT32, size: size,
            volumeLabel: "Earlier", secondVolumeLabel: "SECOND", firstVolumeSizeMiB: adding ? nil : 64,
            trailingUnallocatedMiB: adding ? 80 : 0)
        let original = try await engine.prepareBlankDiskImage(options, named: "Before.vhd", in: files,
            observing: folder, chosenCloudRoots: [])
        try #require(await engine.performReceivedFile(original).result.disposition == .succeeded)
        if edit == .occupiedGap {
            let handle = try FileHandle(forUpdating: original.destination)
            try handle.seek(toOffset: 81 << 20)
            try handle.write(contentsOf: Data([1]))
            try handle.close()
        }
        let input = try Data(contentsOf: original.destination, options: .mappedIfSafe)
        let digest = SHA256.hash(data: input)
        let listing = try await LocalFileSystem().boundedEntries(in: files, within: files)
        let source = try #require(listing.entries.first { $0.url == original.destination })
        let before = try await RawDiskImageLayout.inspect(source, excluding: [])
        let guestBytes = Int(before.byteCount)
        let observed = try await engine.observeSelection([files, source.url], preventingMaterialization: true)
        let plan: ReceivedFilePlan
        let extent: Range<UInt64>, partitionID: Int
        if adding {
            let offer = try await RawDiskImageLayout.inspectPartitionAddition(source, excluding: [])
            let space = try #require(offer.spaces.last)
            #expect(offer.isFixedVHD && space.startByte == 80 << 20)
            if edit == .occupiedGap {
                await #expect(throws: FileOperationFailure.sourceChanged) {
                    try await offer.prepareCopy(of: source, in: space, format: .exFAT, label: "New Data", sizeMiB: 64,
                        named: "Readback.vhd", observing: observed, excluding: [], using: engine)
                }
                #expect(!FileManager.default.fileExists(atPath: files.appendingPathComponent("Readback.vhd").path))
                #expect(SHA256.hash(data: try Data(contentsOf: source.url, options: .mappedIfSafe)) == digest)
                return
            }
            plan = try await offer.prepareCopy(of: source, in: space, format: .exFAT, label: "New Data", sizeMiB: 64,
                named: "Readback.vhd", observing: observed, excluding: [], using: engine)
            extent = space.startByte..<(space.startByte + (64 << 20))
            partitionID = 2
        } else {
            let offer = try await RawDiskImageLayout.inspectEditablePartitions(source, excluding: [])
            let part = try #require(offer.partitions.first)
            #expect(offer.isFixedVHD && part.id == 1)
            extent = part.bytes
            partitionID = part.id
            if edit == .format {
                await #expect(throws: FileOperationFailure.invalidRequest) {
                    try await offer.prepareCopy(of: source, partition: part.id, format: .apfsCaseSensitive, label: "New Data",
                        named: "Wrong.img", observing: observed, excluding: [], using: engine)
                }
                await #expect(throws: FileOperationFailure.invalidRequest) {
                    try await offer.prepareCopy(of: source, partition: part.id, format: .apfs, label: "New Data",
                        apfsAllocation: .init(reserveMiB: 49, quotaMiB: 48), named: "Refused.vhd",
                        observing: observed, excluding: [], using: engine)
                }
                await #expect(throws: FileOperationFailure.invalidRequest) {
                    try await offer.prepareCopy(of: source, partition: part.id, format: .exFAT, label: "New Data",
                        apfsAllocation: .init(quotaMiB: 48), named: "Refused.vhd", observing: observed, excluding: [], using: engine)
                }
                plan = try await offer.prepareCopy(of: source, partition: part.id, format: .apfsCaseSensitive, label: "New Data",
                    apfsAllocation: .init(reserveMiB: 16, quotaMiB: 48), named: "Readback.vhd",
                    observing: observed, excluding: [], using: engine)
            } else {
                plan = try await offer.prepareCopyRemoving(part.id, from: source, named: "Readback.vhd",
                    observing: observed, excluding: [], using: engine)
            }
        }
        let published = await engine.performReceivedFile(plan)
        try #require(published.result.disposition == .succeeded)
        let output = try Data(contentsOf: plan.destination, options: .mappedIfSafe)
        let after = try Self.readImage(output, checkingFixedVHD: true)
        #expect(before.imageFormat == .fixedVHD && after.imageFormat == .fixedVHD && input.count == output.count)
        #expect(after.fixedVHDIdentifier == before.fixedVHDIdentifier && after.diskGUID == before.diskGUID)
        #expect(input[..<512] == output[..<512] && input.suffix(from: guestBytes) == output.suffix(from: guestBytes))
        #expect(after.partitions.filter { $0.id != partitionID } == before.partitions.filter { $0.id != partitionID })
        let start = Int(extent.lowerBound), end = Int(extent.upperBound)
        #expect(input[17_408..<start] == output[17_408..<start] && input[end..<(guestBytes - 16_896)] == output[end..<(guestBytes - 16_896)])
        let partition = after.partitions.first { $0.id == partitionID }
        if edit == .remove {
            #expect(partition == nil && output[start..<end].allSatisfy { $0 == 0 })
        } else if edit == .format {
            #expect(partition?.bytes == extent && partition?.guidEntry?.identity == before.partitions.first?.guidEntry?.identity)
            #expect(partition?.apfsHeader?.volumes?.first?.name == "New Data"
                && partition?.apfsHeader?.volumes?.first?.caseSensitive == true
                && partition?.apfsHeader?.volumes?.first?.space?.reserveBytes == 16 << 20
                && partition?.apfsHeader?.volumes?.first?.space?.quotaBytes == 48 << 20)
        } else {
            #expect(partition?.bytes == extent && partition?.exFATBootRecord?.rootMetadata?.volumeLabel == "New Data")
        }
        let reopened = RecoverableFileOperations(journalDirectory: history)
        let undone = await reopened.undo(recordID: try #require(published.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
        #expect(SHA256.hash(data: try Data(contentsOf: source.url, options: .mappedIfSafe)) == digest)
    }

    @Test(arguments: [BlankDiskImageOptions.Layout.guidExt4, .mbrExt4, .appleMapHFSX])
    func copiesTheCheckedStandaloneDataPartitionWithoutItsEnvelope(_ format: BlankDiskImageOptions.Layout) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = root.appendingPathComponent("Files", isDirectory: true), history = root.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let folder = try await engine.observeSelection([files], preventingMaterialization: true)
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 64))
        let create = try await engine.prepareBlankDiskImage(.init(layout: format, size: size, volumeLabel: "Partition"),
            named: "Whole Disk.img", in: files, observing: folder, chosenCloudRoots: [])
        #expect(await engine.performReceivedFile(create).result.disposition == .succeeded)
        let initial = try await LocalFileSystem().boundedEntries(in: files, within: files).entries
        let source = try #require(initial.first(where: { $0.url == create.destination }))
        let layout = try await RawDiskImageLayout.inspect(source, excluding: [])
        let partition = try #require(layout.copyablePartitions.first)
        #expect(layout.copyablePartitions.count == 1 && layout.copyableAPFSPartitions.isEmpty && partition.bytes.lowerBound > 0)
        let selected = try await engine.observeSelection([files, source.url], preventingMaterialization: true)
        let plan = try await layout.preparePartitionCopy(partition.id, of: source, named: "Volume.img",
            observing: selected, excluding: [], using: engine)
        let published = await engine.performReceivedFile(plan)
        #expect(published.result.disposition == .succeeded)
        let refreshed = try await LocalFileSystem().boundedEntries(in: files, within: files).entries
        let row = try #require(refreshed.first(where: { $0.url == plan.destination }))
        let bare = try await RawDiskImageLayout.inspect(row, excluding: [])
        let barePartition = try #require(bare.partitions.first)
        #expect(bare.scheme == .volumeOnly && bare.copyablePartitions.isEmpty
            && barePartition.hfsVolumeHeader == partition.hfsVolumeHeader
            && barePartition.ext4Superblock == partition.ext4Superblock
            && barePartition.bytes == 0..<UInt64(partition.bytes.count))
        let original = try FileHandle(forReadingFrom: source.url), copied = try FileHandle(forReadingFrom: plan.destination)
        defer { try? original.close(); try? copied.close() }
        try original.seek(toOffset: partition.bytes.lowerBound)
        for offset in stride(from: 0, to: partition.bytes.count, by: 1 << 20) {
            let count = min(1 << 20, partition.bytes.count - offset)
            let expected = try #require(try original.read(upToCount: count))
            let actual = try copied.read(upToCount: count)
            #expect(expected.count == count && actual == expected)
        }
        let undone = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(published.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
        #expect(FileManager.default.fileExists(atPath: source.url.path))
    }

    enum DetachedFATPartition: CaseIterable, Sendable {
        case fat16MBR, fat32GUID, fat32FourKiB, exFATGUID, exFATFourKiB, mismatchedBackup

        var format: BlankDiskImageOptions.Layout {
            switch self {
            case .fat16MBR: .fat16
            case .fat32GUID, .fat32FourKiB, .mismatchedBackup: .guidFAT32
            case .exFATGUID, .exFATFourKiB: .guidExFAT
            }
        }
    }

    @Test(arguments: DetachedFATPartition.allCases)
    func copiesFATPartitionsAndRebasesOnlyTheirBootRecords(_ mode: DetachedFATPartition) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = root.appendingPathComponent("Files", isDirectory: true), history = root.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
        let input = files.appendingPathComponent("TEXT.TXT")
        try Data("Generated data in a standalone volume.\n".utf8).write(to: input, options: .withoutOverwriting)
        let inputRow = try #require(try await LocalFileSystem().boundedEntries(in: files, within: files).entries.first { $0.url == input })
        let engine = RecoverableFileOperations(journalDirectory: history)
        let selection = try await engine.observeSelection([files, input], preventingMaterialization: true)
        let wide = mode == .fat32FourKiB || mode == .exFATFourKiB
        let sector = wide ? 4_096 : 512
        let size = try #require(BlankDiskImageOptions.Size(rawValue: mode == .fat32FourKiB ? 259 : mode == .exFATFourKiB ? 66 : 64))
        let create = try await engine.prepareBlankDiskImage(.init(layout: mode.format, size: size, volumeLabel: "REBASING",
            logicalSectorSize: wide ? .fourKiB : .bytes512), named: "Original.img", in: files, observing: selection,
            including: [inputRow], chosenCloudRoots: [])
        try #require(await engine.performReceivedFile(create).result.disposition == .succeeded)
        let source = create.destination
        if mode == .mismatchedBackup {
            let file = try FileHandle(forUpdating: source)
            defer { try? file.close() }
            try file.seek(toOffset: (1 << 20) + 6 * 512 + 28)
            try file.write(contentsOf: Data([1, 0, 0, 0]))
            try file.synchronize()
        }
        let sourceRow = try #require(try await LocalFileSystem().boundedEntries(in: files, within: files).entries.first { $0.url == source })
        let image = try await RawDiskImageLayout.inspect(sourceRow, excluding: [])
        let partition = try #require(image.copyablePartitions.first)
        #expect(image.copyablePartitions.count == 1 && image.logicalSectorBytes == sector)
        let selected = try await engine.observeSelection([files, source], preventingMaterialization: true)
        if mode == .mismatchedBackup {
            await #expect(throws: FileOperationFailure.sourceChanged) {
                try await image.preparePartitionCopy(partition.id, of: sourceRow, named: "Volume.img", observing: selected, excluding: [], using: engine)
            }
            return
        }
        let original = try Data(contentsOf: source, options: .mappedIfSafe), digest = SHA256.hash(data: original)
        let plan = try await image.preparePartitionCopy(partition.id, of: sourceRow, named: "Volume.img",
            observing: selected, excluding: [], using: engine)
        let publication = await engine.performReceivedFile(plan)
        try #require(publication.result.disposition == .succeeded)
        let copy = try Data(contentsOf: plan.destination, options: .mappedIfSafe)
        let result = try Self.read(copy)
        let volume = try #require(result.partitions.first)
        #expect(result.scheme == .volumeOnly && result.logicalSectorBytes == sector && result.copyablePartitions.isEmpty
            && volume.fat16BootRecord == partition.fat16BootRecord && volume.fat32BootRecord == partition.fat32BootRecord
            && volume.exFATBootRecord == partition.exFATBootRecord && volume.bytes == 0..<UInt64(partition.bytes.count))
        let extent = Int(partition.bytes.lowerBound)..<Int(partition.bytes.upperBound)
        let limit = (mode.format == .guidExFAT ? 24 : mode.format == .guidFAT32 ? 7 : 1) * sector
        var expected = Data(original[extent.lowerBound..<(extent.lowerBound + limit)])
        if mode.format == .guidExFAT {
            for region in [0, 12 * sector] {
                expected.resetBytes(in: (region + 64)..<(region + 72))
                let end = region + 11 * sector
                let checksum = (region..<end).reduce(UInt32(0)) { value, index in
                    [106, 107, 112].contains(index - region) ? value : (value >> 1 | value << 31) &+ UInt32(expected[index])
                }
                for at in stride(from: end, to: region + 12 * sector, by: 4) {
                    withUnsafeBytes(of: checksum.littleEndian) { expected.replaceSubrange(at..<(at + 4), with: $0) }
                }
            }
        } else {
            expected.resetBytes(in: 28..<32)
            if mode.format == .guidFAT32 { expected.resetBytes(in: (6 * sector + 28)..<(6 * sector + 32)) }
        }
        #expect(copy.prefix(limit) == expected && copy.dropFirst(limit) == original[(extent.lowerBound + limit)..<extent.upperBound])
        let undone = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(publication.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
        #expect(try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == digest)
    }

    enum FAT32ResizeCase: CaseIterable, Sendable { case shrink512, shrink4096, nonzeroTail, allocatedTail, grow512, grow4096, invalidPadding }

    enum FAT16ShrinkCase: CaseIterable, Sendable { case ordinary, smallBPBCount, nonzeroTail, allocatedTail, differingMirror, cyclic }

    @Test
    func resizesACheckedPrimaryFAT16PartitionWithoutRebasingIt() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = root.appendingPathComponent("History")
        let engine = RecoverableFileOperations(journalDirectory: history)
        let file = root.appendingPathComponent("LETTER.TXT")
        let contents = Data("Keep the same blocks.\n".utf8)
        try contents.write(to: file, options: .withoutOverwriting)
        func listed(_ url: URL) async throws -> FileEntry {
            let rows = try await LocalFileSystem().boundedEntries(in: root, within: root).entries
            return try #require(rows.first { $0.url == url })
        }
        let sourcePlan = try await engine.prepareBlankDiskImage(.init(layout: .fat16, size: .small, volumeLabel: "FAT ALPHA"),
            named: "Primary.img", in: root, observing: engine.observeSelection([root, file], preventingMaterialization: true),
            including: [listed(file)], chosenCloudRoots: [])
        try #require(await engine.performReceivedFile(sourcePlan).result.disposition == .succeeded)
        let originalURL = sourcePlan.destination, original = try await listed(originalURL)
        let offer = try await RawDiskImageLayout.inspectFATPartitionResize(original, direction: .shrink, excluding: [])
        let partition = try #require(offer.choices.first)
        #expect(offer.scheme == .masterBootRecord && offer.choices.count == 1 && partition.formatName == "FAT16")
        let expectedSize = 64
        try #require(partition.sizesMiB.contains(expectedSize))
        let copied = try await offer.prepareCopy(of: original, partition: partition.partition.id, sizeMiB: expectedSize,
            named: "Smaller.img", observing: engine.observeSelection([root, originalURL], preventingMaterialization: true),
            excluding: [], using: engine)
        let originalBytes = try Data(contentsOf: originalURL, options: .mappedIfSafe)
        let digest = SHA256.hash(data: originalBytes)
        let publication = await engine.performReceivedFile(copied)
        try #require(publication.result.disposition == .succeeded)
        let output = try await RawDiskImageLayout.inspect(try await listed(copied.destination), excluding: [])
        let result = try #require(output.partitions.first)
        let start = partition.partition.bytes.lowerBound
        let end = start + (UInt64(expectedSize) << 20)
        #expect(result.id == partition.partition.id && result.bytes == start..<end)
        #expect(output.scheme == .masterBootRecord && output.byteCount == UInt64(originalBytes.count))
        #expect(result.fat16BootRecord?.allocation?.checkedMirror == true && result.fat16BootRecord?.volumeLabel == "FAT ALPHA")
        let newBytes = try Data(contentsOf: copied.destination, options: .mappedIfSafe)
        let smallDigest = SHA256.hash(data: newBytes)
        let payload = Int(start + 512)..<Int(end)
        #expect(newBytes[payload] == originalBytes[payload] && newBytes.range(of: contents, in: payload) != nil)
        let smaller = try await listed(copied.destination)
        let growth = try await RawDiskImageLayout.inspectFATPartitionResize(smaller, direction: .grow, excluding: [])
        let candidate = try #require(growth.choices.first)
        let grownSize = 80
        try #require(candidate.sizesMiB.contains(grownSize))
        let grownPlan = try await growth.prepareCopy(of: smaller, partition: result.id, sizeMiB: grownSize,
            named: "Larger.img", observing: engine.observeSelection([root, smaller.url], preventingMaterialization: true),
            excluding: [], using: engine)
        let grown = await engine.performReceivedFile(grownPlan)
        try #require(grown.result.disposition == .succeeded)
        let grownLayout = try await RawDiskImageLayout.inspect(try await listed(grownPlan.destination), excluding: [])
        let resized = try #require(grownLayout.partitions.first)
        let grownBytes = try Data(contentsOf: grownPlan.destination, options: .mappedIfSafe)
        let grownEnd = start + (UInt64(grownSize) << 20)
        #expect(resized.bytes == start..<grownEnd && resized.fat16BootRecord?.volumeLabel == "FAT ALPHA")
        #expect(grownBytes[payload] == newBytes[payload] && grownBytes[Int(end)..<Int(grownEnd)].allSatisfy { $0 == 0 })
        let afterFree = try #require(resized.fat16BootRecord?.allocation?.freeBytes)
        let beforeFree = try #require(result.fat16BootRecord?.allocation?.freeBytes)
        #expect(afterFree > beforeFree)
        #expect(try SHA256.hash(data: Data(contentsOf: smaller.url, options: .mappedIfSafe)) == smallDigest)

        let startIndex = Int(start)
        func field(_ offset: Int) -> Int {
            newBytes.withUnsafeBytes { Int(UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: startIndex + offset, as: UInt16.self))) }
        }
        let reserved = field(14), fat = field(22) * 512, cluster = Int(newBytes[startIndex + 13]) * 512
        let data = (reserved * 512) + fat * 2 + field(17) * 32
        let currentClusters = (Int(end - start) - data) / cluster
        let tablePadding = startIndex + reserved * 512 + (currentClusters + 2) * 2
        let partialTail = startIndex + data + currentClusters * cluster
        try #require(partialTail < Int(end))
        func changed(_ name: String, at offsets: [Int]) async throws -> FileEntry {
            let resource = root.appendingPathComponent(name)
            try FileManager.default.copyItem(at: smaller.url, to: resource)
            let handle = try FileHandle(forWritingTo: resource)
            defer { try? handle.close() }
            for offset in offsets {
                try handle.seek(toOffset: UInt64(offset))
                try handle.write(contentsOf: Data([0x7f]))
            }
            return try await listed(resource)
        }
        let padding = try await changed("Nonzero Table Space.img", at: [tablePadding, tablePadding + fat])
        await #expect(throws: RawDiskImageLayout.Failure.invalidLayout) {
            try await RawDiskImageLayout.inspectFATPartitionResize(padding, direction: .grow, excluding: [])
        }
        let occupied = try await changed("Nonzero Partial Cluster.img", at: [partialTail])
        let refused = try await RawDiskImageLayout.inspectFATPartitionResize(occupied, direction: .grow, excluding: [])
        let occupiedSelection = try await engine.observeSelection([root, occupied.url], preventingMaterialization: true)
        await #expect(throws: FileOperationFailure.sourceChanged) {
            try await refused.prepareCopy(of: occupied, partition: result.id, sizeMiB: grownSize, named: "Refused.img",
                observing: occupiedSelection, excluding: [], using: engine)
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Refused.img").path))
        #expect(try SHA256.hash(data: Data(contentsOf: originalURL, options: .mappedIfSafe)) == digest)
        let cold = RecoverableFileOperations(journalDirectory: history)
        let undoGrowth = await cold.undo(recordID: try #require(grown.recordID))
        #expect(undoGrowth.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: grownPlan.destination.path))
        let undo = await cold.undo(recordID: try #require(publication.recordID))
        #expect(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: copied.destination.path))
    }

    @Test(arguments: FAT16ShrinkCase.allCases)
    func shrinksFAT16WithoutMovingItsClusters(_ mode: FAT16ShrinkCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let folder = root.appendingPathComponent("Images", isDirectory: true)
        let history = root.appendingPathComponent("History")
        try FileManager().createDirectory(at: folder, withIntermediateDirectories: false)
        let member = folder.appendingPathComponent("SOURCE.TXT")
        try Data("The allocated data remains.\n".utf8).write(to: member, options: .withoutOverwriting)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let input = try #require(try await LocalFileSystem().boundedEntries(in: folder, within: folder).entries.first { $0.url == member })
        let scope = try await engine.observeSelection([folder, member], preventingMaterialization: true)
        let blank = try await engine.prepareBlankDiskImage(.init(layout: .volumeFAT16,
            size: try #require(BlankDiskImageOptions.Size(rawValue: 64)), volumeLabel: "CHECKED"), named: "Original.img",
            in: folder, observing: scope, including: [input], chosenCloudRoots: [])
        try #require(await engine.performReceivedFile(blank).result.disposition == .succeeded)
        let source = blank.destination
        func word(_ bytes: Data, at offset: Int) -> Int {
            Int(bytes.withUnsafeBytes { UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt16.self)) })
        }
        if mode != .ordinary {
            let file = try FileHandle(forUpdating: source)
            defer { try? file.close() }
            let boot = try #require(try file.read(upToCount: 512))
            func write(_ bytes: Data, at offset: Int) throws {
                try file.seek(toOffset: UInt64(offset))
                try file.write(contentsOf: bytes)
            }
            let reserved = word(boot, at: 14), fat = word(boot, at: 22)
            let first = reserved + 2 * fat + word(boot, at: 17) / 16
            switch mode {
            case .ordinary: break
            case .smallBPBCount:
                let sectors = 30 * 2_048
                try file.truncate(atOffset: UInt64(sectors * 512))
                try write(Data([UInt8(sectors & 255), UInt8(sectors >> 8)]), at: 19)
                try write(Data(count: 4), at: 32)
            case .nonzeroTail:
                try write(Data([0xb6]), at: (64 << 20) - 1)
            case .allocatedTail:
                let last = (64 * 2_048 - first) / Int(boot[13]) + 1
                for table in [reserved, reserved + fat] { try write(Data([0xff, 0xff]), at: table * 512 + last * 2) }
            case .differingMirror:
                try write(Data([0xff, 0xff]), at: (reserved + fat) * 512 + 6)
            case .cyclic:
                for table in [reserved, reserved + fat] { try write(Data([2, 0]), at: table * 512 + 4) }
            }
            try file.synchronize()
        }

        let row = try #require(try await LocalFileSystem().boundedEntries(in: folder, within: folder).entries.first { $0.url == source })
        if [.allocatedTail, .differingMirror, .cyclic].contains(mode) {
            let failure: RawDiskImageLayout.Failure = mode == .cyclic ? .invalidLayout : .unsupported
            await #expect(throws: failure) { try await RawDiskImageLayout.inspectFATVolumeResize(row, direction: .shrink, excluding: []) }
            return
        }
        let offer = try await RawDiskImageLayout.inspectFATVolumeResize(row, direction: .shrink, excluding: [])
        let target = mode == .smallBPBCount ? 20 : 32
        #expect(offer.formatName == "FAT16" && offer.sizesMiB.contains(target))
        let selected = try await engine.observeSelection([folder, source], preventingMaterialization: true)
        let before = try Data(contentsOf: source, options: .mappedIfSafe)
        let digest = SHA256.hash(data: before)
        if mode == .nonzeroTail {
            await #expect(throws: FileOperationFailure.sourceChanged) {
                try await offer.prepareCopy(of: row, sizeMiB: target, named: "Smaller.img", observing: selected, excluding: [], using: engine)
            }
            #expect(!FileManager().fileExists(atPath: folder.appendingPathComponent("Smaller.img").path))
            return
        }
        let plan = try await offer.prepareCopy(of: row, sizeMiB: target, named: "Smaller.img", observing: selected,
            excluding: [], using: engine)
        let result = await engine.performReceivedFile(plan)
        try #require(result.result.disposition == .succeeded)
        let output = try Data(contentsOf: plan.destination, options: .mappedIfSafe)
        let parsed = try #require(try Self.read(output).partitions.first?.fat16BootRecord)
        let old = try #require(try Self.read(before).partitions.first?.fat16BootRecord)
        let beforeFree = try #require(old.allocation?.freeBytes)
        let afterFree = try #require(parsed.allocation?.freeBytes)
        #expect(parsed.capacity == UInt64(target << 20) && parsed.allocation?.checkedMirror == true)
        #expect(parsed.clusterBytes == old.clusterBytes && parsed.volumeLabel == old.volumeLabel && afterFree < beforeFree)
        let editedField = mode == .smallBPBCount ? 19..<21 : 32..<36
        #expect(output.prefix(editedField.lowerBound) == before.prefix(editedField.lowerBound))
        #expect(output.dropFirst(editedField.upperBound) == before[editedField.upperBound..<output.count])
        #expect(try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == digest)
        let cold = RecoverableFileOperations(journalDirectory: history)
        let id = try #require(result.recordID)
        #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
        #expect(!FileManager().fileExists(atPath: plan.destination.path))
    }

    @Test(arguments: [false, true])
    func growsAStandaloneFAT16CopyOnlyWithinItsExistingTables(_ nonzeroPartialCluster: Bool) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let member = folder.appendingPathComponent("KEEP.TXT")
        try Data("Keep these allocated FAT16 bytes.\n".utf8).write(to: member, options: .withoutOverwriting)
        let history = root.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        func row(_ url: URL) async throws -> FileEntry {
            try #require(try await LocalFileSystem().boundedEntries(in: folder, within: folder).entries.first { $0.url == url })
        }
        let input = try await engine.observeSelection([folder, member], preventingMaterialization: true)
        let blank = try await engine.prepareBlankDiskImage(.init(layout: .volumeFAT16,
            size: try #require(.init(rawValue: 64)), volumeLabel: "CHECKED"), named: "Original.img",
            in: folder, observing: input, including: [try await row(member)], chosenCloudRoots: [])
        try #require(await engine.performReceivedFile(blank).result.disposition == .succeeded)
        let original = try await row(blank.destination)
        let originalScope = try await engine.observeSelection([folder, original.url], preventingMaterialization: true)
        let reduction = try await RawDiskImageLayout.inspectFATVolumeResize(original, direction: .shrink, excluding: [])
        let compact = try await reduction.prepareCopy(of: original, sizeMiB: 32, named: "Compact.img",
            observing: originalScope, excluding: [], using: engine)
        try #require(await engine.performReceivedFile(compact).result.disposition == .succeeded)
        if nonzeroPartialCluster {
            let file = try FileHandle(forUpdating: compact.destination)
            defer { try? file.close() }
            try file.seek(toOffset: UInt64((32 << 20) - 1))
            try file.write(contentsOf: Data([0xa5]))
            try file.synchronize()
        }
        let source = try await row(compact.destination)
        if nonzeroPartialCluster {
            await #expect(throws: RawDiskImageLayout.Failure.changed) {
                try await RawDiskImageLayout.inspectFATVolumeResize(source, direction: .grow, excluding: [])
            }
            return
        }
        let growth = try await RawDiskImageLayout.inspectFATVolumeResize(source, direction: .grow, excluding: [])
        #expect(growth.formatName == "FAT16" && growth.sizesMiB.contains(48) && !growth.sizesMiB.contains(70))
        let before = try Data(contentsOf: source.url, options: .mappedIfSafe)
        let selection = try await engine.observeSelection([folder, source.url], preventingMaterialization: true)
        let plan = try await growth.prepareCopy(of: source, sizeMiB: 48, named: "Larger.img", observing: selection,
            excluding: [], using: engine)
        let outcome = await engine.performReceivedFile(plan)
        try #require(outcome.result.disposition == .succeeded)
        let output = try Data(contentsOf: plan.destination, options: .mappedIfSafe)
        let layout = try Self.read(output), boot = try #require(layout.partitions.first?.fat16BootRecord)
        #expect(layout.scheme == .volumeOnly && boot.capacity == UInt64(48 << 20) && boot.allocation?.checkedMirror == true)
        #expect(output.prefix(32) == before.prefix(32) && output[36..<before.count] == before.dropFirst(36))
        #expect(output.dropFirst(before.count).allSatisfy { $0 == 0 })
        #expect(try Data(contentsOf: source.url, options: .mappedIfSafe) == before)
        let cold = RecoverableFileOperations(journalDirectory: history)
        let id = try #require(outcome.recordID)
        #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
    }

    @Test(arguments: FAT32ResizeCase.allCases)
    func resizesFAT32WhilePreservingExistingClusterData(_ mode: FAT32ResizeCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Files", isDirectory: true), history = root.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let input = folder.appendingPathComponent("SOURCE.TXT")
        try Data("Generated allocated file that must remain.\n".utf8).write(to: input, options: .withoutOverwriting)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let selection = try await engine.observeSelection([folder, input], preventingMaterialization: true)
        let wide = mode == .shrink4096 || mode == .grow4096, sector = wide ? 4_096 : 512
        let growing = mode == .grow512 || mode == .grow4096 || mode == .invalidPadding
        let direction: RawDiskImageLayout.FAT32VolumeResize.Direction = growing ? .grow : .shrink
        let startMiB = wide ? 260 : growing ? 80 : 96
        let targetMiB = growing ? (wide ? 288 : 94) : (wide ? 257 : 64), targetSize = targetMiB << 20
        let size = try #require(BlankDiskImageOptions.Size(rawValue: startMiB))
        let inputRow = try #require(try await LocalFileSystem().boundedEntries(in: folder, within: folder).entries.first { $0.url == input })
        let blank = try await engine.prepareBlankDiskImage(.init(layout: .volumeFAT32, size: size, volumeLabel: "CHECKED",
            logicalSectorSize: wide ? .fourKiB : .bytes512), named: "Original.img", in: folder, observing: selection,
            including: [inputRow], chosenCloudRoots: [])
        try #require(await engine.performReceivedFile(blank).result.disposition == .succeeded)
        let source = blank.destination
        func field<T: FixedWidthInteger>(_ bytes: Data, _ offset: Int, _: T.Type) -> Int {
            Int(bytes.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) })
        }
        if mode == .allocatedTail || mode == .nonzeroTail || growing {
            let mutation = try FileHandle(forUpdating: source)
            defer { try? mutation.close() }
            if mode == .nonzeroTail || growing && mode != .invalidPadding {
                try mutation.seek(toOffset: UInt64((startMiB << 20) - 1))
                try mutation.write(contentsOf: Data([0xb6]))
            } else {
                let boot = try #require(try mutation.read(upToCount: sector))
                let reserved = field(boot, 14, UInt16.self), fat = field(boot, 36, UInt32.self)
                let all = field(boot, 32, UInt32.self), clusters = (all - reserved - 2 * fat) / Int(boot[13])
                let entry = mode == .invalidPadding ? clusters + 2 : clusters + 1
                try #require(entry * 4 < fat * sector)
                for offset in [reserved * sector, (reserved + fat) * sector] {
                    try mutation.seek(toOffset: UInt64(offset + entry * 4))
                    try mutation.write(contentsOf: Data([0xff, 0xff, 0xff, 0x0f]))
                }
            }
            try mutation.synchronize()
        }
        let row = try #require(try await LocalFileSystem().boundedEntries(in: folder, within: folder).entries.first { $0.url == source })
        if mode == .allocatedTail || mode == .invalidPadding {
            let failure: RawDiskImageLayout.Failure = mode == .allocatedTail ? .unsupported : .invalidLayout
            await #expect(throws: failure) { try await RawDiskImageLayout.inspectFAT32VolumeResize(row, direction: direction, excluding: []) }
            return
        }
        let offer = try await RawDiskImageLayout.inspectFAT32VolumeResize(row, direction: direction, excluding: [])
        #expect(offer.sizesMiB.contains(targetMiB) && offer.logicalSectorBytes == sector)
        let selected = try await engine.observeSelection([folder, source], preventingMaterialization: true)
        let original = try Data(contentsOf: source, options: .mappedIfSafe), digest = SHA256.hash(data: original)
        if mode == .nonzeroTail {
            await #expect(throws: FileOperationFailure.sourceChanged) {
                try await offer.prepareCopy(of: row, sizeMiB: targetMiB, named: "Smaller.img", observing: selected, excluding: [], using: engine)
            }
            #expect(try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == digest)
            return
        }
        let copy = try await offer.prepareCopy(of: row, sizeMiB: targetMiB, named: "Resized.img", observing: selected, excluding: [], using: engine)
        let published = await engine.performReceivedFile(copy)
        try #require(published.result.disposition == .succeeded)
        let result = try Data(contentsOf: copy.destination, options: .mappedIfSafe)
        let layout = try Self.read(result)
        let new = try #require(layout.partitions.first?.fat32BootRecord), old = try #require(Self.read(original).partitions.first?.fat32BootRecord)
        #expect(result.count == targetSize && layout.scheme == .volumeOnly && layout.logicalSectorBytes == sector
            && new.capacity == UInt64(targetSize) && new.volumeLabel == old.volumeLabel && new.clusterBytes == old.clusterBytes)
        let free = try #require(new.allocation?.freeBytes)
        let oldFree = try #require(old.allocation?.freeBytes)
        let reserved = field(original, 14, UInt16.self), fat = field(original, 36, UInt32.self)
        let newFAT = field(result, 36, UInt32.self)
        let clusterDelta = (targetSize / sector - reserved - 2 * newFAT) / Int(original[13])
            - (original.count / sector - reserved - 2 * fat) / Int(original[13])
        #expect(Int64(free) == Int64(oldFree) + Int64(clusterDelta * new.clusterBytes))
        for offset in [0, 6 * sector] { #expect(field(result, offset + 32, UInt32.self) == targetSize / sector) }
        for offset in [sector, 7 * sector] {
            #expect(field(result, offset + 488, UInt32.self) == Int(free) / new.clusterBytes)
            #expect(field(result, offset + 492, UInt32.self) == Int(UInt32.max))
        }
        // Restore just the rewritten fields before requiring every other byte to match.
        let headerSize = reserved * sector
        var normalized = Data(result.prefix(headerSize))
        for range in [32..<40, (sector + 488)..<(sector + 496), (6 * sector + 32)..<(6 * sector + 40), (7 * sector + 488)..<(7 * sector + 496)] {
            normalized.replaceSubrange(range, with: original[range])
        }
        #expect(normalized == original.prefix(headerSize))
        if growing {
            #expect(newFAT > fat && clusterDelta > 0)
            let oldFATBytes = fat * sector, newFATBytes = newFAT * sector
            for index in 0...1 {
                let oldFATStart = headerSize + index * oldFATBytes, newFATStart = headerSize + index * newFATBytes
                #expect(result[newFATStart..<(newFATStart + oldFATBytes)] == original[oldFATStart..<(oldFATStart + oldFATBytes)])
                #expect(result[(newFATStart + oldFATBytes)..<(newFATStart + newFATBytes)].allSatisfy { $0 == 0 })
            }
            let originalData = original.dropFirst(headerSize + 2 * oldFATBytes)
            let expandedData = result.dropFirst(headerSize + 2 * newFATBytes)
            #expect(expandedData.prefix(originalData.count) == originalData && expandedData.dropFirst(originalData.count).allSatisfy { $0 == 0 })
        } else {
            #expect(newFAT == fat && clusterDelta < 0 && result.dropFirst(headerSize) == original[headerSize..<targetSize])
        }
        let undone = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(published.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: copy.destination.path))
        #expect(try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == digest)
    }

    @Test(arguments: [BlankDiskImageOptions.Layout.volumeHFSPlus, .guidHFSPlus, .guidHFSX, .appleMapHFSX, .mbrHFSPlus, .mbrHFSX])
    func createsHFSDataForksWithExactCatalogOrderAndColdUndo(_ layout: BlankDiskImageOptions.Layout) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Files", isDirectory: true), history = root.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let payloads = ["Zulu.txt": Data(repeating: 0x61, count: 5_513),
                        "alpha.txt": Data("Bounded HFS data fork.".utf8), "Empty.txt": Data()]
        let urls = try payloads.map { name, bytes in
            let url = directory.appendingPathComponent(name)
            try bytes.write(to: url, options: .withoutOverwriting)
            return url
        }
        let engine = RecoverableFileOperations(journalDirectory: history)
        let listing = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
        let rows = try urls.map { url in try #require(listing.first { $0.url == url }) }
        let selection = try await engine.observeSelection([directory] + urls, preventingMaterialization: true)
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 64))
        let options = BlankDiskImageOptions(layout: layout, size: size, volumeLabel: "Checked HFS")
        let plan = try await engine.prepareBlankDiskImage(options, named: "With Files.img", in: directory, observing: selection,
            including: rows, chosenCloudRoots: [])
        let created = await engine.performReceivedFile(plan)
        #expect(created.result.disposition == .succeeded)
        let output = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
        let observed = try await RawDiskImageLayout.inspect(try #require(output.first { $0.url == plan.destination }), excluding: [])
        let partition = try #require(observed.partitions.first { $0.hfsVolumeHeader != nil })
        let parsed = try #require(partition.hfsVolumeHeader)
        let sensitive = layout == .guidHFSX || layout == .appleMapHFSX || layout == .mbrHFSX
        #expect(parsed.format == (sensitive ? .hfsX : .hfsPlus) && !parsed.reportsJournal)
        let file = try FileHandle(forReadingFrom: plan.destination)
        defer { try? file.close() }
        if layout == .mbrHFSPlus || layout == .mbrHFSX {
            let map = try #require(try file.read(upToCount: 512))
            try #require(map.count == 512)
            #expect(observed.scheme == .masterBootRecord && observed.logicalSectorBytes == 512)
            #expect(observed.partitions.count == 1 && partition.bytes == (1 << 20)..<(64 << 20))
            #expect(map[446] == 0 && map[450] == 0xaf && map.suffix(2) == Data([0x55, 0xaa]))
            #expect(map[462..<510].allSatisfy { $0 == 0 })
        }
        func read(_ offset: UInt64, _ count: Int) throws -> Data {
            try file.seek(toOffset: partition.bytes.lowerBound + offset)
            let bytes = try #require(try file.read(upToCount: count))
            try #require(bytes.count == count)
            return bytes
        }
        func big<T: FixedWidthInteger>(_ bytes: Data, _ at: Int, _: T.Type) -> Int {
            Int(bytes.withUnsafeBytes { T(bigEndian: $0.loadUnaligned(fromByteOffset: at, as: T.self)) })
        }
        let header = try read(1_024, 512)
        #expect(header == (try read(UInt64(partition.bytes.count - 1_024), 512)))
        #expect(big(header, 32, UInt32.self) == payloads.count && big(header, 64, UInt32.self) == 16 + payloads.count)
        let free = big(header, 48, UInt32.self), total = big(header, 44, UInt32.self), next = big(header, 52, UInt32.self)
        #expect(free == total - next - 1 && parsed.reportedFreeBytes == UInt64(free * 4_096))
        let bitmap = try read(UInt64(big(header, 128, UInt32.self) * 4_096), 4_096)
        let catalog = big(header, 288, UInt32.self)
        let tree = try read(UInt64(catalog * 4_096), 4_096)
        let leaf = try read(UInt64((catalog + 1) * 4_096), 4_096)
        #expect(big(tree, 20, UInt32.self) == 8 && big(leaf, 10, UInt16.self) == 8)
        #expect(tree[51] == (sensitive ? 0xbc : 0xcf))
        var seen: [String] = []
        for index in 2..<5 {
            let offset = big(leaf, 4_096 - 2 * (index + 1), UInt16.self)
            let record = offset + 2 + big(leaf, offset, UInt16.self)
            let nameLength = big(leaf, offset + 6, UInt16.self)
            let name = String(decoding: (0..<nameLength).map { UInt16(big(leaf, offset + 8 + 2 * $0, UInt16.self)) }, as: UTF16.self)
            let expected = try #require(payloads[name])
            seen.append(name)
            let id = big(leaf, record + 8, UInt32.self), bytes = big(leaf, record + 88, UInt64.self)
            let start = big(leaf, record + 104, UInt32.self), blocks = big(leaf, record + 108, UInt32.self)
            #expect(big(leaf, record, UInt16.self) == 2 && big(leaf, record + 2, UInt16.self) == 2)
            #expect(big(leaf, offset + 2, UInt32.self) == 2 && bytes == expected.count)
            #expect(leaf[(record + 168)..<(record + 248)].allSatisfy { $0 == 0 })
            if blocks == 0 { #expect(expected.isEmpty && start == 0) }
            else {
                #expect(blocks == (bytes + 4_095) / 4_096 && start >= catalog + 16 && start + blocks <= next)
                #expect((start..<(start + blocks)).allSatisfy { bitmap[$0 / 8] & (0x80 >> ($0 % 8)) != 0 })
                #expect(try read(UInt64(start * 4_096), bytes) == expected)
            }
            let thread = big(leaf, 4_096 - 2 * (index + 4), UInt16.self)
            #expect(big(leaf, thread + 2, UInt32.self) == id && big(leaf, thread + 8, UInt16.self) == 4
                && big(leaf, thread + 12, UInt32.self) == 2)
        }
        #expect(seen == (sensitive ? ["Empty.txt", "Zulu.txt", "alpha.txt"] : ["alpha.txt", "Empty.txt", "Zulu.txt"]))
        let undo = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(created.recordID))
        #expect(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
        for url in urls { #expect(try Data(contentsOf: url) == payloads[url.lastPathComponent]) }
    }

    @Test func validatesTheHFSCaseRuleAndOneLeafNameBudget() throws {
        #expect(throws: FileOperationFailure.conflict) {
            try BlankDiskImageOptions.validateIncludedNames(["Note.txt", "note.txt"], in: .hfsPlus)
        }
        try BlankDiskImageOptions.validateIncludedNames(["Note.txt", "note.txt"], in: .hfsX)
        for name in ["café.txt", "a:b.txt", "._Notes.txt"] {
            #expect(throws: FileOperationFailure.invalidRequest) { try BlankDiskImageOptions.validateIncludedNames([name], in: .hfsX) }
        }
        let large = String(repeating: "x", count: 240)
        try BlankDiskImageOptions.validateIncludedNames([large], in: .hfsPlus)
        #expect(throws: FileOperationFailure.invalidRequest) {
            try BlankDiskImageOptions.validateIncludedNames((0..<8).map { large + String($0) }, in: .hfsPlus)
        }
    }

    @Test(arguments: GUIDRebuildCase.allCases)
    func rebuildsOnlyAnEmptyGUIDTableInANewImage(_ mode: GUIDRebuildCase) async throws {
        let scope = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: scope) }
        let directory = scope.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let history = scope.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let sector = mode == .backup4096 || mode == .primary4096 ? 4_096 : 512
        let primaryMissing = mode == .primary512 || mode == .primary4096
        var healthy = Self.image(sector: sector, microsoft: true, fullGUIDTable: true)
        healthy[41 * sector + 3] = 0xA7
        let expected = try Self.read(healthy)
        var broken = healthy
        let missingBytes = 16_384 + sector
        let start = primaryMissing ? sector : broken.count - missingBytes
        broken.replaceSubrange(start..<(start + missingBytes), with: Data(count: missingBytes))
        let source = directory.appendingPathComponent("Missing GUID Table.img")
        try broken.write(to: source, options: .withoutOverwriting)
        let listed = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
        let row = try #require(listed.first { $0.url == source })
        let observed = try await engine.observeSelection([directory, source], preventingMaterialization: true)
        let issue: RawDiskImageLayout.GUIDCheckIssue = primaryMissing ? .primary : .backup
        await #expect(throws: RawDiskImageLayout.Failure.guidCheck(issue)) {
            try await RawDiskImageLayout.inspect(row, excluding: [])
        }
        let recovery = try await RawDiskImageLayout.inspectGUIDRecovery(row, excluding: [])
        #expect(recovery.kind == .table(primaryMissing ? .primary : .backup))
        #expect(recovery.partitionCount == 2 && recovery.byteCount == UInt64(healthy.count))
        let plan = try await recovery.prepareCopy(of: row, named: "Rebuilt.img", observing: observed, excluding: [], using: engine)
        let sentinel = Data("An occupied output stays intact.".utf8)
        if mode == .replacedSource {
            try FileManager.default.moveItem(at: source, to: directory.appendingPathComponent("Original.img"))
            try broken.write(to: source, options: .withoutOverwriting)
        }
        if mode == .lateConflict { try sentinel.write(to: plan.destination, options: .withoutOverwriting) }
        let output = await engine.performReceivedFile(plan)
        switch mode {
        case .replacedSource:
            #expect(output.result.disposition == .failed && !FileManager.default.fileExists(atPath: plan.destination.path))
        case .lateConflict:
            #expect(output.result.disposition == .failed)
            #expect(try Data(contentsOf: plan.destination) == sentinel)
        case .backup512, .backup4096, .primary512, .primary4096:
            #expect(output.result.disposition == .succeeded)
            let bytes = try Data(contentsOf: plan.destination)
            #expect(bytes == healthy)
            #expect(try Self.read(bytes) == expected)
            let cold = RecoverableFileOperations(journalDirectory: history)
            let undone = await cold.undo(recordID: try #require(output.recordID))
            #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
        }
        #expect(try Data(contentsOf: source) == broken)
    }

    enum ProtectiveMBRCase: CaseIterable, Sendable { case standard, fourKiB, partialSector, damagedMirror }

    @Test(arguments: ProtectiveMBRCase.allCases)
    func recoversAnErasedProtectiveMBRWithTwoMatchingGUIDCopies(_ variant: ProtectiveMBRCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let engine = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("History"))
        let sector = variant == .fourKiB ? 4_096 : 512
        var bytes = Self.image(sector: sector, microsoft: true, fullGUIDTable: true)
        bytes[41 * sector + 9] = 0xbd
        let expected = try Self.read(bytes)
        bytes.resetBytes(in: 0..<sector)
        if variant == .partialSector { bytes[440] = 1 }
        if variant == .damagedMirror { bytes[bytes.count - sector + 16] ^= 1 }
        let source = folder.appendingPathComponent("Erased Protection.img")
        try bytes.write(to: source, options: .withoutOverwriting)
        let listed = try await LocalFileSystem().boundedEntries(in: folder, within: folder).entries
        let row = try #require(listed.first(where: { $0.url == source }))
        if variant == .partialSector || variant == .damagedMirror {
            await #expect(throws: RawDiskImageLayout.Failure.self) {
                try await RawDiskImageLayout.inspectGUIDRecovery(row, excluding: [])
            }
            return
        }
        let offer = try await RawDiskImageLayout.inspectGUIDRecovery(row, excluding: [])
        #expect(offer.kind == .protectiveMBR && offer.partitionCount == 2)
        let observed = try await engine.observeSelection([folder, source], preventingMaterialization: true)
        let plan = try await offer.prepareCopy(of: row, named: "Rebuilt.img", observing: observed, excluding: [], using: engine)
        let result = await engine.performReceivedFile(plan)
        try #require(result.result.disposition == .succeeded)
        let rebuilt = try Data(contentsOf: plan.destination)
        #expect(try Self.read(rebuilt) == expected && rebuilt.dropFirst(sector) == bytes.dropFirst(sector))
        #expect(rebuilt[450] == 0xee && rebuilt[510] == 0x55 && rebuilt[511] == 0xaa)
        #expect(rebuilt[512..<sector].allSatisfy { $0 == 0 })
        #expect(try Data(contentsOf: source) == bytes)
    }

    enum GUIDRelocationCase: CaseIterable, Sendable { case standard, fourKiB, nonzeroExtension, damagedMirror, shortExtension, lateChange }

    @Test(arguments: GUIDRelocationCase.allCases)
    func relocatesCheckedGUIDBackupAfterAnEmptyExtension(_ variant: GUIDRelocationCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let history = root.appendingPathComponent("History", isDirectory: true)
        let operations = RecoverableFileOperations(journalDirectory: history)
        let sector = variant == .fourKiB ? 4_096 : 512
        var image = Self.image(sector: sector, microsoft: true, fullGUIDTable: true)
        image[41 * sector + 7] = 0xe1
        let checked = try Self.read(image)
        let originalBytes = image.count, mirrorBytes = 16_384 + sector
        let oldMirror = originalBytes - mirrorBytes
        if variant == .damagedMirror { image[originalBytes - sector + 16] ^= 1 }
        image.append(Data(count: variant == .shortExtension ? sector : 128 << 10))
        if variant == .nonzeroExtension { image[originalBytes + sector] = 1 }
        let source = folder.appendingPathComponent("Expanded.img")
        try image.write(to: source, options: .withoutOverwriting)
        let fs = LocalFileSystem()
        func readRow(_ url: URL) async throws -> FileEntry {
            let rows = try await fs.boundedEntries(in: folder, within: folder).entries
            return try #require(rows.first(where: { $0.url == url }))
        }
        let row = try await readRow(source)
        await #expect(throws: RawDiskImageLayout.Failure.self) { try await RawDiskImageLayout.inspect(row, excluding: []) }
        switch variant {
        case .nonzeroExtension, .damagedMirror, .shortExtension:
            await #expect(throws: RawDiskImageLayout.Failure.self) {
                try await RawDiskImageLayout.inspectGUIDRecovery(row, excluding: [])
            }
            #expect(try Data(contentsOf: source) == image)
            return
        default: break
        }
        let offer = try await RawDiskImageLayout.inspectGUIDRecovery(row, excluding: [])
        #expect(offer.kind == .backupLocation)
        #expect(offer.partitionCount == checked.partitions.count && offer.byteCount == UInt64(image.count))
        if variant == .lateChange {
            image[originalBytes + sector] = 1
            try image.write(to: source)
            let fresh = try await readRow(source)
            let observed = try await operations.observeSelection([folder, source], preventingMaterialization: true)
            await #expect(throws: FileOperationFailure.sourceChanged) {
                try await offer.prepareCopy(of: fresh, named: "Rebuilt.img", observing: observed, excluding: [], using: operations)
            }
            #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("Rebuilt.img").path))
            return
        }
        let observed = try await operations.observeSelection([folder, source], preventingMaterialization: true)
        let plan = try await offer.prepareCopy(of: row, named: "Rebuilt.img", observing: observed, excluding: [], using: operations)
        let result = await operations.performReceivedFile(plan)
        try #require(result.result.disposition == .succeeded)
        let rebuilt = try Data(contentsOf: plan.destination)
        let readback = try Self.read(rebuilt)
        let newMirror = rebuilt.count - mirrorBytes
        #expect(readback.logicalSectorBytes == sector && readback.diskGUID == checked.diskGUID && readback.partitions == checked.partitions)
        #expect(readback.guidUnallocatedRanges?.last == UInt64(oldMirror)..<UInt64(newMirror))
        #expect(rebuilt[(sector * 2)..<oldMirror] == image[(sector * 2)..<oldMirror])
        #expect(rebuilt[oldMirror..<newMirror].allSatisfy { $0 == 0 })
        #expect(rebuilt[newMirror..<(rebuilt.count - sector)] == image[oldMirror..<(originalBytes - sector)])
        let cold = RecoverableFileOperations(journalDirectory: history)
        let undone = await cold.undo(recordID: try #require(result.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
        #expect(try Data(contentsOf: source) == image)
    }

    enum GUIDChecksumCase: CaseIterable, Sendable { case primary, backup, fourKiB, bothInvalid, wrongTable, differentIdentity }

    @Test(arguments: GUIDChecksumCase.allCases)
    func repairsExactlyOneCheckedGUIDHeaderChecksum(_ scenario: GUIDChecksumCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let history = root.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let sector = scenario == .fourKiB ? 4_096 : 512
        let primary = scenario == .primary
        var healthy = Self.image(sector: sector, microsoft: true, fullGUIDTable: true)
        healthy[41 * sector + 3] = 0xA7
        let start = primary ? sector : healthy.count - sector
        var original = healthy
        original[start + 16] ^= 1
        if scenario == .bothInvalid { original[sector + 16] ^= 1 }
        if scenario == .wrongTable { original[start - 16_384] ^= 1 }
        if scenario == .differentIdentity { original[start + 56] ^= 1 }
        let source = directory.appendingPathComponent("Header.img")
        try original.write(to: source, options: .withoutOverwriting)
        let entries = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
        let row = try #require(entries.first(where: { $0.url == source }))
        if [.bothInvalid, .wrongTable, .differentIdentity].contains(scenario) {
            await #expect(throws: RawDiskImageLayout.Failure.self) {
                try await RawDiskImageLayout.inspectGUIDRecovery(row, excluding: [])
            }
            return
        }
        let offer = try await RawDiskImageLayout.inspectGUIDRecovery(row, excluding: [])
        #expect(offer.kind == .headerChecksum(primary ? .primary : .backup))
        let selected = try await engine.observeSelection([directory, source], preventingMaterialization: true)
        let plan = try await offer.prepareCopy(of: row, named: "Recovered.img", observing: selected, excluding: [], using: engine)
        let written = await engine.performReceivedFile(plan)
        try #require(written.result.disposition == .succeeded)
        #expect(try Data(contentsOf: plan.destination) == healthy)
        #expect(try Data(contentsOf: source) == original)
        let undone = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(written.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
    }

    @Test func refusesGUIDRebuildWhenTheMissingStateCannotBeProved() throws {
        func check(_ bytes: Data) throws -> RawDiskImageLayout.GUIDRecovery {
            try RawDiskImageLayout.guidRecovery(byteCount: UInt64(bytes.count)) { offset, count in
                bytes.subdata(in: Int(offset)..<(Int(offset) + count))
            }
        }
        let healthy = Self.image(sector: 512, microsoft: true, fullGUIDTable: true)
        #expect(throws: RawDiskImageLayout.Failure.unsupported) { try check(healthy) }
        var broken = healthy
        let suffix = (broken.count - 16_896)..<broken.count
        broken.replaceSubrange(suffix, with: Data(count: suffix.count))
        var nonempty = broken
        nonempty[suffix.lowerBound + 16_380] = 1
        #expect(throws: RawDiskImageLayout.Failure.unsupported) { try check(nonempty) }
        var hybrid = broken
        hybrid[466] = 0x0C
        #expect(throws: RawDiskImageLayout.Failure.guidCheck(.protectiveMBR)) { try check(hybrid) }
        var invalidPrimary = broken
        invalidPrimary[512 + 16] ^= 1
        #expect(throws: RawDiskImageLayout.Failure.guidCheck(.primary)) { try check(invalidPrimary) }
        var ambiguous = broken
        ambiguous.replaceSubrange(4_096..<4_104, with: "EFI PART".utf8)
        #expect(throws: RawDiskImageLayout.Failure.unsupported) { try check(ambiguous) }

        var missingPrimary = healthy
        let prefix = 512..<(2 * 512 + 16_384)
        missingPrimary.replaceSubrange(prefix, with: Data(count: prefix.count))
        var partial = missingPrimary
        partial[prefix.upperBound - 1] = 1
        #expect(throws: RawDiskImageLayout.Failure.unsupported) { try check(partial) }
        var invalidBackup = missingPrimary
        invalidBackup[invalidBackup.count - 512 + 16] ^= 1
        #expect(throws: RawDiskImageLayout.Failure.guidCheck(.backup)) { try check(invalidBackup) }
        missingPrimary.replaceSubrange(suffix, with: Data(count: suffix.count))
        #expect(throws: RawDiskImageLayout.Failure.unsupported) { try check(missingPrimary) }
    }

    enum GUIDGrowthCase: CaseIterable, Sendable { case sector512, sector4096, rawSuffix, replacedSource, lateConflict }

    @Test(arguments: GUIDGrowthCase.allCases)
    func growsOnlyACheckedRawGUIDImageAndPreservesItsPartitions(_ test: GUIDGrowthCase) async throws {
        let scope = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: scope) }
        let directory = scope.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let history = scope.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let sector = test == .sector4096 ? 4_096 : 512, oldBackupLength = 16_384 + sector
        var original = Self.image(sector: sector, microsoft: true, partitionName: [0x96ea], fullGUIDTable: true)
        original[20] = 0xBC
        original[41 * sector + 5] = 0xD9
        let layout = try Self.read(original)
        let input = directory.appendingPathComponent(test == .rawSuffix ? "Original.raw" : "Original.img")
        try original.write(to: input, options: .withoutOverwriting)
        let rows = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
        let row = try #require(rows.first { $0.url == input })
        let selection = try await engine.observeSelection([directory, input], preventingMaterialization: true)
        let offer = try await RawDiskImageLayout.inspectGUIDGrowth(row, excluding: [])
        #expect(offer.minimumSizeMiB == 1 && offer.partitionCount == 2 && offer.byteCount == UInt64(original.count))
        await #expect(throws: FileOperationFailure.invalidRequest) {
            try await offer.prepareCopy(of: row, sizeMiB: 0, named: "Too Small.img", observing: selection, excluding: [], using: engine)
        }
        let plan = try await offer.prepareCopy(of: row, sizeMiB: 2, named: "Larger.img", observing: selection, excluding: [], using: engine)
        let sentinel = Data("Occupied output".utf8), retained = directory.appendingPathComponent("Retained.img")
        if test == .lateConflict { try sentinel.write(to: plan.destination, options: .withoutOverwriting) }
        if test == .replacedSource {
            try FileManager.default.moveItem(at: input, to: retained)
            try original.write(to: input, options: .withoutOverwriting)
        }
        let result = await engine.performReceivedFile(plan)
        switch test {
        case .lateConflict:
            let occupant = try Data(contentsOf: plan.destination)
            #expect(result.result.disposition == .failed && occupant == sentinel)
        case .replacedSource:
            #expect(result.result.disposition == .failed && !FileManager.default.fileExists(atPath: plan.destination.path))
            #expect(try Data(contentsOf: retained) == original)
        case .sector512, .sector4096, .rawSuffix:
            #expect(result.result.disposition == .succeeded)
            let enlarged = try Data(contentsOf: plan.destination)
            let newLayout = try Self.read(enlarged)
            let oldBackup = original.count - oldBackupLength, newBackup = enlarged.count - oldBackupLength
            #expect(enlarged.count == 2 << 20 && enlarged[20] == 0xBC)
            #expect(newLayout.diskGUID == layout.diskGUID && newLayout.partitions == layout.partitions)
            #expect(newLayout.guidUnallocatedRanges?.last == UInt64(oldBackup)..<UInt64(newBackup))
            #expect(enlarged[(2 * sector)..<oldBackup] == original[(2 * sector)..<oldBackup])
            #expect(enlarged[oldBackup..<newBackup].allSatisfy { $0 == 0 })
            #expect(enlarged[newBackup..<(newBackup + 16_384)] == original[oldBackup..<(oldBackup + 16_384)])
            #expect(enlarged.suffix(sector).prefix(8).elementsEqual("EFI PART".utf8))
            let cold = RecoverableFileOperations(journalDirectory: history)
            let undone = await cold.undo(recordID: try #require(result.recordID))
            #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
        }
        #expect(try Data(contentsOf: input) == original)
    }

    @Test func refusesGUIDGrowthForBrokenOrNonstandardTables() throws {
        func offer(_ image: Data) throws -> RawDiskImageLayout.GUIDImageResize {
            try RawDiskImageLayout.guidGrowth(byteCount: UInt64(image.count)) { offset, length in
                image.subdata(in: Int(offset)..<(Int(offset) + length))
            }
        }
        let standard = Self.image(sector: 512, microsoft: true, fullGUIDTable: true)
        var damaged = standard, reserved = standard
        damaged[damaged.count - 512 + 16] ^= 1
        reserved[512 + 100] = 0xA5
        #expect(throws: RawDiskImageLayout.Failure.guidCheck(.backup)) { try offer(damaged) }
        #expect(throws: RawDiskImageLayout.Failure.unsupported) { try offer(reserved) }
        let smallTable = Self.image(sector: 512, microsoft: true)
        #expect(throws: RawDiskImageLayout.Failure.unsupported) { try offer(smallTable) }
    }

    enum FixedVHDResizeCase: CaseIterable, Sendable { case grow, shrink, nonblankTail, damagedFooter }

    @Test(arguments: FixedVHDResizeCase.allCases)
    func resizesOnlyCheckedFixedVHDGuestAndCreatesANewFooter(_ mode: FixedVHDResizeCase) async throws {
        let folder = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let history = folder.appendingPathComponent("History")
        let engine = RecoverableFileOperations(journalDirectory: history)
        let create = try await engine.observeSelection([folder], preventingMaterialization: true)
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 96))
        let options = BlankDiskImageOptions(layout: .guidFAT16, size: size, volumeLabel: "PRESERVE", trailingUnallocatedMiB: 18)
        let seed = try await engine.prepareBlankDiskImage(options, named: "Original.vhd", in: folder,
            observing: create, chosenCloudRoots: [])
        #expect(await engine.performReceivedFile(seed).result.disposition == .succeeded)
        let input = seed.destination
        if mode == .nonblankTail || mode == .damagedFooter {
            let file = try FileHandle(forUpdating: input)
            defer { try? file.close() }
            let location = mode == .nonblankTail ? 89 << 20 : (96 << 20) + 70
            try file.seek(toOffset: UInt64(location))
            let prior = try #require(try file.read(upToCount: 1)?.first)
            try file.seek(toOffset: UInt64(location))
            try file.write(contentsOf: Data([prior ^ 0xff]))
            try file.synchronize()
        }
        func find(_ url: URL) async throws -> FileEntry {
            let listing = try await LocalFileSystem().boundedEntries(in: folder, within: folder)
            return try #require(listing.entries.first { $0.url == url })
        }
        let row = try await find(input)
        if mode == .damagedFooter {
            await #expect(throws: RawDiskImageLayout.Failure.invalidLayout) {
                try await RawDiskImageLayout.inspectGUIDGrowth(row, excluding: [])
            }
            return
        }
        let old = try await RawDiskImageLayout.inspect(row, excluding: [])
        let offer = mode == .grow ? try await RawDiskImageLayout.inspectGUIDGrowth(row, excluding: [])
            : try await RawDiskImageLayout.inspectGUIDShrink(row, excluding: [])
        let selected = try await engine.observeSelection([folder, input], preventingMaterialization: true)
        let requested = mode == .grow ? 100 : 84
        let original = try Data(contentsOf: input, options: .mappedIfSafe)
        let inputDigest = SHA256.hash(data: original)
        #expect(offer.isFixedVHD && offer.maximumOutputSizeMiB == 1_023)
        await #expect(throws: FileOperationFailure.invalidRequest) {
            try await offer.prepareCopy(of: row, sizeMiB: requested, named: "Wrong.img", observing: selected, excluding: [], using: engine)
        }
        func prepare() async throws -> ReceivedFilePlan {
            try await offer.prepareCopy(of: row, sizeMiB: requested, named: "Resized.vhd", observing: selected, excluding: [], using: engine)
        }
        if mode == .nonblankTail {
            await #expect(throws: FileOperationFailure.sourceChanged) { try await prepare() }
            #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("Resized.vhd").path))
        } else {
            let plan = try await prepare()
            let result = await engine.performReceivedFile(plan)
            #expect(result.result.disposition == .succeeded)
            let output = try Data(contentsOf: plan.destination, options: .mappedIfSafe)
            let checked = try await RawDiskImageLayout.inspect(try await find(plan.destination), excluding: [])
            let unchanged = 1_024..<(min(requested, 96) * (1 << 20) - 16_896)
            #expect(output.count == (requested << 20) + 512 && output[unchanged] == original[unchanged])
            #expect(checked.imageFormat == .fixedVHD && checked.fixedVHDIdentifier != old.fixedVHDIdentifier
                && checked.fixedVHDIdentifier != nil && checked.diskGUID == old.diskGUID && checked.partitions == old.partitions)
            if mode == .grow {
                let unused = ((96 << 20) - 16_896)..<((requested << 20) - 16_896)
                #expect(output[unused].allSatisfy { $0 == 0 })
            }
            let cold = RecoverableFileOperations(journalDirectory: history)
            #expect(await cold.undo(recordID: try #require(result.recordID)).result.disposition == .succeeded)
            #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
        }
        #expect(try SHA256.hash(data: Data(contentsOf: input, options: .mappedIfSafe)) == inputDigest)
    }

    enum GUIDShrinkCase: CaseIterable, Sendable { case sector512, sector4096, removedTailData, changedAfterReview }

    enum MappedGUIDCapacityCase: CaseIterable, Sendable {
        case growVHDX, shrinkVHDX, nonzeroVHDXTail, growQCOW2, shrinkQCOW2, nonzeroQCOW2Tail
    }

    @Test(arguments: MappedGUIDCapacityCase.allCases)
    func changesMappedGUIDCapacityOnlyInASeparateRawImage(_ mode: MappedGUIDCapacityCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = root.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let folder = try await engine.observeSelection([root], preventingMaterialization: true)
        let vhdx = [.growVHDX, .shrinkVHDX, .nonzeroVHDXTail].contains(mode)
        let growing = mode == .growVHDX || mode == .growQCOW2
        let nonzeroTail = mode == .nonzeroVHDXTail || mode == .nonzeroQCOW2Tail
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 160))
        let blank = try await engine.prepareBlankDiskImage(.init(layout: .guidExFAT, size: size, volumeLabel: "Retained",
            trailingUnallocatedMiB: 80, logicalSectorSize: vhdx ? .fourKiB : .bytes512), named: "Source.img", in: root,
            observing: folder, chosenCloudRoots: [])
        try #require(await engine.performReceivedFile(blank).result.disposition == .succeeded)
        do {
            let seed = try FileHandle(forUpdating: blank.destination)
            defer { try? seed.close() }
            try seed.seek(toOffset: 17 << 20)
            try seed.write(contentsOf: Data("Retained generated data".utf8))
            if nonzeroTail {
                try seed.seek(toOffset: 130 << 20)
                try seed.write(contentsOf: Data([0xC1]))
            }
            try seed.synchronize()
        }
        func row(at url: URL) async throws -> FileEntry {
            let rows = try await LocalFileSystem().boundedEntries(in: root, within: root).entries
            return try #require(rows.first { $0.url == url })
        }
        let raw = try await row(at: blank.destination)
        let sourceLayout = try await RawDiskImageLayout.inspect(raw, excluding: [])
        let guest = try Data(contentsOf: raw.url, options: .mappedIfSafe)
        let selection = try await engine.observeSelection([root, raw.url], preventingMaterialization: true)
        let wrapped: ReceivedFilePlan
        if vhdx {
            let writer = try await VHDXDiskImage.inspectFixedCopy(raw, excluding: [])
            wrapped = try await writer.prepareCopy(of: raw, named: "Before.vhdx", observing: selection, excluding: [], using: engine)
        } else {
            let writer = try await QCOW2Conversion.inspect(raw, excluding: [])
            wrapped = try await writer.prepareCopy(of: raw, named: "Before.qcow2", observing: selection, excluding: [], using: engine)
        }
        try #require(await engine.performReceivedFile(wrapped).result.disposition == .succeeded)
        let source = try await row(at: wrapped.destination)
        let bytes = try SHA256.hash(data: Data(contentsOf: source.url, options: .mappedIfSafe))
        let observed = try await engine.observeSelection([root, source.url], preventingMaterialization: true)
        let offer = if growing { try await RawDiskImageLayout.inspectGUIDGrowth(source, excluding: []) }
            else { try await RawDiskImageLayout.inspectGUIDShrink(source, excluding: []) }
        #expect(offer.rawSourceFormat == (vhdx ? "VHDX" : "QCOW2") && offer.partitionCount == 1)
        let newSize = growing ? 176 : 128, output = root.appendingPathComponent("Changed.img")
        let prepare = {
            try await offer.prepareCopy(of: source, sizeMiB: newSize, named: output.lastPathComponent, observing: observed,
                excluding: [], using: engine)
        }
        if nonzeroTail {
            await #expect(throws: FileOperationFailure.sourceChanged) { _ = try await prepare() }
            #expect(!FileManager.default.fileExists(atPath: output.path))
        } else {
            let result = await engine.performReceivedFile(try await prepare())
            try #require(result.result.disposition == .succeeded)
            let resultLayout = try await RawDiskImageLayout.inspect(row(at: output), excluding: [])
            let changed = try Data(contentsOf: output, options: .mappedIfSafe)
            let sector = vhdx ? 4_096 : 512, span = 16_384 + sector
            let oldMirror = guest.count - span, newMirror = changed.count - span
            let prefix = (2 * sector)..<min(oldMirror, newMirror)
            #expect(resultLayout.scheme == .guid && resultLayout.logicalSectorBytes == sector && resultLayout.imageFormat == .raw)
            #expect(changed.count == newSize << 20 && resultLayout.partitions == sourceLayout.partitions && resultLayout.diskGUID == sourceLayout.diskGUID)
            #expect(guest[prefix] == changed[prefix] && guest[oldMirror..<(oldMirror + 16_384)] == changed[newMirror..<(newMirror + 16_384)])
            if growing { #expect(changed[oldMirror..<newMirror].allSatisfy { $0 == 0 }) }
            let cold = RecoverableFileOperations(journalDirectory: history)
            let undone = await cold.undo(recordID: try #require(result.recordID))
            #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path))
        }
        #expect(try SHA256.hash(data: Data(contentsOf: source.url, options: .mappedIfSafe)) == bytes)
    }

    enum PrimaryMBRCapacity: CaseIterable, Sendable {
        case grow, shrink, rawSuffixShrink, occupiedTail, bootable, mappedGrowth, mappedOccupiedTail, fixedGrowth
        case hfsGrowth, hfsXShrink, hfsBootBlocks
    }

    enum AppleMapCapacityCase: CaseIterable, Sendable {
        case grow, shrink, occupiedTail, noTrailingFree, bootEntry
        case fixedGrow, fixedShrink, fixedOccupiedFooterBoundary, mappedGrow, mappedShrink, mappedOccupiedTail
    }

    @Test(arguments: AppleMapCapacityCase.allCases)
    func resizesOnlyExplicitTrailingFreeAppleMapSpace(_ scenario: AppleMapCapacityCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = root.appendingPathComponent("History", isDirectory: true)
        let operations = RecoverableFileOperations(journalDirectory: history)
        let fixed = [.fixedGrow, .fixedShrink, .fixedOccupiedFooterBoundary].contains(scenario)
        let mapped = [.mappedGrow, .mappedShrink, .mappedOccupiedTail].contains(scenario)
        let occupied = [.occupiedTail, .fixedOccupiedFooterBoundary, .mappedOccupiedTail].contains(scenario)
        let fixture = root.appendingPathComponent("Original File.txt")
        try Data("Keep this generated file inside the HFS volume.\n".utf8).write(to: fixture, options: .withoutOverwriting)
        func row(_ url: URL) async throws -> FileEntry {
            try #require(try await LocalFileSystem().boundedEntries(in: root, within: root).entries.first { $0.url == url })
        }
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 100))
        let selection = try await operations.observeSelection([root, fixture], preventingMaterialization: true)
        let plan = try await operations.prepareBlankDiskImage(.init(layout: scenario == .grow ? .appleMapHFSPlus : .appleMapHFSX,
            size: size, volumeLabel: "STABLE", trailingUnallocatedMiB: scenario == .noTrailingFree ? 0 : 30),
            named: fixed ? "Original.vhd" : "Original.img", in: root, observing: selection,
            including: [try await row(fixture)], chosenCloudRoots: [])
        try #require(await operations.performReceivedFile(plan).result.disposition == .succeeded)
        if occupied || scenario == .bootEntry {
            let handle = try FileHandle(forWritingTo: plan.destination)
            defer { try? handle.close() }
            let byte: UInt64 = switch scenario {
            case .bootEntry: 2 * 512 + 92
            case .fixedOccupiedFooterBoundary: (80 << 20) + 16
            default: 96 << 20
            }
            try handle.seek(toOffset: byte)
            try handle.write(contentsOf: Data([0x81]))
        }
        let flat = try await row(plan.destination)
        let input: FileEntry
        if mapped {
            let witness = try await operations.observeSelection([root, flat.url], preventingMaterialization: true)
            let wrapper: ReceivedFilePlan
            if scenario == .mappedGrow {
                let converter = try await VHDXDiskImage.inspectFixedCopy(flat, excluding: [])
                wrapper = try await converter.prepareCopy(of: flat, named: "Original.vhdx", observing: witness, excluding: [], using: operations)
            } else {
                let converter = try await QCOW2Conversion.inspect(flat, excluding: [])
                wrapper = try await converter.prepareCopy(of: flat, named: "Original.qcow2", observing: witness, excluding: [], using: operations)
            }
            try #require(await operations.performReceivedFile(wrapper).result.disposition == .succeeded)
            input = try await row(wrapper.destination)
        } else { input = flat }
        let original = try Data(contentsOf: flat.url, options: .mappedIfSafe).prefix(100 << 20)
        let originalDigest = try SHA256.hash(data: Data(contentsOf: input.url, options: .mappedIfSafe))
        if scenario == .noTrailingFree || scenario == .bootEntry {
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
                try await RawDiskImageLayout.inspectCapacityResize(input, shrinking: false, excluding: [])
            }
            #expect(try SHA256.hash(data: Data(contentsOf: input.url, options: .mappedIfSafe)) == originalDigest)
            return
        }
        let shrinking = ![.grow, .fixedGrow, .mappedGrow].contains(scenario)
        let offer = try await RawDiskImageLayout.inspectCapacityResize(input, shrinking: shrinking, excluding: [])
        let sizeMiB = shrinking ? 80 : 104
        let capacity = UInt64(sizeMiB) << 20
        try #require(offer.scheme == .applePartitionMap && offer.partitionCount == 1,
            "The checked map identifies the volume without counting free or map entries.")
        #expect(offer.sizesMiB.contains(sizeMiB) && !offer.sizesMiB.contains(100)
            && offer.isFixedVHD == fixed && offer.savesRawFromWrapper == mapped)
        if shrinking { #expect(offer.sizesMiB.lowerBound == 71) }
        let witness = try await operations.observeSelection([root, input.url], preventingMaterialization: true)
        if occupied {
            let name = fixed ? "Unexpected.vhd" : "Unexpected.img"
            await #expect(throws: FileOperationFailure.sourceChanged) {
                try await offer.prepareCopy(of: input, sizeMiB: sizeMiB, named: name, observing: witness,
                    excluding: [], using: operations)
            }
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path))
        } else {
            // The flat generated guest is the independent contents oracle for
            // both wrappers. VHDX container metadata uses a separate inspector.
            let checked = try await RawDiskImageLayout.inspect(flat, excluding: [])
            let free = try #require(checked.partitions.last)
            let copy = try await offer.prepareCopy(of: input, sizeMiB: sizeMiB, named: fixed ? "Resized.vhd" : "Resized.img", observing: witness,
                excluding: [], using: operations)
            let result = await operations.performReceivedFile(copy)
            try #require(result.result.disposition == .succeeded)
            let resized = try await RawDiskImageLayout.inspect(row(copy.destination), excluding: [])
            #expect(resized.scheme == .applePartitionMap && resized.byteCount == capacity
                && resized.partitions.dropLast().elementsEqual(checked.partitions.dropLast())
                && resized.partitions.last?.id == free.id && resized.partitions.last?.bytes == free.bytes.lowerBound..<capacity)
            let modified = try Data(contentsOf: copy.destination, options: .mappedIfSafe)
            let end = min(original.count, Int(capacity))
            let record = free.id * 512
            let preserved = [0..<4, 8..<(record + 12), (record + 16)..<(record + 84), (record + 88)..<end]
            #expect(preserved.allSatisfy { original[$0] == modified[$0] })
            #expect(modified[end..<Int(capacity)].allSatisfy { $0 == 0 } && modified.count == Int(capacity) + (fixed ? 512 : 0))
            #expect(!fixed || resized.fixedVHDIdentifier != nil && resized.fixedVHDIdentifier != checked.fixedVHDIdentifier)
            let cold = RecoverableFileOperations(journalDirectory: history)
            #expect(await cold.undo(recordID: try #require(result.recordID)).result.disposition == .succeeded)
            #expect(!FileManager.default.fileExists(atPath: copy.destination.path))
        }
        #expect(try SHA256.hash(data: Data(contentsOf: input.url, options: .mappedIfSafe)) == originalDigest)
    }

    @Test(arguments: PrimaryMBRCapacity.allCases)
    func resizesOnlyNonbootablePrimaryMBRMedia(_ scenario: PrimaryMBRCapacity) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = root.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let chosen = try await engine.observeSelection([root], preventingMaterialization: true)
        let mapped = scenario == .mappedGrowth || scenario == .mappedOccupiedTail
        let fixed = scenario == .fixedGrowth
        let occupiedTail = scenario == .occupiedTail || scenario == .mappedOccupiedTail
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 160))
        let layout: BlankDiskImageOptions.Layout = switch scenario {
        case .hfsGrowth, .hfsBootBlocks: .mbrHFSPlus
        case .hfsXShrink: .mbrHFSX
        default: .fat16
        }
        let plan = try await engine.prepareBlankDiskImage(.init(layout: layout, size: size, volumeLabel: "STABLE", trailingUnallocatedMiB: 80),
            named: fixed ? "Original.vhd" : "Original.img", in: root, observing: chosen, chosenCloudRoots: [])
        try #require(await engine.performReceivedFile(plan).result.disposition == .succeeded)
        if occupiedTail || scenario == .bootable || scenario == .hfsBootBlocks {
            let marker = try FileHandle(forWritingTo: plan.destination)
            defer { try? marker.close() }
            try marker.seek(toOffset: scenario == .bootable ? 446 : scenario == .hfsBootBlocks ? 1 << 20 : 150 << 20)
            try marker.write(contentsOf: Data([0x80]))
        }
        func row(_ url: URL) async throws -> FileEntry {
            try #require(try await LocalFileSystem().boundedEntries(in: root, within: root).entries.first { $0.url == url })
        }
        let sourceURL: URL
        if scenario == .rawSuffixShrink {
            sourceURL = root.appendingPathComponent("Original.raw")
            try FileManager.default.moveItem(at: plan.destination, to: sourceURL)
        } else { sourceURL = plan.destination }
        let flat = try await row(sourceURL)
        let source: FileEntry
        if mapped {
            let selection = try await engine.observeSelection([root, flat.url], preventingMaterialization: true)
            let converter = try await QCOW2Conversion.inspect(flat, excluding: [])
            let wrapped = try await converter.prepareCopy(of: flat, named: "Original.qcow2",
                observing: selection, excluding: [], using: engine)
            try #require(await engine.performReceivedFile(wrapped).result.disposition == .succeeded)
            source = try await row(wrapped.destination)
        } else { source = flat }
        let shrinking = scenario != .grow && scenario != .mappedGrowth && scenario != .fixedGrowth && scenario != .hfsGrowth
        if scenario == .bootable || scenario == .hfsBootBlocks {
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
                try await RawDiskImageLayout.inspectCapacityResize(source, shrinking: true, excluding: [])
            }
            return
        }
        let image = try await RawDiskImageLayout.inspectCapacityResize(source, shrinking: shrinking, excluding: [])
        let target = shrinking ? 128 : 164
        try #require(image.scheme == .masterBootRecord && image.sizesMiB.contains(target) && !image.sizesMiB.contains(160)
            && image.isFixedVHD == fixed && image.savesRawFromWrapper == mapped)
        let selection = try await engine.observeSelection([root, source.url], preventingMaterialization: true)
        let filename = fixed ? "Separate.vhd" : "Separate.img"
        let original = try Data(contentsOf: flat.url, options: .mappedIfSafe)
        let digest = try SHA256.hash(data: Data(contentsOf: source.url, options: .mappedIfSafe))
        if occupiedTail {
            await #expect(throws: FileOperationFailure.sourceChanged) {
                try await image.prepareCopy(of: source, sizeMiB: target, named: filename, observing: selection, excluding: [], using: engine)
            }
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(filename).path))
        } else {
            let offer = try await image.prepareCopy(of: source, sizeMiB: target, named: filename,
                observing: selection, excluding: [], using: engine)
            let result = await engine.performReceivedFile(offer)
            try #require(result.result.disposition == .succeeded)
            let before = try await RawDiskImageLayout.inspect(source, excluding: [])
            let after = try await RawDiskImageLayout.inspect(try await row(offer.destination), excluding: [])
            #expect(after.scheme == .masterBootRecord && after.partitions == before.partitions && after.byteCount == UInt64(target) << 20)
            let bytes = try Data(contentsOf: offer.destination, options: .mappedIfSafe)
            let guestBytes = Int(after.byteCount)
            let kept = min(guestBytes, Int(before.byteCount))
            #expect(bytes.count == guestBytes + (fixed ? 512 : 0) && bytes.prefix(kept) == original.prefix(kept)
                && bytes[kept..<guestBytes].allSatisfy { $0 == 0 })
            #expect(!fixed || after.fixedVHDIdentifier != nil && after.fixedVHDIdentifier != before.fixedVHDIdentifier)
            let cold = RecoverableFileOperations(journalDirectory: history)
            let undone = await cold.undo(recordID: try #require(result.recordID))
            #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: offer.destination.path))
        }
        #expect(try SHA256.hash(data: Data(contentsOf: source.url, options: .mappedIfSafe)) == digest)
    }

    @Test(arguments: GUIDShrinkCase.allCases)
    func shrinksOnlyAZeroFilledGPTTail(_ variant: GUIDShrinkCase) async throws {
        let scope = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: scope) }
        let files = scope.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
        let history = scope.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let sector = variant == .sector4096 ? 4_096 : 512
        let seed = files.appendingPathComponent("Seed.img")
        var seedBytes = Self.image(sector: sector, microsoft: true, partitionName: [0x96ea], fullGUIDTable: true)
        seedBytes[33] = 0xA5
        seedBytes[41 * sector + 5] = 0xD9
        try seedBytes.write(to: seed, options: .withoutOverwriting)
        func row(for url: URL) async throws -> FileEntry {
            let listing = try await LocalFileSystem().boundedEntries(in: files, within: files)
            return try #require(listing.entries.first { $0.url == url })
        }
        let seedRow = try await row(for: seed)
        let selectedSeed = try await engine.observeSelection([files, seed], preventingMaterialization: true)
        let growth = try await RawDiskImageLayout.inspectGUIDGrowth(seedRow, excluding: [])
        let originalPlan = try await growth.prepareCopy(of: seedRow, sizeMiB: 96, named: "Original.img", observing: selectedSeed,
                                                        excluding: [], using: engine)
        let created = await engine.performReceivedFile(originalPlan)
        #expect(created.result.disposition == .succeeded)
        let source = originalPlan.destination
        func writeIntoRemovedTail() throws {
            let file = try FileHandle(forUpdating: source)
            defer { try? file.close() }
            try file.seek(toOffset: 90 << 20)
            try file.write(contentsOf: Data([0xE4]))
            try file.synchronize()
        }
        if variant == .removedTailData { try writeIntoRemovedTail() }
        let sourceRow = try await row(for: source)
        let selected = try await engine.observeSelection([files, source], preventingMaterialization: true)
        let layout = try await RawDiskImageLayout.inspect(sourceRow, excluding: [])
        let shrink = try await RawDiskImageLayout.inspectGUIDShrink(sourceRow, excluding: [])
        #expect(shrink.smallerSizesMiB == 64...95)
        await #expect(throws: FileOperationFailure.invalidRequest) {
            try await shrink.prepareCopy(of: sourceRow, sizeMiB: 63, named: "Too Small.img", observing: selected,
                                         excluding: [], using: engine)
        }
        let output = files.appendingPathComponent("Smaller.img")
        let prepare = {
            try await shrink.prepareCopy(of: sourceRow, sizeMiB: 80, named: output.lastPathComponent, observing: selected,
                                         excluding: [], using: engine)
        }
        if variant == .removedTailData {
            await #expect(throws: FileOperationFailure.sourceChanged) { try await prepare() }
            #expect(!FileManager.default.fileExists(atPath: output.path))
            return
        }
        let plan = try await prepare()
        if variant == .changedAfterReview { try writeIntoRemovedTail() }
        let original = try Data(contentsOf: source, options: .mappedIfSafe)
        let digest = SHA256.hash(data: original)
        let result = await engine.performReceivedFile(plan)
        if variant == .changedAfterReview {
            #expect(result.result.disposition == .failed && !FileManager.default.fileExists(atPath: output.path))
            #expect(original[90 << 20] == 0xE4)
        } else {
            #expect(result.result.disposition == .succeeded)
            let smaller = try Data(contentsOf: output, options: .mappedIfSafe)
            let changed = try Self.read(smaller)
            let newMirror = smaller.count - 16_384 - sector, oldMirror = original.count - 16_384 - sector
            #expect(smaller.count == 80 << 20 && smaller[33] == 0xA5)
            #expect(changed.diskGUID == layout.diskGUID && changed.partitions == layout.partitions)
            #expect(changed.guidUnallocatedRanges?.last?.upperBound == UInt64(newMirror))
            #expect(smaller[(2 * sector)..<newMirror] == original[(2 * sector)..<newMirror])
            #expect(smaller[newMirror..<(newMirror + 16_384)] == original[oldMirror..<(oldMirror + 16_384)])
            let cold = RecoverableFileOperations(journalDirectory: history)
            let undone = await cold.undo(recordID: try #require(result.recordID))
            #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path))
        }
        #expect(try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == digest)
    }

    enum MBRConversionCase: CaseIterable, Sendable {
        case fatPair, ext4, hfsPlus, hfsX, uncleanHFS, fat16Slot4, ntfsHeader, bootCode, active, frontData, lateFrontData
    }

    @Test(arguments: MBRConversionCase.allCases)
    func convertsPrimaryMBRImagesWithExactVolumeData(_ example: MBRConversionCase) async throws {
        let scope = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: scope) }
        let files = scope.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
        let history = scope.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let format: BlankDiskImageOptions.Layout = switch example {
        case .fatPair: .mbrExFATAndFAT32
        case .ext4: .mbrExt4
        case .hfsPlus, .uncleanHFS: .mbrHFSPlus
        case .hfsX: .mbrHFSX
        default: .fat16
        }
        let capacity = try #require(BlankDiskImageOptions.Size(rawValue: example == .fatPair ? 160 : 80))
        let seed = try await engine.prepareBlankDiskImage(.init(layout: format, size: capacity, volumeLabel: "Stored",
            secondVolumeLabel: "Stored Two", trailingUnallocatedMiB: 8), named: "Original.img", in: files,
            observing: engine.observeSelection([files], preventingMaterialization: true), chosenCloudRoots: [])
        let seeded = await engine.performReceivedFile(seed)
        try #require(seeded.result.disposition == .succeeded)
        let source = seed.destination
        func write(_ bytes: Data, at offset: UInt64) throws {
            let file = try FileHandle(forUpdating: source)
            defer { try? file.close() }
            try file.seek(toOffset: offset)
            try file.write(contentsOf: bytes)
            try file.synchronize()
        }
        func listing() async throws -> FileEntry {
            let entries = try await LocalFileSystem().boundedEntries(in: files, within: files).entries
            return try #require(entries.first { $0.url == source })
        }
        let originalSize = UInt64(capacity.rawValue) << 20
        try write(Data("Data outside the partitions".utf8), at: originalSize - 1024)
        if example == .fat16Slot4 {
            let bytes = try Data(contentsOf: source, options: .mappedIfSafe)
            let record = Data(bytes[446..<462])
            try write(Data(count: 16), at: 446)
            try write(record, at: 494)
        }
        if example == .ntfsHeader {
            let geometry = try await RawDiskImageLayout.inspect(listing(), excluding: [])
            let extent = try #require(geometry.partitions.first?.bytes)
            let boot = Self.ntfsBoot(sector: 512, volumeSectors: extent.count / 512)
            try write(Data([0x07]), at: 450)
            try write(boot, at: extent.lowerBound)
            try write(boot, at: extent.upperBound - 512)
        }
        if example == .bootCode { try write(Data([0x90]), at: 0) }
        if example == .active { try write(Data([0x80]), at: 446) }
        if example == .frontData { try write(Data([0xa7]), at: 3_072) }
        if example == .uncleanHFS {
            let geometry = try await RawDiskImageLayout.inspect(listing(), excluding: [])
            let extent = try #require(geometry.partitions.first?.bytes)
            try write(Data([0, 0, 8, 0]), at: extent.lowerBound + 1_028)
        }
        let listed = try await listing()
        if [.bootCode, .active, .frontData, .uncleanHFS].contains(example) {
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
                try await RawDiskImageLayout.inspectPrimaryMBRConversion(listed, excluding: [])
            }
            return
        }
        let before = try await RawDiskImageLayout.inspect(listed, excluding: [])
        let offer = try await RawDiskImageLayout.inspectPrimaryMBRConversion(listed, excluding: [])
        let observation = try await engine.observeSelection([files, source], preventingMaterialization: true)
        let plan = try await offer.prepareCopy(of: listed, named: "Converted.img", observing: observation,
            excluding: [], using: engine)
        if example == .lateFrontData { try write(Data([0x9a]), at: 3_072) }
        let original = try Data(contentsOf: source, options: .mappedIfSafe)
        let originalDigest = SHA256.hash(data: original)
        let published = await engine.performReceivedFile(plan)
        if example == .lateFrontData {
            #expect(published.result.disposition == .failed && !FileManager.default.fileExists(atPath: plan.destination.path))
        } else {
            try #require(published.result.disposition == .succeeded)
            let converted = try Data(contentsOf: plan.destination, options: .mappedIfSafe)
            let after = try Self.read(converted)
            let first = 34 * 512
            #expect(offer.outputByteCount == originalSize + (1 << 20) && converted.count == Int(offer.outputByteCount))
            #expect(before.scheme == .masterBootRecord && after.scheme == .guid && after.diskGUID != nil)
            #expect(offer.partitionCount == after.partitions.count && after.partitions.map(\.id) == before.partitions.map(\.id))
            #expect(after.partitions.map(\.bytes) == before.partitions.map(\.bytes))
            #expect(converted[first..<original.count] == original[first...])
            if example == .ext4 { #expect(after.partitions.first?.ext4Superblock?.uuid == before.partitions.first?.ext4Superblock?.uuid) }
            if example == .ntfsHeader { #expect(after.partitions.first?.ntfsBootRecord != nil) }
            if example == .hfsPlus || example == .hfsX {
                let volume = try #require(after.partitions.first)
                #expect(volume.kind == .macOSExtended && volume.guidEntry?.type == UUID(uuidString: "48465300-0000-11AA-AA11-00306543ECAC"))
                #expect(volume.hfsVolumeHeader == before.partitions.first?.hfsVolumeHeader
                    && volume.hfsVolumeHeader?.format == (example == .hfsX ? .hfsX : .hfsPlus))
            }
            let cold = RecoverableFileOperations(journalDirectory: history)
            let undone = await cold.undo(recordID: try #require(published.recordID))
            #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
        }
        #expect(try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == originalDigest)
    }

    enum WrappedPrimaryMBRCase: CaseIterable, Sendable {
        case fixedVHD, fixedVHDX, qcow2, damagedFooter, disguisedFooter, contiguousDMG, compressedDMG, changedDMG, bootableDMG
    }

    @Test(arguments: WrappedPrimaryMBRCase.allCases)
    func convertsPrimaryMBRGuestsToSeparateRawGUIDImages(_ variant: WrappedPrimaryMBRCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = root.appendingPathComponent("Files", isDirectory: true), history = root.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 80))
        let blank = try await engine.prepareBlankDiskImage(.init(layout: .mbrExt4, size: size, volumeLabel: "Stored ext4",
            trailingUnallocatedMiB: 4), named: "Guest.img", in: files,
            observing: engine.observeSelection([files], preventingMaterialization: true), chosenCloudRoots: [])
        try #require(await engine.performReceivedFile(blank).result.disposition == .succeeded)
        let guestURL = blank.destination
        let author = try FileHandle(forUpdating: guestURL)
        try author.seek(toOffset: UInt64(size.rawValue << 20) - 512)
        try author.write(contentsOf: Data([0xd8, 0x02, 0xff]))
        try author.synchronize()
        try author.close()
        func row(at url: URL) async throws -> FileEntry {
            let rows = try await LocalFileSystem().boundedEntries(in: files, within: files).entries
            return try #require(rows.first { $0.url == url })
        }
        let guest = try await row(at: guestURL)
        let observed = try await engine.observeSelection([files, guestURL], preventingMaterialization: true)
        let carrier: ReceivedFilePlan? = switch variant {
        case .fixedVHD, .damagedFooter, .disguisedFooter:
            try await RawDiskImageLayout.inspectFixedVHDConversion(guest, excluding: []).prepareCopy(of: guest,
                named: "Original.vhd", observing: observed, excluding: [], using: engine)
        case .fixedVHDX:
            try await VHDXDiskImage.inspectFixedCopy(guest, excluding: []).prepareCopy(of: guest,
                named: "Original.vhdx", observing: observed, excluding: [], using: engine)
        case .qcow2:
            try await QCOW2Conversion.inspect(guest, excluding: []).prepareCopy(of: guest,
                named: "Original.qcow2", observing: observed, excluding: [], using: engine)
        case .contiguousDMG, .compressedDMG, .changedDMG, .bootableDMG: nil
        }
        var sourceURL: URL
        if let carrier {
            try #require(await engine.performReceivedFile(carrier).result.disposition == .succeeded)
            sourceURL = carrier.destination
        } else {
            // The bootable fixture changes sector zero before packing the guest image.
            var payload = try Data(contentsOf: guestURL)
            if variant == .bootableDMG { payload[446] = 0x80 }
            let image = if variant == .contiguousDMG {
                try payload + UDIFImageFooter(guestBytes: UInt64(payload.count)).encode(
                    crc: UDIFImageFooter.checksum(payload, updating: 0))
            } else { try Self.udif(payload, firstRunBytes: 16 << 10, checksummed: true, tables: .split) }
            sourceURL = files.appendingPathComponent("Original.dmg")
            try image.write(to: sourceURL, options: .withoutOverwriting)
        }
        if variant == .damagedFooter {
            let corrupt = try FileHandle(forUpdating: sourceURL)
            try corrupt.seek(toOffset: UInt64(size.rawValue << 20) + 64)
            try corrupt.write(contentsOf: Data([0xff, 0xff, 0xff, 0xff]))
            try corrupt.synchronize()
            try corrupt.close()
        } else if variant == .disguisedFooter {
            let raw = files.appendingPathComponent("Misleading.raw")
            try FileManager.default.moveItem(at: sourceURL, to: raw)
            sourceURL = raw
        }
        let source = try await row(at: sourceURL)
        if variant == .damagedFooter || variant == .disguisedFooter || variant == .bootableDMG {
            await #expect(throws: RawDiskImageLayout.Failure.self) {
                try await RawDiskImageLayout.inspectPrimaryMBRConversion(source, excluding: [])
            }
            return
        }
        let digest = try SHA256.hash(data: Data(contentsOf: sourceURL, options: .mappedIfSafe))
        let offer = try await RawDiskImageLayout.inspectPrimaryMBRConversion(source, excluding: [])
        if sourceURL.pathExtension == "dmg" { #expect(offer.sourceContainer == "read-only DMG") }
        let plan = try await offer.prepareCopy(of: source, named: "Converted.img",
            observing: engine.observeSelection([files, sourceURL], preventingMaterialization: true), excluding: [], using: engine)
        if variant == .changedDMG {
            let file = try FileHandle(forUpdating: sourceURL)
            defer { try? file.close() }
            try file.seek(toOffset: 4_096)
            try file.write(contentsOf: Data([0xff]))
            try file.synchronize()
            let result = await engine.performReceivedFile(plan)
            #expect(result.result.disposition == .failed && !FileManager.default.fileExists(atPath: plan.destination.path))
            return
        }
        let outcome = await engine.performReceivedFile(plan)
        try #require(outcome.result.disposition == .succeeded)
        let output = try Data(contentsOf: plan.destination, options: .mappedIfSafe)
        let original = try Data(contentsOf: guestURL, options: .mappedIfSafe)
        let map = try Self.read(output), oldMap = try Self.read(original)
        let preserved = (34 * 512)..<original.count
        #expect(output.count == original.count + (1 << 20) && output[preserved] == original[preserved])
        #expect(map.scheme == .guid && map.partitions.first?.bytes == oldMap.partitions.first?.bytes)
        #expect(map.partitions.first?.ext4Superblock == oldMap.partitions.first?.ext4Superblock)
        let inverse = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(outcome.recordID))
        #expect(inverse.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
        #expect(try SHA256.hash(data: Data(contentsOf: sourceURL, options: .mappedIfSafe)) == digest)
    }

    enum GUIDToMBRCase: CaseIterable, Sendable {
        case fatPair, fat16, ext4, hfsPlus, hfsX, hfsStartup, fourKiB, efi, startupCode, lateChange
    }

    @Test(arguments: GUIDToMBRCase.allCases)
    func replacesOnlyTheTwoGUIDMapsWhenCreatingPrimaryMBR(_ mode: GUIDToMBRCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = root.appendingPathComponent("Files", isDirectory: true), history = root.appendingPathComponent("History", isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let format: BlankDiskImageOptions.Layout = switch mode {
        case .fatPair: .guidExFATAndFAT32
        case .fat16: .guidFAT16
        case .efi: .guidEFIAndExFAT
        case .hfsPlus, .hfsStartup: .guidHFSPlus
        case .hfsX: .guidHFSX
        default: .guidExt4
        }
        let size = try #require(BlankDiskImageOptions.Size(rawValue: mode == .efi ? 340 : mode == .fatPair ? 160 : 80))
        let ready = try await engine.prepareBlankDiskImage(.init(layout: format, size: size, volumeLabel: "STORED",
            secondVolumeLabel: "BACKUP", trailingUnallocatedMiB: 4, logicalSectorSize: mode == .fourKiB ? .fourKiB : .bytes512),
            named: "Original.img", in: files, observing: engine.observeSelection([files], preventingMaterialization: true),
            chosenCloudRoots: [])
        try #require(await engine.performReceivedFile(ready).result.disposition == .succeeded)
        let input = ready.destination
        func write(_ bytes: Data, at offset: UInt64) throws {
            let file = try FileHandle(forUpdating: input)
            defer { try? file.close() }
            try file.seek(toOffset: offset)
            try file.write(contentsOf: bytes)
            try file.synchronize()
        }
        try write(Data([0xd8, 0x02, 0xff]), at: 32 << 10)
        if mode == .startupCode { try write(Data([0x90]), at: 0) }
        if mode == .hfsStartup {
            let rows = try await LocalFileSystem().boundedEntries(in: files, within: files).entries
            let row = try #require(rows.first { $0.url == input })
            let image = try await RawDiskImageLayout.inspect(row, excluding: [])
            let extent = try #require(image.partitions.first?.bytes)
            try write(Data([0, 0, 0, 42]), at: extent.lowerBound + 1_104)
        }
        let entries = try await LocalFileSystem().boundedEntries(in: files, within: files).entries
        let row = try #require(entries.first { $0.url == input })
        if [.efi, .startupCode, .fourKiB, .hfsStartup].contains(mode) {
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) { try await RawDiskImageLayout.inspectGUIDToPrimaryMBR(row, excluding: []) }
            return
        }
        let source = try await RawDiskImageLayout.inspect(row, excluding: [])
        let offer = try await RawDiskImageLayout.inspectGUIDToPrimaryMBR(row, excluding: [])
        #expect(offer.partitionCount == source.partitions.count && offer.byteCount == source.byteCount)
        let selection = try await engine.observeSelection([files, input], preventingMaterialization: true)
        let plan = try await offer.prepareCopy(of: row, named: "Converted.img", observing: selection, excluding: [], using: engine)
        if mode == .lateChange { try write(Data([0xff]), at: 1_024) }
        let original = try Data(contentsOf: input, options: .mappedIfSafe), digest = SHA256.hash(data: original)
        let published = await engine.performReceivedFile(plan)
        if mode == .lateChange {
            #expect(published.result.disposition == .failed && !FileManager.default.fileExists(atPath: plan.destination.path))
        } else {
            try #require(published.result.disposition == .succeeded)
            let converted = try Data(contentsOf: plan.destination, options: .mappedIfSafe)
            let result = try Self.read(converted)
            let extent = (34 * 512)..<(converted.count - 33 * 512)
            #expect(converted.count == original.count && converted[extent] == original[extent])
            #expect(converted[512..<(34 * 512)].allSatisfy { $0 == 0 } && converted.suffix(33 * 512).allSatisfy { $0 == 0 })
            #expect(result.scheme == .masterBootRecord && result.diskGUID == nil && result.logicalSectorBytes == 512)
            #expect(result.partitions.map(\.id) == source.partitions.map(\.id) && result.partitions.map(\.bytes) == source.partitions.map(\.bytes))
            let types: [UInt8] = switch mode {
            case .fatPair: [0x07, 0x0c]
            case .fat16: [0x06]
            case .hfsPlus, .hfsX: [0xaf]
            default: [0x83]
            }
            let typeOffsets = stride(from: 450, through: 498, by: 16)
            let partitionTypes: [UInt8] = typeOffsets.map { converted[$0] }
            let usedTypes = partitionTypes.filter { $0 != 0 }
            #expect(usedTypes == types)
            if mode == .hfsPlus || mode == .hfsX {
                #expect(result.partitions.first?.hfsVolumeHeader == source.partitions.first?.hfsVolumeHeader
                    && result.partitions.first?.hfsVolumeHeader?.format == (mode == .hfsX ? .hfsX : .hfsPlus))
            }
            let undone = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(published.recordID))
            #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
        }
        #expect(try SHA256.hash(data: Data(contentsOf: input, options: .mappedIfSafe)) == digest)
    }

    enum NTFSPrimaryMapCopy: CaseIterable, Sendable {
        case checkedOffset, unsetOffset, foreignOffset, dirtyVolume, mismatchedBoot, rawSuffix, fixedVHD, damagedFooter, disguisedFooter
    }

    enum WrappedGUIDToMBRCase: CaseIterable, Sendable {
        case fixedVHDX, qcow2, fourKiBVHDX, contiguousDMG, splitDMG, changedDMG

        var sourceFormat: String {
            switch self {
            case .fixedVHDX, .fourKiBVHDX: "VHDX"
            case .qcow2: "QCOW2"
            case .contiguousDMG, .splitDMG, .changedDMG: "DMG"
            }
        }
    }

    @Test(arguments: WrappedGUIDToMBRCase.allCases)
    func replacesOnlyGUIDMapsInAFlattenedVirtualImage(_ variant: WrappedGUIDToMBRCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = root.appendingPathComponent("Files", isDirectory: true), history = root.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 80))
        let blank = try await engine.prepareBlankDiskImage(.init(layout: .guidExt4, size: size, volumeLabel: "Stored ext4",
            logicalSectorSize: variant == .fourKiBVHDX ? .fourKiB : .bytes512), named: "Guest.img", in: files,
            observing: engine.observeSelection([files], preventingMaterialization: true), chosenCloudRoots: [])
        try #require(await engine.performReceivedFile(blank).result.disposition == .succeeded)
        func row(at url: URL) async throws -> FileEntry {
            let rows = try await LocalFileSystem().boundedEntries(in: files, within: files).entries
            return try #require(rows.first { $0.url == url })
        }
        let guest = try await row(at: blank.destination)
        let original = try Data(contentsOf: guest.url, options: .mappedIfSafe)
        let wrapped: URL
        if variant.sourceFormat == "DMG" {
            let bytes = if variant == .contiguousDMG {
                try original + UDIFImageFooter(guestBytes: UInt64(original.count)).encode(
                    crc: UDIFImageFooter.checksum(original, updating: 0))
            } else { try Self.udif(original, firstRunBytes: 16 << 10, checksummed: true, tables: .split) }
            wrapped = files.appendingPathComponent("Original.dmg")
            try bytes.write(to: wrapped, options: .withoutOverwriting)
        } else {
            let selected = try await engine.observeSelection([files, guest.url], preventingMaterialization: true)
            let plan = if variant == .qcow2 {
                try await QCOW2Conversion.inspect(guest, excluding: []).prepareCopy(of: guest, named: "Original.qcow2",
                    observing: selected, excluding: [], using: engine)
            } else {
                try await VHDXDiskImage.inspectFixedCopy(guest, excluding: []).prepareCopy(of: guest, named: "Original.vhdx",
                    observing: selected, excluding: [], using: engine)
            }
            try #require(await engine.performReceivedFile(plan).result.disposition == .succeeded)
            wrapped = plan.destination
        }
        let source = try await row(at: wrapped)
        let digest = try SHA256.hash(data: Data(contentsOf: source.url, options: .mappedIfSafe))
        if variant == .fourKiBVHDX {
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
                try await RawDiskImageLayout.inspectGUIDToPrimaryMBR(source, excluding: [])
            }
            return
        }
        let offer = try await RawDiskImageLayout.inspectGUIDToPrimaryMBR(source, excluding: [])
        #expect(offer.rawSourceFormat == variant.sourceFormat && !offer.isFixedVHD && offer.partitionCount == 1)
        let destination = try await offer.prepareCopy(of: source, named: "Converted.img",
            observing: engine.observeSelection([files, source.url], preventingMaterialization: true), excluding: [], using: engine)
        if variant == .changedDMG {
            let file = try FileHandle(forUpdating: source.url)
            defer { try? file.close() }
            try file.seek(toOffset: 4096)
            try file.write(contentsOf: Data([0xff]))
            try file.synchronize()
            let refused = await engine.performReceivedFile(destination)
            #expect(refused.result.disposition == .failed && !FileManager.default.fileExists(atPath: destination.destination.path))
            return
        }
        let outcome = await engine.performReceivedFile(destination)
        try #require(outcome.result.disposition == .succeeded)
        let data = try Data(contentsOf: destination.destination, options: .mappedIfSafe)
        let inside = (34 * 512)..<(original.count - 33 * 512)
        let map = try Self.read(data), oldMap = try Self.read(original)
        #expect(data.count == original.count && data[inside] == original[inside] && data[450] == 0x83)
        #expect(data[512..<(34 * 512)].allSatisfy { $0 == 0 } && data.suffix(33 * 512).allSatisfy { $0 == 0 })
        #expect(map.scheme == .masterBootRecord && map.partitions.first?.ext4Superblock == oldMap.partitions.first?.ext4Superblock)
        let inverse = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(outcome.recordID))
        #expect(inverse.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: destination.destination.path))
        #expect(try SHA256.hash(data: Data(contentsOf: source.url, options: .mappedIfSafe)) == digest)
    }

    @Test(arguments: NTFSPrimaryMapCopy.allCases)
    func convertsCheckedNTFSDataFromGUIDToPrimaryMBR(_ scenario: NTFSPrimaryMapCopy) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let sector = 512, sectors = 4_096, capacity = 4 << 20
        let firstByte = 1 << 20
        var volume = Data(count: sector * sectors)
        var boot = Self.ntfsBoot(sector: sector, volumeSectors: sectors)
        let hiddenSectors = switch scenario {
        case .foreignOffset: firstByte / sector + 7
        case .unsetOffset: 0
        default: firstByte / sector
        }
        Self.write(UInt32(hiddenSectors), at: 28, in: &boot)
        let table = Self.ntfsFileRecord(0, name: "$MFT", streamCluster: 2)
        let details = Self.ntfsFileRecord(3, name: "$Volume", label: "Data 🧭", dirty: scenario == .dirtyVolume)
        for (offset, bytes) in [(0, boot), (volume.count - sector, boot), (8_192, table),
                                (11_264, details), (15_360, details), (160_183, Data([0x19, 0x32]))] {
            volume.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
        }
        if scenario == .mismatchedBoot { volume[volume.count - sector + 130] = 0x55 }
        let layout = try DiskImageCopyLayout.wrappingVolume(size: UInt64(volume.count), outputSize: UInt64(capacity),
            filesystem: .ntfs, name: "GUID data", diskID: UUID(), partitionID: UUID(), bootPatches: [], sectorSize: .bytes512)
        let carrier = try layout.readProjection(at: 0, count: capacity) { offset, length in
            volume.subdata(in: Int(offset)..<(Int(offset) + length))
        }
        var file = carrier
        if [.fixedVHD, .damagedFooter, .disguisedFooter].contains(scenario) {
            var footer = try FixedVHDFooter.make(capacity: UInt64(capacity))
            if scenario == .damagedFooter { footer[64] ^= 1 }
            file.append(footer)
        }
        let suffix = switch scenario {
        case .rawSuffix, .disguisedFooter: ".raw"
        case .fixedVHD, .damagedFooter: ".vhd"
        default: ".img"
        }
        let source = root.appendingPathComponent("GUID" + suffix)
        try file.write(to: source, options: .withoutOverwriting)
        let listing = try await LocalFileSystem().boundedEntries(in: root, within: root).entries
        let row = try #require(listing.first { $0.url == source })
        if scenario == .damagedFooter || scenario == .disguisedFooter {
            let failure: RawDiskImageLayout.Failure = scenario == .damagedFooter ? .invalidLayout : .unsupportedImageEncoding
            await #expect(throws: failure) { try await RawDiskImageLayout.inspectGUIDToPrimaryMBR(row, excluding: []) }
            return
        }
        let original = try await RawDiskImageLayout.inspect(row, excluding: [])
        let partition = try #require(original.partitions.first)
        #expect(partition.ntfsBootRecord?.volumeMetadata?.label == "Data 🧭")
        guard [.checkedOffset, .unsetOffset, .rawSuffix, .fixedVHD].contains(scenario) else {
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
                try await RawDiskImageLayout.inspectGUIDToPrimaryMBR(row, excluding: [])
            }
            return
        }
        let offer = try await RawDiskImageLayout.inspectGUIDToPrimaryMBR(row, excluding: [])
        let journal = root.appendingPathComponent("History")
        let engine = RecoverableFileOperations(journalDirectory: journal)
        let selection = try await engine.observeSelection([root, source], preventingMaterialization: true)
        #expect(offer.isFixedVHD == (scenario == .fixedVHD))
        let planned = try await offer.prepareCopy(of: row, named: offer.isFixedVHD ? "MBR.vhd" : "MBR.img",
            observing: selection, excluding: [], using: engine)
        let result = await engine.performReceivedFile(planned)
        try #require(result.result.disposition == .succeeded)
        let output = try Data(contentsOf: planned.destination)
        let checked = try Self.read(Data(output.prefix(capacity)))
        #expect(checked.scheme == .masterBootRecord && checked.diskGUID == nil && checked.partitions.count == 1)
        let converted = try #require(checked.partitions.first)
        #expect(output.count == file.count && output[446] == 0 && output[450] == 0x07)
        if offer.isFixedVHD {
            #expect(output.suffix(512) == file.suffix(512))
            #expect(output[(capacity - 33 * sector)..<capacity].allSatisfy { $0 == 0 })
        }
        #expect(converted.id == partition.id && converted.bytes == partition.bytes && converted.ntfsBootRecord == partition.ntfsBootRecord)
        let filesystemBytes = firstByte..<(firstByte + volume.count)
        #expect(output[filesystemBytes] == volume && output[(34 * sector)..<(capacity - 33 * sector)] == carrier[(34 * sector)..<(capacity - 33 * sector)])
        let undone = await RecoverableFileOperations(journalDirectory: journal).undo(recordID: try #require(result.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: planned.destination.path))
        #expect(try Data(contentsOf: source) == file)
    }

    enum StandaloneGUIDCase: CaseIterable, Sendable {
        case apfs, hfsX, ext4, fat16, fat32, fat32FourKiB, exFAT, exFATFourKiB, fusion, systemVolume, partitioned, changed, differentFATBoot

        var relocatesBoot: Bool { [.fat16, .fat32, .fat32FourKiB, .exFAT, .exFATFourKiB].contains(self) }
        var usesFourKiB: Bool { self == .exFATFourKiB || self == .fat32FourKiB }
    }

    @Test(arguments: StandaloneGUIDCase.allCases)
    func wrapsOnlyCheckedStandaloneVolumesInAGUIDImage(_ mode: StandaloneGUIDCase) async throws {
        let scope = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: scope) }
        let files = scope.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
        let history = scope.appendingPathComponent("History", isDirectory: true)
        let source = files.appendingPathComponent("Original.img")
        let engine = RecoverableFileOperations(journalDirectory: history)
        if [.apfs, .fusion, .systemVolume].contains(mode) {
            let image = Self.copyableAPFSExtent(fusion: mode == .fusion, roleFree: mode != .systemVolume)
            try image.write(to: source, options: .withoutOverwriting)
        } else {
            let format: BlankDiskImageOptions.Layout = switch mode {
            case .hfsX: .volumeHFSX
            case .partitioned: .guidHFSPlus
            case .fat16: .volumeFAT16
            case .fat32, .fat32FourKiB, .differentFATBoot: .volumeFAT32
            case .exFAT, .exFATFourKiB: .volumeExFAT
            default: .volumeExt4
            }
            let input = files.appendingPathComponent("NOTE.TXT")
            let inserted: [FileEntry]
            if mode.relocatesBoot {
                try Data("Generated file in wrapped volume\n".utf8).write(to: input, options: .withoutOverwriting)
                let chosen = try await LocalFileSystem().boundedEntries(in: files, within: files).entries.first { $0.url == input }
                inserted = [try #require(chosen)]
            } else { inserted = [] }
            let selection = try await engine.observeSelection([files] + inserted.map(\.url), preventingMaterialization: true)
            let label = mode.relocatesBoot || mode == .differentFATBoot ? "Source" : "Image Source"
            let size = try #require(BlankDiskImageOptions.Size(rawValue: mode == .fat32FourKiB ? 257 : 128))
            let author = try await engine.prepareBlankDiskImage(.init(layout: format, size: size,
                volumeLabel: label, logicalSectorSize: mode.usesFourKiB ? .fourKiB : .bytes512),
                named: source.lastPathComponent, in: files, observing: selection, including: inserted, chosenCloudRoots: [])
            let created = await engine.performReceivedFile(author)
            try #require(created.result.disposition == .succeeded)
            if mode == .differentFATBoot {
                let file = try FileHandle(forUpdating: source)
                try file.seek(toOffset: 6 * 512 + 71)
                try file.write(contentsOf: Data("X".utf8))
                try file.close()
            }
        }
        let listing = try await LocalFileSystem().boundedEntries(in: files, within: files).entries
        let row = try #require(listing.first { $0.url == source })
        if [.fusion, .systemVolume, .partitioned, .differentFATBoot].contains(mode) {
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
                try await RawDiskImageLayout.inspectVolumeGUIDCopy(row, excluding: [])
            }
            return
        }
        let volume = try await RawDiskImageLayout.inspect(row, excluding: [])
        let offered = try await RawDiskImageLayout.inspectVolumeGUIDCopy(row, excluding: [])
        let selected = try await engine.observeSelection([files, source], preventingMaterialization: true)
        let plan = try await offered.prepareCopy(of: row, named: "Wrapped.img", observing: selected, excluding: [], using: engine)
        if mode == .changed {
            let file = try FileHandle(forUpdating: source)
            try file.seek(toOffset: volume.byteCount - 1)
            try file.write(contentsOf: Data([0xc4]))
            try file.synchronize()
            try file.close()
        }
        let original = try Data(contentsOf: source, options: .mappedIfSafe)
        let digest = SHA256.hash(data: original)
        let result = await engine.performReceivedFile(plan)
        if mode == .changed {
            #expect(result.result.disposition == .failed && !FileManager.default.fileExists(atPath: plan.destination.path))
        } else {
            try #require(result.result.disposition == .succeeded)
            let copy = try Data(contentsOf: plan.destination, options: .mappedIfSafe)
            let observed = try Self.read(copy), partition = try #require(observed.partitions.first)
            let sector = mode.usesFourKiB ? 4_096 : 512
            let start = 1 << 20, end = start + original.count
            #expect(observed.scheme == .guid && observed.byteCount == offered.outputByteCount && observed.partitions.count == 1
                && observed.logicalSectorBytes == sector && offered.logicalSectorBytes == sector)
            #expect(partition.bytes == UInt64(start)..<UInt64(end) && partition.guidEntry?.identity != observed.diskGUID)
            if mode.relocatesBoot {
                var adjusted = Data(copy[start..<end])
                let offsets: [Range<Int>] = switch mode {
                case .fat16: [28..<32]
                case .fat32, .fat32FourKiB: [28..<32, (6 * sector + 28)..<(6 * sector + 32)]
                default: [64..<72, (12 * sector + 64)..<(12 * sector + 72),
                    (11 * sector)..<(12 * sector), (23 * sector)..<(24 * sector)]
                }
                for range in offsets { adjusted.replaceSubrange(range, with: original[range]) }
                #expect(adjusted == original && offered.adjustsBootOffsets && partition.kind == .basicData)
                let position = mode == .exFAT || mode == .exFATFourKiB ? 64 : 28
                let offset = copy.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: start + position, as: UInt32.self)) }
                #expect(offset == start / sector)
            } else {
                #expect(copy[start..<end] == original && !offered.adjustsBootOffsets)
            }
            #expect(copy[(2 * sector + 16_384)..<start].allSatisfy { $0 == 0 }
                && copy[end..<(copy.count - 16_384 - sector)].allSatisfy { $0 == 0 })
            #expect(partition.apfsHeader == volume.partitions.first?.apfsHeader
                && partition.hfsVolumeHeader == volume.partitions.first?.hfsVolumeHeader
                && partition.ext4Superblock == volume.partitions.first?.ext4Superblock
                && partition.fat16BootRecord == volume.partitions.first?.fat16BootRecord
                && partition.fat32BootRecord == volume.partitions.first?.fat32BootRecord
                && partition.exFATBootRecord == volume.partitions.first?.exFATBootRecord)
            let cold = RecoverableFileOperations(journalDirectory: history)
            let inverted = await cold.undo(recordID: try #require(result.recordID))
            #expect(inverted.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
        }
        #expect(try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == digest)
    }

    enum QCOW2Case: CaseIterable, Sendable {
        case version2, version3, explicitZero, aliasedData, aliasedTable, missingRefcount, externalParent, incompatible, compressed, truncated
    }

    @Test(arguments: QCOW2Case.allCases)
    func checksSelfContainedQCOW2GuestWithoutAttaching(_ mode: QCOW2Case) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Guest.qcow2"), cluster = 4 << 10
        let raw = Self.image(sector: 512, partitionName: [0x96ea],
            apfsExtent: Self.copyableAPFSExtent(fusion: false, roleFree: true), fullGUIDTable: true)
        let expected = try Self.read(raw)
        var wrapper = Data(count: 5 * cluster)
        func put<T: FixedWidthInteger>(_ value: T, _ offset: Int) { Self.writeBig(value, at: offset, in: &wrapper) }
        put(UInt32(0x5146_49fb), 0)
        put(UInt32(mode == .version2 ? 2 : 3), 4)
        put(UInt32(12), 20); put(UInt64(raw.count), 24)
        put(UInt32(1), 36); put(UInt64(3 * cluster), 40)
        put(UInt64(cluster), 48); put(UInt32(1), 56)
        if mode != .version2 { put(UInt32(4), 96); put(UInt32(104), 100) }
        put(UInt64(2 * cluster), cluster)
        let l2 = 4 * cluster, copied: UInt64 = 1 << 63
        put(copied | UInt64(l2), 3 * cluster)
        var zeroSlot: Int?
        for offset in stride(from: 0, to: raw.count, by: cluster) {
            let extent = raw[offset..<(offset + cluster)], slot = l2 + 8 * (offset / cluster)
            if extent.allSatisfy({ $0 == 0 }) { zeroSlot = slot; continue }
            put(copied | UInt64(wrapper.count), slot)
            wrapper.append(extent)
        }
        for index in 0..<(wrapper.count / cluster) { put(UInt16(1), 2 * cluster + 2 * index) }
        switch mode {
        case .version2, .version3: break
        case .explicitZero: put(UInt64(1), try #require(zeroSlot))
        case .aliasedData:
            let first = wrapper.withUnsafeBytes { UInt64(bigEndian: $0.loadUnaligned(fromByteOffset: l2, as: UInt64.self)) }
            put(first, l2 + 8)
        case .aliasedTable: put(copied | UInt64(2 * cluster), 3 * cluster)
        case .missingRefcount: put(UInt16(0), 2 * cluster)
        case .externalParent: put(UInt64(128), 8); put(UInt32(4), 16)
        case .incompatible: put(UInt64(1 << 4), 72)
        case .compressed: put(UInt64(1 << 62) | UInt64(5 * cluster), l2)
        case .truncated: wrapper.removeLast()
        }
        try wrapper.write(to: file, options: .withoutOverwriting)
        let listing = try await LocalFileSystem().boundedEntries(in: root, within: root)
        let row = try #require(listing.entries.first { $0.url == file })
        #expect(RawDiskImageLayout.supports(row) && RawDiskImageLayout.supportsPartitionCopy(row)
            && !RawDiskImageLayout.supportsGUIDPartitionNaming(row))
        if [.version2, .version3, .explicitZero].contains(mode) {
            let actual = try await RawDiskImageLayout.inspect(row, excluding: [])
            #expect(actual.imageFormat == .qcow2 && actual.byteCount == UInt64(raw.count)
                && actual.scheme == expected.scheme && actual.diskGUID == expected.diskGUID
                && actual.partitions == expected.partitions && !actual.canVerifyAPFSPartition(2))
            let history = root.appendingPathComponent("History"), engine = RecoverableFileOperations(journalDirectory: history)
            let witness = try await engine.observeSelection([root, file], preventingMaterialization: true)
            let conversion = try await QCOW2Conversion.inspect(row, excluding: [])
            let plan = try await conversion.prepareCopy(of: row, named: "Expanded.img", observing: witness, excluding: [], using: engine)
            let copied = await engine.performReceivedFile(plan)
            try #require(copied.result.disposition == .succeeded)
            #expect(try Data(contentsOf: plan.destination) == raw)
            let undone = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(copied.recordID))
            #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
        } else {
            let unsupported = [.externalParent, .incompatible, .compressed].contains(mode)
            await #expect(throws: unsupported ? RawDiskImageLayout.Failure.unsupportedImageEncoding : .invalidLayout) {
                try await RawDiskImageLayout.inspect(row, excluding: [])
            }
            await #expect(throws: RawDiskImageLayout.Failure.self) { try await QCOW2Conversion.inspect(row, excluding: []) }
        }
        #expect(try Data(contentsOf: file) == wrapper)
    }

    @Test func roundTripsARecognizedRawDiskThroughSelfContainedQCOW2() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = root.appendingPathComponent("Files", isDirectory: true), history = root.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let folder = try await engine.observeSelection([files], preventingMaterialization: true)
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 68))
        let source = try await engine.prepareBlankDiskImage(.init(layout: .guidExFAT, size: size, volumeLabel: "Source"),
            named: "Input.img", in: files, observing: folder, chosenCloudRoots: [])
        try #require(await engine.performReceivedFile(source).result.disposition == .succeeded)
        let original = try Data(contentsOf: source.destination, options: .mappedIfSafe)
        func current(_ file: URL) async throws -> FileEntry {
            let listing = try await LocalFileSystem().boundedEntries(in: files, within: files)
            return try #require(listing.entries.first { $0.url == file })
        }
        let row = try await current(source.destination)
        let selection = try await engine.observeSelection([files, row.url], preventingMaterialization: true)
        let serialize = try await QCOW2Conversion.inspect(row, excluding: [])
        #expect(!serialize.sourceIsQCOW2 && serialize.capacity == UInt64(original.count))
        await #expect(throws: FileOperationFailure.invalidRequest) {
            try await serialize.prepareCopy(of: row, named: "Wrong.img", observing: selection, excluding: [], using: engine)
        }
        let encoded = try await serialize.prepareCopy(of: row, named: "Separate.qcow2", observing: selection, excluding: [], using: engine)
        let created = await engine.performReceivedFile(encoded)
        try #require(created.result.disposition == .succeeded)
        let image = try await current(encoded.destination)
        let sourceLayout = try await RawDiskImageLayout.inspect(row, excluding: [])
        let imageLayout = try await RawDiskImageLayout.inspect(image, excluding: [])
        #expect(imageLayout.imageFormat == .qcow2 && imageLayout.diskGUID == sourceLayout.diskGUID
            && imageLayout.partitions == sourceLayout.partitions)
        let packed = try Data(contentsOf: encoded.destination, options: .mappedIfSafe)
        #expect(packed.count == original.count + 5 * (64 << 10))
        #expect(packed.suffix(from: 5 * (64 << 10)) == original)
        let flatten = try await QCOW2Conversion.inspect(image, excluding: [])
        let chosenImage = try await engine.observeSelection([files, image.url], preventingMaterialization: true)
        let raw = try await flatten.prepareCopy(of: image, named: "Expanded.img", observing: chosenImage, excluding: [], using: engine)
        let rebuilt = await engine.performReceivedFile(raw)
        try #require(rebuilt.result.disposition == .succeeded)
        #expect(try Data(contentsOf: raw.destination, options: .mappedIfSafe) == original)
        let cold = RecoverableFileOperations(journalDirectory: history)
        for result in [rebuilt, created] {
            let inversed = await cold.undo(recordID: try #require(result.recordID))
            #expect(inversed.result.disposition == .succeeded)
        }
        #expect(!FileManager.default.fileExists(atPath: encoded.destination.path) && !FileManager.default.fileExists(atPath: raw.destination.path))
        #expect(try Data(contentsOf: source.destination, options: .mappedIfSafe) == original)
    }

    enum GUIDNameCase: CaseIterable, Sendable {
        case sector512, sector4096, systemRole, changed, occupied, fixedVHD, changedVHD, fixedVHDX, fourKiBVHDX, changedVHDX
        case qcow2, changedQCOW2
    }

    @Test(arguments: GUIDNameCase.allCases)
    func renamesOnlyOneCheckedGUIDPartitionInANewImage(_ mode: GUIDNameCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = root.appendingPathComponent("Files", isDirectory: true), history = root.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let vhd = mode == .fixedVHD || mode == .changedVHD
        let vhdx = mode == .fixedVHDX || mode == .fourKiBVHDX || mode == .changedVHDX
        let qcow2 = mode == .qcow2 || mode == .changedQCOW2
        let raw = files.appendingPathComponent(vhd ? "Before.vhd" : "Before.img")
        let sector = mode == .sector4096 || mode == .fourKiBVHDX ? 4_096 : 512
        let guest = Self.copyableAPFSExtent(fusion: false, roleFree: mode != .systemRole)
        var bytes = Self.image(sector: sector, partitionName: [0x96ea], apfsExtent: guest, fullGUIDTable: true,
            diskSectors: vhdx || qcow2 ? (4 << 20) / sector : nil)
        let capacity = bytes.count
        bytes[32] = 0xa1
        if vhd { bytes.append(try FixedVHDFooter.make(capacity: UInt64(capacity))) }
        try bytes.write(to: raw, options: .withoutOverwriting)
        func listed(_ url: URL) async throws -> FileEntry {
            let listing = try await LocalFileSystem().boundedEntries(in: files, within: files).entries
            return try #require(listing.first { $0.url == url })
        }
        let source: URL
        if vhdx {
            let rawRow = try await listed(raw)
            let wrap = try await VHDXDiskImage.inspectFixedCopy(rawRow, excluding: [])
            let wrapper = try await wrap.prepareCopy(of: rawRow, named: "Before.vhdx",
                observing: engine.observeSelection([files, raw], preventingMaterialization: true), excluding: [], using: engine)
            try #require(await engine.performReceivedFile(wrapper).result.disposition == .succeeded)
            source = wrapper.destination
        } else if qcow2 {
            let rawRow = try await listed(raw)
            let wrap = try await QCOW2Conversion.inspect(rawRow, excluding: [])
            let wrapper = try await wrap.prepareCopy(of: rawRow, named: "Before.qcow2",
                observing: engine.observeSelection([files, raw], preventingMaterialization: true), excluding: [], using: engine)
            try #require(await engine.performReceivedFile(wrapper).result.disposition == .succeeded)
            source = wrapper.destination
        } else { source = raw }
        var retainedContainer = vhdx || qcow2 ? try Data(contentsOf: source) : nil
        let row = try await listed(source)
        if mode == .systemRole {
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
                try await RawDiskImageLayout.inspectGUIDPartitionNames(row, excluding: [])
            }
            return
        }
        let offer = try await RawDiskImageLayout.inspectGUIDPartitionNames(row, excluding: [])
        let partition = try #require(offer.partitions.first)
        let expectedFormat: String? = if vhdx { "VHDX" } else if qcow2 { "QCOW2" } else { nil }
        #expect(offer.isFixedVHD == vhd && offer.rawCopySourceFormat == expectedFormat && offer.partitions.count == 1 && partition.id == 2
            && partition.apfsHeader?.volumes?.first?.role == .unassigned)
        let label = "Rapports 🧭"
        #expect(offer.accepts(label, for: partition.id) && !offer.accepts(label, for: 1) && !offer.accepts("", for: 2)
                && !offer.accepts("Bad\u{202e}", for: 2) && !offer.accepts("A\u{2028}B", for: 2)
                && !offer.accepts(String(repeating: "🧭", count: 18), for: 2))
        let witness = try await engine.observeSelection([files, source], preventingMaterialization: true)
        if vhd {
            await #expect(throws: FileOperationFailure.invalidRequest) {
                try await offer.prepareCopy(of: row, partition: 2, label: label, named: "Wrong.img", observing: witness, excluding: [], using: engine)
            }
        }
        if vhdx || qcow2 {
            await #expect(throws: FileOperationFailure.invalidRequest) {
                try await offer.prepareCopy(of: row, partition: 2, label: label, named: "Wrong.\(source.pathExtension)",
                    observing: witness, excluding: [], using: engine)
            }
        }
        let plan = try await offer.prepareCopy(of: row, partition: 2, label: label, named: vhd ? "After.vhd" : "After.img", observing: witness,
            excluding: [], using: engine)
        let canary = Data("Occupied name stays".utf8)
        if mode == .occupied { try canary.write(to: plan.destination, options: .withoutOverwriting) }
        if mode == .changed {
            let file = try FileHandle(forUpdating: source)
            try file.seek(toOffset: 41 * UInt64(sector) + 15)
            try file.write(contentsOf: canary)
            try file.synchronize()
            try file.close()
            bytes.replaceSubrange((41 * sector + 15)..<(41 * sector + 15 + canary.count), with: canary)
        }
        if mode == .changedVHD {
            let footer = try FixedVHDFooter.make(capacity: UInt64(capacity))
            let file = try FileHandle(forUpdating: source)
            try file.seek(toOffset: UInt64(capacity))
            try file.write(contentsOf: footer)
            try file.close()
            bytes.replaceSubrange(capacity..<bytes.count, with: footer)
        }
        if mode == .changedVHDX {
            let header: UInt64 = 64 << 10
            let file = try FileHandle(forUpdating: source)
            try file.seek(toOffset: header)
            try file.write(contentsOf: Data([0x61]))
            try file.close()
            retainedContainer?[Int(header)] = 0x61
        }
        if mode == .changedQCOW2 {
            let featureFlag: UInt64 = 79
            let file = try FileHandle(forUpdating: source)
            try file.seek(toOffset: featureFlag)
            try file.write(contentsOf: Data([1]))
            try file.close()
            retainedContainer?[Int(featureFlag)] = 1
        }
        let result = await engine.performReceivedFile(plan)
        if mode == .occupied {
            let retained = try Data(contentsOf: plan.destination)
            #expect(result.result.disposition == .failed && retained == canary)
        } else if [.changed, .changedVHD, .changedVHDX, .changedQCOW2].contains(mode) {
            #expect(result.result.disposition == .failed && !FileManager.default.fileExists(atPath: plan.destination.path))
        } else {
            try #require(result.result.disposition == .succeeded)
            let output = try Data(contentsOf: plan.destination)
            let before = try Self.readImage(bytes, checkingFixedVHD: vhd), after = try Self.readImage(output, checkingFixedVHD: vhd)
            let changed = try #require(after.partitions.first { $0.id == 2 })
            let endOfData = capacity - 16_384 - sector
            #expect(after.logicalSectorBytes == sector && after.diskGUID == before.diskGUID
                && after.fixedVHDIdentifier == before.fixedVHDIdentifier && output.count == bytes.count)
            #expect(output.suffix(from: capacity) == bytes.suffix(from: capacity))
            #expect(after.partitions.first == before.partitions.first && changed.guidEntry?.name == label
                    && changed.guidEntry?.type == partition.guidEntry?.type && changed.guidEntry?.identity == partition.guidEntry?.identity
                    && changed.bytes == partition.bytes && changed.apfsHeader == partition.apfsHeader)
            #expect(output[..<sector] == bytes[..<sector] && output[(2 * sector + 16_384)..<endOfData] == bytes[(2 * sector + 16_384)..<endOfData])
            #expect(output[(2 * sector)..<(2 * sector + 16_384)] == output[endOfData..<(endOfData + 16_384)])
            let unchangedEntry = 2 * sector + 128
            #expect(output[unchangedEntry..<(unchangedEntry + 56)] == bytes[unchangedEntry..<(unchangedEntry + 56)])
            let undo = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(result.recordID))
            #expect(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
        }
        #expect(try Data(contentsOf: source) == (retainedContainer ?? bytes))
    }

    enum APFSVerificationContainer: CaseIterable, Sendable { case fixedVHD, fixedVHDX, qcow2 }

    @Test(arguments: ["vhd", "vhdx", "qcow2"])
    func editsCheckedPrimaryMBRPartitionsInDetachedVirtualDiskCopies(_ suffix: String) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = root.appendingPathComponent("History")
        let engine = RecoverableFileOperations(journalDirectory: history)
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 208))
        func listed(_ url: URL) async throws -> FileEntry {
            let entries = try await LocalFileSystem().boundedEntries(in: root, within: root).entries
            return try #require(entries.first { $0.url == url })
        }
        let raw = try await engine.prepareBlankDiskImage(.init(layout: .mbrExFATAndFAT32, size: size,
            volumeLabel: "Earlier", secondVolumeLabel: "KEPT", firstVolumeSizeMiB: 64, trailingUnallocatedMiB: 64),
            named: "Guest.img", in: root, observing: engine.observeSelection([root], preventingMaterialization: true), chosenCloudRoots: [])
        try #require(await engine.performReceivedFile(raw).result.disposition == .succeeded)
        let rawRow = try await listed(raw.destination)
        let sourceLayout = try await RawDiskImageLayout.inspect(rawRow, excluding: [])
        let first = try #require(sourceLayout.partitions.first)
        let second = try #require(sourceLayout.partitions.last)
        let rawSelection = try await engine.observeSelection([root, rawRow.url], preventingMaterialization: true)
        let wrapper: ReceivedFilePlan
        switch suffix {
        case "vhd":
            let conversion = try await RawDiskImageLayout.inspectFixedVHDConversion(rawRow, excluding: [])
            wrapper = try await conversion.prepareCopy(of: rawRow, named: "Source.vhd", observing: rawSelection, excluding: [], using: engine)
        case "vhdx":
            let conversion = try await VHDXDiskImage.inspectFixedCopy(rawRow, excluding: [])
            wrapper = try await conversion.prepareCopy(of: rawRow, named: "Source.vhdx", observing: rawSelection, excluding: [], using: engine)
        default:
            let conversion = try await QCOW2Conversion.inspect(rawRow, excluding: [])
            wrapper = try await conversion.prepareCopy(of: rawRow, named: "Source.qcow2", observing: rawSelection, excluding: [], using: engine)
        }
        try #require(await engine.performReceivedFile(wrapper).result.disposition == .succeeded)
        let source = try await listed(wrapper.destination)
        let sourceSelection = try await engine.observeSelection([root, source.url], preventingMaterialization: true)
        let original = try Data(contentsOf: source.url, options: .mappedIfSafe)
        let digest = SHA256.hash(data: original)
        let checked = try await RawDiskImageLayout.inspectEditablePartitions(source, excluding: [])
        #expect(checked.partitions == sourceLayout.partitions)
        #expect(checked.formats == [.exFAT, .fat32, .fat16, .hfsPlus, .hfsX, .ext4])
        let plan: ReceivedFilePlan
        let changing: Range<UInt64>
        switch suffix {
        case "vhd":
            changing = first.bytes
            plan = try await checked.prepareCopy(of: source, partition: first.id, format: .hfsX, label: "Formatted",
                named: "Edited.vhd", observing: sourceSelection, excluding: [], using: engine)
        case "vhdx":
            let addition = try await RawDiskImageLayout.inspectPartitionAddition(source, excluding: [])
            let space = try #require(addition.spaces.last)
            let length: UInt64 = 64 << 20
            changing = space.startByte..<(space.startByte + length)
            #expect(space.maximumSizeMiB == 64 && changing.upperBound == sourceLayout.byteCount)
            plan = try await addition.prepareCopy(of: source, in: space, format: .hfsPlus, label: "New", sizeMiB: 64,
                named: "Edited.img", observing: sourceSelection, excluding: [], using: engine)
        default:
            changing = first.bytes
            plan = try await checked.prepareCopyRemoving(first.id, from: source, named: "Edited.img",
                observing: sourceSelection, excluding: [], using: engine)
        }
        let result = await engine.performReceivedFile(plan)
        try #require(result.result.disposition == .succeeded)
        let row = try await listed(plan.destination)
        let after = try await RawDiskImageLayout.inspect(row, excluding: [])
        let bytes = try Data(contentsOf: row.url, options: .mappedIfSafe)
        let guest = try Data(contentsOf: rawRow.url, options: .mappedIfSafe)
        let low = Int(changing.lowerBound), high = Int(changing.upperBound)
        #expect(after.scheme == .masterBootRecord && after.byteCount == sourceLayout.byteCount)
        #expect(after.partitions.contains(second))
        #expect(bytes.prefix(446).elementsEqual(guest.prefix(446)))
        #expect(bytes[512..<low] == guest[512..<low] && bytes[high..<guest.count] == guest[high..<guest.count])
        if suffix == "vhd" {
            #expect(after.partitions.first?.hfsVolumeHeader?.checkedCatalog?.volumeLabel == "Formatted")
            #expect(after.partitions.first?.hfsVolumeHeader?.catalogComparison == .caseSensitive)
            #expect(bytes[450] == 0xaf)
            #expect(bytes.suffix(512) == original.suffix(512))
        } else if suffix == "vhdx" {
            #expect(after.partitions.count == 3 && after.partitions.last?.hfsVolumeHeader?.format == .hfsPlus)
            #expect(after.partitions.last?.hfsVolumeHeader?.checkedCatalog?.volumeLabel == "New" && bytes[482] == 0xaf)
        } else {
            #expect(after.partitions == [second] && bytes[low..<high].allSatisfy { $0 == 0 })
        }
        #expect(try SHA256.hash(data: Data(contentsOf: source.url, options: .mappedIfSafe)) == digest)
        let undo = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(result.recordID))
        #expect(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: row.url.path))
    }

    @Test func mappedPrimaryMBRWriterRefusesAChangeOutsideTheSelectedSlotAndExtent() throws {
        let capacity: UInt64 = 160 << 20
        let selected: Range<UInt64> = (65 << 20)..<(129 << 20)
        var empty = Data(count: 512)
        empty.replaceSubrange(510..<512, with: [0x55, 0xaa])
        let original = try DiskImageCopyLayout.insertPrimaryMBRPartition(.fat16, at: (1 << 20)..<(65 << 20), slot: 1, in: empty).bytes
        let insert = try DiskImageCopyLayout.insertPrimaryMBRPartition(.exFAT, at: selected, slot: 2, in: original)
        let projection = DiskImageCopyLayout(virtualBytes: capacity, blockBytes: 1 << 20, backingOffsets: .init(repeating: nil, count: 160))
        let volume = DiskImageCopyLayout.Replacement(offset: selected.lowerBound, bytes: Data([1]))
        let good = DiskImageCopyLayout(range: 0..<capacity, replacements: [insert, volume], partitionSource: .vacant(selected))
        _ = try projection.applyingMappedPartitionEdit(good)
        var collateral = insert.bytes
        collateral[450] = 0x0c
        let otherSlot = DiskImageCopyLayout.Replacement(offset: 0, expecting: original, bytes: collateral)
        let otherExtent = DiskImageCopyLayout.Replacement(offset: selected.upperBound, bytes: Data([1]))
        for replacements in [[otherSlot, volume], [insert, otherExtent]] {
            let bad = DiskImageCopyLayout(range: 0..<capacity, replacements: replacements, partitionSource: .vacant(selected))
            #expect(throws: FileOperationFailure.invalidRequest) { try projection.applyingMappedPartitionEdit(bad) }
        }
    }

    @Test(arguments: [false, true], [false, true])
    func copiesTheCheckedMappedPartitionAsAStandaloneVolume(_ vhdx: Bool, _ mbr: Bool) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = root.appendingPathComponent("History")
        let engine = RecoverableFileOperations(journalDirectory: history)
        let size = try #require(BlankDiskImageOptions.Size(rawValue: vhdx ? 66 : 64))
        let bytes = Data("Keep the selected volume data.\n".utf8)
        let note = root.appendingPathComponent("Note.txt")
        try bytes.write(to: note, options: .withoutOverwriting)
        func listed(_ url: URL) async throws -> FileEntry {
            let entries = try await LocalFileSystem().boundedEntries(in: root, within: root).entries
            return try #require(entries.first { $0.url == url })
        }
        let layout: BlankDiskImageOptions.Layout = vhdx ? (mbr ? .mbrExFAT : .guidExFAT) : (mbr ? .mbrExt4 : .guidExt4)
        let sector = vhdx && !mbr ? 4_096 : 512
        let raw = try await engine.prepareBlankDiskImage(.init(layout: layout, size: size,
            volumeLabel: "One Volume", logicalSectorSize: sector == 4_096 ? .fourKiB : .bytes512),
            named: "Guest.img", in: root, observing: engine.observeSelection([root, note], preventingMaterialization: true),
            including: [try await listed(note)], chosenCloudRoots: [])
        try #require(await engine.performReceivedFile(raw).result.disposition == .succeeded)
        let rawRow = try await listed(raw.destination)
        let rawSelection = try await engine.observeSelection([root, rawRow.url], preventingMaterialization: true)
        let wrapper: ReceivedFilePlan
        if vhdx {
            let conversion = try await VHDXDiskImage.inspectFixedCopy(rawRow, excluding: [])
            wrapper = try await conversion.prepareCopy(of: rawRow, named: "Source.vhdx", observing: rawSelection, excluding: [], using: engine)
        } else {
            let conversion = try await QCOW2Conversion.inspect(rawRow, excluding: [])
            wrapper = try await conversion.prepareCopy(of: rawRow, named: "Source.qcow2", observing: rawSelection, excluding: [], using: engine)
        }
        try #require(await engine.performReceivedFile(wrapper).result.disposition == .succeeded)
        let source = try await listed(wrapper.destination)
        let sourceSelection = try await engine.observeSelection([root, source.url], preventingMaterialization: true)
        let before = try SHA256.hash(data: Data(contentsOf: source.url, options: .mappedIfSafe))
        let copy = try await RawDiskImageLayout.inspectPartitionCopy(source, excluding: [])
        let part = try #require(copy.partitions.first)
        #expect(copy.partitions.count == 1 && part.bytes.lowerBound > 0)
        await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
            _ = try await copy.prepare(part.id + 1, of: source, named: "Unselected.img", observing: sourceSelection,
                excluding: [], using: engine)
        }
        let plan = try await copy.prepare(part.id, of: source, named: "Volume.img", observing: sourceSelection,
            excluding: [], using: engine)
        let result = await engine.performReceivedFile(plan)
        try #require(result.result.disposition == .succeeded)
        let output = try Data(contentsOf: plan.destination, options: .mappedIfSafe)
        let guest = try Data(contentsOf: rawRow.url, options: .mappedIfSafe)
        let expected = guest[Int(part.bytes.lowerBound)..<Int(part.bytes.upperBound)]
        #expect(output.count == part.bytes.count)
        let volume = try await RawDiskImageLayout.inspect(try await listed(plan.destination), excluding: [])
        #expect(volume.scheme == .volumeOnly && volume.partitions.first?.bytes == 0..<UInt64(output.count))
        if vhdx {
            let bootBytes = 24 * sector, backup = 12 * sector + 64
            #expect(volume.logicalSectorBytes == sector && volume.partitions.first?.exFATBootRecord == part.exFATBootRecord)
            #expect(output[64..<72] == Data(count: 8) && output[backup..<(backup + 8)] == Data(count: 8))
            #expect(output.dropFirst(bootBytes).elementsEqual(expected.dropFirst(bootBytes)))
        } else {
            #expect(volume.partitions.first?.ext4Superblock == part.ext4Superblock && output.elementsEqual(expected))
        }
        let undone = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(result.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
        #expect(try SHA256.hash(data: Data(contentsOf: source.url, options: .mappedIfSafe)) == before)
    }

    @Test
    func apfsAllocationUsesTheActualVolumeCapacity() throws {
        typealias Allocation = BlankDiskImageOptions.APFSAllocation
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 96))
        let whole = BlankDiskImageOptions(layout: .volumeAPFS, size: size)
        let partitioned = BlankDiskImageOptions(layout: .guidAPFS, size: size, trailingUnallocatedMiB: 16)
        let wholeCapacity = try #require(whole.volumeCapacities?.first)
        let partitionCapacity = try #require(partitioned.volumeCapacities?.first)
        #expect(Allocation(quotaMiB: 96).fits(capacityBytes: wholeCapacity))
        #expect(!Allocation(quotaMiB: 80).fits(capacityBytes: partitionCapacity))
        #expect(Allocation(reserveMiB: 16).fits(capacityBytes: partitionCapacity))
        #expect(Allocation(reserveMiB: 16, quotaMiB: 48).fits(capacityBytes: partitionCapacity))
        #expect(!Allocation(reserveMiB: 17, quotaMiB: 16).fits(capacityBytes: partitionCapacity))
        #expect(!Allocation(reserveMiB: -1).fits(capacityBytes: partitionCapacity))
        #expect(!Allocation(quotaMiB: Int.max).fits(capacityBytes: partitionCapacity))
    }

    @Test(arguments: APFSVerificationContainer.allCases)
    func verifiesOnlyTheCheckedAPFSGuestExtent(_ container: APFSVerificationContainer) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("History"))
        let scratch = root.appendingPathComponent("Scratch", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let seed = try await RawDiskImageLayout.prepareNewAPFSVolume(.init(layout: .guidAPFS,
            size: try #require(BlankDiskImageOptions.Size(rawValue: 80)), volumeLabel: "Checked Data"), named: "Guest.img",
            in: root, observing: engine.observeSelection([root], preventingMaterialization: true), excluding: [], using: engine)
        try #require(await engine.performReceivedFile(seed).result.disposition == .succeeded)
        func listed(_ url: URL) async throws -> FileEntry {
            let rows = try await LocalFileSystem().boundedEntries(in: root, within: root).entries
            return try #require(rows.first { $0.url == url })
        }
        let guest = try await listed(seed.destination)
        let observation = try await engine.observeSelection([root, guest.url], preventingMaterialization: true)
        let wrapped: ReceivedFilePlan
        switch container {
        case .fixedVHD:
            let conversion = try await RawDiskImageLayout.inspectFixedVHDConversion(guest, excluding: [])
            wrapped = try await conversion.prepareCopy(of: guest, named: "Disk.vhd", observing: observation, excluding: [], using: engine)
        case .fixedVHDX:
            let conversion = try await VHDXDiskImage.inspectFixedCopy(guest, excluding: [])
            wrapped = try await conversion.prepareCopy(of: guest, named: "Disk.vhdx", observing: observation, excluding: [], using: engine)
        case .qcow2:
            let conversion = try await QCOW2Conversion.inspect(guest, excluding: [])
            wrapped = try await conversion.prepareCopy(of: guest, named: "Disk.qcow2", observing: observation, excluding: [], using: engine)
        }
        try #require(await engine.performReceivedFile(wrapped).result.disposition == .succeeded)
        let row = try await listed(wrapped.destination)
        let vhdx = container == .fixedVHDX ? try await VHDXDiskImage.inspect(row, excluding: []) : nil
        let layout = if let vhdx { try await vhdx.inspectGuestLayout(row, excluding: []) }
            else { try await RawDiskImageLayout.inspect(row, excluding: []) }
        let id = try #require(layout.partitions.first?.id)
        #expect(layout.canVerifyAPFSPartition(id) && !layout.canVerifyAPFSPartition(id + 1))
        let digest = try SHA256.hash(data: Data(contentsOf: row.url, options: .mappedIfSafe))
        await #expect(throws: RawDiskImageLayout.Failure.unavailable) {
            try await layout.verifyAPFSImage(row, partitionID: id, observingVHDX: vhdx, excluding: [])
        }
        if vhdx != nil {
            await #expect(throws: RawDiskImageLayout.Failure.unavailable) {
                try await layout.verifyAPFSImage(row, partitionID: id, scratchDirectory: scratch, excluding: [])
            }
        }
        #expect(try await layout.verifyAPFSImage(row, partitionID: id, scratchDirectory: scratch, observingVHDX: vhdx, excluding: []))
        #expect(try SHA256.hash(data: Data(contentsOf: row.url, options: .mappedIfSafe)) == digest)
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
    }

    enum APFSVerificationDMGCase: CaseIterable, Sendable { case contiguous, compressedPartition, corruptPayload, uncheckedEnvelope }

    @Test(arguments: APFSVerificationDMGCase.allCases)
    func verifiesCheckedAPFSFromADetachedDMGWithoutPublishingIt(_ mode: APFSVerificationDMGCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let scratch = root.appendingPathComponent("Private Verification", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let engine = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("History", isDirectory: true))
        let partitioned = mode == .compressedPartition || mode == .corruptPayload
        let size = try #require(BlankDiskImageOptions.Size(rawValue: partitioned ? 66 : 64))
        let options = BlankDiskImageOptions(layout: partitioned ? .guidAPFS : .volumeAPFS, size: size, volumeLabel: "Checked APFS")
        let observation = try await engine.observeSelection([root], preventingMaterialization: true)
        let created = try await RawDiskImageLayout.prepareNewAPFSVolume(options, named: "Raw.img", in: root,
            observing: observation, excluding: [], using: engine)
        try #require(await engine.performReceivedFile(created).result.disposition == .succeeded)
        let raw = try Data(contentsOf: created.destination, options: .mappedIfSafe)
        let source = root.appendingPathComponent("Wrapped.dmg")
        let fixture: Data
        if mode == .contiguous {
            let footer = try UDIFImageFooter(guestBytes: UInt64(raw.count))
            fixture = try raw + footer.encode(crc: UDIFImageFooter.checksum(raw, updating: 0))
        } else {
            let firstRunBytes = 16 << 10, codec: UInt32 = 0x8000_0005
            let prefix = try Self.encode(Data(raw.prefix(firstRunBytes)), codec: codec)
            var encoded = try Self.udif(raw, firstRun: (codec, prefix), firstRunBytes: firstRunBytes,
                checksummed: mode != .uncheckedEnvelope, tables: .split)
            if mode == .corruptPayload { encoded[prefix.count + (16 << 20)] ^= 1 }
            fixture = encoded
        }
        try fixture.write(to: source, options: .withoutOverwriting)
        let rows = try await LocalFileSystem().boundedEntries(in: root, within: root).entries
        let row = try #require(rows.first { $0.url == source })
        let layout = try await RawDiskImageLayout.inspect(row, excluding: [])
        let target = partitioned ? layout.partitions.first?.id : nil
        #expect(layout.imageFormat == .udif)
        #expect((target.map(layout.canVerifyAPFSPartition) ?? layout.canVerifyAPFSImage) == (mode != .uncheckedEnvelope))
        await #expect(throws: RawDiskImageLayout.Failure.unavailable) {
            try await layout.verifyAPFSImage(row, partitionID: target, excluding: [])
        }
        switch mode {
        case .contiguous, .compressedPartition:
            #expect(try await layout.verifyAPFSImage(row, partitionID: target, scratchDirectory: scratch, excluding: []))
        case .corruptPayload:
            await #expect(throws: RawDiskImageLayout.Failure.invalidLayout) {
                try await layout.verifyAPFSImage(row, partitionID: target, scratchDirectory: scratch, excluding: [])
            }
        case .uncheckedEnvelope:
            await #expect(throws: RawDiskImageLayout.Failure.unavailable) {
                try await layout.verifyAPFSImage(row, partitionID: target, scratchDirectory: scratch, excluding: [])
            }
        }
        #expect(try Data(contentsOf: source, options: .mappedIfSafe) == fixture)
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
    }

    enum GUIDMoveCase: CaseIterable, Sendable {
        case fixedFAT16, rawFAT32, exFAT4KiB, apfs, hfsX, ext4, nonblank, fixedVHDX, qcow2, nonblankQCOW2
        case rawMBRHFSX, fixedMBRFAT32, mappedMBRExFAT, occupiedMBR, activeMBR, bootCodeMBR
        case appleMapHFSX, appleMapExact, appleMapOccupied, appleMapNoSpare, appleMapBootEntry
    }

    @Test(arguments: GUIDMoveCase.allCases)
    func movesCheckedPartitionsOnlyIntoZeroFilledSpace(_ mode: GUIDMoveCase) async throws {
        let folder = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let history = folder.appendingPathComponent("History")
        let engine = RecoverableFileOperations(journalDirectory: history)
        let fixed = mode == .fixedFAT16 || mode == .fixedMBRFAT32
        let mapped = [.fixedVHDX, .qcow2, .nonblankQCOW2, .mappedMBRExFAT].contains(mode)
        let nonblank = [.nonblank, .nonblankQCOW2, .occupiedMBR, .appleMapOccupied].contains(mode)
        let primaryMBR = [.rawMBRHFSX, .fixedMBRFAT32, .mappedMBRExFAT, .occupiedMBR, .activeMBR, .bootCodeMBR].contains(mode)
        let appleMap = [.appleMapHFSX, .appleMapExact, .appleMapOccupied, .appleMapNoSpare, .appleMapBootEntry].contains(mode)
        let sector = mode == .exFAT4KiB || mode == .fixedVHDX ? 4096 : 512
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 136))
        let layout: BlankDiskImageOptions.Layout = switch mode {
        case .fixedFAT16, .qcow2, .nonblankQCOW2: .guidFAT16
        case .exFAT4KiB, .fixedVHDX: .guidExFAT
        case .apfs: .guidAPFS
        case .hfsX: .guidHFSX
        case .ext4: .guidExt4
        case .rawFAT32, .nonblank: .guidFAT32
        case .rawMBRHFSX: .mbrHFSX
        case .fixedMBRFAT32, .occupiedMBR, .activeMBR, .bootCodeMBR: .fat32
        case .mappedMBRExFAT: .mbrExFAT
        case .appleMapHFSX, .appleMapOccupied, .appleMapNoSpare, .appleMapBootEntry: .appleMapHFSX
        case .appleMapExact: .appleMapHFSPlus
        }
        let seedFile = folder.appendingPathComponent("NOTE.TXT")
        func listed(_ url: URL) async throws -> FileEntry {
            let rows = try await LocalFileSystem().boundedEntries(in: folder, within: folder).entries
            return try #require(rows.first(where: { $0.url == url }))
        }
        let options = BlankDiskImageOptions(layout: layout, size: size, volumeLabel: "Before",
            trailingUnallocatedMiB: 68, logicalSectorSize: sector == 4096 ? .fourKiB : .bytes512)
        let input: ReceivedFilePlan
        if mode == .apfs {
            let selected = try await engine.observeSelection([folder], preventingMaterialization: true)
            input = try await RawDiskImageLayout.prepareNewAPFSVolume(options, named: "Input.img", in: folder,
                observing: selected, excluding: [], using: engine)
        } else {
            try Data("Keep this exact file in the partition.\n".utf8).write(to: seedFile, options: .withoutOverwriting)
            let seedRow = try await listed(seedFile)
            let selected = try await engine.observeSelection([folder, seedFile], preventingMaterialization: true)
            input = try await engine.prepareBlankDiskImage(options, named: fixed ? "Input.vhd" : "Input.img", in: folder,
                observing: selected, including: [seedRow], chosenCloudRoots: [])
        }
        try #require(await engine.performReceivedFile(input).result.disposition == .succeeded)
        let guest = input.destination
        let targetStart = 68 << 20
        if mode == .appleMapExact {
            // Match the free slot to the volume's exact existing size by
            // trimming the map partition's 64-block offset from the end.
            let file = try FileHandle(forUpdating: guest)
            defer { try? file.close() }
            let total = UInt32(136 * 2_048 - 64), length = UInt32(68 * 2_048 - 64)
            for (offset, value) in [(4, total), (3 * 512 + 12, length), (3 * 512 + 84, length)] {
                try file.seek(toOffset: UInt64(offset))
                try file.write(contentsOf: withUnsafeBytes(of: value.bigEndian) { Data($0) })
            }
            try file.truncate(atOffset: UInt64(total) * 512)
        }
        if mode == .appleMapNoSpare || mode == .appleMapBootEntry {
            let file = try FileHandle(forUpdating: guest)
            defer { try? file.close() }
            try file.seek(toOffset: mode == .appleMapNoSpare ? 4 * 512 : 2 * 512 + 91)
            try file.write(contentsOf: Data([mode == .appleMapNoSpare ? 0xe1 : 0x3f]))
        }
        if nonblank || mode == .activeMBR || mode == .bootCodeMBR {
            let file = try FileHandle(forUpdating: guest)
            let offset = mode == .activeMBR ? 446 : mode == .bootCodeMBR ? 0 : targetStart + (4 << 20)
            try file.seek(toOffset: UInt64(offset))
            try file.write(contentsOf: Data([mode == .activeMBR ? 0x80 : 0xe1]))
            try file.close()
        }
        let source: URL
        if mapped {
            let raw = try await listed(guest)
            let selection = try await engine.observeSelection([folder, guest], preventingMaterialization: true)
            let wrapped: ReceivedFilePlan
            if mode == .fixedVHDX {
                let writer = try await VHDXDiskImage.inspectFixedCopy(raw, excluding: [])
                wrapped = try await writer.prepareCopy(of: raw, named: "Input.vhdx", observing: selection, excluding: [], using: engine)
            } else {
                let writer = try await QCOW2Conversion.inspect(raw, excluding: [])
                wrapped = try await writer.prepareCopy(of: raw, named: "Input.qcow2", observing: selection, excluding: [], using: engine)
            }
            try #require(await engine.performReceivedFile(wrapped).result.disposition == .succeeded)
            source = wrapped.destination
        } else { source = guest }
        let before = try Data(contentsOf: guest, options: .mappedIfSafe)
        let originalDigest = try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe))
        let row = try await listed(source)
        if [.activeMBR, .bootCodeMBR, .appleMapNoSpare, .appleMapBootEntry].contains(mode) {
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
                try await RawDiskImageLayout.inspectPartitionMove(row, excluding: [])
            }
            #expect(try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == originalDigest)
            return
        }
        let offer = try await RawDiskImageLayout.inspectPartitionMove(row, excluding: [])
        let part = try #require(offer.partitions.first)
        let extent = try #require(offer.destinations(for: part.id).first)
        #expect(offer.partitions.count == 1 && extent.lowerBound.isMultiple(of: 1 << 20)
            && extent.count == part.bytes.count && !extent.overlaps(part.bytes))
        let witness = try await engine.observeSelection([folder, source], preventingMaterialization: true)
        await #expect(throws: FileOperationFailure.invalidRequest) {
            try await offer.prepareCopy(of: row, partition: part.id, to: part.bytes, named: "Bad.img", observing: witness, excluding: [], using: engine)
        }
        let outputName = fixed ? "Moved.vhd" : "Moved.img"
        if nonblank {
            await #expect(throws: FileOperationFailure.sourceChanged) {
                try await offer.prepareCopy(of: row, partition: part.id, to: extent, named: outputName, observing: witness, excluding: [], using: engine)
            }
            #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent(outputName).path))
            #expect(try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == originalDigest)
            return
        }
        let plan = try await offer.prepareCopy(of: row, partition: part.id, to: extent, named: outputName,
            observing: witness, excluding: [], using: engine)
        let result = await engine.performReceivedFile(plan)
        try #require(result.result.disposition == .succeeded)
        let outputRow = try await listed(plan.destination)
        let projected = try await RawDiskImageLayout.inspect(outputRow, excluding: [])
        let initial = try await RawDiskImageLayout.inspect(listed(guest), excluding: [])
        let moved = try #require(projected.partitions.first(where: { $0.id == part.id }))
        let scheme: RawDiskImageLayout.Scheme = if appleMap { .applePartitionMap } else if primaryMBR { .masterBootRecord } else { .guid }
        #expect(moved.bytes == extent && moved.guidEntry == part.guidEntry && projected.diskGUID == initial.diskGUID
                && projected.scheme == scheme
                && projected.fixedVHDIdentifier == initial.fixedVHDIdentifier && projected.logicalSectorBytes == sector)
        let after = try Data(contentsOf: plan.destination, options: .mappedIfSafe)
        let old = Int(part.bytes.lowerBound)..<Int(part.bytes.upperBound), new = Int(extent.lowerBound)..<Int(extent.upperBound)
        let bootSectors: Int = switch mode {
        case .fixedFAT16, .qcow2, .nonblankQCOW2: 1
        case .rawFAT32, .nonblank, .fixedMBRFAT32, .occupiedMBR, .activeMBR, .bootCodeMBR: 7
        case .exFAT4KiB, .fixedVHDX, .mappedMBRExFAT: 24
        case .apfs, .hfsX, .ext4, .rawMBRHFSX, .appleMapHFSX, .appleMapExact, .appleMapOccupied, .appleMapNoSpare, .appleMapBootEntry: 0
        }
        #expect(after[old] == Data(count: old.count)
                && after[(new.lowerBound + sector * bootSectors)..<new.upperBound] == before[(old.lowerBound + sector * bootSectors)..<old.upperBound])
        if appleMap {
            let free = try #require(initial.partitions.first(where: { $0.kind == .freeSpace }))
            let vacated = mode == .appleMapExact ? free.id : initial.partitions.count + 1
            #expect(moved.hfsVolumeHeader == part.hfsVolumeHeader)
            #expect(projected.partitions.first(where: { $0.id == vacated })?.bytes == part.bytes)
            #expect(projected.partitions.first(where: { $0.id == vacated })?.kind == .freeSpace)
            if mode != .appleMapExact {
                #expect(projected.partitions.first(where: { $0.id == free.id })?.bytes == extent.upperBound..<free.bytes.upperBound)
            }
            let map = try #require(initial.partitions.first(where: { $0.kind == .partitionMap }))
            #expect(projected.partitions.first(where: { $0.id == map.id }) == map && after[..<512] == before[..<512])
            #expect(after[(5 * 512)..<old.lowerBound] == before[(5 * 512)..<old.lowerBound])
        } else if primaryMBR {
            #expect(after[..<446] == before[..<446] && after[462..<sector] == before[462..<sector])
            #expect(after[sector..<old.lowerBound] == before[sector..<old.lowerBound]
                    && after[old.upperBound..<new.lowerBound] == before[old.upperBound..<new.lowerBound]
                    && after[new.upperBound...] == before[new.upperBound...])
        } else {
            #expect(after[..<sector] == before[..<sector])
        }
        #expect(after.suffix(from: Int(initial.byteCount)) == before.suffix(from: Int(initial.byteCount)))
        if mapped {
            let remaining = [(2 * sector + 16_384)..<old.lowerBound, old.upperBound..<new.lowerBound,
                new.upperBound..<(Int(initial.byteCount) - 16_384 - sector)]
            #expect(remaining.allSatisfy { before[$0] == after[$0] })
        }
        #expect(try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == originalDigest)
        if mode == .apfs {
            let scratch = folder.appendingPathComponent("Scratch", isDirectory: true)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            #expect(try await projected.verifyAPFSImage(outputRow, partitionID: moved.id, scratchDirectory: scratch, excluding: []))
            #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
        }
        let cold = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(result.recordID))
        #expect(cold.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
    }

    enum NTFSGUIDMoveCase: CaseIterable, Sendable {
        case offsetInFixedVHD, unsetOffset, foreignOffset, dirtyMetadata, compressedEarlier, compressedLater, compressedNonblank
    }

    @Test(arguments: NTFSGUIDMoveCase.allCases)
    func movesOnlyCheckedNTFSAndRebasesExactBootOffsets(_ mode: NTFSGUIDMoveCase) async throws {
        let folder = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixed = mode == .offsetInFixedVHD
        let compressed = [.compressedEarlier, .compressedLater, .compressedNonblank].contains(mode)
        let sector = 512, startLBA = mode == .compressedEarlier ? 8_192 : 2_048, volumeSectors = 4_096, diskSectors = 16_384
        let start = startLBA * sector, length = volumeSectors * sector
        let sourceRange = start..<(start + length)
        let hidden = mode == .unsetOffset ? 0 : mode == .foreignOffset ? startLBA + 7 : startLBA
        var carrier = Self.image(sector: sector, microsoft: true, fullGUIDTable: true,
            secondPartitionLBAs: startLBA..<(startLBA + volumeSectors), diskSectors: diskSectors)
        var boot = Self.ntfsBoot(sector: sector, volumeSectors: volumeSectors)
        Self.write(UInt32(hidden), at: 28, in: &boot)
        let mft = Self.ntfsFileRecord(0, name: "$MFT", streamCluster: 2)
        let volume = Self.ntfsFileRecord(3, name: "$Volume", label: "Checked NTFS", dirty: mode == .dirtyMetadata)
        for (offset, bytes) in [(0, boot), (length - sector, boot), (8_192, mft),
                                (11_264, volume), (15_360, volume), (160_000, Data("Exact data canary".utf8))] {
            carrier.replaceSubrange((start + offset)..<(start + offset + bytes.count), with: bytes)
        }
        let outside = (6 << 20) + 13
        carrier[outside] = 0xbb
        if mode == .compressedNonblank { carrier[(4 << 20) + 29] = 0x31 }
        if fixed { carrier.append(try FixedVHDFooter.make(capacity: UInt64(carrier.count))) }
        let packed = compressed ? try Self.udif(carrier, firstRunBytes: (2 << 20) + 193 * sector, checksummed: true, tables: .split) : carrier
        let source = folder.appendingPathComponent(compressed ? "Carrier.dmg" : fixed ? "Carrier.vhd" : "Carrier.img")
        try packed.write(to: source, options: .withoutOverwriting)
        let files = try await LocalFileSystem().boundedEntries(in: folder, within: folder).entries
        let row = try #require(files.first(where: { $0.url == source }))
        let before = if compressed { try Self.readImage(carrier) } else { try await RawDiskImageLayout.inspect(row, excluding: []) }
        let partition = try #require(before.partitions.first(where: { $0.ntfsBootRecord != nil }))
        if mode == .foreignOffset || mode == .dirtyMetadata {
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
                try await RawDiskImageLayout.inspectPartitionMove(row, excluding: [])
            }
            return
        }
        let offer = try await RawDiskImageLayout.inspectPartitionMove(row, excluding: [])
        try #require(offer.partitions == [partition])
        let destination = try #require(offer.destinations(for: partition.id).first)
        if compressed {
            #expect(offer.rawCopySourceFormat == "DMG")
            #expect(destination.lowerBound == (mode == .compressedEarlier ? 1 << 20 : 3 << 20))
        }
        let history = folder.appendingPathComponent("History")
        let engine = RecoverableFileOperations(journalDirectory: history)
        let choice = try await engine.observeSelection([folder, source], preventingMaterialization: true)
        let plan = try await offer.prepareCopy(of: row, partition: partition.id, to: destination, named: fixed ? "Moved.vhd" : "Moved.img",
            observing: choice, excluding: [], using: engine)
        let copied = await engine.performReceivedFile(plan)
        if mode == .compressedNonblank {
            #expect(copied.result.disposition == .failed && !FileManager.default.fileExists(atPath: plan.destination.path))
            #expect(try Data(contentsOf: source) == packed)
            return
        }
        try #require(copied.result.disposition == .succeeded)
        let output = try Data(contentsOf: plan.destination)
        let after = try Self.readImage(output, checkingFixedVHD: fixed)
        let changed = try #require(after.partitions.first(where: { $0.id == partition.id }))
        #expect(changed.bytes == destination && changed.guidEntry == partition.guidEntry
            && changed.ntfsBootRecord?.volumeMetadata == partition.ntfsBootRecord?.volumeMetadata
            && after.diskGUID == before.diskGUID && after.fixedVHDIdentifier == before.fixedVHDIdentifier)
        var expected = carrier.subdata(in: sourceRange)
        let newHidden = hidden == 0 ? 0 : UInt32(destination.lowerBound / 512)
        for offset in [28, length - sector + 28] { Self.write(newHidden, at: offset, in: &expected) }
        #expect(output[Int(destination.lowerBound)..<Int(destination.upperBound)] == expected)
        #expect(output[sourceRange] == Data(count: length) && output.suffix(from: diskSectors * sector) == carrier.suffix(from: diskSectors * sector))
        #expect(output[outside] == carrier[outside] && output.prefix(512) == carrier.prefix(512))
        #expect(try Data(contentsOf: source) == packed)
        let cold = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(copied.recordID))
        #expect(cold.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
    }

    enum SectorConversionCase: CaseIterable, Sendable { case ext4To512, emptyTo4KiB, reservedBytes, unsupportedVolume, occupied }

    @Test(arguments: SectorConversionCase.allCases)
    func convertsCheckedGUIDSectorSizeInANewImage(_ scenario: SectorConversionCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = root.appendingPathComponent("Files", isDirectory: true), history = root.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let folder = try await engine.observeSelection([files], preventingMaterialization: true)
        let hasExt4 = scenario == .ext4To512 || scenario == .occupied
        let format: BlankDiskImageOptions.Layout = hasExt4 ? .guidExt4 : scenario == .unsupportedVolume ? .guidFAT32 : .guid
        let size = try #require(BlankDiskImageOptions.Size(rawValue: hasExt4 ? 72 : 64))
        let options = BlankDiskImageOptions(layout: format, size: size, volumeLabel: "Data", trailingUnallocatedMiB: hasExt4 ? 4 : 0,
            logicalSectorSize: hasExt4 ? .fourKiB : .bytes512)
        let seed = try await engine.prepareBlankDiskImage(options, named: "Input.img", in: files,
            observing: folder, chosenCloudRoots: [])
        let created = await engine.performReceivedFile(seed)
        try #require(created.result.disposition == .succeeded)
        if scenario == .reservedBytes {
            let handle = try FileHandle(forUpdating: seed.destination)
            try handle.seek(toOffset: 20_000)
            try handle.write(contentsOf: Data("Reserved source data".utf8))
            try handle.close()
        }
        let listing = try await LocalFileSystem().boundedEntries(in: files, within: files)
        let row = try #require(listing.entries.first { $0.url == seed.destination })
        if scenario == .unsupportedVolume || scenario == .reservedBytes {
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
                try await RawDiskImageLayout.inspectGUIDSectorConversion(row, excluding: [])
            }
            return
        }
        let offer = try await RawDiskImageLayout.inspectGUIDSectorConversion(row, excluding: [])
        let inputSector = hasExt4 ? 4_096 : 512
        let outputSector = hasExt4 ? 512 : 4_096
        #expect(offer.sourceSectorBytes == inputSector && offer.outputSectorBytes == outputSector)
        let before = try Data(contentsOf: seed.destination, options: .mappedIfSafe)
        let original = SHA256.hash(data: before)
        let input = try Self.read(before)
        let witness = try await engine.observeSelection([files, row.url], preventingMaterialization: true)
        let converted = try await offer.prepareCopy(of: row, named: "Result.img", observing: witness, excluding: [], using: engine)
        let existing = Data("Keep this occupied output".utf8)
        if scenario == .occupied { try existing.write(to: converted.destination, options: .withoutOverwriting) }
        let result = await engine.performReceivedFile(converted)
        if scenario == .occupied {
            let retained = try Data(contentsOf: converted.destination)
            #expect(result.result.disposition == .failed && retained == existing)
        } else {
            try #require(result.result.disposition == .succeeded)
            let after = try Data(contentsOf: converted.destination, options: .mappedIfSafe)
            let output = try Self.read(after)
            let payload = (16_384 + 2 * 4_096)..<(before.count - 16_384 - 4_096)
            #expect(after.count == before.count && output.diskGUID == input.diskGUID && output.partitions == input.partitions)
            #expect(output.logicalSectorBytes == outputSector && before[payload] == after[payload])
            #expect(after[outputSector..<(outputSector + 8)] == Data("EFI PART".utf8))
            #expect(after[458..<462].withUnsafeBytes {
                UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))
            } == UInt32(before.count / outputSector - 1))
            let inverse = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(result.recordID))
            #expect(inverse.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: converted.destination.path))
        }
        #expect(try SHA256.hash(data: Data(contentsOf: row.url, options: .mappedIfSafe)) == original)
    }

    enum FixedVHDConversionCase: CaseIterable, Sendable { case toVHD, toRaw, fourKiB, corruptFooter, savedState, occupied }

    @Test(arguments: FixedVHDConversionCase.allCases)
    func convertsOnlyCheckedFixedVHDAndRawContainers(_ scenario: FixedVHDConversionCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Images", isDirectory: true), history = root.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let operations = RecoverableFileOperations(journalDirectory: history)
        let observation = try await operations.observeSelection([directory], preventingMaterialization: true)
        let isVHD = [.toRaw, .corruptFooter, .savedState].contains(scenario)
        let input = try await operations.prepareBlankDiskImage(.init(layout: .guidExt4,
            size: try #require(BlankDiskImageOptions.Size(rawValue: 72)), volumeLabel: "Payload", trailingUnallocatedMiB: 4,
            logicalSectorSize: scenario == .fourKiB ? .fourKiB : .bytes512), named: isVHD ? "Input.vhd" : "Input.img",
            in: directory, observing: observation, chosenCloudRoots: [])
        let seed = await operations.performReceivedFile(input)
        try #require(seed.result.disposition == .succeeded)
        let guest = 72 << 20
        if scenario == .savedState || scenario == .corruptFooter {
            let file = try FileHandle(forUpdating: input.destination)
            try file.seek(toOffset: UInt64(guest))
            var footer = try #require(try file.read(upToCount: 512))
            if scenario == .savedState {
                footer[84] = 1
                footer.replaceSubrange(64..<68, with: Data(count: 4))
                let checksum = ~footer.reduce(UInt32(0)) { $0 + UInt32($1) }
                footer.replaceSubrange(64..<68, with: withUnsafeBytes(of: checksum.bigEndian) { Data($0) })
            } else { footer[67] ^= 0x80 }
            try file.seek(toOffset: UInt64(guest))
            try file.write(contentsOf: footer)
            try file.close()
        }
        let listed = try await LocalFileSystem().boundedEntries(in: directory, within: directory)
        let row = try #require(listed.entries.first { $0.url == input.destination })
        if scenario == .fourKiB || scenario == .savedState {
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) { try await RawDiskImageLayout.inspectFixedVHDConversion(row, excluding: []) }
            return
        }
        if scenario == .corruptFooter {
            await #expect(throws: RawDiskImageLayout.Failure.invalidLayout) { try await RawDiskImageLayout.inspectFixedVHDConversion(row, excluding: []) }
            return
        }
        let offer = try await RawDiskImageLayout.inspectFixedVHDConversion(row, excluding: [])
        #expect(offer.sourceIsVHD == isVHD && offer.byteCount == UInt64(guest))
        let before = try Data(contentsOf: row.url, options: .mappedIfSafe)
        let digest = SHA256.hash(data: before)
        let witness = try await operations.observeSelection([directory, row.url], preventingMaterialization: true)
        await #expect(throws: FileOperationFailure.invalidRequest) {
            try await offer.prepareCopy(of: row, named: isVHD ? "Wrong.vhd" : "Wrong.img", observing: witness, excluding: [], using: operations)
        }
        let plan = try await offer.prepareCopy(of: row, named: isVHD ? "After.img" : "After.vhd", observing: witness,
            excluding: [], using: operations)
        let canary = Data("Keep occupied".utf8)
        if scenario == .occupied { try canary.write(to: plan.destination, options: .withoutOverwriting) }
        let result = await operations.performReceivedFile(plan)
        if scenario == .occupied {
            let saved = try Data(contentsOf: plan.destination)
            #expect(result.result.disposition == .failed && saved == canary)
        } else {
            try #require(result.result.disposition == .succeeded)
            let output = try Data(contentsOf: plan.destination, options: .mappedIfSafe)
            #expect(output.count == guest + (isVHD ? 0 : 512))
            #expect(output.prefix(guest) == before.prefix(guest))
            let image = try RawDiskImageLayout.readImage(byteCount: UInt64(output.count), checkingFixedVHD: !isVHD) { offset, count in
                try #require(Int(offset) + count <= output.count)
                return output.subdata(in: Int(offset)..<(Int(offset) + count))
            }
            #expect(image.logicalSectorBytes == 512 && image.scheme == .guid && image.partitions.first?.ext4Superblock?.volumeLabel == "Payload")
            #expect(image.imageFormat == (isVHD ? .raw : .fixedVHD) && (image.fixedVHDIdentifier == nil) == isVHD)
            let cold = RecoverableFileOperations(journalDirectory: history)
            let undone = await cold.undo(recordID: try #require(result.recordID))
            #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
        }
        #expect(try SHA256.hash(data: Data(contentsOf: row.url, options: .mappedIfSafe)) == digest)
    }

    enum ReadOnlyDMGConversionCase: CaseIterable, Sendable {
        case toDMG, toRaw, wrongEnvelopeChecksum, corruptPayload, changedRawPayload, fourKiB, occupied
    }

    @Test(arguments: ReadOnlyDMGConversionCase.allCases)
    func copiesCheckedRawAndContiguousReadOnlyDMGData(_ mode: ReadOnlyDMGConversionCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Images", isDirectory: true), history = root.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let operations = RecoverableFileOperations(journalDirectory: history)
        let observed = try await operations.observeSelection([directory], preventingMaterialization: true)
        let dmg = [.toRaw, .wrongEnvelopeChecksum, .corruptPayload].contains(mode)
        let guest = 72 << 20
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 72))
        let options = BlankDiskImageOptions(layout: .guidExt4, size: size, volumeLabel: "Disk Copy", trailingUnallocatedMiB: 4,
            logicalSectorSize: mode == .fourKiB ? .fourKiB : .bytes512)
        let seed = try await operations.prepareBlankDiskImage(options, named: dmg ? "Original.dmg" : "Original.img",
            in: directory, observing: observed, chosenCloudRoots: [])
        let created = await operations.performReceivedFile(seed)
        try #require(created.result.disposition == .succeeded)
        func replaceByte(at offset: UInt64) throws {
            let stream = try FileHandle(forUpdating: seed.destination)
            defer { try? stream.close() }
            try stream.seek(toOffset: offset)
            let previous = try #require(try stream.read(upToCount: 1)?.first)
            try stream.seek(toOffset: offset)
            try stream.write(contentsOf: Data([previous ^ 1]))
            try stream.synchronize()
        }
        let payloadOffset = UInt64(guest - (2 << 20))
        if mode == .wrongEnvelopeChecksum {
            let byteCount = try #require(try seed.destination.resourceValues(forKeys: [.fileSizeKey]).fileSize)
            try replaceByte(at: UInt64(byteCount - 512 + 360))
        }
        if mode == .corruptPayload { try replaceByte(at: payloadOffset) }
        let fs = LocalFileSystem()
        func entry() async throws -> FileEntry {
            let rows = try await fs.boundedEntries(in: directory, within: directory).entries
            return try #require(rows.first(where: { $0.url == seed.destination }))
        }
        let initial = try await entry()
        if mode == .wrongEnvelopeChecksum {
            await #expect(throws: RawDiskImageLayout.Failure.unsupportedImageEncoding) {
                try await RawDiskImageLayout.inspectReadOnlyDMGConversion(initial, excluding: [])
            }
            return
        }
        if mode == .corruptPayload {
            await #expect(throws: RawDiskImageLayout.Failure.invalidLayout) {
                try await RawDiskImageLayout.inspectReadOnlyDMGConversion(initial, excluding: [])
            }
            return
        }
        if mode == .fourKiB {
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
                try await RawDiskImageLayout.inspectReadOnlyDMGConversion(initial, excluding: [])
            }
            return
        }
        let offer = try await RawDiskImageLayout.inspectReadOnlyDMGConversion(initial, excluding: [])
        #expect(offer.sourceIsDMG == dmg && offer.byteCount == UInt64(guest))
        if mode == .changedRawPayload { try replaceByte(at: payloadOffset) }
        let row = try await entry()
        let before = try Data(contentsOf: row.url, options: .mappedIfSafe)
        let digest = SHA256.hash(data: before)
        let selection = try await operations.observeSelection([directory, row.url], preventingMaterialization: true)
        await #expect(throws: FileOperationFailure.invalidRequest) {
            try await offer.prepareCopy(of: row, named: dmg ? "Wrong.dmg" : "Wrong.img", observing: selection, excluding: [], using: operations)
        }
        let plan = try await offer.prepareCopy(of: row, named: dmg ? "Recovered.img" : "Wrapped.dmg",
            observing: selection, excluding: [], using: operations)
        let canary = Data("Keep this existing name".utf8)
        if mode == .occupied { try canary.write(to: plan.destination, options: .withoutOverwriting) }
        let result = await operations.performReceivedFile(plan)
        if mode == .occupied {
            #expect(result.result.disposition == .failed)
            #expect(try Data(contentsOf: plan.destination) == canary)
        } else if mode == .changedRawPayload {
            #expect(result.result.disposition == .failed && !FileManager.default.fileExists(atPath: plan.destination.path))
        } else {
            try #require(result.result.disposition == .succeeded)
            let output = try Data(contentsOf: plan.destination, options: .mappedIfSafe)
            #expect(dmg ? output.count == guest : output.count > guest)
            #expect(output.prefix(guest) == before.prefix(guest))
            let layout = try Self.readImage(output)
            #expect(layout.scheme == .guid && layout.imageFormat == (dmg ? .raw : .udif)
                && layout.partitions.first?.ext4Superblock?.volumeLabel == "Disk Copy")
            let undo = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(result.recordID))
            #expect(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
        }
        #expect(try SHA256.hash(data: Data(contentsOf: row.url, options: .mappedIfSafe)) == digest)
    }

    @Test(arguments: ["zlib", "bzip2", "lzfse", "bad-fork", "bad-guest", "bad-master",
                      "changed-after-review", "collision", "split", "split-reversed", "split-bad-guest", "split-bad-master"])
    func expandsCheckedCompressedReadOnlyDMGIntoSeparateRaw(_ scenario: String) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Images", isDirectory: true)
        let history = root.appendingPathComponent("History", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let operations = RecoverableFileOperations(journalDirectory: history)
        let raw = Self.image(sector: 512, partitionName: Array("Generated".utf16), diskSectors: 4_096)
        let codec: UInt32 = scenario == "bzip2" ? 0x8000_0006 : scenario == "lzfse" ? 0x8000_0007 : 0x8000_0005
        let expanded = 16 << 10
        let first = try Self.encode(Data(raw.prefix(expanded)), codec: codec)
        let tables: UDIFTestTables = switch scenario {
        case "split", "split-bad-guest": .split
        case "split-reversed": .reversed
        case "split-bad-master": .wrongMasterOrder
        default: .single
        }
        var fixture = try Self.udif(raw, firstRun: (codec, first), firstRunBytes: expanded, checksummed: true,
            guestChecksumDelta: scenario.hasSuffix("bad-guest") ? 1 : 0, tables: tables)
        if scenario == "bad-fork" { fixture[first.count + 41_000] ^= 1 }
        if scenario == "bad-master" { fixture[fixture.count - 512 + 360] ^= 1 }
        let source = directory.appendingPathComponent("Archive.dmg")
        try fixture.write(to: source, options: .withoutOverwriting)
        func listed() async throws -> FileEntry {
            let rows = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
            return try #require(rows.first { $0.url == source })
        }
        let initial = try await listed()
        if scenario == "bad-fork" || scenario.hasSuffix("bad-guest") {
            await #expect(throws: RawDiskImageLayout.Failure.invalidLayout) {
                try await RawDiskImageLayout.inspectReadOnlyDMGConversion(initial, excluding: [])
            }
            return
        }
        if scenario.hasSuffix("bad-master") {
            await #expect(throws: RawDiskImageLayout.Failure.unsupportedImageEncoding) {
                try await RawDiskImageLayout.inspectReadOnlyDMGConversion(initial, excluding: [])
            }
            return
        }
        let offer = try await RawDiskImageLayout.inspectReadOnlyDMGConversion(initial, excluding: [])
        #expect(offer.sourceIsDMG && offer.byteCount == UInt64(raw.count))
        if scenario == "changed-after-review" {
            let handle = try FileHandle(forUpdating: source)
            defer { try? handle.close() }
            let offset = first.count + 41_000
            fixture[offset] ^= 1
            try handle.seek(toOffset: UInt64(offset))
            try handle.write(contentsOf: Data([fixture[offset]]))
            try handle.synchronize()
        }
        let row = try await listed()
        let selection = try await operations.observeSelection([directory, source], preventingMaterialization: true)
        let plan = try await offer.prepareCopy(of: row, named: "Recovered.img", observing: selection, excluding: [], using: operations)
        let occupant = Data("Keep this generated occupant".utf8)
        if scenario == "collision" { try occupant.write(to: plan.destination, options: .withoutOverwriting) }
        let result = await operations.performReceivedFile(plan)
        if scenario == "collision" {
            #expect(result.result.disposition == .failed)
            #expect(try Data(contentsOf: plan.destination) == occupant)
        } else if scenario == "changed-after-review" {
            #expect(result.result.disposition == .failed && !FileManager.default.fileExists(atPath: plan.destination.path))
        } else {
            try #require(result.result.disposition == .succeeded)
            #expect(try Data(contentsOf: plan.destination) == raw)
            let cold = RecoverableFileOperations(journalDirectory: history)
            #expect(await cold.undo(recordID: try #require(result.recordID)).result.disposition == .succeeded)
            #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
        }
        #expect(try Data(contentsOf: source) == fixture)
    }

    @Test(arguments: ["split", "bzip2", "unchecked", "changed-packed-data", "collision"])
    func renamesCheckedCompressedDMGPartitionInNewRawImage(_ scenario: String) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Images", isDirectory: true)
        let history = root.appendingPathComponent("History", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let volume = Self.copyableAPFSExtent(fusion: false, roleFree: true)
        var raw = Self.image(sector: 512, partitionName: Array("System".utf16), apfsExtent: volume, fullGUIDTable: true,
            diskSectors: 4_096, dataPartitionName: Array("Before".utf16))
        raw[32] = 0xa1
        raw[1_536 << 10] = 0xb2
        let codec: UInt32 = scenario == "bzip2" ? 0x8000_0006 : 0x8000_0005
        let prefixBytes = 16 << 10
        let packedPrefix = try Self.encode(Data(raw.prefix(prefixBytes)), codec: codec)
        var fixture = try Self.udif(raw, firstRun: (codec, packedPrefix), firstRunBytes: prefixBytes,
            checksummed: scenario != "unchecked", tables: scenario == "bzip2" ? .single : .split)
        let source = directory.appendingPathComponent("Archive.dmg")
        try fixture.write(to: source, options: .withoutOverwriting)
        func listed() async throws -> FileEntry {
            let entries = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
            return try #require(entries.first { $0.url == source })
        }
        let row = try await listed()
        if scenario == "unchecked" {
            await #expect(throws: RawDiskImageLayout.Failure.unsupportedImageEncoding) {
                try await RawDiskImageLayout.inspectPartitionNames(row, excluding: [])
            }
            return
        }
        let offer = try await RawDiskImageLayout.inspectPartitionNames(row, excluding: [])
        let original = try #require(offer.partitions.first)
        #expect(offer.rawCopySourceFormat == "DMG" && offer.partitions.count == 1)
        #expect(offer.currentName(for: original.id) == "Before")
        if scenario == "changed-packed-data" {
            // Change bytes outside the maps and reviewed filesystem headers
            // before the fresh row is observed. The packed stream must refuse.
            let location = packedPrefix.count + (1_792 << 10) - prefixBytes
            fixture[location] ^= 1
            let handle = try FileHandle(forUpdating: source)
            try handle.seek(toOffset: UInt64(location))
            try handle.write(contentsOf: Data([fixture[location]]))
            try handle.close()
        }
        let current = try await listed()
        let selected = try await engine.observeSelection([directory, source], preventingMaterialization: true)
        let name = "After 🧭"
        let plan = try await offer.prepareCopy(of: current, partition: original.id, label: name, named: "Renamed.img",
            observing: selected, excluding: [], using: engine)
        let occupant = Data("Keep this occupant".utf8)
        if scenario == "collision" { try occupant.write(to: plan.destination, options: .withoutOverwriting) }
        let result = await engine.performReceivedFile(plan)
        if scenario == "changed-packed-data" {
            #expect(result.result.disposition == .failed)
            #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
        } else if scenario == "collision" {
            #expect(result.result.disposition == .failed)
            #expect(try Data(contentsOf: plan.destination) == occupant)
        } else {
            try #require(result.result.disposition == .succeeded)
            let output = try Data(contentsOf: plan.destination)
            let after = try Self.readImage(output), before = try Self.readImage(raw)
            let renamed = try #require(after.partitions.first { $0.id == original.id })
            let primaryTable = 1_024..<(1_024 + 16_384)
            let backupStart = raw.count - 16_384 - 512
            let changedName = ((original.id - 1) * 128 + 56)..<(original.id * 128)
            let oldTable = Data(raw[primaryTable]), newTable = Data(output[primaryTable])
            #expect(after.imageFormat == .raw && after.diskGUID == before.diskGUID)
            #expect(after.partitions.filter { $0.id != original.id } == before.partitions.filter { $0.id != original.id })
            #expect(renamed.guidEntry?.name == name && renamed.guidEntry?.identity == original.guidEntry?.identity
                && renamed.bytes == original.bytes && renamed.apfsHeader == original.apfsHeader)
            #expect(output.count == raw.count && output[..<512] == raw[..<512])
            #expect(output[primaryTable.upperBound..<backupStart] == raw[primaryTable.upperBound..<backupStart])
            #expect(newTable[..<changedName.lowerBound] == oldTable[..<changedName.lowerBound])
            #expect(newTable[changedName.upperBound...] == oldTable[changedName.upperBound...])
            #expect(output[primaryTable] == output[backupStart..<(backupStart + 16_384)])
            let cold = RecoverableFileOperations(journalDirectory: history)
            #expect(await cold.undo(recordID: try #require(result.recordID)).result.disposition == .succeeded)
            #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
        }
        #expect(try Data(contentsOf: source) == fixture)
    }

    enum DMGCapacityCase: CaseIterable, Sendable {
        case contiguousGrowth, compressedGrowth, compressedShrink, nonzeroTail, changedPackedSource
    }

    @Test(arguments: ["shrink-exfat", "shrink-fat32", "grow-ext4", "contiguous-fat16", "nonzero-tail", "changed-packed-source"])
    func resizesACheckedPartitionInsideADMGBesideTheOriginal(_ scenario: String) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let history = root.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let canary = Data("Unchanged bytes in a generated volume.\n".utf8)
        let member = folder.appendingPathComponent("KEPT.TXT")
        try canary.write(to: member, options: .withoutOverwriting)
        let format: RawDiskImageLayout.PartitionResize.Format
        let options: BlankDiskImageOptions.Layout
        switch scenario {
        case "shrink-fat32": (format, options) = (.fat32, .guidFAT32)
        case "grow-ext4": (format, options) = (.ext4, .guidExt4)
        case "contiguous-fat16": (format, options) = (.fat16, .guidFAT16)
        default: (format, options) = (.exFAT, .guidExFAT)
        }
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 128))
        let seed = try await engine.prepareBlankDiskImage(.init(layout: options, size: size, volumeLabel: "Keep",
            trailingUnallocatedMiB: 48), named: "Guest.img", in: folder,
            observing: engine.observeSelection([folder, member], preventingMaterialization: true),
            including: [try await listedGeneratedImage(member, in: folder)], chosenCloudRoots: [])
        try #require(await engine.performReceivedFile(seed).result.disposition == .succeeded)
        let guestRow = try await listedGeneratedImage(seed.destination, in: folder)
        let direction: RawDiskImageLayout.ExFATVolumeResize.Direction = scenario == "grow-ext4" ? .grow : .shrink
        let rawOffer = try await RawDiskImageLayout.inspectPartitionResize(guestRow, format: format, direction: direction, excluding: [])
        let rawChoice = try #require(rawOffer.choices.first)
        let proposed = direction == .grow ? rawChoice.sizesMiB.lowerBound : rawChoice.sizesMiB.upperBound
        let targetEnd = rawChoice.partition.bytes.lowerBound + (UInt64(proposed) << 20)
        let input = folder.appendingPathComponent("Original.dmg")
        var raw = try Data(contentsOf: seed.destination)
        if scenario == "nonzero-tail" {
            let outside = Int(targetEnd + 128)
            try #require(outside < Int(rawChoice.partition.bytes.upperBound))
            raw[outside] = 0x91
        }
        let prefixBytes = 16 << 10, codec: UInt32 = 0x8000_0005
        let prefix = try Self.encode(Data(raw.prefix(prefixBytes)), codec: codec)
        if scenario == "contiguous-fat16" {
            let conversion = try await RawDiskImageLayout.inspectReadOnlyDMGConversion(guestRow, excluding: [])
            let wrapped = try await conversion.prepareCopy(of: guestRow, named: input.lastPathComponent,
                observing: engine.observeSelection([folder, guestRow.url], preventingMaterialization: true), excluding: [], using: engine)
            try #require(await engine.performReceivedFile(wrapped).result.disposition == .succeeded)
        } else {
            let packed = try Self.udif(raw, firstRun: (codec, prefix), firstRunBytes: prefixBytes, checksummed: true, tables: .split)
            try packed.write(to: input, options: .withoutOverwriting)
        }
        let packedRow = try await listedGeneratedImage(input, in: folder)
        let offer = try await RawDiskImageLayout.inspectPartitionResize(packedRow, format: format, direction: direction, excluding: [])
        let choice = try #require(offer.choices.first)
        #expect(offer.sourceIsDMG && !offer.isFixedVHD && choice.partition == rawChoice.partition && choice.sizesMiB == rawChoice.sizesMiB)
        if scenario == "changed-packed-source" {
            let changesOutsideMap = Int(rawChoice.partition.bytes.upperBound) + 512
            let writer = try FileHandle(forUpdating: input)
            try writer.seek(toOffset: UInt64(prefix.count + changesOutsideMap - prefixBytes))
            try writer.write(contentsOf: Data([0xa4]))
            try writer.close()
        }
        let current = try await listedGeneratedImage(input, in: folder)
        let digest = try SHA256.hash(data: Data(contentsOf: input, options: .mappedIfSafe))
        let plan = try await offer.prepareCopy(of: current, partition: choice.partition.id, sizeMiB: proposed, named: "Resized.img",
            observing: engine.observeSelection([folder, input], preventingMaterialization: true), excluding: [], using: engine)
        let result = await engine.performReceivedFile(plan)
        if scenario == "nonzero-tail" || scenario == "changed-packed-source" {
            #expect(result.result.disposition == .failed)
        } else {
            try #require(result.result.disposition == .succeeded)
            let after = try Data(contentsOf: plan.destination, options: .mappedIfSafe)
            let geometry = try Self.readImage(after), original = try Self.readImage(raw)
            let part = try #require(geometry.partitions.first(where: { $0.id == choice.partition.id }))
            #expect(geometry.imageFormat == .raw && geometry.byteCount == original.byteCount && geometry.diskGUID == original.diskGUID)
            #expect(part.guidEntry == choice.partition.guidEntry && part.bytes == choice.partition.bytes.lowerBound..<targetEnd)
            #expect(geometry.partitions.filter { $0.id != part.id } == original.partitions.filter { $0.id != part.id })
            #expect(after.count == raw.count && after.range(of: canary, in: Int(part.bytes.lowerBound)..<Int(part.bytes.upperBound)) != nil)
            let cold = RecoverableFileOperations(journalDirectory: history)
            #expect(await cold.undo(recordID: try #require(result.recordID)).result.disposition == .succeeded)
        }
        #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
        #expect(try SHA256.hash(data: Data(contentsOf: input, options: .mappedIfSafe)) == digest)
    }

    @Test(arguments: DMGCapacityCase.allCases)
    func resizesOnlyTheCheckedGUIDGuestFromAReadOnlyDMG(_ mode: DMGCapacityCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = root.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let blank = BlankDiskImageOptions(layout: .guidFAT16, size: try #require(.init(rawValue: 96)),
            volumeLabel: "Original", trailingUnallocatedMiB: 24)
        let directory = try await engine.observeSelection([root], preventingMaterialization: true)
        let seed = try await engine.prepareBlankDiskImage(blank, named: "Seed.img", in: root, observing: directory, chosenCloudRoots: [])
        try #require(await engine.performReceivedFile(seed).result.disposition == .succeeded)
        var raw = try Data(contentsOf: seed.destination)
        let retainedCanary = (77 << 20) + 13
        let trimmedCanary = (88 << 20) + 37
        raw[retainedCanary] = 0x42
        if mode == .nonzeroTail { raw[trimmedCanary] = 0x53 }
        let before = try Self.readImage(raw)
        let prefixBytes = 340 * 512
        let prefix = mode == .contiguousGrowth ? Data() : try Self.encode(Data(raw.prefix(prefixBytes)), codec: 0x8000_0005)
        let fixture = if mode == .contiguousGrowth {
            try raw + UDIFImageFooter(guestBytes: UInt64(raw.count)).encode(crc: UDIFImageFooter.checksum(raw, updating: 0))
        } else {
            try Self.udif(raw, firstRun: (0x8000_0005, prefix), firstRunBytes: prefixBytes, checksummed: true, tables: .split)
        }
        let packed = root.appendingPathComponent("Selected.dmg")
        try fixture.write(to: packed, options: .withoutOverwriting)
        func listed(_ url: URL) async throws -> FileEntry {
            try #require(try await LocalFileSystem().boundedEntries(in: root, within: root).entries.first { $0.url == url })
        }
        let shrinking = [.compressedShrink, .nonzeroTail].contains(mode)
        let capacity = shrinking ? 80 : 104, bytes = capacity << 20
        let row = try await listed(packed)
        #expect(RawDiskImageLayout.supportsCapacityResize(row, shrinking: shrinking))
        let offer = try await RawDiskImageLayout.inspectCapacityResize(row, shrinking: shrinking, excluding: [])
        #expect(offer.savesRawFromWrapper && !offer.isFixedVHD && offer.scheme == .guid && offer.sizesMiB.contains(capacity))
        if mode == .changedPackedSource {
            let handle = try FileHandle(forUpdating: packed)
            try handle.seek(toOffset: UInt64(prefix.count + retainedCanary - prefixBytes))
            try handle.write(contentsOf: Data([0x95]))
            try handle.close()
        }
        let current = try await listed(packed)
        let witness = try await engine.observeSelection([root, packed], preventingMaterialization: true)
        let name = "Resized.img", expected = root.appendingPathComponent(name)
        let plan = try await offer.prepareCopy(of: current, sizeMiB: capacity, named: name, observing: witness,
            excluding: [], using: engine)
        let result = await engine.performReceivedFile(plan)
        if mode == .nonzeroTail || mode == .changedPackedSource {
            #expect(result.result.disposition == .failed && !FileManager.default.fileExists(atPath: expected.path))
            if mode == .nonzeroTail { #expect(try Data(contentsOf: packed) == fixture) }
            return
        }
        try #require(result.result.disposition == .succeeded)
        let output = try Data(contentsOf: expected)
        let resized = try Self.readImage(output)
        let mirrorBytes = 16_384 + 512
        let oldMirror = raw.count - mirrorBytes, newMirror = bytes - mirrorBytes
        #expect(output.count == bytes && resized.byteCount == UInt64(bytes)
            && resized.partitions == before.partitions && resized.diskGUID == before.diskGUID)
        #expect(output[1_024..<min(oldMirror, newMirror)] == raw[1_024..<min(oldMirror, newMirror)])
        #expect(output[retainedCanary] == 0x42 && output[1_024..<17_408] == output[newMirror..<(newMirror + 16_384)])
        if !shrinking { #expect(output[oldMirror..<newMirror].allSatisfy { $0 == 0 }) }
        let undone = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(result.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: expected.path))
        #expect(try Data(contentsOf: packed) == fixture)
    }

    @Test(arguments: ["add-apfs", "format-exfat", "format-apfs", "remove", "data-in-gap"])
    func changesOnlyTheReviewedPartitionInACompressedDMGCopy(_ edit: String) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = root.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let adding = edit == "add-apfs" || edit == "data-in-gap"
        let size = try #require(BlankDiskImageOptions.Size(rawValue: adding ? 132 : 68))
        let blank = BlankDiskImageOptions(layout: edit == "format-apfs" ? .guidAPFS : .guidFAT16, size: size, volumeLabel: "Original",
            trailingUnallocatedMiB: adding ? 66 : 0)
        let directory = try await engine.observeSelection([root], preventingMaterialization: true)
        let original: ReceivedFilePlan
        if edit == "format-apfs" {
            original = try await RawDiskImageLayout.prepareNewAPFSVolume(blank, named: "Seed.img", in: root,
                observing: directory, excluding: [], using: engine)
        } else {
            original = try await engine.prepareBlankDiskImage(blank, named: "Seed.img", in: root,
                observing: directory, chosenCloudRoots: [])
        }
        try #require(await engine.performReceivedFile(original).result.disposition == .succeeded)
        // The packed fixture gets a canary and, in one case, a nonzero gap byte.
        var raw = try Data(contentsOf: original.destination)
        let before = try Self.readImage(raw)
        let selected = try #require(before.partitions.first)
        let marker = Int(selected.bytes.lowerBound) + (20 << 20)
        let canary = Data("Generated data from the original partition".utf8)
        let markerRange = marker..<(marker + canary.count)
        raw.replaceSubrange(markerRange, with: canary)
        let alignment = 1 << 20
        let gapStart = ((Int(selected.bytes.upperBound) + alignment - 1) / alignment) * alignment
        if edit == "data-in-gap" { raw[gapStart + (60 << 20)] = 0xd4 }
        let fixture = try Self.udif(raw, firstRunBytes: 32 << 10, checksummed: true, tables: .split)
        let packed = root.appendingPathComponent("Original.dmg")
        try fixture.write(to: packed, options: .withoutOverwriting)
        let digest = SHA256.hash(data: fixture)
        let listing = try await LocalFileSystem().boundedEntries(in: root, within: root).entries
        let row = try #require(listing.first { $0.url == packed })
        let witness = try await engine.observeSelection([root, packed], preventingMaterialization: true)
        let label = "New Data"
        let plan: ReceivedFilePlan
        if adding {
            let offer = try await RawDiskImageLayout.inspectPartitionAddition(row, excluding: [])
            let space = try #require(offer.spaces.first)
            #expect(offer.rawSourceFormat == "DMG" && space.startByte == UInt64(gapStart))
            plan = try await offer.prepareCopy(of: row, in: space, format: edit == "add-apfs" ? .apfs : .exFAT,
                label: label, sizeMiB: 64, named: "Edited.img", observing: witness, excluding: [], using: engine)
        } else {
            let offer = try await RawDiskImageLayout.inspectEditablePartitions(row, excluding: [])
            #expect(offer.rawSourceFormat == "DMG" && offer.partitions == [selected])
            if edit == "remove" {
                plan = try await offer.prepareCopyRemoving(selected.id, from: row, named: "Edited.img",
                    observing: witness, excluding: [], using: engine)
            } else {
                let format: BlankDiskImageOptions.PartitionFormat = edit == "format-apfs" ? .apfsCaseSensitive : .exFAT
                plan = try await offer.prepareCopy(of: row, partition: selected.id, format: format,
                    label: label, named: "Edited.img", observing: witness, excluding: [], using: engine)
            }
        }
        let result = await engine.performReceivedFile(plan)
        if edit == "data-in-gap" {
            #expect(result.result.disposition == .failed && !FileManager.default.fileExists(atPath: plan.destination.path))
        } else {
            try #require(result.result.disposition == .succeeded)
            let output = try Data(contentsOf: plan.destination, options: .mappedIfSafe)
            let after = try Self.readImage(output)
            #expect(output.count == raw.count && output.prefix(512) == raw.prefix(512))
            #expect(after.scheme == .guid && after.diskGUID == before.diskGUID)
            let extent = Int(selected.bytes.lowerBound)..<Int(selected.bytes.upperBound)
            if adding {
                #expect(output[extent] == raw[extent] && after.partitions.contains(selected))
                let created = try #require(after.partitions.first { $0.id != selected.id })
                #expect(created.bytes == UInt64(gapStart)..<UInt64(gapStart + (64 << 20)))
                #expect(created.apfsHeader?.volumes?.first?.name == label)
            } else if edit == "remove" {
                #expect(after.partitions.isEmpty && output[extent].allSatisfy { $0 == 0 })
            } else {
                let formatted = try #require(after.partitions.first)
                #expect(formatted.guidEntry?.identity == selected.guidEntry?.identity && formatted.bytes == selected.bytes)
                if edit == "format-apfs" { #expect(formatted.apfsHeader?.volumes?.first?.name == label) }
                else { #expect(formatted.exFATBootRecord?.rootMetadata?.volumeLabel == label) }
                #expect(output[markerRange] != canary)
            }
            #expect(output[17_408..<extent.lowerBound] == raw[17_408..<extent.lowerBound])
            let cold = RecoverableFileOperations(journalDirectory: history)
            #expect(await cold.undo(recordID: try #require(result.recordID)).result.disposition == .succeeded)
            #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
        }
        #expect(try SHA256.hash(data: Data(contentsOf: packed, options: .mappedIfSafe)) == digest)
    }

    enum ExFATBootRepairCase: CaseIterable, Sendable {
        case guid, mbr, volume, partial, dirty, corruptChecksum, occupied
        case mainGUID, mainMBR, mainVolume, mainPartial, mainBackupCorrupt
        case guidFourKiB, mainVolumeFourKiB, mainPartialFourKiB

        var main: Bool {
            [.mainGUID, .mainMBR, .mainVolume, .mainPartial, .mainBackupCorrupt, .mainVolumeFourKiB, .mainPartialFourKiB].contains(self)
        }
        var fourKiB: Bool { [.guidFourKiB, .mainVolumeFourKiB, .mainPartialFourKiB].contains(self) }
    }

    @Test(arguments: ExFATBootRepairCase.allCases)
    func restoresOnlyAnErasedExFATBootRegion(_ scenario: ExFATBootRepairCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Images", isDirectory: true), history = root.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let operations = RecoverableFileOperations(journalDirectory: history)
        let selected = try await operations.observeSelection([directory], preventingMaterialization: true)
        let layout: BlankDiskImageOptions.Layout = switch scenario {
        case .mbr, .mainMBR: .mbrExFAT
        case .volume, .mainVolume, .mainVolumeFourKiB: .volumeExFAT
        default: .guidExFAT
        }
        let sector = scenario.fourKiB ? 4_096 : 512
        let size = try #require(BlankDiskImageOptions.Size(rawValue: scenario.fourKiB ? 66 : 64))
        let source = try await operations.prepareBlankDiskImage(.init(layout: layout, size: size, volumeLabel: "Checked",
            logicalSectorSize: scenario.fourKiB ? .fourKiB : .bytes512),
            named: "Original.img", in: directory, observing: selected, chosenCloudRoots: [])
        let created = await operations.performReceivedFile(source)
        try #require(created.result.disposition == .succeeded)
        let fs = LocalFileSystem()
        func listed() async throws -> FileEntry {
            let found = try await fs.boundedEntries(in: directory, within: directory).entries
            return try #require(found.first(where: { $0.url == source.destination }))
        }
        let intact = try await RawDiskImageLayout.inspect(listed(), excluding: [])
        let partition = try #require(intact.partitions.first)
        let start = partition.bytes.lowerBound, region = 12 * sector, backup = start + UInt64(region)
        let stream = try FileHandle(forUpdating: source.destination)
        let erasedOffset = scenario.main ? start : backup, retainedOffset = scenario.main ? backup : start
        try stream.seek(toOffset: erasedOffset)
        var erased = Data(count: region)
        if [.partial, .mainPartial, .mainPartialFourKiB].contains(scenario) { erased[region - 1] = 1 }
        try stream.write(contentsOf: erased)
        if scenario == .dirty || scenario == .corruptChecksum || scenario == .mainBackupCorrupt {
            let offset = retainedOffset + UInt64(scenario == .dirty ? 106 : 11 * sector)
            try stream.seek(toOffset: offset)
            let current = try #require(try stream.read(upToCount: 1)?.first)
            try stream.seek(toOffset: offset)
            try stream.write(contentsOf: Data([current ^ (scenario == .dirty ? 2 : 1)]))
        }
        try stream.close()
        let row = try await listed()
        let before = try Data(contentsOf: row.url, options: .mappedIfSafe)
        let digest = SHA256.hash(data: before)
        if [.partial, .dirty, .corruptChecksum, .mainPartial, .mainBackupCorrupt, .mainPartialFourKiB].contains(scenario) {
            await #expect(throws: (any Error).self) { try await RawDiskImageLayout.inspectExFATBootRepair(row, excluding: []) }
            return
        }
        let offer = try await RawDiskImageLayout.inspectExFATBootRepair(row, excluding: [])
        #expect(offer.partitionID == (layout == .volumeExFAT ? nil : partition.id) && offer.volumeLabel == "Checked")
        #expect(offer.region == (scenario.main ? .main : .backup) && offer.logicalSectorBytes == sector)
        let witness = try await operations.observeSelection([directory, row.url], preventingMaterialization: true)
        let plan = try await offer.prepareCopy(of: row, named: "Repaired.img", observing: witness, excluding: [], using: operations)
        let canary = Data("Preserve the existing file".utf8)
        if scenario == .occupied { try canary.write(to: plan.destination, options: .withoutOverwriting) }
        let result = await operations.performReceivedFile(plan)
        if scenario == .occupied {
            #expect(result.result.disposition == .failed)
            #expect(try Data(contentsOf: plan.destination) == canary)
        } else {
            try #require(result.result.disposition == .succeeded)
            let after = try Data(contentsOf: plan.destination, options: .mappedIfSafe), slot = Int(erasedOffset)
            var expected = before.subdata(in: Int(retainedOffset)..<(Int(retainedOffset) + region))
            expected[112] = 0xff
            if scenario.main { expected[106] = 0x02 }
            #expect(after.count == before.count && after.prefix(slot) == before.prefix(slot)
                && after[slot..<(slot + region)].elementsEqual(expected) && after.suffix(from: slot + region) == before.suffix(from: slot + region))
            let repaired = try Self.readImage(after)
            if scenario.main {
                let restored = try #require(repaired.partitions.first)
                #expect(repaired.scheme == intact.scheme && repaired.diskGUID == intact.diskGUID
                    && restored.bytes == partition.bytes && restored.guidEntry == partition.guidEntry
                    && restored.exFATBootRecord?.markedDirty == true && restored.exFATBootRecord?.rootMetadata == nil
                    && restored.exFATBootRecord?.capacity == partition.exFATBootRecord?.capacity)
            } else {
                #expect(repaired == intact)
            }
            let undone = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(result.recordID))
            #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
        }
        #expect(try SHA256.hash(data: Data(contentsOf: row.url, options: .mappedIfSafe)) == digest)
    }

    enum ExFATLabelCopy: CaseIterable, Sendable {
        case guid, mbr, volume, guidFourKiB, volumeFourKiB, noLabelSlot, reservedBytes, labelChanged, occupied
        case fixedVHD, fixedVHDChangedFooter, fixedVHDBadFooter
        case contiguousDMG, compressedDMG, changedDMG
    }

    @Test(arguments: ExFATLabelCopy.allCases)
    func renamesOneCheckedExFATVolumeInANewImage(_ caseID: ExFATLabelCopy) async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let directory = area.appendingPathComponent("Source", isDirectory: true), history = area.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let operations = RecoverableFileOperations(journalDirectory: history)
        let selection = try await operations.observeSelection([directory], preventingMaterialization: true)
        let format: BlankDiskImageOptions.Layout = switch caseID {
        case .mbr: .mbrExFAT
        case .volume, .volumeFourKiB: .volumeExFAT
        default: .guidExFAT
        }
        let fourKiB = caseID == .guidFourKiB || caseID == .volumeFourKiB, sector = fourKiB ? 4_096 : 512
        let vhd = [.fixedVHD, .fixedVHDChangedFooter, .fixedVHDBadFooter].contains(caseID)
        let size = try #require(BlankDiskImageOptions.Size(rawValue: fourKiB ? 66 : 64))
        let original = try await operations.prepareBlankDiskImage(.init(layout: format, size: size, volumeLabel: "Before",
            logicalSectorSize: fourKiB ? .fourKiB : .bytes512),
            named: vhd ? "Original.vhd" : "Original.img", in: directory, observing: selection, chosenCloudRoots: [])
        let created = await operations.performReceivedFile(original)
        try #require(created.result.disposition == .succeeded)
        let fs = LocalFileSystem()
        func listed(_ url: URL) async throws -> FileEntry {
            let entries = try await fs.boundedEntries(in: directory, within: directory).entries
            return try #require(entries.first { $0.url == url })
        }
        let pristine = try Data(contentsOf: original.destination, options: .mappedIfSafe)
        let layout = try Self.readImage(pristine, checkingFixedVHD: vhd)
        let partition = try #require(layout.partitions.first)
        let start = Int(partition.bytes.lowerBound)
        func get(_ offset: Int) -> Int {
            pristine.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: start + offset, as: UInt32.self))) }
        }
        let clusterSize = sector << Int(pristine[start + 109])
        let rootStart = start + get(88) * sector + (get(96) - 2) * clusterSize
        let recordAt = try #require(stride(from: rootStart, to: rootStart + clusterSize, by: 32).first { pristine[$0] == 0x83 })
        func replace(_ offset: Int, _ value: UInt8) throws {
            let handle = try FileHandle(forUpdating: original.destination)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(offset))
            try handle.write(contentsOf: Data([value]))
        }
        if caseID == .noLabelSlot || caseID == .reservedBytes {
            try replace(recordAt + (caseID == .noLabelSlot ? 0 : 24), caseID == .noLabelSlot ? 0x03 : 1)
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
                try await RawDiskImageLayout.inspectVolumeLabels(listed(original.destination), excluding: [])
            }
            return
        }
        if caseID == .fixedVHDBadFooter {
            try replace(pristine.count - 1, 1)
            await #expect(throws: RawDiskImageLayout.Failure.invalidLayout) {
                try await RawDiskImageLayout.inspectVolumeLabels(listed(original.destination), excluding: [])
            }
            return
        }
        let input: URL
        if [.contiguousDMG, .compressedDMG, .changedDMG].contains(caseID) {
            let packed = if caseID == .contiguousDMG {
                try pristine + UDIFImageFooter(guestBytes: UInt64(pristine.count)).encode(crc: UDIFImageFooter.checksum(pristine, updating: 0))
            } else {
                try Self.udif(pristine, firstRunBytes: 16 << 10, checksummed: true, tables: .split)
            }
            input = directory.appendingPathComponent("Original.dmg")
            try packed.write(to: input, options: .withoutOverwriting)
        } else { input = original.destination }
        let offer = try await RawDiskImageLayout.inspectVolumeLabels(listed(input), excluding: [])
        #expect(offer.isFixedVHD == vhd && offer.partitions.map(\.id) == [partition.id])
        #expect(offer.rawSourceFormat == (input == original.destination ? nil : "DMG"))
        #expect(offer.volumeName("Before ", for: partition.id) == nil && offer.volumeName("bad/name", for: partition.id) == nil)
        let newLabel = "Dépôt 🧭"
        #expect(offer.volumeName("  " + newLabel, for: partition.id) == newLabel)
        if caseID == .labelChanged { try replace(recordAt + 2, 0x43) }
        if caseID == .fixedVHDChangedFooter {
            let footer = try FixedVHDFooter.make(capacity: layout.byteCount)
            let file = try FileHandle(forUpdating: original.destination)
            defer { try? file.close() }
            try file.seek(toOffset: layout.byteCount)
            try file.write(contentsOf: footer)
        }
        if caseID == .changedDMG {
            let file = try FileHandle(forUpdating: input)
            try file.seek(toOffset: UInt64(4 << 20))
            try file.write(contentsOf: Data([0xab]))
            try file.close()
        }
        let row = try await listed(input)
        let witness = try await operations.observeSelection([directory, row.url], preventingMaterialization: true)
        let prepare = {
            try await offer.prepareCopy(of: row, partition: partition.id, label: newLabel, named: vhd ? "Renamed.vhd" : "Renamed.img",
                observing: witness, excluding: [], using: operations)
        }
        if caseID == .labelChanged || caseID == .fixedVHDChangedFooter {
            await #expect(throws: FileOperationFailure.sourceChanged) { try await prepare() }
            return
        }
        if vhd {
            await #expect(throws: FileOperationFailure.invalidRequest) {
                try await offer.prepareCopy(of: row, partition: partition.id, label: newLabel, named: "Wrong.img",
                    observing: witness, excluding: [], using: operations)
            }
        }
        let before = try Data(contentsOf: row.url, options: .mappedIfSafe)
        let digest = SHA256.hash(data: before)
        let plan = try await prepare(), canary = Data("Preserve occupied output".utf8)
        if caseID == .occupied { try canary.write(to: plan.destination, options: .withoutOverwriting) }
        let result = await operations.performReceivedFile(plan)
        if caseID == .changedDMG {
            #expect(result.result.disposition == .failed && !FileManager.default.fileExists(atPath: plan.destination.path))
        } else if caseID == .occupied {
            #expect(result.result.disposition == .failed)
            #expect(try Data(contentsOf: plan.destination) == canary)
        } else {
            try #require(result.result.disposition == .succeeded)
            let after = try Data(contentsOf: plan.destination, options: .mappedIfSafe)
            let checked = try Self.readImage(after, checkingFixedVHD: vhd)
            #expect(checked.scheme == layout.scheme && checked.diskGUID == layout.diskGUID
                && checked.fixedVHDIdentifier == layout.fixedVHDIdentifier
                && checked.partitions.first?.exFATBootRecord?.rootMetadata?.volumeLabel == newLabel)
            #expect(after.count == pristine.count && after.prefix(recordAt) == pristine.prefix(recordAt)
                && after.suffix(from: recordAt + 32) == pristine.suffix(from: recordAt + 32))
            let undone = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(result.recordID))
            #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
        }
        #expect(try SHA256.hash(data: Data(contentsOf: row.url, options: .mappedIfSafe)) == digest)
    }

    @Test(arguments: ["vhdx", "qcow2"])
    func changesOnlyTheCheckedGuestVolumeLabelInMappedDiskImages(_ suffix: String) async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let directory = area.appendingPathComponent("Source", isDirectory: true), history = area.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 66))
        let vhdx = suffix == "vhdx", sector = vhdx ? 4_096 : 512
        let member = directory.appendingPathComponent("Original.txt")
        try Data("Generated checked guest data\n".utf8).write(to: member, options: .withoutOverwriting)
        func listed(_ url: URL) async throws -> FileEntry {
            let rows = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
            return try #require(rows.first { $0.url == url })
        }
        let layout: BlankDiskImageOptions.Layout = vhdx ? .guidExFAT : .mbrExFAT
        let seed = try await engine.prepareBlankDiskImage(.init(layout: layout, size: size, volumeLabel: "Original",
            logicalSectorSize: vhdx ? .fourKiB : .bytes512), named: "Guest.img", in: directory,
            observing: engine.observeSelection([directory, member], preventingMaterialization: true),
            including: [listed(member)], chosenCloudRoots: [])
        try #require(await engine.performReceivedFile(seed).result.disposition == .succeeded)
        let guest = try await listed(seed.destination)
        let source = try await engine.observeSelection([directory, guest.url], preventingMaterialization: true)
        let wrapper: ReceivedFilePlan
        if vhdx {
            let converter = try await VHDXDiskImage.inspectFixedCopy(guest, excluding: [])
            wrapper = try await converter.prepareCopy(of: guest, named: "Start.vhdx", observing: source, excluding: [], using: engine)
        } else {
            let converter = try await QCOW2Conversion.inspect(guest, excluding: [])
            wrapper = try await converter.prepareCopy(of: guest, named: "Start.qcow2", observing: source, excluding: [], using: engine)
        }
        try #require(await engine.performReceivedFile(wrapper).result.disposition == .succeeded)
        let row = try await listed(wrapper.destination)
        let before = try Data(contentsOf: guest.url, options: .mappedIfSafe)
        let original = try Self.readImage(before)
        let partition = try #require(original.partitions.first)
        let digest = try SHA256.hash(data: Data(contentsOf: row.url, options: .mappedIfSafe))
        let offer = try await RawDiskImageLayout.inspectVolumeLabels(row, excluding: [])
        #expect(offer.rawSourceFormat == suffix.uppercased() && !offer.isFixedVHD)
        #expect(offer.currentName(for: try #require(offer.partitions.first)) == "Original")
        let selection = try await engine.observeSelection([directory, row.url], preventingMaterialization: true)
        let plan = try await offer.prepareCopy(of: row, partition: partition.id, label: "Dépôt 🧭", named: "Edited.img",
            observing: selection, excluding: [], using: engine)
        let result = await engine.performReceivedFile(plan)
        try #require(result.result.disposition == .succeeded)
        let after = try Data(contentsOf: plan.destination, options: .mappedIfSafe)
        let checked = try Self.readImage(after)
        #expect(checked.imageFormat == .raw && checked.logicalSectorBytes == sector && checked.diskGUID == original.diskGUID)
        #expect(checked.partitions.first?.guidEntry == partition.guidEntry && checked.partitions.first?.bytes == partition.bytes)
        #expect(checked.partitions.first?.exFATBootRecord?.rootMetadata?.volumeLabel == "Dépôt 🧭")
        let start = Int(partition.bytes.lowerBound)
        func word(_ offset: Int) -> Int {
            before.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: start + offset, as: UInt32.self))) }
        }
        let clusterBytes = sector << Int(before[start + 109])
        let root = start + word(88) * sector + (word(96) - 2) * clusterBytes
        let label = try #require(stride(from: root, to: root + clusterBytes, by: 32).first { before[$0] == 0x83 })
        #expect(after.prefix(label) == before.prefix(label) && after.suffix(from: label + 32) == before.suffix(from: label + 32))
        let cold = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(result.recordID))
        #expect(cold.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
        #expect(try SHA256.hash(data: Data(contentsOf: row.url, options: .mappedIfSafe)) == digest)
    }

    enum FATLabelCopy: CaseIterable, Sendable {
        case fat16MBR, fat32GUID, fat32Volume, fat32FourKiB, badBootMirror, differentRootLabel, splitVolume
        case fat32VHDX, fat16QCOW2, mismatchedLabelVHDX, fat32DMG
    }

    @Test(arguments: FATLabelCopy.allCases)
    func renamesMatchingFATBootAndRootLabelsInANewImage(_ caseID: FATLabelCopy) async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let directory = area.appendingPathComponent("Source", isDirectory: true)
        let history = area.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let operations = RecoverableFileOperations(journalDirectory: history)
        let selection = try await operations.observeSelection([directory], preventingMaterialization: true)
        let format: BlankDiskImageOptions.Layout = switch caseID {
        case .fat16MBR, .differentRootLabel, .fat16QCOW2: .fat16
        case .fat32Volume: .volumeFAT32
        case .splitVolume: .guidExFATAndFAT32
        default: .guidFAT32
        }
        let fourKiB = caseID == .fat32FourKiB, sector = fourKiB ? 4_096 : 512
        let size = try #require(BlankDiskImageOptions.Size(rawValue: fourKiB ? 259 : caseID == .splitVolume ? 128 : 64))
        let input = try await operations.prepareBlankDiskImage(.init(layout: format, size: size, volumeLabel: "Before",
            secondVolumeLabel: "Secondary", logicalSectorSize: fourKiB ? .fourKiB : .bytes512),
            named: "FAT.img", in: directory, observing: selection, chosenCloudRoots: [])
        let created = await operations.performReceivedFile(input)
        try #require(created.result.disposition == .succeeded)
        let source = try Data(contentsOf: input.destination, options: .mappedIfSafe)
        let original = try Self.readImage(source)
        let partition = try #require(original.partitions.last)
        let start = Int(partition.bytes.lowerBound), fat32 = partition.fat32BootRecord != nil
        func field<T: FixedWidthInteger>(_ offset: Int, as type: T.Type) -> Int {
            source.withUnsafeBytes { Int(T(littleEndian: $0.loadUnaligned(fromByteOffset: start + offset, as: type))) }
        }
        let reserved = field(14, as: UInt16.self)
        let fatSectors = fat32 ? field(36, as: UInt32.self) : field(22, as: UInt16.self)
        let root = start + (reserved + 2 * fatSectors + (fat32 ? (field(44, as: UInt32.self) - 2) * Int(source[start + 13]) : 0)) * sector
        let boot = fat32 ? start + 71 : start + 43
        let backup = fat32 ? boot + field(50, as: UInt16.self) * sector : nil
        if [.badBootMirror, .differentRootLabel, .mismatchedLabelVHDX].contains(caseID) {
            let handle = try FileHandle(forUpdating: input.destination)
            defer { try? handle.close() }
            let offset = caseID == .badBootMirror ? try #require(backup) : root
            try handle.seek(toOffset: UInt64(offset))
            try handle.write(contentsOf: Data([0x44]))
        }
        func listed(_ url: URL) async throws -> FileEntry {
            let rows = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
            return try #require(rows.first(where: { $0.url == url }))
        }
        let vhdx = [.fat32VHDX, .mismatchedLabelVHDX].contains(caseID)
        let row: FileEntry
        if vhdx || caseID == .fat16QCOW2 {
            let raw = try await listed(input.destination)
            let observed = try await operations.observeSelection([directory, raw.url], preventingMaterialization: true)
            let wrapper: ReceivedFilePlan
            if vhdx {
                let converter = try await VHDXDiskImage.inspectFixedCopy(raw, excluding: [])
                wrapper = try await converter.prepareCopy(of: raw, named: "Wrapped.vhdx", observing: observed,
                    excluding: [], using: operations)
            } else {
                let converter = try await QCOW2Conversion.inspect(raw, excluding: [])
                wrapper = try await converter.prepareCopy(of: raw, named: "Wrapped.qcow2", observing: observed,
                    excluding: [], using: operations)
            }
            try #require(await operations.performReceivedFile(wrapper).result.disposition == .succeeded)
            row = try await listed(wrapper.destination)
        } else if caseID == .fat32DMG {
            let packed = directory.appendingPathComponent("Wrapped.dmg")
            try Self.udif(source, firstRunBytes: 16 << 10, checksummed: true, tables: .split).write(to: packed, options: .withoutOverwriting)
            row = try await listed(packed)
        } else { row = try await listed(input.destination) }
        if [.badBootMirror, .differentRootLabel, .mismatchedLabelVHDX].contains(caseID) {
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
                try await RawDiskImageLayout.inspectVolumeLabels(row, excluding: [])
            }
            return
        }
        let sourceHash = SHA256.hash(data: source)
        let wrapperHash = row.url == input.destination ? nil : try SHA256.hash(data: Data(contentsOf: row.url, options: .mappedIfSafe))
        let offer = try await RawDiskImageLayout.inspectVolumeLabels(row, excluding: [])
        #expect(offer.partitions.map(\.id) == original.partitions.map(\.id))
        if vhdx || [.fat16QCOW2, .fat32DMG].contains(caseID) { #expect(offer.rawSourceFormat == row.url.pathExtension.uppercased()) }
        let name = try #require(offer.volumeName("new label", for: partition.id))
        #expect(name == "NEW LABEL" && offer.volumeName("NO NAME", for: partition.id) == nil)
        let reviewed = try await operations.observeSelection([directory, row.url], preventingMaterialization: true)
        let plan = try await offer.prepareCopy(of: row, partition: partition.id, label: name, named: "Renamed.img",
            observing: reviewed, excluding: [], using: operations)
        let result = await operations.performReceivedFile(plan)
        try #require(result.result.disposition == .succeeded)
        let copy = try Data(contentsOf: plan.destination, options: .mappedIfSafe)
        let parsed = try Self.readImage(copy)
        #expect(parsed.diskGUID == original.diskGUID && parsed.scheme == original.scheme
            && parsed.partitions.filter { $0.id != partition.id } == original.partitions.filter { $0.id != partition.id })
        let changed = try #require(parsed.partitions.last)
        #expect(offer.currentName(for: changed) == name)
        var from = 0
        for offset in ([boot, root] + (backup.map { [$0] } ?? [])).sorted() {
            #expect(copy[from..<offset] == source[from..<offset] && copy[offset..<(offset + 11)].elementsEqual("NEW LABEL  ".utf8))
            from = offset + 11
        }
        #expect(copy.suffix(from: from) == source.suffix(from: from) && copy.count == source.count)
        #expect(try SHA256.hash(data: Data(contentsOf: input.destination, options: .mappedIfSafe)) == sourceHash)
        if let wrapperHash { #expect(try SHA256.hash(data: Data(contentsOf: row.url, options: .mappedIfSafe)) == wrapperHash) }
        let undone = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(result.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
    }

    enum Ext4LabelImage: CaseIterable, Sendable { case volume, mbr, contiguousDMG, compressedDMG }

    @Test(arguments: Ext4LabelImage.allCases)
    func renamesDetachedExt4WithVerifiedBackups(_ variant: Ext4LabelImage) async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = directory.appendingPathComponent("History", isDirectory: true)
        let operations = RecoverableFileOperations(journalDirectory: history)
        let folder = try await operations.observeSelection([directory], preventingMaterialization: true)
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 144))
        let layout: BlankDiskImageOptions.Layout = switch variant {
        case .volume: .volumeExt4
        case .mbr: .mbrExt4
        case .contiguousDMG, .compressedDMG: .guidExt4
        }
        let input = try await operations.prepareBlankDiskImage(.init(layout: layout, size: size, volumeLabel: "Before"),
            named: "Original.img", in: directory, observing: folder, chosenCloudRoots: [])
        let created = await operations.performReceivedFile(input)
        try #require(created.result.disposition == .succeeded)
        func listed(_ url: URL) async throws -> FileEntry {
            let rows = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
            return try #require(rows.first { $0.url == url })
        }
        func wrap(_ guest: Data, named name: String) throws -> URL {
            let packed = if variant == .contiguousDMG {
                try guest + UDIFImageFooter(guestBytes: UInt64(guest.count)).encode(crc: UDIFImageFooter.checksum(guest, updating: 0))
            } else {
                try Self.udif(guest, firstRunBytes: 16 << 10, checksummed: true, tables: .split)
            }
            let url = directory.appendingPathComponent(name)
            try packed.write(to: url, options: .withoutOverwriting)
            return url
        }
        let source = try Data(contentsOf: input.destination, options: .mappedIfSafe)
        let wrapped = [.contiguousDMG, .compressedDMG].contains(variant)
        let row = try await listed(wrapped ? wrap(source, named: "Wrapped.dmg") : input.destination)
        let hash = SHA256.hash(data: source)
        let packedHash = wrapped ? try SHA256.hash(data: Data(contentsOf: row.url, options: .mappedIfSafe)) : nil
        let offer = try await RawDiskImageLayout.inspectVolumeLabels(row, excluding: [])
        let partition = try #require(offer.partitions.first)
        #expect(offer.rawSourceFormat == (wrapped ? "DMG" : nil))
        #expect(offer.format(for: partition) == .ext4 && offer.currentName(for: partition) == "Before")
        #expect(offer.volumeName("Before", for: partition.id) == nil)
        #expect(offer.volumeName("An impossible label", for: partition.id) == nil)
        #expect(offer.volumeName("répertoire", for: partition.id) == nil)
        let label = "After Backup 123"
        let selected = try await operations.observeSelection([directory, row.url], preventingMaterialization: true)
        let plan = try await offer.prepareCopy(of: row, partition: partition.id, label: label, named: "Renamed.img",
            observing: selected, excluding: [], using: operations)
        let published = await operations.performReceivedFile(plan)
        try #require(published.result.disposition == .succeeded)
        let copy = try Data(contentsOf: plan.destination, options: .mappedIfSafe)
        let edited = try #require(Self.readImage(copy).partitions.first)
        #expect(edited.bytes == partition.bytes && edited.ext4Superblock?.uuid == partition.ext4Superblock?.uuid)
        let base = Int(partition.bytes.lowerBound)
        let blocks = [base + 1_024, base + 128 * (1 << 20)]
        var cursor = 0
        for offset in blocks {
            #expect(copy[cursor..<(offset + 0x78)] == source[cursor..<(offset + 0x78)])
            #expect(copy[(offset + 0x78)..<(offset + 0x88)].elementsEqual(label.utf8))
            #expect(copy[(offset + 0x88)..<(offset + 0x3fc)] == source[(offset + 0x88)..<(offset + 0x3fc)])
            let crc = Ext4Checksum.compute(copy[offset..<(offset + 0x3fc)])
            #expect(withUnsafeBytes(of: crc.littleEndian) { copy[(offset + 0x3fc)..<(offset + 0x400)].elementsEqual($0) })
            cursor = offset + 1_024
        }
        #expect(copy.count == source.count && copy.suffix(from: cursor) == source.suffix(from: cursor))
        #expect(try SHA256.hash(data: Data(contentsOf: input.destination, options: .mappedIfSafe)) == hash)
        if let packedHash { #expect(try SHA256.hash(data: Data(contentsOf: row.url, options: .mappedIfSafe)) == packedHash) }
        let undone = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(published.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))

        // A valid but divergent backup is also ineligible.
        let backup = blocks[1]
        var mismatch = source.subdata(in: backup..<(backup + 1_024))
        mismatch[0x78] = UInt8(ascii: "X")
        let crc = Ext4Checksum.compute(mismatch.prefix(0x3fc))
        withUnsafeBytes(of: crc.littleEndian) { mismatch.replaceSubrange(0x3fc..<0x400, with: $0) }
        let file = try FileHandle(forUpdating: input.destination)
        try file.seek(toOffset: UInt64(backup))
        try file.write(contentsOf: mismatch)
        try file.synchronize()
        try file.close()
        let changed: FileEntry
        if wrapped {
            let divergent = try Data(contentsOf: input.destination, options: .mappedIfSafe)
            changed = try await listed(wrap(divergent, named: "Divergent.dmg"))
        } else { changed = try await listed(row.url) }
        await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
            try await RawDiskImageLayout.inspectVolumeLabels(changed, excluding: [])
        }
    }

    enum HFSLabelImage: CaseIterable, Sendable { case volume, fourKiBGUID, appleMap, contiguousDMG, compressedDMG }

    @Test(arguments: HFSLabelImage.allCases)
    func renamesDetachedHFSRootFolderAndCatalogThread(_ variant: HFSLabelImage) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Files", isDirectory: true)
        let history = root.appendingPathComponent("History", isDirectory: true)
        let layout: BlankDiskImageOptions.Layout = switch variant {
        case .volume: .volumeHFSPlus
        case .fourKiBGUID, .compressedDMG: .guidHFSX
        case .appleMap: .appleMapHFSPlus
        case .contiguousDMG: .guidHFSPlus
        }
        let caseSensitive = layout == .guidHFSX
        let wrapped = variant == .contiguousDMG || variant == .compressedDMG
        let member = directory.appendingPathComponent("Data.txt")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let payload = Data(repeating: 0x96, count: 9_314)
        try payload.write(to: member, options: .withoutOverwriting)
        let fs = LocalFileSystem()
        func listed(_ url: URL) async throws -> FileEntry {
            let rows = try await fs.boundedEntries(in: directory, within: directory).entries
            return try #require(rows.first { $0.url == url })
        }
        let operations = RecoverableFileOperations(journalDirectory: history)
        let selection = try await operations.observeSelection([directory, member], preventingMaterialization: true)
        let size = try #require(BlankDiskImageOptions.Size(rawValue: variant == .fourKiBGUID ? 66 : 64))
        let original = try await operations.prepareBlankDiskImage(.init(layout: layout, size: size, volumeLabel: "Before",
            logicalSectorSize: variant == .fourKiBGUID ? .fourKiB : .bytes512), named: "Original.img", in: directory,
            observing: selection, including: [listed(member)], chosenCloudRoots: [])
        let created = await operations.performReceivedFile(original)
        try #require(created.result.disposition == .succeeded)

        func wrap(_ guest: Data, named name: String) throws -> URL {
            let packed = if variant == .contiguousDMG {
                try guest + UDIFImageFooter(guestBytes: UInt64(guest.count)).encode(crc: UDIFImageFooter.checksum(guest, updating: 0))
            } else {
                try Self.udif(guest, firstRunBytes: 16 << 10, checksummed: true, tables: .split)
            }
            let output = directory.appendingPathComponent(name)
            try packed.write(to: output, options: .withoutOverwriting)
            return output
        }
        let before = try Data(contentsOf: original.destination, options: .mappedIfSafe)
        let hash = SHA256.hash(data: before)
        let row = try await listed(wrapped ? wrap(before, named: "Checked.dmg") : original.destination)
        let packedHash = wrapped ? try SHA256.hash(data: Data(contentsOf: row.url, options: .mappedIfSafe)) : nil
        let edit = try await RawDiskImageLayout.inspectVolumeLabels(row, excluding: [])
        #expect(edit.rawSourceFormat == (wrapped ? "DMG" : nil))
        let part = try #require(edit.partitions.first)
        #expect(edit.currentName(for: part) == "Before" && edit.format(for: part) == (caseSensitive ? .hfsX : .hfsPlus))
        #expect(part.hfsVolumeHeader?.checkedCatalog == .init(volumeLabel: "Before", fileCount: 1))
        let label = "Replacement Volume 123456789012"
        #expect(label.utf8.count == 31 && edit.volumeName(label, for: part.id) == label)
        #expect(edit.volumeName(label + "1", for: part.id) == nil && edit.volumeName("Before ", for: part.id) == nil)
        let observed = try await operations.observeSelection([directory, row.url], preventingMaterialization: true)
        let plan = try await edit.prepareCopy(of: row, partition: part.id, label: label, named: "Changed.img",
            observing: observed, excluding: [], using: operations)
        let completed = await operations.performReceivedFile(plan)
        try #require(completed.result.disposition == .succeeded)
        let new = try await RawDiskImageLayout.inspectVolumeLabels(listed(plan.destination), excluding: [])
        let newPart = try #require(new.partitions.first)
        #expect(newPart.id == part.id && newPart.bytes == part.bytes && newPart.kind == part.kind)
        #expect(new.currentName(for: newPart) == label)
        #expect(newPart.hfsVolumeHeader?.checkedCatalog == .init(volumeLabel: label, fileCount: 1))

        let copy = try Data(contentsOf: plan.destination, options: .mappedIfSafe)
        let base = Int(part.bytes.lowerBound), block = 4_096
        func big<T: FixedWidthInteger>(_ type: T.Type, _ offset: Int, in data: Data) -> Int {
            data.withUnsafeBytes { Int(T(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: type))) }
        }
        let catalog = big(UInt32.self, base + 1_024 + 288, in: before)
        let leaf = base + (catalog + 1) * block, firstData = base + (catalog + 16) * block
        #expect(copy[..<leaf] == before[..<leaf] && copy[(leaf + block)...] == before[(leaf + block)...])
        #expect(copy[firstData..<(firstData + payload.count)] == payload)
        let thread = try #require((0..<block).contains(big(UInt16.self, leaf + block - 4, in: copy))
            ? (leaf + big(UInt16.self, leaf + block - 4, in: copy)) : nil)
        let encoded = label.utf8.flatMap { [UInt8(0), $0] }
        #expect(copy[(leaf + 22)..<(leaf + 22 + encoded.count)].elementsEqual(encoded))
        #expect(copy[(thread + 18)..<(thread + 18 + encoded.count)].elementsEqual(encoded))
        #expect(try SHA256.hash(data: Data(contentsOf: original.destination, options: .mappedIfSafe)) == hash)
        if let packedHash { #expect(try SHA256.hash(data: Data(contentsOf: row.url, options: .mappedIfSafe)) == packedHash) }
        let canceled = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(completed.recordID))
        #expect(canceled.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))

        let oldThread = leaf + big(UInt16.self, leaf + block - 4, in: before)
        let damagedFile: URL
        if wrapped {
            var newerGuest = before
            newerGuest[oldThread + 19] = UInt8(ascii: "X")
            damagedFile = try wrap(newerGuest, named: "Damaged.dmg")
        } else {
            let handle = try FileHandle(forUpdating: row.url)
            try handle.seek(toOffset: UInt64(oldThread + 19))
            try handle.write(contentsOf: Data([UInt8(ascii: "X")]))
            try handle.close()
            damagedFile = row.url
        }
        let damaged = try await RawDiskImageLayout.inspect(listed(damagedFile), excluding: [])
        let header = try #require(damaged.partitions.first(where: { $0.id == part.id })?.hfsVolumeHeader)
        #expect(header.checkedCatalog == nil)
        await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
            try await RawDiskImageLayout.inspectVolumeLabels(listed(damagedFile), excluding: [])
        }
    }

    enum HFSHeaderLoss: CaseIterable, Sendable {
        case standalonePrimary, guidAlternate, appleMapPrimary, intact, bothMissing, changedCatalog, stale
    }

    @Test(arguments: HFSHeaderLoss.allCases)
    func rebuildsOnlyAnErasedHeaderOfACheckedDetachedHFSVolume(_ damage: HFSHeaderLoss) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Files", isDirectory: true)
        let history = root.appendingPathComponent("History", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let member = directory.appendingPathComponent("Member.txt")
        try Data("One generated member in the HFS catalog.\n".utf8).write(to: member, options: .withoutOverwriting)
        let fs = LocalFileSystem()
        func listed(_ url: URL) async throws -> FileEntry {
            let rows = try await fs.boundedEntries(in: directory, within: directory).entries
            return try #require(rows.first { $0.url == url })
        }
        let authored: BlankDiskImageOptions.Layout = switch damage {
        case .guidAlternate: .guidHFSX
        case .appleMapPrimary: .appleMapHFSPlus
        default: .volumeHFSPlus
        }
        let operations = RecoverableFileOperations(journalDirectory: history)
        let selection = try await operations.observeSelection([directory, member], preventingMaterialization: true)
        let size = try #require(BlankDiskImageOptions.Size(rawValue: damage == .guidAlternate ? 66 : 64))
        let plan = try await operations.prepareBlankDiskImage(.init(layout: authored, size: size, volumeLabel: "Before Damage",
            logicalSectorSize: damage == .guidAlternate ? .fourKiB : .bytes512), named: "Original.img", in: directory,
            observing: selection, including: [listed(member)], chosenCloudRoots: [])
        let created = await operations.performReceivedFile(plan)
        try #require(created.result.disposition == .succeeded)
        let original = plan.destination
        let untouched = try await RawDiskImageLayout.inspect(listed(original), excluding: [])
        let part = try #require(untouched.partitions.first(where: { $0.hfsVolumeHeader != nil }))
        let primary = part.bytes.lowerBound + 1_024, alternate = part.bytes.upperBound - 1_024
        let blank = Data(count: 512)
        let validDigest = try SHA256.hash(data: Data(contentsOf: original, options: .mappedIfSafe))
        func overwrite(_ bytes: Data, at offset: UInt64) throws {
            let file = try FileHandle(forUpdating: original)
            defer { try? file.close() }
            try file.seek(toOffset: offset)
            try file.write(contentsOf: bytes)
        }
        if damage != .intact { try overwrite(blank, at: damage == .guidAlternate ? alternate : primary) }
        if damage == .bothMissing { try overwrite(blank, at: alternate) }
        if damage == .changedCatalog { try overwrite(Data([0xff]), at: alternate + 35) }
        let row = try await listed(original)
        switch damage {
        case .intact, .bothMissing:
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
                try await RawDiskImageLayout.inspectHFSHeaderRepair(row, excluding: [])
            }
            return
        case .changedCatalog:
            await #expect(throws: RawDiskImageLayout.Failure.invalidLayout) {
                try await RawDiskImageLayout.inspectHFSHeaderRepair(row, excluding: [])
            }
            return
        default: break
        }
        let offer = try await RawDiskImageLayout.inspectHFSHeaderRepair(row, excluding: [])
        #expect(offer.side == (damage == .guidAlternate ? .alternate : .primary))
        #expect(offer.volumeLabel == "Before Damage" && offer.format == (damage == .guidAlternate ? .hfsX : .hfsPlus))
        #expect(offer.partitionID == (untouched.scheme == .volumeOnly ? nil : part.id))
        let witnessed = try await operations.observeSelection([directory, original], preventingMaterialization: true)
        if damage == .stale {
            try overwrite(Data([0xff]), at: alternate + 35)
            await #expect(throws: FileOperationFailure.sourceChanged) {
                try await offer.prepareCopy(of: row, named: "Recovered.img", observing: witnessed, excluding: [], using: operations)
            }
            return
        }
        let occupied = directory.appendingPathComponent("Occupied.img")
        let retained = Data("Keep the occupied output.\n".utf8)
        try retained.write(to: occupied, options: .withoutOverwriting)
        await #expect(throws: FileOperationFailure.conflict) {
            try await offer.prepareCopy(of: row, named: occupied.lastPathComponent, observing: witnessed, excluding: [], using: operations)
        }
        let damagedDigest = try SHA256.hash(data: Data(contentsOf: original, options: .mappedIfSafe))
        let copy = try await offer.prepareCopy(of: row, named: "Recovered.img", observing: witnessed, excluding: [], using: operations)
        let published = await operations.performReceivedFile(copy)
        try #require(published.result.disposition == .succeeded)
        #expect(try SHA256.hash(data: Data(contentsOf: copy.destination, options: .mappedIfSafe)) == validDigest)
        #expect(try SHA256.hash(data: Data(contentsOf: original, options: .mappedIfSafe)) == damagedDigest)
        #expect(try await RawDiskImageLayout.inspect(listed(copy.destination), excluding: []) == untouched)
        let cold = RecoverableFileOperations(journalDirectory: history)
        #expect(await cold.undo(recordID: try #require(published.recordID)).result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: copy.destination.path))
        #expect(try Data(contentsOf: occupied) == retained)
    }

    enum FourKiBEdit: CaseIterable, Sendable {
        case addHFSX, addExFAT, addFAT32, formatExt4, formatExFAT, formatFAT32, replaceAPFS, remove, systemAPFS, occupiedGap
    }

    @Test(arguments: FourKiBEdit.allCases)
    func editsCheckedFourKiBGUIDPartitionsInANewImage(_ edit: FourKiBEdit) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = root.appendingPathComponent("History")
        let file = root.appendingPathComponent("Four KiB.img")
        let large = edit == .addFAT32 || edit == .formatFAT32
        let minimumFAT32 = 257
        let capacity = (large ? 352 : 160) << 20, sector = 4_096, begin = 1 << 20
        let extent = (edit == .formatFAT32 ? minimumFAT32 : 64) << 20
        let additionSize = edit == .addFAT32 ? minimumFAT32 : 64
        let lastSector = capacity / sector - 1, backupStart = capacity - 16_384 - sector
        let guest = begin..<(begin + extent), tail = guest.upperBound..<(guest.upperBound + (additionSize << 20))
        let isAPFS = edit == .replaceAPFS || edit == .systemAPFS
        let sourceKind = isAPFS ? UUID(uuidString: "7C3457EF-0000-11AA-AA11-00306543ECAC") : UUID(uuidString: "0FC63DAF-8483-4772-8E79-3D69D8477DE4")
        let kind = try #require(sourceKind)

        func crc(_ bytes: Data) -> UInt32 {
            bytes.withUnsafeBytes { UInt32(truncatingIfNeeded: zlib.crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt(bytes.count))) }
        }
        var mbr = Data(count: sector)
        mbr[450] = 0xee; mbr[510] = 0x55; mbr[511] = 0xaa
        Self.write(UInt32(1), at: 454, in: &mbr)
        Self.write(UInt32(lastSector), at: 458, in: &mbr)
        try mbr.write(to: file, options: .withoutOverwriting)
        let seed = try FileHandle(forUpdating: file)
        try seed.truncate(atOffset: UInt64(capacity))
        func store(_ contents: Data, at offset: Int) throws {
            try seed.seek(toOffset: UInt64(offset))
            try seed.write(contentsOf: contents)
        }
        var table = Data(count: 16_384)
        let rawGUID = withUnsafeBytes(of: kind.uuid) { Array($0) }
        table.replaceSubrange(0..<16, with: ([3, 2, 1, 0, 5, 4, 7, 6] + Array(8..<16)).map { rawGUID[$0] })
        table[16] = 0x91
        Self.write(UInt64(guest.lowerBound / sector), at: 32, in: &table)
        Self.write(UInt64(guest.upperBound / sector - 1), at: 40, in: &table)
        for (index, unit) in "Existing".utf16.enumerated() { Self.write(unit, at: 56 + 2 * index, in: &table) }
        for (index, alternate, tableLBA) in [(1, lastSector, 2), (lastSector, 1, backupStart / sector)] {
            var header = Data(count: sector)
            header.replaceSubrange(0..<8, with: "EFI PART".utf8)
            Self.write(UInt32(0x10000), at: 8, in: &header)
            Self.write(UInt32(92), at: 12, in: &header)
            Self.write(UInt64(index), at: 24, in: &header)
            Self.write(UInt64(alternate), at: 32, in: &header)
            Self.write(UInt64(6), at: 40, in: &header)
            Self.write(UInt64(backupStart / sector - 1), at: 48, in: &header)
            header[56] = 0xb5
            Self.write(UInt64(tableLBA), at: 72, in: &header)
            Self.write(UInt32(128), at: 80, in: &header)
            Self.write(UInt32(128), at: 84, in: &header)
            Self.write(crc(table), at: 88, in: &header)
            Self.write(crc(header.prefix(92)), at: 16, in: &header)
            try store(header, at: index * sector)
            try store(table, at: tableLBA * sector)
        }
        if isAPFS {
            try store(Self.copyableAPFSExtent(fusion: false, roleFree: edit != .systemAPFS, reportedLength: extent), at: begin)
        } else {
            let superblock = Self.ext4Header(blockBytes: sector, capacity: UInt64(extent), label: Array("Old Data".utf8), uuid: UUID())
            try store(superblock, at: begin + 1_024)
        }
        let canary = Data("Exact generated partition bytes".utf8)
        let canaryOffset = begin + (20 << 20)
        try store(canary, at: canaryOffset)
        if edit == .occupiedGap { try store(canary, at: tail.lowerBound + sector) }
        try seed.synchronize()
        try seed.close()
        let listing = try await LocalFileSystem().boundedEntries(in: root, within: root).entries
        let row = try #require(listing.first { $0.url == file })
        let old = try await RawDiskImageLayout.inspect(row, excluding: [])
        let oldPartition = try #require(old.partitions.first)
        #expect(old.logicalSectorBytes == sector && oldPartition.bytes == UInt64(guest.lowerBound)..<UInt64(guest.upperBound))
        if edit == .systemAPFS {
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) { try await RawDiskImageLayout.inspectEditablePartitions(row, excluding: []) }
            return
        }
        let engine = RecoverableFileOperations(journalDirectory: history)
        let observed = try await engine.observeSelection([root, file], preventingMaterialization: true)
        let target = root.appendingPathComponent("Changed.img")
        let plan: ReceivedFilePlan
        let adding = [.addHFSX, .addExFAT, .addFAT32, .occupiedGap].contains(edit)
        var expectedFormats: [BlankDiskImageOptions.PartitionFormat] = [.exFAT, .hfsPlus, .hfsX, .ext4, .apfs, .apfsCaseSensitive]
        if large { expectedFormats.insert(.fat32, at: 1) }
        if adding {
            let offer = try await RawDiskImageLayout.inspectPartitionAddition(row, excluding: [])
            let space = try #require(offer.spaces.first)
            #expect(offer.formats == expectedFormats && space.startByte == UInt64(tail.lowerBound))
            #expect(offer.sizes(for: .fat32, in: space)?.lowerBound == (edit == .addFAT32 ? minimumFAT32 : nil))
            await #expect(throws: FileOperationFailure.invalidRequest) {
                try await offer.prepareCopy(of: row, in: space, format: .fat32, label: "Held", sizeMiB: minimumFAT32 - 1,
                    named: target.lastPathComponent, observing: observed, excluding: [], using: engine)
            }
            let newFormat: BlankDiskImageOptions.PartitionFormat = edit == .addFAT32 ? .fat32 : edit == .addExFAT ? .exFAT : .hfsX
            func prepareAddition() async throws -> ReceivedFilePlan {
                try await offer.prepareCopy(of: row, in: space, format: newFormat, label: "New Volume", sizeMiB: additionSize,
                    named: target.lastPathComponent, observing: observed, excluding: [], using: engine)
            }
            if edit == .occupiedGap {
                await #expect(throws: FileOperationFailure.sourceChanged) { try await prepareAddition() }
                #expect(!FileManager.default.fileExists(atPath: target.path))
                return
            }
            plan = try await prepareAddition()
        } else {
            let offer = try await RawDiskImageLayout.inspectEditablePartitions(row, excluding: [])
            #expect(offer.formats == expectedFormats && offer.partitions == old.partitions)
            if edit == .remove {
                plan = try await offer.prepareCopyRemoving(oldPartition.id, from: row, named: target.lastPathComponent,
                    observing: observed, excluding: [], using: engine)
            } else {
                let newFormat: BlankDiskImageOptions.PartitionFormat = edit == .formatFAT32 ? .fat32 : edit == .formatExFAT ? .exFAT : .ext4
                plan = try await offer.prepareCopy(of: row, partition: oldPartition.id, format: newFormat, label: "New Volume",
                    named: target.lastPathComponent, observing: observed, excluding: [], using: engine)
            }
        }
        let before = try Data(contentsOf: file, options: .mappedIfSafe)
        let initial = SHA256.hash(data: before)
        let result = await engine.performReceivedFile(plan)
        do {
            try #require(result.result.disposition == .succeeded)
            let after = try Data(contentsOf: target, options: .mappedIfSafe)
            let changed = try Self.read(after)
            #expect(changed.logicalSectorBytes == sector && changed.diskGUID == old.diskGUID && after.count == capacity)
            if adding {
                #expect(changed.partitions.first == oldPartition)
                let added = try #require(changed.partitions.last)
                if edit == .addExFAT {
                    #expect(added.kind == .basicData && added.exFATBootRecord?.rootMetadata?.volumeLabel == "New Volume")
                } else if edit == .addFAT32 {
                    #expect(added.kind == .basicData && added.fat32BootRecord?.volumeLabel == "NEW VOLUME")
                    #expect(try Self.readPopulatedFAT(at: target, offset: added.bytes.lowerBound).files.isEmpty)
                } else {
                    #expect(added.kind == .macOSExtended && added.hfsVolumeHeader?.catalogComparison == .caseSensitive)
                }
                #expect(after[guest] == before[guest] && after[tail.upperBound..<backupStart] == before[tail.upperBound..<backupStart])
            } else if edit == .remove {
                #expect(changed.partitions.isEmpty && after[guest].allSatisfy { $0 == 0 })
            } else {
                let formatted = try #require(changed.partitions.first)
                #expect(formatted.bytes == oldPartition.bytes && formatted.guidEntry?.identity == oldPartition.guidEntry?.identity
                    && formatted.apfsHeader == nil)
                if edit == .formatExFAT {
                    #expect(formatted.kind == .basicData && formatted.exFATBootRecord?.rootMetadata?.volumeLabel == "New Volume")
                } else if edit == .formatFAT32 {
                    #expect(formatted.kind == .basicData && formatted.fat32BootRecord?.volumeLabel == "NEW VOLUME")
                    #expect(try Self.readPopulatedFAT(at: target, offset: formatted.bytes.lowerBound).files.isEmpty)
                } else {
                    #expect(formatted.ext4Superblock?.volumeLabel == "New Volume")
                }
                #expect(after[canaryOffset..<(canaryOffset + canary.count)].allSatisfy { $0 == 0 })
            }
            let undo = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(result.recordID))
            #expect(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: target.path))
        }
        #expect(try SHA256.hash(data: Data(contentsOf: file, options: .mappedIfSafe)) == initial)
    }

    struct TrailingPartition: Sendable {
        let format: BlankDiskImageOptions.PartitionFormat
        let mbr: Bool
        var residualData = false

        static let cases = BlankDiskImageOptions.PartitionFormat.allCases.map { Self(format: $0, mbr: false) }
            + [.exFAT, .fat16, .fat32, .hfsPlus, .hfsX, .ext4].map { Self(format: $0, mbr: true) }
            + [Self(format: .exFAT, mbr: false, residualData: true), Self(format: .ext4, mbr: true, residualData: true)]
    }

    @Test(arguments: TrailingPartition.cases)
    func addsPartitionsOnlyToCompletelyZeroUnallocatedSpace(_ variant: TrailingPartition) async throws {
        let format = variant.format
        let typedLabel = format == .exFAT ? "資料" : "New Data"
        let expectedLabel = try #require(format.volumeName(typedLabel))
        let scope = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: scope) }
        let files = scope.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
        let history = scope.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let directory = try await engine.observeSelection([files], preventingMaterialization: true)
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 160))
        let options = BlankDiskImageOptions(layout: variant.mbr ? .fat16 : .guidFAT16, size: size,
            volumeLabel: "Legacy", trailingUnallocatedMiB: 80)
        let image = try await engine.prepareBlankDiskImage(options, named: "Original.img", in: files,
            observing: directory, chosenCloudRoots: [])
        let created = await engine.performReceivedFile(image)
        #expect(created.result.disposition == .succeeded)
        let source = image.destination, output = files.appendingPathComponent("Two Volumes.img")
        let expectedStart: UInt64 = 80 << 20
        if variant.residualData || variant.mbr {
            let handle = try FileHandle(forUpdating: source)
            defer { try? handle.close() }
            if variant.residualData {
                try handle.seek(toOffset: expectedStart + (32 << 20))
                try handle.write(contentsOf: Data([0xDB]))
            }
            if variant.mbr {
                try handle.seek(toOffset: 440)
                try handle.write(contentsOf: Data([0xA3, 0x15, 0, 0x24]))
            }
            try handle.synchronize()
        }
        let original = try Data(contentsOf: source, options: .mappedIfSafe)
        let digest = SHA256.hash(data: original)
        let rows = try await LocalFileSystem().boundedEntries(in: files, within: files).entries
        let entry = try #require(rows.first { $0.url == source })
        let before = try await RawDiskImageLayout.inspect(entry, excluding: [])
        let selected = try await engine.observeSelection([files, source], preventingMaterialization: true)
        let offer = try await RawDiskImageLayout.inspectPartitionAddition(entry, excluding: [])
        let space = try #require(offer.spaces.first)
        #expect(offer.spaces.count == 1 && space.startByte == expectedStart && space.maximumSizeMiB == (variant.mbr ? 80 : 79))
        #expect(offer.formats == (variant.mbr ? [.exFAT, .fat32, .fat16, .hfsPlus, .hfsX, .ext4]
            : BlankDiskImageOptions.PartitionFormat.allCases))
        let prepare = {
            try await offer.prepareCopy(of: entry, in: space, format: format, label: typedLabel, sizeMiB: 64,
                named: output.lastPathComponent, observing: selected, excluding: [], using: engine)
        }
        if variant.residualData {
            await #expect(throws: FileOperationFailure.sourceChanged) { try await prepare() }
            #expect(!FileManager.default.fileExists(atPath: output.path))
        } else {
            let plan = try await prepare(), result = await engine.performReceivedFile(plan)
            #expect(result.result.disposition == .succeeded)
            let afterRows = try await LocalFileSystem().boundedEntries(in: files, within: files).entries
            let outputEntry = try #require(afterRows.first { $0.url == output })
            let layout = try await RawDiskImageLayout.inspect(outputEntry, excluding: [])
            let partition = try #require(layout.partitions.last)
            #expect(layout.scheme == before.scheme && layout.byteCount == before.byteCount && layout.diskGUID == before.diskGUID
                && Array(layout.partitions.dropLast()) == before.partitions)
            #expect(partition.bytes == expectedStart..<(expectedStart + (64 << 20)))
            #expect(partition.guidEntry?.name == (variant.mbr ? nil : expectedLabel))
            switch format {
            case .exFAT:
                #expect(partition.kind == .basicData && partition.exFATBootRecord?.rootMetadata?.volumeLabel == "資料")
            case .fat16:
                #expect(partition.kind == (variant.mbr ? .fat16 : .basicData) && partition.fat16BootRecord?.volumeLabel == "NEW DATA")
            case .fat32:
                #expect(partition.kind == (variant.mbr ? .fat32 : .basicData) && partition.fat32BootRecord?.volumeLabel == "NEW DATA")
                #expect(partition.fat32BootRecord?.allocation?.checkedMirror == true)
            case .hfsPlus:
                #expect(partition.kind == .macOSExtended && partition.hfsVolumeHeader?.format == .hfsPlus)
                #expect(partition.hfsVolumeHeader?.checkedCatalog?.volumeLabel == "New Data")
            case .hfsX:
                #expect(partition.kind == .macOSExtended && partition.hfsVolumeHeader?.catalogComparison == .caseSensitive)
                #expect(partition.hfsVolumeHeader?.checkedCatalog?.volumeLabel == "New Data")
            case .ext4:
                #expect(partition.kind == .linuxData && partition.ext4Superblock?.volumeLabel == "New Data")
            case .apfs, .apfsCaseSensitive:
                let container = try #require(partition.apfsHeader)
                let volumes = try #require(container.volumes)
                #expect(partition.kind == .apfs && volumes.count == 1
                    && volumes.first?.name == expectedLabel && volumes.first?.caseSensitive == (format == .apfsCaseSensitive))
            }
            let storage = try Data(contentsOf: output, options: .mappedIfSafe)
            let previousSpace = (variant.mbr ? 512 : 17_408)..<Int(expectedStart)
            #expect(original[previousSpace] == storage[previousSpace])
            let trailingSpace = Int(partition.bytes.upperBound)..<(storage.count - (variant.mbr ? 0 : 16_896))
            #expect(original[trailingSpace] == storage[trailingSpace])
            if variant.mbr { #expect(original[..<462] == storage[..<462] && original[478..<512] == storage[478..<512]) }
            if variant.mbr && (format == .hfsPlus || format == .hfsX) { #expect(storage[466] == 0xaf) }
            let cold = RecoverableFileOperations(journalDirectory: history)
            let undone = await cold.undo(recordID: try #require(result.recordID))
            #expect(undone.result.disposition == .succeeded)
            #expect(!FileManager.default.fileExists(atPath: output.path))
        }
        #expect(try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == digest)
    }

    @Test func primaryMBRAdditionRefusesAmbiguousUnusedEntriesAndBackupTableEvidence() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("History"))
        let observed = try await engine.observeSelection([root], preventingMaterialization: true)
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 128))
        let options = BlankDiskImageOptions(layout: .fat16, size: size, volumeLabel: "Legacy", trailingUnallocatedMiB: 64)
        let input = try await engine.prepareBlankDiskImage(options, named: "Legacy.img", in: root, observing: observed, chosenCloudRoots: [])
        let created = await engine.performReceivedFile(input)
        try #require(created.result.disposition == .succeeded)
        let file = try FileHandle(forUpdating: input.destination)
        defer { try? file.close() }
        let end = try file.seekToEnd()
        for (offset, bytes) in [(UInt64(462), Data([0x80])), (end - 512, Data("EFI PART".utf8)),
                                (end - 512, Data("conectix".utf8))] {
            try file.seek(toOffset: offset)
            try file.write(contentsOf: bytes)
            try file.synchronize()
            let listing = try await LocalFileSystem().boundedEntries(in: root, within: root).entries
            let row = try #require(listing.first { $0.url == input.destination })
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) { try await RawDiskImageLayout.inspectPartitionAddition(row, excluding: []) }
            try file.seek(toOffset: offset)
            try file.write(contentsOf: Data(count: bytes.count))
            try file.synchronize()
        }
    }

    enum PartitionEditCase: CaseIterable, Sendable {
        case guid, mbr, activeMBR, changedAfterReview
        case removeGUID, removeMBR, removeLastMBR, removeAfterReview
        case fixedVHDX, changedFixedVHDX, removeFixedVHDX
        case qcow2, changedQCOW2, removeQCOW2
    }

    enum EmptyAllocatedPartitionCase: CaseIterable, Sendable {
        case rawExFAT, rawAPFS, fixedVHDX, qcow2, rawMBR, fixedVHDMBR, fixedVHDXMBR, qcow2MBR

        var isMBR: Bool { [.rawMBR, .fixedVHDMBR, .fixedVHDXMBR, .qcow2MBR].contains(self) }
        var keepsVHDFooter: Bool { self == .fixedVHDMBR }
    }

    @Test(arguments: EmptyAllocatedPartitionCase.allCases)
    func initializesOrRemovesAnEntirelyEmptyAllocatedPartitionInANewImage(_ variant: EmptyAllocatedPartitionCase) async throws {
        let format: BlankDiskImageOptions.PartitionFormat = variant == .rawAPFS || variant == .fixedVHDX ? .apfs : .exFAT
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = root.appendingPathComponent("History")
        let engine = RecoverableFileOperations(journalDirectory: history, prefersPrivateTransferStorage: true)
        let filesystem = LocalFileSystem()
        func listed(_ url: URL) async throws -> FileEntry {
            try #require(try await filesystem.boundedEntries(in: root, within: root).entries.first { $0.url == url })
        }
        let seed = try await engine.prepareBlankDiskImage(.init(layout: variant.isMBR ? .mbrExFAT : .guidExFAT,
            size: try #require(.init(rawValue: 146)), volumeLabel: "Neighbor", trailingUnallocatedMiB: 72,
            logicalSectorSize: format == .apfs ? .fourKiB : .bytes512), named: "Seed.img", in: root,
            observing: engine.observeSelection([root], preventingMaterialization: true), chosenCloudRoots: [])
        try #require(await engine.performReceivedFile(seed).result.disposition == .succeeded)
        let base = try await listed(seed.destination)
        let addition = try await RawDiskImageLayout.inspectPartitionAddition(base, excluding: [])
        let space = try #require(addition.spaces.first)
        let paired = try await addition.prepareCopy(of: base, in: space, format: variant.isMBR ? .fat32 : .exFAT,
            label: "Empty", sizeMiB: 64,
            named: "Original.img", observing: engine.observeSelection([root, base.url], preventingMaterialization: true),
            excluding: [], using: engine)
        try #require(await engine.performReceivedFile(paired).result.disposition == .succeeded)
        let guest = paired.destination
        let layout = try await RawDiskImageLayout.inspect(listed(guest), excluding: [])
        try #require(layout.partitions.count == 2)
        let empty = layout.partitions[1]
        let neighbor = layout.partitions[0]
        let file = try FileHandle(forUpdating: guest)
        defer { try? file.close() }
        let zeros = Data(count: 1 << 20)
        try file.seek(toOffset: empty.bytes.lowerBound)
        var bytesLeft = empty.bytes.count
        while bytesLeft > 0 {
            let count = min(zeros.count, bytesLeft)
            try file.write(contentsOf: zeros.prefix(count))
            bytesLeft -= count
        }
        // The unrecognized byte is well outside every filesystem header probe.
        let tail = empty.bytes.upperBound - 1
        func setTail(_ byte: UInt8) throws {
            try file.seek(toOffset: tail)
            try file.write(contentsOf: Data([byte]))
            try file.synchronize()
        }
        func sourceImage(named name: String) async throws -> URL {
            guard [.fixedVHDX, .qcow2, .fixedVHDMBR, .fixedVHDXMBR, .qcow2MBR].contains(variant) else { return guest }
            let raw = try await listed(guest)
            let selected = try await engine.observeSelection([root, guest], preventingMaterialization: true)
            let container: ReceivedFilePlan
            if variant.keepsVHDFooter {
                let conversion = try await RawDiskImageLayout.inspectFixedVHDConversion(raw, excluding: [])
                container = try await conversion.prepareCopy(of: raw, named: name + ".vhd", observing: selected, excluding: [], using: engine)
            } else if variant == .fixedVHDX || variant == .fixedVHDXMBR {
                let conversion = try await VHDXDiskImage.inspectFixedCopy(raw, excluding: [])
                container = try await conversion.prepareCopy(of: raw, named: name + ".vhdx", observing: selected, excluding: [], using: engine)
            } else {
                let conversion = try await QCOW2Conversion.inspect(raw, excluding: [])
                container = try await conversion.prepareCopy(of: raw, named: name + ".qcow2", observing: selected, excluding: [], using: engine)
            }
            try #require(await engine.performReceivedFile(container).result.disposition == .succeeded)
            return container.destination
        }
        try setTail(0)
        let source = try await sourceImage(named: "Checked")
        let offer = try await RawDiskImageLayout.inspectEditablePartitions(listed(source), excluding: [], includingUnformatted: true)
        #expect(offer.unformattedPartitionIDs == [empty.id] && offer.removable.map(\.id) == [neighbor.id, empty.id])
        #expect(offer.formats(for: empty.id).contains(format))

        try setTail(0x9a)
        let occupied = try await listed(sourceImage(named: "Occupied"))
        if variant.isMBR {
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
                try await RawDiskImageLayout.inspectEditablePartitions(occupied, excluding: [], includingUnformatted: true)
            }
        } else {
            let detected = try await RawDiskImageLayout.inspectEditablePartitions(occupied, excluding: [], includingUnformatted: true)
            #expect(detected.partitions == [neighbor] && detected.unformattedPartitionIDs.isEmpty)
        }
        let changed = try await engine.observeSelection([root, occupied.url], preventingMaterialization: true)
        let outputExtension = variant.keepsVHDFooter ? ".vhd" : ".img"
        await #expect(throws: FileOperationFailure.sourceChanged) {
            try await offer.prepareCopy(of: occupied, partition: empty.id, format: format, label: "Ready", named: "Refused" + outputExtension,
                observing: changed, excluding: [], using: engine)
        }
        await #expect(throws: FileOperationFailure.sourceChanged) {
            try await offer.prepareCopyRemoving(empty.id, from: occupied, named: "Refused removal" + outputExtension,
                observing: changed, excluding: [], using: engine)
        }

        try setTail(0)
        let fresh = try await listed(source)
        if variant.isMBR {
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
                try await RawDiskImageLayout.inspectEditablePartitions(fresh, excluding: [])
            }
        } else {
            let ordinary = try await RawDiskImageLayout.inspectEditablePartitions(fresh, excluding: [])
            #expect(ordinary.partitions == [neighbor])
        }
        let before = try Data(contentsOf: guest, options: .mappedIfSafe)
        let digest = try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe))
        let selection = try await engine.observeSelection([root, source], preventingMaterialization: true)
        let removal = try await offer.prepareCopyRemoving(empty.id, from: fresh, named: "Unallocated" + outputExtension,
            observing: selection, excluding: [], using: engine)
        let removed = await engine.performReceivedFile(removal)
        try #require(removed.result.disposition == .succeeded)
        let emptyLayout = try await RawDiskImageLayout.inspect(listed(removal.destination), excluding: [])
        #expect(emptyLayout.scheme == layout.scheme && emptyLayout.diskGUID == layout.diskGUID && emptyLayout.partitions == [neighbor])
        if !variant.isMBR {
            #expect(emptyLayout.guidUnallocatedRanges?.contains { $0.lowerBound <= empty.bytes.lowerBound && $0.upperBound >= empty.bytes.upperBound } == true)
        }
        let preserved = try Data(contentsOf: removal.destination, options: .mappedIfSafe)
        let kept = Int(neighbor.bytes.lowerBound)..<Int(neighbor.bytes.upperBound)
        let discarded = Int(empty.bytes.lowerBound)..<Int(empty.bytes.upperBound)
        #expect(preserved[kept] == before[kept] && preserved[discarded].allSatisfy { $0 == 0 })
        let removeUndo = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(removed.recordID))
        #expect(removeUndo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: removal.destination.path))
        let updated = try await offer.prepareCopy(of: fresh, partition: empty.id, format: format, label: "Ready", named: "Formatted" + outputExtension,
            observing: selection, excluding: [], using: engine)
        let result = await engine.performReceivedFile(updated)
        try #require(result.result.disposition == .succeeded)
        let output = try Data(contentsOf: updated.destination, options: .mappedIfSafe)
        let formatted = try await RawDiskImageLayout.inspect(listed(updated.destination), excluding: [])
        let new = try #require(formatted.partitions.last)
        #expect(formatted.scheme == layout.scheme && formatted.partitions.first == neighbor && formatted.diskGUID == layout.diskGUID)
        #expect(new.id == empty.id && new.bytes == empty.bytes && new.guidEntry?.identity == empty.guidEntry?.identity)
        #expect(new.guidEntry?.name == (variant.isMBR ? nil : "Ready"))
        if format == .apfs { #expect(new.apfsHeader?.volumes?.first?.name == "Ready") }
        else { #expect(new.exFATBootRecord?.rootMetadata?.volumeLabel == "Ready") }
        let unchanged = Int(neighbor.bytes.lowerBound)..<Int(neighbor.bytes.upperBound)
        #expect(output[unchanged] == before[unchanged])
        if variant.isMBR {
            let entry = 446 + (empty.id - 1) * 16
            #expect(preserved[entry..<(entry + 16)].allSatisfy { $0 == 0 })
            #expect(output[entry + 4] == 0x07 && output[entry + 8..<(entry + 16)] == before[entry + 8..<(entry + 16)])
        }
        if variant.keepsVHDFooter {
            let footer = try Data(contentsOf: source, options: .mappedIfSafe).suffix(512)
            #expect(output.suffix(512) == footer && preserved.suffix(512) == footer)
        }
        #expect(try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == digest)
        let undo = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(result.recordID))
        #expect(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: updated.destination.path))
    }

    @Test(arguments: PartitionEditCase.allCases)
    func editsOnlyTheSelectedPartitionInANewImage(_ variant: PartitionEditCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = root.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let folder = try await engine.observeSelection([root], preventingMaterialization: true)
        let mbr = [.mbr, .activeMBR, .removeMBR, .removeLastMBR].contains(variant)
        let removing = [.removeGUID, .removeMBR, .removeLastMBR, .removeAfterReview, .removeFixedVHDX, .removeQCOW2].contains(variant)
        let fixedVHDX = [.fixedVHDX, .changedFixedVHDX, .removeFixedVHDX].contains(variant)
        let qcow2 = [.qcow2, .changedQCOW2, .removeQCOW2].contains(variant)
        let changed = [.changedAfterReview, .removeAfterReview, .changedFixedVHDX, .changedQCOW2].contains(variant)
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 160))
        let layout: BlankDiskImageOptions.Layout = variant == .removeLastMBR ? .mbrExFAT : mbr ? .mbrExFATAndFAT32 : .guidExFATAndFAT32
        let plan = try await engine.prepareBlankDiskImage(.init(layout: layout,
            size: size, volumeLabel: "Before Name", secondVolumeLabel: "Other", firstVolumeSizeMiB: variant == .removeLastMBR ? nil : 64),
            named: "Original.img", in: root, observing: folder, chosenCloudRoots: [])
        let created = await engine.performReceivedFile(plan)
        try #require(created.result.disposition == .succeeded)
        let raw = plan.destination, output = root.appendingPathComponent("Edited.img")
        let oldBytes = Data("Generated old partition payload.".utf8)
        let oldOffset: UInt64 = 11 << 20, otherOffset: UInt64 = 78 << 20
        func seed(_ source: URL, at: UInt64, bytes: Data) throws {
            let file = try FileHandle(forUpdating: source)
            defer { try? file.close() }
            try file.seek(toOffset: at)
            try file.write(contentsOf: bytes)
            try file.synchronize()
        }
        try seed(raw, at: oldOffset, bytes: oldBytes)
        if variant != .removeLastMBR { try seed(raw, at: otherOffset, bytes: Data("Other partition stays".utf8)) }
        if variant == .activeMBR { try seed(raw, at: 446, bytes: Data([0x80])) }
        let originals = try await LocalFileSystem().boundedEntries(in: root, within: root).entries
        let rawRow = try #require(originals.first { $0.url == raw })
        let source: URL
        if fixedVHDX {
            let copy = try await VHDXDiskImage.inspectFixedCopy(rawRow, excluding: [])
            let wrapped = try await copy.prepareCopy(of: rawRow, named: "Original.vhdx",
                observing: engine.observeSelection([root, raw], preventingMaterialization: true), excluding: [], using: engine)
            try #require(await engine.performReceivedFile(wrapped).result.disposition == .succeeded)
            source = wrapped.destination
        } else if qcow2 {
            let copy = try await QCOW2Conversion.inspect(rawRow, excluding: [])
            let wrapped = try await copy.prepareCopy(of: rawRow, named: "Original.qcow2",
                observing: engine.observeSelection([root, raw], preventingMaterialization: true), excluding: [], using: engine)
            try #require(await engine.performReceivedFile(wrapped).result.disposition == .succeeded)
            source = wrapped.destination
        } else { source = raw }
        let rows = try await LocalFileSystem().boundedEntries(in: root, within: root).entries
        let selected = try #require(rows.first { $0.url == source })
        let original = try await RawDiskImageLayout.inspect(rawRow, excluding: [])
        let part = try #require(original.partitions.first)
        #expect(part.id == 1 && part.bytes.lowerBound == 1 << 20)
        if variant != .removeLastMBR { #expect(part.bytes.count == 64 << 20) }
        let selection = try await engine.observeSelection([root, source], preventingMaterialization: true)
        let offer = try await RawDiskImageLayout.inspectEditablePartitions(selected, excluding: [])
        if fixedVHDX || qcow2 {
            #expect(offer.rawSourceFormat == (fixedVHDX ? "VHDX" : "QCOW2") && offer.removable.contains(part))
            await #expect(throws: FileOperationFailure.invalidRequest) {
                _ = try await offer.prepareCopy(of: selected, partition: part.id, format: .ext4, label: "New",
                    named: "Wrong.\(source.pathExtension)", observing: selection, excluding: [], using: engine)
            }
        }
        let prepare = {
            if removing {
                return try await offer.prepareCopyRemoving(part.id, from: selected,
                    named: output.lastPathComponent, observing: selection, excluding: [], using: engine)
            }
            return try await offer.prepareCopy(of: selected, partition: part.id, format: .ext4, label: "New",
                named: output.lastPathComponent, observing: selection, excluding: [], using: engine)
        }
        if variant == .activeMBR || variant == .removeLastMBR {
            #expect(!offer.removable.contains(part))
            if variant == .activeMBR { #expect(!offer.partitions.contains(part)) }
            await #expect(throws: FileOperationFailure.invalidRequest) { try await prepare() }
            #expect(!FileManager.default.fileExists(atPath: output.path))
            return
        }
        try #require(offer.partitions.contains(part))
        let before = try Data(contentsOf: raw, options: .mappedIfSafe)
        let digest = try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe))
        let edited = try await prepare()
        if changed { try seed(source, at: fixedVHDX ? 64 << 10 : qcow2 ? 0 : oldOffset, bytes: Data([0xAB])) }
        let result = await engine.performReceivedFile(edited)
        if changed {
            #expect(result.result.disposition != .succeeded)
            #expect(!FileManager.default.fileExists(atPath: output.path))
            return
        }
        try #require(result.result.disposition == .succeeded)
        let listing = try await LocalFileSystem().boundedEntries(in: root, within: root).entries
        let newRow = try #require(listing.first { $0.url == output })
        let after = try await RawDiskImageLayout.inspect(newRow, excluding: [])
        #expect(after.scheme == original.scheme && after.diskGUID == original.diskGUID
            && after.partitions.filter { $0.id != part.id } == Array(original.partitions.dropFirst()))
        let storage = try Data(contentsOf: output, options: .mappedIfSafe)
        if removing {
            #expect(!after.partitions.contains { $0.id == part.id })
            #expect(storage[Int(part.bytes.lowerBound)..<Int(part.bytes.upperBound)].allSatisfy { $0 == 0 })
            if mbr { #expect(before[..<446] == storage[..<446] && storage[446..<462] == Data(count: 16) && before[462..<512] == storage[462..<512]) }
            let reusable = try await RawDiskImageLayout.inspectPartitionAddition(newRow, excluding: [])
            #expect(reusable.spaces.contains { $0.startByte == part.bytes.lowerBound && $0.maximumSizeMiB >= 64 })
        } else {
            let reformattedPart = try #require(after.partitions.first)
            #expect(part.bytes == reformattedPart.bytes && part.id == reformattedPart.id
                && part.guidEntry?.identity == reformattedPart.guidEntry?.identity)
            #expect(reformattedPart.ext4Superblock?.volumeLabel == "New" && reformattedPart.guidEntry?.name == (mbr ? nil : "New"))
            if mbr { #expect(before[..<450] == storage[..<450] && before[451..<512] == storage[451..<512]) }
        }
        let relevant = Int(oldOffset)..<(Int(oldOffset) + oldBytes.count)
        #expect(before[relevant] == oldBytes && storage[relevant].allSatisfy { $0 == 0 })
        let stablePrefix = (mbr ? 512 : 17_408)..<Int(part.bytes.lowerBound)
        let stableTail = Int(part.bytes.upperBound)..<(before.count - (mbr ? 0 : 16_896))
        #expect(before[stablePrefix] == storage[stablePrefix] && before[stableTail] == storage[stableTail])
        #expect(try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == digest)
        let cold = RecoverableFileOperations(journalDirectory: history)
        let undo = await cold.undo(recordID: try #require(result.recordID))
        #expect(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path))
    }

    enum PartitionGapImage: CaseIterable, Sendable { case raw, fixedVHDX, qcow2 }

    @Test(arguments: DetachedVolumeContainer.allCases)
    func convertsCheckedExtendedMBRIntoSeparateGUIDDataImage(_ container: DetachedVolumeContainer) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent(container == .fixedVHD ? "Data.vhd" : "Data.raw")
        let capacity = UInt64(384 << 20), extended = UInt64(70 << 20), end = UInt64(352 << 20)
        let logicalRecords = [70, 140, 210, 280].map { UInt64($0) << 20 }
        let filesystemBytes = UInt64(64 << 20)
        try Data().write(to: input, options: .withoutOverwriting)
        let file = try FileHandle(forUpdating: input)
        defer { try? file.close() }
        try file.truncate(atOffset: capacity)
        func put(_ data: Data, at offset: UInt64) throws {
            try file.seek(toOffset: offset)
            try file.write(contentsOf: data)
        }
        func entry(_ table: inout Data, slot: Int, type: UInt8, start: UInt64, bytes: UInt64) {
            let offset = 446 + slot * 16
            table[offset + 4] = type
            Self.write(UInt32(start / 512), at: offset + 8, in: &table)
            Self.write(UInt32(bytes / 512), at: offset + 12, in: &table)
        }
        func seededRecord() -> Data {
            var data = Data(count: 512)
            data[510] = 0x55; data[511] = 0xaa
            return data
        }
        var primary = seededRecord()
        entry(&primary, slot: 0, type: 0x07, start: 2 << 20, bytes: filesystemBytes)
        entry(&primary, slot: 1, type: 0x0f, start: extended, bytes: end - extended)
        try put(primary, at: 0)
        for (index, offset) in logicalRecords.enumerated() {
            var record = seededRecord()
            entry(&record, slot: 0, type: index == 1 ? 0x0c : 0x07, start: 1 << 20, bytes: filesystemBytes)
            if index + 1 < logicalRecords.count {
                let next = logicalRecords[index + 1]
                entry(&record, slot: 1, type: 0x0f, start: next - extended, bytes: end - next)
            }
            try put(record, at: offset)
        }
        let starts = [UInt64(2 << 20)] + logicalRecords.map { $0 + (1 << 20) }
        for (index, start) in starts.enumerated() {
            let format: BlankDiskImageOptions.PartitionFormat = index == 2 ? .fat32 : .exFAT
            let patches = try DiskImageCopyLayout.blankPartition(format, at: start..<(start + filesystemBytes), label: "DATA\(index)",
                sectorSize: .bytes512, serial: UInt32(index + 1), volumeID: UUID(), timestamp: Date()) {}
            for patch in patches { try put(patch.bytes, at: patch.offset) }
            try put(Data([UInt8(index + 1)]), at: start + filesystemBytes - 117)
        }
        if container == .fixedVHD { try put(FixedVHDFooter.make(capacity: capacity), at: capacity) }
        try file.synchronize()
        let fs = LocalFileSystem(), history = root.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        func row(_ url: URL) async throws -> FileEntry {
            let rows = try await fs.boundedEntries(in: root, within: root).entries
            return try #require(rows.first { $0.url == url })
        }
        let guest = try await row(input)
        let selected: FileEntry
        if container == .fixedVHDX || container == .qcow2 {
            let observation = try await engine.observeSelection([root, input], preventingMaterialization: true)
            let wrapped = if container == .fixedVHDX {
                try await VHDXDiskImage.inspectFixedCopy(guest, excluding: []).prepareCopy(of: guest, named: "Wrapped.vhdx",
                    observing: observation, excluding: [], using: engine)
            } else {
                try await QCOW2Conversion.inspect(guest, excluding: []).prepareCopy(of: guest, named: "Wrapped.qcow2",
                    observing: observation, excluding: [], using: engine)
            }
            try #require(await engine.performReceivedFile(wrapped).result.disposition == .succeeded)
            selected = try await row(wrapped.destination)
        } else { selected = guest }
        let before = if container == .fixedVHDX {
            try await VHDXDiskImage.inspect(selected, excluding: []).inspectGuestLayout(selected, excluding: [])
        } else {
            try await RawDiskImageLayout.inspect(selected, excluding: [])
        }
        try #require(before.scheme == .masterBootRecord && before.logicalSectorBytes == 512
            && before.partitions.map(\.id) == [1, 5, 6, 7, 8] && !before.hasUnverifiedExtendedPartition)
        for part in before.partitions {
            #expect(part.exFATBootRecord?.rootMetadata != nil || part.fat32BootRecord?.allocation?.checkedMirror == true,
                "Fixture partition \(part.id) must fit the checked filesystem budget")
        }
        let offer = try #require(try await RawDiskImageLayout.inspectExtendedMBRConversion(selected, excluding: []))
        let expectedContainer: String? = switch container {
        case .raw: nil
        case .fixedVHD: "fixed VHD"
        case .fixedVHDX: "VHDX"
        case .qcow2: "QCOW2"
        }
        #expect(offer.partitionCount == 5 && offer.logicalPartitionCount == 4 && offer.sourceContainer == expectedContainer)
        let observation = try await engine.observeSelection([root, selected.url], preventingMaterialization: true)
        let plan = try await offer.prepareCopy(of: selected, named: "GUID Image.img", observing: observation, excluding: [], using: engine)
        let original = try Data(contentsOf: input, options: .mappedIfSafe)
        let originalDigest = try SHA256.hash(data: Data(contentsOf: selected.url, options: .mappedIfSafe))
        let result = await engine.performReceivedFile(plan)
        try #require(result.result.disposition == .succeeded)
        let copied = try Data(contentsOf: plan.destination, options: .mappedIfSafe)
        let tail = Int(DiskImageCopyLayout.standardGUIDFirstUsableByte)
        let preserved = tail..<Int(capacity)
        #expect(copied[preserved] == original[preserved])
        let checked = try await RawDiskImageLayout.inspect(row(plan.destination), excluding: [])
        #expect(checked.scheme == .guid && checked.diskGUID != nil && checked.partitions.map(\.id) == [1, 5, 6, 7, 8])
        #expect(checked.partitions.map(\.bytes.lowerBound) == starts && checked.partitions.allSatisfy { $0.kind == .basicData })
        let cold = RecoverableFileOperations(journalDirectory: history)
        #expect(await cold.undo(recordID: try #require(result.recordID)).result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
        #expect(try SHA256.hash(data: Data(contentsOf: selected.url, options: .mappedIfSafe)) == originalDigest)
        guard container == .raw || container == .fixedVHD else { return }

        let entryOffset = try #require(logicalRecords.first) + 446
        try put(Data([0x01]), at: entryOffset + 1) // A changed CHS byte still names the same LBA.
        try file.synchronize()
        let updated = try await row(input)
        let reread = try await engine.observeSelection([root, input], preventingMaterialization: true)
        await #expect(throws: FileOperationFailure.sourceChanged) {
            try await offer.prepareCopy(of: updated, named: "Unused.img", observing: reread, excluding: [], using: engine)
        }
        try put(Data([0x80]), at: entryOffset)
        try file.synchronize()
        await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
            try await RawDiskImageLayout.inspectExtendedMBRConversion(row(input), excluding: [])
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Unused.img").path))
    }

    enum DetachedVolumeContainer: CaseIterable, Sendable { case raw, fixedVHD, fixedVHDX, qcow2 }

    @Test(arguments: DetachedVolumeContainer.allCases)
    func convertsOnlyAPlainAppleDataMapIntoASeparateGUIDImage(_ container: DetachedVolumeContainer) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = root.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let fs = LocalFileSystem()
        func row(_ url: URL) async throws -> FileEntry {
            let entries = try await fs.boundedEntries(in: root, within: root).entries
            return try #require(entries.first { $0.url == url })
        }
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 160))
        let options = BlankDiskImageOptions(layout: .appleMapHFSX, size: size,
            volumeLabel: "Classic", trailingUnallocatedMiB: 64)
        let suffix = container == .fixedVHD ? "vhd" : "img"
        let blank = try await engine.prepareBlankDiskImage(options, named: "Initial.\(suffix)", in: root,
            observing: engine.observeSelection([root], preventingMaterialization: true), chosenCloudRoots: [])
        try #require(await engine.performReceivedFile(blank).result.disposition == .succeeded)
        let initial = try await row(blank.destination)
        let guest: FileEntry
        if container == .raw || container == .fixedVHD {
            let addition = try await RawDiskImageLayout.inspectPartitionAddition(initial, excluding: [])
            let space = try #require(addition.spaces.first(where: { addition.sizes(for: .hfsPlus, in: $0) != nil }))
            let expanded = try await addition.prepareCopy(of: initial, in: space, format: .hfsPlus, label: "Second",
                named: "Original.\(suffix)", observing: engine.observeSelection([root, initial.url], preventingMaterialization: true),
                excluding: [], using: engine)
            try #require(await engine.performReceivedFile(expanded).result.disposition == .succeeded)
            guest = try await row(expanded.destination)
        } else {
            // The existing wrapper writers require an explicit trailing free entry.
            guest = initial
        }
        let input: FileEntry
        if container == .fixedVHDX || container == .qcow2 {
            let observed = try await engine.observeSelection([root, guest.url], preventingMaterialization: true)
            let wrapped = if container == .fixedVHDX {
                try await VHDXDiskImage.inspectFixedCopy(guest, excluding: []).prepareCopy(of: guest, named: "Original.vhdx",
                    observing: observed, excluding: [], using: engine)
            } else {
                try await QCOW2Conversion.inspect(guest, excluding: []).prepareCopy(of: guest, named: "Original.qcow2",
                    observing: observed, excluding: [], using: engine)
            }
            try #require(await engine.performReceivedFile(wrapped).result.disposition == .succeeded)
            input = try await row(wrapped.destination)
        } else { input = guest }
        let original = try await RawDiskImageLayout.inspect(guest, excluding: [])
        let volumes = original.partitions.filter { $0.kind == .appleHFS }
        let checksum = try SHA256.hash(data: Data(contentsOf: input.url, options: .mappedIfSafe))
        let offer = try #require(try await RawDiskImageLayout.inspectAppleMapConversion(input, excluding: []))
        let names = container == .raw || container == .fixedVHD ? ["Classic", "Second"] : ["Classic"]
        let expectedContainer: String? = switch container {
        case .raw: nil
        case .fixedVHD: "fixed VHD"
        case .fixedVHDX: "VHDX"
        case .qcow2: "QCOW2"
        }
        #expect(offer.partitionCount == names.count && offer.sourceContainer == expectedContainer)
        let copy = try await offer.prepareCopy(of: input, named: "GUID Image.img",
            observing: engine.observeSelection([root, input.url], preventingMaterialization: true), excluding: [], using: engine)
        let result = await engine.performReceivedFile(copy)
        try #require(result.result.disposition == .succeeded)
        let checked = try await RawDiskImageLayout.inspect(row(copy.destination), excluding: [])
        #expect(checked.scheme == .guid && checked.imageFormat == .raw && checked.partitions.map(\.id) == volumes.map(\.id))
        #expect(checked.partitions.map(\.bytes) == volumes.map(\.bytes) && checked.partitions.map(\.hfsVolumeHeader) == volumes.map(\.hfsVolumeHeader))
        #expect(checked.partitions.map { $0.guidEntry?.name } == names)
        let old = try Data(contentsOf: guest.url, options: .mappedIfSafe)
        let output = try Data(contentsOf: copy.destination, options: .mappedIfSafe)
        let preserved = Int(DiskImageCopyLayout.standardGUIDFirstUsableByte)..<Int(original.byteCount)
        #expect(output[preserved] == old[preserved])
        let cold = RecoverableFileOperations(journalDirectory: history)
        #expect(await cold.undo(recordID: try #require(result.recordID)).result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: copy.destination.path))
        #expect(try SHA256.hash(data: Data(contentsOf: input.url, options: .mappedIfSafe)) == checksum)
        guard container == .raw else { return }

        let bootStatusByte = 2 * 512 + 91
        let editor = try FileHandle(forUpdating: input.url)
        defer { try? editor.close() }
        try editor.seek(toOffset: UInt64(bootStatusByte))
        try editor.write(contentsOf: Data([old[bootStatusByte] | 0x08]))
        try editor.synchronize()
        let active = try await row(input.url)
        await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
            try await RawDiskImageLayout.inspectAppleMapConversion(active, excluding: [])
        }
        let newSelection = try await engine.observeSelection([root, active.url], preventingMaterialization: true)
        await #expect(throws: FileOperationFailure.sourceChanged) {
            try await offer.prepareCopy(of: active, named: "Unapproved.img", observing: newSelection, excluding: [], using: engine)
        }
        try editor.seek(toOffset: UInt64(bootStatusByte))
        // Undo the generated boot flag and put foreign bytes in GPT's future front area.
        try editor.write(contentsOf: Data([0x37]))
        try editor.seek(toOffset: UInt64(30 * 512))
        try editor.write(contentsOf: Data([0x42]))
        try editor.synchronize()
        let foreign = try await row(input.url)
        await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
            try await RawDiskImageLayout.inspectAppleMapConversion(foreign, excluding: [])
        }
        try editor.seek(toOffset: UInt64(30 * 512))
        try editor.write(contentsOf: Data([0]))
        try editor.seek(toOffset: original.byteCount - 4_096)
        try editor.write(contentsOf: Data("EFI PART".utf8))
        try editor.synchronize()
        let mixed = try await row(input.url)
        await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
            try await RawDiskImageLayout.inspectAppleMapConversion(mixed, excluding: [])
        }
    }

    enum EFIAdditionSource: CaseIterable, Sendable { case raw, fixedVHD, fixedVHDX, qcow2, fourKiBRaw }

    @Test(arguments: EFIAdditionSource.allCases)
    func addsAnEmptyEFISystemPartitionOnlyToAZeroFilledGap(_ image: EFIAdditionSource) async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = directory.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let fourKiB = image == .fourKiBRaw
        let sectorSize: BlankDiskImageOptions.LogicalSectorSize = fourKiB ? .fourKiB : .bytes512
        // Leave an eligible gap after creating the ESP so the same offer can check for a second ESP.
        let trailingMiB = fourKiB ? 384 : 352
        let options = BlankDiskImageOptions(layout: fourKiB ? .guidExFAT : .guidFAT16,
            size: try #require(BlankDiskImageOptions.Size(rawValue: 96 + trailingMiB)),
            volumeLabel: "Data", trailingUnallocatedMiB: trailingMiB, logicalSectorSize: sectorSize)
        let suffix = image == .fixedVHD ? "vhd" : "img"
        let seed = try await engine.prepareBlankDiskImage(options, named: "Original.\(suffix)", in: directory,
            observing: engine.observeSelection([directory], preventingMaterialization: true), chosenCloudRoots: [])
        try #require(await engine.performReceivedFile(seed).result.disposition == .succeeded)
        let fs = LocalFileSystem()
        func row(_ url: URL) async throws -> FileEntry {
            let entries = try await fs.boundedEntries(in: directory, within: directory).entries
            return try #require(entries.first { $0.url == url })
        }
        let guest = try await row(seed.destination)
        let original = try await RawDiskImageLayout.inspect(guest, excluding: [])
        let source: URL
        if image == .fixedVHDX || image == .qcow2 {
            let selection = try await engine.observeSelection([directory, guest.url], preventingMaterialization: true)
            let wrapped: ReceivedFilePlan
            if image == .fixedVHDX {
                let converter = try await VHDXDiskImage.inspectFixedCopy(guest, excluding: [])
                wrapped = try await converter.prepareCopy(of: guest, named: "Original.vhdx", observing: selection,
                    excluding: [], using: engine)
            } else {
                let converter = try await QCOW2Conversion.inspect(guest, excluding: [])
                wrapped = try await converter.prepareCopy(of: guest, named: "Original.qcow2", observing: selection,
                    excluding: [], using: engine)
            }
            try #require(await engine.performReceivedFile(wrapped).result.disposition == .succeeded)
            source = wrapped.destination
        } else { source = guest.url }
        let selected = try await row(source)
        let offer = try await RawDiskImageLayout.inspectPartitionAddition(selected, excluding: [])
        let space = try #require(offer.spaces.first(where: offer.canAddEFISystemPartition(in:)))
        let observed = try await engine.observeSelection([directory, selected.url], preventingMaterialization: true)
        let result = try await offer.prepareEFISystemPartitionCopy(of: selected, in: space, named: "With EFI.\(suffix)",
            observing: observed, excluding: [], using: engine)
        let originalBytes = try Data(contentsOf: selected.url, options: .mappedIfSafe)
        let originalDigest = SHA256.hash(data: originalBytes)
        let published = await engine.performReceivedFile(result)
        try #require(published.result.disposition == .succeeded)
        let resultRow = try await row(result.destination)
        let formatted = try await RawDiskImageLayout.inspect(resultRow, excluding: [])
        let system = try #require(formatted.partitions.first(where: { $0.kind == .efi }))
        #expect(formatted.diskGUID == original.diskGUID && formatted.partitions.filter { $0.id != system.id } == original.partitions)
        #expect(formatted.logicalSectorBytes == sectorSize.rawValue)
        #expect(system.guidEntry?.type == UUID(uuidString: "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"))
        #expect(system.guidEntry?.name == "EFI")
        let efiMiB = image == .fourKiBRaw ? 300 : 260
        #expect(offer.efiSystemPartitionMiB == efiMiB)
        #expect(system.bytes == space.startByte..<(space.startByte + (UInt64(efiMiB) << 20)))
        if image == .fixedVHD {
            #expect(try Data(contentsOf: result.destination, options: .mappedIfSafe).suffix(512) == originalBytes.suffix(512))
        }
        let sectorBytes = sectorSize.rawValue
        let free = try Self.checkImagesFAT32Headers(at: result.destination, sector: space.startByte / UInt64(sectorBytes),
            label: "EFI", efi: true, sectorBytes: sectorBytes)
        #expect(system.fat32BootRecord?.allocation?.freeBytes == free)
        if image == .fourKiBRaw {
            let output = try Data(contentsOf: result.destination, options: .mappedIfSafe)
            try #require(output.count == originalBytes.count)
            #expect(system.fat32BootRecord?.clusterBytes == 4_096 && free == (76_618 - 2) * 4_096)
            let entryOffset = (system.id - 1) * 128
            let backupHeader = output.count - sectorBytes, backupTable = backupHeader - 16_384
            let changed = [
                (sectorBytes + 16)..<(sectorBytes + 20), (sectorBytes + 88)..<(sectorBytes + 92),
                (2 * sectorBytes + entryOffset)..<(2 * sectorBytes + entryOffset + 128),
                Int(system.bytes.lowerBound)..<Int(system.bytes.upperBound),
                (backupTable + entryOffset)..<(backupTable + entryOffset + 128),
                (backupHeader + 16)..<(backupHeader + 20), (backupHeader + 88)..<(backupHeader + 92)
            ]
            var cursor = 0
            for range in changed {
                #expect(output[cursor..<range.lowerBound] == originalBytes[cursor..<range.lowerBound])
                cursor = range.upperBound
            }
            #expect(output[cursor...] == originalBytes[cursor...])
        }
        let edited = try await RawDiskImageLayout.inspectPartitionAddition(resultRow, excluding: [])
        #expect(!edited.spaces.contains(where: edited.canAddEFISystemPartition(in:)))
        let cold = RecoverableFileOperations(journalDirectory: history)
        #expect(await cold.undo(recordID: try #require(published.recordID)).result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: result.destination.path))
        #expect(try SHA256.hash(data: Data(contentsOf: selected.url, options: .mappedIfSafe)) == originalDigest)

        guard image == .raw || image == .fourKiBRaw else { return }
        let changed = try FileHandle(forUpdating: selected.url)
        try changed.seek(toOffset: system.bytes.upperBound - 31)
        try changed.write(contentsOf: Data([0xA5]))
        try changed.close()
        let fresh = try await row(selected.url)
        let newSelection = try await engine.observeSelection([directory, fresh.url], preventingMaterialization: true)
        await #expect(throws: FileOperationFailure.sourceChanged) {
            try await offer.prepareEFISystemPartitionCopy(of: fresh, in: space, named: "Refused.img",
                observing: newSelection, excluding: [], using: engine)
        }
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("Refused.img").path))

        if image == .fourKiBRaw {
            let mixed = try FileHandle(forUpdating: selected.url)
            try mixed.seek(toOffset: 512)
            try mixed.write(contentsOf: Data("EFI PART".utf8))
            try mixed.close()
            let ambiguous = try await row(selected.url)
            await #expect(throws: RawDiskImageLayout.Failure.invalidLayout) {
                try await RawDiskImageLayout.inspectPartitionAddition(ambiguous, excluding: [])
            }
        }
    }

    @Test(arguments: PartitionGapImage.allCases)
    func addsPartitionInSelectedGUIDGapWithoutTouchingOtherRanges(_ image: PartitionGapImage) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = root.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let directory = try await engine.observeSelection([root], preventingMaterialization: true)
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 224))
        let input = try await engine.prepareBlankDiskImage(.init(layout: .guid, size: size), named: "With Gaps.img",
            in: root, observing: directory, chosenCloudRoots: [])
        let created = await engine.performReceivedFile(input)
        try #require(created.result.disposition == .succeeded)
        let raw = input.destination
        let diskBytes = UInt64(size.rawValue) << 20
        let existing = (UInt64(80) << 20)..<(UInt64(144) << 20)
        let poisonByte = UInt64(150) << 20
        do {
            // Add a generated basic-data partition between the two gaps.
            // Seal both table copies independently of the addition worker.
            func crc(_ bytes: Data) -> UInt32 {
                bytes.withUnsafeBytes {
                    UInt32(truncatingIfNeeded: zlib.crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count)))
                }
            }
            var table = Data(count: 16_384)
            table.replaceSubrange(0..<16, with: [0xa2, 0xa0, 0xd0, 0xeb, 0xe5, 0xb9, 0x33, 0x44, 0x87, 0xc0, 0x68, 0xb6, 0xb7, 0x26, 0x99, 0xc7])
            table[16] = 0x52
            Self.write(existing.lowerBound / 512, at: 32, in: &table)
            Self.write(existing.upperBound / 512 - 1, at: 40, in: &table)
            let tableCRC = crc(table)
            let file = try FileHandle(forUpdating: raw)
            defer { try? file.close() }
            let copies: [(UInt64, UInt64)] = [(512, 1_024), (diskBytes - 512, diskBytes - 16_896)]
            for (headerOffset, tableOffset) in copies {
                try file.seek(toOffset: headerOffset)
                var header = try #require(try file.read(upToCount: 512))
                try #require(header.count == 512)
                Self.write(UInt32(0), at: 16, in: &header)
                Self.write(tableCRC, at: 88, in: &header)
                Self.write(crc(Data(header.prefix(92))), at: 16, in: &header)
                try file.seek(toOffset: headerOffset)
                try file.write(contentsOf: header)
                try file.seek(toOffset: tableOffset)
                try file.write(contentsOf: table)
            }
            try file.seek(toOffset: existing.lowerBound + 8_192)
            try file.write(contentsOf: Data([0xC9]))
            try file.seek(toOffset: poisonByte)
            try file.write(contentsOf: Data([0x6D]))
            try file.synchronize()
        }
        let original = try Data(contentsOf: raw, options: .mappedIfSafe)
        let initial = try await LocalFileSystem().boundedEntries(in: root, within: root).entries
        let guest = try #require(initial.first { $0.url == raw })
        let source: URL
        if image == .fixedVHDX {
            let wrap = try await VHDXDiskImage.inspectFixedCopy(guest, excluding: [])
            let output = try await wrap.prepareCopy(of: guest, named: "With Gaps.vhdx",
                observing: engine.observeSelection([root, raw], preventingMaterialization: true), excluding: [], using: engine)
            try #require(await engine.performReceivedFile(output).result.disposition == .succeeded)
            source = output.destination
        } else if image == .qcow2 {
            let wrap = try await QCOW2Conversion.inspect(guest, excluding: [])
            let output = try await wrap.prepareCopy(of: guest, named: "With Gaps.qcow2",
                observing: engine.observeSelection([root, raw], preventingMaterialization: true), excluding: [], using: engine)
            try #require(await engine.performReceivedFile(output).result.disposition == .succeeded)
            source = output.destination
        } else { source = raw }
        let digest = try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe))
        let rows = try await LocalFileSystem().boundedEntries(in: root, within: root).entries
        let row = try #require(rows.first { $0.url == source })
        let before = try await RawDiskImageLayout.inspect(guest, excluding: [])
        let selection = try await engine.observeSelection([root, source], preventingMaterialization: true)
        let offer = try await RawDiskImageLayout.inspectPartitionAddition(row, excluding: [])
        let expectedFormat: String? = if image == .fixedVHDX { "VHDX" } else if image == .qcow2 { "QCOW2" } else { nil }
        #expect(offer.rawSourceFormat == expectedFormat)
        try #require(offer.spaces.count == 2)
        let first = offer.spaces[0], last = offer.spaces[1]
        #expect(first.startByte == 1 << 20 && first.maximumSizeMiB == 79)
        #expect(last.startByte == existing.upperBound && last.maximumSizeMiB == 79)
        let output = root.appendingPathComponent("Selected Gap.img")
        let prepare = { (space: RawDiskImageLayout.PartitionAddition.Space) in
            try await offer.prepareCopy(of: row, in: space, format: .ext4, label: "Added", sizeMiB: 64,
                named: output.lastPathComponent, observing: selection, excluding: [], using: engine)
        }
        await #expect(throws: FileOperationFailure.invalidRequest) {
            try await offer.prepareCopy(of: row, in: first, format: .ext4, label: "Added", sizeMiB: first.maximumSizeMiB + 1,
                named: output.lastPathComponent, observing: selection, excluding: [], using: engine)
        }
        await #expect(throws: FileOperationFailure.sourceChanged) { try await prepare(last) }
        #expect(!FileManager.default.fileExists(atPath: output.path))
        let plan = try await prepare(first)
        let result = await engine.performReceivedFile(plan)
        try #require(result.result.disposition == .succeeded)
        let updated = try await LocalFileSystem().boundedEntries(in: root, within: root).entries
        let addedRow = try #require(updated.first { $0.url == output })
        let after = try await RawDiskImageLayout.inspect(addedRow, excluding: [])
        let added = try #require(after.partitions.first)
        #expect(after.diskGUID == before.diskGUID && after.byteCount == before.byteCount)
        #expect(Array(after.partitions.dropFirst()) == before.partitions)
        #expect(added.bytes == first.startByte..<(first.startByte + (64 << 20)))
        #expect(added.ext4Superblock?.volumeLabel == "Added")
        let storage = try Data(contentsOf: output, options: .mappedIfSafe)
        let unchanged = Int(added.bytes.upperBound)..<Int(diskBytes - 16_896)
        #expect(storage[unchanged] == original[unchanged])
        #expect(storage[Int(poisonByte)] == 0x6D)
        #expect(try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == digest)
        let cold = RecoverableFileOperations(journalDirectory: history)
        let undone = await cold.undo(recordID: try #require(result.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path))
    }

    @Test(arguments: [false, true])
    func createsAPartitionedHFSImageWithAppleMapAndExactFreeSpace(caseSensitive: Bool) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = root.appendingPathComponent("History")
        let engine = RecoverableFileOperations(journalDirectory: history)
        let selection = try await engine.observeSelection([root], preventingMaterialization: true)
        let free = caseSensitive ? 8 : 0
        let capacity = try #require(BlankDiskImageOptions.Size(rawValue: 64 + free))
        let total = UInt64(capacity.rawValue) << 20
        let options = BlankDiskImageOptions(layout: caseSensitive ? .appleMapHFSX : .appleMapHFSPlus,
            size: capacity, volumeLabel: "Classic Disk", trailingUnallocatedMiB: free)
        let plan = try await engine.prepareBlankDiskImage(options, named: "Classic.img", in: root, observing: selection, chosenCloudRoots: [])
        let result = await engine.performReceivedFile(plan)
        #expect(result.result.disposition == .succeeded)
        let listing = try await LocalFileSystem().boundedEntries(in: root, within: root).entries
        let row = try #require(listing.first { $0.url == plan.destination })
        let report = try await RawDiskImageLayout.inspect(row, excluding: [])
        #expect(report.scheme == .applePartitionMap && report.logicalSectorBytes == 512 && report.byteCount == total)
        let map = try #require(report.partitions.first), hfs = try #require(report.partitions.dropFirst().first)
        #expect(map.kind == .partitionMap && map.bytes == 512..<(64 * 512))
        #expect(hfs.kind == .appleHFS && hfs.bytes == (64 * 512)..<(64 << 20))
        #expect(hfs.hfsVolumeHeader?.format == (caseSensitive ? .hfsX : .hfsPlus)
            && hfs.hfsVolumeHeader?.catalogComparison == (caseSensitive ? .caseSensitive : nil))
        if free > 0 {
            let unallocated = try #require(report.partitions.last)
            #expect(unallocated.kind == .freeSpace && unallocated.bytes == hfs.bytes.upperBound..<total)
        } else {
            #expect(report.partitions.count == 2)
        }
        let descriptor = try FileHandle(forReadingFrom: plan.destination)
        defer { try? descriptor.close() }
        let mapBytes = try #require(try descriptor.read(upToCount: 4 * 512))
        try #require(mapBytes.count == 4 * 512)
        let name = fromZeroTerminatedBytes(mapBytes[2 * 512 + 16..<2 * 512 + 48])
        let type = fromZeroTerminatedBytes(mapBytes[2 * 512 + 48..<2 * 512 + 80])
        #expect(name == "Classic Disk" && type == (caseSensitive ? "Apple_HFSX" : "Apple_HFS"))
        #expect(mapBytes[8..<512].allSatisfy { $0 == 0 } && mapBytes[2 * 512 + 92..<3 * 512].allSatisfy { $0 == 0 })
        try descriptor.close()
        let cold = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(result.recordID))
        #expect(cold.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
    }

    enum StandaloneFormatCase: CaseIterable, Sendable {
        case toAPFS, toHFSX, changedSource, occupied, partitioned, ntfsToAPFS, dirtyNTFS
        case fixedVHD, fixedVHDX, qcow2, changedVHDFooter, fixedVHDXPartitioned, fixedVHDToVHD, fixedVHDToVHDWithAPFS
        case fixedVHDXToVHDX, qcow2ToQCOW2
        case readOnlyDMG, readOnlyDMGPartitioned, damagedReadOnlyDMG
    }

    @Test(arguments: DetachedVolumeContainer.allCases)
    func initializesOnlyACompletelyZeroFilledDiskImage(_ container: DetachedVolumeContainer) async throws {
        let folder = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let history = folder.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        typealias Container = RawDiskImageLayout.StandaloneVolumeFormatting.Container
        let format: Container? = switch container {
        case .raw: nil
        case .fixedVHD: .vhd
        case .fixedVHDX: .vhdx
        case .qcow2: .qcow2
        }
        let input = folder.appendingPathComponent("Blank." + (format?.rawValue ?? "raw"))
        let capacity: UInt64 = 64 << 20
        try Data().write(to: input, options: .withoutOverwriting)
        let writer = try FileHandle(forUpdating: input)
        let guestOffset: UInt64
        switch format {
        case nil:
            guestOffset = 0
            try writer.truncate(atOffset: capacity)
        case .vhd:
            guestOffset = 0
            try writer.seek(toOffset: capacity)
            try writer.write(contentsOf: FixedVHDFooter.make(capacity: capacity))
        case .vhdx, .qcow2:
            let layout: DiskImageCopyLayout
            if format == .vhdx {
                layout = VHDXDiskImage.FixedHeader(capacity: capacity, sectorBytes: 4_096).layout
            } else {
                let author = try #require(QCOW2Conversion.AuthoredLayout(capacity: capacity))
                layout = author.copying(with: author.metadata)
            }
            guestOffset = layout.outputOffset
            try writer.truncate(atOffset: layout.outputByteCount)
            for patch in layout.replacements {
                try writer.seek(toOffset: patch.offset)
                try writer.write(contentsOf: patch.bytes)
            }
        }
        try writer.close()
        let original = try SHA256.hash(data: Data(contentsOf: input, options: .mappedIfSafe))

        let source = try await listedGeneratedImage(input, in: folder)
        let offered = try await RawDiskImageLayout.inspectStandaloneVolumeFormatting(source, excluding: [])
        #expect(offered.isZeroFilled && offered.sourceFormat == nil && offered.byteCount == capacity
            && offered.alternativeContainer == format)
        let selection = try await engine.observeSelection([folder, input], preventingMaterialization: true)
        let plan = try await offered.prepareCopy(of: source, format: .apfs, label: "New Volume", outputContainer: format,
            named: "Formatted Volume." + (format?.rawValue ?? "img"), observing: selection, excluding: [], using: engine)
        let result = await engine.performReceivedFile(plan)
        try #require(result.result.disposition == .succeeded)
        let listedOutput = try await listedGeneratedImage(plan.destination, in: folder)
        let output: RawDiskImageLayout
        if format == .vhdx {
            let info = try await VHDXDiskImage.inspect(listedOutput, excluding: [])
            #expect(info.logicalSectorBytes == 4_096 && info.allocation == .fixed)
            output = try await info.inspectGuestLayout(listedOutput, excluding: [])
        } else { output = try await RawDiskImageLayout.inspect(listedOutput, excluding: []) }
        #expect(output.byteCount == capacity && output.scheme == .volumeOnly
            && output.partitions.first?.apfsHeader?.volumes?.first?.name == "New Volume")
        let cold = RecoverableFileOperations(journalDirectory: history)
        #expect(await cold.undo(recordID: try #require(result.recordID)).result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
        #expect(try SHA256.hash(data: Data(contentsOf: input, options: .mappedIfSafe)) == original)

        let changed = try FileHandle(forUpdating: input)
        try changed.seek(toOffset: guestOffset + capacity - 23)
        try changed.write(contentsOf: Data([1]))
        try changed.close()
        let nonzero = try await listedGeneratedImage(input, in: folder)
        await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
            try await RawDiskImageLayout.inspectStandaloneVolumeFormatting(nonzero, excluding: [])
        }
        let updated = try await engine.observeSelection([folder, input], preventingMaterialization: true)
        await #expect(throws: FileOperationFailure.sourceChanged) {
            try await offered.prepareCopy(of: nonzero, format: .apfs, label: "New Volume",
                named: "Formatted Volume.img", observing: updated, excluding: [], using: engine)
        }
        #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
    }

    private func listedGeneratedImage(_ url: URL, in folder: URL) async throws -> FileEntry {
        let listing = try await LocalFileSystem().boundedEntries(in: folder, within: folder)
        return try #require(listing.entries.first { $0.url == url })
    }

    @Test(arguments: ["apfs", "hfs", "changed-packed-source", "partitioned"])
    func formatsCheckedCompressedDMGAsNewStandaloneVolume(_ scenario: String) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let history = root.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 64))
        let fixture = try await engine.prepareBlankDiskImage(.init(
            layout: scenario == "partitioned" ? .guidExFAT : .volumeExFAT, size: size, volumeLabel: "Original"),
            named: "Unpacked.img", in: folder, observing: engine.observeSelection([folder], preventingMaterialization: true),
            chosenCloudRoots: [])
        try #require(await engine.performReceivedFile(fixture).result.disposition == .succeeded)
        var raw = try Data(contentsOf: fixture.destination)
        let canaryOffset = 29 << 20
        let canary = Data("Only in the source volume".utf8)
        raw.replaceSubrange(canaryOffset..<(canaryOffset + canary.count), with: canary)
        let prefixBytes = 16 << 10, codec: UInt32 = 0x8000_0005
        let prefix = try Self.encode(Data(raw.prefix(prefixBytes)), codec: codec)
        let packed = try Self.udif(raw, firstRun: (codec, prefix), firstRunBytes: prefixBytes, checksummed: true, tables: .split)
        let input = folder.appendingPathComponent("Original.dmg")
        try packed.write(to: input, options: .withoutOverwriting)
        let row = try await listedGeneratedImage(input, in: folder)
        if scenario == "partitioned" {
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
                try await RawDiskImageLayout.inspectStandaloneVolumeFormatting(row, excluding: [])
            }
            return
        }
        let offer = try await RawDiskImageLayout.inspectStandaloneVolumeFormatting(row, excluding: [])
        #expect(offer.sourceFormat == .exFAT && offer.sourceContainer == "compressed read-only DMG")
        #expect(offer.byteCount == UInt64(raw.count) && offer.alternativeContainer == nil && !offer.isZeroFilled)
        let expectedInput: Data
        if scenario == "changed-packed-source" {
            let changedOffset = prefix.count + canaryOffset - prefixBytes
            let writer = try FileHandle(forUpdating: input)
            try writer.seek(toOffset: UInt64(changedOffset))
            try writer.write(contentsOf: Data([0x91]))
            try writer.close()
            let changed = try await listedGeneratedImage(input, in: folder)
            await #expect(throws: RawDiskImageLayout.Failure.invalidLayout) {
                try await RawDiskImageLayout.inspectStandaloneVolumeFormatting(changed, excluding: [])
            }
            expectedInput = try Data(contentsOf: input, options: .mappedIfSafe)
        } else {
            expectedInput = packed
        }
        let observed = try await engine.observeSelection([folder, input], preventingMaterialization: true)
        let current = try await listedGeneratedImage(input, in: folder)
        let format: BlankDiskImageOptions.PartitionFormat = scenario == "hfs" ? .hfsX : .apfsCaseSensitive
        let plan = try await offer.prepareCopy(of: current, format: format, label: "New Volume", named: "Formatted.img",
            observing: observed, excluding: [], using: engine)
        let result = await engine.performReceivedFile(plan)
        if scenario == "changed-packed-source" {
            #expect(result.result.disposition == .failed)
            #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
        } else {
            try #require(result.result.disposition == .succeeded)
            let output = try Data(contentsOf: plan.destination, options: .mappedIfSafe)
            let checked = try Self.readImage(output)
            try #require(checked.scheme == .volumeOnly && checked.imageFormat == .raw && checked.partitions.count == 1)
            let volume = try #require(checked.partitions.first)
            #expect(output.count == raw.count && output[canaryOffset..<(canaryOffset + canary.count)].allSatisfy { $0 == 0 })
            if format.isAPFS {
                let created = try #require(volume.apfsHeader?.volumes?.first)
                #expect(created.name == "New Volume" && created.caseSensitive == true)
            } else {
                #expect(volume.hfsVolumeHeader?.checkedCatalog?.volumeLabel == "New Volume")
                #expect(volume.hfsVolumeHeader?.checkedCatalog?.fileCount == 0)
            }
            let cold = RecoverableFileOperations(journalDirectory: history)
            #expect(await cold.undo(recordID: try #require(result.recordID)).result.disposition == .succeeded)
            #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
        }
        #expect(try Data(contentsOf: input, options: .mappedIfSafe) == expectedInput)
    }

    @Test(arguments: StandaloneFormatCase.allCases)
    func reformatsOneStandaloneVolumeIntoASeparateEmptyImage(_ mode: StandaloneFormatCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let history = root.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let container: RawDiskImageLayout.StandaloneVolumeFormatting.Container? = switch mode {
        case .fixedVHDToVHD, .fixedVHDToVHDWithAPFS: .vhd
        case .fixedVHDXToVHDX: .vhdx
        case .qcow2ToQCOW2: .qcow2
        default: nil
        }
        let keepsFixedVHD = container == .vhd
        let original = folder.appendingPathComponent("Original.img")
        let output = folder.appendingPathComponent("Reformatted." + (container?.rawValue ?? "img"))
        let ntfs = mode == .ntfsToAPFS || mode == .dirtyNTFS
        let sourceBytes: UInt64 = 96 << 20
        if ntfs {
            let boot = Self.ntfsBoot(sector: 512, volumeSectors: Int(sourceBytes / 512))
            let table = Self.ntfsFileRecord(0, name: "$MFT", streamCluster: 2)
            let details = Self.ntfsFileRecord(3, name: "$Volume", label: "Original", dirty: mode == .dirtyNTFS)
            try boot.write(to: original, options: .withoutOverwriting)
            let writer = try FileHandle(forUpdating: original)
            defer { try? writer.close() }
            for (offset, data) in [(8_192, table), (11_264, details), (15_360, details), (sourceBytes - 512, boot)] {
                try writer.seek(toOffset: offset)
                try writer.write(contentsOf: data)
            }
            try writer.synchronize()
        } else {
            let size = try #require(BlankDiskImageOptions.Size(rawValue: 96))
            let partitioned = mode == .partitioned || mode == .fixedVHDXPartitioned || mode == .readOnlyDMGPartitioned
            let options = BlankDiskImageOptions(layout: partitioned ? .guidExFAT : .volumeExFAT,
                size: size, volumeLabel: "Original", logicalSectorSize: mode == .fixedVHDXToVHDX ? .fourKiB : .bytes512)
            let originalPlan = try await engine.prepareBlankDiskImage(options, named: original.lastPathComponent, in: folder,
                observing: engine.observeSelection([folder], preventingMaterialization: true), chosenCloudRoots: [])
            #expect(await engine.performReceivedFile(originalPlan).result.disposition == .succeeded)
        }
        let priorData = Data("Generated bytes in the old image".utf8)
        let offset = 31 << 20
        func markSource(_ bytes: Data) throws {
            let writer = try FileHandle(forUpdating: original)
            defer { try? writer.close() }
            try writer.seek(toOffset: UInt64(offset))
            try writer.write(contentsOf: bytes)
            try writer.synchronize()
        }
        try markSource(priorData)
        let fileSystem = LocalFileSystem()
        func row(_ url: URL) async throws -> FileEntry {
            try #require(try await fileSystem.boundedEntries(in: folder, within: folder).entries.first { $0.url == url })
        }
        let raw = try await row(original)
        let input: URL
        let wrapper: String?
        switch mode {
        case .fixedVHD, .changedVHDFooter, .fixedVHDToVHD, .fixedVHDToVHDWithAPFS:
            input = folder.appendingPathComponent("Original.vhd")
            try FileManager.default.copyItem(at: original, to: input)
            let writer = try FileHandle(forUpdating: input)
            defer { try? writer.close() }
            try writer.seek(toOffset: sourceBytes)
            try writer.write(contentsOf: FixedVHDFooter.make(capacity: sourceBytes))
            try writer.synchronize()
            wrapper = "VHD"
        case .fixedVHDX, .fixedVHDXPartitioned, .qcow2, .fixedVHDXToVHDX, .qcow2ToQCOW2:
            let selected = try await engine.observeSelection([folder, original], preventingMaterialization: true)
            let plan: ReceivedFilePlan
            if mode == .qcow2 || mode == .qcow2ToQCOW2 {
                let conversion = try await QCOW2Conversion.inspect(raw, excluding: [])
                plan = try await conversion.prepareCopy(of: raw, named: "Original.qcow2", observing: selected, excluding: [], using: engine)
                wrapper = "QCOW2"
            } else {
                let conversion = try await VHDXDiskImage.inspectFixedCopy(raw, excluding: [])
                plan = try await conversion.prepareCopy(of: raw, named: "Original.vhdx", observing: selected, excluding: [], using: engine)
                wrapper = "VHDX"
            }
            try #require(await engine.performReceivedFile(plan).result.disposition == .succeeded)
            input = plan.destination
        case .readOnlyDMG, .readOnlyDMGPartitioned, .damagedReadOnlyDMG:
            let conversion = try await RawDiskImageLayout.inspectReadOnlyDMGConversion(raw, excluding: [])
            let selected = try await engine.observeSelection([folder, original], preventingMaterialization: true)
            let plan = try await conversion.prepareCopy(of: raw, named: "Original.dmg", observing: selected, excluding: [], using: engine)
            try #require(await engine.performReceivedFile(plan).result.disposition == .succeeded)
            input = plan.destination
            wrapper = "read-only DMG"
        default: input = original; wrapper = nil
        }
        let source = input == original ? raw : try await row(input)
        if mode == .partitioned || mode == .dirtyNTFS || mode == .fixedVHDXPartitioned || mode == .readOnlyDMGPartitioned {
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
                try await RawDiskImageLayout.inspectStandaloneVolumeFormatting(source, excluding: [])
            }
            #expect(!FileManager.default.fileExists(atPath: output.path))
            return
        }
        let offered = try await RawDiskImageLayout.inspectStandaloneVolumeFormatting(source, excluding: [])
        #expect(offered.sourceFormat == (ntfs ? nil : .exFAT) && offered.byteCount == sourceBytes)
        #expect(offered.sourceName == (ntfs ? "NTFS" : "exFAT") && offered.sourceContainer == wrapper)
        if mode == .damagedReadOnlyDMG {
            let writer = try FileHandle(forUpdating: input)
            try writer.seek(toOffset: UInt64(offset))
            try writer.write(contentsOf: Data([0xFF]))
            try writer.close()
            let changed = try await row(input)
            await #expect(throws: RawDiskImageLayout.Failure.invalidLayout) {
                try await RawDiskImageLayout.inspectStandaloneVolumeFormatting(changed, excluding: [])
            }
            let reobserved = try await engine.observeSelection([folder, input], preventingMaterialization: true)
            await #expect(throws: FileOperationFailure.sourceChanged) {
                try await offered.prepareCopy(of: changed, format: .apfs, label: "New Volume", named: output.lastPathComponent,
                    observing: reobserved, excluding: [], using: engine)
            }
            #expect(!FileManager.default.fileExists(atPath: output.path))
            return
        }
        let formatsAsAPFS = [Self.StandaloneFormatCase.toAPFS, .ntfsToAPFS, .fixedVHDX, .fixedVHDToVHDWithAPFS,
                             .fixedVHDXToVHDX, .readOnlyDMG].contains(mode)
        let optionsForOutput: BlankDiskImageOptions.PartitionFormat = formatsAsAPFS ? .apfsCaseSensitive : .hfsX
        #expect(offered.formats.contains(optionsForOutput))
        let observed = try await engine.observeSelection([folder, input], preventingMaterialization: true)
        if mode == .toAPFS || mode == .readOnlyDMG {
            #expect(offered.alternativeContainer == nil)
            await #expect(throws: FileOperationFailure.invalidRequest) {
                try await offered.prepareCopy(of: source, format: .apfs, label: "New Volume", outputContainer: .vhd,
                    named: "Unreviewed.vhd", observing: observed, excluding: [], using: engine)
            }
        }
        if let container { #expect(offered.alternativeContainer == container) }
        if mode == .qcow2ToQCOW2 {
            await #expect(throws: FileOperationFailure.invalidRequest) {
                try await offered.prepareCopy(of: source, format: .hfsX, label: "New Volume", outputContainer: .vhdx,
                    named: "Unreviewed.vhdx", observing: observed, excluding: [], using: engine)
            }
        }
        if mode == .fixedVHDX {
            for (format, allocation) in [
                (BlankDiskImageOptions.PartitionFormat.apfs, BlankDiskImageOptions.APFSAllocation(reserveMiB: 20, quotaMiB: 19)),
                (.apfs, .init(reserveMiB: 16, quotaMiB: 97)),
                (.hfsX, .init(reserveMiB: 16, quotaMiB: 48))
            ] {
                await #expect(throws: FileOperationFailure.invalidRequest) {
                    try await offered.prepareCopy(of: source, format: format, label: "Invalid", apfsAllocation: allocation,
                        named: output.lastPathComponent, observing: observed, excluding: [], using: engine)
                }
            }
        }
        let controlsAllocation = mode == .fixedVHDX || mode == .fixedVHDXToVHDX
        let allocation = controlsAllocation ? BlankDiskImageOptions.APFSAllocation(reserveMiB: 16, quotaMiB: 48) : .init()
        let plan = try await offered.prepareCopy(of: source, format: optionsForOutput, label: "New Volume",
            apfsAllocation: allocation, outputContainer: container, named: output.lastPathComponent,
            observing: observed, excluding: [], using: engine)
        if mode == .changedSource { try markSource(Data("Changed".utf8)) }
        if mode == .changedVHDFooter {
            let writer = try FileHandle(forUpdating: input)
            defer { try? writer.close() }
            try writer.seek(toOffset: sourceBytes)
            try writer.write(contentsOf: FixedVHDFooter.make(capacity: sourceBytes))
            try writer.synchronize()
        }
        if mode == .occupied { try priorData.write(to: output, options: .withoutOverwriting) }
        let digest = try SHA256.hash(data: Data(contentsOf: input, options: .mappedIfSafe))
        let result = await engine.performReceivedFile(plan)
        if mode == .changedSource || mode == .occupied || mode == .changedVHDFooter {
            #expect(result.result.disposition == .failed)
            if mode == .occupied { #expect(try Data(contentsOf: output) == priorData) }
            else { #expect(!FileManager.default.fileExists(atPath: output.path)) }
        } else {
            #expect(result.result.disposition == .succeeded)
            let bytes = try Data(contentsOf: output, options: .mappedIfSafe)
            func read(_ start: UInt64, _ count: Int) throws -> Data {
                guard let start = Int(exactly: start), count <= bytes.count, start <= bytes.count - count else {
                    throw FileOperationFailure.sourceChanged
                }
                return bytes.subdata(in: start..<(start + count))
            }
            let layout: RawDiskImageLayout
            let guestCanary: Data
            switch container {
            case .vhdx:
                let image = try VHDXDiskImage.rawCopy(byteCount: UInt64(bytes.count), reading: read)
                let originalHeader = try await VHDXDiskImage.inspect(source, excluding: [])
                #expect(image.metadata.allocation == .fixed && image.metadata.logicalSectorBytes == 4_096
                    && image.metadata.diskID != originalHeader.diskID && image.metadata.capacity == sourceBytes)
                layout = try RawDiskImageLayout.readImage(byteCount: sourceBytes) {
                    try image.layout.readProjection(at: $0, count: $1, readingSource: read)
                }
                guestCanary = try image.layout.readProjection(at: UInt64(offset), count: priorData.count, readingSource: read)
            case .qcow2:
                let image = try QCOW2DiskImage(fileBytes: UInt64(bytes.count), check: {}, read: read)
                #expect(image.capacity == sourceBytes)
                layout = try RawDiskImageLayout.readImage(byteCount: sourceBytes) {
                    try image.readGuest(at: $0, count: $1, from: read)
                }
                guestCanary = try image.readGuest(at: UInt64(offset), count: priorData.count, from: read)
            default:
                layout = try Self.readImage(bytes, checkingFixedVHD: keepsFixedVHD)
                guestCanary = try read(UInt64(offset), priorData.count)
                #expect(bytes.count == Int(sourceBytes) + (keepsFixedVHD ? FixedVHDFooter.size : 0))
            }
            let part = try #require(layout.partitions.first)
            let footerSize = keepsFixedVHD ? FixedVHDFooter.size : 0
            #expect(layout.scheme == .volumeOnly && layout.imageFormat == (keepsFixedVHD ? .fixedVHD : .raw)
                && layout.byteCount == sourceBytes && layout.partitions.count == 1)
            if keepsFixedVHD {
                let old = try Data(contentsOf: input, options: .mappedIfSafe)
                let first = try FixedVHDFooter(checking: old.suffix(footerSize), fileBytes: UInt64(old.count))
                let created = try FixedVHDFooter(checking: bytes.suffix(footerSize), fileBytes: UInt64(bytes.count))
                #expect(created.capacity == first.capacity && created.identity != first.identity)
            }
            #expect(guestCanary != priorData)
            if formatsAsAPFS {
                let volumes = try #require(part.apfsHeader?.volumes)
                #expect(volumes.count == 1 && volumes.first?.name == "New Volume" && volumes.first?.caseSensitive == true
                    && volumes.first?.reportedFiles == 0)
                if controlsAllocation {
                    #expect(volumes.first?.space?.reserveBytes == 16 << 20 && volumes.first?.space?.quotaBytes == 48 << 20)
                }
            } else {
                #expect(part.hfsVolumeHeader?.format == .hfsX && part.hfsVolumeHeader?.checkedCatalog?.volumeLabel == "New Volume"
                    && part.hfsVolumeHeader?.checkedCatalog?.fileCount == 0)
            }
            let undo = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(result.recordID))
            #expect(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path))
        }
        #expect(try SHA256.hash(data: Data(contentsOf: input, options: .mappedIfSafe)) == digest)
    }

    enum AppleMapFormatCase: CaseIterable, Sendable { case toHFSX, toHFSPlus, bootInformation, mapChanged, fixedVHD, fixedVHDMapChanged }

    enum AppleMapNameCase: CaseIterable, Sendable { case raw, vhd, vhdx, qcow2, changed, bootEntry }

    @Test(arguments: AppleMapNameCase.allCases)
    func renamesOnlyTheCheckedAppleMapLabel(_ variant: AppleMapNameCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = root.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
        let journal = root.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: journal)
        let selected = try await engine.observeSelection([files], preventingMaterialization: true)
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 96))
        let isVHD = variant == .vhd
        let suffix = isVHD ? "vhd" : "img"
        let initial = try await engine.prepareBlankDiskImage(.init(layout: .appleMapHFSX, size: size, volumeLabel: "Classic",
            trailingUnallocatedMiB: 16), named: "Before.\(suffix)", in: files, observing: selected, chosenCloudRoots: [])
        try #require(await engine.performReceivedFile(initial).result.disposition == .succeeded)
        let raw = initial.destination
        func listed(_ url: URL) async throws -> FileEntry {
            let listing = try await LocalFileSystem().boundedEntries(in: files, within: files).entries
            return try #require(listing.first { $0.url == url })
        }
        if variant == .bootEntry {
            let file = try FileHandle(forUpdating: raw)
            try file.seek(toOffset: 2 * 512 + 88)
            try file.write(contentsOf: Data([0, 0, 0, 0x3f])); try file.close()
            let row = try await listed(raw)
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) { try await RawDiskImageLayout.inspectPartitionNames(row, excluding: []) }
            return
        }
        let source: URL
        if variant == .vhdx || variant == .qcow2 {
            let row = try await listed(raw)
            let witness = try await engine.observeSelection([files, raw], preventingMaterialization: true)
            let wrapped = if variant == .vhdx {
                try await VHDXDiskImage.inspectFixedCopy(row, excluding: []).prepareCopy(of: row, named: "Before.vhdx",
                    observing: witness, excluding: [], using: engine)
            } else {
                try await QCOW2Conversion.inspect(row, excluding: []).prepareCopy(of: row, named: "Before.qcow2",
                    observing: witness, excluding: [], using: engine)
            }
            try #require(await engine.performReceivedFile(wrapped).result.disposition == .succeeded)
            source = wrapped.destination
        } else { source = raw }

        let row = try await listed(source)
        let offer = try await RawDiskImageLayout.inspectPartitionNames(row, excluding: [])
        let part = try #require(offer.partitions.first)
        #expect(offer.isApplePartitionMap && offer.isFixedVHD == isVHD && offer.partitions.map(\.id) == [2])
        let originalLabel = try #require(offer.currentName(for: part.id))
        #expect(!originalLabel.isEmpty && part.hfsVolumeHeader?.checkedCatalog?.volumeLabel == "Classic")
        for invalid in ["", " leading", "trail ", "A\nB", "Café", String(repeating: "a", count: 32), originalLabel] {
            #expect(!offer.accepts(invalid, for: part.id))
        }
        let witness = try await engine.observeSelection([files, source], preventingMaterialization: true)
        let label = "Reviewed Partition"
        let plan = try await offer.prepareCopy(of: row, partition: part.id, label: label,
            named: "After.\(suffix)", observing: witness, excluding: [], using: engine)
        if variant == .changed {
            let file = try FileHandle(forUpdating: source)
            try file.seek(toOffset: UInt64(part.id * 512 + 16))
            try file.write(contentsOf: Data("X".utf8)); try file.close()
            #expect(await engine.performReceivedFile(plan).result.disposition == .failed)
            #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
            return
        }
        let original = try Data(contentsOf: raw, options: .mappedIfSafe)
        let sourceHash = try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe))
        let completed = await engine.performReceivedFile(plan)
        try #require(completed.result.disposition == .succeeded)
        let output = try Data(contentsOf: plan.destination, options: .mappedIfSafe)
        let field = (part.id * 512 + 16)..<(part.id * 512 + 48)
        #expect(output.count == original.count && output[..<field.lowerBound] == original[..<field.lowerBound]
            && output[field.upperBound...] == original[field.upperBound...])
        #expect(fromZeroTerminatedBytes(output[field]) == label)
        let reobserved = try await RawDiskImageLayout.inspectPartitionNames(listed(plan.destination), excluding: [])
        #expect(reobserved.currentName(for: part.id) == label && reobserved.partitions == offer.partitions)
        #expect(try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == sourceHash)
        let cold = RecoverableFileOperations(journalDirectory: journal)
        #expect(await cold.undo(recordID: try #require(completed.recordID)).result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
    }

    @Test(arguments: AppleMapFormatCase.allCases)
    func reformatsOnlyTheCheckedAppleMapHFSExtent(_ variant: AppleMapFormatCase) async throws {
        let scope = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: scope) }
        let folder = scope.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let history = scope.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let observed = try await engine.observeSelection([folder], preventingMaterialization: true)
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 96))
        let sensitiveOutput = variant != .toHFSPlus
        let fixedVHD = variant == .fixedVHD || variant == .fixedVHDMapChanged
        let suffix = fixedVHD ? "vhd" : "img"
        let original = BlankDiskImageOptions(layout: sensitiveOutput ? .appleMapHFSPlus : .appleMapHFSX,
            size: size, volumeLabel: "Classic", trailingUnallocatedMiB: 16)
        let create = try await engine.prepareBlankDiskImage(original, named: "Original.\(suffix)", in: folder,
            observing: observed, chosenCloudRoots: [])
        let created = await engine.performReceivedFile(create)
        #expect(created.result.disposition == .succeeded)
        let source = create.destination, output = folder.appendingPathComponent("Reformatted.\(suffix)")
        func write(_ bytes: Data, at offset: UInt64) throws {
            let writer = try FileHandle(forUpdating: source)
            defer { try? writer.close() }
            try writer.seek(toOffset: offset)
            try writer.write(contentsOf: bytes)
            try writer.synchronize()
        }
        let sentinel = Data("Old generated content".utf8), oldData = 11 << 20
        try write(sentinel, at: UInt64(oldData))
        if variant == .bootInformation { try write(Data([0, 0, 0, 0x3f]), at: 2 * 512 + 88) }
        let entries = try await LocalFileSystem().boundedEntries(in: folder, within: folder).entries
        let row = try #require(entries.first { $0.url == source })
        let saved = try await RawDiskImageLayout.inspect(row, excluding: [])
        let selected = try await engine.observeSelection([folder, source], preventingMaterialization: true)
        if variant == .bootInformation {
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) { try await RawDiskImageLayout.inspectEditablePartitions(row, excluding: []) }
            #expect(!FileManager.default.fileExists(atPath: output.path))
            return
        }
        let editable = try await RawDiskImageLayout.inspectEditablePartitions(row, excluding: [])
        let partition = try #require(editable.partitions.first)
        #expect(editable.isFixedVHD == fixedVHD && editable.partitions.count == 1 && partition.id == 2
            && partition.bytes == (64 * 512)..<(80 << 20))
        #expect(editable.formats == [.hfsPlus, .hfsX] && editable.removable == [partition])
        await #expect(throws: RawDiskImageLayout.Failure.unsupported) { try await RawDiskImageLayout.inspectPartitionAddition(row, excluding: []) }
        await #expect(throws: FileOperationFailure.invalidRequest) {
            try await editable.prepareCopy(of: row, partition: partition.id, format: .ext4, label: "Refused",
                named: output.lastPathComponent, observing: selected, excluding: [], using: engine)
        }
        let plan = try await editable.prepareCopy(of: row, partition: partition.id, format: sensitiveOutput ? .hfsX : .hfsPlus,
            label: "New Volume", named: output.lastPathComponent, observing: selected, excluding: [], using: engine)
        let changed = variant == .mapChanged || variant == .fixedVHDMapChanged
        if changed { try write(Data("X".utf8), at: 2 * 512 + 16) }
        let originalBytes = try Data(contentsOf: source, options: .mappedIfSafe)
        let sourceDigest = SHA256.hash(data: originalBytes)
        let formatted = await engine.performReceivedFile(plan)
        if changed {
            #expect(formatted.result.disposition == .failed && !FileManager.default.fileExists(atPath: output.path))
        } else {
            #expect(formatted.result.disposition == .succeeded)
            let bytes = try Data(contentsOf: output, options: .mappedIfSafe)
            let newLayout = try Self.readImage(bytes, checkingFixedVHD: fixedVHD)
            let volume = try #require(newLayout.partitions.first { $0.id == partition.id })
            #expect(newLayout.scheme == .applePartitionMap && volume.bytes == partition.bytes
                && volume.hfsVolumeHeader?.format == (sensitiveOutput ? .hfsX : .hfsPlus))
            if fixedVHD {
                #expect(newLayout.imageFormat == .fixedVHD && newLayout.fixedVHDIdentifier == saved.fixedVHDIdentifier
                    && bytes.suffix(512) == originalBytes.suffix(512))
            }
            #expect(newLayout.partitions.filter { $0.id != partition.id } == saved.partitions.filter { $0.id != partition.id })
            let type = (2 * 512 + 48)..<(2 * 512 + 80)
            let obsolete = oldData..<(oldData + sentinel.count), start = Int(partition.bytes.lowerBound), end = Int(partition.bytes.upperBound)
            #expect(fromZeroTerminatedBytes(bytes[type]) == (sensitiveOutput ? "Apple_HFSX" : "Apple_HFS"))
            #expect(originalBytes[..<type.lowerBound] == bytes[..<type.lowerBound]
                && originalBytes[type.upperBound..<start] == bytes[type.upperBound..<start]
                && originalBytes[end...] == bytes[end...])
            #expect(originalBytes[obsolete] == sentinel && bytes[obsolete].allSatisfy { $0 == 0 })
            let cold = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(formatted.recordID))
            #expect(cold.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path))
        }
        #expect(try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == sourceDigest)
    }

    @Test(arguments: [false, true])
    func editsOnlyTheCheckedAppleMapGuestOfAMappedContainer(qcow2: Bool) async throws {
        enum Edit: String, CaseIterable { case add = "Add", format = "Format", move = "Move", remove = "Remove" }
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = root.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
        let journal = root.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: journal)
        let observed = try await engine.observeSelection([files], preventingMaterialization: true)
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 136))
        let initial = try await engine.prepareBlankDiskImage(.init(layout: .appleMapHFSX, size: size, volumeLabel: "Classic",
            trailingUnallocatedMiB: 68), named: "Original.img", in: files, observing: observed, chosenCloudRoots: [])
        try #require(await engine.performReceivedFile(initial).result.disposition == .succeeded)
        let raw = initial.destination
        let body = Data("Private generated partition bytes".utf8), bodyOffset = 11 << 20
        do {
            let file = try FileHandle(forUpdating: raw)
            defer { try? file.close() }
            try file.seek(toOffset: UInt64(bodyOffset))
            try file.write(contentsOf: body)
            try file.synchronize()
        }
        let listing = LocalFileSystem()
        let original = try #require(try await listing.boundedEntries(in: files, within: files).entries.first { $0.url == raw })
        let observingGuest = try await engine.observeSelection([files, raw], preventingMaterialization: true)
        let wrapped: ReceivedFilePlan
        if qcow2 {
            let convert = try await QCOW2Conversion.inspect(original, excluding: [])
            wrapped = try await convert.prepareCopy(of: original, named: "Original.qcow2", observing: observingGuest,
                excluding: [], using: engine)
        } else {
            let convert = try await VHDXDiskImage.inspectFixedCopy(original, excluding: [])
            wrapped = try await convert.prepareCopy(of: original, named: "Original.vhdx", observing: observingGuest,
                excluding: [], using: engine)
        }
        try #require(await engine.performReceivedFile(wrapped).result.disposition == .succeeded)
        let source = wrapped.destination
        let digest = try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe))
        let reference = try Data(contentsOf: raw, options: .mappedIfSafe)
        let before = try Self.read(reference)
        let part = try #require(before.partitions.first { $0.kind == .appleHFS })
        let free = try #require(before.partitions.first { $0.kind == .freeSpace })
        let row = try #require(try await listing.boundedEntries(in: files, within: files).entries.first { $0.url == source })
        let selected = try await engine.observeSelection([files, source], preventingMaterialization: true)
        let format = qcow2 ? "QCOW2" : "VHDX"
        let add = try await RawDiskImageLayout.inspectPartitionAddition(row, excluding: [])
        let edit = try await RawDiskImageLayout.inspectEditablePartitions(row, excluding: [])
        let move = try await RawDiskImageLayout.inspectPartitionMove(row, excluding: [])
        let space = try #require(add.spaces.first)
        let target = try #require(move.destinations(for: part.id).first)
        #expect(add.rawSourceFormat == format && edit.rawSourceFormat == format && move.rawCopySourceFormat == format)
        #expect(add.formats == [.hfsPlus, .hfsX] && edit.formats == [.hfsPlus, .hfsX] && edit.removable == [part])
        #expect(space.exactByteCount == UInt64(free.bytes.count) && target.lowerBound == free.bytes.lowerBound)
        await #expect(throws: FileOperationFailure.invalidRequest) {
            _ = try await edit.prepareCopy(of: row, partition: part.id, format: .hfsPlus, label: "New",
                named: "Wrong.\(source.pathExtension)", observing: selected, excluding: [], using: engine)
        }
        let cold = RecoverableFileOperations(journalDirectory: journal)
        let contents = Int(part.bytes.lowerBound)..<Int(part.bytes.upperBound)
        for action in Edit.allCases {
            let name = action.rawValue + ".img"
            let prepared = switch action {
            case .add: try await add.prepareCopy(of: row, in: space, format: .hfsPlus, label: "Added",
                named: name, observing: selected, excluding: [], using: engine)
            case .format: try await edit.prepareCopy(of: row, partition: part.id, format: .hfsPlus, label: "Formatted",
                named: name, observing: selected, excluding: [], using: engine)
            case .move: try await move.prepareCopy(of: row, partition: part.id, to: target, named: name,
                observing: selected, excluding: [], using: engine)
            case .remove: try await edit.prepareCopyRemoving(part.id, from: row, named: name,
                observing: selected, excluding: [], using: engine)
            }
            let result = await engine.performReceivedFile(prepared)
            try #require(result.result.disposition == .succeeded, "The mapped \(action) did not publish the checked image")
            let bytes = try Data(contentsOf: prepared.destination, options: .mappedIfSafe)
            let after = try Self.read(bytes)
            #expect(after.imageFormat == .raw && after.scheme == .applePartitionMap
                && after.logicalSectorBytes == 512 && after.byteCount == before.byteCount)
            #expect(bytes.prefix(512) == reference.prefix(512))
            switch action {
            case .add:
                let item = try #require(after.partitions.first { $0.id == free.id })
                #expect(item.bytes == free.bytes && item.hfsVolumeHeader?.checkedCatalog?.volumeLabel == "Added")
                #expect(after.partitions.contains(part) && bytes[contents] == reference[contents])
            case .format:
                let item = try #require(after.partitions.first { $0.id == part.id })
                #expect(item.bytes == part.bytes && item.hfsVolumeHeader?.checkedCatalog?.volumeLabel == "Formatted")
                #expect(bytes[bodyOffset..<(bodyOffset + body.count)].allSatisfy { $0 == 0 })
            case .move:
                let item = try #require(after.partitions.first { $0.id == part.id })
                #expect(item.bytes == target && item.hfsVolumeHeader == part.hfsVolumeHeader)
                #expect(bytes[Int(target.lowerBound)..<Int(target.upperBound)] == reference[contents])
                #expect(after.partitions.contains { $0.kind == .freeSpace && $0.bytes == part.bytes })
            case .remove:
                let item = try #require(after.partitions.first { $0.id == part.id })
                #expect(item.kind == .freeSpace && item.bytes == part.bytes && bytes[contents].allSatisfy { $0 == 0 })
            }
            let undo = await cold.undo(recordID: try #require(result.recordID))
            #expect(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: prepared.destination.path))
        }
        #expect(try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == digest)
    }

    @Test(arguments: [false, true], [false, true])
    func reusesOnlyAnEntireZeroFilledAppleMapEntry(occupiedBytes: Bool, fixedVHD: Bool) async throws {
        let scope = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: scope) }
        let files = scope.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
        let history = scope.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let directory = try await engine.observeSelection([files], preventingMaterialization: true)
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 160))
        let suffix = fixedVHD ? "vhd" : "img"
        let blocked = "Blocked.\(suffix)"
        let options = BlankDiskImageOptions(layout: .appleMapHFSPlus, size: size, volumeLabel: "Old Data", trailingUnallocatedMiB: 64)
        let source = try await engine.prepareBlankDiskImage(options, named: "Original.\(suffix)", in: files,
            observing: directory, chosenCloudRoots: [])
        #expect(await engine.performReceivedFile(source).result.disposition == .succeeded)
        let target = source.destination
        if occupiedBytes {
            let file = try FileHandle(forUpdating: target)
            defer { try? file.close() }
            try file.seek(toOffset: 101 << 20)
            try file.write(contentsOf: Data([0x9d]))
            try file.synchronize()
        }
        func row(_ url: URL) async throws -> FileEntry {
            let observed = try await LocalFileSystem().boundedEntries(in: files, within: files)
            return try #require(observed.entries.first { $0.url == url })
        }
        let selected = try await row(target)
        let observed = try await engine.observeSelection([files, target], preventingMaterialization: true)
        let initial = try await RawDiskImageLayout.inspectPartitionAddition(selected, excluding: [])
        let tail = try #require(initial.spaces.first)
        #expect(initial.isFixedVHD == fixedVHD && initial.spaces.count == 1 && tail.exactByteCount == 64 << 20 && tail.startByte == 96 << 20)
        if occupiedBytes {
            await #expect(throws: FileOperationFailure.sourceChanged) {
                try await initial.prepareCopy(of: selected, in: tail, format: .hfsX, label: "New", named: blocked,
                    observing: observed, excluding: [], using: engine)
            }
            #expect(!FileManager.default.fileExists(atPath: files.appendingPathComponent(blocked).path))
            return
        }
        let previous = try await RawDiskImageLayout.inspect(selected, excluding: [])
        let removable = try await RawDiskImageLayout.inspectEditablePartitions(selected, excluding: [])
        let original = try #require(removable.removable.first)
        let before = try SHA256.hash(data: Data(contentsOf: target, options: .mappedIfSafe))
        let remove = try await removable.prepareCopyRemoving(original.id, from: selected, named: "Removed.\(suffix)", observing: observed,
            excluding: [], using: engine)
        let removed = await engine.performReceivedFile(remove)
        #expect(removed.result.disposition == .succeeded)
        let removedRow = try await row(remove.destination)
        let erased = try await RawDiskImageLayout.inspect(removedRow, excluding: [])
        #expect(erased.partitions.first(where: { $0.id == original.id })?.kind == .freeSpace)
        #expect(erased.partitions.filter { $0.id != original.id } == previous.partitions.filter { $0.id != original.id })
        let rawErased = try Data(contentsOf: remove.destination, options: .mappedIfSafe)
        #expect(rawErased[Int(original.bytes.lowerBound)..<Int(original.bytes.upperBound)].allSatisfy { $0 == 0 })
        let addition = try await RawDiskImageLayout.inspectPartitionAddition(removedRow, excluding: [])
        let slot = try #require(addition.spaces.first { $0.startByte == original.bytes.lowerBound })
        #expect(addition.spaces.count == 2 && slot.exactByteCount == original.bytes.upperBound - original.bytes.lowerBound)
        let enumerated = try await engine.observeSelection([files, remove.destination], preventingMaterialization: true)
        await #expect(throws: FileOperationFailure.invalidRequest) {
            try await addition.prepareCopy(of: removedRow, in: slot, format: .hfsX, label: "Too Small", sizeMiB: 64,
                named: blocked, observing: enumerated, excluding: [], using: engine)
        }
        let replace = try await addition.prepareCopy(of: removedRow, in: slot, format: .hfsX, label: "Reused", named: "Reused.\(suffix)",
            observing: enumerated, excluding: [], using: engine)
        let added = await engine.performReceivedFile(replace)
        #expect(added.result.disposition == .succeeded)
        let after = try await RawDiskImageLayout.inspect(row(replace.destination), excluding: [])
        let reused = try #require(after.partitions.first { $0.id == original.id })
        #expect(reused.hfsVolumeHeader?.catalogComparison == .caseSensitive && reused.bytes == original.bytes)
        #expect(after.partitions.filter { $0.id != original.id } == previous.partitions.filter { $0.id != original.id })
        if fixedVHD {
            let footer = try Data(contentsOf: target, options: .mappedIfSafe).suffix(512)
            let replacementFooter = try Data(contentsOf: replace.destination, options: .mappedIfSafe).suffix(512)
            #expect(rawErased.suffix(512) == footer && replacementFooter == footer)
            #expect(after.fixedVHDIdentifier == previous.fixedVHDIdentifier)
        }
        #expect(try SHA256.hash(data: Data(contentsOf: target, options: .mappedIfSafe)) == before)
        let cold = RecoverableFileOperations(journalDirectory: history)
        for produced in [added, removed] {
            #expect(await cold.undo(recordID: try #require(produced.recordID)).result.disposition == .succeeded)
        }
        #expect(!FileManager.default.fileExists(atPath: remove.destination.path)
            && !FileManager.default.fileExists(atPath: replace.destination.path))
    }

    private func fromZeroTerminatedBytes(_ bytes: Data) -> String {
        String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
    }

    @Test(arguments: [false, true])
    func createsADetachedISOWithExactJolietNamesAndColdUndo(replaceAfterReview: Bool) async throws {
        let scope = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: scope) }
        let directory = scope.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let history = scope.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let expected = [
            ("Résumé du voyage.txt", Data(repeating: 0x42, count: 3_001)),
            ("東京.v2.txt", Data([0, 0x9d, 0x81])),
            ("no extension", Data()),
        ]
        for (name, data) in expected { try data.write(to: directory.appendingPathComponent(name), options: .withoutOverwriting) }
        let listing = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
        let rows = try expected.map { pair in try #require(listing.first { $0.name == pair.0 }) }
        let selection = try await engine.observeSelection([directory] + rows.map(\.url), preventingMaterialization: true)
        let options = BlankDiskImageOptions(layout: .opticalISO, size: .small, volumeLabel: "joliet_qa")
        await #expect(throws: FileOperationFailure.invalidRequest) {
            try await engine.prepareBlankDiskImage(options, named: "Survey.img", in: directory, observing: selection,
                including: rows, chosenCloudRoots: [])
        }
        #expect(throws: FileOperationFailure.invalidRequest) {
            try BlankDiskImageOptions.validateIncludedNames(["has;version", "has 🧭.txt"], in: .opticalISO)
        }
        #expect(throws: FileOperationFailure.conflict) {
            try BlankDiskImageOptions.validateIncludedNames(["Résumé.txt", "re\u{301}sume\u{301}.txt"], in: .opticalISO)
        }
        let plan = try await engine.prepareBlankDiskImage(options, named: "Survey.iso", in: directory, observing: selection,
            including: rows, chosenCloudRoots: [])
        if replaceAfterReview {
            try FileManager.default.moveItem(at: rows[0].url, to: directory.appendingPathComponent("Kept.txt"))
            try expected[0].1.write(to: rows[0].url, options: .withoutOverwriting)
        }
        let result = await engine.performReceivedFile(plan)
        if replaceAfterReview {
            #expect(result.result.disposition == .failed && !FileManager.default.fileExists(atPath: plan.destination.path))
            #expect(try Data(contentsOf: directory.appendingPathComponent("Kept.txt")) == expected[0].1)
            return
        }
        #expect(result.result.disposition == .succeeded)
        let bytes = try Data(contentsOf: plan.destination)
        try #require(bytes.count == 29 * 2_048)
        func number(_ offset: Int, big: Bool = false) -> Int {
            bytes.withUnsafeBytes {
                let value = $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                return Int(big ? UInt32(bigEndian: value) : UInt32(littleEndian: value))
            }
        }
        func catalog(descriptor: Int, joliet: Bool) throws -> [String: Data] {
            let base = descriptor * 2_048
            let root = number(base + 158) * 2_048
            let little = number(base + 140) * 2_048, big = number(base + 148, big: true) * 2_048
            try #require(root >= 19 * 2_048 && root < bytes.count)
            #expect(little != big && number(little + 2) * 2_048 == root && number(big + 2, big: true) * 2_048 == root)
            var entries: [String: Data] = [:]
            var offset = root
            while offset < root + 2_048 && bytes[offset] >= 34 {
                let length = Int(bytes[offset]), identifierLength = Int(bytes[offset + 32])
                try #require(offset + length <= root + 2_048 && identifierLength <= length - 33)
                if bytes[offset + 25] == 0 {
                    let id = bytes[(offset + 33)..<(offset + 33 + identifierLength)]
                    let name = try #require(String(data: id, encoding: joliet ? .utf16BigEndian : .ascii))
                    let start = number(offset + 2) * 2_048, size = number(offset + 10)
                    try #require(start <= bytes.count && size <= bytes.count - start && name.hasSuffix(";1"))
                    let display = String(name.dropLast(name.hasSuffix(".;1") ? 3 : 2))
                    try #require(entries[display] == nil)
                    entries[display] = Data(bytes[start..<(start + size)])
                }
                offset += length
            }
            return entries
        }
        #expect(bytes[17 * 2_048 + 88..<17 * 2_048 + 91].elementsEqual("%/E".utf8))
        #expect(try catalog(descriptor: 17, joliet: true) == Dictionary(uniqueKeysWithValues: expected))
        let primary = try catalog(descriptor: 16, joliet: false)
        #expect(primary.count == expected.count && Set(primary.values) == Set(expected.map { $0.1 }))
        let generated = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
        let report = try await RawDiskImageLayout.inspect(try #require(generated.first { $0.url == plan.destination }), excluding: [])
        #expect(report.scheme == .opticalDisc && report.opticalVolume?.name == "JOLIET_QA"
            && report.opticalVolume?.capacity == UInt64(bytes.count))
        let undone = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(result.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
        for (name, data) in expected { #expect(try Data(contentsOf: directory.appendingPathComponent(name)) == data) }
    }

    @Test func createsAReadOnlyUDIFWithExactGuestBytesAndColdUndo() async throws {
        let scope = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: scope) }
        let directory = scope.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let history = scope.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let input = directory.appendingPathComponent("NOTE.TXT")
        let bytes = Data(repeating: 0x73, count: 1_235)
        try bytes.write(to: input, options: .withoutOverwriting)
        let rows = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
        let selection = try await engine.observeSelection([directory, input], preventingMaterialization: true)
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 64))
        let options = BlankDiskImageOptions(layout: .volumeFAT16, size: size, volumeLabel: "Travel")
        let plan = try await engine.prepareBlankDiskImage(options, named: "Portable.DMG", in: directory,
            observing: selection, including: rows, chosenCloudRoots: [])
        let result = await engine.performReceivedFile(plan)
        #expect(result.result.disposition == .succeeded)
        let output = plan.destination
        let listed = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
        let generated = try #require(listed.first(where: { $0.url == output }))
        let layout = try await RawDiskImageLayout.inspect(generated, excluding: [])
        #expect(layout.imageFormat == .udif && layout.scheme == .volumeOnly)
        #expect(layout.byteCount == 64 << 20 && generated.byteCount.map { $0 > 64 << 20 } == true)
        #expect(layout.partitions.first?.fat16BootRecord?.volumeLabel == "TRAVEL")
        let guest = try Self.readPopulatedFAT(at: output, offset: 0, fixedRoot: true)
        #expect(guest.files == [input.lastPathComponent: bytes])
        let cold = RecoverableFileOperations(journalDirectory: history)
        let undone = await cold.undo(recordID: try #require(result.recordID))
        #expect(undone.result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(try Data(contentsOf: input) == bytes)
    }

    @Test(arguments: PartitionCopyCase.allCases)
    func copiesOnlyTheCheckedAPFSPartitionIntoANewImage(_ mode: PartitionCopyCase) async throws {
        let scope = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: scope) }
        let directory = scope.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let journal = scope.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: journal)
        let extent = Self.copyableAPFSExtent(fusion: mode == .fusion)
        var carrier = Self.image(sector: 512, apfsExtent: extent)
        if mode == .fixedVHD { carrier.append(try FixedVHDFooter.make(capacity: UInt64(carrier.count))) }
        let source = directory.appendingPathComponent(mode == .fixedVHD ? "Carrier.vhd" : "Carrier.img")
        try carrier.write(to: source, options: .withoutOverwriting)
        let listed = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
        let row = try #require(listed.first { $0.url == source })
        let observed = try await engine.observeSelection([directory, source], preventingMaterialization: true)
        let layout = try await RawDiskImageLayout.inspect(row, excluding: [])
        if mode == .fusion {
            #expect(layout.copyableAPFSPartitions.isEmpty)
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
                try await layout.prepareAPFSPartitionCopy(2, of: row, named: "Disk.img", observing: observed, excluding: [], using: engine)
            }
            return
        }
        let partition = try #require(layout.copyableAPFSPartitions.first)
        #expect(partition.id == 2 && partition.apfsHeader?.volumes?.count == 2)
        let sentinel = directory.appendingPathComponent("Occupied.img")
        try Data([0x15]).write(to: sentinel, options: .withoutOverwriting)
        await #expect(throws: FileOperationFailure.conflict) {
            try await layout.prepareAPFSPartitionCopy(partition.id, of: row, named: sentinel.lastPathComponent,
                observing: observed, excluding: [], using: engine)
        }
        await #expect(throws: FileOperationFailure.cloudTextDestinationUnsupported) {
            try await layout.prepareAPFSPartitionCopy(partition.id, of: row, named: "Disk.img", observing: observed,
                excluding: [directory], using: engine)
        }
        let plan = try await layout.prepareAPFSPartitionCopy(partition.id, of: row, named: "Disk.img", observing: observed,
            excluding: [], using: engine)
        if mode == .replacedSource {
            try FileManager.default.moveItem(at: source, to: directory.appendingPathComponent("Kept.img"))
            try carrier.write(to: source, options: .withoutOverwriting)
        }
        let occupied = Data("Keep this user-selected filename.".utf8)
        if mode == .lateConflict { try occupied.write(to: plan.destination, options: .withoutOverwriting) }
        let result = await engine.performReceivedFile(plan)
        switch mode {
        case .raw, .fixedVHD:
            #expect(result.result.disposition == .succeeded)
            #expect(try Data(contentsOf: plan.destination) == extent)
            let only = try Self.read(extent)
            #expect(only.scheme == .volumeOnly && only.partitions.first?.apfsHeader == partition.apfsHeader)
            #expect((try FileManager.default.attributesOfItem(atPath: plan.destination.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
            let undone = await RecoverableFileOperations(journalDirectory: journal).undo(recordID: try #require(result.recordID))
            #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
        case .replacedSource:
            #expect(result.result.disposition == .failed && !FileManager.default.fileExists(atPath: plan.destination.path))
            #expect(try Data(contentsOf: directory.appendingPathComponent("Kept.img")) == carrier)
        case .lateConflict:
            #expect(result.result.disposition == .failed)
            #expect(try Data(contentsOf: plan.destination) == occupied)
        case .fusion: break
        }
        #expect(try Data(contentsOf: source) == carrier)
    }

    enum APFSHeaderRepairCase: CaseIterable, Sendable {
        case bare, guid, fourKiBGUID, partialHeader, splitGeometry, damagedMetadata, invalidRole, lateChange
        case fixedVHDX, fourKiBVHDX, qcow2, changedQCOW2
    }

    @Test(arguments: APFSHeaderRepairCase.allCases)
    func restoresOnlyAnErasedAPFSLocatorWithACheckedCheckpoint(_ mode: APFSHeaderRepairCase) async throws {
        let block = 4_096, length = 1 << 20
        var volume = Self.apfsVolumeImage()
        volume.append(Data(count: length - volume.count))
        func replace(_ bytes: Data, block index: Int) {
            volume.replaceSubrange((index * block)..<((index + 1) * block), with: Self.sealedAPFSBlock(bytes))
        }
        var latest = volume.subdata(in: 0..<block)
        for (offset, value) in [(108, 8), (132, 1), (144, 7), (148, 2)] {
            Self.write(UInt32(value), at: offset, in: &latest)
        }
        for (offset, value) in [(40, length / block), (120, 16), (152, 1_100), (168, 1_101)] {
            Self.write(UInt64(value), at: offset, in: &latest)
        }
        replace(latest, block: 2)
        var expected = latest
        expected.resetBytes(in: 128..<152)
        expected = Self.sealedAPFSBlock(expected)
        volume.resetBytes(in: 0..<block)
        if mode == .partialHeader { volume[128] = 1 }
        if mode == .splitGeometry {
            var conflicting = latest
            Self.write(UInt64(11), at: 16, in: &conflicting)
            Self.write(UInt32(0), at: 128, in: &conflicting)
            Self.write(UInt32(2), at: 136, in: &conflicting)
            conflicting[72] ^= 0x02
            replace(conflicting, block: 4)
        }
        var descriptor = volume.subdata(in: block..<(2 * block))
        Self.write(UInt32(2), at: 36, in: &descriptor)
        for (index, dataBlock, type) in [(0, 23, UInt32(0x8000_0005)), (1, 16, UInt32(0x8000_0011))] {
            let row = 40 + 40 * index, object = UInt64(1_100 + index)
            Self.write(type, at: row, in: &descriptor)
            Self.write(UInt32(block), at: row + 8, in: &descriptor)
            Self.write(object, at: row + 24, in: &descriptor)
            Self.write(UInt64(dataBlock), at: row + 32, in: &descriptor)
            var data = Data(count: block)
            Self.write(object, at: 8, in: &data)
            Self.write(UInt64(10), at: 16, in: &data)
            Self.write(type, at: 24, in: &data)
            replace(data, block: dataBlock)
        }
        replace(descriptor, block: 1)
        if mode == .damagedMetadata { volume[23 * block + 128] ^= 1 }
        for index in [11, 12] {
            var header = volume.subdata(in: (index * block)..<((index + 1) * block))
            Self.write(UInt64(1), at: 264, in: &header)
            Self.write(UInt16(mode == .invalidRole && index == 12 ? 64 : 0), at: 964, in: &header)
            replace(header, block: index)
        }
        let vhdx = mode == .fixedVHDX || mode == .fourKiBVHDX
        let qcow2 = mode == .qcow2 || mode == .changedQCOW2
        let sector = mode == .fourKiBGUID || mode == .fourKiBVHDX ? 4_096 : 512
        let bare = mode != .guid && mode != .fourKiBGUID && !vhdx && !qcow2
        let start = bare ? 0 : 40 * sector
        let bytes = bare ? volume : Self.image(sector: sector, apfsExtent: volume, fullGUIDTable: vhdx || qcow2,
            diskSectors: vhdx || qcow2 ? (4 << 20) / sector : nil)
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let raw = directory.appendingPathComponent(bare ? "Original.apfs" : "Original.img")
        let output = directory.appendingPathComponent("Recovered.img")
        let journal = root.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: journal)
        try bytes.write(to: raw, options: .withoutOverwriting)
        let fs = LocalFileSystem()
        func listed(_ url: URL) async throws -> FileEntry {
            let rows = try await fs.boundedEntries(in: directory, within: directory).entries
            return try #require(rows.first { $0.url == url })
        }
        let source: URL
        if vhdx || qcow2 {
            let rawRow = try await listed(raw)
            let selected = try await engine.observeSelection([directory, raw], preventingMaterialization: true)
            let wrapper: ReceivedFilePlan
            if vhdx {
                let conversion = try await VHDXDiskImage.inspectFixedCopy(rawRow, excluding: [])
                wrapper = try await conversion.prepareCopy(of: rawRow, named: "Original.vhdx", observing: selected, excluding: [], using: engine)
            } else {
                let conversion = try await QCOW2Conversion.inspect(rawRow, excluding: [])
                wrapper = try await conversion.prepareCopy(of: rawRow, named: "Original.qcow2", observing: selected, excluding: [], using: engine)
            }
            try #require(await engine.performReceivedFile(wrapper).result.disposition == .succeeded)
            source = wrapper.destination
        } else { source = raw }
        let sourceBytes = try Data(contentsOf: source)
        let row = try await listed(source)
        let refusal: RawDiskImageLayout.Failure? = switch mode {
        case .partialHeader: .unsupported
        case .splitGeometry, .damagedMetadata, .invalidRole: .invalidLayout
        default: nil
        }
        if let refusal {
            await #expect(throws: refusal) { try await RawDiskImageLayout.inspectAPFSHeaderRepair(row, excluding: []) }
            return
        }
        let offer = try await RawDiskImageLayout.inspectAPFSHeaderRepair(row, excluding: [])
        #expect(offer.partitionID == (bare ? nil : 2) && offer.transaction == 10 && offer.volumeCount == 2)
        #expect(offer.rawSourceFormat == (vhdx ? "VHDX" : qcow2 ? "QCOW2" : nil))
        let selected = try await engine.observeSelection([directory, source], preventingMaterialization: true)
        let plan = try await offer.prepareCopy(of: row, named: output.lastPathComponent, observing: selected, excluding: [], using: engine)
        if mode == .lateChange || mode == .changedQCOW2 {
            let writer = try FileHandle(forUpdating: source)
            try writer.seek(toOffset: mode == .changedQCOW2 ? 79 : UInt64(23 * block + 128))
            try writer.write(contentsOf: Data([1]))
            try writer.close()
            let result = await engine.performReceivedFile(plan)
            #expect(result.result.disposition != .succeeded && !FileManager.default.fileExists(atPath: output.path))
            return
        }
        let result = await engine.performReceivedFile(plan)
        try #require(result.result.disposition == .succeeded)
        let published = try Data(contentsOf: output)
        let original = try Data(contentsOf: source)
        let originalGuest = try Data(contentsOf: raw)
        var restored = bytes
        restored.replaceSubrange(start..<(start + block), with: expected)
        #expect(published == restored && original == sourceBytes && originalGuest == bytes)
        let report = try Self.read(published)
        #expect(report.partitions.last?.apfsHeader?.volumes?.count == 2)
        let undone = await RecoverableFileOperations(journalDirectory: journal).undo(recordID: try #require(result.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path))
    }

    enum AuthoredAPFSRepairCase: CaseIterable, Sendable { case standalone, fixedVHDX, damagedFileTree }

    @Test(arguments: AuthoredAPFSRepairCase.allCases)
    func checksARebuiltAppleFormattedAPFSBeforePublishing(_ mode: AuthoredAPFSRepairCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = root.appendingPathComponent("Files", isDirectory: true)
        let scratch = root.appendingPathComponent("Private Check", isDirectory: true)
        for folder in [files, scratch] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let history = root.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history, prefersPrivateTransferStorage: true)
        let wrapped = mode == .fixedVHDX, block = 4_096
        let options = BlankDiskImageOptions(layout: wrapped ? .guidAPFSCaseSensitive : .volumeAPFS,
            size: try #require(.init(rawValue: wrapped ? 66 : 64)), volumeLabel: "Original APFS",
            logicalSectorSize: wrapped ? .fourKiB : .bytes512)
        let create = try await RawDiskImageLayout.prepareNewAPFSVolume(options, named: "Original.img", in: files,
            observing: engine.observeSelection([files], preventingMaterialization: true), excluding: [], using: engine)
        try #require(await engine.performReceivedFile(create).result.disposition == .succeeded)
        let original = create.destination
        let before = try Data(contentsOf: original, options: .mappedIfSafe)
        let originalLayout = try Self.read(before)
        let part = try #require(originalLayout.partitions.first)
        let offset = Int(part.bytes.lowerBound)
        let tree: Int? = if mode == .damagedFileTree {
            offset + block * (try #require((1..<512).first { number in
                before.withUnsafeBytes { buffer in
                    let start = offset + number * block
                    return UInt32(littleEndian: buffer.loadUnaligned(fromByteOffset: start + 24, as: UInt32.self)) == 2
                        && UInt32(littleEndian: buffer.loadUnaligned(fromByteOffset: start + 28, as: UInt32.self)) == 14
                }
            }))
        } else { nil }
        let writer = try FileHandle(forUpdating: original)
        try writer.seek(toOffset: part.bytes.lowerBound)
        try writer.write(contentsOf: Data(count: block))
        if let tree {
            try writer.seek(toOffset: UInt64(tree))
            try writer.write(contentsOf: Data([before[tree] ^ 1]))
        }
        try writer.synchronize()
        try writer.close()
        let damaged = try Data(contentsOf: original, options: .mappedIfSafe)
        func row(_ url: URL) async throws -> FileEntry {
            try #require(try await LocalFileSystem().boundedEntries(in: files, within: files).entries.first { $0.url == url })
        }
        let source: URL
        if wrapped {
            let raw = try await row(original)
            let converter = try await VHDXDiskImage.inspectFixedCopy(raw, excluding: [])
            let plan = try await converter.prepareCopy(of: raw, named: "Original.vhdx",
                observing: engine.observeSelection([files, original], preventingMaterialization: true), excluding: [], using: engine)
            try #require(await engine.performReceivedFile(plan).result.disposition == .succeeded)
            source = plan.destination
        } else { source = original }
        let sourceHash = try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe))
        let input = try await row(source)
        let offer = try await RawDiskImageLayout.inspectAPFSHeaderRepair(input, excluding: [])
        #expect(offer.usesAppleFileSystemCheck && (offer.partitionID == nil) == !wrapped)
        let selection = try await engine.observeSelection([files, source], preventingMaterialization: true)
        if wrapped {
            await #expect(throws: FileOperationFailure.unavailable) {
                try await offer.prepareCopy(of: input, named: "Missing Scratch.img", observing: selection, excluding: [], using: engine)
            }
        }
        let plan = try await offer.prepareCopy(of: input, named: "Recovered.img", observing: selection, excluding: [],
            using: engine, apfsVerificationDirectory: wrapped ? scratch : nil)
        let output = await engine.performReceivedFile(plan)
        #expect(try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == sourceHash)
        if mode == .damagedFileTree {
            #expect(output.result.disposition != .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
            return
        }
        try #require(output.result.disposition == .succeeded)
        let repaired = try Data(contentsOf: plan.destination, options: .mappedIfSafe)
        #expect(repaired.prefix(offset) == damaged.prefix(offset) && repaired.dropFirst(offset + block) == damaged.dropFirst(offset + block))
        let outputRow = try await row(plan.destination)
        let layout = try await RawDiskImageLayout.inspect(outputRow, excluding: [])
        #expect(layout.partitions.first?.apfsHeader?.uuid == part.apfsHeader?.uuid)
        #expect(try await layout.verifyAPFSImage(outputRow, partitionID: wrapped ? part.id : nil,
            scratchDirectory: wrapped ? scratch : nil, excluding: []))
        let undone = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(output.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
    }

    enum FATMirrorCase: CaseIterable, Sendable { case guid, guidFourKiB, mbr, volume, differingTables, cycle, damagedBackup, changedAfterReview }

    @Test(arguments: FATMirrorCase.allCases)
    func copiesOnlyACompletelyErasedFATMirror(_ variant: FATMirrorCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let history = root.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let payload = Data((0..<9_151).map(UInt8.init(truncatingIfNeeded:)))
        let file = directory.appendingPathComponent("NOTE.TXT")
        try payload.write(to: file, options: .withoutOverwriting)
        let fs = LocalFileSystem()
        let rows = try await fs.boundedEntries(in: directory, within: directory).entries
        let member = try #require(rows.first { $0.url == file })
        let observed = try await engine.observeSelection([directory, file], preventingMaterialization: true)
        let fourKiB = variant == .guidFourKiB, sector: UInt64 = fourKiB ? 4_096 : 512
        let size = try #require(BlankDiskImageOptions.Size(rawValue: fourKiB ? 259 : 64))
        let layout: BlankDiskImageOptions.Layout = variant == .mbr ? .fat16 : variant == .volume ? .volumeFAT32 : .guidFAT32
        let seed = try await engine.prepareBlankDiskImage(.init(layout: layout, size: size, volumeLabel: "RECOVERY",
            logicalSectorSize: fourKiB ? .fourKiB : .bytes512),
            named: "Original.img", in: directory, observing: observed, including: [member], chosenCloudRoots: [])
        let seeded = await engine.performReceivedFile(seed)
        try #require(seeded.result.disposition == .succeeded)
        let source = seed.destination
        func sourceRow() async throws -> FileEntry {
            let entries = try await fs.boundedEntries(in: directory, within: directory).entries
            return try #require(entries.first { $0.url == source })
        }
        let original = try await RawDiskImageLayout.inspect(sourceRow(), excluding: [])
        let partition = try #require(original.partitions.first)
        let fullDigest = try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe))
        let handle = try FileHandle(forUpdating: source)
        defer { try? handle.close() }
        func write(_ bytes: Data, at start: UInt64) throws {
            try handle.seek(toOffset: start)
            try handle.write(contentsOf: bytes)
            try handle.synchronize()
        }
        try handle.seek(toOffset: partition.bytes.lowerBound)
        let boot = try #require(try handle.read(upToCount: 512))
        func little<T: FixedWidthInteger>(_ offset: Int, _ type: T.Type) -> UInt64 {
            boot.withUnsafeBytes { UInt64(T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: type))) }
        }
        let isFAT32 = layout != .fat16
        let tableBytes = Int((isFAT32 ? little(36, UInt32.self) : little(22, UInt16.self)) * sector)
        let first = partition.bytes.lowerBound + little(14, UInt16.self) * sector
        let erased = variant == .mbr ? first : first + UInt64(tableBytes)
        try write(Data(count: tableBytes), at: erased)
        switch variant {
        case .differingTables:
            try write(Data([1]), at: erased + 2)
        case .cycle:
            try write(Data([129, 0, 0, 0, 128, 0, 0, 0]), at: first + 128 * 4)
        case .damagedBackup:
            try write(Data([boot[68] ^ 0xff]), at: partition.bytes.lowerBound + 6 * 512 + 68)
        default: break
        }
        let entry = try await sourceRow()
        let refused: RawDiskImageLayout.Failure? = switch variant {
        case .differingTables: .unsupported
        case .cycle, .damagedBackup: .invalidLayout
        default: nil
        }
        if let refused {
            await #expect(throws: refused) { try await RawDiskImageLayout.inspectFATMirrorRepair(entry, excluding: []) }
            return
        }
        let offer = try await RawDiskImageLayout.inspectFATMirrorRepair(entry, excluding: [])
        #expect(offer.partitionID == partition.id && offer.erasedTableNumber == (variant == .mbr ? 1 : 2)
            && offer.isFAT32 == isFAT32)
        let output = directory.appendingPathComponent("Recovered.img")
        if variant == .changedAfterReview {
            try write(Data([1]), at: erased + 3)
            let current = try await sourceRow()
            let selection = try await engine.observeSelection([directory, source], preventingMaterialization: true)
            await #expect(throws: FileOperationFailure.sourceChanged) {
                try await offer.prepareCopy(of: current, named: output.lastPathComponent, observing: selection, excluding: [], using: engine)
            }
            #expect(!FileManager.default.fileExists(atPath: output.path))
            return
        }
        let damagedDigest = try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe))
        let selection = try await engine.observeSelection([directory, source], preventingMaterialization: true)
        let plan = try await offer.prepareCopy(of: entry, named: output.lastPathComponent, observing: selection, excluding: [], using: engine)
        let result = await engine.performReceivedFile(plan)
        try #require(result.result.disposition == .succeeded)
        #expect(try SHA256.hash(data: Data(contentsOf: output, options: .mappedIfSafe)) == fullDigest)
        let contents = try Self.readPopulatedFAT(at: output, offset: partition.bytes.lowerBound, fixedRoot: !isFAT32)
        #expect(contents.files == ["NOTE.TXT": payload])
        #expect(try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == damagedDigest)
        let undo = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(result.recordID))
        #expect(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path))
    }

    enum FAT32BootRepairCase: CaseIterable, Sendable {
        case guidMain, mbrMain, volumeMain, guidBackup, fourKiBVolumeMain, fourKiBGUIDBackup, fourKiBPartial
        case noErasure, bothErased, partial, invalidInfo, invalidChains, changedAfterReview
    }

    @Test(arguments: FAT32BootRepairCase.allCases)
    func restoresOneErasedFAT32BootSector(_ variant: FAT32BootRepairCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Data", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let history = root.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let payload = Data((0..<3_151).map(UInt8.init(truncatingIfNeeded:)))
        let input = directory.appendingPathComponent("NOTE.TXT")
        try payload.write(to: input, options: .withoutOverwriting)
        let fs = LocalFileSystem()
        let selectedFile = try await fs.boundedEntries(in: directory, within: directory).entries.first { $0.url == input }
        let selection = try await engine.observeSelection([directory, input], preventingMaterialization: true)
        let layout: BlankDiskImageOptions.Layout = switch variant {
        case .volumeMain, .fourKiBVolumeMain: .volumeFAT32
        case .mbrMain: .fat32
        default: .guidFAT32
        }
        let fourKiB = [.fourKiBVolumeMain, .fourKiBGUIDBackup, .fourKiBPartial].contains(variant)
        let sector: UInt64 = fourKiB ? 4_096 : 512
        let size = try #require(BlankDiskImageOptions.Size(rawValue: fourKiB ? (layout == .volumeFAT32 ? 257 : 259) : 64))
        let options = BlankDiskImageOptions(layout: layout, size: size, volumeLabel: "RECOVERY",
            logicalSectorSize: fourKiB ? .fourKiB : .bytes512)
        let plan = try await engine.prepareBlankDiskImage(options, named: "Original.img", in: directory,
            observing: selection, including: [try #require(selectedFile)], chosenCloudRoots: [])
        let seeded = await engine.performReceivedFile(plan)
        try #require(seeded.result.disposition == .succeeded)
        let source = plan.destination, output = directory.appendingPathComponent("Fixed.img")
        func sourceRow() async throws -> FileEntry {
            let entries = try await fs.boundedEntries(in: directory, within: directory).entries
            return try #require(entries.first { $0.url == source })
        }
        let healthy = try await RawDiskImageLayout.inspect(sourceRow(), excluding: [])
        let partition = try #require(healthy.partitions.first)
        let expected = try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe))
        let handle = try FileHandle(forUpdating: source)
        defer { try? handle.close() }
        let start = partition.bytes.lowerBound, backup = start + 6 * sector
        try handle.seek(toOffset: start)
        let boot = try #require(try handle.read(upToCount: 512))
        func field<T: FixedWidthInteger>(_ field: Int, _ type: T.Type) -> UInt64 {
            boot.withUnsafeBytes { UInt64(T(littleEndian: $0.loadUnaligned(fromByteOffset: field, as: type))) }
        }
        func write(_ bytes: Data, at position: UInt64) throws {
            try handle.seek(toOffset: position)
            try handle.write(contentsOf: bytes)
            try handle.synchronize()
        }
        let erasesBackup = variant == .guidBackup || variant == .fourKiBGUIDBackup
        let erased = erasesBackup ? backup : start
        if variant != .noErasure { try write(Data(count: Int(sector)), at: erased) }
        switch variant {
        case .bothErased: try write(Data(count: 512), at: backup)
        case .partial, .fourKiBPartial: try write(Data([1]), at: start + sector - 1)
        case .invalidInfo: try write(Data([0]), at: start + 7 * 512)
        case .invalidChains:
            let first = start + 512 * field(14, UInt16.self)
            for table in [first, first + 512 * field(36, UInt32.self)] {
                try write(Data([129, 0, 0, 0, 128, 0, 0, 0]), at: table + 128 * 4)
            }
        default: break
        }
        let row = try await sourceRow()
        switch variant {
        case .noErasure, .bothErased, .partial, .fourKiBPartial, .invalidInfo, .invalidChains:
            await #expect(throws: RawDiskImageLayout.Failure.self) { try await RawDiskImageLayout.inspectFAT32BootRepair(row, excluding: []) }
            return
        default: break
        }
        let review = try await RawDiskImageLayout.inspectFAT32BootRepair(row, excluding: [])
        #expect(review.side == (erasesBackup ? .backup : .main) && review.volumeLabel == "RECOVERY")
        #expect(review.partitionID == (layout == .volumeFAT32 ? nil : partition.id))
        if variant == .changedAfterReview {
            try write(Data(repeating: 0xff, count: 4), at: start + 512 + 488)
            let updated = try await sourceRow()
            let fresh = try await engine.observeSelection([directory, source], preventingMaterialization: true)
            await #expect(throws: FileOperationFailure.sourceChanged) {
                try await review.prepareCopy(of: updated, named: output.lastPathComponent, observing: fresh, excluding: [], using: engine)
            }
            #expect(!FileManager.default.fileExists(atPath: output.path))
            return
        }
        let damaged = try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe))
        let donor = try await engine.observeSelection([directory, source], preventingMaterialization: true)
        let copy = try await review.prepareCopy(of: row, named: output.lastPathComponent, observing: donor, excluding: [], using: engine)
        let result = await engine.performReceivedFile(copy)
        try #require(result.result.disposition == .succeeded)
        #expect(try SHA256.hash(data: Data(contentsOf: output, options: .mappedIfSafe)) == expected)
        #expect(try Self.readPopulatedFAT(at: output, offset: start, fixedRoot: false).files == ["NOTE.TXT": payload])
        let undo = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(result.recordID))
        #expect(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path))
        #expect(try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == damaged)
    }

    enum FAT32InformationRepairCase: CaseIterable, Sendable {
        case main, both, staleBackup, partialBackup, differingTables, fourKiBBoth, fourKiBPartialBackup
    }

    @Test(arguments: FAT32InformationRepairCase.allCases)
    func rebuildsErasedFAT32FreeSpaceRecords(_ variant: FAT32InformationRepairCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Data", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let history = root.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let payload = Data((0..<1_093).map(UInt8.init(truncatingIfNeeded:)))
        let input = directory.appendingPathComponent("NOTE.TXT")
        try payload.write(to: input, options: .withoutOverwriting)
        let fs = LocalFileSystem()
        func row(_ url: URL) async throws -> FileEntry {
            let entries = try await fs.boundedEntries(in: directory, within: directory).entries
            return try #require(entries.first { $0.url == url })
        }
        let selection = try await engine.observeSelection([directory, input], preventingMaterialization: true)
        let fourKiB = variant == .fourKiBBoth || variant == .fourKiBPartialBackup
        let sector: UInt64 = fourKiB ? 4_096 : 512
        let size = try #require(BlankDiskImageOptions.Size(rawValue: fourKiB ? 259 : 64))
        let options = BlankDiskImageOptions(layout: .guidFAT32, size: size, volumeLabel: "FREE COUNT",
            logicalSectorSize: fourKiB ? .fourKiB : .bytes512)
        let blank = try await engine.prepareBlankDiskImage(options, named: "Original.img", in: directory, observing: selection,
            including: [try await row(input)], chosenCloudRoots: [])
        let seeded = await engine.performReceivedFile(blank)
        try #require(seeded.result.disposition == .succeeded)
        let source = blank.destination
        let original = try await RawDiskImageLayout.inspect(row(source), excluding: [])
        let partition = try #require(original.partitions.first)
        let fat32 = try #require(partition.fat32BootRecord)
        let freeBytes = try #require(fat32.allocation?.freeBytes)
        let start = partition.bytes.lowerBound, primary = start + sector, backup = start + 7 * sector
        let handle = try FileHandle(forUpdating: source)
        defer { try? handle.close() }
        func write(_ data: Data, at offset: UInt64) throws {
            try handle.seek(toOffset: offset)
            try handle.write(contentsOf: data)
            try handle.synchronize()
        }
        try handle.seek(toOffset: start)
        let boot = try #require(try handle.read(upToCount: 512))
        let reserved = boot.withUnsafeBytes { UInt64(UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: 14, as: UInt16.self))) }
        let unknown = Data(repeating: 0xff, count: 8)
        if variant == .staleBackup { try write(unknown, at: backup + 488) }
        let pristine = try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe))
        try write(Data(count: Int(sector)), at: primary)
        switch variant {
        case .both, .fourKiBBoth: try write(Data(count: Int(sector)), at: backup)
        case .partialBackup: try write(Data([1]), at: backup)
        case .fourKiBPartialBackup: try write(Data([1]), at: backup + sector - 1)
        case .differingTables:
            // A formerly free entry in just one table now claims a one-cluster chain.
            try write(Data([0xff, 0xff, 0xff, 0x0f]), at: start + reserved * 512 + 32 * 4)
        default: break
        }
        let selected = try await row(source)
        if [.partialBackup, .fourKiBPartialBackup, .differingTables].contains(variant) {
            await #expect(throws: RawDiskImageLayout.Failure.self) {
                try await RawDiskImageLayout.inspectFAT32InformationRepair(selected, excluding: [])
            }
            return
        }
        let damaged = try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe))
        let review = try await RawDiskImageLayout.inspectFAT32InformationRepair(selected, excluding: [])
        #expect(review.repairsMain && review.repairsBackup == (variant == .both || variant == .fourKiBBoth))
        #expect(review.partitionID == partition.id && UInt64(review.freeClusters) * UInt64(fat32.clusterBytes) == freeBytes)
        let observed = try await engine.observeSelection([directory, source], preventingMaterialization: true)
        let plan = try await review.prepareCopy(of: selected, named: "Recovered.img", observing: observed, excluding: [], using: engine)
        let result = await engine.performReceivedFile(plan)
        try #require(result.result.disposition == .succeeded)
        #expect(try SHA256.hash(data: Data(contentsOf: plan.destination, options: .mappedIfSafe)) == pristine)
        // The authored-image reader requires identical advisory sectors. The
        // full-image comparison above also covers the preserved stale backup.
        if variant != .staleBackup {
            #expect(try Self.readPopulatedFAT(at: plan.destination, offset: start, fixedRoot: false).files == ["NOTE.TXT": payload])
        }
        let undo = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(result.recordID))
        #expect(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
        #expect(try SHA256.hash(data: Data(contentsOf: source, options: .mappedIfSafe)) == damaged)
    }

    @Test(arguments: [BlankDiskImageOptions.Layout.guidFAT32, .mbrExFATAndFAT32, .volumeFAT16, .fat16, .guidFAT16])
    func createsDetachedFATImageWithFilesAndColdUndo(layout: BlankDiskImageOptions.Layout) async throws {
        let scope = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: scope) }
        let directory = scope.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let journal = scope.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: journal)
        let isFAT16 = layout == .fat16 || layout == .volumeFAT16 || layout == .guidFAT16
        let paired = layout == .mbrExFATAndFAT32
        let expected = [
            ("NOTES.TXT", Data(repeating: 0x4e, count: isFAT16 ? 7_115 : 1_035)),
            ("Résumé et dossiers du voyage numéro vingt-six.txt", Data((0..<1_701).map(UInt8.init(truncatingIfNeeded:)))),
            ("TRV00001.TXT", Data(repeating: 0x47, count: 420)),
            ("Empty travel report for next Monday.txt", Data()),
            ("東京の調査メモと会議予定の長い控え.txt", Data("Checked message\n".utf8)),
            ("N° 17 — A longer note with multiple directory records.txt", Data(repeating: 0x32, count: 521))
        ]
        for (name, data) in expected { try data.write(to: directory.appendingPathComponent(name), options: .withoutOverwriting) }
        let listing = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
        let inputs = try expected.map { pair in try #require(listing.first { $0.name == pair.0 }) }
        let selection = try await engine.observeSelection([directory] + inputs.map(\.url), preventingMaterialization: true)
        let capacity = try #require(BlankDiskImageOptions.Size(rawValue: paired ? 129 : 64))
        let options = BlankDiskImageOptions(layout: layout,
            size: capacity, volumeLabel: "Travel", secondVolumeLabel: "Files", firstVolumeSizeMiB: paired ? 65 : nil)
        let plan = try await engine.prepareBlankDiskImage(options, named: "Portable.vhd", in: directory,
            observing: selection, including: inputs, chosenCloudRoots: [])
        let result = await engine.performReceivedFile(plan)
        #expect(result.result.disposition == .succeeded, Comment(rawValue: String(describing: result.result.items.map(\.status))))
        let output = plan.destination
        let created = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
        let row = try #require(created.first { $0.url == output })
        let report = try await RawDiskImageLayout.inspect(row, excluding: [])
        let expectedScheme: RawDiskImageLayout.Scheme = switch layout {
        case .guidFAT32, .guidFAT16: .guid
        case .volumeFAT16: .volumeOnly
        default: .masterBootRecord
        }
        #expect(report.imageFormat == .fixedVHD && report.scheme == expectedScheme)
        if paired { #expect(report.partitions.first?.exFATBootRecord?.rootMetadata?.volumeLabel == "Travel") }
        let partition = try #require(report.partitions.last)
        let contents = try Self.readPopulatedFAT(at: output, offset: partition.bytes.lowerBound, fixedRoot: isFAT16)
        #expect(isFAT16 ? contents.rootClusters == 0 : contents.rootClusters > 1)
        #expect(contents.files == Dictionary(uniqueKeysWithValues: expected))
        let boot = try #require(isFAT16 ? partition.fat16BootRecord : partition.fat32BootRecord)
        #expect(boot.allocation?.checkedMirror == true && boot.allocation?.freeBytes == contents.freeBytes)
        let record = try #require(result.recordID)
        let undone = await RecoverableFileOperations(journalDirectory: journal).undo(recordID: record)
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path))
        for (name, data) in expected { #expect(try Data(contentsOf: directory.appendingPathComponent(name)) == data) }
    }

    @Test(arguments: [BlankDiskImageOptions.Layout.volumeFAT32, .guidFAT32])
    func createsPopulatedFourKiBFAT32ImagesWithMirroredAllocationAndColdUndo(_ layout: BlankDiskImageOptions.Layout) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = root.appendingPathComponent("Files", isDirectory: true)
        let history = root.appendingPathComponent("History", isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
        let expected = ["UTF-8 Résumé.txt": Data((0..<8_205).map(UInt8.init(truncatingIfNeeded:))), "EMPTY.TXT": Data()]
        for (name, bytes) in expected { try bytes.write(to: files.appendingPathComponent(name), options: .withoutOverwriting) }
        let rows = try await LocalFileSystem().boundedEntries(in: files, within: files).entries
        let engine = RecoverableFileOperations(journalDirectory: history)
        let selection = try await engine.observeSelection([files] + rows.map(\.url), preventingMaterialization: true)
        let guid = layout == .guidFAT32
        let size = try #require(BlankDiskImageOptions.Size(rawValue: guid ? 259 : 257))
        let options = BlankDiskImageOptions(layout: layout, size: size, volumeLabel: "FOUR KIB", logicalSectorSize: .fourKiB)
        let plan = try await engine.prepareBlankDiskImage(options, named: "Four KiB.img", in: files,
            observing: selection, including: rows, chosenCloudRoots: [])
        let result = await engine.performReceivedFile(plan)
        try #require(result.result.disposition == .succeeded)
        let listing = try await LocalFileSystem().boundedEntries(in: files, within: files).entries
        let row = try #require(listing.first { $0.url == plan.destination })
        let report = try await RawDiskImageLayout.inspect(row, excluding: [])
        let partition = try #require(report.partitions.first)
        let boot = try #require(partition.fat32BootRecord)
        #expect(report.scheme == (guid ? .guid : .volumeOnly) && report.logicalSectorBytes == 4_096 && report.partitions.count == 1)
        #expect(boot.capacity == 257 << 20 && boot.clusterBytes == 4_096 && boot.volumeLabel == "FOUR KIB")
        #expect(partition.bytes.lowerBound == (guid ? 1 << 20 : 0))
        let contents = try Self.readPopulatedFAT(at: row.url, offset: partition.bytes.lowerBound)
        #expect(contents.files == expected && boot.allocation?.checkedMirror == true && boot.allocation?.freeBytes == contents.freeBytes)
        let undone = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(result.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: row.url.path))
        for (name, bytes) in expected { #expect(try Data(contentsOf: files.appendingPathComponent(name)) == bytes) }
    }

    enum ExFATImage: CaseIterable, Sendable { case standalone, standaloneFourKiB, guidFourKiB, paired, efi }

    @Test(arguments: ExFATImage.allCases)
    func createsDetachedExFATImageWithCheckedNamesAndData(_ variant: ExFATImage) async throws {
        let scope = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: scope) }
        let directory = scope.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let journal = scope.appendingPathComponent("History", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: journal)
        let nameStem = String(repeating: "Mixed case ", count: 21)
        let expected: [(String, Data)] = (0..<8).map { index in
            let suffix = index == 0 ? "東京🧭" : "Résumé"
            let bytes = Data(repeating: UInt8(index), count: index * 1_103)
            return ("\(index)-\(nameStem)\(suffix).txt", bytes)
        }
        for (name, data) in expected { try data.write(to: directory.appendingPathComponent(name), options: .withoutOverwriting) }
        let listing = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
        let inputs = try expected.map { pair in try #require(listing.first { $0.name == pair.0 }) }
        let selection = try await engine.observeSelection([directory] + inputs.map(\.url), preventingMaterialization: true)
        let layout: BlankDiskImageOptions.Layout = switch variant {
        case .standalone, .standaloneFourKiB: .volumeExFAT
        case .guidFourKiB: .guidExFAT
        case .paired: .guidExFATAndFAT32
        case .efi: .guidEFIAndExFAT
        }
        let efi = layout.hasEFISystemPartition, paired = layout.hasSecondVolume
        let fourKiB = variant == .standaloneFourKiB || variant == .guidFourKiB
        let sizeMiB: Int = switch variant {
        case .efi: 327
        case .paired: 132
        case .guidFourKiB: 66
        case .standalone, .standaloneFourKiB: 64
        }
        let size = try #require(BlankDiskImageOptions.Size(rawValue: sizeMiB))
        let options = BlankDiskImageOptions(layout: layout, size: size,
            volumeLabel: efi ? "SYSTEM" : "旅行", secondVolumeLabel: efi ? "旅行" : "COMPAT",
            firstVolumeSizeMiB: paired && !efi ? 65 : nil, includedFilesVolume: paired ? .exFAT : nil,
            trailingUnallocatedMiB: efi ? 2 : 0, logicalSectorSize: fourKiB ? .fourKiB : .bytes512)
        if efi {
            let wrong = BlankDiskImageOptions(layout: layout, size: options.size, includedFilesVolume: .fat32)
            await #expect(throws: FileOperationFailure.invalidRequest) {
                try await engine.prepareBlankDiskImage(wrong, named: "Unwanted.img", in: directory,
                    observing: selection, including: inputs, chosenCloudRoots: [])
            }
        }
        let plan = try await engine.prepareBlankDiskImage(options, named: paired ? "Paired.vhd" : "Portable.img", in: directory,
            observing: selection, including: inputs, chosenCloudRoots: [])
        let result = await engine.performReceivedFile(plan)
        #expect(result.result.disposition == .succeeded, Comment(rawValue: String(describing: result.result.items.map(\.status))))
        let entries = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
        let output = try #require(entries.first { $0.url == plan.destination })
        let report = try await RawDiskImageLayout.inspect(output, excluding: [])
        #expect(report.scheme == (paired || variant == .guidFourKiB ? .guid : .volumeOnly))
        #expect(report.logicalSectorBytes == (fourKiB ? 4_096 : 512))
        let data = try #require(efi ? report.partitions.last : report.partitions.first)
        #expect(data.exFATBootRecord?.rootMetadata?.volumeLabel == "旅行")
        let contents = try Self.readPopulatedExFAT(at: plan.destination, offset: data.bytes.lowerBound)
        #expect(contents.rootClusters == 2 && contents.files == Dictionary(uniqueKeysWithValues: expected))
        if efi {
            let system = try #require(report.partitions.first)
            #expect(system.kind == .efi && system.bytes.count == 260 << 20 && system.bytes.upperBound == data.bytes.lowerBound)
            let free = try Self.checkImagesFAT32Headers(at: plan.destination, sector: system.bytes.lowerBound / 512,
                label: "SYSTEM", efi: true)
            #expect(system.fat32BootRecord?.allocation == .init(freeBytes: free, badClusters: 0, checkedMirror: true))
            #expect(report.guidUnallocatedRanges?.last?.count == 2 << 20)
        } else if paired {
            let second = try #require(report.partitions.last)
            let untouched = try Self.readPopulatedFAT(at: plan.destination, offset: second.bytes.lowerBound)
            #expect(untouched.files.isEmpty)
        }
        let undone = await RecoverableFileOperations(journalDirectory: journal).undo(recordID: try #require(result.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
        for (name, data) in expected { #expect(try Data(contentsOf: directory.appendingPathComponent(name)) == data) }

        #expect(throws: FileOperationFailure.conflict) {
            try BlankDiskImageOptions.validateIncludedNames(["Résumé.txt", "Résumé.TXT"], in: .exFAT)
        }
        for name in ["AUX.data", "Trailing. ", "._Sidecar.txt"] {
            #expect(throws: FileOperationFailure.invalidRequest) { try BlankDiskImageOptions.validateIncludedNames([name], in: .exFAT) }
        }
    }

    private static func readPopulatedExFAT(at url: URL, offset: UInt64) throws -> (files: [String: Data], rootClusters: Int) {
        let image = try FileHandle(forReadingFrom: url)
        defer { try? image.close() }
        func read(_ within: UInt64, _ count: Int) throws -> Data {
            try image.seek(toOffset: offset + within)
            let data = try #require(try image.read(upToCount: count))
            try #require(data.count == count)
            return data
        }
        func value<T: FixedWidthInteger>(_ data: Data, _ start: Int, _: T.Type) -> T {
            data.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: start, as: T.self)) }
        }

        let boot = try read(0, 512)
        let sectorBytes = 1 << Int(boot[108]), clusterBytes = sectorBytes << Int(boot[109])
        let fat = UInt64(value(boot, 80, UInt32.self)) * UInt64(sectorBytes)
        let heap = UInt64(value(boot, 88, UInt32.self)) * UInt64(sectorBytes)
        let clusters = Int(value(boot, 92, UInt32.self))
        func position(_ cluster: Int) -> UInt64 { heap + UInt64(cluster - 2) * UInt64(clusterBytes) }
        var root = Data(), visited = Set<UInt32>()
        var cluster = value(boot, 96, UInt32.self)
        while cluster != UInt32.max {
            try #require(cluster >= 2 && Int(cluster) < clusters + 2 && visited.count < 8 && visited.insert(cluster).inserted)
            root.append(try read(position(Int(cluster)), clusterBytes))
            cluster = value(try read(fat + UInt64(cluster) * 4, 4), 0, UInt32.self)
        }
        try #require(root.count >= 96 && root[0] == 0x83 && root[32] == 0x81 && root[64] == 0x82)
        let bitmap = try read(position(Int(value(root, 52, UInt32.self))), Int(value(root, 56, UInt64.self)))
        let usage = (0..<clusters).reduce(0) { $0 + (bitmap[$1 / 8] & (1 << ($1 % 8)) != 0 ? 1 : 0) }
        #expect(Int(boot[112]) == usage * 100 / clusters)
        var files: [String: Data] = [:]
        var cursor = 96
        var allocated = visited.map(Int.init)
        while cursor < root.count, root[cursor] != 0 {
            let extent = (Int(root[cursor + 1]) + 1) * 32
            try #require(root[cursor] == 0x85 && extent >= 96 && cursor + extent <= root.count && root[cursor + 32] == 0xc0)
            let checksum = (0..<extent).filter { $0 != 2 && $0 != 3 }.reduce(UInt16(0)) { sum, index in
                ((sum >> 1) | (sum << 15)) &+ UInt16(root[cursor + index])
            }
            #expect(checksum == value(root, cursor + 2, UInt16.self))
            let size = Int(value(root, cursor + 56, UInt64.self))
            let first = Int(value(root, cursor + 52, UInt32.self))
            let length = Int(root[cursor + 35])
            try #require(length > 0 && extent == (2 + (length + 14) / 15) * 32)
            try #require(size >= 0 && size <= 16 << 20 && UInt64(size) == value(root, cursor + 40, UInt64.self))
            let names = (0..<length).map { index in value(root, cursor + 66 + index / 15 * 32 + index % 15 * 2, UInt16.self) }
            let name = String(decoding: names, as: UTF16.self)
            if size == 0 {
                #expect(first == 0 && root[cursor + 33] == 1)
                files[name] = Data()
            } else {
                let used = (size + clusterBytes - 1) / clusterBytes
                try #require(first >= 2 && first + used <= clusters + 2 && root[cursor + 33] == 3)
                allocated += Array(first..<(first + used))
                files[name] = try read(position(first), size)
            }
            cursor += extent
        }
        #expect(Set(allocated).count == allocated.count)
        #expect(allocated.allSatisfy { bitmap[($0 - 2) / 8] & (1 << (($0 - 2) % 8)) != 0 })
        return (files, visited.count)
    }

    @Test func refusesChangedOrMarkedFAT32ImageInputWithoutPublishing() async throws {
        let scope = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: scope) }
        let directory = scope.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let source = directory.appendingPathComponent("NOTES.TXT")
        let data = Data("Original generated content.\n".utf8)
        try data.write(to: source, options: .withoutOverwriting)
        let engine = RecoverableFileOperations(journalDirectory: scope.appendingPathComponent("History", isDirectory: true))
        let options = BlankDiskImageOptions(layout: .guidFAT32, size: try #require(.init(rawValue: 64)))

        func prepare(_ name: String, in layout: BlankDiskImageOptions = .init(layout: .guidFAT32, size: .small)) async throws
            -> ReceivedFilePlan {
            let listing = try await LocalFileSystem().boundedEntries(in: directory, within: directory).entries
            let row = try #require(listing.first { $0.url == source })
            let selected = try await engine.observeSelection([directory, source], preventingMaterialization: true)
            return try await engine.prepareBlankDiskImage(layout, named: name, in: directory,
                observing: selected, including: [row], chosenCloudRoots: [])
        }

        #expect(throws: FileOperationFailure.conflict) { try BlankDiskImageOptions.validateIncludedNames(["Résumé.txt", "Résumé.TXT"], in: .fat32) }
        for name in ["COM¹.txt", "NUL.csv", "Trailing.", "Colon:name", "Emoji 🧭.txt", "._Sidecar.txt"] {
            #expect(throws: FileOperationFailure.invalidRequest) { try BlankDiskImageOptions.validateIncludedNames([name], in: .fat32) }
        }
        await #expect(throws: FileOperationFailure.invalidRequest) {
            try await prepare("Without FAT32.img", in: .init(layout: .guidExFAT, size: .small, includedFilesVolume: .fat32))
        }
        let plan = try await prepare("Changed.img", in: options)
        let moved = directory.appendingPathComponent("Unchanged.TXT")
        try FileManager.default.moveItem(at: source, to: moved)
        try data.write(to: source, options: .withoutOverwriting)
        let changed = await engine.performReceivedFile(plan)
        #expect(changed.result.disposition == .failed && !FileManager.default.fileExists(atPath: plan.destination.path))
        let mark = Array("0081;00000000;TraverseFixture;".utf8)
        #expect(mark.withUnsafeBytes { setxattr(source.path, "com.apple.quarantine", $0.baseAddress, $0.count, 0, 0) } == 0)
        await #expect(throws: FileOperationFailure.copyMetadataMismatch) {
            try await prepare("Marked.img", in: options)
        }
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("Marked.img").path))
        #expect(try Data(contentsOf: moved) == data && Data(contentsOf: source) == data)
    }

    private static func readPopulatedFAT(at url: URL, offset: UInt64, fixedRoot: Bool = false) throws
        -> (files: [String: Data], rootClusters: Int, freeBytes: UInt64) {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        func read(_ position: UInt64, _ count: Int) throws -> Data {
            try file.seek(toOffset: position)
            let result = try #require(try file.read(upToCount: count))
            try #require(result.count == count)
            return result
        }
        func number<T: FixedWidthInteger>(_ data: Data, at byte: Int, as type: T.Type) -> T {
            data.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: byte, as: T.self)) }
        }
        let boot = try read(offset, 512)
        let sector = Int(number(boot, at: 11, as: UInt16.self))
        try #require(sector == 512 || !fixedRoot && sector == 4_096)
        let reserved = UInt64(number(boot, at: 14, as: UInt16.self)) * UInt64(sector)
        let tableBytes = (fixedRoot ? Int(number(boot, at: 22, as: UInt16.self)) : Int(number(boot, at: 36, as: UInt32.self))) * sector
        let clusterBytes = Int(boot[13]) * sector
        let rootBytes = fixedRoot ? Int(number(boot, at: 17, as: UInt16.self)) * 32 : 0
        let entryBytes = fixedRoot ? 2 : 4
        let endOfChain: UInt32 = fixedRoot ? 0xfff8 : 0x0fff_fff8
        let first = try read(offset + reserved, tableBytes)
        #expect(try read(offset + reserved + UInt64(tableBytes), tableBytes) == first)
        if !fixedRoot {
            let bootBytes = sector == 4_096 ? 3 * sector : 2 * sector
            #expect(try read(offset, bootBytes) == read(offset + UInt64(6 * sector), bootBytes))
            #expect(number(boot, at: 28, as: UInt32.self) == offset / UInt64(sector))
            if sector == 4_096 { #expect(try read(offset + UInt64(2 * sector + 510), 2) == Data([0x55, 0xaa])) }
        }
        let rootStart = offset + reserved + UInt64(tableBytes) * 2, bodyStart = rootStart + UInt64(rootBytes)
        let maximum = (Int(number(boot, at: 32, as: UInt32.self)) - Int(reserved) / sector - 2 * tableBytes / sector - rootBytes / sector)
            / (clusterBytes / sector)
        var allClusters = Set<UInt32>()
        func chain(_ start: UInt32) throws -> Data {
            var cluster = start
            var data = Data()
            while cluster < endOfChain {
                try #require(cluster >= 2 && cluster <= maximum + 1 && cluster < first.count / entryBytes
                    && allClusters.insert(cluster).inserted)
                try #require(allClusters.count < 512)
                data.append(try read(bodyStart + UInt64(cluster - 2) * UInt64(clusterBytes), clusterBytes))
                cluster = fixedRoot ? UInt32(number(first, at: Int(cluster) * 2, as: UInt16.self))
                    : number(first, at: Int(cluster) * 4, as: UInt32.self) & 0x0fff_ffff
            }
            return data
        }
        let root = try fixedRoot ? read(rootStart, rootBytes) : chain(number(boot, at: 44, as: UInt32.self))
        let rootClusters = allClusters.count
        var files: [String: Data] = [:], aliases = Set<Data>(), pending: [Data] = []
        let indexes = [1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30]
        for at in stride(from: 32, to: root.count, by: 32) {
            let row = root.subdata(in: at..<(at + 32))
            if row[0] == 0 { break }
            if row[11] == 0x0f { pending.append(row); continue }
            let alias = row.prefix(11)
            try #require(aliases.insert(alias).inserted && row[11] == 0x20)
            let name: String
            if pending.isEmpty {
                let short = String(decoding: alias.prefix(8), as: UTF8.self).trimmingCharacters(in: .whitespaces)
                let ext = String(decoding: alias.suffix(3), as: UTF8.self).trimmingCharacters(in: .whitespaces)
                name = ext.isEmpty ? short : short + "." + ext
            } else {
                let checksum = alias.reduce(UInt8(0)) { (($0 >> 1) | ($0 << 7)) &+ $1 }
                for (index, part) in pending.enumerated() {
                    let expected = UInt8(pending.count - index) | (index == 0 ? 0x40 : 0)
                    #expect(part[0] == expected && part[12] == 0 && part[13] == checksum && part[26] == 0 && part[27] == 0)
                }
                let units = pending.reversed().flatMap { part in indexes.map { number(part, at: $0, as: UInt16.self) } }
                name = String(decoding: units.prefix { $0 != 0 }, as: UTF16.self)
                pending.removeAll()
            }
            let start = UInt32(number(row, at: 20, as: UInt16.self)) << 16 | UInt32(number(row, at: 26, as: UInt16.self))
            let count = Int(number(row, at: 28, as: UInt32.self))
            if fixedRoot { #expect(row[20] == 0 && row[21] == 0) }
            let bytes = start == 0 ? Data() : try chain(start)
            try #require(count <= bytes.count && bytes.dropFirst(count).allSatisfy { $0 == 0 })
            try #require(files.updateValue(Data(bytes.prefix(count)), forKey: name) == nil)
        }
        let free = maximum - allClusters.count
        if !fixedRoot {
            let info = try read(offset + UInt64(sector), 512)
            #expect(number(info, at: 508, as: UInt32.self) == 0xaa55_0000)
            #expect(free == Int(number(info, at: 488, as: UInt32.self)))
            #expect(number(info, at: 492, as: UInt32.self) == (allClusters.max() ?? 2) + 1)
        }
        return (files, rootClusters, UInt64(free) * UInt64(clusterBytes))
    }

    @Test func readsCheckedOpticalGeometryAndPreservesAnIndependentHybridMap() throws {
        let optical = Self.iso9660Content(in: Data(count: 32 * 2_048))
        let layout = try Self.readImage(optical, checkingOpticalVolume: true)
        let expected = RawDiskImageLayout.ISO9660Volume(name: "GENERATED_DISC", blockBytes: 2_048,
            capacity: UInt64(optical.count), number: 1, volumeSetSize: 1)
        #expect(layout.scheme == .opticalDisc && layout.partitions.isEmpty && layout.opticalVolume == expected)
        #expect(layout.imageFormat == .raw && !layout.hasUnverifiedEmbeddedMap)
        let wrapped = try Self.readImage(Self.udif(optical), checkingOpticalVolume: true)
        #expect(wrapped.imageFormat == .udif && wrapped.opticalVolume == expected)
        var hybrid = Self.iso9660Content(in: Self.image(sector: 512))
        let checked = try Self.readImage(hybrid, checkingOpticalVolume: true)
        #expect(checked.scheme == .guid && checked.partitions.map(\.kind) == [.efi, .apfs] && checked.opticalVolume == expected)
        #expect(checked.diskGUID == UUID(uuidString: "00000001-0000-0000-0000-000000000000"))
        hybrid[512 + 56] ^= 1
        let partial = try Self.readImage(hybrid, checkingOpticalVolume: true)
        #expect(partial.scheme == .opticalDisc && partial.opticalVolume == expected && partial.hasUnverifiedEmbeddedMap && partial.diskGUID == nil)
    }

    @Test func refusesConflictingOpticalDescriptorsAndOutOfBoundsExtents() throws {
        let source = Self.iso9660Content(in: Data(count: 32 * 2_048))
        let primary = 17 * 2_048, terminator = 18 * 2_048
        for offset in [primary + 84, primary + 162, primary + 188, terminator, terminator + 7] {
            var corrupted = source
            corrupted[offset] ^= 1
            #expect(throws: RawDiskImageLayout.Failure.invalidLayout) {
                try Self.readImage(corrupted, checkingOpticalVolume: true)
            }
        }
        var collided = source
        Self.writeBig(UInt32(20), at: primary + 148, in: &collided)
        #expect(throws: RawDiskImageLayout.Failure.invalidLayout) { try Self.readImage(collided, checkingOpticalVolume: true) }
        var oversized = source
        Self.write(UInt32(33), at: primary + 80, in: &oversized)
        Self.writeBig(UInt32(33), at: primary + 84, in: &oversized)
        #expect(throws: RawDiskImageLayout.Failure.invalidLayout) { try Self.readImage(oversized, checkingOpticalVolume: true) }
        var twoPrimary = source
        twoPrimary.replaceSubrange((terminator + 2_048)..<(terminator + 4_096), with: source[terminator..<(terminator + 2_048)])
        twoPrimary.replaceSubrange(terminator..<(terminator + 2_048), with: source[primary..<terminator])
        #expect(try Self.readImage(twoPrimary, checkingOpticalVolume: true).opticalVolume?.name == "GENERATED_DISC")
        twoPrimary[terminator + 40] = 67
        #expect(throws: RawDiskImageLayout.Failure.invalidLayout) { try Self.readImage(twoPrimary, checkingOpticalVolume: true) }
    }

    private static func iso9660Content(in source: Data) -> Data {
        let sector = 2_048
        var image = source
        func descriptor(_ type: UInt8) -> Data {
            var bytes = Data(count: sector)
            bytes[0] = type
            bytes.replaceSubrange(1..<6, with: "CD001".utf8)
            bytes[6] = 1
            return bytes
        }
        var primary = descriptor(1)
        func both<T: FixedWidthInteger>(_ number: T, at offset: Int) {
            write(number, at: offset, in: &primary)
            writeBig(number, at: offset + MemoryLayout<T>.size, in: &primary)
        }
        primary.replaceSubrange(40..<72, with: "GENERATED_DISC".padding(toLength: 32, withPad: " ", startingAt: 0).utf8)
        both(UInt32(image.count / sector), at: 80)
        both(UInt16(1), at: 120); both(UInt16(1), at: 124); both(UInt16(sector), at: 128)
        both(UInt32(10), at: 132)
        write(UInt32(20), at: 140, in: &primary); writeBig(UInt32(21), at: 148, in: &primary)
        primary[156] = 34; primary[181] = 2; primary[188] = 1; primary[881] = 1
        both(UInt32(22), at: 158); both(UInt32(sector), at: 166); both(UInt16(1), at: 184)
        for (at, bytes) in [(16, descriptor(0)), (17, primary), (18, descriptor(255))] {
            image.replaceSubrange((at * sector)..<((at + 1) * sector), with: bytes)
        }
        return image
    }

    @Test(arguments: [512, 4_096]) func readsBothTablesAndTheCheckedAPFSContainer(sector: Int) throws {
        let data = Self.image(sector: sector)
        let layout = try Self.read(data)
        #expect(layout.byteCount == UInt64(data.count) && layout.logicalSectorBytes == sector)
        #expect(layout.scheme == .guid)
        #expect(layout.partitions.map(\.kind) == [.efi, .apfs])
        #expect(layout.partitions.map(\.id) == [1, 2])
        #expect(layout.partitions.last?.bytes == UInt64(40 * sector)..<UInt64(120 * sector))
        #expect(layout.partitions.last?.apfsHeader?.blockBytes == 4_096)
        #expect(layout.partitions.last?.apfsHeader?.capacity == 32_768)
        #expect(layout.partitions.last?.apfsHeader?.checkpoint == nil)
    }

    @Test func preservesCheckedGPTIdentityAndWithholdsMalformedNames() throws {
        let label = "Archive \u{1F9ED}"
        let data = Self.image(sector: 512, partitionName: Array(label.utf16))
        let raw = try Self.read(data), wrapped = try Self.readImage(Self.udif(data))
        let diskID = UUID(uuidString: "00000001-0000-0000-0000-000000000000")
        #expect(raw.diskGUID == diskID && wrapped.diskGUID == diskID && wrapped.partitions == raw.partitions)
        let first = try #require(raw.partitions.first?.guidEntry)
        #expect(first.name == label && first.identity == UUID(uuidString: "00000002-0000-0000-0000-000000000000"))
        #expect(first.type == UUID(uuidString: "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"))
        let invalidNames: [[UInt16]] = [[0xd800], [0x41, 0x202e, 0x42], [0x0020, 0x0020]]
        for invalid in invalidNames {
            let inspected = try Self.read(Self.image(sector: 512, partitionName: invalid))
            #expect(inspected.diskGUID == diskID && inspected.partitions.first?.guidEntry?.identity == first.identity)
            #expect(inspected.partitions.first?.guidEntry?.name == nil)
        }
    }

    @Test func checksWrappedAPFSCheckpointDescriptorsAndSkipsInconsistentCandidates() throws {
        let sector = 4_096, partition = 40 * sector
        var image = Self.image(sector: sector)
        var primary = image.subdata(in: partition..<(partition + sector))
        Self.write(UInt64(9), at: 16, in: &primary)
        Self.write(UInt64(24), at: 40, in: &primary)
        Self.write(UInt64(2), at: 64, in: &primary)
        primary[72] = 1
        Self.write(UInt32(20), at: 104, in: &primary)
        Self.write(UInt64(1), at: 112, in: &primary)
        func header(transaction: UInt64, start: UInt32, next: UInt32, volumes: Int) -> Data {
            var result = primary
            Self.write(transaction, at: 16, in: &result)
            Self.write(next, at: 128, in: &result)
            Self.write(start, at: 136, in: &result)
            Self.write(UInt32(2), at: 140, in: &result)
            Self.write(UInt32(3), at: 180, in: &result)
            for index in 0..<volumes { Self.write(UInt64(1024 + index), at: 184 + 8 * index, in: &result) }
            return result
        }
        func map(transaction: UInt64, address: UInt64) -> Data {
            var bytes = Data(count: sector)
            Self.write(address, at: 8, in: &bytes)
            Self.write(transaction, at: 16, in: &bytes)
            Self.write(UInt32(0x4000_000c), at: 24, in: &bytes)
            Self.write(UInt32(1), at: 32, in: &bytes)
            Self.write(UInt32(1), at: 36, in: &bytes)
            return bytes
        }
        let blocks = [0: primary, 1: header(transaction: 12, start: 19, next: 1, volumes: 2),
            2: map(transaction: 10, address: 2), 3: header(transaction: 10, start: 1, next: 3, volumes: 1),
            4: map(transaction: 14, address: 4), 5: header(transaction: 13, start: 3, next: 5, volumes: 3),
            20: map(transaction: 12, address: 20)]
        for (index, body) in blocks {
            let offset = partition + index * sector
            image.replaceSubrange(offset..<(offset + sector), with: Self.sealedAPFSBlock(body))
        }
        #expect(try Self.read(image).partitions.last?.apfsHeader?.checkpoint == .init(transaction: 12, volumeReferences: 2))
        #expect(try Self.readImage(Self.udif(image)).partitions.last?.apfsHeader?.checkpoint == .init(transaction: 12, volumeReferences: 2))
        image[partition + 20 * sector + 48] ^= 1
        #expect(try Self.read(image).partitions.last?.apfsHeader?.checkpoint == .init(transaction: 10, volumeReferences: 1))

        Self.write(UInt32(0x8000_0014), at: 104, in: &primary)
        image.replaceSubrange(partition..<(partition + sector), with: Self.sealedAPFSBlock(primary))
        let unsupported = try Self.read(image).partitions.last?.apfsHeader
        #expect(unsupported?.capacity == 24 * UInt64(sector) && unsupported?.checkpoint == nil)
    }

    @Test func refusesCorruptOrOverlappingPartitionsAndWithholdsBadAPFSHeader() throws {
        var badHeader = Self.image(sector: 512)
        badHeader[512 + 56] ^= 1
        #expect(throws: RawDiskImageLayout.Failure.guidCheck(.primary)) { try Self.read(badHeader) }

        var badBackup = Self.image(sector: 512)
        badBackup[126 * 512 + 76] ^= 1
        #expect(throws: RawDiskImageLayout.Failure.guidCheck(.backup)) { try Self.read(badBackup) }
        #expect(throws: RawDiskImageLayout.Failure.invalidLayout) { try Self.read(Self.image(sector: 512, overlapping: true)) }

        var badAPFS = Self.image(sector: 512)
        badAPFS[40 * 512 + 57] ^= 1
        let layout = try Self.read(badAPFS)
        #expect(layout.partitions.last?.kind == .apfs && layout.partitions.last?.apfsHeader == nil)
        #expect(throws: RawDiskImageLayout.Failure.unsupported) { try Self.read(Data(count: 65_536)) }
    }

    @Test func distinguishesMissingPrimaryAndCheckedButConflictingGUIDCopies() throws {
        let sector = 4_096
        let data = Self.image(sector: sector)
        let alternate = data.count - sector

        var missing = data
        missing[sector] = 0
        #expect(throws: RawDiskImageLayout.Failure.guidCheck(.primary)) { try Self.read(missing) }
        let wrapped = try Self.udif(missing)
        #expect(throws: RawDiskImageLayout.Failure.guidCheck(.primary)) { try Self.readImage(wrapped) }

        var conflicting = data
        var header = data.subdata(in: alternate..<(alternate + 92))
        header[56] ^= 16
        Self.write(UInt32(0), at: 16, in: &header)
        let checksum = header.withUnsafeBytes {
            UInt32(truncatingIfNeeded: zlib.crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count)))
        }
        Self.write(checksum, at: 16, in: &header)
        conflicting.replaceSubrange(alternate..<(alternate + header.count), with: header)
        #expect(throws: RawDiskImageLayout.Failure.guidCheck(.conflictingCopies)) { try Self.read(conflicting) }

        var malformedProtection = data
        malformedProtection[454] = 2
        #expect(throws: RawDiskImageLayout.Failure.guidCheck(.protectiveMBR)) { try Self.read(malformedProtection) }
    }

    @Test func readsTheNewestAPFSVolumeHeadersInAnImageWithoutMounting() throws {
        let bytes = Self.apfsVolumeImage()
        let standalone = try Self.read(bytes)
        func uuid(_ byte: UInt8) -> UUID { .init(uuid: (byte, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)) }
        let allocationUnit: UInt64 = 4_096
        let expected: [RawDiskImageLayout.Container.Volume] = [
            .init(id: 0, name: "Checked Volume", uuid: uuid(2), role: .system, volumeGroup: uuid(8), caseSensitive: false,
                encryptionFlags: nil, reportedFiles: 11, reportedSnapshots: 2,
                space: .init(allocatedBytes: 7 * allocationUnit, reserveBytes: 3 * allocationUnit, quotaBytes: 12 * allocationUnit)),
            .init(id: 2, name: "Other Volume", uuid: uuid(3), role: .data, volumeGroup: uuid(8), caseSensitive: true,
                  encryptionFlags: nil, reportedFiles: 3, reportedSnapshots: 0,
                  space: .init(allocatedBytes: 5 * allocationUnit, reserveBytes: 0, quotaBytes: 0))
        ]
        #expect(standalone.scheme == .volumeOnly && standalone.logicalSectorBytes == nil)
        let header = try #require(standalone.partitions.first?.apfsHeader)
        #expect(header.capacity == UInt64(bytes.count) && header.volumes == expected && header.uuid == uuid(1))
        #expect(header.checkpoint == .init(transaction: 10, volumeReferences: 2))

        let sector = 4_096, start = 40 * sector
        var guid = Self.image(sector: sector)
        guid.replaceSubrange(start..<(start + bytes.count), with: bytes)
        let disk = try Self.read(guid)
        #expect(disk.scheme == .guid && disk.partitions.last?.apfsHeader?.volumes == expected)
        let wrapped = try Self.readImage(Self.udif(bytes))
        #expect(wrapped.imageFormat == .udif && wrapped.partitions.first?.apfsHeader == header)

        for (offset, number) in [(72, 15), (80, 2), (88, 33)] {
            var invalid = bytes
            let extent = (11 * 4_096)..<(12 * 4_096)
            var volume = invalid.subdata(in: extent)
            Self.write(UInt64(number), at: offset, in: &volume)
            invalid.replaceSubrange(extent, with: Self.sealedAPFSBlock(volume))
            let volumes = try #require(try Self.read(invalid).partitions.first?.apfsHeader?.volumes)
            #expect(volumes[0].space == nil && volumes[0].uuid == uuid(2) && volumes[1] == expected[1])
        }
        let firstVolume = (11 * 4_096)..<(12 * 4_096)
        let unprovenGroups: [(UInt64, UInt8, UInt16, RawDiskImageLayout.Container.Volume.Role)] = [
            (0, 8, 1, .system), (16, 0, 64, .data), (16, 8, 0x61, .unrecognized(0x61)), (16, 8, 4, .recovery)
        ]
        for (features, groupByte, code, role) in unprovenGroups {
            var invalid = bytes
            var volume = invalid.subdata(in: firstVolume)
            Self.write(features, at: 40, in: &volume)
            Self.write(code, at: 964, in: &volume)
            volume[1_008] = groupByte
            invalid.replaceSubrange(firstVolume, with: Self.sealedAPFSBlock(volume))
            let details = try #require(try Self.read(invalid).partitions.first?.apfsHeader?.volumes)
            #expect(details[0].role == role && details[0].volumeGroup == nil && details[1] == expected[1])
        }

        let variants: [(UInt64, RawDiskImageLayout.Container.Volume.EncryptionFlags?)] = [
            (0x11, .unencrypted), (0x08, .volumeKey), (0x09, .inconsistent), (0x20, nil)
        ]
        for (flags, expectedEncryption) in variants {
            var updated = bytes
            var volume = bytes.subdata(in: firstVolume)
            Self.write(flags, at: 264, in: &volume)
            updated.replaceSubrange(firstVolume, with: Self.sealedAPFSBlock(volume))
            let details = try #require(try Self.read(updated).partitions.first?.apfsHeader?.volumes)
            #expect(details[0].encryptionFlags == expectedEncryption && details[1] == expected[1])
        }
        var unchecked = bytes
        unchecked[firstVolume.lowerBound + 264] = 1
        #expect(try Self.read(unchecked).partitions.first?.apfsHeader?.volumes == nil)
    }

    @Test func withholdsAPFSVolumeDetailsForUnprovenMapsAndSlots() throws {
        let block = 4_096
        let original = Self.apfsVolumeImage()
        // Recompute the checksum for each semantically invalid object.
        for (index, offset, byte) in [(8, 72, 1), (9, 32, 5), (9, 60, 64), (9, 4_024, 1), (11, 36, 6)] {
            var broken = original
            let bounds = (index * block)..<((index + 1) * block)
            var part = broken.subdata(in: bounds)
            part[offset] = UInt8(byte)
            broken.replaceSubrange(bounds, with: Self.sealedAPFSBlock(part))
            let header = try #require(try Self.read(broken).partitions.first?.apfsHeader)
            #expect(header.checkpoint?.volumeReferences == 2)
            #expect(header.volumes == nil)
        }
        var badChecksum = original
        badChecksum[11 * block + 755] ^= 1
        #expect(try Self.read(badChecksum).partitions.first?.apfsHeader?.volumes == nil)
        var truncated = original
        truncated.removeLast(block)
        #expect(throws: RawDiskImageLayout.Failure.invalidLayout) { try Self.read(truncated) }
    }

    @Test func resolvesLatestVolumeVersionsAcrossIndexedAPFSLeaves() throws {
        let original = try #require(Self.read(Self.apfsVolumeImage()).partitions.first?.apfsHeader)
        let indexed = Self.apfsImageWithIndexedMap()
        let report = try Self.read(indexed)
        #expect(report.partitions.first?.apfsHeader == original)
        #expect(try Self.readImage(Self.udif(indexed)).partitions.first?.apfsHeader == original)
    }

    @Test func retainsCheckpointFactsWhenAnIndexedAPFSMapCannotBeProven() throws {
        let block = 4_096, original = Self.apfsImageWithIndexedMap()
        let mutations: [(Int, Int, UInt8)] = [
            (9, 4_048, 9),       // A branch references its own block.
            (9, 4_080, 4),       // The leaf record total disagrees with the tree.
            (9, 4_088, 65),      // The declared node total exceeds the reader budget.
            (13, 34, 2),         // The child is at the wrong level.
            (13, 4_080, 14),     // Two separators refer to the same child block.
            (14, 72, 3),         // The child's first key differs from its separator.
            (15, 16, 11),        // The child version is newer than its parent.
            (15, 4_080, 1),      // The latest mapping was deleted, without falling back.
            (16, 4_088, 32),     // The child block is just outside the container.
        ]
        for (index, offset, value) in mutations {
            var broken = original
            let range = (index * block)..<((index + 1) * block)
            var node = broken.subdata(in: range)
            node[offset] = value
            broken.replaceSubrange(range, with: Self.sealedAPFSBlock(node))
            let facts = try #require(Self.read(broken).partitions.first?.apfsHeader)
            #expect(facts.checkpoint == .init(transaction: 10, volumeReferences: 2))
            #expect(facts.volumes == nil)
        }
    }

    @Test(arguments: [512, 4_096]) func readsMBRPrimaryPartitionsAndFAT32Geometry(sector: Int) throws {
        let (size, mbr, boot) = Self.fatImage(sector: sector)
        let layout = try Self.readSparse(size: size, sectors: [0: mbr, UInt64(32 * sector): boot])
        #expect(layout.scheme == .masterBootRecord && layout.logicalSectorBytes == sector)
        #expect(layout.partitions.map(\.kind) == [.fat32, .other])
        #expect(layout.partitions.first?.bytes == UInt64(32 * sector)..<UInt64(70_032 * sector))
        #expect(layout.partitions.first?.fat32BootRecord?.clusterBytes == sector)
        #expect(layout.partitions.first?.fat32BootRecord?.capacity == UInt64(70_000 * sector))
        #expect(layout.partitions.last?.fat32BootRecord == nil)
        #expect(layout.primaryMBRUnallocatedRanges == [UInt64(sector)..<UInt64(32 * sector)])
        let tail = try Self.readSparse(size: size + UInt64(sector), sectors: [0: mbr, UInt64(32 * sector): boot])
        #expect(tail.primaryMBRUnallocatedRanges == [UInt64(sector)..<UInt64(32 * sector), size..<(size + UInt64(sector))])
        #expect(throws: RawDiskImageLayout.Failure.invalidLayout) {
            try Self.readSparse(size: size + 3, sectors: [0: mbr, UInt64(32 * sector): boot])
        }
    }

    @Test(arguments: [512, 4_096]) func checksBoundedLogicalMBRChainsAndKeepsIndependentPrimaryFacts(sector: Int) throws {
        let (_, primary, boot) = Self.fatImage(sector: sector)
        var table = primary
        let start: UInt32 = 70_100, next: UInt32 = 80_000, span: UInt32 = 180_000
        func bytes(_ lba: UInt32) -> UInt64 { UInt64(lba) * UInt64(sector) }
        table[466] = 0x0f
        Self.write(start, at: 470, in: &table)
        Self.write(span, at: 474, in: &table)
        func record(next: UInt32? = nil) -> Data {
            var row = Data(count: 512)
            row[450] = 0x0c; row[510] = 0x55; row[511] = 0xaa
            Self.write(UInt32(32), at: 454, in: &row)
            Self.write(UInt32(70_000), at: 458, in: &row)
            if let next {
                row[466] = 0x0f
                Self.write(next, at: 470, in: &row)
                Self.write(UInt32(75_000), at: 474, in: &row)
            }
            return row
        }
        var entries: [UInt64: Data] = [0: table, bytes(32): boot, bytes(start): record(next: next),
            bytes(start + 32): boot, bytes(start + next): record(), bytes(start + next + 32): boot]
        let size = bytes(start + span)
        let verified = try Self.readSparse(size: size, sectors: entries)
        #expect(verified.scheme == .masterBootRecord && verified.logicalSectorBytes == sector && !verified.hasUnverifiedExtendedPartition)
        #expect(verified.partitions.map(\.id) == [1, 5, 6] && verified.partitions.allSatisfy { $0.fat32BootRecord != nil })
        #expect(verified.primaryMBRUnallocatedRanges == nil)
        #expect(verified.extendedMBRContainer?.primarySlot == 2)
        #expect(verified.extendedMBRContainer?.bytes == bytes(start)..<size)
        #expect(verified.extendedMBROutsideUnallocatedRanges == [bytes(1)..<bytes(32), bytes(70_032)..<bytes(start)])
        #expect(verified.partitions[2].bytes == bytes(start + next + 32)..<bytes(start + next + 70_032))
        let withTail = try Self.readSparse(size: size + bytes(1), sectors: entries)
        #expect(withTail.extendedMBROutsideUnallocatedRanges == [bytes(1)..<bytes(32), bytes(70_032)..<bytes(start), size..<(size + bytes(1))])
        #expect(throws: RawDiskImageLayout.Failure.unsupported) {
            try RawDiskImageLayout.checkedPartitionTable(byteCount: size) { offset, count in
                entries[offset].map { Data($0.prefix(count)) } ?? Data(count: count)
            }
        }

        var loop = record(next: next), overlaps = record(next: next), outside = record(next: next)
        Self.write(UInt32(90_000), at: 458, in: &overlaps)
        Self.write(span, at: 470, in: &outside)
        for (position, malformed) in [(start + next, loop), (start, overlaps), (start, outside)] {
            var damaged = entries
            damaged[bytes(position)] = malformed
            let report = try Self.readSparse(size: size, sectors: damaged)
            #expect(report.hasUnverifiedExtendedPartition && report.partitions.map(\.id) == [1, 2])
            #expect(report.primaryMBRUnallocatedRanges == nil)
            #expect(report.extendedMBRContainer == nil && report.extendedMBROutsideUnallocatedRanges == nil)
            #expect(report.partitions.first?.fat32BootRecord == verified.partitions.first?.fat32BootRecord)
            #expect(report.partitions.last?.fat32BootRecord == nil)
        }
        table.replaceSubrange(446..<462, with: Data(count: 16))
        entries[0] = table
        let logicalOnly = try Self.readSparse(size: size, sectors: entries)
        #expect(logicalOnly.partitions.map(\.id) == [5, 6])
        #expect(logicalOnly.extendedMBRContainer == verified.extendedMBRContainer)
        #expect(logicalOnly.extendedMBROutsideUnallocatedRanges == [bytes(1)..<bytes(start)])
        loop[510] = 0
        entries[bytes(start + next)] = loop
        #expect(throws: RawDiskImageLayout.Failure.invalidLayout) { try Self.readSparse(size: size, sectors: entries) }
    }

    @Test func countsCleanFAT32EntriesAndKeepsGeometryWhenTheTableIsUnproven() throws {
        let sector = 512
        let (size, mbr, unmarked) = Self.fatImage(sector: sector)
        var boot = unmarked
        boot[21] = 0xf8
        let start: UInt64 = 32 * 512, firstFAT = start + 32 * 512, mirror = firstFAT + 600 * 512
        let clusters = 70_000 - 32 - 1_200
        var table = Data(count: (clusters + 2) * 4)
        Self.write(UInt32(0x0fff_fff8), at: 0, in: &table)
        Self.write(UInt32(0x0fff_ffff), at: 4, in: &table)
        Self.write(UInt32(0x0fff_ffff), at: 8, in: &table)
        Self.write(UInt32(0x0fff_fff7), at: 12, in: &table)
        Self.write(UInt32(0x0fff_ffff), at: 16, in: &table)
        var reservedBitsDiffer = table
        Self.write(UInt32(0x7000_0000), at: 20, in: &reservedBitsDiffer)
        func inspect(_ boot: Data, primary: Data, secondary: Data, unsupported: Bool = false) throws -> RawDiskImageLayout.FAT32BootRecord {
            let report = try RawDiskImageLayout.readLayout(byteCount: size) { at, count in
                if at == 0 { return mbr }
                if at == start { return boot }
                if at >= firstFAT, at < firstFAT + UInt64(primary.count) {
                    if unsupported { throw RawDiskImageLayout.Failure.unsupportedImageEncoding }
                    let offset = Int(at - firstFAT)
                    return primary.subdata(in: offset..<offset + count)
                }
                if at >= mirror, at < mirror + UInt64(secondary.count) {
                    let offset = Int(at - mirror)
                    return secondary.subdata(in: offset..<offset + count)
                }
                return Data(count: count)
            }
            return try #require(report.partitions.first?.fat32BootRecord)
        }
        let good = try inspect(boot, primary: table, secondary: reservedBitsDiffer)
        #expect(good.allocation == .init(freeBytes: UInt64((clusters - 3) * sector), badClusters: 1, checkedMirror: true))
        var mismatch = table
        Self.write(UInt32(0x0fff_ffff), at: 20, in: &mismatch)
        #expect(try inspect(boot, primary: table, secondary: mismatch).allocationCheck == .failure(.disagreeingCopies))
        var active = boot
        Self.write(UInt16(0x81), at: 40, in: &active)
        #expect(try inspect(active, primary: mismatch, secondary: table).allocation
            == .init(freeBytes: UInt64((clusters - 3) * sector), badClusters: 1, checkedMirror: false))
        let invalidEntries: [(Int, UInt32)] = [(4, 0x07ff_ffff), (4, 0x0bff_ffff), (8, 0), (16, 0x0fff_fff0)]
        for (offset, value) in invalidEntries {
            var invalid = table
            Self.write(value, at: offset, in: &invalid)
            let checked = try inspect(boot, primary: invalid, secondary: invalid)
            #expect(checked.capacity == good.capacity && checked.allocationCheck == .failure(.unverifiedEntries))
        }
        let unavailable = try inspect(boot, primary: table, secondary: table, unsupported: true)
        #expect(unavailable.capacity == good.capacity && unavailable.allocationCheck == .failure(.unavailable))

        let sectors: UInt32 = 300_000
        var largerMap = mbr, largerBoot = boot
        Self.write(sectors, at: 458, in: &largerMap)
        Self.write(sectors + 32, at: 470, in: &largerMap)
        Self.write(sectors, at: 32, in: &largerBoot)
        Self.write(UInt32(2_400), at: 36, in: &largerBoot)
        let larger = try RawDiskImageLayout.readLayout(byteCount: UInt64(sectors + 96) * 512) { at, count in
            if at == 0 { return largerMap }
            if at == start { return largerBoot }
            if (firstFAT..<firstFAT + 4_800 * 512).contains(at) {
                Issue.record("The inspection limit should stop before allocation-table reads.")
            }
            return Data(count: count)
        }
        #expect(larger.partitions.first?.fat32BootRecord?.capacity == UInt64(sectors) * 512)
        #expect(larger.partitions.first?.fat32BootRecord?.allocationCheck == .failure(.inspectionLimit))
    }

    @Test func checksTheExFATLabelBitmapAndCaseTableWithoutReadingFiles() throws {
        let sector = 512, unit = 4 * sector
        let (size, mbr, primary, backup) = Self.exFATImage(sector: sector)
        let start = 32 * sector, fat = (32 + 24) * sector, heap = (32 + 128) * sector
        var boot = primary
        boot[106] = 0
        var root = Data(count: unit), bitmap = Data(count: 124)
        let word = [UInt16.max, 97] + Array(UInt16(65)...UInt16(90)) + [UInt16.max, 65_413]
        var upcase = Data(count: word.count * 2)
        for (index, unit) in word.enumerated() { Self.write(unit, at: index * 2, in: &upcase) }
        bitmap[0] = 7
        root[0] = 0x83; root[1] = 5
        for (index, character) in "Proof".utf16.enumerated() { Self.write(character, at: 2 + index * 2, in: &root) }
        root[32] = 0x81; root[64] = 0x82
        Self.write(UInt32(3), at: 52, in: &root); Self.write(UInt64(bitmap.count), at: 56, in: &root)
        Self.write(UInt32(4), at: 84, in: &root); Self.write(UInt64(upcase.count), at: 88, in: &root)
        let checksum = upcase.reduce(UInt32.zero) { $0.rotateRightOne &+ UInt32($1) }
        Self.write(checksum, at: 68, in: &root)
        let offsets = [start, start + 12 * sector, heap, heap + unit, heap + 2 * unit].map(UInt64.init)
        var extents: [UInt64: Data] = [0: mbr]
        for (offset, data) in zip(offsets, [boot, backup, root, bitmap, upcase]) { extents[offset] = data }
        for cluster in 2...4 { extents[UInt64(fat + cluster * 4)] = Data(repeating: 255, count: 4) }
        let result = try #require(Self.readSparse(size: size, sectors: extents).partitions.first?.exFATBootRecord)
        #expect(result.rootMetadata == .init(volumeLabel: "Proof", allocatedClusters: 3,
            freeBytes: 989 * UInt64(unit)))

        // All mutations are outside the boot regions. Their verified facts survive.
        let mutations: [(UInt64, Int, UInt8)] = [
            (UInt64(fat + 8), 0, 2),                   // invalid root link
            (UInt64(heap), 52, 2),                     // the bitmap overlaps the root
            (UInt64(heap + unit), 0, 3),               // the up-case table is marked free
            (UInt64(heap + 2 * unit), 9, 255),          // the up-case checksum disagrees
            (UInt64(heap), 1, 12),                     // unsupported label length
        ]
        for (address, offset, byte) in mutations {
            var invalid = extents
            invalid[address]?[offset] = byte
            let checked = try #require(Self.readSparse(size: size, sectors: invalid).partitions.first?.exFATBootRecord)
            #expect(checked.capacity == result.capacity && checked.rootMetadata == nil)
        }
    }

    @Test func refusesClaimedFAT32WithBadGeometryOrAmbiguousLayout() throws {
        let (size, mbr, boot) = Self.fatImage(sector: 512)
        var invalid = boot
        Self.write(UInt32(2), at: 36, in: &invalid)
        #expect(throws: RawDiskImageLayout.Failure.invalidLayout) {
            try Self.readSparse(size: size, sectors: [0: mbr, 32 * 512: invalid])
        }
        var overlap = mbr
        Self.write(UInt32(35), at: 470, in: &overlap)
        #expect(throws: RawDiskImageLayout.Failure.invalidLayout) {
            try Self.readSparse(size: size, sectors: [0: overlap, 32 * 512: boot])
        }
        let (larger, _, largeBoot) = Self.fatImage(sector: 4_096)
        #expect(throws: RawDiskImageLayout.Failure.invalidLayout) {
            try Self.readSparse(size: larger, sectors: [0: mbr, 32 * 512: boot, 32 * 4_096: largeBoot])
        }
    }

    @Test(arguments: [512, 1_024, 2_048, 4_096]) func readsExFATBootRegions(sector: Int) throws {
        let (size, mbr, main, backup) = Self.exFATImage(sector: sector)
        let layout = try Self.readSparse(size: size, sectors: [0: mbr, UInt64(32 * sector): main, UInt64(44 * sector): backup])
        #expect(layout.scheme == .masterBootRecord && layout.logicalSectorBytes == sector)
        #expect(layout.partitions.first?.kind == .basicData)
        #expect(layout.partitions.first?.exFATBootRecord == .init(clusterBytes: 4 * sector, capacity: UInt64(4_096 * sector),
            markedDirty: true, reportsMediaFailure: true))
        #expect(layout.partitions.first?.fat32BootRecord == nil)
    }

    @Test func withholdsExFATForInconsistentBoundsOrBootCopies() throws {
        let (size, mbr, main, backup) = Self.exFATImage(sector: 512)
        var badChecksum = backup
        badChecksum[badChecksum.count - 1] ^= 1
        var mismatchedGeometry = backup
        Self.write(UInt32(3), at: 96, in: &mismatchedGeometry)
        Self.sealExFAT(&mismatchedGeometry, sector: 512)
        for invalid in [badChecksum, mismatchedGeometry, Data(count: backup.count)] {
            #expect(throws: RawDiskImageLayout.Failure.unsupported) {
                try Self.readSparse(size: size, sectors: [0: mbr, 32 * 512: main, 44 * 512: invalid])
            }
        }
        var smallerPartition = mbr
        Self.write(UInt32(4_095), at: 458, in: &smallerPartition)
        #expect(throws: RawDiskImageLayout.Failure.unsupported) {
            try Self.readSparse(size: size, sectors: [0: smallerPartition, 32 * 512: main, 44 * 512: backup])
        }
    }

    @Test(arguments: [512, 4_096]) func checksNTFSInCompleteImagesAndPartitions(sector: Int) throws {
        let volumeSectors = 80
        let start = UInt64(32 * sector), size = UInt64(volumeSectors * sector)
        let boot = Self.ntfsBoot(sector: sector, volumeSectors: volumeSectors)
        let expected = RawDiskImageLayout.NTFSBootRecord(clusterBytes: 8 * sector,
            fileRecordBytes: 1_024, indexRecordBytes: 4_096, capacity: size)
        let standalone = try Self.readSparse(size: size, sectors: [0: boot, size - UInt64(sector): boot])
        #expect(standalone.scheme == .volumeOnly && standalone.logicalSectorBytes == sector)
        #expect(standalone.partitions.first?.kind == .ntfs && standalone.partitions.first?.ntfsBootRecord == expected)

        var mbr = Data(count: 512)
        mbr[450] = 0x07; mbr[510] = 0x55; mbr[511] = 0xaa
        Self.write(UInt32(32), at: 454, in: &mbr)
        Self.write(UInt32(volumeSectors), at: 458, in: &mbr)
        let wrapped = try Self.readSparse(size: start + size, sectors: [0: mbr, start: boot, start + size - 512: boot])
        #expect(wrapped.scheme == .masterBootRecord && wrapped.logicalSectorBytes == sector)
        #expect(wrapped.partitions.first?.kind == .basicData && wrapped.partitions.first?.ntfsBootRecord == expected)

        var guid = Self.image(sector: sector, microsoft: true)
        guid.replaceSubrange((40 * sector)..<(40 * sector + 512), with: boot)
        guid.replaceSubrange((119 * sector)..<(119 * sector + 512), with: boot)
        let partitioned = try Self.read(guid)
        #expect(partitioned.scheme == .guid && partitioned.partitions.last?.ntfsBootRecord == expected)
        guid[119 * sector + 72] ^= 1
        #expect(try Self.read(guid).partitions.last?.ntfsBootRecord == nil)
    }

    enum NTFSWrapCase: CaseIterable, Sendable { case checked, foreignOffset, dirty, differentBoot }

    @Test(arguments: NTFSWrapCase.allCases)
    func wrapsAStandaloneNTFSVolumeWithoutChangingAnyVolumeBytes(_ mode: NTFSWrapCase) async throws {
        let sector = 512, sectors = 4_096
        var bytes = Data(count: sector * sectors)
        var boot = Self.ntfsBoot(sector: sector, volumeSectors: sectors)
        if mode == .foreignOffset { Self.write(UInt32(2_048), at: 28, in: &boot) }
        bytes.replaceSubrange(0..<sector, with: boot)
        bytes.replaceSubrange((bytes.count - sector)..<bytes.count, with: boot)
        if mode == .differentBoot { bytes[bytes.count - sector + 130] ^= 1 }
        let table = Self.ntfsFileRecord(0, name: "$MFT", streamCluster: 2)
        let metadata = Self.ntfsFileRecord(3, name: "$Volume", label: "Standalone", dirty: mode == .dirty)
        for (offset, record) in [(8_192, table), (11_264, metadata), (15_360, metadata), (160_000, Data([47, 19]))] {
            bytes.replaceSubrange(offset..<(offset + record.count), with: record)
        }
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("Volume.img")
        try bytes.write(to: input, options: .withoutOverwriting)
        let rows = try await LocalFileSystem().boundedEntries(in: root, within: root).entries
        let row = try #require(rows.first { $0.url == input })
        let source = try await RawDiskImageLayout.inspect(row, excluding: [])
        #expect(source.scheme == .volumeOnly && source.partitions.first?.ntfsBootRecord?.volumeMetadata?.label == "Standalone")
        guard mode == .checked else {
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
                _ = try await RawDiskImageLayout.inspectVolumeGUIDCopy(row, excluding: [])
            }
            return
        }
        let offer = try await RawDiskImageLayout.inspectVolumeGUIDCopy(row, excluding: [])
        #expect(offer.filesystem == "NTFS" && offer.logicalSectorBytes == 512 && !offer.adjustsBootOffsets)
        let history = root.appendingPathComponent("History")
        let engine = RecoverableFileOperations(journalDirectory: history)
        let selection = try await engine.observeSelection([root, input], preventingMaterialization: true)
        let plan = try await offer.prepareCopy(of: row, named: "GUID Data.img", observing: selection, excluding: [], using: engine)
        let result = await engine.performReceivedFile(plan)
        try #require(result.result.disposition == .succeeded)
        let output = try Data(contentsOf: plan.destination)
        let wrapped = try Self.read(output)
        let partition = try #require(wrapped.partitions.first)
        #expect(wrapped.scheme == .guid && wrapped.diskGUID != nil && wrapped.partitions.count == 1)
        #expect(partition.kind == .basicData && partition.ntfsBootRecord == source.partitions.first?.ntfsBootRecord)
        let start = 1 << 20
        #expect(partition.bytes == UInt64(start)..<UInt64(start + bytes.count) && output[start..<(start + bytes.count)] == bytes)
        let undone = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(result.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
        #expect(try Data(contentsOf: input) == bytes)
    }

    enum NTFSLabelCopyCase: CaseIterable, Sendable {
        case matching, differentMirror, dirty, mbr, mbrZero, guid, foreignOffset, mbrVHD, guidVHD, invalidVHD
        case mbrVHDX, guidVHDX, mbrQCOW2, guidQCOW2, guidDMG
    }

    @Test(arguments: NTFSLabelCopyCase.allCases)
    func renamesOnlyMatchingVolumeRecordsInANewNTFSImage(_ mode: NTFSLabelCopyCase) async throws {
        let sector = 512, sectors = 4_096
        let firstAttributes = 376 // The volume label straddles the first sector trailer.
        let oldName = "Before Label", newName = "New Data 🧭"
        let fixedVHD = mode == .mbrVHD || mode == .guidVHD || mode == .invalidVHD
        let fixedVHDX = mode == .mbrVHDX || mode == .guidVHDX
        let qcow2 = mode == .mbrQCOW2 || mode == .guidQCOW2
        let guid = [.guid, .guidVHD, .guidVHDX, .guidQCOW2, .guidDMG].contains(mode)
        let partitioned = fixedVHD || fixedVHDX || qcow2 || guid || mode == .mbr || mode == .mbrZero || mode == .foreignOffset
        let firstSector = partitioned ? 2_048 : 0, start = firstSector * sector, length = sector * sectors
        let scheme: RawDiskImageLayout.Scheme = guid ? .guid : partitioned ? .masterBootRecord : .volumeOnly
        var image = guid
            ? Self.image(sector: sector, microsoft: true, fullGUIDTable: true,
                secondPartitionLBAs: firstSector..<(firstSector + sectors), diskSectors: 16_384)
            : Data(count: start + length)
        if scheme == .masterBootRecord {
            image[450] = 0x07; image[510] = 0x55; image[511] = 0xaa
            Self.write(UInt32(firstSector), at: 454, in: &image)
            Self.write(UInt32(sectors), at: 458, in: &image)
        }
        var boot = Self.ntfsBoot(sector: sector, volumeSectors: sectors)
        let hidden = mode == .mbrZero ? 0 : mode == .foreignOffset ? firstSector + 7 : firstSector
        Self.write(UInt32(hidden), at: 28, in: &boot)
        image.replaceSubrange(start..<(start + sector), with: boot)
        image.replaceSubrange((start + length - sector)..<(start + length), with: boot)
        let mft = Self.ntfsFileRecord(0, name: "$MFT", streamCluster: 2)
        let primary = start + 11_264, backup = start + 15_360
        let volume = Self.ntfsFileRecord(3, name: "$Volume", label: oldName, dirty: mode == .dirty,
            firstAttributes: firstAttributes, stamp: UInt16.max - 1)
        var mirror = volume
        if mode == .differentMirror { mirror[8] ^= 1 }
        for (offset, bytes) in [(start + 8_192, mft), (primary, volume), (backup, mirror), (start + 160_000, Data([47, 19]))] {
            image.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
        }
        if fixedVHD {
            var footer = try FixedVHDFooter.make(capacity: UInt64(image.count))
            if mode == .invalidVHD { footer[64] ^= 1 }
            image.append(footer)
        }
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileExtension = fixedVHD ? "vhd" : "img"
        let initial = root.appendingPathComponent("Volume.\(fileExtension)"), history = root.appendingPathComponent("Journal")
        let operations = RecoverableFileOperations(journalDirectory: history)
        try image.write(to: initial, options: .withoutOverwriting)
        func listed(_ url: URL) async throws -> FileEntry {
            let entries = try await LocalFileSystem().boundedEntries(in: root, within: root).entries
            return try #require(entries.first { $0.url == url })
        }
        let rawRow = try await listed(initial)
        if mode == .invalidVHD {
            await #expect(throws: RawDiskImageLayout.Failure.invalidLayout) {
                _ = try await RawDiskImageLayout.inspectVolumeLabels(rawRow, excluding: [])
            }
            return
        }
        let observed = try await RawDiskImageLayout.inspect(rawRow, excluding: [])
        let originalPartition = try #require(observed.partitions.first(where: { $0.ntfsBootRecord != nil }))
        #expect(originalPartition.ntfsBootRecord?.volumeMetadata?.label == oldName && observed.scheme == scheme)
        guard ![.differentMirror, .dirty, .foreignOffset].contains(mode) else {
            await #expect(throws: RawDiskImageLayout.Failure.unsupported) {
                _ = try await RawDiskImageLayout.inspectVolumeLabels(rawRow, excluding: [])
            }
            return
        }
        let row: FileEntry
        if fixedVHDX || qcow2 {
            let reviewed = try await operations.observeSelection([root, initial], preventingMaterialization: true)
            let wrap: ReceivedFilePlan
            if fixedVHDX {
                let offer = try await VHDXDiskImage.inspectFixedCopy(rawRow, excluding: [])
                wrap = try await offer.prepareCopy(of: rawRow, named: "Original.vhdx", observing: reviewed, excluding: [], using: operations)
            } else {
                let offer = try await QCOW2Conversion.inspect(rawRow, excluding: [])
                wrap = try await offer.prepareCopy(of: rawRow, named: "Original.qcow2", observing: reviewed, excluding: [], using: operations)
            }
            try #require(await operations.performReceivedFile(wrap).result.disposition == .succeeded)
            row = try await listed(wrap.destination)
        } else if mode == .guidDMG {
            let packed = root.appendingPathComponent("Volume.dmg")
            try Self.udif(image, firstRunBytes: 16 << 10, checksummed: true, tables: .split).write(to: packed, options: .withoutOverwriting)
            row = try await listed(packed)
        } else { row = rawRow }
        let source = row.url, originalSource = try Data(contentsOf: source)
        let offer = try await RawDiskImageLayout.inspectVolumeLabels(row, excluding: [])
        let partition = try #require(offer.partitions.first)
        #expect(partition == originalPartition && offer.currentName(for: partition) == oldName
            && offer.formatName(for: partition) == "NTFS" && offer.isFixedVHD == fixedVHD
            && offer.rawSourceFormat == (fixedVHDX ? "VHDX" : qcow2 ? "QCOW2" : mode == .guidDMG ? "DMG" : nil))
        #expect(offer.volumeName(oldName, for: partition.id) == nil)
        #expect(offer.volumeName("12345678901🧭", for: partition.id) == nil)
        #expect(offer.volumeName("bad/name", for: partition.id) == nil)
        #expect(offer.volumeName(newName, for: partition.id) == newName)
        let selection = try await operations.observeSelection([root, source], preventingMaterialization: true)
        let plan = try await offer.prepareCopy(of: row, partition: partition.id, label: newName, named: "Renamed NTFS Image.\(fileExtension)",
            observing: selection, excluding: [], using: operations)
        let result = await operations.performReceivedFile(plan)
        try #require(result.result.disposition == .succeeded)
        var expected = image
        let rebuilt = Self.ntfsFileRecord(3, name: "$Volume", label: newName, firstAttributes: firstAttributes, stamp: 1)
        for offset in [primary, backup] { expected.replaceSubrange(offset..<(offset + rebuilt.count), with: rebuilt) }
        let bytes = try Data(contentsOf: plan.destination)
        #expect(bytes == expected)
        let checked = try Self.readImage(bytes, checkingFixedVHD: fixedVHD)
        #expect(checked.scheme == scheme && checked.diskGUID == observed.diskGUID && checked.fixedVHDIdentifier == observed.fixedVHDIdentifier)
        #expect(checked.partitions.first(where: { $0.id == partition.id })?.ntfsBootRecord?.volumeMetadata?.label == newName)
        #expect(try Data(contentsOf: source) == originalSource)
        let undone = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(result.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
        #expect(try Data(contentsOf: source) == originalSource)
        #expect(try Data(contentsOf: initial) == image)
    }

    enum NTFSCopyCase: CaseIterable, Sendable {
        case rebased, alreadyZero, dirty, foreignOffset, bootChecksum, differingBootCode
        case contiguousDMG, compressedDMG, changedOutsidePartition
    }

    @Test(arguments: NTFSCopyCase.allCases)
    func copiesOnlyACheckedNTFSPartitionAndChangesExactlyTwoOffsets(_ mode: NTFSCopyCase) async throws {
        let startLBA = 2_048, sectors = 4_096, sector = 512
        let start = startLBA * sector, volumeBytes = sectors * sector
        let volumeRange = start..<(start + volumeBytes)
        let dmg = [.contiguousDMG, .compressedDMG, .changedOutsidePartition].contains(mode)
        var input: Data
        if dmg {
            input = Self.image(sector: sector, microsoft: true, fullGUIDTable: true,
                secondPartitionLBAs: startLBA..<(startLBA + sectors), diskSectors: (mode == .contiguousDMG ? 64 : 8) * 2_048)
            input[(4 << 20) + 37] = 0x42
        } else {
            input = Data(count: volumeRange.upperBound)
            input[450] = 0x07; input[510] = 0x55; input[511] = 0xaa
            Self.write(UInt32(startLBA), at: 454, in: &input)
            Self.write(UInt32(sectors), at: 458, in: &input)
        }
        var boot = Self.ntfsBoot(sector: sector, volumeSectors: sectors)
        let offset = mode == .alreadyZero ? 0 : mode == .foreignOffset ? startLBA + 1 : startLBA
        Self.write(UInt32(offset), at: 28, in: &boot)
        if mode == .bootChecksum { Self.write(UInt32(1), at: 80, in: &boot) }
        input.replaceSubrange(start..<(start + 512), with: boot)
        input.replaceSubrange((volumeRange.upperBound - 512)..<volumeRange.upperBound, with: boot)
        if mode == .differingBootCode { input[volumeRange.upperBound - 512 + 130] = 1 }
        let mft = Self.ntfsFileRecord(0, name: "$MFT", streamCluster: 2)
        let volume = Self.ntfsFileRecord(3, name: "$Volume", label: "Cold Copy", dirty: mode == .dirty)
        for (offset, data) in [(8_192, mft), (8_192 + 3_072, volume), (12_288 + 3_072, volume), (160_000, Data([47, 19]))] {
            input.replaceSubrange((start + offset)..<(start + offset + data.count), with: data)
        }
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent(dmg ? "Original.dmg" : "Original.img"), history = root.appendingPathComponent("History")
        let prefixBytes = (1 << 20) + 193 * sector
        var packed = input, changedByte: Int?
        if mode == .contiguousDMG {
            let footer = try UDIFImageFooter(guestBytes: UInt64(input.count))
            packed.append(try footer.encode(crc: UDIFImageFooter.checksum(input, updating: 0)))
        } else if dmg {
            let codec: UInt32 = 0x8000_0005
            let prefix = try Self.encode(Data(input.prefix(prefixBytes)), codec: codec)
            packed = try Self.udif(input, firstRun: (codec, prefix), firstRunBytes: prefixBytes, checksummed: true, tables: .split)
            if mode == .changedOutsidePartition { changedByte = prefix.count + (4 << 20) + 37 - prefixBytes }
        }
        try packed.write(to: source, options: .withoutOverwriting)
        func listed() async throws -> FileEntry {
            let listing = try await LocalFileSystem().boundedEntries(in: root, within: root)
            return try #require(listing.entries.first { $0.url == source })
        }
        let original = try await listed()
        let offer = try await RawDiskImageLayout.inspectPartitionCopy(original, excluding: [])
        guard mode == .rebased || mode == .alreadyZero || dmg else {
            #expect(offer.partitions.isEmpty)
            return
        }
        let partition = try #require(offer.partitions.first)
        #expect(offer.partitions.count == 1 && partition.ntfsBootRecord?.volumeMetadata?.label == "Cold Copy")
        if let changedByte {
            packed[changedByte] ^= 1
            let handle = try FileHandle(forUpdating: source)
            try handle.seek(toOffset: UInt64(changedByte))
            try handle.write(contentsOf: Data([packed[changedByte]]))
            try handle.close()
        }
        let row = try await listed()
        let engine = RecoverableFileOperations(journalDirectory: history)
        let witness = try await engine.observeSelection([root, source], preventingMaterialization: true)
        let plan = try await offer.prepare(partition.id, of: row, named: "NTFS Copy.img",
            observing: witness, excluding: [], using: engine)
        let copied = await engine.performReceivedFile(plan)
        if changedByte != nil {
            #expect(copied.result.disposition == .failed && !FileManager.default.fileExists(atPath: plan.destination.path))
            #expect(try Data(contentsOf: source) == packed)
            return
        }
        try #require(copied.result.disposition == .succeeded)
        var expected = input.subdata(in: volumeRange)
        for offset in [28, volumeBytes - 512 + 28] { Self.write(UInt32(0), at: offset, in: &expected) }
        let output = try Data(contentsOf: plan.destination)
        let metadata = try Self.read(output).partitions.first?.ntfsBootRecord?.volumeMetadata
        #expect(output == expected && metadata?.markedDirty == false)
        let undone = await RecoverableFileOperations(journalDirectory: history).undo(recordID: try #require(copied.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: plan.destination.path))
        #expect(try Data(contentsOf: source) == packed)
    }

    @Test(arguments: [512, 4_096]) func checksNTFSVolumeRecordOnlyThroughItsMappedAndMirroredLocation(sector: Int) throws {
        let count = 128, record = 1_024, cluster = 8 * sector, byteCount = UInt64(count * sector)
        let boot = Self.ntfsBoot(sector: sector, volumeSectors: count)
        let tableOffset = UInt64(2 * cluster), primary = tableOffset + UInt64(3 * record), mirror = UInt64(3 * cluster + 3 * record)
        let table = Self.ntfsFileRecord(0, name: "$MFT", streamCluster: 2, clusterBytes: cluster)
        let details = Self.ntfsFileRecord(3, name: "$Volume", label: "Projects 🧭", dirty: true)
        let extent: [UInt64: Data] = [0: boot, byteCount - UInt64(sector): boot,
            tableOffset: table, primary: details, mirror: details]
        let checked = try Self.readSparse(size: byteCount, sectors: extent).partitions.first?.ntfsBootRecord
        #expect(checked?.volumeMetadata?.label == "Projects 🧭")
        #expect(checked?.volumeMetadata?.majorVersion == 3 && checked?.volumeMetadata?.minorVersion == 1)
        #expect(checked?.volumeMetadata?.markedDirty == true)

        var torn = details
        torn[1_022] ^= 1
        for (offset, bytes) in [(primary, torn), (mirror, Self.ntfsFileRecord(3, name: "$Volume", label: "Other", dirty: false)),
                                (tableOffset, Self.ntfsFileRecord(0, name: "$MFT", streamCluster: 3, clusterBytes: cluster))] {
            var corrupted = extent
            corrupted[offset] = bytes
            let result = try Self.readSparse(size: byteCount, sectors: corrupted).partitions.first?.ntfsBootRecord
            #expect(result?.clusterBytes == cluster && result?.volumeMetadata == nil)
        }
    }

    @Test func rejectsUnboundedAndAmbiguousNTFSGeometry() throws {
        let sector = 512, count = 80, size = UInt64(sector * count)
        let valid = Self.ntfsBoot(sector: sector, volumeSectors: count)
        var badExtent = valid, badRecord = valid, badMFT = valid, overlappingMFT = valid, fakeMBR = valid
        Self.write(UInt64.max, at: 40, in: &badExtent)
        badRecord[64] = 0x80
        Self.write(UInt64(10), at: 56, in: &badMFT)
        Self.write(UInt64(2), at: 56, in: &overlappingMFT)
        fakeMBR[450] = 0x07
        Self.write(UInt32(1), at: 454, in: &fakeMBR)
        Self.write(UInt32(19), at: 458, in: &fakeMBR)
        for candidate in [badExtent, badRecord, badMFT, overlappingMFT, fakeMBR] {
            #expect(throws: RawDiskImageLayout.Failure.invalidLayout) {
                try Self.readSparse(size: size, sectors: [0: candidate, size - UInt64(sector): candidate])
            }
        }
        #expect(throws: RawDiskImageLayout.Failure.invalidLayout) {
            try Self.readSparse(size: size, sectors: [0: valid])
        }
    }

    @Test(arguments: [512, 2_048]) func readsUniformApplePartitionMaps(sector: Int) throws {
        let blocks = 64
        var bytes = Data(count: blocks * sector)
        Self.writeBig(UInt16(0x4552), at: 0, in: &bytes)
        Self.writeBig(UInt16(sector), at: 2, in: &bytes)
        Self.writeBig(UInt32(blocks), at: 4, in: &bytes)
        let entries: [(String, UInt32, UInt32)] = [("Apple_HFS", 8, 40), ("Apple_partition_map", 1, 7), ("Apple_Free", 48, 16)]
        for (index, entry) in entries.enumerated() {
            let offset = (index + 1) * sector
            Self.writeBig(UInt16(0x504d), at: offset, in: &bytes)
            Self.writeBig(UInt32(entries.count), at: offset + 4, in: &bytes)
            Self.writeBig(entry.1, at: offset + 8, in: &bytes)
            Self.writeBig(entry.2, at: offset + 12, in: &bytes)
            bytes.replaceSubrange((offset + 48)..<(offset + 48 + entry.0.utf8.count), with: entry.0.utf8)
        }
        Self.addHFSHeaders(to: &bytes, start: 8 * sector, end: 48 * sector, isHFSX: false)
        let result = try Self.read(bytes)
        #expect(result.scheme == .applePartitionMap && result.logicalSectorBytes == sector)
        #expect(result.partitions.map(\.id) == [2, 1, 3] && result.partitions.map(\.kind) == [.partitionMap, .appleHFS, .freeSpace])
        #expect(result.partitions[1].bytes == UInt64(8 * sector)..<UInt64(48 * sector))
        let expected = RawDiskImageLayout.HFSVolumeHeader(format: .hfsPlus, blockBytes: 4_096,
            capacity: UInt64(40 * sector), reportedFreeBytes: UInt64(40 * sector - 3 * 4_096),
            reportsJournal: true, catalogComparison: nil, checkedCatalog: nil)
        #expect(result.partitions[1].hfsVolumeHeader == expected)
        let wrapped = try Self.readImage(Self.udif(bytes))
        #expect(wrapped.imageFormat == .udif && wrapped.partitions == result.partitions)
        if sector == 2_048 {
            var mixed = bytes
            Self.writeBig(UInt16(0x504d), at: 512, in: &mixed)
            #expect(throws: RawDiskImageLayout.Failure.unsupported) { try Self.read(mixed) }
        }
        var wrongCount = bytes, overlapping = bytes, truncated = bytes
        Self.writeBig(UInt32(2), at: 3 * sector + 4, in: &wrongCount)
        Self.writeBig(UInt32(7), at: sector + 8, in: &overlapping)
        truncated.removeLast(sector)
        for invalid in [wrongCount, overlapping, truncated] {
            #expect(throws: RawDiskImageLayout.Failure.invalidLayout) { try Self.read(invalid) }
        }
    }

    @Test func withholdsMacOSExtendedGeometryWithoutTheAlternateHeader() throws {
        let sector = 512, start = 40 * sector, end = 120 * sector
        var bytes = Self.image(sector: sector, hfs: true)
        Self.addHFSHeaders(to: &bytes, start: start, end: end, isHFSX: true)
        let partition = try #require(try Self.read(bytes).partitions.last)
        #expect(partition.kind == .macOSExtended && partition.hfsVolumeHeader?.format == .hfsX)
        var invalid = bytes
        invalid[end - 1_024] ^= 1
        #expect(try Self.read(invalid).partitions.last?.hfsVolumeHeader == nil)
        Self.writeBig(UInt32(10), at: start + 1_024 + 48, in: &bytes)
        #expect(try Self.read(bytes).partitions.last?.hfsVolumeHeader == nil)
    }

    @Test(arguments: [false, true]) func readsDetachedHFSVolumeOnlyWithExactUnambiguousExtent(isHFSX: Bool) throws {
        let size = 128 * 4_096
        var bare = Data(count: size)
        Self.addHFSHeaders(to: &bare, start: 0, end: size, isHFSX: isHFSX)
        let layout = try Self.read(bare)
        #expect(layout.scheme == .volumeOnly && layout.logicalSectorBytes == nil && layout.partitions.count == 1)
        #expect(layout.partitions.first?.bytes == 0..<UInt64(size))
        let expected = RawDiskImageLayout.HFSVolumeHeader(format: isHFSX ? .hfsX : .hfsPlus,
            blockBytes: 4_096, capacity: UInt64(size), reportedFreeBytes: UInt64(size - 3 * 4_096),
            reportsJournal: true, catalogComparison: nil, checkedCatalog: nil)
        #expect(layout.partitions.first?.hfsVolumeHeader == expected)
        let wrapped = try Self.readImage(Self.udif(bare))
        #expect(wrapped.imageFormat == .udif && wrapped.partitions == layout.partitions)

        var invalidAlternate = bare
        invalidAlternate[size - 1_024] ^= 1
        #expect(throws: RawDiskImageLayout.Failure.unsupported) { try Self.read(invalidAlternate) }
        var trailing = Data(count: size + 512)
        Self.addHFSHeaders(to: &trailing, start: 0, end: trailing.count, isHFSX: isHFSX)
        #expect(throws: RawDiskImageLayout.Failure.unsupported) { try Self.read(trailing) }
        var withPartition = bare
        withPartition[450] = 0xaf
        withPartition[510] = 0x55
        withPartition[511] = 0xaa
        Self.write(UInt32(8), at: 454, in: &withPartition)
        Self.write(UInt32(64), at: 458, in: &withPartition)
        #expect(throws: RawDiskImageLayout.Failure.invalidLayout) { try Self.read(withPartition) }
        var withBootSignature = bare
        withBootSignature.replaceSubrange(3..<11, with: "NTFS    ".utf8)
        #expect(throws: RawDiskImageLayout.Failure.invalidLayout) { try Self.read(withBootSignature) }
    }

    @Test(arguments: [UInt8(0xbc), 0xcf])
    func readsHFSXCaseModeFromTheBoundedCatalogHeader(_ keyComparison: UInt8) throws {
        let size = 128 * 4_096, catalogStart = 3 * 4_096, nodeBytes = 4_096
        var generated = Data(count: size)
        Self.addHFSHeaders(to: &generated, start: 0, end: size, isHFSX: true)
        for header in [1_024, size - 1_024] {
            Self.writeBig(UInt64(nodeBytes * 2), at: header + 272, in: &generated)
            for (field, value) in [(284, 2), (288, 3), (292, 2)] {
                Self.writeBig(UInt32(value), at: header + field, in: &generated)
            }
        }
        generated[catalogStart + 8] = 1
        generated[catalogStart + 51] = keyComparison
        for (field, value) in [(10, 3), (14, 1), (32, nodeBytes), (34, 516),
                               (nodeBytes - 8, nodeBytes - 8), (nodeBytes - 6, 248), (nodeBytes - 4, 120), (nodeBytes - 2, 14)] {
            Self.writeBig(UInt16(value), at: catalogStart + field, in: &generated)
        }
        for (field, value) in [(16, 1), (20, 2), (24, 1), (28, 1), (36, 2), (52, 6)] {
            Self.writeBig(UInt32(value), at: catalogStart + field, in: &generated)
        }
        func header(_ bytes: Data) throws -> RawDiskImageLayout.HFSVolumeHeader {
            try #require(try Self.read(bytes).partitions.first?.hfsVolumeHeader)
        }
        let good = try header(generated)
        #expect(good.catalogComparison == (keyComparison == 0xbc ? .caseSensitive : .caseInsensitive))
        for offset in [catalogStart + 8, catalogStart + 32, catalogStart + 51, catalogStart + nodeBytes - 1, size - 1_024 + 291] {
            var altered = generated
            altered[offset] ^= 1
            let geometry = try header(altered)
            #expect(geometry.capacity == good.capacity && geometry.catalogComparison == nil)
        }
        var hfsPlus = generated
        for header in [1_024, size - 1_024] { Self.writeBig(UInt32(0x482b_0004), at: header, in: &hfsPlus) }
        #expect(try header(hfsPlus).catalogComparison == nil)
    }

    @Test func readsFATVolumeImagesWithoutAssumingAPartitionTable() throws {
        let (_, _, sourceFAT) = Self.fatImage(sector: 512)
        var boot = sourceFAT
        Self.write(UInt32(0), at: 28, in: &boot)
        boot.replaceSubrange(82..<90, with: "FAT32   ".utf8)
        let size: UInt64 = 70_000 * 512
        let parsed = try Self.readSparse(size: size, sectors: [0: boot])
        #expect(parsed.scheme == .volumeOnly && parsed.partitions.first?.kind == .fat32 && parsed.partitions[0].bytes == 0..<size)
        #expect(throws: RawDiskImageLayout.Failure.invalidLayout) {
            try Self.readSparse(size: size + 512, sectors: [0: boot])
        }
        var ambiguous = boot
        ambiguous[450] = 0x0c
        Self.write(UInt32(32), at: 454, in: &ambiguous)
        Self.write(UInt32(64), at: 458, in: &ambiguous)
        #expect(throws: RawDiskImageLayout.Failure.invalidLayout) {
            try Self.readSparse(size: size, sectors: [0: ambiguous])
        }
        let sector = 4_096
        let (_, _, sourceMain, sourceBackup) = Self.exFATImage(sector: sector)
        var main = sourceMain, backup = sourceBackup
        Self.write(UInt64(0), at: 64, in: &main)
        Self.write(UInt64(0), at: 64, in: &backup)
        Self.sealExFAT(&main, sector: sector)
        Self.sealExFAT(&backup, sector: sector)
        let exFAT = try Self.readSparse(size: 4_096 * UInt64(sector), sectors: [0: main, 12 * UInt64(sector): backup])
        #expect(exFAT.scheme == .volumeOnly && exFAT.partitions.first?.kind == .exFAT && exFAT.logicalSectorBytes == sector)
        #expect(exFAT.partitions.first?.exFATBootRecord?.clusterBytes == 4 * sector)
    }

    @Test(arguments: [1_024, 4_096]) func verifiesExt4SuperblockWithoutAssumingAnImageSectorSize(block: Int) throws {
        let bytes = UInt64(2 << 20), start: UInt64 = 64 * 512
        let header = Self.ext4Header(blockBytes: block, capacity: bytes)
        let disk = try Self.readSparse(size: bytes, sectors: [1_024: header])
        #expect(disk.scheme == .volumeOnly && disk.logicalSectorBytes == nil)
        #expect(disk.partitions.first?.kind == .ext4 && disk.partitions.first?.ext4Superblock == .init(volumeLabel: nil, uuid: nil,
            blockBytes: block, capacity: bytes, reportedFreeBytes: UInt64(5 * block), reportsJournal: true, reportsErrors: true,
            needsJournalRecovery: true, markedReadOnly: false))

        var legacy = Data(count: 512)
        legacy[450] = 0x83
        legacy[510] = 0x55
        legacy[511] = 0xaa
        Self.write(UInt32(start / 512), at: 454, in: &legacy)
        Self.write(UInt32(bytes / 512), at: 458, in: &legacy)
        let partitioned = try Self.readSparse(size: bytes + start, sectors: [0: legacy, start + 1_024: header])
        #expect(partitioned.scheme == .masterBootRecord && partitioned.logicalSectorBytes == 512)
        #expect(partitioned.partitions.first?.kind == .linuxData && partitioned.partitions.first?.bytes == start..<(start + bytes))
        #expect(partitioned.partitions.first?.ext4Superblock == disk.partitions.first?.ext4Superblock)
        #expect(throws: RawDiskImageLayout.Failure.invalidLayout) {
            try Self.readSparse(size: bytes, sectors: [0: legacy, 1_024: header])
        }
        #expect(throws: RawDiskImageLayout.Failure.unsupported) {
            try Self.readSparse(size: bytes + 512, sectors: [1_024: header])
        }
    }

    @Test func readsExt4IdentityAndReadOnlyFlagsFromTheCheckedSuperblock() throws {
        let capacity: UInt64 = 2 << 20
        let uuid = try #require(UUID(uuidString: "01020304-0506-0708-090A-0B0C0D0E0F10"))
        // This label uses all 16 bytes of the on-disk label field.
        let label = "Checked Cloud α"
        let body = Self.ext4Header(blockBytes: 4_096, capacity: capacity, label: Array(label.utf8), uuid: uuid, readOnly: true)
        let volume = try Self.readSparse(size: capacity, sectors: [1_024: body]).partitions.first?.ext4Superblock
        #expect(volume?.volumeLabel == label && volume?.uuid == uuid && volume?.markedReadOnly == true)

        for hidden in [[0x20], [0xc0], [0x41, 0x0a, 0x42], Array("Hi\u{202e}".utf8)] as [[UInt8]] {
            let unsafe = Self.ext4Header(blockBytes: 4_096, capacity: capacity, label: hidden, uuid: uuid)
            let details = try #require(try Self.readSparse(size: capacity, sectors: [1_024: unsafe]).partitions.first?.ext4Superblock)
            #expect(details.volumeLabel == nil && details.uuid == uuid && !details.markedReadOnly)
        }
    }

    @Test func preservesLinuxPartitionMapWhenExt4FactsFail() throws {
        let offset = 40 * 512 + 1_024
        var disk = Self.image(sector: 512, linux: true)
        let header = Self.ext4Header(blockBytes: 4_096, capacity: 2 << 20)
        disk.replaceSubrange(offset..<(offset + 1_024), with: header)
        let confirmed = try Self.read(disk).partitions.last
        #expect(confirmed?.kind == .linuxData && confirmed?.ext4Superblock?.capacity == 2 << 20)
        for corrupt in [Self.ext4Header(blockBytes: 4_096, capacity: 8 << 20),
                        Self.ext4Header(blockBytes: 4_096, capacity: 2 << 20, checksumFeature: false),
                        Self.ext4Header(blockBytes: 4_096, capacity: 2 << 20, invalidInodes: true),
                        header.prefix(700) + Data([0xff]) + header.dropFirst(701)] {
            disk.replaceSubrange(offset..<(offset + 1_024), with: corrupt)
            let before = try Self.read(disk).partitions.last
            #expect(before?.kind == .linuxData && before?.bytes == confirmed?.bytes && before?.ext4Superblock == nil)
        }
    }

    @Test func readsCheckedGUIDMapsInSingleSegmentCompressedDiskImages() throws {
        let raw = Self.image(sector: 512)
        let wrapped = try Self.udif(raw)
        let viewed = try Self.readImage(wrapped)
        #expect(viewed.imageFormat == .udif && viewed.byteCount == UInt64(raw.count))
        #expect(viewed.scheme == .guid && viewed.logicalSectorBytes == 512)
        #expect(viewed.partitions == (try Self.read(raw)).partitions)
    }

    @Test(arguments: [UInt32(0x8000_0006), 0x8000_0007], [512, 16_384])
    func readsOneExactCompressedDiskImageRun(codec: UInt32, expandedBytes: Int) throws {
        let raw = Self.image(sector: 512)
        let packed = try Self.encode(Data(raw.prefix(expandedBytes)), codec: codec)
        let image = try Self.udif(raw, firstRun: (codec, packed), firstRunBytes: expandedBytes)
        #expect(try Self.readImage(image).partitions == Self.read(raw).partitions)
        for invalid in [Data(packed.dropLast()), packed + Data([0]), packed + packed,
                        try Self.encode(Data(raw.prefix(expandedBytes - 1)), codec: codec),
                        try Self.encode(Data(raw.prefix(expandedBytes + 1)), codec: codec)] {
            let malformed = try Self.udif(raw, firstRun: (codec, invalid), firstRunBytes: expandedBytes)
            #expect(throws: RawDiskImageLayout.Failure.invalidLayout) { try Self.readImage(malformed) }
        }
    }

    @Test func refusesOverlappingTruncatedOrUnexpectedUDIFData() throws {
        let raw = Self.image(sector: 512)
        var corruptCodec = try Self.udif(raw)
        corruptCodec[1] ^= 0x40
        #expect(throws: RawDiskImageLayout.Failure.invalidLayout) { try Self.readImage(corruptCodec) }
        for invalid in [
            try Self.udif(raw, changeTable: { table in Self.writeBig(UInt64(0), at: 252, in: &table) }),
            try Self.udif(raw, changeTable: { table in Self.writeBig(UInt64.max, at: 228, in: &table) }),
            try Self.udif(raw, duplicateData: true),
        ] {
            #expect(throws: RawDiskImageLayout.Failure.invalidLayout) { try Self.readImage(invalid) }
        }
        var segments = try Self.udif(raw)
        Self.writeBig(UInt32(2), at: segments.count - 512 + 60, in: &segments)
        #expect(throws: RawDiskImageLayout.Failure.unsupportedImageEncoding) { try Self.readImage(segments) }
        let otherCodec = try Self.udif(raw, changeTable: { table in Self.writeBig(UInt32(0x8000_0004), at: 204, in: &table) })
        #expect(throws: RawDiskImageLayout.Failure.unsupportedImageEncoding) { try Self.readImage(otherCodec) }
    }

    @Test func requiresFAT16GeometryAndCountsOnlyAnAgreedCleanTable() throws {
        let sectors: UInt16 = 32_768, tableSectors: UInt64 = 64
        let size = UInt64(sectors) * 512
        var boot = Data(count: 512), primary = Data(count: Int(tableSectors) * 512)
        boot[0] = 0xeb; boot[2] = 0x90; boot[510] = 0x55; boot[511] = 0xaa
        Self.write(UInt16(512), at: 11, in: &boot); boot[13] = 4
        Self.write(UInt16(1), at: 14, in: &boot); boot[16] = 2
        Self.write(UInt16(512), at: 17, in: &boot)
        Self.write(sectors, at: 19, in: &boot); boot[21] = 0xf8
        Self.write(UInt16(tableSectors), at: 22, in: &boot)
        boot[38] = 0x29
        boot.replaceSubrange(43..<62, with: "LEGACY     FAT16   ".utf8)
        Self.write(UInt16(0xfff8), at: 0, in: &primary); Self.write(UInt16.max, at: 2, in: &primary)
        Self.write(UInt16(0xfff7), at: 4, in: &primary); Self.write(UInt16.max, at: 6, in: &primary)
        func inspect(_ boot: Data, _ mirror: Data) throws -> RawDiskImageLayout.FATBootRecord {
            let image = try Self.readSparse(size: size, sectors: [0: boot, 512: primary, (1 + tableSectors) * 512: mirror])
            #expect(image.scheme == .volumeOnly && image.partitions.first?.kind == .fat16)
            return try #require(image.partitions.first?.fat16BootRecord)
        }
        let checked = try inspect(boot, primary)
        let freeClusters = (UInt64(sectors) - 1 - 2 * tableSectors - 32) / 4 - 2
        #expect(checked.volumeLabel == "LEGACY" && checked.capacity == size && checked.clusterBytes == 2_048)
        #expect(checked.allocation == .init(freeBytes: freeClusters * 2_048, badClusters: 1, checkedMirror: true))
        var changed = primary
        Self.write(UInt16(0x7fff), at: 2, in: &changed)
        let disagreed = try inspect(boot, changed)
        #expect(disagreed.capacity == size && disagreed.allocationCheck == .failure(.disagreeingCopies))
        var conflictingBoot = boot
        Self.write(UInt32(sectors), at: 32, in: &conflictingBoot)
        #expect(throws: RawDiskImageLayout.Failure.invalidLayout) { try inspect(conflictingBoot, primary) }
        var fat12 = boot
        fat12[13] = 16
        #expect(throws: RawDiskImageLayout.Failure.invalidLayout) { try inspect(fat12, primary) }
    }

    @Test func createsFixedVHDWithSeparateFooterAndColdUndo() async throws {
        let scope = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: scope) }
        let destination = scope.appendingPathComponent("Destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let journal = scope.appendingPathComponent("History", isDirectory: true)
        let operations = RecoverableFileOperations(journalDirectory: journal)
        let directory = try await LocalFileOperations().observeDirectory(destination, preventingMaterialization: true)
        let minimum = try #require(BlankDiskImageOptions.Size(rawValue: 64))
        let maximum = try #require(BlankDiskImageOptions.Size(rawValue: 1_024))
        await #expect(throws: FileOperationFailure.invalidRequest) {
            try await operations.prepareBlankDiskImage(.init(layout: .guid, size: maximum), named: "Too Large.vhd",
                in: destination, observing: directory, chosenCloudRoots: [])
        }
        let url = destination.appendingPathComponent("Generated.VHD")
        let plan = try await operations.prepareBlankDiskImage(.init(layout: .guidFAT32, size: minimum),
            named: url.lastPathComponent, in: destination, observing: directory, chosenCloudRoots: [])
        let receipt = await operations.performReceivedFile(plan)
        #expect(receipt.result.disposition == .succeeded)
        let record = try #require(receipt.recordID)
        var listed: FileEntry?
        for try await event in LocalFileSystem().entries(in: destination) {
            if case .batch(let files) = event { listed = listed ?? files.first { $0.url == url } }
        }
        let entry = try #require(listed)
        let capacity: UInt64 = 64 << 20
        let reported = try await RawDiskImageLayout.inspect(entry, excluding: [])
        #expect(reported.imageFormat == .fixedVHD && reported.byteCount == capacity && reported.logicalSectorBytes == 512)
        #expect(reported.scheme == .guid && reported.fixedVHDIdentifier != nil && reported.fixedVHDIdentifier != reported.diskGUID)
        #expect(reported.partitions.first?.bytes == (1 << 20)..<(capacity - 33 * 512))
        #expect(reported.partitions.first?.fat32BootRecord?.allocation?.checkedMirror == true)
        #expect(entry.byteCount == Int64(capacity) + 512)

        func readFooter() throws -> Data {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            try file.seek(toOffset: capacity)
            return try #require(try file.read(upToCount: 512))
        }
        let footer = try readFooter()
        #expect(footer.prefix(8).elementsEqual("conectix".utf8))
        #expect(footer[60..<64].elementsEqual([0, 0, 0, 2]))
        let cylinders = UInt64(footer[56]) * 256 + UInt64(footer[57])
        #expect(cylinders * UInt64(footer[58]) * UInt64(footer[59]) * 512 == capacity)
        let empty = try RawDiskImageLayout.readImage(byteCount: capacity + 512, checkingFixedVHD: true) { offset, length in
            offset == capacity ? footer : Data(count: length)
        }
        #expect(empty.scheme == .unrecognized && empty.partitions.isEmpty && empty.fixedVHDIdentifier == reported.fixedVHDIdentifier)
        func inspect(_ footer: Data, hostedBytes: UInt64 = (64 << 20) + 512) throws -> RawDiskImageLayout {
            try RawDiskImageLayout.readImage(byteCount: hostedBytes, checkingFixedVHD: true) { offset, length in
                guard offset == hostedBytes - 512, length == 512 else { throw RawDiskImageLayout.Failure.changed }
                return footer
            }
        }
        var broken = footer
        broken[64] ^= 1
        #expect(throws: RawDiskImageLayout.Failure.invalidLayout) { try inspect(broken) }
        #expect(throws: RawDiskImageLayout.Failure.invalidLayout) { try inspect(footer, hostedBytes: capacity + 1_024) }
        broken = footer
        broken[63] = 3
        #expect(throws: RawDiskImageLayout.Failure.unsupportedImageEncoding) { try inspect(broken) }
        let undo = await RecoverableFileOperations(journalDirectory: journal).undo(recordID: record)
        #expect(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: url.path))
    }

    @Test(arguments: [BlankDiskImageOptions.Layout.guidExFATAndFAT32, .mbrExFATAndFAT32], [0, 5])
    func createsACustomPairedDiskImageWithoutReducingEitherVolumeBelowItsLimit(layout: BlankDiskImageOptions.Layout, gap: Int) async throws {
        let destination = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: destination) }
        let journal = destination.appendingPathComponent("History", isDirectory: true)
        let operations = RecoverableFileOperations(journalDirectory: journal)
        let directory = try await LocalFileOperations().observeDirectory(destination, preventingMaterialization: true)
        let size = try #require(BlankDiskImageOptions.Size(rawValue: 129 + gap))
        let guid = layout == .guidExFATAndFAT32
        let firstMiB = guid ? 64 : 65
        #expect(BlankDiskImageOptions.pairedFirstVolumeSizeRange(for: size, layout: layout, trailingUnallocatedMiB: gap) == 63...firstMiB)
        let refused: [(BlankDiskImageOptions.Layout, Int)] = [(layout, 62), (layout, firstMiB + 1), (.guidFAT32, 64)]
        for (layout, first) in refused {
            await #expect(throws: FileOperationFailure.invalidRequest) {
                try await operations.prepareBlankDiskImage(.init(layout: layout, size: size, firstVolumeSizeMiB: first, trailingUnallocatedMiB: gap),
                    named: "Refused.img", in: destination, observing: directory, chosenCloudRoots: [])
            }
        }
        for (kind, space) in [(layout, -1), (layout, gap + 2), (.volumeExFAT, 1), (.guid, 1)] {
            await #expect(throws: FileOperationFailure.invalidRequest) {
                try await operations.prepareBlankDiskImage(.init(layout: kind, size: size, trailingUnallocatedMiB: space),
                    named: "Refused.img", in: destination, observing: directory, chosenCloudRoots: [])
            }
        }
        #expect(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("Refused.img").path))
        let output = destination.appendingPathComponent("Paired.img")
        let options = BlankDiskImageOptions(layout: layout, size: size,
            volumeLabel: "Media", secondVolumeLabel: "EXCHANGE", firstVolumeSizeMiB: firstMiB, trailingUnallocatedMiB: gap)
        let capacities = try #require(options.volumeCapacities)
        let plan = try await operations.prepareBlankDiskImage(options, named: output.lastPathComponent,
            in: destination, observing: directory, chosenCloudRoots: [])
        let result = await operations.performReceivedFile(plan)
        #expect(result.result.disposition == .succeeded)
        var listed: FileEntry?
        for try await event in LocalFileSystem().entries(in: destination) {
            if case .batch(let files) = event { listed = listed ?? files.first { $0.url == output } }
        }
        let entry = try #require(listed)
        let observed = try await RawDiskImageLayout.inspect(entry, excluding: [])
        let first = try #require(observed.partitions.first), second = try #require(observed.partitions.last)
        let split = UInt64(firstMiB + 1) << 20, end: UInt64 = (129 << 20) - (guid ? 33 * 512 : 0)
        #expect(observed.scheme == (guid ? .guid : .masterBootRecord) && observed.partitions.count == 2)
        #expect(first.bytes == (1 << 20)..<split && first.exFATBootRecord?.capacity == UInt64(firstMiB) << 20)
        #expect(second.bytes == split..<end && second.fat32BootRecord?.capacity == end - split)
        #expect(observed.byteCount == UInt64(129 + gap) << 20)
        if guid {
            let expected: [Range<UInt64>] = [(34 * 512)..<(1 << 20)] + (gap == 0 ? [] : [end..<(end + (UInt64(gap) << 20))])
            #expect(observed.guidUnallocatedRanges == expected)
        } else { #expect(observed.guidUnallocatedRanges == nil) }
        if gap > 0 {
            let file = try FileHandle(forReadingFrom: output)
            defer { try? file.close() }
            try file.seek(toOffset: end)
            #expect(try file.read(upToCount: gap << 20) == Data(count: gap << 20))
        }
        #expect(capacities.first == first.exFATBootRecord?.capacity && capacities.second == second.fat32BootRecord?.capacity)
        #expect(first.exFATBootRecord?.rootMetadata?.volumeLabel == "Media" && second.fat32BootRecord?.allocation?.checkedMirror == true)
        let record = try #require(result.recordID)
        let undo = await RecoverableFileOperations(journalDirectory: journal).undo(recordID: record)
        #expect(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path))
    }

    @Test(arguments: BlankDiskImageOptions.Layout.allCases) func createsAnOwnedBlankImageAndColdUndoesIt(layout: BlankDiskImageOptions.Layout) async throws {
        let scope = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: scope) }
        let destination = scope.appendingPathComponent("Destination", isDirectory: true)
        let journal = scope.appendingPathComponent("History", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let exFATLabel = "Dépôt 🧭 東京"
        let volumeLabel = layout.hasExFATLabel ? "  " + exFATLabel + " "
            : layout.isOptical ? "Test_Disc" : layout == .fat32 ? "UNTITLED" : "  Test Disk2 "
        let minimum = try #require(BlankDiskImageOptions.Size(rawValue: 64))
        let midpointBetweenBoundaries = try #require(BlankDiskImageOptions.Size(rawValue: 129))
        let maximum = try #require(BlankDiskImageOptions.Size(rawValue: 1_024))
        let size: BlankDiskImageOptions.Size = switch layout {
        case .guidExFAT: .large
        case .guidFAT32, .guidFAT16, .fat16, .volumeFAT16: maximum
        case .volumeFAT32: minimum
        case .guidHFSX: maximum
        case .volumeHFSPlus, .volumeHFSX, .guidHFSPlus, .appleMapHFSPlus, .appleMapHFSX, .mbrHFSPlus, .mbrHFSX: minimum
        case .guidExFATAndFAT32, .mbrExFATAndFAT32: midpointBetweenBoundaries
        case .mbrExFAT, .volumeExFAT: .medium
        case .guidEFIAndExFAT: try #require(.init(rawValue: layout.minimumSizeMiB))
        default: .small
        }
        let options = BlankDiskImageOptions(layout: layout, size: size, volumeLabel: volumeLabel)
        let operations = RecoverableFileOperations(journalDirectory: journal)
        let selected = try await LocalFileOperations().observeDirectory(destination, preventingMaterialization: true)
        let name = layout.isOptical ? "Test Disc.iso" : "Test Image.img"
        if layout.hasAPFS {
            // APFS requires the native formatter and independent parser used by the app's
            // dedicated disk-image-create-apfs journey.
            await #expect(throws: FileOperationFailure.invalidRequest) {
                try await operations.prepareBlankDiskImage(options, named: name, in: destination,
                    observing: selected, chosenCloudRoots: [])
            }
            return
        }
        await #expect(throws: FileOperationFailure.cloudTextDestinationUnsupported) {
            try await operations.prepareBlankDiskImage(options, named: name, in: destination, observing: selected, chosenCloudRoots: [destination])
        }
        let plan = try await operations.prepareBlankDiskImage(options, named: name, in: destination, observing: selected, chosenCloudRoots: [])
        let record = await operations.performReceivedFile(plan)
        #expect(record.result.disposition == .succeeded)
        let id = try #require(record.recordID)
        let output = destination.appendingPathComponent(name)
        #expect((try FileManager.default.attributesOfItem(atPath: output.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        var listed: FileEntry?
        for try await event in LocalFileSystem().entries(in: destination) {
            if case .batch(let files) = event { listed = listed ?? files.first { $0.url == output } }
        }
        let observed = try await RawDiskImageLayout.inspect(try #require(listed), excluding: [])
        let bareHFS = layout == .volumeHFSPlus || layout == .volumeHFSX
        let bareWithoutSectorMap = bareHFS || layout == .volumeExt4 || layout.isOptical
        let capacity: UInt64 = layout.isOptical ? 25 * 2_048 : UInt64(options.size.rawValue) << 20
        #expect(observed.byteCount == capacity
            && observed.logicalSectorBytes == (bareWithoutSectorMap ? nil : 512) && observed.imageFormat == .raw)
        switch layout {
        case .volumeAPFS, .volumeAPFSCaseSensitive, .guidAPFS, .guidAPFSCaseSensitive, .guidAPFSAndExFAT, .guidAPFSAndFAT32, .guidAPFSAndAPFS:
            Issue.record("APFS unexpectedly used the portable image writer")
        case .opticalISO:
            #expect(observed.scheme == .opticalDisc && observed.partitions.isEmpty
                && observed.opticalVolume?.name == "TEST_DISC" && observed.opticalVolume?.capacity == capacity)
        case .guid:
            #expect(observed.scheme == .guid && observed.partitions.isEmpty)
        case .volumeExt4, .guidExt4, .mbrExt4:
            let bare = layout == .volumeExt4, guid = layout == .guidExt4
            #expect(observed.scheme == (bare ? .volumeOnly : guid ? .guid : .masterBootRecord) && observed.partitions.count == 1)
            let partition = try #require(observed.partitions.first)
            let volume = try #require(partition.ext4Superblock)
            #expect(partition.kind == (bare ? .ext4 : .linuxData) && volume.volumeLabel == "Test Disk2"
                && volume.capacity == UInt64(partition.bytes.count) && volume.blockBytes == 4_096
                && volume.uuid != nil && !volume.reportsErrors && !volume.reportsJournal)
        case .fat32, .guidFAT32, .volumeFAT32:
            let bare = layout == .volumeFAT32, guid = layout == .guidFAT32
            let start: UInt64 = bare ? 0 : 2_048
            let label = layout == .fat32 ? "UNTITLED" : "TEST DISK2"
            #expect(observed.scheme == (guid ? .guid : bare ? .volumeOnly : .masterBootRecord) && observed.partitions.count == 1)
            let partition = try #require(observed.partitions.first)
            #expect(partition.kind == (guid ? .basicData : .fat32))
            #expect(partition.bytes.lowerBound == start * 512)
            #expect(partition.bytes.upperBound == observed.byteCount - (guid ? 33 * 512 : 0))
            let boot = try #require(partition.fat32BootRecord)
            #expect(boot.clusterBytes == (guid ? 4_096 : 512) && boot.volumeLabel == label && boot.capacity == partition.bytes.count)
            let expectedFree = try Self.checkImagesFAT32Headers(at: output, sector: start, label: label)
            #expect(boot.allocation == .init(freeBytes: expectedFree, badClusters: 0, checkedMirror: true))
        case .guidExFAT, .mbrExFAT, .volumeExFAT:
            let bare = layout == .volumeExFAT, guid = layout == .guidExFAT
            let start: UInt64 = bare ? 0 : 2_048
            #expect(observed.scheme == (guid ? .guid : bare ? .volumeOnly : .masterBootRecord) && observed.partitions.count == 1)
            let partition = try #require(observed.partitions.first)
            #expect(partition.kind == (bare ? .exFAT : .basicData) && partition.bytes.lowerBound == start * 512)
            #expect(partition.bytes.upperBound == observed.byteCount - (guid ? 33 * 512 : 0))
            if layout == .mbrExFAT {
                let read = try FileHandle(forReadingFrom: output)
                defer { try? read.close() }
                let bytes = try read.read(upToCount: 512)
                let master = try #require(bytes)
                try #require(master.count == 512)
                #expect(master[450] == 0x07 && master[510] == 0x55 && master[511] == 0xaa)
            }
            let boot = try #require(partition.exFATBootRecord)
            #expect(boot.clusterBytes == 4_096 && boot.capacity == UInt64(partition.bytes.count)
                && !boot.markedDirty && !boot.reportsMediaFailure)
            let expected = try Self.checkImageExFATMetadata(at: output, sector: start, label: exFATLabel)
            #expect(boot.rootMetadata == expected)
        case .guidFAT16, .fat16, .volumeFAT16:
            let bare = layout == .volumeFAT16, guid = layout == .guidFAT16
            let start: UInt64 = bare ? 0 : 2_048
            let cluster = 16_384
            #expect(observed.scheme == (bare ? .volumeOnly : guid ? .guid : .masterBootRecord) && observed.partitions.count == 1)
            let partition = try #require(observed.partitions.first)
            #expect(partition.kind == (guid ? .basicData : .fat16) && partition.bytes == (start * 512)..<(observed.byteCount - (guid ? 33 * 512 : 0)))
            let boot = try #require(partition.fat16BootRecord)
            #expect(boot.clusterBytes == cluster && boot.volumeLabel == "TEST DISK2" && boot.capacity == partition.bytes.count)
            let free = try Self.checkImageFAT16Metadata(at: output, sector: start, clusterBytes: cluster, masterBootRecord: !guid && !bare)
            #expect(boot.allocation == .init(freeBytes: free, badClusters: 0, checkedMirror: true))
        case .guidExFATAndFAT32, .mbrExFATAndFAT32:
            let guid = layout == .guidExFATAndFAT32
            let midpoint = UInt64(size.rawValue / 2) << 20
            #expect(observed.scheme == (guid ? .guid : .masterBootRecord) && observed.partitions.count == 2)
            let exFAT = try #require(observed.partitions.first), fat32 = try #require(observed.partitions.last)
            #expect(exFAT.id == 1 && fat32.id == 2 && exFAT.kind == .basicData && fat32.kind == (guid ? .basicData : .fat32))
            #expect(exFAT.bytes == (2_048 * 512)..<midpoint
                && fat32.bytes == midpoint..<(observed.byteCount - (guid ? 33 * 512 : 0)))
            if guid {
                let first = try #require(exFAT.guidEntry), second = try #require(fat32.guidEntry)
                #expect(first.name?.utf16.elementsEqual(exFATLabel.utf16) == true && second.name == "COMPAT" && first.identity != second.identity)
                #expect(observed.diskGUID != nil && first.type == second.type
                    && observed.diskGUID != first.identity && observed.diskGUID != second.identity)
            } else {
                let read = try FileHandle(forReadingFrom: output)
                defer { try? read.close() }
                let master = try read.read(upToCount: 512)
                let bytes = try #require(master)
                try #require(bytes.count == 512)
                #expect(bytes[450] == 0x07 && bytes[466] == 0x0c && bytes[510] == 0x55 && bytes[511] == 0xaa)
                #expect(bytes[478..<510].allSatisfy { $0 == 0 } && observed.diskGUID == nil)
            }
            let exFATMetadata = try Self.checkImageExFATMetadata(at: output, sector: 2_048, label: exFATLabel)
            let fat32Free = try Self.checkImagesFAT32Headers(at: output, sector: midpoint / 512, label: "COMPAT")
            #expect(exFAT.exFATBootRecord?.capacity == UInt64(exFAT.bytes.count) && exFAT.exFATBootRecord?.rootMetadata == exFATMetadata)
            #expect(fat32.fat32BootRecord?.capacity == UInt64(fat32.bytes.count) && fat32.fat32BootRecord?.volumeLabel == "COMPAT")
            #expect(fat32.fat32BootRecord?.allocation == .init(freeBytes: fat32Free, badClusters: 0, checkedMirror: true))
            await #expect(throws: FileOperationFailure.invalidRequest) {
                try await operations.prepareBlankDiskImage(.init(layout: layout, size: .small, secondVolumeLabel: "bad/name"),
                    named: "Invalid secondary label.img", in: destination, observing: selected, chosenCloudRoots: [])
            }
            let tooSmall = try #require(BlankDiskImageOptions.Size(rawValue: 127))
            await #expect(throws: FileOperationFailure.invalidRequest) {
                try await operations.prepareBlankDiskImage(.init(layout: layout, size: tooSmall),
                    named: "Too small for two volumes.img", in: destination, observing: selected, chosenCloudRoots: [])
            }
            #expect(BlankDiskImageOptions.Size(rawValue: 63) == nil)
            #expect(BlankDiskImageOptions.Size(rawValue: 1_025) == nil)
        case .volumeHFSPlus, .volumeHFSX, .guidHFSPlus, .guidHFSX, .appleMapHFSPlus, .appleMapHFSX, .mbrHFSPlus, .mbrHFSX:
            let guid = layout == .guidHFSPlus || layout == .guidHFSX
            let appleMap = layout == .appleMapHFSPlus || layout == .appleMapHFSX
            let mbr = layout == .mbrHFSPlus || layout == .mbrHFSX
            let sensitive = layout == .volumeHFSX || layout == .guidHFSX || layout == .appleMapHFSX || layout == .mbrHFSX
            let expectedScheme: RawDiskImageLayout.Scheme = if guid { .guid } else if appleMap { .applePartitionMap }
                else if mbr { .masterBootRecord } else { .volumeOnly }
            #expect(observed.scheme == expectedScheme
                && observed.partitions.count == (appleMap ? 2 : 1))
            let partition = try #require(observed.partitions.last)
            let header = try #require(partition.hfsVolumeHeader)
            let expectedStart: UInt64 = guid || mbr ? 1 << 20 : appleMap ? 64 * 512 : 0
            let expectedEnd = guid ? (observed.byteCount - 33 * 512) / 4_096 * 4_096 : observed.byteCount
            #expect(partition.kind == (appleMap ? .appleHFS : .macOSExtended) && partition.bytes == expectedStart..<expectedEnd)
            #expect(header.format == (sensitive ? .hfsX : .hfsPlus) && header.blockBytes == 4_096
                && header.capacity == partition.bytes.count && !header.reportsJournal)
            #expect(header.catalogComparison == (sensitive ? .caseSensitive : nil))
            let input = try FileHandle(forReadingFrom: output)
            defer { try? input.close() }
            func blocks(at offset: UInt64, count: Int) throws -> Data {
                try input.seek(toOffset: expectedStart + offset)
                let bytes = try #require(try input.read(upToCount: count))
                try #require(bytes.count == count)
                return bytes
            }
            let primary = try blocks(at: 1_024, count: 512)
            let alternate = try blocks(at: header.capacity - 1_024, count: 512)
            #expect(primary == alternate && !primary[104..<112].allSatisfy { $0 == 0 })
            func big<T: FixedWidthInteger>(_ data: Data, at offset: Int, as type: T.Type) -> T {
                data.withUnsafeBytes { T(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: type)) }
            }
            let bitmapBlocks = Int(big(primary, at: 124, as: UInt32.self))
            let bitmap = try blocks(at: 4_096, count: bitmapBlocks * 4_096)
            let used = bitmap.reduce(0) { $0 + $1.nonzeroBitCount }
            #expect(header.reportedFreeBytes == header.capacity - UInt64(used * 4_096))
            #expect(used == 2 + bitmapBlocks + 8 + 16)
            let catalog = UInt64(big(primary, at: 288, as: UInt32.self)) * 4_096
            let leaf = try blocks(at: catalog + 4_096, count: 4_096)
            let label = Array("Test Disk2".utf16)
            let keyName = label.indices.map { big(leaf, at: 22 + 2 * $0, as: UInt16.self) }
            #expect(big(leaf, at: 20, as: UInt16.self) == label.count && keyName == label)
            if guid { #expect(partition.guidEntry?.name == "Test Disk2") }
        case .guidEFIAndExFAT:
            #expect(observed.scheme == .guid && observed.partitions.map(\.kind) == [.efi, .basicData])
            let system = try #require(observed.partitions.first), data = try #require(observed.partitions.last)
            #expect(system.guidEntry?.type == UUID(uuidString: "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"))
            #expect(system.bytes == (1 << 20)..<(261 << 20) && data.bytes == (261 << 20)..<(observed.byteCount - 33 * 512))
            let free = try Self.checkImagesFAT32Headers(at: output, sector: 2_048, label: "TEST DISK2", efi: true)
            #expect(system.fat32BootRecord?.allocation?.freeBytes == free && data.exFATBootRecord?.rootMetadata?.volumeLabel == "COMPAT")
            let tooSmall = try #require(BlankDiskImageOptions.Size(rawValue: layout.minimumSizeMiB - 1))
            for refused in [BlankDiskImageOptions(layout: layout, size: tooSmall),
                            .init(layout: layout, size: size, firstVolumeSizeMiB: 259),
                            .init(layout: layout, size: size, trailingUnallocatedMiB: 1)] {
                await #expect(throws: FileOperationFailure.invalidRequest) {
                    try await operations.prepareBlankDiskImage(refused, named: "Unwanted.img", in: destination, observing: selected, chosenCloudRoots: [])
                }
            }
        }
        if layout.hasVolume {
            await #expect(throws: FileOperationFailure.invalidRequest) {
                try await operations.prepareBlankDiskImage(.init(layout: layout, size: .small, volumeLabel: "bad/🧭"),
                    named: layout.isOptical ? "Invalid.iso" : "Invalid.img", in: destination, observing: selected, chosenCloudRoots: [])
            }
        }
        if layout == .guidExFAT {
            for label in [exFATLabel + "x", "/\u{0301}", "bad\nlabel"] {
                await #expect(throws: FileOperationFailure.invalidRequest) {
                    try await operations.prepareBlankDiskImage(.init(layout: layout, size: .small, volumeLabel: label),
                        named: "Invalid exFAT Label.img", in: destination, observing: selected, chosenCloudRoots: [])
                }
            }
            #expect(BlankDiskImageOptions.normalizedVolumeLabel(exFATLabel) == nil)
        }
        await #expect(throws: FileOperationFailure.conflict) {
            try await operations.prepareBlankDiskImage(options, named: name, in: destination, observing: selected, chosenCloudRoots: [])
        }
        let cold = RecoverableFileOperations(journalDirectory: journal)
        let undone = await cold.undo(recordID: id)
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path))
    }

    private static func checkImageFAT16Metadata(at output: URL, sector start: UInt64, clusterBytes: Int, masterBootRecord: Bool) throws -> UInt64 {
        let handle = try FileHandle(forReadingFrom: output)
        defer { try? handle.close() }
        func readSector(_ sector: UInt64) throws -> Data {
            try handle.seek(toOffset: sector * 512)
            let bytes = try handle.read(upToCount: 512)
            let result = try #require(bytes)
            try #require(result.count == 512)
            return result
        }
        if masterBootRecord {
            let mbr = try readSector(0)
            #expect(mbr[450] == 0x06 && mbr[510...511].elementsEqual([0x55, 0xaa]))
        }
        let boot = try readSector(start)
        let fatSize = boot.withUnsafeBytes { UInt64(UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: 22, as: UInt16.self))) }
        let sectors = boot.withUnsafeBytes { UInt64(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 32, as: UInt32.self))) }
        let hidden = boot.withUnsafeBytes { UInt64(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 28, as: UInt32.self))) }
        let primary = try readSector(start + 1), mirror = try readSector(start + 1 + fatSize)
        let root = try readSector(start + 1 + 2 * fatSize)
        #expect(hidden == start && boot[54..<62].elementsEqual("FAT16   ".utf8))
        #expect(primary == mirror && primary.prefix(6).elementsEqual([0xf8, 0xff, 0xff, 0xff, 0, 0]))
        #expect(root.prefix(11).elementsEqual("TEST DISK2 ".utf8) && root[11] == 8 && root[32] == 0)
        return (sectors - 1 - 2 * fatSize - 32) / UInt64(clusterBytes / 512) * UInt64(clusterBytes)
    }

    private static func checkImagesFAT32Headers(at output: URL, sector start: UInt64, label: String, efi: Bool = false,
                                                sectorBytes: Int = 512) throws -> UInt64 {
        let handle = try FileHandle(forReadingFrom: output)
        defer { try? handle.close() }
        let sector = UInt64(sectorBytes)
        func readSector(_ index: UInt64) throws -> Data {
            try handle.seek(toOffset: index * sector)
            let read = try handle.read(upToCount: sectorBytes)
            let bytes = try #require(read)
            try #require(bytes.count == sectorBytes)
            return bytes
        }
        let boot = try readSector(start), backup = try readSector(start + 6)
        let info = try readSector(start + 1)
        let hidden = boot.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 28, as: UInt32.self)) }
        let declaredSector = boot.withUnsafeBytes { UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: 11, as: UInt16.self)) }
        #expect(UInt64(hidden) == start && Int(declaredSector) == sectorBytes)
        let paddedLabel = (label + String(repeating: " ", count: 11 - label.utf8.count)).utf8
        #expect(boot == backup && boot[71..<82].elementsEqual(paddedLabel))
        #expect(info.starts(with: "RRaA".utf8) && info[484..<488].elementsEqual("rrAa".utf8) && info[510] == 0x55 && info[511] == 0xaa)
        let size = boot.withUnsafeBytes { UInt64(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 36, as: UInt32.self))) }
        let primaryFAT = try readSector(start + 32)
        let mirror = try readSector(start + 32 + size)
        let rootSector = start + 32 + 2 * size
        let root = try readSector(rootSector)
        #expect(primaryFAT == mirror && primaryFAT.prefix(12).elementsEqual([0xf8, 0xff, 0xff, 0x0f, 0xff, 0xff, 0xff, 0x0f, 0xff, 0xff, 0xff, 0x0f]))
        #expect(root.prefix(11).elementsEqual(paddedLabel) && root[11] == 8)
        if efi {
            #expect((rootSector * sector).isMultiple(of: 4_096) && root[32..<43].elementsEqual("EFI        ".utf8)
                && root[43] == 0x10 && root[64...].allSatisfy { $0 == 0 })
            #expect(try readSector(start + 7) == info)
            #expect(root[58..<60].elementsEqual([3, 0]) && primaryFAT[12..<16].elementsEqual([0xff, 0xff, 0xff, 0x0f]))
            let child = try readSector(rootSector + UInt64(boot[13]))
            #expect(child.prefix(11).elementsEqual(".          ".utf8) && child[11] == 0x10 && child[26] == 3)
            #expect(child[32..<43].elementsEqual("..         ".utf8) && child[43] == 0x10 && child[58] == 0
                && child[64...].allSatisfy { $0 == 0 })
        } else { #expect(root[32] == 0) }
        let cachedFree = info.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 488, as: UInt32.self)) }
        if efi {
            let total = boot.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 32, as: UInt32.self)) }
            let metadataSectors = 32 + 2 * size
            let clusterSectors = UInt64(boot[13])
            try #require(clusterSectors > 0 && UInt64(total) > metadataSectors)
            let clusters = (UInt64(total) - metadataSectors) / clusterSectors
            try #require((65_525...0x0fff_ffee).contains(clusters))
            #expect((clusters + 2) * 4 <= size * sector && UInt64(cachedFree) == clusters - 2)
            if sectorBytes == 4_096 {
                #expect(total == 76_800 && size == 75 && clusterSectors == 1)
                let extensionSector = try readSector(start + 2)
                #expect(try readSector(start + 8) == extensionSector)
                #expect(extensionSector[510] == 0x55 && extensionSector[511] == 0xaa)
            }
        }
        return UInt64(cachedFree) * UInt64(boot[13]) * sector
    }

    private static func checkImageExFATMetadata(at output: URL, sector: UInt64, label: String) throws -> RawDiskImageLayout.ExFATBootRecord.RootMetadata {
        let handle = try FileHandle(forReadingFrom: output)
        defer { try? handle.close() }
        let start = sector * 512
        func read(at offset: UInt64, length: Int) throws -> Data {
            try handle.seek(toOffset: start + offset)
            let result = try handle.read(upToCount: length)
            let bytes = try #require(result)
            try #require(bytes.count == length)
            return bytes
        }
        func field<T: FixedWidthInteger>(_ bytes: Data, at index: Int, as: T.Type) -> T {
            bytes.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: index, as: T.self)) }
        }
        let boot = try read(at: 0, length: 6_144)
        #expect(field(boot, at: 64, as: UInt64.self) == sector)
        #expect(boot == (try read(at: 6_144, length: 6_144)))
        let fat = UInt64(field(boot, at: 80, as: UInt32.self)) * 512
        let heap = UInt64(field(boot, at: 88, as: UInt32.self)) * 512
        let allocated = Int(field(boot, at: 92, as: UInt32.self))
        let rootCluster = Int(field(boot, at: 96, as: UInt32.self))
        try #require((3..<32).contains(rootCluster))
        let clusterBytes = 4_096
        func clusterOffset(_ cluster: Int) -> UInt64 { heap + UInt64((cluster - 2) * clusterBytes) }
        let root = try read(at: clusterOffset(rootCluster), length: clusterBytes)
        #expect(root[0] == 0x83 && root[1] == label.utf16.count && root[32] == 0x81 && root[64] == 0x82 && root[96] == 0)
        let labelBytes = try #require(label.data(using: .utf16LittleEndian))
        #expect(root[2..<(2 + labelBytes.count)].elementsEqual(labelBytes))
        let firstBitmap = Int(field(root, at: 52, as: UInt32.self)), bitmapBytes = Int(field(root, at: 56, as: UInt64.self))
        let firstUpcase = Int(field(root, at: 84, as: UInt32.self)), upcaseBytes = Int(field(root, at: 88, as: UInt64.self))
        try #require(firstBitmap == 2 && firstBitmap < firstUpcase && firstUpcase < rootCluster)
        try #require(bitmapBytes == (allocated + 7) / 8 && bitmapBytes >= 4 && upcaseBytes == 5_836)
        #expect(firstUpcase - firstBitmap == (bitmapBytes + clusterBytes - 1) / clusterBytes)
        #expect(rootCluster - firstUpcase == (upcaseBytes + clusterBytes - 1) / clusterBytes)
        let bitmap = try read(at: clusterOffset(firstBitmap), length: bitmapBytes)
        let metadata = UInt32((1 << (rootCluster - 1)) - 1)
        #expect(field(bitmap, at: 0, as: UInt32.self) == metadata && bitmap.dropFirst(4).allSatisfy { $0 == 0 })
        let upcase = try read(at: clusterOffset(firstUpcase), length: upcaseBytes)
        #expect(field(root, at: 68, as: UInt32.self) == 0xe619_d30d)
        #expect(SHA256.hash(data: upcase).map { String(format: "%02x", $0) }.joined() == "8344f27a410a16df14ad98decde32b48c4db0b8e7fa8b9dc4394b58ced972f11")
        let table = try read(at: fat, length: 512)
        #expect(field(table, at: 0, as: UInt32.self) == 0xffff_fff8 && field(table, at: 4, as: UInt32.self) == .max)
        for range in [firstBitmap..<firstUpcase, firstUpcase..<rootCluster, rootCluster..<(rootCluster + 1)] {
            for cluster in range {
                let expected = cluster == range.upperBound - 1 ? UInt32.max : UInt32(cluster + 1)
                #expect(field(table, at: cluster * 4, as: UInt32.self) == expected)
            }
        }
        #expect(table[(rootCluster * 4 + 4)...].allSatisfy { $0 == 0 })
        return .init(volumeLabel: label, allocatedClusters: UInt64(rootCluster - 1),
            freeBytes: UInt64(allocated - (rootCluster - 1)) * UInt64(clusterBytes))
    }

    private static func encode(_ raw: Data, codec: UInt32) throws -> Data {
        switch codec {
        case 0x8000_0006:
            var packed = Data()
            let encoder = try CompressedArchiveEncoder(maximumRaw: 32_768, maximumEncoded: 32_768,
                level: 1, codec: .bzip2, check: {}, output: { packed.append(contentsOf: $0) })
            try encoder.write(raw)
            try encoder.finish(rawBytes: UInt64(raw.count), encodedBytes: { UInt64(packed.count) })
            return packed
        case 0x8000_0007:
            var packed = Data(count: raw.count + 1_024)
            let count = packed.withUnsafeMutableBytes { target in
                raw.withUnsafeBytes { source in
                    compression_encode_buffer(target.bindMemory(to: UInt8.self).baseAddress!, target.count,
                        source.bindMemory(to: UInt8.self).baseAddress!, source.count, nil, COMPRESSION_LZFSE)
                }
            }
            try #require(count > 0)
            return packed.prefix(count)
        default:
            var outputBytes = zlib.compressBound(uLong(raw.count))
            var packed = Data(count: Int(outputBytes))
            let status = packed.withUnsafeMutableBytes { target in
                raw.withUnsafeBytes { source in
                    zlib.compress(target.bindMemory(to: Bytef.self).baseAddress, &outputBytes,
                                  source.bindMemory(to: Bytef.self).baseAddress, uLong(source.count))
                }
            }
            try #require(status == Z_OK)
            return packed.prefix(Int(outputBytes))
        }
    }

    private enum UDIFTestTables { case single, split, reversed, wrongMasterOrder }

    private static func udif(_ raw: Data, firstRun: (codec: UInt32, data: Data)? = nil, firstRunBytes: Int = 512, duplicateData: Bool = false,
                             checksummed: Bool = false, guestChecksumDelta: UInt32 = 0, tables style: UDIFTestTables = .single,
                             changeTable: (inout Data) -> Void = { _ in }) throws -> Data {
        func checksum(_ data: Data) -> UInt32 {
            data.withUnsafeBytes { bytes in
                UInt32(zlib.crc32(0, bytes.bindMemory(to: UInt8.self).baseAddress, uInt(bytes.count)))
            }
        }
        let sector = 512
        let codec = firstRun?.codec ?? 0x8000_0005
        let compressed = try firstRun?.data ?? encode(Data(raw.prefix(firstRunBytes)), codec: codec)
        var result = compressed + raw.dropFirst(firstRunBytes)
        let forkLength = result.count
        let sectors = UInt64(raw.count / sector)
        let firstRunSectors = UInt64(firstRunBytes / sector)
        var table = Data(count: 204 + 3 * 40)
        table.replaceSubrange(0..<4, with: "mish".utf8)
        writeBig(UInt32(1), at: 4, in: &table)
        writeBig(sectors, at: 16, in: &table)
        writeBig(UInt32(3), at: 200, in: &table)
        writeBig(codec, at: 204, in: &table)
        writeBig(firstRunSectors, at: 220, in: &table)
        writeBig(UInt64(compressed.count), at: 236, in: &table)
        writeBig(UInt32(1), at: 244, in: &table)
        writeBig(firstRunSectors, at: 252, in: &table)
        writeBig(sectors - firstRunSectors, at: 260, in: &table)
        writeBig(UInt64(compressed.count), at: 268, in: &table)
        writeBig(UInt64(raw.count - firstRunBytes), at: 276, in: &table)
        writeBig(UInt32.max, at: 284, in: &table)
        writeBig(sectors, at: 292, in: &table)
        if checksummed {
            writeBig(UInt32(2), at: 64, in: &table)
            writeBig(UInt32(32), at: 68, in: &table)
            writeBig(checksum(raw) ^ guestChecksumDelta, at: 72, in: &table)
        }
        changeTable(&table)
        let tables: [Data]
        if style == .single { tables = [table] }
        else {
            let terminal = Data(table[284..<324])
            var first = Data(table[..<244]) + terminal
            writeBig(firstRunSectors, at: 16, in: &first)
            writeBig(checksum(Data(raw.prefix(firstRunBytes))), at: 72, in: &first)
            writeBig(UInt32(2), at: 200, in: &first)
            writeBig(firstRunSectors, at: 252, in: &first)

            var second = Data(table[..<204]) + table[244..<284] + terminal
            let tail = sectors - firstRunSectors
            writeBig(firstRunSectors, at: 8, in: &second)
            writeBig(tail, at: 16, in: &second)
            writeBig(UInt64(compressed.count), at: 24, in: &second)
            writeBig(checksum(Data(raw.dropFirst(firstRunBytes))) ^ guestChecksumDelta, at: 72, in: &second)
            writeBig(UInt32(2), at: 200, in: &second)
            writeBig(UInt64(0), at: 212, in: &second)
            writeBig(UInt64(0), at: 228, in: &second)
            writeBig(tail, at: 252, in: &second)
            tables = style == .reversed ? [second, first] : [first, second]
        }
        let entries = tables.map { table in
            let key = "<key>Data</key><data>\(table.base64EncodedString(options: .lineLength64Characters))</data>"
            return "<dict><key>Name</key><string>Generated Fixture</string>\(key)\(duplicateData ? key : "")</dict>"
        }.joined(separator: "\n")
        let xml = Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://example.invalid/PropertyList-1.0.dtd">
            <plist version="1.0"><dict><key>resource-fork</key><dict><key>blkx</key><array>
            \(entries)
            </array></dict></dict></plist>
            """.utf8)
        result.append(xml)
        var footer = Data(count: sector)
        footer.replaceSubrange(0..<4, with: "koly".utf8)
        writeBig(UInt32(4), at: 4, in: &footer)
        writeBig(UInt32(sector), at: 8, in: &footer)
        writeBig(UInt32(1), at: 56, in: &footer)
        writeBig(UInt32(1), at: 60, in: &footer)
        writeBig(UInt64(forkLength), at: 32, in: &footer)
        writeBig(UInt64(forkLength), at: 216, in: &footer)
        writeBig(UInt64(xml.count), at: 224, in: &footer)
        writeBig(sectors, at: 492, in: &footer)
        if checksummed {
            writeBig(UInt32(1), at: 12, in: &footer)
            writeBig(UInt32(style == .single ? 2 : 1), at: 488, in: &footer)
            writeBig(UInt32(2), at: 80, in: &footer)
            writeBig(UInt32(32), at: 84, in: &footer)
            writeBig(checksum(Data(result.prefix(forkLength))), at: 88, in: &footer)
            writeBig(UInt32(2), at: 352, in: &footer)
            writeBig(UInt32(32), at: 356, in: &footer)
            let listed = style == .wrongMasterOrder ? Array(tables.reversed()) : tables
            let master = listed.reduce(into: Data()) { $0.append($1[72..<76]) }
            writeBig(checksum(master), at: 360, in: &footer)
        }
        result.append(footer)
        return result
    }

    private static func writeBig<T: FixedWidthInteger>(_ number: T, at offset: Int, in buffer: inout Data) {
        withUnsafeBytes(of: number.bigEndian) { buffer.replaceSubrange(offset..<(offset + $0.count), with: $0) }
    }

    private static func readImage(_ data: Data, checkingOpticalVolume: Bool = false, checkingFixedVHD: Bool = false) throws -> RawDiskImageLayout {
        try .readImage(byteCount: UInt64(data.count), checkingOpticalVolume: checkingOpticalVolume,
            checkingFixedVHD: checkingFixedVHD) { offset, count in
            let start = Int(offset)
            return data.subdata(in: start..<(start + count))
        }
    }

    private static func readSparse(size: UInt64, sectors: [UInt64: Data]) throws -> RawDiskImageLayout {
        try .readLayout(byteCount: size) { offset, count in
            sectors[offset].map { Data($0.prefix(count)) } ?? Data(count: count)
        }
    }

    private static func fatImage(sector: Int) -> (UInt64, Data, Data) {
        var mbr = Data(count: 512), boot = Data(count: 512)
        mbr[450] = 0x0c; mbr[466] = 0x83; mbr[510] = 0x55; mbr[511] = 0xaa
        write(UInt32(32), at: 454, in: &mbr)
        write(UInt32(70_000), at: 458, in: &mbr)
        write(UInt32(70_032), at: 470, in: &mbr)
        write(UInt32(64), at: 474, in: &mbr)
        boot[0] = 0xeb; boot[2] = 0x90; boot[13] = 1; boot[16] = 2; boot[510] = 0x55; boot[511] = 0xaa
        write(UInt16(sector), at: 11, in: &boot)
        write(UInt16(32), at: 14, in: &boot)
        write(UInt32(70_000), at: 32, in: &boot)
        write(UInt32(600), at: 36, in: &boot)
        write(UInt32(2), at: 44, in: &boot)
        return (UInt64(70_096 * sector), mbr, boot)
    }

    private static func exFATImage(sector: Int) -> (UInt64, Data, Data, Data) {
        var mbr = Data(count: 512), boot = Data(count: 12 * sector)
        mbr[450] = 0x07; mbr[510] = 0x55; mbr[511] = 0xaa
        write(UInt32(32), at: 454, in: &mbr)
        write(UInt32(4_096), at: 458, in: &mbr)
        boot.replaceSubrange(0..<3, with: [0xeb, 0x76, 0x90])
        boot.replaceSubrange(3..<11, with: "EXFAT   ".utf8)
        write(UInt64(32), at: 64, in: &boot)
        write(UInt64(4_096), at: 72, in: &boot)
        write(UInt32(24), at: 80, in: &boot)
        write(UInt32(64), at: 84, in: &boot)
        write(UInt32(128), at: 88, in: &boot)
        write(UInt32(992), at: 92, in: &boot)
        write(UInt32(2), at: 96, in: &boot)
        write(UInt16(0x0100), at: 104, in: &boot)
        boot[108] = UInt8(sector.trailingZeroBitCount); boot[109] = 2; boot[110] = 1
        boot[510] = 0x55; boot[511] = 0xaa
        for index in 2...9 { write(UInt32(0xaa55_0000), at: index * sector - 4, in: &boot) }
        sealExFAT(&boot, sector: sector)
        let backup = boot
        boot[106] = 6; boot[112] = 45  // These current values are excluded from the checksum.
        return (UInt64(4_128 * sector), mbr, boot, backup)
    }

    private static func ntfsBoot(sector: Int, volumeSectors: Int) -> Data {
        var boot = Data(count: 512)
        boot.replaceSubrange(0..<3, with: [0xeb, 0x52, 0x90])
        boot.replaceSubrange(3..<11, with: "NTFS    ".utf8)
        write(UInt16(sector), at: 11, in: &boot)
        boot[13] = 8; boot[21] = 0xf8
        write(UInt64(volumeSectors - 1), at: 40, in: &boot)
        write(UInt64(2), at: 48, in: &boot)
        write(UInt64(3), at: 56, in: &boot)
        boot[64] = 0xf6; boot[68] = 0xf4
        write(UInt64(42), at: 72, in: &boot)
        boot[510] = 0x55; boot[511] = 0xaa
        return boot
    }

    private static func ntfsFileRecord(_ number: UInt32, name: String, streamCluster: UInt8? = nil,
                                       clusterBytes: Int = 4_096, label: String = "", dirty: Bool = false,
                                       firstAttributes: Int = 56, stamp: UInt16 = 17) -> Data {
        var record = Data(count: 1_024), cursor = firstAttributes
        func resident(_ type: UInt32, _ payload: Data) {
            let extent = (24 + payload.count + 7) & ~7
            write(type, at: cursor, in: &record)
            write(UInt32(extent), at: cursor + 4, in: &record)
            write(UInt32(payload.count), at: cursor + 16, in: &record)
            write(UInt16(24), at: cursor + 20, in: &record)
            record.replaceSubrange((cursor + 24)..<(cursor + 24 + payload.count), with: payload)
            cursor += extent
        }
        var nameValue = Data(count: 66)
        nameValue[64] = UInt8(name.utf16.count)
        nameValue.append(name.data(using: .utf16LittleEndian)!)
        resident(0x30, nameValue)
        if let streamCluster {
            write(UInt32(0x80), at: cursor, in: &record)
            write(UInt32(72), at: cursor + 4, in: &record)
            record[cursor + 8] = 1
            write(UInt16(64), at: cursor + 32, in: &record)
            write(UInt64(clusterBytes), at: cursor + 40, in: &record)
            write(UInt64(4_096), at: cursor + 48, in: &record)
            write(UInt64(4_096), at: cursor + 56, in: &record)
            record.replaceSubrange((cursor + 64)..<(cursor + 68), with: [0x11, 1, streamCluster, 0])
            cursor += 72
        } else {
            resident(0x60, label.data(using: .utf16LittleEndian)!)
            resident(0x70, Data([0, 0, 0, 0, 0, 0, 0, 0, 3, 1, dirty ? 1 : 0, 0]))
        }
        write(UInt32.max, at: cursor, in: &record)
        record.replaceSubrange(0..<4, with: "FILE".utf8)
        for (offset, value) in [(4, 48), (6, 3), (16, 1), (20, firstAttributes), (22, 1)] {
            write(UInt16(value), at: offset, in: &record)
        }
        write(stamp, at: 48, in: &record)
        for (index, trailer) in [510, 1_022].enumerated() {
            let original = Data(record[trailer..<(trailer + 2)]), entry = 50 + 2 * index
            record.replaceSubrange(entry..<(entry + 2), with: original)
            write(stamp, at: trailer, in: &record)
        }
        write(UInt32(cursor + 8), at: 24, in: &record)
        write(UInt32(1_024), at: 28, in: &record)
        write(number, at: 44, in: &record)
        return record
    }

    private static func sealExFAT(_ region: inout Data, sector: Int) {
        let checksumStart = 11 * sector
        let checksum = (0..<checksumStart).filter { ![106, 107, 112].contains($0) }.reduce(UInt32.zero) {
            $0.rotateRightOne &+ UInt32(region[$1])
        }
        for index in stride(from: checksumStart, to: region.count, by: 4) {
            write(checksum, at: index, in: &region)
        }
    }

    private static func write<T: FixedWidthInteger>(_ number: T, at offset: Int, in buffer: inout Data) {
        withUnsafeBytes(of: number.littleEndian) { buffer.replaceSubrange(offset..<(offset + $0.count), with: $0) }
    }

    private static func sealedAPFSBlock(_ body: Data) -> Data {
        var first: UInt64 = 0, second: UInt64 = 0
        let modulus: UInt64 = 0xffff_ffff
        body.withUnsafeBytes { buffer in
            for offset in stride(from: 8, to: body.count, by: 4) {
                first += UInt64(UInt32(littleEndian: buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
                second += first
            }
        }
        let low = modulus - (first + second) % modulus
        let high = modulus - (first + low) % modulus
        var result = body
        write(low | high << 32, at: 0, in: &result)
        return result
    }

    private static func apfsVolumeImage() -> Data {
        let block = 4_096
        let txn: UInt64 = 10
        var image = Data(count: 32 * block)
        func blank(_ object: UInt64, _ type: UInt32, _ subtype: UInt32 = 0, transaction: UInt64 = txn) -> Data {
            var bytes = Data(count: block)
            write(object, at: 8, in: &bytes)
            write(transaction, at: 16, in: &bytes)
            write(type, at: 24, in: &bytes)
            write(subtype, at: 28, in: &bytes)
            return bytes
        }
        func set(_ data: Data, at index: Int) {
            image.replaceSubrange((index * block)..<((index + 1) * block), with: sealedAPFSBlock(data))
        }
        var header = blank(1, 0x8000_0001)
        header.replaceSubrange(32..<36, with: "NXSB".utf8)
        header[72] = 1
        for (offset, value) in [(36, 4_096), (104, 4), (128, 2), (140, 2), (180, 3)] {
            write(UInt32(value), at: offset, in: &header)
        }
        for (offset, value) in [(40, 32), (64, 2), (112, 1), (160, 8), (184, 1_026), (200, 1_033)] {
            write(UInt64(value), at: offset, in: &header)
        }
        set(header, at: 0)
        var descriptor = blank(1, 0x4000_000c)
        write(UInt32(1), at: 32, in: &descriptor); write(UInt32(1), at: 36, in: &descriptor)
        set(descriptor, at: 1); set(header, at: 2)
        var map = blank(8, 0x4000_000b)
        write(UInt32(1), at: 32, in: &map)
        write(UInt32(0x4000_0002), at: 40, in: &map)
        write(UInt64(9), at: 48, in: &map)
        set(map, at: 8)
        let info = block - 40
        var tree = blank(9, 0x4000_0002, 11)
        write(UInt16(7), at: 32, in: &tree); write(UInt32(3), at: 36, in: &tree)
        write(UInt16(16), at: 42, in: &tree)
        write(UInt16(48), at: 44, in: &tree); write(UInt16(info - 48 - 72 - 48), at: 46, in: &tree)
        for (offset, value) in [(0, 0x12), (4, block), (8, 16), (12, 16)] {
            write(UInt32(value), at: info + offset, in: &tree)
        }
        write(UInt64(3), at: info + 24, in: &tree); write(UInt64(1), at: info + 32, in: &tree)
        let rows: [(oid: UInt64, revision: UInt64, address: UInt64, slot: UInt32, title: String, files: UInt64, snapshots: UInt64)] = [
            (1026, 9, 10, 0, "Old Volume", 2, 0), (1026, 10, 11, 0, "Checked Volume", 11, 2),
            (1033, 10, 12, 2, "Other Volume", 3, 0),
        ]
        for (index, row) in rows.enumerated() {
            let key = index * 16, value = (index + 1) * 16
            write(UInt16(key), at: 56 + index * 4, in: &tree)
            write(UInt16(value), at: 58 + index * 4, in: &tree)
            write(row.oid, at: 72 + key, in: &tree); write(row.revision, at: 80 + key, in: &tree)
            write(UInt32(block), at: info - value + 4, in: &tree); write(row.address, at: info - value + 8, in: &tree)
            var volume = blank(row.oid, 13, transaction: row.revision)
            volume.replaceSubrange(32..<36, with: "APSB".utf8)
            write(row.slot, at: 36, in: &volume)
            write(UInt64(16), at: 40, in: &volume)
            write(UInt16(row.slot == 0 ? 1 : 64), at: 964, in: &volume)
            volume[1_008] = 8
            if row.slot == 0 {
                write(UInt64(1), at: 56, in: &volume)
                write(UInt64(3), at: 72, in: &volume)
                write(UInt64(12), at: 80, in: &volume)
            }
            write(UInt64(row.slot == 0 ? 7 : 5), at: 88, in: &volume)
            write(row.files, at: 184, in: &volume); write(row.snapshots, at: 216, in: &volume)
            volume[240] = UInt8(index + 1)
            volume.replaceSubrange(704..<(704 + row.title.utf8.count), with: row.title.utf8)
            set(volume, at: Int(row.address))
        }
        set(tree, at: 9)
        return image
    }

    private static func apfsImageWithIndexedMap() -> Data {
        let block = 4_096
        var image = apfsVolumeImage()
        func set(_ address: UInt64, level: UInt16, transaction: UInt64 = 10,
                 rows: [(object: UInt64, revision: UInt64, value: UInt64)]) {
            let isRoot = address == 9, leaf = level == 0
            let end = isRoot ? block - 40 : block, width = leaf ? 16 : 8
            var node = Data(count: block)
            write(address, at: 8, in: &node); write(transaction, at: 16, in: &node)
            write(UInt32(isRoot ? 0x4000_0002 : 0x4000_0003), at: 24, in: &node)
            write(UInt32(11), at: 28, in: &node)
            write(UInt16(4 + (isRoot ? 1 : 0) + (leaf ? 2 : 0)), at: 32, in: &node)
            write(level, at: 34, in: &node)
            write(UInt32(rows.count), at: 36, in: &node); write(UInt16(16), at: 42, in: &node)
            let keys = 16 * rows.count, firstValue = end - width * rows.count
            write(UInt16(keys), at: 44, in: &node); write(UInt16(firstValue - 72 - keys), at: 46, in: &node)
            for (index, row) in rows.enumerated() {
                let key = index * 16, value = (index + 1) * width
                write(UInt16(key), at: 56 + index * 4, in: &node); write(UInt16(value), at: 58 + index * 4, in: &node)
                write(row.object, at: 72 + key, in: &node); write(row.revision, at: 80 + key, in: &node)
                if leaf { write(UInt32(block), at: end - value + 4, in: &node) }
                write(row.value, at: end - value + (leaf ? 8 : 0), in: &node)
            }
            if isRoot {
                for (offset, value) in [(0, 0x10), (4, block), (8, 16), (12, 16)] { write(UInt32(value), at: end + offset, in: &node) }
                write(UInt64(3), at: end + 24, in: &node); write(UInt64(6), at: end + 32, in: &node)
            }
            let offset = Int(address) * block
            image.replaceSubrange(offset..<(offset + block), with: sealedAPFSBlock(node))
        }
        set(9, level: 2, rows: [(1026, 9, 13), (1033, 10, 16)])
        set(13, level: 1, rows: [(1026, 9, 14), (1026, 10, 15)])
        set(14, level: 0, transaction: 9, rows: [(1026, 9, 10)])
        set(15, level: 0, rows: [(1026, 10, 11)])
        set(16, level: 1, rows: [(1033, 10, 17)])
        set(17, level: 0, rows: [(1033, 10, 12)])
        return image
    }

    private static func read(_ data: Data) throws -> RawDiskImageLayout {
        try .readLayout(byteCount: UInt64(data.count)) { offset, count in
            let start = Int(offset)
            return data.subdata(in: start..<(start + count))
        }
    }

    private static func addHFSHeaders(to bytes: inout Data, start: Int, end: Int, isHFSX: Bool) {
        let blockCount = UInt32((end - start) / 4_096)
        var header = Data(count: 512)
        writeBig(UInt32(isHFSX ? 0x4858_0005 : 0x482b_0004), at: 0, in: &header)
        writeBig(UInt32(1 << 13), at: 4, in: &header)
        writeBig(UInt32(1), at: 12, in: &header)
        writeBig(UInt32(4_096), at: 40, in: &header)
        writeBig(blockCount, at: 44, in: &header)
        writeBig(blockCount - 3, at: 48, in: &header)
        bytes.replaceSubrange((start + 1_024)..<(start + 1_536), with: header)
        writeBig(blockCount - 2, at: 48, in: &header) // The alternate's free count can lag.
        bytes.replaceSubrange((end - 1_024)..<(end - 512), with: header)
    }

    private static func ext4Header(blockBytes: Int, capacity: UInt64, checksumFeature: Bool = true, invalidInodes: Bool = false,
                                   label: [UInt8] = [], uuid: UUID? = nil, readOnly: Bool = false) -> Data {
        var body = Data(count: 1_024)
        let exponent = UInt32(blockBytes.trailingZeroBitCount - 10)
        let firstBlock = blockBytes == 1_024 ? 1 : 0
        let blocks = Int(capacity) / blockBytes
        let blocksPerGroup = 8 * blockBytes
        let groups = (blocks - firstBlock - 1) / blocksPerGroup + 1
        write(UInt32(invalidInodes ? groups * 256 + 1 : groups * 256), at: 0, in: &body)
        write(UInt32(capacity / UInt64(blockBytes)), at: 4, in: &body)
        write(UInt32(5), at: 0x0c, in: &body)
        write(UInt32(60), at: 0x10, in: &body)
        write(UInt32(firstBlock), at: 0x14, in: &body)
        write(exponent, at: 0x18, in: &body)
        write(exponent, at: 0x1c, in: &body)
        write(UInt32(blocksPerGroup), at: 0x20, in: &body)
        write(UInt32(blocksPerGroup), at: 0x24, in: &body)
        write(UInt32(256), at: 0x28, in: &body)
        write(UInt16(0xef53), at: 0x38, in: &body)
        write(UInt16(2), at: 0x3a, in: &body)
        write(UInt32(1), at: 0x4c, in: &body)
        write(UInt16(256), at: 0x58, in: &body)
        write(UInt32(4), at: 0x5c, in: &body)
        write(UInt32(0xc4), at: 0x60, in: &body)
        write(UInt32((checksumFeature ? 0x0400 : 0) | (readOnly ? 0x1000 : 0)), at: 0x64, in: &body)
        if let uuid { withUnsafeBytes(of: uuid.uuid) { body.replaceSubrange(0x68..<0x78, with: $0) } }
        body.replaceSubrange(0x78..<(0x78 + label.count), with: label)
        write(UInt16(64), at: 0xfe, in: &body)
        body[0x175] = 1
        let crcTable = (0..<256).map { index in
            (0..<8).reduce(UInt32(index)) { value, _ in value >> 1 ^ (value & 1 == 0 ? 0 : 0x82f6_3b78) }
        }
        let crc = body.prefix(1_020).reduce(UInt32.max) { value, byte in
            value >> 8 ^ crcTable[Int(value & 255) ^ Int(byte)]
        }
        write(crc, at: 1_020, in: &body)
        return body
    }

    private static func copyableAPFSExtent(fusion: Bool, roleFree: Bool = false, reportedLength: Int = 1 << 20) -> Data {
        let block = 4_096, length = 1 << 20
        var extent = apfsVolumeImage()
        extent.append(Data(count: length - extent.count))
        for index in [0, 2] {
            let offset = (index * block)..<((index + 1) * block)
            var header = extent.subdata(in: offset)
            write(UInt64(reportedLength / block), at: 40, in: &header)
            if fusion { header[0x500] = 1 }
            extent.replaceSubrange(offset, with: sealedAPFSBlock(header))
        }
        if roleFree {
            for index in [10, 11, 12] {
                let offset = (index * block)..<((index + 1) * block)
                var volume = extent.subdata(in: offset)
                write(UInt64(0), at: 40, in: &volume)
                write(UInt16(0), at: 964, in: &volume)
                extent.replaceSubrange(offset, with: sealedAPFSBlock(volume))
            }
        }
        extent[length - 1] = 0x42
        return extent
    }

    private static func image(sector: Int, overlapping: Bool = false, hfs: Bool = false, linux: Bool = false,
        microsoft: Bool = false, partitionName: [UInt16] = [], apfsExtent: Data? = nil, fullGUIDTable: Bool = false,
        secondPartitionLBAs: Range<Int>? = nil, diskSectors: Int? = nil, dataPartitionName: [UInt16] = []) -> Data {
        func crc(_ data: Data) -> UInt32 {
            data.withUnsafeBytes { UInt32(truncatingIfNeeded: zlib.crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count))) }
        }
        let lastAPFS = apfsExtent.map { 40 + $0.count / sector - 1 }
        let standardLastLBA: Int
        if let lastAPFS {
            let requiredSectors = lastAPFS + 9
            let alignedSectors = (requiredSectors + 511) / 512 * 512
            standardLastLBA = alignedSectors - 1
        } else {
            standardLastLBA = linux ? 8_191 : 127
        }
        let lastLBA: Int = diskSectors.map { $0 - 1 } ?? standardLastLBA
        let tableSectors = fullGUIDTable ? 16_384 / sector : 1
        let lastUsable = lastLBA - (fullGUIDTable ? tableSectors + 1 : 8)
        var image = Data(count: (lastLBA + 1) * sector)
        image[450] = 0xee; image[510] = 0x55; image[511] = 0xaa
        write(UInt32(1), at: 454, in: &image)
        write(UInt32(lastLBA), at: 458, in: &image)
        var table = Data(count: fullGUIDTable ? 16_384 : 512)
        table.replaceSubrange(0..<16, with: [0x28, 0x73, 0x2a, 0xc1, 0x1f, 0xf8, 0xd2, 0x11, 0xba, 0x4b, 0, 0xa0, 0xc9, 0x3e, 0xc9, 0x3b])
        let format: [UInt8] = if hfs { [0, 0x53, 0x46, 0x48, 0, 0, 0xaa, 0x11, 0xaa, 0x11, 0, 0x30, 0x65, 0x43, 0xec, 0xac] }
            else if linux { [0xaf, 0x3d, 0xc6, 0x0f, 0x83, 0x84, 0x72, 0x47, 0x8e, 0x79, 0x3d, 0x69, 0xd8, 0x47, 0x7d, 0xe4] }
            else if microsoft { [0xa2, 0xa0, 0xd0, 0xeb, 0xe5, 0xb9, 0x33, 0x44, 0x87, 0xc0, 0x68, 0xb6, 0xb7, 0x26, 0x99, 0xc7] }
            else { [0xef, 0x57, 0x34, 0x7c, 0, 0, 0xaa, 0x11, 0xaa, 0x11, 0, 0x30, 0x65, 0x43, 0xec, 0xac] }
        table.replaceSubrange(128..<144, with: format)
        table[16] = 2; table[144] = 3
        for (index, unit) in partitionName.prefix(36).enumerated() { write(unit, at: 56 + 2 * index, in: &table) }
        for (index, unit) in dataPartitionName.prefix(36).enumerated() { write(unit, at: 184 + 2 * index, in: &table) }
        write(UInt64(34), at: 32, in: &table)
        write(UInt64(overlapping ? 41 : 39), at: 40, in: &table)
        write(UInt64(secondPartitionLBAs?.lowerBound ?? 40), at: 160, in: &table)
        let lastPartitionLBA = secondPartitionLBAs.map { $0.upperBound - 1 } ?? (lastAPFS ?? lastUsable)
        write(UInt64(lastPartitionLBA), at: 168, in: &table)
        for (lba, alternate, entries) in [(1, lastLBA, 2), (lastLBA, 1, lastLBA - tableSectors)] {
            var header = Data(count: 92)
            header.replaceSubrange(0..<8, with: "EFI PART".utf8)
            write(UInt32(0x10000), at: 8, in: &header)
            write(UInt32(92), at: 12, in: &header)
            write(UInt64(lba), at: 24, in: &header)
            write(UInt64(alternate), at: 32, in: &header)
            write(UInt64(34), at: 40, in: &header)
            write(UInt64(lastUsable), at: 48, in: &header)
            header[56] = 1
            write(UInt64(entries), at: 72, in: &header)
            write(UInt32(fullGUIDTable ? 128 : 4), at: 80, in: &header)
            write(UInt32(128), at: 84, in: &header)
            write(crc(table), at: 88, in: &header)
            write(crc(header), at: 16, in: &header)
            image.replaceSubrange((lba * sector)..<(lba * sector + header.count), with: header)
            image.replaceSubrange((entries * sector)..<(entries * sector + table.count), with: table)
        }
        guard !hfs, !linux, !microsoft else { return image }
        let offset = 40 * sector
        if let apfsExtent {
            image.replaceSubrange(offset..<(offset + apfsExtent.count), with: apfsExtent)
            return image
        }
        write(UInt64(0x3b06103c02a6876b), at: offset, in: &image)
        write(UInt64(1), at: offset + 8, in: &image)
        write(UInt32(0x80000001), at: offset + 24, in: &image)
        image.replaceSubrange((offset + 32)..<(offset + 36), with: "NXSB".utf8)
        write(UInt32(4_096), at: offset + 36, in: &image)
        write(UInt64(8), at: offset + 40, in: &image)
        return image
    }
}

private extension UInt32 {
    var rotateRightOne: UInt32 { self >> 1 | self << 31 }
}
