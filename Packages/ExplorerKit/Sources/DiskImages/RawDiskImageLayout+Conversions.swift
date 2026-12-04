import CryptoKit
import Darwin
import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
import Foundation
import zlib

/// A checked on-disk partition map. It has no attachment or format authority.

extension RawDiskImageLayout {
    @_spi(ApplicationOwnership)
    public static func supportsGUIDSectorConversion(_ row: FileEntry) -> Bool {
        supportsGUIDRecovery(row) && (row.byteCount ?? 0) >= 64 << 20 && (row.byteCount ?? 0).isMultiple(of: 4_096)
    }

    @_spi(ApplicationOwnership)
    public static func inspectGUIDSectorConversion(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> GUIDSectorConversion {
        guard supportsGUIDSectorConversion(row) else { throw Failure.unsupported }
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, count in
            func read(_ offset: UInt64, _ length: Int) throws -> Data {
                try Task.checkCancellation()
                return try RawDiskImageLayout.read(fd, offset: offset, length: length)
            }
            let plan = GUIDSectorConversion(image: try checkedGUIDImage(byteCount: count, read: read))
            guard [512, 4_096].contains(plan.sourceSectorBytes) else { throw Failure.unsupported }
            _ = try plan.transformation(read: read)
            return plan
        }
    }

    @_spi(ApplicationOwnership)
    public struct FixedVHDConversion: Sendable, CustomReflectable {
        let source: RawDiskImageLayout
        let sourceFooter: Data?
        public var sourceIsVHD: Bool { sourceFooter != nil }
        public var byteCount: UInt64 { source.byteCount }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func prepareCopy(of row: FileEntry, named name: String, observing selection: FileOperationSelection,
                                excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            guard RawDiskImageLayout.supportsFixedVHDConversion(row),
                  (row.url.pathExtension.lowercased() == "vhd") == sourceIsVHD,
                  row.byteCount == Int64(byteCount + UInt64(sourceIsVHD ? FixedVHDFooter.size : 0))
            else { throw FileOperationFailure.invalidRequest }
            let footer: Data? = try sourceIsVHD ? nil : FixedVHDFooter.make(capacity: byteCount)
            do {
                return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots,
                    outputFormat: sourceIsVHD ? .raw : .fixedVHD) { fd, count, check in
                    func read(_ offset: UInt64, _ length: Int) throws -> Data {
                        try check()
                        return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                    }
                    let size = UInt64(count)
                    let fresh = try RawDiskImageLayout.fixedVHDConversion(byteCount: size, sourceIsVHD: sourceIsVHD, read: read)
                    guard fresh.source == source, fresh.sourceFooter == sourceFooter else { throw FileOperationFailure.sourceChanged }
                    let outputSize = byteCount + UInt64(footer?.count ?? 0)
                    let changes: [DiskImageCopyLayout.Replacement] = footer.map { [.init(offset: byteCount, bytes: $0)] } ?? []
                    let output = DiskImageCopyLayout(range: 0..<byteCount, outputByteCount: outputSize, replacements: changes)
                    let projection = try RawDiskImageLayout.readImage(byteCount: outputSize, checkingOpticalVolume: true,
                        checkingFixedVHD: footer != nil) { offset, length in
                            try output.readProjection(at: offset, count: length, readingSource: read)
                        }
                    guard projection.imageFormat == (sourceIsVHD ? .raw : .fixedVHD),
                          projection.wrapped(as: .raw) == source.wrapped(as: .raw) else { throw Failure.invalidLayout }
                    return output
                }
            } catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
            catch ResidentLocalFileSource.Failure.unavailable { throw FileOperationFailure.unsupported }
            catch ResidentLocalFileSource.Failure.tooLarge { throw FileOperationFailure.unsupported }
            catch is Failure { throw FileOperationFailure.sourceChanged }
        }
    }

    @_spi(ApplicationOwnership)
    public static func supportsFixedVHDConversion(_ row: FileEntry) -> Bool {
        guard supportsLinearPartitionCopy(row), let bytes = row.byteCount, bytes >= 1 << 20 else { return false }
        if row.url.pathExtension.lowercased() == "vhd" {
            return bytes.isMultiple(of: 512) && bytes <= (1 << 30) + 512
        }
        return bytes <= (1 << 30) - 512 && bytes.isMultiple(of: Int64(FixedVHDFooter.exactGeometryAlignment))
    }

    @_spi(ApplicationOwnership)
    public static func inspectFixedVHDConversion(_ row: FileEntry, excluding roots: [URL],
        retaining access: (any Sendable)? = nil) async throws -> FixedVHDConversion {
        guard supportsFixedVHDConversion(row) else { throw Failure.unsupported }
        let vhd = row.url.pathExtension.lowercased() == "vhd"
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, bytes in
            try fixedVHDConversion(byteCount: bytes, sourceIsVHD: vhd) { offset, length in
                try Task.checkCancellation()
                return try read(fd, offset: offset, length: length)
            }
        }
    }

    static func fixedVHDConversion(byteCount: UInt64, sourceIsVHD: Bool,
        read: (UInt64, Int) throws -> Data) throws -> FixedVHDConversion {
        let footerBytes = UInt64(FixedVHDFooter.size)
        guard (UInt64(1 << 20)...UInt64((1 << 30) + 512)).contains(byteCount),
              byteCount.isMultiple(of: 512) else { throw Failure.unsupported }
        let footer: Data?
        if sourceIsVHD {
            let bytes = try read(byteCount - footerBytes, FixedVHDFooter.size)
            guard bytes.count == FixedVHDFooter.size, bytes[84] == 0 else { throw Failure.unsupported }
            footer = bytes
        } else { footer = nil }
        let guest = byteCount - (sourceIsVHD ? footerBytes : 0)
        let shape = try readImage(byteCount: byteCount, checkingOpticalVolume: !sourceIsVHD, checkingFixedVHD: sourceIsVHD, read: read)
        guard guest == shape.byteCount, (UInt64(1 << 20)...UInt64(1 << 30)).contains(guest),
              shape.imageFormat == (sourceIsVHD ? .fixedVHD : .raw), shape.logicalSectorBytes == 512,
              shape.scheme == .guid || shape.scheme == .masterBootRecord,
              shape.opticalVolume == nil, !shape.hasUnverifiedEmbeddedMap, !shape.hasUnverifiedExtendedPartition
        else { throw Failure.unsupported }
        if sourceIsVHD {
            guard try iso9660Volume(byteCount: guest, read: read) == nil else { throw Failure.unsupported }
        } else {
            guard guest <= (1 << 30) - footerBytes else { throw Failure.unsupported }
            // The exact CHS geometry can represent the entire checked guest.
            guard guest.isMultiple(of: FixedVHDFooter.exactGeometryAlignment) else { throw Failure.unsupported }
        }
        return .init(source: shape, sourceFooter: footer)
    }

    @_spi(ApplicationOwnership)
    public struct PrimaryMBRConversion: Sendable, CustomReflectable {
        let table: PartitionAddition.Table
        let fixedVHD: DetachedFixedVHD?
        let mapped: MappedGUIDImage?
        let readOnlyDMG: PartitionAddition.CheckedReadOnlyDMG?
        public let outputByteCount: UInt64
        public var partitionCount: Int { table.layout.partitions.count }
        public var sourceContainer: String? {
            if readOnlyDMG != nil { return "read-only DMG" }
            return fixedVHD == nil ? mapped?.formatName : "fixed VHD"
        }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func prepareCopy(of row: FileEntry, named name: String, observing selection: FileOperationSelection,
            excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            let source = table.layout
            let suffix = row.url.pathExtension.lowercased()
            let mappedSuffix = ["vhdx", "qcow2"].contains(suffix) ? suffix : nil
            guard RawDiskImageLayout.supportsPrimaryMBRConversion(row), (suffix == "vhd") == (fixedVHD != nil),
                  mappedSuffix == mapped?.fileExtension,
                  RawDiskImageLayout.supportsReadOnlyDMGPartitionEdit(row) == (readOnlyDMG != nil),
                  row.byteCount == Int64(fixedVHD?.fileBytes ?? mapped?.sourceBytes ?? readOnlyDMG?.fileBytes ?? source.byteCount),
                  case .primaryMBR(_, let mbr) = table else { throw FileOperationFailure.invalidRequest }
            let diskIdentity = UUID()
            let partitionIDs = source.partitions.map { _ in UUID() }
            let planned = zip(source.partitions, partitionIDs).map { partition, identity in
                let kind: DiskImageCopyLayout.ConvertedPartition.Kind = if partition.hfsVolumeHeader != nil { .hfs }
                    else if partition.ext4Superblock != nil { .linux } else { .basicData }
                return DiskImageCopyLayout.ConvertedPartition(number: partition.id, bytes: partition.bytes,
                    label: "Partition \(partition.id)", kind: kind, identity: identity)
            }
            @Sendable func verify(_ read: (UInt64, Int) throws -> Data) throws {
                let result = try RawDiskImageLayout.readLayout(byteCount: outputByteCount, read: read)
                guard result.scheme == .guid, result.logicalSectorBytes == 512, result.diskGUID == diskIdentity,
                      result.guidUsableBytes == DiskImageCopyLayout.standardGUIDFirstUsableByte..<(outputByteCount - DiskImageCopyLayout.standardGUIDBackupBytes),
                      result.partitions.count == source.partitions.count else { throw Failure.invalidLayout }
                for (index, pair) in zip(source.partitions, result.partitions).enumerated() {
                    let (before, after) = pair
                    let kind: PartitionKind = if before.hfsVolumeHeader != nil { .macOSExtended }
                        else if before.ext4Superblock != nil { .linuxData } else { .basicData }
                    guard before.id == after.id, before.bytes == after.bytes, after.guidEntry?.identity == partitionIDs[index],
                          after.kind == kind,
                          before.fat16BootRecord == after.fat16BootRecord, before.fat32BootRecord == after.fat32BootRecord,
                          before.exFATBootRecord == after.exFATBootRecord, before.ntfsBootRecord == after.ntfsBootRecord,
                          before.ext4Superblock == after.ext4Superblock, before.hfsVolumeHeader == after.hfsVolumeHeader
                    else { throw Failure.invalidLayout }
                }
            }
            @Sendable func converting(_ read: (UInt64, Int) throws -> Data) throws -> DiskImageCopyLayout {
                try Self.validateDataPartitions(source, read: read)
                let mutation = try DiskImageCopyLayout.convertingPrimaryMBR(mbr, inputSize: source.byteCount,
                    outputSize: outputByteCount, diskIdentity: diskIdentity, partitions: planned)
                try verify { try mutation.readProjection(at: $0, count: $1, readingSource: read) }
                return mutation
            }
            if let readOnlyDMG {
                return try await readOnlyDMG.prepareRawCopy(of: row, named: name, observing: selection,
                    excluding: roots, using: operations) { fd, check in
                    do {
                        var wrapper = try readOnlyDMG.reopen(fd, check: check)
                        func readGuest(_ offset: UInt64, _ count: Int) throws -> Data {
                            try wrapper.readBytes(at: offset, length: count) {
                                try check()
                                return try RawDiskImageLayout.read(fd, offset: $0, length: $1)
                            }
                        }
                        guard try RawDiskImageLayout.checkedPartitionTable(byteCount: source.byteCount, read: readGuest) == table
                        else { throw FileOperationFailure.sourceChanged }
                        return UDIFCopyEdit(layout: try converting(readGuest)) { output, check in
                            do {
                                try verify { offset, length in
                                    try check()
                                    return try RawDiskImageLayout.read(output, offset: offset, length: length)
                                }
                            } catch is Failure { throw FileOperationFailure.destinationChanged }
                        }
                    } catch is Failure { throw FileOperationFailure.sourceChanged }
                }
            }
            return try await PartitionAddition.prepareEditedCopy(of: row, named: name, in: table, observing: selection,
                excluding: roots, using: operations, fixedVHD: fixedVHD, mapped: mapped, mappedEdit: .legacyMapToGUID) { read, _ in
                try converting(read)
            }
        }

        static func validateDataPartitions(_ image: RawDiskImageLayout, read: (UInt64, Int) throws -> Data) throws {
            let extent = Int(DiskImageCopyLayout.standardGUIDFirstUsableByte - 512)
            let bytes = try read(512, extent)
            guard bytes.count == extent else { throw Failure.changed }
            guard bytes.allSatisfy({ $0 == 0 }) else { throw Failure.unsupported }
            for part in image.partitions where part.kind == .macOSExtended {
                guard try RawDiskImageLayout.convertibleHFSFormat(part, read: read) != nil else { throw Failure.unsupported }
            }
        }
    }

    @_spi(ApplicationOwnership)
    public static func supportsPrimaryMBRConversion(_ row: FileEntry) -> Bool {
        if MappedGUIDImage.supports(row) || supportsReadOnlyDMGPartitionEdit(row) { return true }
        guard supports(row), let bytes = row.byteCount, bytes.isMultiple(of: 512) else { return false }
        let suffix = row.url.pathExtension.lowercased()
        guard ["img", "raw", "vhd"].contains(suffix) else { return false }
        let guest = bytes - (suffix == "vhd" ? Int64(FixedVHDFooter.size) : 0)
        return supportsPrimaryMBRConversion(guestBytes: UInt64(max(0, guest)))
    }

    static func supportsPrimaryMBRConversion(guestBytes: UInt64) -> Bool {
        guestBytes > UInt64(PartitionAddition.minimumSizeMiB) << 20
            && guestBytes <= (1 << 30) - DiskImageCopyLayout.standardGUIDBackupBytes
    }

    @_spi(ApplicationOwnership)
    public static func inspectPrimaryMBRConversion(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> PrimaryMBRConversion {
        guard supportsPrimaryMBRConversion(row) else { throw Failure.unsupported }
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, count in
            func read(_ offset: UInt64, _ length: Int) throws -> Data {
                try Task.checkCancellation()
                return try RawDiskImageLayout.read(fd, offset: offset, length: length)
            }
            if supportsReadOnlyDMGPartitionEdit(row) {
                let (inspection, evidence) = try checkedReadOnlyDMGSource(fileBytes: count, read: read) { capacity, guest in
                    let table = try checkedPartitionTable(byteCount: capacity, read: guest)
                    return (table, try primaryMBRConversionSize(table, read: guest))
                }
                return .init(table: inspection.0, fixedVHD: nil, mapped: nil, readOnlyDMG: evidence, outputByteCount: inspection.1)
            }
            let (table, fixedVHD, mapped) = try checkedPartitionEditTable(byteCount: count,
                extension: row.url.pathExtension.lowercased(), read: read)
            let layout = mapped?.layout
            let size = try primaryMBRConversionSize(table) { offset, length in
                if let fixedVHD { return try fixedVHD.readGuest(at: offset, count: length, using: read) }
                if let layout { return try layout.readProjection(at: offset, count: length, readingSource: read) }
                return try read(offset, length)
            }
            return .init(table: table, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: nil, outputByteCount: size)
        }
    }

    static func primaryMBRConversionSize(_ table: PartitionAddition.Table,
        read: (UInt64, Int) throws -> Data) throws -> UInt64 {
        guard case .primaryMBR(let geometry, let mbr) = table, supportsPrimaryMBRConversion(guestBytes: geometry.byteCount),
              !geometry.partitions.isEmpty, mbr[..<440].allSatisfy({ $0 == 0 }), mbr[444..<446].allSatisfy({ $0 == 0 }),
              [446, 462, 478, 494].allSatisfy({ mbr[$0] == 0 }),
              geometry.partitions.allSatisfy({ $0.bytes.lowerBound >= DiskImageCopyLayout.standardGUIDFirstUsableByte })
        else { throw Failure.unsupported }
        try PrimaryMBRConversion.validateDataPartitions(geometry, read: read)
        // Preserve the entire guest before appending the secondary GUID table.
        let unit: UInt64 = 1 << 20
        return (geometry.byteCount + DiskImageCopyLayout.standardGUIDBackupBytes + unit - 1) / unit * unit
    }

    @_spi(ApplicationOwnership)
    public struct AppleMapGUIDConversion: Sendable, Equatable, CustomReflectable {
        struct Volume: Sendable, Equatable {
            let partition: Partition
            let name: String
        }

        let table: PartitionAddition.Table
        let fixedVHD: DetachedFixedVHD?
        let mapped: MappedGUIDImage?
        let front: Data
        let volumes: [Volume]
        public let outputByteCount: UInt64
        public var partitionCount: Int { volumes.count }
        public var sourceContainer: String? { fixedVHD == nil ? mapped?.formatName : "fixed VHD" }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func prepareCopy(of row: FileEntry, named name: String, observing selection: FileOperationSelection,
            excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            let inputByteCount = table.layout.byteCount
            let suffix = row.url.pathExtension.lowercased()
            let mappedSuffix = ["vhdx", "qcow2"].contains(suffix) ? suffix : nil
            guard RawDiskImageLayout.supportsPrimaryMBRConversion(row), (suffix == "vhd") == (fixedVHD != nil),
                  mappedSuffix == mapped?.fileExtension,
                  row.byteCount == Int64(fixedVHD?.fileBytes ?? mapped?.sourceBytes ?? inputByteCount)
            else { throw FileOperationFailure.invalidRequest }
            let diskID = UUID()
            let ids = volumes.map { _ in UUID() }
            let partitions = zip(volumes, ids).map { volume, identity in
                DiskImageCopyLayout.ConvertedPartition(number: volume.partition.id, bytes: volume.partition.bytes,
                    label: volume.name, kind: .hfs, identity: identity)
            }
            let layout = try DiskImageCopyLayout.convertingApplePartitionMap(front, inputSize: inputByteCount,
                outputSize: outputByteCount, diskIdentity: diskID, partitions: partitions)
            let verify: @Sendable ((UInt64, Int) throws -> Data) throws -> Void = { read in
                let result = try RawDiskImageLayout.readLayout(byteCount: outputByteCount, read: read)
                guard result.scheme == .guid, result.logicalSectorBytes == 512, result.diskGUID == diskID,
                      result.guidUsableBytes == DiskImageCopyLayout.standardGUIDFirstUsableByte..<(outputByteCount - DiskImageCopyLayout.standardGUIDBackupBytes),
                      result.partitions.count == volumes.count else { throw Failure.invalidLayout }
                for (index, volume) in volumes.enumerated() {
                    let original = volume.partition, converted = result.partitions[index]
                    guard converted.id == original.id, converted.bytes == original.bytes, converted.kind == .macOSExtended,
                          converted.guidEntry?.identity == ids[index], converted.guidEntry?.name == volume.name,
                          converted.hfsVolumeHeader == original.hfsVolumeHeader else { throw Failure.invalidLayout }
                }
            }
            return try await PartitionAddition.prepareEditedCopy(of: row, named: name, in: table, observing: selection,
                excluding: roots, using: operations, fixedVHD: fixedVHD, mapped: mapped, mappedEdit: .legacyMapToGUID,
                checkingOutput: { fd, size, check in
                    guard size == outputByteCount else { throw FileOperationFailure.destinationChanged }
                    do {
                        try verify { offset, length in
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                        }
                    } catch is Failure { throw FileOperationFailure.destinationChanged }
                }) { read, _ in
                guard try RawDiskImageLayout.checkedAppleMapConversion(byteCount: inputByteCount,
                    fixedVHD: fixedVHD, mapped: mapped, read: read) == self else { throw Failure.changed }
                try verify { offset, length in try layout.readProjection(at: offset, count: length, readingSource: read) }
                return layout
            }
        }
    }

    /// Check a driverless 512-byte Apple Partition Map in a detached guest.
    @_spi(ApplicationOwnership)
    public static func inspectAppleMapConversion(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> AppleMapGUIDConversion? {
        guard supportsPrimaryMBRConversion(row), !supportsReadOnlyDMGPartitionEdit(row) else { return nil }
        let suffix = row.url.pathExtension.lowercased()
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, size in
            func readFile(_ offset: UInt64, _ length: Int) throws -> Data {
                try Task.checkCancellation()
                return try read(fd, offset: offset, length: length)
            }
            switch suffix {
            case "vhd":
                let fixedVHD = try DetachedFixedVHD(fileBytes: size, read: readFile)
                return try checkedAppleMapConversion(byteCount: fixedVHD.capacity, fixedVHD: fixedVHD) { offset, length in
                    try fixedVHD.readGuest(at: offset, count: length, using: readFile)
                }
            case "vhdx", "qcow2":
                let mapped = try MappedGUIDImage(extension: suffix, fileBytes: size, check: { try Task.checkCancellation() }, read: readFile)
                guard mapped.logicalSectorBytes == 512 else { return nil }
                let layout = mapped.layout
                return try checkedAppleMapConversion(byteCount: mapped.capacity, mapped: mapped) { offset, length in
                    try layout.readProjection(at: offset, count: length, readingSource: readFile)
                }
            default:
                return try checkedAppleMapConversion(byteCount: size, read: readFile)
            }
        }
    }

    static func checkedAppleMapConversion(byteCount: UInt64, fixedVHD: DetachedFixedVHD? = nil, mapped: MappedGUIDImage? = nil,
        read: (UInt64, Int) throws -> Data) throws -> AppleMapGUIDConversion? {
        let descriptor = try read(0, 512)
        guard descriptor.count == 512, descriptor.big(0, as: UInt16.self) == 0x4552 else { return nil }
        guard supportsPrimaryMBRConversion(guestBytes: byteCount), descriptor.big(2, as: UInt16.self) == 512,
              descriptor[8..<512].allSatisfy({ $0 == 0 }),
              try !read(byteCount - 512, 8).elementsEqual("conectix".utf8) else { throw Failure.unsupported }
        for width: UInt64 in [512, 1_024, 2_048, 4_096] where byteCount.isMultiple(of: width) {
            guard try !read(byteCount - width, 8).starts(with: "EFI PART".utf8) else { throw Failure.unsupported }
        }
        let table = try checkedPartitionTable(byteCount: byteCount, read: read)
        guard case .appleMap(let image, _, _) = table, image.opticalVolume == nil,
              (2...32).contains(image.partitions.count), image.partitions.first?.kind == .partitionMap,
              image.partitions.first?.id == 1 else { throw Failure.unsupported }
        let firstUsable = DiskImageCopyLayout.standardGUIDFirstUsableByte
        let front = try read(0, Int(firstUsable))
        let mapEnd = (image.partitions.count + 1) * 512
        guard front.count == Int(firstUsable), front.prefix(512).elementsEqual(descriptor),
              front[mapEnd...].allSatisfy({ $0 == 0 }) else { throw Failure.unsupported }
        var volumes: [AppleMapGUIDConversion.Volume] = []
        for partition in image.partitions.sorted(by: { $0.id < $1.id }) {
            let offset = partition.id * 512
            let record = front.subdata(in: offset..<(offset + 512))
            let status = record.big(88, as: UInt32.self)
            guard record.big(2, as: UInt16.self) == 0, record.big(80, as: UInt32.self) == 0,
                  UInt64(record.big(84, as: UInt32.self)) * 512 == UInt64(partition.bytes.count),
                  record[92...].allSatisfy({ $0 == 0 }) else { throw Failure.unsupported }
            switch partition.kind {
            case .partitionMap where status == 0x33, .freeSpace where status == 0x31: continue
            case .appleHFS where status == 0x33 || status == 0x37:
                let name = record[16..<48].prefix { $0 != 0 }
                guard partition.bytes.lowerBound >= firstUsable, partition.bytes.lowerBound.isMultiple(of: 4_096),
                      !name.isEmpty, name.allSatisfy({ (32...126).contains($0) }),
                      try convertibleHFSFormat(partition, read: read) != nil else { throw Failure.unsupported }
                volumes.append(.init(partition: partition, name: String(decoding: name, as: UTF8.self)))
            default: throw Failure.unsupported
            }
        }
        guard !volumes.isEmpty else { throw Failure.unsupported }
        let unit: UInt64 = 1 << 20
        let size = (byteCount + DiskImageCopyLayout.standardGUIDBackupBytes + unit - 1) / unit * unit
        return .init(table: table, fixedVHD: fixedVHD, mapped: mapped, front: front, volumes: volumes, outputByteCount: size)
    }

    @_spi(ApplicationOwnership)
    public struct ExtendedMBRConversion: Sendable, Equatable, CustomReflectable {
        struct Record: Sendable, Equatable {
            let offset: UInt64
            let bytes: Data
        }

        let source: RawDiskImageLayout
        let fixedVHD: DetachedFixedVHD?
        let mapped: MappedGUIDImage?
        let mbr: Data
        let extendedRecords: [Record]
        public let outputByteCount: UInt64
        public var partitionCount: Int { source.partitions.count }
        public var logicalPartitionCount: Int { extendedRecords.count }
        public var sourceContainer: String? { fixedVHD == nil ? mapped?.formatName : "fixed VHD" }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func prepareCopy(of row: FileEntry, named name: String, observing selection: FileOperationSelection,
            excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            let suffix = row.url.pathExtension.lowercased()
            let mappedSuffix = ["vhdx", "qcow2"].contains(suffix) ? suffix : nil
            let fileBytes = fixedVHD?.fileBytes ?? mapped?.sourceBytes ?? source.byteCount
            guard RawDiskImageLayout.supportsPrimaryMBRConversion(row), (suffix == "vhd") == (fixedVHD != nil),
                  mappedSuffix == mapped?.fileExtension, row.byteCount == Int64(fileBytes)
            else { throw FileOperationFailure.invalidRequest }
            let diskIdentity = UUID()
            let partitionIDs = source.partitions.map { _ in UUID() }
            let partitions = zip(source.partitions, partitionIDs).map { partition, identity in
                DiskImageCopyLayout.ConvertedPartition(number: partition.id, bytes: partition.bytes,
                    label: "Partition \(partition.id)", kind: .basicData, identity: identity)
            }
            let witnesses = extendedRecords.map { DiskImageCopyLayout.Replacement(offset: $0.offset, expecting: $0.bytes, bytes: $0.bytes) }
            let layout = try DiskImageCopyLayout.convertingExtendedMBR(mbr, records: witnesses, inputSize: source.byteCount,
                outputSize: outputByteCount, diskIdentity: diskIdentity, partitions: partitions)
            let verify: @Sendable ((UInt64, Int) throws -> Data) throws -> Void = { read in
                let result = try RawDiskImageLayout.readLayout(byteCount: outputByteCount, read: read)
                guard result.scheme == .guid, result.logicalSectorBytes == 512, result.diskGUID == diskIdentity,
                      result.guidUsableBytes == DiskImageCopyLayout.standardGUIDFirstUsableByte..<(outputByteCount - DiskImageCopyLayout.standardGUIDBackupBytes),
                      result.partitions.count == partitions.count else { throw Failure.invalidLayout }
                for (index, before) in source.partitions.enumerated() {
                    let after = result.partitions[index]
                    guard before.id == after.id, before.bytes == after.bytes, after.kind == .basicData,
                          after.guidEntry?.identity == partitionIDs[index], after.guidEntry?.name == "Partition \(before.id)",
                          before.fat32BootRecord == after.fat32BootRecord, before.exFATBootRecord == after.exFATBootRecord
                    else { throw Failure.invalidLayout }
                }
                for record in extendedRecords {
                    guard try read(record.offset, record.bytes.count) == record.bytes else { throw Failure.changed }
                }
            }
            do {
                return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots,
                    checkingOutput: { fd, size, check in
                        guard size == outputByteCount else { throw FileOperationFailure.destinationChanged }
                        do {
                            try verify { offset, length in
                                try check()
                                return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                            }
                        } catch is Failure { throw FileOperationFailure.destinationChanged }
                    }) { fd, count, check in
                        func readFile(_ offset: UInt64, _ length: Int) throws -> Data {
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                        }
                        guard UInt64(count) == fileBytes else { throw Failure.changed }
                        if let fixedVHD, try DetachedFixedVHD(fileBytes: fileBytes, read: readFile) != fixedVHD { throw Failure.changed }
                        if let mapped, try MappedGUIDImage(extension: mapped.fileExtension, fileBytes: fileBytes,
                            check: check, read: readFile) != mapped { throw Failure.changed }
                        let mappedLayout = mapped?.layout
                        func readGuest(_ offset: UInt64, _ length: Int) throws -> Data {
                            try check()
                            if let fixedVHD { return try fixedVHD.readGuest(at: offset, count: length, using: readFile) }
                            if let mappedLayout { return try mappedLayout.readProjection(at: offset, count: length, readingSource: readFile) }
                            return try readFile(offset, length)
                        }
                        let fresh = try RawDiskImageLayout.checkedExtendedMBR(byteCount: source.byteCount,
                            fixedVHD: fixedVHD, mapped: mapped, read: readGuest)
                        guard fresh == self else { throw Failure.changed }
                        try verify { offset, length in
                            try layout.readProjection(at: offset, count: length, readingSource: readGuest)
                        }
                        return try mappedLayout?.applyingMappedCapacityChange(layout) ?? layout
                    }
            } catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
            catch ResidentLocalFileSource.Failure.unavailable { throw FileOperationFailure.unsupported }
            catch ResidentLocalFileSource.Failure.tooLarge { throw FileOperationFailure.unsupported }
            catch is VHDXDiskImage.Failure { throw FileOperationFailure.sourceChanged }
            catch is Failure { throw FileOperationFailure.sourceChanged }
        }
    }

    /// Detect a complete, inactive extended chain in a detached 512-byte guest.
    @_spi(ApplicationOwnership)
    public static func inspectExtendedMBRConversion(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> ExtendedMBRConversion? {
        guard supportsPrimaryMBRConversion(row), !supportsReadOnlyDMGPartitionEdit(row) else { return nil }
        let suffix = row.url.pathExtension.lowercased()
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, size in
            func readFile(_ offset: UInt64, _ length: Int) throws -> Data {
                try Task.checkCancellation()
                return try read(fd, offset: offset, length: length)
            }
            switch suffix {
            case "vhd":
                let fixed = try DetachedFixedVHD(fileBytes: size, read: readFile)
                return try checkedExtendedMBR(byteCount: fixed.capacity, fixedVHD: fixed) { offset, length in
                    try fixed.readGuest(at: offset, count: length, using: readFile)
                }
            case "vhdx", "qcow2":
                let mapped = try MappedGUIDImage(extension: suffix, fileBytes: size, check: { try Task.checkCancellation() }, read: readFile)
                guard mapped.logicalSectorBytes == 512 else { return nil }
                let layout = mapped.layout
                return try checkedExtendedMBR(byteCount: mapped.capacity, mapped: mapped) { offset, length in
                    try layout.readProjection(at: offset, count: length, readingSource: readFile)
                }
            default:
                return try checkedExtendedMBR(byteCount: size, read: readFile)
            }
        }
    }

    static func checkedExtendedMBR(byteCount: UInt64, fixedVHD: DetachedFixedVHD? = nil, mapped: MappedGUIDImage? = nil,
        read: (UInt64, Int) throws -> Data) throws -> ExtendedMBRConversion? {
        let mbr = try read(0, 512)
        guard mbr.count == 512, mbr[510..<512].elementsEqual([0x55, 0xaa]),
              stride(from: 450, to: 510, by: 16).contains(where: { MBRPartition.isExtended(mbr[$0]) }) else { return nil }
        guard supportsPrimaryMBRConversion(guestBytes: byteCount), mbr[..<440].allSatisfy({ $0 == 0 }),
              mbr[444..<446].allSatisfy({ $0 == 0 }),
              stride(from: 446, to: 510, by: 16).allSatisfy({ offset in
                  mbr[offset] == 0 && (mbr[offset + 4] != 0 || mbr[offset..<(offset + 16)].allSatisfy { $0 == 0 })
              }) else { throw Failure.unsupported }
        let primary = try primaryMBREntries(mbr)
        let containers = primary.filter(\.isExtended)
        let minimum = DiskImageCopyLayout.standardGUIDFirstUsableByte
        guard containers.count == 1, let container = containers.first,
              primary.allSatisfy({ $0.start * 512 >= minimum && $0.end <= byteCount / 512 }) else { throw Failure.unsupported }
        var records: [ExtendedMBRConversion.Record] = []
        guard let logical = try logicalMBRPartitions(in: container, sector: 512, read: read, observing: { offset, record in
            guard offset >= minimum, record[..<446].allSatisfy({ $0 == 0 }), record[446] == 0 else { return false }
            records.append(.init(offset: offset, bytes: record))
            return true
        }), records.count == logical.count else { throw Failure.unsupported }
        let entries = (primary.filter { !$0.isExtended } + logical).sorted { $0.start < $1.start }
        let observed = try readImage(byteCount: byteCount, checkingOpticalVolume: true, read: read)
        guard observed.scheme == .masterBootRecord, observed.imageFormat == .raw, observed.logicalSectorBytes == 512,
              !observed.hasUnverifiedExtendedPartition, !observed.hasUnverifiedEmbeddedMap, observed.opticalVolume == nil,
              observed.partitions.count == entries.count else { throw Failure.unsupported }
        try PrimaryMBRConversion.validateDataPartitions(observed, read: read)
        for (entry, part) in zip(entries, observed.partitions) {
            let extent = entry.start * 512..<entry.end * 512
            guard part.id == entry.id, part.bytes == extent else { throw Failure.invalidLayout }
            if entry.type == 0x07, let volume = part.exFATBootRecord {
                guard volume.capacity == UInt64(extent.count), volume.rootMetadata != nil,
                      !volume.markedDirty, !volume.reportsMediaFailure else { throw Failure.unsupported }
            } else if [0x0b, 0x0c].contains(entry.type), let volume = part.fat32BootRecord {
                let boot = try read(extent.lowerBound, 512)
                guard volume.capacity == UInt64(extent.count), volume.allocation?.checkedMirror == true,
                      volume.allocation?.badClusters == 0, boot.count == 512,
                      boot.little(28, as: UInt32.self) == entry.start,
                      boot.little(50, as: UInt16.self) == 6, try read(extent.lowerBound + 6 * 512, 512) == boot
                else { throw Failure.unsupported }
            } else { throw Failure.unsupported }
        }
        let unit: UInt64 = 1 << 20
        let size = (byteCount + DiskImageCopyLayout.standardGUIDBackupBytes + unit - 1) / unit * unit
        return .init(source: observed, fixedVHD: fixedVHD, mapped: mapped, mbr: mbr, extendedRecords: records, outputByteCount: size)
    }

    @_spi(ApplicationOwnership)
    public struct GUIDToPrimaryMBR: Sendable, CustomReflectable {
        let image: GUIDImageResize
        let fixedVHD: DetachedFixedVHD?
        let mapped: MappedGUIDImage?
        let readOnlyDMG: PartitionAddition.CheckedReadOnlyDMG?
        public var partitionCount: Int { image.partitionCount }
        public var byteCount: UInt64 { image.byteCount }
        public var isFixedVHD: Bool { fixedVHD != nil }
        public var rawSourceFormat: String? { readOnlyDMG == nil ? mapped?.formatName : "DMG" }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func prepareCopy(of row: FileEntry, named name: String, observing selection: FileOperationSelection,
            excluding roots: [URL], using operations: RecoverableFileOperations) async throws -> ReceivedFilePlan {
            let suffix = row.url.pathExtension.lowercased()
            let mappedSuffix = ["vhdx", "qcow2"].contains(suffix) ? suffix : nil
            let fileBytes = readOnlyDMG?.fileBytes ?? fixedVHD?.fileBytes ?? mapped?.sourceBytes ?? byteCount
            guard RawDiskImageLayout.supportsGUIDToPrimaryMBR(row), (suffix == "vhd") == isFixedVHD,
                  RawDiskImageLayout.supportsReadOnlyDMGPartitionEdit(row) == (readOnlyDMG != nil), mappedSuffix == mapped?.fileExtension,
                  row.byteCount == Int64(fileBytes) else {
                throw FileOperationFailure.invalidRequest
            }
            if let readOnlyDMG {
                return try await readOnlyDMG.prepareRawCopy(of: row, named: name, observing: selection,
                    excluding: roots, using: operations, prepareEdit: checkedDMGEdit)
            }
            return try await PartitionAddition.prepareEditedCopy(of: row, named: name, in: .guid(image), observing: selection,
                excluding: roots, using: operations, fixedVHD: fixedVHD, mapped: mapped, mappedEdit: .guidToPrimaryMBR) {
                read, _ in try transformation(read: read)
            }
        }

        private func checkedDMGEdit(_ descriptor: Int32, check: @Sendable () throws -> Void) throws -> UDIFCopyEdit {
            guard let readOnlyDMG else { throw FileOperationFailure.invalidRequest }
            do {
                var wrapper = try readOnlyDMG.reopen(descriptor, check: check)
                func readGuest(_ offset: UInt64, _ length: Int) throws -> Data {
                    try wrapper.readBytes(at: offset, length: length) {
                        try check()
                        return try RawDiskImageLayout.read(descriptor, offset: $0, length: $1)
                    }
                }
                guard try RawDiskImageLayout.checkedGUIDImage(byteCount: byteCount, read: readGuest) == image else {
                    throw FileOperationFailure.sourceChanged
                }
                let layout = try transformation(read: readGuest)
                let projected = try RawDiskImageLayout.checkedPartitionTable(byteCount: byteCount) {
                    try layout.readProjection(at: $0, count: $1, readingSource: readGuest)
                }
                guard case .primaryMBR = projected else { throw Failure.invalidLayout }
                return UDIFCopyEdit(layout: layout) { output, check in
                    let actual = try RawDiskImageLayout.checkedPartitionTable(byteCount: byteCount) {
                        try check()
                        return try RawDiskImageLayout.read(output, offset: $0, length: $1)
                    }
                    guard actual == projected else { throw FileOperationFailure.destinationChanged }
                }
            } catch is Failure { throw FileOperationFailure.sourceChanged }
        }

        func transformation(read: (UInt64, Int) throws -> Data) throws -> DiskImageCopyLayout {
            let partitions = image.geometry.partitions
            guard image.sector == 512, (1...4).contains(partitions.count), image.protectiveEntry == 446,
                  image.mbr[..<446].allSatisfy({ $0 == 0 }), image.mbr[462..<510].allSatisfy({ $0 == 0 }),
                  image.primary.little(80, as: UInt32.self) == 128, image.primary.little(84, as: UInt32.self) == 128,
                  partitions.allSatisfy({ (1...4).contains($0.id) }) else { throw Failure.unsupported }
            let table = image.backup.prefix(16_384)
            let occupied = Set(partitions.map(\.id))
            for slot in 1...128 where !occupied.contains(slot) {
                let offset = (slot - 1) * 128
                guard table[offset..<(offset + 128)].allSatisfy({ $0 == 0 }) else { throw Failure.unsupported }
            }
            let planned = try partitions.map { part in
                let offset = (part.id - 1) * 128
                guard table.little(offset + 48, as: UInt64.self) == 0,
                      let type = try primaryType(of: part, read: read) else { throw Failure.unsupported }
                return (slot: part.id, bytes: part.bytes, type: type)
            }
            let head = try read(0, Int(DiskImageCopyLayout.standardGUIDFirstUsableByte))
            guard UInt64(head.count) == DiskImageCopyLayout.standardGUIDFirstUsableByte,
                  head.prefix(512) == image.mbr, head[512..<1_024] == image.primary, head.suffix(16_384) == table else {
                throw Failure.invalidLayout
            }
            let mutation = try DiskImageCopyLayout.replacingGUIDWithPrimaryMBR(front: head, backup: image.backup,
                size: byteCount, partitions: planned)
            let projected = try RawDiskImageLayout.readLayout(byteCount: byteCount) { offset, count in
                try mutation.readProjection(at: offset, count: count, readingSource: read)
            }
            guard projected.scheme == .masterBootRecord, projected.logicalSectorBytes == 512, projected.diskGUID == nil,
                  projected.partitions.count == partitions.count else { throw Failure.invalidLayout }
            for (original, converted) in zip(partitions.sorted { $0.id < $1.id }, projected.partitions.sorted { $0.id < $1.id }) {
                guard original.id == converted.id, original.bytes == converted.bytes, converted.guidEntry == nil,
                      original.fat16BootRecord == converted.fat16BootRecord, original.fat32BootRecord == converted.fat32BootRecord,
                      original.exFATBootRecord == converted.exFATBootRecord, original.ext4Superblock == converted.ext4Superblock,
                      original.ntfsBootRecord == converted.ntfsBootRecord,
                      original.hfsVolumeHeader == converted.hfsVolumeHeader else {
                    throw Failure.invalidLayout
                }
            }
            return mutation
        }

        private func primaryType(of part: Partition, read: (UInt64, Int) throws -> Data) throws -> UInt8? {
            let size = part.bytes.upperBound - part.bytes.lowerBound
            if part.kind == .macOSExtended {
                return try RawDiskImageLayout.convertibleHFSFormat(part, read: read)?.primaryMBRType
            }
            if part.kind == .linuxData, let ext4 = part.ext4Superblock, ext4.capacity == size, ext4.uuid != nil,
               !ext4.reportsErrors, !ext4.reportsJournal, !ext4.needsJournalRecovery, !ext4.markedReadOnly {
                return BlankDiskImageOptions.PartitionFormat.ext4.primaryMBRType
            }
            guard part.kind == .basicData, part.reportedDataCapacity == size else { return nil }
            if part.fat16BootRecord?.allocation?.checkedMirror == true, part.fat16BootRecord?.allocation?.badClusters == 0 {
                return BlankDiskImageOptions.PartitionFormat.fat16.primaryMBRType
            }
            if part.fat32BootRecord?.allocation?.checkedMirror == true, part.fat32BootRecord?.allocation?.badClusters == 0 {
                return BlankDiskImageOptions.PartitionFormat.fat32.primaryMBRType
            }
            if let exFAT = part.exFATBootRecord, !exFAT.markedDirty, !exFAT.reportsMediaFailure,
               exFAT.rootMetadata != nil { return BlankDiskImageOptions.PartitionFormat.exFAT.primaryMBRType }
            if image.geometry.checkedNTFSPartition(of: part) != nil { return 0x07 }
            return nil
        }
    }

    static func convertibleHFSFormat(_ part: Partition, read: (UInt64, Int) throws -> Data)
        throws -> BlankDiskImageOptions.PartitionFormat? {
        guard let header = part.hfsVolumeHeader, !header.reportsJournal, header.capacity == UInt64(part.bytes.count),
              header.format != .hfsX || header.catalogComparison != nil else { return nil }
        let start = try read(part.bytes.lowerBound, 1_536)
        let alternate = try read(part.bytes.upperBound - 1_024, 512)
        guard start.count == 1_536, alternate.count == 512 else { throw Failure.changed }
        // Require an unmounted data volume with neither boot blocks nor
        // blessed Finder folders. The last eight Finder bytes are its ID.
        let unmounted: UInt32 = 1 << 8
        let excluded: UInt32 = 1 << 7 | 1 << 11 | 1 << 13 | 1 << 14 | 1 << 15 | 1 << 30
        let primaryFlags = start.big(1_028, as: UInt32.self)
        let alternateFlags = alternate.big(4, as: UInt32.self)
        guard primaryFlags & (unmounted | excluded) == unmounted, alternateFlags & (unmounted | excluded) == unmounted,
              start.prefix(1_024).allSatisfy({ $0 == 0 }), start[1_104..<1_128].allSatisfy({ $0 == 0 }),
              alternate[80..<104].allSatisfy({ $0 == 0 }) else { return nil }
        return header.format == .hfsX ? .hfsX : .hfsPlus
    }

    @_spi(ApplicationOwnership)
    public static func supportsGUIDToPrimaryMBR(_ row: FileEntry) -> Bool {
        supportsReadOnlyDMGPartitionEdit(row) || MappedGUIDImage.supports(row)
            || supports(row) && ["img", "raw", "vhd"].contains(row.url.pathExtension.lowercased())
                && row.byteCount.map { ((1 << 20)...(1 << 30)).contains($0) && $0.isMultiple(of: 512) } == true
    }

    @_spi(ApplicationOwnership)
    public static func inspectGUIDToPrimaryMBR(_ row: FileEntry, excluding roots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> GUIDToPrimaryMBR {
        guard supportsGUIDToPrimaryMBR(row) else { throw Failure.unsupported }
        return try await inspectImageFile(row, excluding: roots, retaining: access) { fd, count in
            func read(_ offset: UInt64, _ length: Int) throws -> Data {
                try Task.checkCancellation()
                return try RawDiskImageLayout.read(fd, offset: offset, length: length)
            }
            if supportsReadOnlyDMGPartitionEdit(row) {
                let (image, evidence) = try checkedReadOnlyDMGCapacity(fileBytes: count, read: read)
                let plan = GUIDToPrimaryMBR(image: image, fixedVHD: nil, mapped: nil, readOnlyDMG: evidence)
                var wrapper = try evidence.reopen(fd, check: { try Task.checkCancellation() })
                _ = try plan.transformation { try wrapper.readBytes(at: $0, length: $1, read: read) }
                return plan
            }
            let suffix = row.url.pathExtension.lowercased()
            let fixedVHD = suffix == "vhd"
                ? try DetachedFixedVHD(fileBytes: count, read: read) : nil
            let mapped = ["vhdx", "qcow2"].contains(suffix)
                ? try MappedGUIDImage(extension: suffix, fileBytes: count, check: { try Task.checkCancellation() }, read: read) : nil
            if let mapped, mapped.logicalSectorBytes != 512 { throw Failure.unsupported }
            if fixedVHD == nil, mapped == nil, try read(count - 512, 8).elementsEqual("conectix".utf8) {
                throw Failure.unsupportedImageEncoding
            }
            let mappedLayout = mapped?.layout
            func readGuest(_ offset: UInt64, _ length: Int) throws -> Data {
                if let fixedVHD { return try fixedVHD.readGuest(at: offset, count: length, using: read) }
                if let mappedLayout { return try mappedLayout.readProjection(at: offset, count: length, readingSource: read) }
                return try read(offset, length)
            }
            let image = try checkedGUIDImage(byteCount: fixedVHD?.capacity ?? mapped?.capacity ?? count, read: readGuest)
            let plan = GUIDToPrimaryMBR(image: image, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: nil)
            _ = try plan.transformation(read: readGuest)
            return plan
        }
    }

    @_spi(ApplicationOwnership)
    public struct PartitionAddition: Sendable, CustomReflectable {
        public static let minimumSizeMiB = BlankDiskImageOptions.Size.minimumMiB

        enum MappedEdit: Equatable, Sendable { case partition, name, guidToPrimaryMBR, legacyMapToGUID }

        public struct Space: Equatable, Sendable {
            public let startByte: UInt64
            public let minimumSizeMiB: Int
            public let maximumSizeMiB: Int
            public let exactByteCount: UInt64?
            let entry: Int
        }

        enum Table: Sendable, Equatable {
            case guid(GUIDImageResize)
            case primaryMBR(RawDiskImageLayout, sector: Data)
            case appleMap(RawDiskImageLayout, descriptor: Data, entries: Data)

            var layout: RawDiskImageLayout {
                switch self {
                case .guid(let image): image.geometry
                case .primaryMBR(let layout, _), .appleMap(let layout, _, _): layout
                }
            }

            var formats: [BlankDiskImageOptions.PartitionFormat] {
                switch self {
                case .guid(let image):
                    image.sector == 512 ? BlankDiskImageOptions.PartitionFormat.allCases
                        : BlankDiskImageOptions.PartitionFormat.allCases.filter(\.supportsFourKiBSectors)
                case .primaryMBR: BlankDiskImageOptions.PartitionFormat.allCases.filter { $0.primaryMBRType != nil }
                case .appleMap: [.hfsPlus, .hfsX]
                }
            }

            var sectorSize: BlankDiskImageOptions.LogicalSectorSize {
                layout.logicalSectorBytes == 4_096 ? .fourKiB : .bytes512
            }
        }

        enum VolumeEdit: Sendable {
            case insert, initialize, replace

            func source(at extent: Range<UInt64>) -> DiskImageCopyLayout.PartitionSource {
                switch self {
                case .insert: .vacant(extent)
                case .initialize: .blankAllocatedPartition(extent)
                case .replace: .discard(extent)
                }
            }
        }

        struct CheckedReadOnlyDMG: Equatable, Sendable {
            enum Payload: Equatable, Sendable {
                case contiguous(UDIFDiskImage.ContiguousEvidence, DiskImageCopyLayout.PayloadIntegrity)
                case compressed(CheckedCompressedDMG)
            }
            let fileBytes: UInt64
            let guestBytes: UInt64
            let payload: Payload

            var isCompressed: Bool {
                if case .compressed = payload { return true }
                return false
            }

            func reopen(_ fd: Int32, check: @Sendable () throws -> Void) throws -> UDIFDiskImage {
                do {
                    switch payload {
                    case .compressed(let compressed): return try compressed.readImage(fd, check: check)
                    case .contiguous(let expected, _):
                        guard let image = try UDIFDiskImage.open(fileBytes: fileBytes, checkingContiguousPayload: true, read: {
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: $0, length: $1)
                        }), image.byteCount == guestBytes, image.contiguousEvidence == expected else {
                            throw FileOperationFailure.sourceChanged
                        }
                        return image
                    }
                } catch is Failure { throw FileOperationFailure.sourceChanged }
            }

            func verifyAPFSPartition(_ fd: Int32, extent: Range<UInt64>, scratch: URL, excluding roots: [URL],
                                     check: @Sendable () throws -> Void) throws -> Bool {
                var image = try reopen(fd, check: check)
                return try RawDiskImageLayout.verifyUDIFAPFS(&image, extent: extent, in: scratch, excluding: roots,
                    expecting: payload, check: check) {
                    try check()
                    return try RawDiskImageLayout.read(fd, offset: $0, length: $1)
                }
            }

            func prepareRawCopy(of row: FileEntry, named name: String, observing selection: FileOperationSelection,
                excluding roots: [URL], using operations: RecoverableFileOperations,
                prepareEdit: @escaping @Sendable (Int32, @Sendable () throws -> Void) throws -> UDIFCopyEdit) async throws -> ReceivedFilePlan {
                switch payload {
                case .compressed(let compressed):
                    return try await compressed.prepareRawCopy(of: row, named: name, observing: selection,
                        excluding: roots, using: operations, prepareEdit: prepareEdit)
                case .contiguous(_, let integrity):
                    return try await operations.prepareUDIFPayloadCopy(row, named: name, observing: selection, chosenCloudRoots: roots,
                        guestBytes: guestBytes, guestSHA256: integrity.sha256, validateEnvelope: { fd, check in
                            _ = try reopen(fd, check: check)
                        }, readPayload: { fd, check, consume in
                            var offset: UInt64 = 0
                            while offset < guestBytes {
                                try check()
                                let length = Int(min(64 << 10, guestBytes - offset))
                                try consume(RawDiskImageLayout.read(fd, offset: offset, length: length))
                                offset += UInt64(length)
                            }
                        }, prepareEdit: prepareEdit)
                }
            }
        }

        let table: Table
        let fixedVHD: DetachedFixedVHD?
        let mapped: MappedGUIDImage?
        let readOnlyDMG: CheckedReadOnlyDMG?
        public var isFixedVHD: Bool { fixedVHD != nil }
        public var rawSourceFormat: String? { readOnlyDMG == nil ? mapped?.formatName : "DMG" }
        public let spaces: [Space]
        public var formats: [BlankDiskImageOptions.PartitionFormat] {
            table.formats.filter { format in spaces.contains { sizes(for: format, in: $0) != nil } }
        }
        public func sizes(for format: BlankDiskImageOptions.PartitionFormat, in space: Space) -> ClosedRange<Int>? {
            guard table.formats.contains(format), spaces.contains(space) else { return nil }
            if let bytes = space.exactByteCount,
               !format.canCreateEmptyPartition(at: space.startByte..<(space.startByte + bytes), sectorSize: table.sectorSize) {
                return nil
            }
            let minimum = max(space.minimumSizeMiB, format.minimumSizeMiB(for: table.sectorSize))
            return minimum <= space.maximumSizeMiB ? minimum...space.maximumSizeMiB : nil
        }
        public var efiSystemPartitionMiB: Int { BlankDiskImageOptions.efiSystemPartitionSizeMiB(for: table.sectorSize) }

        public func canAddEFISystemPartition(in space: Space) -> Bool {
            guard case .guid(let image) = table,
                  image.sector == 512 || (image.sector == 4_096 && fixedVHD == nil && mapped == nil && readOnlyDMG == nil),
                  !image.geometry.partitions.contains(where: { $0.kind == .efi }),
                  let sizes = sizes(for: .fat32, in: space), space.exactByteCount == nil else { return false }
            return sizes.contains(efiSystemPartitionMiB)
        }

        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func prepareEFISystemPartitionCopy(of row: FileEntry, in space: Space, named name: String,
            observing selection: FileOperationSelection, excluding roots: [URL], using operations: RecoverableFileOperations)
            async throws -> ReceivedFilePlan {
            guard canAddEFISystemPartition(in: space),
                  Self.matchesImageRow(row, in: table, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: readOnlyDMG),
                  case .guid(let image) = table
            else { throw FileOperationFailure.invalidRequest }
            let sectorSize = table.sectorSize
            let length = UInt64(efiSystemPartitionMiB) << 20
            let extent = space.startByte..<(space.startByte + length)
            let entry = space.entry, label = "EFI", id = UUID()
            let changes = Self.editingGUIDEntry(in: image, entry: entry,
                type: BlankDiskImageOptions.efiSystemPartitionGUIDType, at: extent, label: label, id: id)
            let serial = UInt32.random(in: 1...UInt32.max), time = Date()
            let original = image.geometry
            let outputBytes = fixedVHD?.fileBytes ?? original.byteCount
            let verify: @Sendable ((UInt64, Int) throws -> Data) throws -> Void = { read in
                let result = try RawDiskImageLayout.readLayout(byteCount: original.byteCount, read: read)
                try Self.requireUnchangedLayout(result, except: entry, in: original)
                guard let system = result.partitions.first(where: { $0.id == entry }), system.kind == .efi,
                      system.bytes == extent, system.guidEntry?.identity == id, system.guidEntry?.name == label,
                      try Self.isEmptyEFISystemPartition(system, label: label, sectorSize: sectorSize, read: read)
                else { throw Failure.invalidLayout }
            }
            return try await Self.prepareEditedCopy(of: row, named: name, in: table,
                observing: selection, excluding: roots, using: operations, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: readOnlyDMG,
                checkingOutput: { fd, size, check in
                    guard size == outputBytes else { throw FileOperationFailure.destinationChanged }
                    do {
                        try verify { offset, length in
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                        }
                    } catch is Failure { throw FileOperationFailure.destinationChanged }
                }) { read, check in
                    let volume = try DiskImageCopyLayout.blankPartition(.fat32, at: extent, label: label, sectorSize: sectorSize,
                        serial: serial, volumeID: id, timestamp: time, includesEFIDirectory: true, check: check)
                    let mutation = DiskImageCopyLayout(range: 0..<original.byteCount,
                        replacements: (changes + volume).sorted { $0.offset < $1.offset }, partitionSource: .vacant(extent))
                    try verify { offset, length in
                        var bytes = try read(offset, length)
                        guard mutation.apply(to: &bytes, startingAt: offset) else { throw Failure.changed }
                        return bytes
                    }
                    return mutation
                }
        }

        private static func isEmptyEFISystemPartition(_ partition: Partition, label: String,
            sectorSize: BlankDiskImageOptions.LogicalSectorSize, read: (UInt64, Int) throws -> Data) throws -> Bool {
            let sectorBytes = sectorSize.rawValue, sector = UInt64(sectorBytes)
            guard let fat = partition.fat32BootRecord, let allocation = fat.allocation,
                  allocation.checkedMirror, allocation.badClusters == 0,
                  fat.capacity == UInt64(partition.bytes.count), fat.volumeLabel == label,
                  (sectorBytes...4_096).contains(fat.clusterBytes) else { return false }
            let start = partition.bytes.lowerBound
            let boot = try read(start, sectorBytes)
            guard boot.count == sectorBytes, boot.little(11, as: UInt16.self) == sector,
                  boot.little(28, as: UInt32.self) == start / sector, boot.little(44, as: UInt32.self) == 2,
                  boot.little(48, as: UInt16.self) == 1, boot.little(50, as: UInt16.self) == 6,
                  try read(start + 6 * sector, sectorBytes) == boot else { return false }
            let reserved = UInt64(boot.little(14, as: UInt16.self))
            let sectorsPerFAT = UInt64(boot.little(36, as: UInt32.self))
            let rootOffset = start + (reserved + 2 * sectorsPerFAT) * sector
            let cluster = UInt64(fat.clusterBytes)
            guard reserved == 32, sectorsPerFAT > 0, rootOffset.isMultiple(of: 4_096),
                  rootOffset + 2 * cluster <= partition.bytes.upperBound else { return false }
            let freeClusters = (partition.bytes.upperBound - rootOffset) / cluster - 2
            let info = FAT32FreeSpaceInformation.sector(freeClusters: UInt32(freeClusters), nextFree: 4)
                + Data(count: sectorBytes - 512)
            guard allocation.freeBytes == freeClusters * cluster,
                  try read(start + sector, sectorBytes) == info,
                  try read(start + 7 * sector, sectorBytes) == info else { return false }
            let root = try read(rootOffset, fat.clusterBytes), child = try read(rootOffset + cluster, fat.clusterBytes)
            let firstFAT = try read(start + reserved * sector, sectorBytes)
            guard root.count == fat.clusterBytes, child.count == fat.clusterBytes, firstFAT.count == sectorBytes,
                  firstFAT.little(8, as: UInt32.self) == 0x0fff_ffff,
                  firstFAT.little(12, as: UInt32.self) == 0x0fff_ffff else { return false }
            return root.prefix(11).elementsEqual("EFI        ".utf8) && root[11] == 0x08
                && root[32..<43].elementsEqual("EFI        ".utf8) && root[43] == 0x10
                && root.little(52, as: UInt16.self) == 0 && root.little(58, as: UInt16.self) == 3
                && root[64...].allSatisfy { $0 == 0 }
                && child.prefix(11).elementsEqual(".          ".utf8) && child[11] == 0x10
                && child.little(26, as: UInt16.self) == 3
                && child[32..<43].elementsEqual("..         ".utf8) && child[43] == 0x10
                && child.little(58, as: UInt16.self) == 0 && child[64...].allSatisfy { $0 == 0 }
        }

        public func prepareCopy(of row: FileEntry, in space: Space, format: BlankDiskImageOptions.PartitionFormat, label: String,
            sizeMiB: Int? = nil, apfsAllocation: BlankDiskImageOptions.APFSAllocation = .init(), named name: String,
            observing selection: FileOperationSelection, excluding roots: [URL], using operations: RecoverableFileOperations)
            async throws -> ReceivedFilePlan {
            guard Self.matchesImageRow(row, in: table, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: readOnlyDMG),
                  let sizes = sizes(for: format, in: space), let label = format.volumeName(label) else {
                throw FileOperationFailure.invalidRequest
            }
            let length: UInt64
            if let exact = space.exactByteCount {
                guard sizeMiB == nil else { throw FileOperationFailure.invalidRequest }
                length = exact
            } else {
                guard let sizeMiB, sizes.contains(sizeMiB) else {
                    throw FileOperationFailure.invalidRequest
                }
                length = UInt64(sizeMiB) << 20
            }
            let extent = space.startByte..<(space.startByte + length)
            return try await Self.prepareVolumeCopy(of: row, named: name, in: table, entry: space.entry, extent: extent,
                format: format, label: label, allocation: apfsAllocation, partitionID: UUID(), edit: .insert,
                observing: selection, excluding: roots, using: operations, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: readOnlyDMG)
        }

        static func matchesImageRow(_ row: FileEntry, in table: Table, fixedVHD: DetachedFixedVHD?,
            mapped: MappedGUIDImage?, readOnlyDMG: CheckedReadOnlyDMG? = nil) -> Bool {
            if let readOnlyDMG {
                return RawDiskImageLayout.supportsReadOnlyDMGPartitionEdit(row) && row.byteCount == Int64(readOnlyDMG.fileBytes)
            }
            let suffix = row.url.pathExtension.lowercased()
            let mappedSuffix = ["vhdx", "qcow2"].contains(suffix) ? suffix : nil
            return (RawDiskImageLayout.supportsPartitionAddition(row) || MappedGUIDImage.supports(row))
                && (suffix == "vhd") == (fixedVHD != nil)
                && mappedSuffix == mapped?.fileExtension
                && row.byteCount == Int64(fixedVHD?.fileBytes ?? mapped?.sourceBytes ?? table.layout.byteCount)
        }

        static func prepareVolumeCopy(of row: FileEntry, named name: String, in table: Table, entry: Int,
            extent: Range<UInt64>, format: BlankDiskImageOptions.PartitionFormat, label: String,
            allocation: BlankDiskImageOptions.APFSAllocation, partitionID: UUID, edit: VolumeEdit,
            observing selection: FileOperationSelection, excluding roots: [URL], using operations: RecoverableFileOperations,
            fixedVHD: DetachedFixedVHD?, mapped: MappedGUIDImage?, readOnlyDMG: CheckedReadOnlyDMG? = nil,
            allowingBlankPrimaryMBR: Bool = false)
            async throws -> ReceivedFilePlan {
            if format.isAPFS {
                guard case .guid(let image) = table, format.canCreateEmptyPartition(at: extent, sectorSize: table.sectorSize),
                      format.volumeName(label) == label, allocation.fits(capacityBytes: UInt64(extent.count))
                else { throw FileOperationFailure.invalidRequest }
                let volume = APFSImageVolume(extent: extent, label: label, caseSensitive: format == .apfsCaseSensitive,
                                             allocation: allocation)
                let original = table.layout
                let changes = editingGUIDEntry(in: image, entry: entry, type: format.guidType, at: extent, label: label, id: partitionID)
                let mutation = DiskImageCopyLayout(range: 0..<original.byteCount, replacements: changes,
                    partitionSource: edit.source(at: extent), authoredAPFSVolume: volume)
                return try await prepareEditedCopy(of: row, named: name, in: table, observing: selection, excluding: roots,
                    using: operations, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: readOnlyDMG, checkingOutput: { fd, size, check in
                        let result = try RawDiskImageLayout.readLayout(byteCount: fixedVHD?.capacity ?? size) { offset, length in
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                        }
                        try requireUnchangedLayout(result, except: entry, in: original)
                        guard let edited = result.partitions.first(where: { $0.id == entry }),
                              edited.guidEntry?.identity == partitionID, edited.guidEntry?.name?.utf16.elementsEqual(label.utf16) == true,
                              RawDiskImageLayout.matchesAuthoredAPFS(edited, volume: volume)
                        else { throw FileOperationFailure.destinationChanged }
                    }) { read, _ in
                        let result = try checkingChange(mutation, to: entry, in: original, read: read)
                        guard let projected = result.partitions.first(where: { $0.id == entry }), projected.kind == .apfs,
                              projected.bytes == extent, projected.apfsHeader == nil, projected.guidEntry?.identity == partitionID,
                              projected.guidEntry?.name?.utf16.elementsEqual(label.utf16) == true
                        else { throw Failure.invalidLayout }
                        return mutation
                    }
            }
            guard allocation.isDefault else { throw FileOperationFailure.invalidRequest }
            let volumeID = UUID(), serial = UInt32.random(in: 1...UInt32.max), timestamp = Date()
            return try await prepareEditedCopy(of: row, named: name, in: table,
                observing: selection, excluding: roots, using: operations, fixedVHD: fixedVHD, mapped: mapped, readOnlyDMG: readOnlyDMG,
                allowingBlankPrimaryMBR: allowingBlankPrimaryMBR) { read, check in
                try creatingVolume(in: table, entry: entry, format: format, at: extent, edit: edit,
                    label: label, id: partitionID, serial: serial, volumeID: volumeID, timestamp: timestamp, read: read, check: check)
            }
        }

        static func prepareEditedCopy(of row: FileEntry, named name: String, in table: Table,
            observing selection: FileOperationSelection, excluding roots: [URL], using operations: RecoverableFileOperations,
            fixedVHD: DetachedFixedVHD? = nil, mapped: MappedGUIDImage? = nil,
            readOnlyDMG: CheckedReadOnlyDMG? = nil,
            mappedEdit: MappedEdit = .partition,
            allowingBlankPrimaryMBR: Bool = false,
            checkingOutput: (@Sendable (Int32, UInt64, @Sendable () throws -> Void) throws -> Void)? = nil,
            checkingReadOnlyOutput: (@Sendable (Int32, UInt64, @Sendable () throws -> Void) throws -> Void)? = nil,
            editing edit: @escaping @Sendable ((UInt64, Int) throws -> Data, () throws -> Void) throws -> DiskImageCopyLayout)
            async throws -> ReceivedFilePlan {
            let byteCount = table.layout.byteCount
            let fileBytes = fixedVHD?.fileBytes ?? mapped?.sourceBytes ?? readOnlyDMG?.fileBytes ?? byteCount
            if let readOnlyDMG {
                guard fixedVHD == nil, mapped == nil, case .guid = table, table.sectorSize == .bytes512,
                      readOnlyDMG.guestBytes == byteCount else { throw FileOperationFailure.invalidRequest }
            }
            if let readOnlyDMG, case .compressed(let compressed) = readOnlyDMG.payload {
                guard case .guid(let original) = table else {
                    throw FileOperationFailure.invalidRequest
                }
                return try await compressed.prepareRawCopy(of: row, named: name, observing: selection,
                    excluding: roots, using: operations, prepareEdit: { fd, check in
                        do {
                            var wrapper = try compressed.readImage(fd, check: check)
                            func readGuest(_ offset: UInt64, _ length: Int) throws -> Data {
                                try wrapper.readMetadata(at: offset, length: length) {
                                    try check()
                                    return try RawDiskImageLayout.read(fd, offset: $0, length: $1)
                                }
                            }
                            guard try RawDiskImageLayout.checkedGUIDImage(byteCount: byteCount, read: readGuest) == original
                            else { throw FileOperationFailure.sourceChanged }
                            let layout = try edit(readGuest, check)
                            let projected = try RawDiskImageLayout.checkedGUIDImage(byteCount: byteCount) {
                                try layout.readProjection(at: $0, count: $1, readingSource: readGuest)
                            }
                            return UDIFCopyEdit(layout: layout, checkReadOnlyOutput: checkingReadOnlyOutput) { output, check in
                                let result = try RawDiskImageLayout.checkedGUIDImage(byteCount: byteCount) { offset, length in
                                    try check()
                                    return try RawDiskImageLayout.read(output, offset: offset, length: length)
                                }
                                guard result.mbr == projected.mbr, result.primary == projected.primary,
                                      result.backup == projected.backup else { throw FileOperationFailure.destinationChanged }
                                if let checkingOutput {
                                    try checkingOutput(output, byteCount, check)
                                } else if result.geometry != projected.geometry {
                                    throw FileOperationFailure.destinationChanged
                                }
                            }
                        } catch is Failure { throw FileOperationFailure.sourceChanged }
                    })
            }
            if let fixedVHD {
                // A fixed VHD has a flat 512-byte guest and a separate footer.
                // The guest edit uses the same checked map as the raw image.
                guard table.sectorSize == .bytes512, fixedVHD.capacity == byteCount
                else { throw FileOperationFailure.invalidRequest }
            }
            if let mapped {
                guard fixedVHD == nil,
                      mapped.capacity == byteCount, let logicalSectorBytes = table.layout.logicalSectorBytes,
                      mapped.logicalSectorBytes == UInt64(exactly: logicalSectorBytes)
                else { throw FileOperationFailure.invalidRequest }
            }
            let mappedLayout = mapped?.layout
            let outputVHD = mappedEdit == .legacyMapToGUID ? nil : fixedVHD
            let outputCheck: (@Sendable (Int32, UInt64, @Sendable () throws -> Void) throws -> Void)? = if let outputVHD {
                { descriptor, count, check in
                    try outputVHD.checkOutput(descriptor, fileBytes: count, check: check)
                    try checkingOutput?(descriptor, count, check)
                }
            } else { checkingOutput }
            do {
                return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots,
                    outputFormat: outputVHD == nil ? .raw : .editedFixedVHD, checkingOutput: outputCheck,
                    checkingReadOnlyOutput: checkingReadOnlyOutput) {
                    fd, count, check in
                    func read(_ offset: UInt64, _ length: Int) throws -> Data {
                        try check()
                        return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                    }
                    guard UInt64(count) == fileBytes else { throw FileOperationFailure.sourceChanged }
                    if let fixedVHD {
                        guard try DetachedFixedVHD(fileBytes: fileBytes, read: read) == fixedVHD else {
                            throw FileOperationFailure.sourceChanged
                        }
                    }
                    if let mapped {
                        guard try MappedGUIDImage(extension: mapped.fileExtension, fileBytes: fileBytes, check: check, read: read) == mapped
                        else { throw FileOperationFailure.sourceChanged }
                    }
                    if let readOnlyDMG, case .contiguous(let envelope, _) = readOnlyDMG.payload {
                        guard let image = try UDIFDiskImage.open(fileBytes: fileBytes, checkingContiguousPayload: true, read: read),
                              image.byteCount == byteCount, image.contiguousEvidence == envelope
                        else { throw FileOperationFailure.sourceChanged }
                    }
                    func readGuest(_ offset: UInt64, _ length: Int) throws -> Data {
                        if let fixedVHD { return try fixedVHD.readGuest(at: offset, count: length, using: read) }
                        if let mappedLayout {
                            return try mappedLayout.readProjection(at: offset, count: length, readingSource: read)
                        }
                        return try read(offset, length)
                    }
                    let current: Table
                    if case .guid = table { current = .guid(try RawDiskImageLayout.checkedGUIDImage(byteCount: byteCount, read: readGuest)) }
                    else {
                        current = try RawDiskImageLayout.checkedPartitionTable(byteCount: byteCount,
                            allowingBlankPrimaryMBR: allowingBlankPrimaryMBR, read: readGuest)
                    }
                    guard current == table else { throw FileOperationFailure.sourceChanged }
                    let output = try edit(readGuest, check)
                    if let readOnlyDMG, case .contiguous(_, let payload) = readOnlyDMG.payload {
                        return try output.checkingReadOnlyDMGPartitionEdit(payload, sourceBytes: fileBytes)
                    }
                    if let mappedLayout {
                        switch mappedEdit {
                        case .partition: return try mappedLayout.applyingMappedPartitionEdit(output)
                        case .name: return try mappedLayout.applyingMappedPartitionNameChange(output)
                        case .guidToPrimaryMBR: return try mappedLayout.applyingMappedGUIDToPrimaryMBR(output)
                        case .legacyMapToGUID: return try mappedLayout.applyingMappedCapacityChange(output)
                        }
                    }
                    if outputVHD != nil, case .primaryMBR = table { try output.validatePrimaryMBRPartitionEdit() }
                    return outputVHD == nil ? output : try output.retainingFixedVHDFooter(after: byteCount)
                }
            } catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
            catch ResidentLocalFileSource.Failure.unavailable { throw FileOperationFailure.unsupported }
            catch ResidentLocalFileSource.Failure.tooLarge { throw FileOperationFailure.unsupported }
            catch is VHDXDiskImage.Failure { throw FileOperationFailure.sourceChanged }
            catch is RawDiskImageLayout.Failure { throw FileOperationFailure.sourceChanged }
        }

        private static func creatingVolume(in table: Table, entry: Int, format: BlankDiskImageOptions.PartitionFormat,
            at extent: Range<UInt64>, edit: VolumeEdit, label: String, id: UUID, serial: UInt32, volumeID: UUID, timestamp: Date,
            read: (UInt64, Int) throws -> Data,
            check: () throws -> Void) throws -> DiskImageCopyLayout {
            let original = table.layout
            let changes: [DiskImageCopyLayout.Replacement]
            switch table {
            case .guid(let image): changes = editingGUIDEntry(in: image, entry: entry, type: format.guidType, at: extent, label: label, id: id)
            case .primaryMBR(_, let sector):
                if edit == .insert { changes = [try DiskImageCopyLayout.insertPrimaryMBRPartition(format, at: extent, slot: entry, in: sector)] }
                else { changes = [try DiskImageCopyLayout.retypePrimaryMBRPartition(format, slot: entry, in: sector)] }
            case .appleMap(_, _, let entries):
                guard edit != .initialize, table.formats.contains(format) else { throw Failure.unsupported }
                let record = appleMapRecord(entries, at: entry)
                let type = appleMapType(format == .hfsX ? "Apple_HFSX" : "Apple_HFS")
                var updated = record
                if edit == .insert {
                    guard isPlainAppleMapFreeSpace(record, bytes: extent) else { throw Failure.changed }
                    updated.replaceSubrange(16..<48, with: appleMapType(label))
                    updated.replaceSubrange(88..<92, with: [0, 0, 0, 0x37])
                }
                updated.replaceSubrange(48..<80, with: type)
                changes = [.init(offset: UInt64(entry * 512), expecting: record, bytes: updated)]
            }
            let volume = try DiskImageCopyLayout.blankPartition(format, at: extent, label: label, sectorSize: table.sectorSize, serial: serial,
                volumeID: volumeID, timestamp: timestamp, check: check)
            let mutation = DiskImageCopyLayout(range: 0..<original.byteCount,
                replacements: (changes + volume).sorted { $0.offset < $1.offset }, partitionSource: edit.source(at: extent))
            let result = try checkingChange(mutation, to: entry, in: original, read: read)
            guard let added = result.partitions.first(where: { $0.id == entry }), added.bytes == extent,
                  Self.matches(added, format: format, label: label) else { throw Failure.invalidLayout }
            if case .guid = table {
                guard added.guidEntry?.identity == id, added.guidEntry?.name?.utf8.elementsEqual(label.utf8) == true
                else { throw Failure.invalidLayout }
            }
            return mutation
        }

        static func removingVolume(_ partition: Partition, in table: Table, requiringBlank: Bool,
                                                 read: (UInt64, Int) throws -> Data) throws -> DiskImageCopyLayout {
            let changes: [DiskImageCopyLayout.Replacement]
            switch table {
            case .guid(let image):
                changes = rewritingGUIDTable(in: image) { entries in
                    let offset = (partition.id - 1) * 128
                    entries.resetBytes(in: offset..<(offset + 128))
                }
            case .primaryMBR(_, let sector):
                let offset = 446 + (partition.id - 1) * 16
                var updated = sector
                updated.resetBytes(in: offset..<(offset + 16))
                changes = [.init(offset: 0, expecting: sector, bytes: updated)]
            case .appleMap(_, _, let entries):
                let record = appleMapRecord(entries, at: partition.id)
                var updated = record
                updated.replaceSubrange(16..<48, with: appleMapType("Extra"))
                updated.replaceSubrange(48..<80, with: appleMapType("Apple_Free"))
                updated.replaceSubrange(88..<92, with: [0, 0, 0, 0x31])
                changes = [.init(offset: UInt64(partition.id * 512), expecting: record, bytes: updated)]
            }
            let original = table.layout
            let source: DiskImageCopyLayout.PartitionSource = requiringBlank ? .blankAllocatedPartition(partition.bytes) : .discard(partition.bytes)
            let mutation = DiskImageCopyLayout(range: 0..<original.byteCount, replacements: changes, partitionSource: source)
            let result = try checkingChange(mutation, to: partition.id, in: original, read: read)
            let replaced = result.partitions.first(where: { $0.id == partition.id })
            if case .appleMap = table {
                guard replaced?.kind == .freeSpace, replaced?.bytes == partition.bytes else { throw Failure.invalidLayout }
            } else if replaced != nil { throw Failure.invalidLayout }
            return mutation
        }

        private static func checkingChange(_ mutation: DiskImageCopyLayout, to entry: Int, in original: RawDiskImageLayout,
                                            read: (UInt64, Int) throws -> Data) throws -> RawDiskImageLayout {
            let result = try RawDiskImageLayout.readLayout(byteCount: original.byteCount) { offset, length in
                var bytes = try read(offset, length)
                guard bytes.count == length, mutation.apply(to: &bytes, startingAt: offset) else { throw Failure.changed }
                return bytes
            }
            try requireUnchangedLayout(result, except: entry, in: original)
            return result
        }

        static func requireUnchangedLayout(_ result: RawDiskImageLayout, except entry: Int, in original: RawDiskImageLayout) throws {
            try requireUnchangedLayout(result, except: [entry], in: original)
        }

        static func requireUnchangedLayout(_ result: RawDiskImageLayout, except entries: Set<Int>, in original: RawDiskImageLayout) throws {
            guard result.byteCount == original.byteCount, result.scheme == original.scheme, result.logicalSectorBytes == original.logicalSectorBytes,
                  result.diskGUID == original.diskGUID, result.guidUsableBytes == original.guidUsableBytes,
                  result.partitions.filter({ !entries.contains($0.id) }) == original.partitions.filter({ !entries.contains($0.id) })
            else { throw Failure.invalidLayout }
        }

        static func namingGUIDPartition(_ partition: Partition, label: String, in image: GUIDImageResize,
                                                     read: (UInt64, Int) throws -> Data) throws -> DiskImageCopyLayout {
            guard let details = partition.guidEntry else { throw Failure.unsupported }
            let start = (partition.id - 1) * 128 + 56
            let changes = rewritingGUIDTable(in: image) { table in
                table.resetBytes(in: start..<(start + 72))
                for (index, unit) in label.utf16.enumerated() { table.writeLittle(unit, at: start + 2 * index) }
            }
            let mutation = DiskImageCopyLayout(range: 0..<image.byteCount, replacements: changes)
            let result = try checkingChange(mutation, to: partition.id, in: image.geometry, read: read)
            try requirePartitionName(label, for: partition, details: details, in: result)
            return mutation
        }

        static func requirePartitionName(_ label: String, for partition: Partition, details: Partition.GUIDEntry,
                                                     in result: RawDiskImageLayout) throws {
            let expected = Partition(id: partition.id, kind: partition.kind, bytes: partition.bytes,
                guidEntry: .init(type: details.type, identity: details.identity, name: label), apfsHeader: partition.apfsHeader,
                fat16BootRecord: partition.fat16BootRecord, fat32BootRecord: partition.fat32BootRecord,
                exFATBootRecord: partition.exFATBootRecord, ntfsBootRecord: partition.ntfsBootRecord,
                hfsVolumeHeader: partition.hfsVolumeHeader, ext4Superblock: partition.ext4Superblock)
            guard let renamed = result.partitions.first(where: { $0.id == partition.id }), renamed == expected,
                  renamed.guidEntry?.name?.utf16.elementsEqual(label.utf16) == true else { throw Failure.invalidLayout }
        }

        private static func editingGUIDEntry(in image: GUIDImageResize, entry: Int, type: [UInt8],
                                            at extent: Range<UInt64>, label: String, id: UUID) -> [DiskImageCopyLayout.Replacement] {
            let offset = (entry - 1) * 128
            let sector = UInt64(image.sector)
            let identifier = Swift.withUnsafeBytes(of: id.uuid) { Array($0) }
            let wireID = ([3, 2, 1, 0, 5, 4, 7, 6] + Array(8..<16)).map { identifier[$0] }
            return rewritingGUIDTable(in: image) { table in
                table.replaceSubrange(offset..<(offset + 16), with: type)
                table.replaceSubrange((offset + 16)..<(offset + 32), with: wireID)
                table.writeLittle(extent.lowerBound / sector, at: offset + 32)
                table.writeLittle(extent.upperBound / sector - 1, at: offset + 40)
                table.resetBytes(in: (offset + 56)..<(offset + 128))
                for (index, unit) in label.utf16.enumerated() { table.writeLittle(unit, at: offset + 56 + 2 * index) }
            }
        }

        private static func rewritingGUIDTable(in image: GUIDImageResize, editing edit: (inout Data) -> Void) -> [DiskImageCopyLayout.Replacement] {
            let sector = UInt64(image.sector)
            let oldTable = Data(image.backup.dropLast(image.sector))
            var table = oldTable
            edit(&table)
            let oldLast = Data(image.backup.suffix(image.sector))
            var primary = image.primary, backup = oldLast
            let crc = table.crc
            primary.writeLittle(crc, at: 88)
            backup.writeLittle(crc, at: 88)
            primary.updateGUIDHeaderCRC()
            backup.updateGUIDHeaderCRC()
            return [
                .init(offset: sector, expecting: image.primary, bytes: primary),
                .init(offset: 2 * sector, expecting: oldTable, bytes: table),
                .init(offset: image.byteCount - UInt64(image.backup.count), expecting: oldTable, bytes: table),
                .init(offset: image.byteCount - sector, expecting: oldLast, bytes: backup),
            ]
        }

        static func resizingGUIDPartition(_ partition: Partition, to end: UInt64, in image: GUIDImageResize)
            -> [DiskImageCopyLayout.Replacement] {
            let offset = (partition.id - 1) * 128 + 40
            return rewritingGUIDTable(in: image) { table in
                table.writeLittle(end / UInt64(image.sector) - 1, at: offset)
            }
        }

        static func relocatingGUIDPartition(_ partition: Partition, to extent: Range<UInt64>, in image: GUIDImageResize)
            -> [DiskImageCopyLayout.Replacement] {
            let entry = (partition.id - 1) * 128
            let sector = UInt64(image.sector)
            return rewritingGUIDTable(in: image) { table in
                table.writeLittle(extent.lowerBound / sector, at: entry + 32)
                table.writeLittle(extent.upperBound / sector - 1, at: entry + 40)
            }
        }

        static func matches(_ partition: Partition, format: BlankDiskImageOptions.PartitionFormat, label: String) -> Bool {
            let capacity = partition.bytes.upperBound - partition.bytes.lowerBound
            switch format {
            case .exFAT:
                guard let volume = partition.exFATBootRecord else { return false }
                return volume.capacity == capacity && !volume.markedDirty && !volume.reportsMediaFailure
                    && volume.rootMetadata?.volumeLabel?.utf8.elementsEqual(label.utf8) == true
            case .fat16, .fat32:
                guard let volume = format == .fat16 ? partition.fat16BootRecord : partition.fat32BootRecord else { return false }
                return volume.capacity == capacity && volume.volumeLabel == label
            case .hfsPlus, .hfsX:
                guard let volume = partition.hfsVolumeHeader else { return false }
                return volume.capacity == capacity && !volume.reportsJournal
                    && volume.checkedCatalog?.volumeLabel == label && volume.checkedCatalog?.fileCount == 0
                    && (format == .hfsX ? volume.format == .hfsX && volume.catalogComparison == .caseSensitive
                        : volume.format == .hfsPlus)
            case .ext4:
                guard let volume = partition.ext4Superblock else { return false }
                return volume.capacity == capacity && volume.volumeLabel == label && volume.uuid != nil
                    && !volume.reportsJournal && !volume.reportsErrors && !volume.needsJournalRecovery && !volume.markedReadOnly
            case .apfs, .apfsCaseSensitive:
                return false
            }
        }

        static func appleMapType(_ spelling: String) -> Data {
            let name = Data(spelling.utf8)
            return name + Data(count: 32 - name.count)
        }

        static func appleMapRecord(_ entries: Data, at partition: Int) -> Data {
            let offset = (partition - 1) * 512
            return Data(entries[offset..<(offset + 512)])
        }

        static func hasPlainAppleMapData(_ record: Data, bytes: Range<UInt64>) -> Bool {
            let first = UInt64(record.big(8, as: UInt32.self))
            let count = UInt64(record.big(12, as: UInt32.self))
            return first * 512 == bytes.lowerBound && (first + count) * 512 == bytes.upperBound
                && record.big(80, as: UInt32.self) == 0 && record.big(84, as: UInt32.self) == count
                && record[92..<512].allSatisfy { $0 == 0 }
        }

        static func isPlainAppleMapFreeSpace(_ record: Data, bytes: Range<UInt64>) -> Bool {
            record[48..<80] == appleMapType("Apple_Free") && record.big(88, as: UInt32.self) == 0x31
                && hasPlainAppleMapData(record, bytes: bytes)
        }

        static func isPlainAppleMapHFS(_ partition: Partition, in entries: Data) -> Bool {
            let range = partition.bytes, length = range.upperBound - range.lowerBound
            guard partition.kind == .appleHFS, let hfs = partition.hfsVolumeHeader, hfs.capacity == length,
                  range.lowerBound.isMultiple(of: 4_096), length.isMultiple(of: 4_096),
                  length >= UInt64(minimumSizeMiB) << 20 else { return false }
            let record = appleMapRecord(entries, at: partition.id)
            return record[48..<80] == appleMapType(hfs.format == .hfsX ? "Apple_HFSX" : "Apple_HFS")
                && (record.big(88, as: UInt32.self) == 0x33 || record.big(88, as: UInt32.self) == 0x37)
                && hasPlainAppleMapData(record, bytes: range)
        }
    }

    enum MappedGUIDImage: Sendable, Equatable {
        case fixedVHDX(VHDXDiskImage.RawCopy)
        case qcow2(QCOW2DiskImage, fileBytes: UInt64)

        static func supports(_ row: FileEntry) -> Bool {
            switch row.url.pathExtension.lowercased() {
            case "vhdx": VHDXDiskImage.supportsRawCopy(row)
            case "qcow2": QCOW2Conversion.supports(row)
            default: false
            }
        }

        init(extension suffix: String, fileBytes: UInt64, check: () throws -> Void, read: (UInt64, Int) throws -> Data) throws {
            switch suffix {
            case "vhdx":
                let image = try VHDXDiskImage.rawCopy(byteCount: fileBytes, reading: read)
                guard image.metadata.allocation == .fixed else { throw Failure.unsupported }
                self = .fixedVHDX(image)
            case "qcow2":
                let image = try QCOW2DiskImage(fileBytes: fileBytes, check: check, read: read)
                guard image.capacity <= 1 << 30 else { throw Failure.unsupported }
                self = .qcow2(image, fileBytes: fileBytes)
            default: throw Failure.unsupported
            }
        }

        var sourceBytes: UInt64 {
            switch self {
            case .fixedVHDX(let image): image.sourceBytes
            case .qcow2(_, let fileBytes): fileBytes
            }
        }

        var layout: DiskImageCopyLayout {
            switch self {
            case .fixedVHDX(let image): image.layout
            case .qcow2(let image, _): image.rawCopyLayout
            }
        }

        var capacity: UInt64 {
            switch self {
            case .fixedVHDX(let image): image.metadata.capacity
            case .qcow2(let image, _): image.capacity
            }
        }

        var logicalSectorBytes: UInt64 {
            switch self {
            case .fixedVHDX(let image): UInt64(image.metadata.logicalSectorBytes)
            case .qcow2: 512
            }
        }

        var formatName: String {
            switch self {
            case .fixedVHDX: "VHDX"
            case .qcow2: "QCOW2"
            }
        }

        var fileExtension: String { formatName.lowercased() }

        func checkedPartitionCopyLayout(read: (UInt64, Int) throws -> Data) throws -> RawDiskImageLayout {
            let guest = layout
            func readGuest(_ offset: UInt64, _ length: Int) throws -> Data {
                try guest.readProjection(at: offset, count: length, readingSource: read)
            }
            let sector = try readGuest(0, 512)
            guard sector.count == 512 else { throw Failure.changed }
            if stride(from: 446, through: 494, by: 16).contains(where: { sector[$0 + 4] == 0xee }) {
                return try checkedGUIDLayout(read: read)
            }
            guard logicalSectorBytes == 512,
                  case .primaryMBR(let checked, _) = try RawDiskImageLayout.checkedPartitionTable(byteCount: capacity, read: readGuest)
            else { throw Failure.unsupported }
            return checked
        }

        func checkedGUIDLayout(read: (UInt64, Int) throws -> Data) throws -> RawDiskImageLayout {
            let guest = layout
            let checked = try RawDiskImageLayout.checkedGUIDImage(byteCount: capacity) { offset, length in
                try guest.readProjection(at: offset, count: length, readingSource: read)
            }
            guard UInt64(checked.sector) == logicalSectorBytes else { throw Failure.changed }
            return checked.geometry
        }
    }

    @_spi(ApplicationOwnership)
    public struct ImagePartitionNames: Sendable, CustomReflectable {
        let table: PartitionAddition.Table
        let fixedVHD: DetachedFixedVHD?
        let mapped: MappedGUIDImage?
        let readOnlyDMG: PartitionAddition.CheckedReadOnlyDMG?
        public let partitions: [Partition]
        public var isFixedVHD: Bool { fixedVHD != nil }
        public var rawCopySourceFormat: String? { readOnlyDMG == nil ? mapped?.formatName : "DMG" }
        public var isApplePartitionMap: Bool { table.layout.scheme == .applePartitionMap }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public func currentName(for partitionID: Int) -> String? {
            guard let partition = partitions.first(where: { $0.id == partitionID }) else { return nil }
            if case .appleMap(_, _, let entries) = table {
                return DiskImageCopyLayout.appleMapPartitionName(in: PartitionAddition.appleMapRecord(entries, at: partitionID))
            }
            return partition.guidEntry?.name
        }

        public func accepts(_ name: String, for partitionID: Int) -> Bool {
            guard let partition = partitions.first(where: { $0.id == partitionID }) else { return false }
            if isApplePartitionMap {
                return DiskImageCopyLayout.appleMapPartitionNameField(name) != nil && currentName(for: partitionID) != name
            }
            guard (1...35).contains(name.utf16.count),
                  name == name.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0)
                      || CharacterSet.newlines.contains($0) || $0.properties.generalCategory == .format }),
                  partition.guidEntry?.name?.utf16.elementsEqual(name.utf16) != true else { return false }
            return true
        }

        public func prepareCopy(of row: FileEntry, partition id: Int, label: String, named name: String,
            observing selection: FileOperationSelection, excluding roots: [URL], using operations: RecoverableFileOperations)
            async throws -> ReceivedFilePlan {
            guard accepts(label, for: id), let partition = partitions.first(where: { $0.id == id }) else {
                throw FileOperationFailure.invalidRequest
            }
            if case .appleMap(let image, let descriptor, let entries) = table {
                guard PartitionAddition.matchesImageRow(row, in: table, fixedVHD: fixedVHD, mapped: mapped),
                      let field = DiskImageCopyLayout.appleMapPartitionNameField(label) else { throw FileOperationFailure.invalidRequest }
                let original = PartitionAddition.appleMapRecord(entries, at: id)
                var updated = original
                updated.replaceSubrange(16..<48, with: field)
                let patch = DiskImageCopyLayout.Replacement(offset: UInt64(id * 512), expecting: original, bytes: updated)
                let recordOffset = (id - 1) * 512
                var revised = entries
                revised.replaceSubrange(recordOffset..<(recordOffset + 512), with: updated)
                let expected = PartitionAddition.Table.appleMap(image, descriptor: descriptor, entries: revised)
                return try await PartitionAddition.prepareEditedCopy(of: row, named: name, in: table,
                    observing: selection, excluding: roots, using: operations, fixedVHD: fixedVHD, mapped: mapped,
                    mappedEdit: .name, checkingOutput: { fd, size, check in
                        let result = try RawDiskImageLayout.checkedPartitionTable(byteCount: fixedVHD?.capacity ?? size) { offset, length in
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                        }
                        guard result == expected else { throw FileOperationFailure.destinationChanged }
                    }) { _, _ in DiskImageCopyLayout(range: 0..<image.byteCount, replacements: [patch]) }
            }
            guard case .guid(let image) = table else { throw FileOperationFailure.invalidRequest }
            if let mapped {
                return try await prepareMappedCopy(mapped, image: image, of: row, partition: partition, label: label, named: name,
                    observing: selection, excluding: roots, using: operations)
            }
            if let readOnlyDMG {
                guard PartitionAddition.matchesImageRow(row, in: table, fixedVHD: nil, mapped: nil, readOnlyDMG: readOnlyDMG),
                      let details = partition.guidEntry else { throw FileOperationFailure.invalidRequest }
                return try await PartitionAddition.prepareEditedCopy(of: row, named: name, in: table,
                    observing: selection, excluding: roots, using: operations, readOnlyDMG: readOnlyDMG,
                    checkingOutput: { fd, size, check in
                        let result = try RawDiskImageLayout.checkedGUIDImage(byteCount: size) { offset, length in
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                        }
                        try PartitionAddition.requireUnchangedLayout(result.geometry, except: partition.id, in: image.geometry)
                        try PartitionAddition.requirePartitionName(label, for: partition, details: details, in: result.geometry)
                    }) { read, _ in
                        try PartitionAddition.namingGUIDPartition(partition, label: label, in: image, read: read)
                    }
            }
            guard RawDiskImageLayout.supportsGUIDPartitionNaming(row),
                  (row.url.pathExtension.lowercased() == "vhd") == isFixedVHD,
                  row.byteCount == Int64(fixedVHD?.fileBytes ?? image.byteCount) else { throw FileOperationFailure.invalidRequest }
            return try await PartitionAddition.prepareEditedCopy(of: row, named: name, in: .guid(image),
                observing: selection, excluding: roots, using: operations, fixedVHD: fixedVHD) { read, _ in
                    try PartitionAddition.namingGUIDPartition(partition, label: label, in: image, read: read)
                }
        }

        private func prepareMappedCopy(_ container: MappedGUIDImage, image: GUIDImageResize, of row: FileEntry, partition: Partition, label: String,
            named name: String, observing selection: FileOperationSelection, excluding roots: [URL], using operations: RecoverableFileOperations)
            async throws -> ReceivedFilePlan {
            guard MappedGUIDImage.supports(row), row.byteCount == Int64(container.sourceBytes),
                  let details = partition.guidEntry else { throw FileOperationFailure.invalidRequest }
            do {
                return try await operations.prepareDiskImageCopy(row, named: name, observing: selection, chosenCloudRoots: roots,
                    checkingOutput: { fd, size, check in
                        let result = try RawDiskImageLayout.checkedGUIDImage(byteCount: size) { offset, length in
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                        }
                        try PartitionAddition.requireUnchangedLayout(result.geometry, except: partition.id, in: image.geometry)
                        try PartitionAddition.requirePartitionName(label, for: partition, details: details, in: result.geometry)
                    }) { fd, size, check in
                        func read(_ offset: UInt64, _ length: Int) throws -> Data {
                            try check()
                            return try RawDiskImageLayout.read(fd, offset: offset, length: length)
                        }
                        let checked = try MappedGUIDImage(extension: row.url.pathExtension.lowercased(),
                            fileBytes: UInt64(size), check: check, read: read)
                        guard checked == container else { throw FileOperationFailure.sourceChanged }
                        let mappedLayout = checked.layout
                        func guest(_ offset: UInt64, _ length: Int) throws -> Data {
                            try mappedLayout.readProjection(at: offset, count: length, readingSource: read)
                        }
                        let original = try RawDiskImageLayout.checkedGUIDImage(byteCount: image.byteCount, read: guest)
                        guard original == image else { throw FileOperationFailure.sourceChanged }
                        let renamed = try PartitionAddition.namingGUIDPartition(partition, label: label, in: original, read: guest)
                        return try mappedLayout.applyingMappedPartitionNameChange(renamed)
                    }
            } catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
            catch ResidentLocalFileSource.Failure.unavailable { throw FileOperationFailure.unsupported }
            catch ResidentLocalFileSource.Failure.tooLarge { throw FileOperationFailure.unsupported }
            catch is VHDXDiskImage.Failure { throw FileOperationFailure.sourceChanged }
            catch is RawDiskImageLayout.Failure { throw FileOperationFailure.sourceChanged }
        }
    }

}
