import CryptoKit
@_spi(ApplicationOwnership) @testable import DiskImages
import ExplorerCore
import Foundation
import Testing
@_spi(ApplicationOwnership) import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

struct DetachedExt4SuperblockRepairTests {
    enum Damage: Sendable, CaseIterable {
        case primary, guidBackup, vhdxPrimary, qcow2Backup, both, changedDescriptor, staleReview

        var usesGUID: Bool { self == .guidBackup || self == .vhdxPrimary || self == .qcow2Backup }
        var erasesBackup: Bool { self == .guidBackup || self == .qcow2Backup }
    }

    @Test(arguments: Damage.allCases)
    func rebuildsOneErasedSuperblockOnlyWhenTheRemainingMetadataMatches(_ damage: Damage) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let journal = root.appendingPathComponent("History")
        let engine = RecoverableFileOperations(journalDirectory: journal)
        let file = folder.appendingPathComponent("Generated.txt")
        try Data("The ext4 file remains in the same blocks.\n".utf8).write(to: file, options: .withoutOverwriting)
        let fs = LocalFileSystem()
        func listed(_ url: URL) async throws -> FileEntry {
            try #require(try await fs.boundedEntries(in: folder, within: folder).entries.first { $0.url == url })
        }
        let size = try #require(BlankDiskImageOptions.Size(rawValue: damage.usesGUID ? 144 : 132))
        let options = BlankDiskImageOptions(layout: damage.usesGUID ? .guidExt4 : .volumeExt4,
            size: size, volumeLabel: "Checked ext4", trailingUnallocatedMiB: 0)
        let selected = try await engine.observeSelection([folder, file], preventingMaterialization: true)
        let authored = try await engine.prepareBlankDiskImage(options, named: "Original.img", in: folder,
            observing: selected, including: [try await listed(file)], chosenCloudRoots: [])
        #expect(await engine.performReceivedFile(authored).result.disposition == .succeeded)
        let source = authored.destination
        let restored = folder.appendingPathComponent("Rebuilt.img")
        func digest(_ url: URL) throws -> SHA256.Digest {
            try SHA256.hash(data: Data(contentsOf: url, options: .mappedIfSafe))
        }
        func overwrite(at offset: UInt64, with bytes: Data) throws {
            let descriptor = try FileHandle(forWritingTo: source)
            defer { try? descriptor.close() }
            try descriptor.seek(toOffset: offset)
            try descriptor.write(contentsOf: bytes)
        }
        let exactOriginal = try digest(source)
        let originalLayout = try await RawDiskImageLayout.inspect(listed(source), excluding: [])
        let originalPartition = try #require(originalLayout.partitions.first { $0.ext4Superblock != nil })
        let start = originalPartition.bytes.lowerBound
        let backup = start + UInt64(128 << 20)
        let primary = start + 1_024
        try overwrite(at: damage.erasesBackup ? backup : primary, with: Data(count: 1_024))
        if damage == .both { try overwrite(at: backup, with: Data(count: 1_024)) }
        if damage == .changedDescriptor { try overwrite(at: backup + 4_096, with: Data([0xe5])) }
        let damaged = try await listed(source)
        let exactDamaged = try digest(source)
        let selectedImage: URL
        if damage == .vhdxPrimary || damage == .qcow2Backup {
            let observation = try await engine.observeSelection([folder, source], preventingMaterialization: true)
            let wrapped: ReceivedFilePlan
            if damage == .vhdxPrimary {
                let conversion = try await VHDXDiskImage.inspectFixedCopy(damaged, excluding: [])
                wrapped = try await conversion.prepareCopy(of: damaged, named: "Wrapped.vhdx",
                    observing: observation, excluding: [], using: engine)
            } else {
                let conversion = try await QCOW2Conversion.inspect(damaged, excluding: [])
                wrapped = try await conversion.prepareCopy(of: damaged, named: "Wrapped.qcow2",
                    observing: observation, excluding: [], using: engine)
            }
            #expect(await engine.performReceivedFile(wrapped).result.disposition == .succeeded)
            selectedImage = wrapped.destination
        } else { selectedImage = source }
        let selectedRow = try await listed(selectedImage)
        let exactSelected = try digest(selectedImage)

        if damage == .both || damage == .changedDescriptor {
            await #expect(throws: RawDiskImageLayout.Failure.self) { try await RawDiskImageLayout.inspectExt4SuperblockRepair(damaged, excluding: []) }
            #expect(try digest(source) == exactDamaged && !FileManager.default.fileExists(atPath: restored.path))
            return
        }
        let repair = try await RawDiskImageLayout.inspectExt4SuperblockRepair(selectedRow, excluding: [])
        #expect(repair.group == (damage.erasesBackup ? 1 : 0) && repair.volumeLabel == "Checked ext4")
        #expect(repair.partitionID == (damage.usesGUID ? originalPartition.id : nil))
        let sourceFormat = switch damage { case .vhdxPrimary: "VHDX"; case .qcow2Backup: "QCOW2"; default: nil as String? }
        #expect(repair.rawSourceFormat == sourceFormat)
        if damage == .staleReview {
            try overwrite(at: backup + 4_096, with: Data([0xfa]))
            let fresh = try await listed(source)
            let newSelection = try await engine.observeSelection([folder, source], preventingMaterialization: true)
            let changed = try digest(source)
            await #expect(throws: FileOperationFailure.sourceChanged) {
                try await repair.prepareCopy(of: fresh, named: restored.lastPathComponent, observing: newSelection, excluding: [], using: engine)
            }
            #expect(try digest(source) == changed && !FileManager.default.fileExists(atPath: restored.path))
            return
        }
        let observation = try await engine.observeSelection([folder, selectedImage], preventingMaterialization: true)
        let plan = try await repair.prepareCopy(of: selectedRow, named: restored.lastPathComponent, observing: observation, excluding: [], using: engine)
        let made = await engine.performReceivedFile(plan)
        #expect(made.result.disposition == .succeeded)
        #expect(try digest(restored) == exactOriginal && digest(source) == exactDamaged)
        let observed = try await RawDiskImageLayout.inspect(listed(restored), excluding: [])
        #expect(observed == originalLayout)
        let cold = RecoverableFileOperations(journalDirectory: journal)
        let record = try #require(made.recordID)
        #expect(await cold.undo(recordID: record).result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: restored.path))
        #expect(try digest(source) == exactDamaged)
        #expect(try digest(selectedImage) == exactSelected)
    }
}
