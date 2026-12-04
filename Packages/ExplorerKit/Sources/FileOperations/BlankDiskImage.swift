import CryptoKit
import Darwin
import ExplorerCore
import Foundation
import zlib

@_spi(ApplicationOwnership)
public struct BlankDiskImageOptions: Sendable {
    public enum Layout: CaseIterable, Sendable {
        case guid, guidFAT32, fat32, guidExFAT, mbrExFAT, volumeFAT32, volumeExFAT
        case guidFAT16, fat16, volumeFAT16, guidExFATAndFAT32, mbrExFATAndFAT32, guidEFIAndExFAT
        case volumeHFSPlus, volumeHFSX, guidHFSPlus, guidHFSX, mbrHFSPlus, mbrHFSX, opticalISO
        case appleMapHFSPlus, appleMapHFSX
        case volumeExt4, guidExt4, mbrExt4
        case volumeAPFS, volumeAPFSCaseSensitive, guidAPFS, guidAPFSCaseSensitive, guidAPFSAndExFAT, guidAPFSAndFAT32, guidAPFSAndAPFS

        public var hasVolume: Bool { self != .guid }
        public var secondVolumeFormat: PartitionFormat? {
            switch self {
            case .guidExFATAndFAT32, .mbrExFATAndFAT32, .guidAPFSAndFAT32: .fat32
            case .guidEFIAndExFAT, .guidAPFSAndExFAT: .exFAT
            case .guidAPFSAndAPFS: .apfs
            default: nil
            }
        }
        public var hasSecondVolume: Bool { secondVolumeFormat != nil }
        public var hasExFATLabel: Bool { usesExFAT || secondVolumeFormat == .fat32 && !hasGUIDAPFS }
        public var hasEFISystemPartition: Bool { self == .guidEFIAndExFAT }
        public var hasFAT32: Bool {
            self == .guidFAT32 || self == .fat32 || self == .volumeFAT32 || hasEFISystemPartition || secondVolumeFormat == .fat32
        }
        public var hasHFS: Bool {
            [.volumeHFSPlus, .volumeHFSX, .guidHFSPlus, .guidHFSX, .mbrHFSPlus, .mbrHFSX].contains(self) || usesApplePartitionMap
        }
        public var hasExt4: Bool { self == .volumeExt4 || self == .guidExt4 || self == .mbrExt4 }
        public var hasAPFS: Bool { self == .volumeAPFS || self == .volumeAPFSCaseSensitive || hasGUIDAPFS }
        public var hasGUIDAPFS: Bool {
            [.guidAPFS, .guidAPFSCaseSensitive, .guidAPFSAndExFAT, .guidAPFSAndFAT32, .guidAPFSAndAPFS].contains(self)
        }
        package var caseSensitiveAPFS: Bool { self == .volumeAPFSCaseSensitive || self == .guidAPFSCaseSensitive }
        public var isOptical: Bool { self == .opticalISO }
        public var canIncludeFiles: Bool {
            hasFAT32 || hasExFATLabel || usesFAT16 || hasHFS || hasExt4 || isOptical || self == .guidAPFSAndExFAT
        }
        public var canLeaveUnallocatedSpace: Bool { hasVolume && !isVolumeOnly && !isOptical }
        public var supportsFourKiBSectors: Bool {
            [.guid, .guidFAT32, .volumeFAT32, .guidExFAT, .volumeExFAT, .guidHFSPlus, .guidHFSX, .guidExt4].contains(self) || hasGUIDAPFS
        }
        public var minimumSizeMiB: Int {
            if hasEFISystemPartition { return BlankDiskImageOptions.efiSystemPartitionMiB + 65 }
            if hasGUIDAPFS && hasSecondVolume { return 2 * Size.minimumMiB + 2 }
            if hasGUIDAPFS { return Size.minimumMiB + 2 }
            return hasSecondVolume ? 128 : Size.minimumMiB
        }
        public func minimumSizeMiB(for sectorSize: LogicalSectorSize) -> Int {
            if sectorSize == .fourKiB, self == .guidAPFSAndFAT32 {
                return Size.minimumMiB + Layout.volumeFAT32.minimumSizeMiB(for: sectorSize) + 2
            }
            if sectorSize == .fourKiB, self == .guidFAT32 || self == .volumeFAT32 {
                // A 256 MiB volume falls below the FAT32 minimum after both FATs and reserved sectors.
                return self == .guidFAT32 ? 259 : 257
            }
            if sectorSize == .fourKiB, hasVolume, !isVolumeOnly { return max(minimumSizeMiB, Size.minimumMiB + 2) }
            return minimumSizeMiB
        }
        fileprivate var usesGUID: Bool {
            self == .guid || self == .guidFAT32 || self == .guidFAT16 || self == .guidExFAT || self == .guidExFATAndFAT32 || hasEFISystemPartition
                || self == .guidHFSPlus || self == .guidHFSX || self == .guidExt4 || hasGUIDAPFS
        }
        fileprivate var isVolumeOnly: Bool {
            self == .volumeFAT32 || self == .volumeExFAT || self == .volumeFAT16 || self == .volumeHFSPlus || self == .volumeHFSX
                || self == .volumeExt4 || self == .volumeAPFS || self == .volumeAPFSCaseSensitive
        }
        fileprivate var caseSensitiveHFS: Bool { self == .volumeHFSX || self == .guidHFSX || self == .mbrHFSX || self == .appleMapHFSX }
        fileprivate var usesApplePartitionMap: Bool { self == .appleMapHFSPlus || self == .appleMapHFSX }
        fileprivate var usesFAT16: Bool { self == .guidFAT16 || self == .fat16 || self == .volumeFAT16 }
        fileprivate var usesExFAT: Bool { self == .guidExFAT || self == .mbrExFAT || self == .volumeExFAT }
        fileprivate var mbrType: UInt8 {
            if hasHFS { return 0xaf }
            if hasExt4 { return 0x83 }
            return usesExFAT ? 0x07 : usesFAT16 ? 0x06 : 0x0c
        }
    }
    public enum IncludedFilesVolume: Equatable, Sendable { case fat16, fat32, exFAT, hfsPlus, hfsX, opticalISO, ext4 }
    public enum LogicalSectorSize: Int, CaseIterable, Sendable { case bytes512 = 512, fourKiB = 4_096 }

    public enum PartitionFormat: String, CaseIterable, Sendable {
        case exFAT, fat32 = "FAT32", fat16 = "FAT16", hfsPlus = "HFS+", hfsX = "HFSX", ext4
        case apfs = "APFS", apfsCaseSensitive = "APFS Case-sensitive"

        fileprivate var layout: Layout {
            switch self {
            case .exFAT: .volumeExFAT
            case .fat32: .volumeFAT32
            case .fat16: .volumeFAT16
            case .hfsPlus: .volumeHFSPlus
            case .hfsX: .volumeHFSX
            case .ext4: .volumeExt4
            case .apfs: .volumeAPFS
            case .apfsCaseSensitive: .volumeAPFSCaseSensitive
            }
        }

        package var guidType: [UInt8] {
            let kind: BlankDiskImageProducer.GUIDVolume.Kind = if isAPFS { .apfs }
                else if layout.hasHFS { .hfs }
                else if layout.hasExt4 { .linux } else { .basicData }
            return kind.bytes
        }

        package var primaryMBRType: UInt8? {
            switch self {
            case .exFAT, .fat32, .fat16, .ext4, .hfsPlus, .hfsX: layout.mbrType
            case .apfs, .apfsCaseSensitive: nil
            }
        }

        public func volumeName(_ input: String) -> String? {
            guard let name = BlankDiskImageOptions.normalizedVolumeLabel(input, for: layout),
                  !isAPFS || name.utf16.count <= 35 else { return nil }
            return layout.hasFAT32 || layout.usesFAT16 ? name.uppercased() : name
        }

        package var supportsFourKiBSectors: Bool { self == .fat32 || self == .exFAT || layout.hasHFS || layout.hasExt4 || isAPFS }
        package var isAPFS: Bool { layout.hasAPFS }

        package func minimumSizeMiB(for sectorSize: LogicalSectorSize) -> Int {
            layout.minimumSizeMiB(for: sectorSize)
        }

        package func canCreateEmptyPartition(at extent: Range<UInt64>, sectorSize: LogicalSectorSize = .bytes512) -> Bool {
            let length = extent.upperBound - extent.lowerBound
            let alignment: UInt64 = layout.hasHFS || layout.hasExt4 || isAPFS ? 4_096 : UInt64(sectorSize.rawValue)
            guard sectorSize != .fourKiB || supportsFourKiBSectors,
                  extent.upperBound <= 1 << 30, length >= UInt64(minimumSizeMiB(for: sectorSize)) << 20,
                  extent.lowerBound.isMultiple(of: alignment), length.isMultiple(of: alignment) else { return false }
            return !layout.hasExt4 || Ext4ImageVolume.supportsEmptyVolume(sectors: UInt32(length / 512))
        }
    }
    public struct Size: RawRepresentable, Equatable, Sendable {
        public static let minimumMiB = 64, maximumMiB = 1_024
        public static let presets = [64, 128, 256, 512, 1_024]
        public static let small = Self(128), medium = Self(256), large = Self(512)
        public let rawValue: Int

        public init?(rawValue: Int) {
            guard (Self.minimumMiB...Self.maximumMiB).contains(rawValue) else { return nil }
            self.init(rawValue)
        }

        private init(_ rawValue: Int) { self.rawValue = rawValue }
    }

    public struct APFSAllocation: Equatable, Sendable {
        public let reserveMiB: Int
        public let quotaMiB: Int

        public init(reserveMiB: Int = 0, quotaMiB: Int = 0) {
            self.reserveMiB = reserveMiB
            self.quotaMiB = quotaMiB
        }

        public func fits(capacityBytes: UInt64) -> Bool {
            let capacityMiB = capacityBytes >> 20
            return reserveMiB >= 0 && quotaMiB >= 0
                && UInt64(reserveMiB) <= capacityMiB && UInt64(quotaMiB) <= capacityMiB
                && (quotaMiB == 0 || reserveMiB <= quotaMiB)
        }

        package var isDefault: Bool { reserveMiB == 0 && quotaMiB == 0 }
    }

    public let layout: Layout
    public let size: Size
    public let volumeLabel: String
    public let secondVolumeLabel: String
    public let firstVolumeSizeMiB: Int?
    public let includedFilesVolume: IncludedFilesVolume?
    public let trailingUnallocatedMiB: Int
    public let logicalSectorSize: LogicalSectorSize
    public let apfsAllocation: APFSAllocation
    public static let maximumIncludedFiles = DiskImageInput.maximumFiles
    public static let maximumIncludedFileBytes = DiskImageInput.maximumTotalBytes
    public static let efiSystemPartitionMiB = 260
    package static func efiSystemPartitionSizeMiB(for sectorSize: LogicalSectorSize) -> Int {
        // The 4 KiB size accommodates current Windows GPT deployment guidance.
        sectorSize == .fourKiB ? 300 : efiSystemPartitionMiB
    }
    package static var efiSystemPartitionGUIDType: [UInt8] { BlankDiskImageProducer.GUIDVolume.Kind.efi.bytes }
    fileprivate static let volumeAlignmentSectors: UInt32 = 2_048
    fileprivate static let guidTableSectors: UInt64 = 32

    public init(layout: Layout, size: Size, volumeLabel: String = "UNTITLED", secondVolumeLabel: String = "COMPAT",
                firstVolumeSizeMiB: Int? = nil, includedFilesVolume: IncludedFilesVolume? = nil, trailingUnallocatedMiB: Int = 0,
                logicalSectorSize: LogicalSectorSize = .bytes512, apfsAllocation: APFSAllocation = .init()) {
        self.layout = layout
        self.size = size
        self.volumeLabel = volumeLabel
        self.secondVolumeLabel = secondVolumeLabel
        self.firstVolumeSizeMiB = firstVolumeSizeMiB
        self.includedFilesVolume = includedFilesVolume
        self.trailingUnallocatedMiB = trailingUnallocatedMiB
        self.logicalSectorSize = logicalSectorSize
        self.apfsAllocation = apfsAllocation
    }

    public static func maximumTrailingUnallocatedMiB(for size: Size, layout: Layout, logicalSectorSize: LogicalSectorSize = .bytes512) -> Int {
        layout.canLeaveUnallocatedSpace ? max(0, size.rawValue - layout.minimumSizeMiB(for: logicalSectorSize)) : 0
    }

    public static func pairedFirstVolumeSizeRange(for size: Size, layout: Layout, trailingUnallocatedMiB: Int = 0,
                                                  logicalSectorSize: LogicalSectorSize = .bytes512) -> ClosedRange<Int>? {
        guard layout.hasSecondVolume, !layout.hasEFISystemPartition,
              logicalSectorSize == .bytes512 || layout.supportsFourKiBSectors,
              size.rawValue >= layout.minimumSizeMiB(for: logicalSectorSize),
              (0...maximumTrailingUnallocatedMiB(for: size, layout: layout, logicalSectorSize: logicalSectorSize))
                  .contains(trailingUnallocatedMiB) else { return nil }
        // Leave room for the 1 MiB start, two full volumes, and any trailing GPT.
        let minimum = layout.hasAPFS ? Size.minimumMiB : 63
        let secondMinimum = layout.hasAPFS ? layout.secondVolumeFormat?.minimumSizeMiB(for: logicalSectorSize) ?? minimum : minimum
        let maximum = size.rawValue - trailingUnallocatedMiB - secondMinimum - (layout.usesGUID ? 2 : 1)
        guard minimum <= maximum else { return nil }
        return minimum...maximum
    }

    public var volumeCapacities: (first: UInt64, second: UInt64?)? {
        volumeSectors.map { ranges in
            (UInt64(ranges.first.count) * 512, ranges.second.map { UInt64($0.count) * 512 })
        }
    }

    /// Writer extents use 512-byte units. On-disk headers encode logical block addresses.
    fileprivate var volumeSectors: (first: Range<UInt32>, second: Range<UInt32>?)? {
        guard logicalSectorSize != .fourKiB || layout.supportsFourKiBSectors, layout.hasVolume, !layout.isOptical,
              size.rawValue >= layout.minimumSizeMiB(for: logicalSectorSize),
              (0...Self.maximumTrailingUnallocatedMiB(for: size, layout: layout, logicalSectorSize: logicalSectorSize))
                .contains(trailingUnallocatedMiB) else { return nil }
        let alignment = Self.volumeAlignmentSectors
        let sectors = UInt32(size.rawValue - trailingUnallocatedMiB) * alignment
        let start: UInt32 = if layout.isVolumeOnly { 0 }
            else if layout.usesApplePartitionMap { 64 }
            else { alignment }
        let headerSectors = UInt32(logicalSectorSize.rawValue / 512)
        let end = sectors - (layout.usesGUID ? UInt32(Self.guidTableSectors) + headerSectors : 0)
        if layout.hasSecondVolume {
            let middle: UInt32
            if layout.hasEFISystemPartition {
                guard firstVolumeSizeMiB == nil else { return nil }
                middle = start + UInt32(Self.efiSystemPartitionMiB) * alignment
            } else {
                guard let allowed = Self.pairedFirstVolumeSizeRange(for: size, layout: layout,
                    trailingUnallocatedMiB: trailingUnallocatedMiB, logicalSectorSize: logicalSectorSize) else { return nil }
                if let firstVolumeSizeMiB {
                    guard allowed.contains(firstVolumeSizeMiB) else { return nil }
                    middle = start + UInt32(firstVolumeSizeMiB) * alignment
                } else if layout.hasAPFS {
                    middle = start + UInt32((allowed.lowerBound + allowed.upperBound) / 2) * alignment
                } else {
                    // Preserve the existing split for exFAT and FAT32.
                    middle = (sectors / 2 / alignment) * alignment
                }
            }
            let pairedEnd = layout == .guidAPFSAndAPFS ? end - end % 8 : end
            guard middle < pairedEnd else { return nil }
            return (start..<middle, middle..<pairedEnd)
        }
        guard firstVolumeSizeMiB == nil else { return nil }
        // Leave a whole-MiB data extent so another checked image edit can reuse it.
        let blockAlignment: UInt32 = if logicalSectorSize == .fourKiB { alignment }
            else if layout.hasHFS { HFSImageVolume.sectorsPerBlock }
            else if layout.hasExt4 { Ext4ImageVolume.sectorsPerBlock }
            else if layout.hasAPFS { 8 } else { 1 }
        let alignedEnd = end - end % blockAlignment
        return (start..<alignedEnd, nil)
    }

    public static func maximumSizeMiB(forFilename name: String) -> Int? {
        guard name.utf8.count > 4, (try? validateName(name)) != nil else { return nil }
        let lowercase = name.lowercased()
        if lowercase.hasSuffix(".img") || lowercase.hasSuffix(".dmg") { return Size.maximumMiB }
        if lowercase.hasSuffix(".vhd") { return Size.maximumMiB - 1 }
        return nil
    }

    public static func isOpticalFilename(_ name: String) -> Bool {
        name.utf8.count > 4 && name.lowercased().hasSuffix(".iso") && (try? validateName(name)) != nil
    }

    public static func canUseFourKiBSectors(forFilename name: String) -> Bool {
        name.lowercased().hasSuffix(".img") && maximumSizeMiB(forFilename: name) != nil
    }

    public var contentVolume: IncludedFilesVolume? {
        if layout.isOptical {
            return includedFilesVolume == nil || includedFilesVolume == .opticalISO ? .opticalISO : nil
        }
        if layout.hasEFISystemPartition || layout == .guidAPFSAndExFAT {
            return includedFilesVolume == nil || includedFilesVolume == .exFAT ? .exFAT : nil
        }
        if layout.hasHFS {
            let target: IncludedFilesVolume = layout.caseSensitiveHFS ? .hfsX : .hfsPlus
            return includedFilesVolume == nil || includedFilesVolume == target ? target : nil
        }
        if layout.hasExt4 { return includedFilesVolume == nil || includedFilesVolume == .ext4 ? .ext4 : nil }
        return switch includedFilesVolume {
        case .fat16: layout.usesFAT16 ? .fat16 : nil
        case .fat32: layout.hasFAT32 ? .fat32 : nil
        case .exFAT: layout.hasExFATLabel ? .exFAT : nil
        case .hfsPlus, .hfsX, .opticalISO, .ext4: nil
        case nil:
            if layout.hasFAT32 { .fat32 }
            else if layout.hasExFATLabel { .exFAT }
            else { layout.usesFAT16 ? .fat16 : nil }
        }
    }

    public static func validateIncludedNames(_ names: [String], in volume: IncludedFilesVolume) throws {
        guard (1...maximumIncludedFiles).contains(names.count) else { throw FileOperationFailure.invalidRequest }
        switch volume {
        case .fat16, .fat32: try DiskImageInput.validateNames(names, allowsSupplementaryScalars: false)
        case .exFAT: try ExFATImageContents.validateNames(names)
        case .hfsPlus, .hfsX: try HFSImageVolume.validateNames(names, caseSensitive: volume == .hfsX)
        case .opticalISO: try OpticalDiskImage.validateNames(names)
        case .ext4: try Ext4ImageVolume.validateNames(names)
        }
    }

    public static func normalizedVolumeLabel(_ name: String, exFAT: Bool = false) -> String? {
        let trimmed = name.trimmingCharacters(in: CharacterSet(charactersIn: " "))
        if exFAT { return supportsExFATLabel(trimmed) ? trimmed : nil }
        guard (1...11).contains(trimmed.utf8.count),
              trimmed.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
                  || (48...57).contains($0) || $0 == 32 || $0 == 45 || $0 == 95 }) else { return nil }
        return trimmed
    }

    public static func normalizedVolumeLabel(_ name: String, for layout: Layout) -> String? {
        if layout.isOptical { return OpticalDiskImage.label(name) }
        if layout.hasHFS { return HFSImageVolume.label(name) }
        if layout.hasExt4 { return Ext4ImageVolume.label(name) }
        if layout.hasAPFS {
            let trimmed = name.trimmingCharacters(in: .whitespaces)
            guard (1...64).contains(trimmed.utf8.count),
                  !layout.hasGUIDAPFS || trimmed.utf16.count <= 35,
                  !trimmed.unicodeScalars.contains(where: CharacterSet(charactersIn: "/:\\").union(.controlCharacters).contains) else { return nil }
            return trimmed
        }
        return normalizedVolumeLabel(name, exFAT: layout.hasExFATLabel)
    }

    private static let invalidExFATLabelScalars = CharacterSet(charactersIn: #""*/:<>?\|"#).union(.controlCharacters)

    package static func supportsExFATLabel(_ label: String) -> Bool {
        (1...11).contains(label.utf16.count) && !label.unicodeScalars.contains(where: invalidExFATLabelScalars.contains)
    }
}

extension RecoverableFileOperations {
    /// Creates a new image file. This route receives no volume or device identifier.
    @_spi(ApplicationOwnership)
    public func prepareBlankDiskImage(_ options: BlankDiskImageOptions, named name: String, in parent: URL,
        observing expected: FileOperationSelection, including selectedFiles: [FileEntry] = [],
        chosenCloudRoots: [URL]) async throws -> ReceivedFilePlan {
        guard !options.layout.hasAPFS, options.apfsAllocation.isDefault,
              options.logicalSectorSize != .fourKiB || options.layout.supportsFourKiBSectors
                && BlankDiskImageOptions.canUseFourKiBSectors(forFilename: name) else { throw FileOperationFailure.invalidRequest }
        if options.layout.isOptical {
            guard BlankDiskImageOptions.isOpticalFilename(name) else { throw FileOperationFailure.invalidRequest }
        } else {
            guard let maximum = BlankDiskImageOptions.maximumSizeMiB(forFilename: name),
                  (options.layout.minimumSizeMiB(for: options.logicalSectorSize)...maximum).contains(options.size.rawValue) else {
                throw FileOperationFailure.invalidRequest
            }
        }
        guard !options.layout.hasVolume || BlankDiskImageOptions.normalizedVolumeLabel(options.volumeLabel, for: options.layout) != nil,
              !options.layout.hasSecondVolume || BlankDiskImageOptions.normalizedVolumeLabel(options.secondVolumeLabel,
                exFAT: options.layout.hasEFISystemPartition) != nil,
              (options.layout.hasVolume && !options.layout.isOptical ? options.volumeSectors != nil
                  : options.firstVolumeSizeMiB == nil && options.trailingUnallocatedMiB == 0),
              options.includedFilesVolume == nil || options.contentVolume != nil else {
            throw FileOperationFailure.invalidRequest
        }
        let target = try await observeLocalPublicationDirectory(parent, chosenCloudRoots: chosenCloudRoots)
        let sources = try DiskImageInput.select(selectedFiles, from: expected, in: target)
        if !selectedFiles.isEmpty {
            guard let contentVolume = options.contentVolume else { throw FileOperationFailure.invalidRequest }
            try BlankDiskImageOptions.validateIncludedNames(selectedFiles.map { $0.url.lastPathComponent }, in: contentVolume)
        }
        return try await prepareDiskImageFile(target, name: name, sources: sources) { check in
            try check()
            let inputs = try DiskImageInput.read(selectedFiles, expecting: sources, in: target, excluding: chosenCloudRoots, check: check)
            let capacity = options.layout.isOptical ? OpticalDiskImage.capacity(for: inputs) : UInt64(options.size.rawValue) << 20
            let envelope = try BlankDiskImageProducer.Envelope(filename: name, capacity: capacity)
            return BlankDiskImageProducer(options: options, directory: target, files: inputs, envelope: envelope, capacity: capacity)
        }
    }
}

internal protocol DiskImageFileProducer: ArchiveFileProducer {
    var containedSourceURLs: [URL] { get }
    func requirePrivateOutputProtection(_ descriptor: Int32) throws
    func produceImage(into descriptor: Int32, in privateState: DirectoryAnchor, check: @Sendable () throws -> Void,
                      progress: @Sendable (UInt64, Int) -> Void) throws -> ArchiveProducedNode
    func verifyStagedImage(in parent: DirectoryAnchor, expecting identity: EntrySnapshot,
                           check: @Sendable () throws -> Void) throws
}

extension DiskImageFileProducer {
    func produceImage(into descriptor: Int32, in privateState: DirectoryAnchor, check: @Sendable () throws -> Void,
                      progress: @Sendable (UInt64, Int) -> Void) throws -> ArchiveProducedNode {
        try produce(into: descriptor, check: check, progress: progress)
    }

    func verifyStagedImage(in parent: DirectoryAnchor, expecting identity: EntrySnapshot,
                           check: @Sendable () throws -> Void) throws {}

    func verifyReadOnlyStagedImage(in parent: DirectoryAnchor, expecting identity: EntrySnapshot,
        check: @Sendable () throws -> Void, verify: (Int32) throws -> Void) throws {
        try check()
        try parent.validate()
        let fd = openat(parent.fd, "payload", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw posixFailure() }
        defer { close(fd) }
        guard try EntrySnapshot(fd: fd) == identity else { throw FileOperationFailure.destinationChanged }
        try verify(fd)
        try parent.validate()
        guard try EntrySnapshot(fd: fd) == identity,
              try EntrySnapshot(parent: parent.fd, name: "payload") == identity else {
            throw FileOperationFailure.destinationChanged
        }
    }
}

internal func requirePrivateImageProtection(_ descriptor: Int32, preservingProvenance: Bool) throws {
    try requireNoExtendedACL(descriptor, failure: .copyMetadataMismatch)
    let marks = try CopySecurity.read(descriptor, maximumAttributeBytes: 4_096)
    try marks.requireOnlyProvenanceAttributes(on: descriptor, allowProvenance: true)
    guard marks.provenance?.length != 0, marks.provenance != nil || !preservingProvenance else {
        throw FileOperationFailure.copyMetadataMismatch
    }
}

internal struct BlankDiskImageProducer: DiskImageFileProducer {
    enum Envelope: Sendable {
        case raw, fixedVHD, udif(UDIFImageFooter)

        init(filename: String, capacity: UInt64) throws {
            switch filename.lowercased().suffix(4) {
            case ".img", ".iso": self = .raw
            case ".vhd": self = .fixedVHD
            case ".dmg": self = try .udif(UDIFImageFooter(guestBytes: capacity))
            default: throw FileOperationFailure.invalidRequest
            }
        }

        var byteCount: UInt64 {
            switch self {
            case .raw: 0
            case .fixedVHD: UInt64(FixedVHDFooter.size)
            case .udif(let footer): footer.byteCount
            }
        }

        func encode(capacity: UInt64, crc: UInt32) throws -> Data {
            switch self {
            case .raw: Data()
            case .fixedVHD: try FixedVHDFooter.make(capacity: capacity)
            case .udif(let footer): try footer.encode(crc: crc)
            }
        }
    }

    fileprivate struct Extent {
        let sector: UInt64
        let contents: Data
        var offset: UInt64 { sector * 512 }
    }

    fileprivate struct GUIDVolume {
        enum Kind {
            case basicData, efi, hfs, linux, apfs

            var bytes: [UInt8] {
                switch self {
                case .basicData:
                    [0xa2, 0xa0, 0xd0, 0xeb, 0xe5, 0xb9, 0x33, 0x44, 0x87, 0xc0, 0x68, 0xb6, 0xb7, 0x26, 0x99, 0xc7]
                case .efi:
                    [0x28, 0x73, 0x2a, 0xc1, 0x1f, 0xf8, 0xd2, 0x11, 0xba, 0x4b, 0x00, 0xa0, 0xc9, 0x3e, 0xc9, 0x3b]
                case .hfs:
                    [0x00, 0x53, 0x46, 0x48, 0x00, 0x00, 0xaa, 0x11, 0xaa, 0x11, 0x00, 0x30, 0x65, 0x43, 0xec, 0xac]
                case .linux:
                    [0xaf, 0x3d, 0xc6, 0x0f, 0x83, 0x84, 0x72, 0x47, 0x8e, 0x79, 0x3d, 0x69, 0xd8, 0x47, 0x7d, 0xe4]
                case .apfs:
                    [0xef, 0x57, 0x34, 0x7c, 0x00, 0x00, 0xaa, 0x11, 0xaa, 0x11, 0x00, 0x30, 0x65, 0x43, 0xec, 0xac]
                }
            }
        }
        let sectors: Range<UInt32>
        let label: String
        var kind: Kind = .basicData
        var entry: Int? = nil
        var identity = UUID()
    }

    let options: BlankDiskImageOptions
    let directory: LocalFilePublicationDirectory
    let files: [DiskImageInput]
    let envelope: Envelope
    var containedSourceURLs: [URL] { files.map(\.source.url) }
    let capacity: UInt64
    private var byteCount: UInt64 { capacity + envelope.byteCount }
    var preview: ArchiveProductionPreview { .init(files: 1, folders: 0, logicalBytes: byteCount, longestPathBytes: 0) }

    func validate(check: @Sendable () throws -> Void) throws {
        try check()
        try directory.validate()
        for file in files { try file.validate(check: check) }
    }

    func requirePrivateOutputProtection(_ descriptor: Int32) throws {
        guard !files.isEmpty else { return }
        try requirePrivateImageProtection(descriptor, preservingProvenance: files.contains { $0.protection.provenance != nil })
    }

    func produce(into descriptor: Int32, check: @Sendable () throws -> Void,
                 progress: @Sendable (UInt64, Int) -> Void) throws -> ArchiveProducedNode {
        try validate(check: check)
        let empty = try EntrySnapshot(fd: descriptor)
        var facts = stat()
        guard fstat(descriptor, &facts) == 0, facts.st_uid == geteuid(), facts.st_nlink == 1,
              empty.type == S_IFREG, empty.size == 0, facts.st_flags == 0, empty.mode & 0o7777 == 0o600 else {
            throw FileOperationFailure.destinationChanged
        }
        try requirePrivateOutputProtection(descriptor)
        let sectors = capacity / 512
        let extents = try layoutExtents(sectors: sectors, check: check).sorted { $0.sector < $1.sector }

        guard ftruncate(descriptor, off_t(byteCount)) == 0 else { throw posixFailure() }
        var hash = SHA256(), position: UInt64 = 0
        var checksum: UInt32 = 0
        let zeros = Data(count: 65_536)
        func attestGuest(_ bytes: Data) {
            hash.update(data: bytes)
            if case .udif = envelope { checksum = UDIFImageFooter.checksum(bytes, updating: checksum) }
        }
        func hashHoles(until end: UInt64) throws {
            guard end >= position && end <= capacity else { throw FileOperationFailure.invalidRequest }
            while position < end {
                try check()
                let length = Int(min(UInt64(zeros.count), end - position))
                attestGuest(zeros.prefix(length))
                position += UInt64(length)
                progress(UInt64(length), 0)
            }
        }
        func write(_ data: Data) throws {
            guard !data.isEmpty else { return }
            try data.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { throw FileOperationFailure.invalidRequest }
                var consumed = 0
                while consumed < bytes.count {
                    try check()
                    let result = pwrite(descriptor, base.advanced(by: consumed), bytes.count - consumed, off_t(position) + off_t(consumed))
                    if result < 0, errno == EINTR { continue }
                    guard result > 0 else { throw posixFailure(result == 0 ? EIO : errno) }
                    consumed += result
                }
            }
            position += UInt64(data.count)
            progress(UInt64(data.count), 0)
        }
        for extent in extents {
            try hashHoles(until: extent.offset)
            guard UInt64(extent.contents.count) <= capacity - position else { throw FileOperationFailure.invalidRequest }
            try write(extent.contents)
            attestGuest(extent.contents)
        }
        try hashHoles(until: capacity)
        let footer = try envelope.encode(capacity: capacity, crc: checksum)
        guard footer.count == envelope.byteCount else { throw FileOperationFailure.invalidRequest }
        try write(footer)
        hash.update(data: footer)
        try validate(check: check)
        try requirePrivateOutputProtection(descriptor)
        let generated = try EntrySnapshot(fd: descriptor)
        guard generated.sameObject(as: empty), generated.size == Int64(byteCount),
              fstat(descriptor, &facts) == 0, facts.st_flags == 0, generated.mode == empty.mode else {
            throw FileOperationFailure.destinationChanged
        }
        progress(0, 1)
        return .init(relative: "", device: generated.device, inode: generated.inode, kind: generated.type,
            birthSeconds: generated.birthSeconds, birthNanoseconds: generated.birthNanos,
            changedSeconds: generated.changedSeconds, changedNanoseconds: generated.changedNanos,
            size: generated.size, contentSHA256: Data(hash.finalize()))
    }

    private func layoutExtents(sectors: UInt64, check: () throws -> Void) throws -> [Extent] {
        let layout = options.layout
        if layout.isOptical {
            guard let label = OpticalDiskImage.label(options.volumeLabel) else { throw FileOperationFailure.invalidRequest }
            return try OpticalDiskImage.extents(label: label, files: files, check: check).map {
                .init(sector: UInt64($0.0) * UInt64(OpticalDiskImage.blockBytes / 512), contents: $0.1)
            }
        }
        guard layout.hasVolume else { return Self.guidMap(sectors: sectors, logicalSectorSize: options.logicalSectorSize) }
        guard let ranges = options.volumeSectors,
              let entered = BlankDiskImageOptions.normalizedVolumeLabel(options.volumeLabel, for: layout) else {
            throw FileOperationFailure.invalidRequest
        }
        let first = ranges.first
        if let second = ranges.second {
            guard let secondLabel = BlankDiskImageOptions.normalizedVolumeLabel(options.secondVolumeLabel,
                exFAT: layout.hasEFISystemPartition) else {
                throw FileOperationFailure.invalidRequest
            }
            if layout.hasEFISystemPartition {
                let efiName = entered.uppercased()
                return try Self.guidMap(sectors: sectors, volumes: [
                    .init(sectors: first, label: efiName, kind: .efi), .init(sectors: second, label: secondLabel)
                ]) + Self.fat32Volume(start: first.lowerBound, total: UInt32(first.count), label: efiName,
                    files: [], includesEFIDirectory: true, check: check)
                    + Self.exFATVolume(start: second.lowerBound, total: UInt32(second.count), label: secondLabel,
                        files: files, check: check)
            }
            let fatName = secondLabel.uppercased()
            let map: [Extent] = if layout.usesGUID {
                Self.guidMap(sectors: sectors, volumes: [
                    .init(sectors: first, label: entered), .init(sectors: second, label: fatName)
                ])
            } else {
                [Extent(sector: 0, contents: Self.masterBootRecord(partitions: [
                    (type: 0x07, start: first.lowerBound, count: UInt32(first.count)),
                    (type: 0x0c, start: second.lowerBound, count: UInt32(second.count))
                ]))]
            }
            let goesToExFAT = options.contentVolume == .exFAT
            return try map + Self.exFATVolume(start: first.lowerBound, total: UInt32(first.count), label: entered,
                files: goesToExFAT ? files : [], check: check)
                + Self.fat32Volume(start: second.lowerBound, total: UInt32(second.count), label: fatName,
                    files: goesToExFAT ? [] : files, check: check)
        }
        let start = first.lowerBound, total = UInt32(first.count)
        if layout.hasHFS {
            let map: [Extent] = if layout.usesApplePartitionMap {
                Self.applePartitionMap(sectors: sectors, volume: first, label: entered, caseSensitive: layout.caseSensitiveHFS)
            } else if layout.usesGUID {
                Self.guidMap(sectors: sectors, volumes: [.init(sectors: first, label: entered, kind: .hfs)],
                    logicalSectorSize: options.logicalSectorSize)
            } else if layout.isVolumeOnly { [] }
            else { [.init(sector: 0, contents: Self.masterBootRecord(partitions: [(layout.mbrType, start, total)]))] }
            let volume = try HFSImageVolume.extents(sectors: total, name: entered, caseSensitive: layout.caseSensitiveHFS,
                files: files, check: check)
            return map + volume.map { .init(sector: UInt64(start) + $0.sector, contents: $0.bytes) }
        }
        if layout.hasExt4 {
            let map: [Extent] = if layout.isVolumeOnly { [] }
                else if layout.usesGUID {
                    Self.guidMap(sectors: sectors, volumes: [.init(sectors: first, label: entered, kind: .linux)],
                        logicalSectorSize: options.logicalSectorSize)
                } else { [.init(sector: 0, contents: Self.masterBootRecord(partitions: [(layout.mbrType, start, total)]))] }
            let volume = try Ext4ImageVolume.extents(sectors: total, name: entered, files: files, check: check)
            return map + volume.map { .init(sector: UInt64(start) + $0.sector, contents: $0.bytes) }
        }
        let label = layout.usesExFAT ? entered : entered.uppercased()
        let map: [Extent] = if layout.isVolumeOnly {
            []
        } else if layout.usesGUID {
            Self.guidMap(sectors: sectors, volumes: [.init(sectors: first, label: label)], logicalSectorSize: options.logicalSectorSize)
        } else {
            [Extent(sector: 0, contents: Self.masterBootRecord(partitions: [(layout.mbrType, start, total)]))]
        }
        let volume = if layout.usesExFAT {
            try Self.exFATVolume(start: start, total: total, label: label, files: files, sectorSize: options.logicalSectorSize, check: check)
        } else if layout.usesFAT16 {
            try Self.fat16Volume(start: start, total: total, label: label, files: files, check: check)
        } else {
            try Self.fat32Volume(start: start, total: total, label: label, files: files, sectorSize: options.logicalSectorSize, check: check)
        }
        return map + volume
    }

    /// An ordinary data map with one HFS volume. The descriptor lists no
    /// disk drivers, and the entries carry no startup or boot information.
    private static func applePartitionMap(sectors: UInt64, volume: Range<UInt32>, label: String, caseSensitive: Bool) -> [Extent] {
        var descriptor = Data(count: 512)
        descriptor.writeBigEndian(UInt16(0x4552), at: 0)
        descriptor.writeBigEndian(UInt16(512), at: 2)
        descriptor.writeBigEndian(UInt32(sectors), at: 4)

        let total = UInt32(sectors)
        let free = volume.upperBound..<total
        let count: UInt32 = free.isEmpty ? 2 : 3
        func entry(_ range: Range<UInt32>, name: String, kind: String, status: UInt32) -> Data {
            var record = Data(count: 512)
            record.writeBigEndian(UInt16(0x504d), at: 0)
            record.writeBigEndian(count, at: 4)
            record.writeBigEndian(range.lowerBound, at: 8)
            record.writeBigEndian(UInt32(range.count), at: 12)
            record.replaceSubrange(16..<(16 + name.utf8.count), with: name.utf8)
            record.replaceSubrange(48..<(48 + kind.utf8.count), with: kind.utf8)
            record.writeBigEndian(UInt32(range.count), at: 84)
            record.writeBigEndian(status, at: 88)
            return record
        }

        var result: [Extent] = [
            .init(sector: 0, contents: descriptor),
            .init(sector: 1, contents: entry(1..<volume.lowerBound, name: "Apple", kind: "Apple_partition_map", status: 0x33)),
            .init(sector: 2, contents: entry(volume, name: label, kind: caseSensitive ? "Apple_HFSX" : "Apple_HFS", status: 0x37)),
        ]
        if !free.isEmpty {
            result.append(.init(sector: 3, contents: entry(free, name: "Extra", kind: "Apple_Free", status: 0x31)))
        }
        return result
    }

    fileprivate static func guidMap(sectors: UInt64, volumes: [GUIDVolume] = [], diskIdentity: UUID = UUID(),
                                    logicalSectorSize: BlankDiskImageOptions.LogicalSectorSize = .bytes512) -> [Extent] {
        let stride = UInt64(logicalSectorSize.rawValue / 512)
        let lastLBA = sectors / stride - 1, tableLength = BlankDiskImageOptions.guidTableSectors / stride
        let lastUsable = lastLBA - tableLength - 1
        var table = Data(count: Int(BlankDiskImageOptions.guidTableSectors) * 512)
        for (index, volume) in volumes.enumerated() {
            let offset = (volume.entry ?? index) * 128
            table.replaceSubrange(offset..<(offset + 16), with: volume.kind.bytes)
            table.replaceSubrange((offset + 16)..<(offset + 32), with: guidBytes(volume.identity))
            table.write(UInt64(volume.sectors.lowerBound) / stride, at: offset + 32)
            table.write(UInt64(volume.sectors.upperBound) / stride - 1, at: offset + 40)
            for (unit, character) in volume.label.utf16.enumerated() { table.write(character, at: offset + 56 + 2 * unit) }
        }
        let tableCRC = crc(table)
        let diskGUID = guidBytes(diskIdentity)

        func header(at lba: UInt64, withBackup backup: UInt64, tableStart: UInt64) -> Data {
            var body = Data(count: logicalSectorSize.rawValue)
            body.replaceSubrange(0..<8, with: "EFI PART".utf8)
            body.write(UInt32(0x0001_0000), at: 8)
            body.write(UInt32(92), at: 12)
            body.write(lba, at: 24); body.write(backup, at: 32)
            body.write(UInt64(2) + tableLength, at: 40); body.write(lastUsable, at: 48)
            body.replaceSubrange(56..<72, with: diskGUID)
            body.write(tableStart, at: 72)
            body.write(UInt32(128), at: 80); body.write(UInt32(128), at: 84)
            body.write(tableCRC, at: 88)
            body.write(crc(body.prefix(92)), at: 16)
            return body
        }

        var extents: [Extent] = [
            .init(sector: 0, contents: masterBootRecord(partitions: [(0xee, 1, UInt32(lastLBA))])),
            .init(sector: stride, contents: header(at: 1, withBackup: lastLBA, tableStart: 2))
        ]
        if !volumes.isEmpty {
            extents.append(.init(sector: 2 * stride, contents: table))
            extents.append(.init(sector: (lastLBA - tableLength) * stride, contents: table))
        }
        extents.append(.init(sector: lastLBA * stride, contents: header(at: lastLBA, withBackup: 1, tableStart: lastLBA - tableLength)))
        return extents
    }

    private static func guidBytes(_ identity: UUID) -> [UInt8] {
        let id = withUnsafeBytes(of: identity.uuid) { Array($0) }
        return ([3, 2, 1, 0, 5, 4, 7, 6] + Array(8..<16)).map { id[$0] }
    }

    fileprivate static func fat16Volume(start: UInt32, total: UInt32, label: String, files: [DiskImageInput],
                                         serial: UInt32 = .random(in: 1...UInt32.max), check: () throws -> Void) throws -> [Extent] {
        let clusterSectors: UInt32 = switch total {
        case ...262_144: 4
        case ...524_288: 8
        case ...1_048_576: 16
        default: 32
        }
        let rootEntries: UInt16 = 512, reserved: UInt32 = 1
        let rootSectors = UInt32(rootEntries) * 32 / 512
        let maximumClusters = (total - reserved - rootSectors) / clusterSectors
        let fatSectors = (maximumClusters + 2 + 255) / 256
        let clusters = (total - reserved - rootSectors - 2 * fatSectors) / clusterSectors
        // Counting data clusters from number 2 keeps the final cluster at or below 0xffef.
        guard (4_101...0xffee).contains(clusters), clusters + 2 <= fatSectors * 256 else {
            throw FileOperationFailure.invalidRequest
        }

        let volumeLabel = label + String(repeating: " ", count: 11 - label.utf8.count)
        var boot = Data(count: 512)
        boot.replaceSubrange(0..<3, with: [0xeb, 0x3c, 0x90])
        boot.replaceSubrange(3..<11, with: "TRAVERSE".utf8)
        boot.write(UInt16(512), at: 11); boot[13] = UInt8(clusterSectors)
        boot.write(UInt16(reserved), at: 14); boot[16] = 2
        boot.write(rootEntries, at: 17)
        boot[21] = 0xf8; boot.write(UInt16(fatSectors), at: 22)
        boot.write(UInt16(63), at: 24); boot.write(UInt16(255), at: 26)
        boot.write(start, at: 28); boot.write(total, at: 32)
        boot[36] = 0x80; boot[38] = 0x29
        boot.write(serial, at: 39)
        boot.replaceSubrange(43..<54, with: volumeLabel.utf8)
        boot.replaceSubrange(54..<62, with: "FAT16   ".utf8)
        boot[62] = 0xf4
        boot.write(UInt16(0xaa55), at: 510)

        let contents = try FATImageContents(.fat16(rootBytes: Int(rootSectors) * 512), labelEntry: fatRootLabel(volumeLabel).prefix(32),
            clusterBytes: Int(clusterSectors) * 512, clusterCount: Int(clusters), files: files, check: check)
        guard contents.fat.count <= Int(fatSectors) * 512 else { throw FileOperationFailure.invalidRequest }
        let firstFAT = UInt64(start + reserved)
        let root = firstFAT + 2 * UInt64(fatSectors), dataStart = root + UInt64(rootSectors)
        let metadata: [Extent] = [
            .init(sector: UInt64(start), contents: boot),
            .init(sector: firstFAT, contents: contents.fat),
            .init(sector: firstFAT + UInt64(fatSectors), contents: contents.fat),
            .init(sector: root, contents: contents.directory)
        ]
        return metadata + contents.payloads.map {
            .init(sector: dataStart + UInt64($0.firstCluster - 2) * UInt64(clusterSectors), contents: $0.data)
        }
    }

    private static func fatRootLabel(_ volumeLabel: String) -> Data {
        var root = Data(count: 512)
        root.replaceSubrange(0..<11, with: volumeLabel.utf8); root[11] = 8
        for date in [16, 18, 24] { root.write(UInt16(0x0021), at: date) }
        return root
    }

    fileprivate static func fat32Volume(start: UInt32, total: UInt32, label: String, files: [DiskImageInput],
                                         includesEFIDirectory: Bool = false, serial: UInt32 = .random(in: 1...UInt32.max),
                                         sectorSize: BlankDiskImageOptions.LogicalSectorSize = .bytes512,
                                         check: () throws -> Void) throws -> [Extent] {
        let sectorBytes = sectorSize.rawValue, unitsPerSector = UInt32(sectorBytes / 512)
        let fourKiB = sectorSize == .fourKiB
        let reserved: UInt32 = 32
        guard start.isMultiple(of: unitsPerSector), total.isMultiple(of: unitsPerSector),
              total / unitsPerSector > reserved else {
            throw FileOperationFailure.invalidRequest
        }
        let logicalSectors = total / unitsPerSector
        let clusterSectors: UInt32 = switch logicalSectors {
        case ...262_144: 1
        case ...480_000: 2
        case ...960_000: 4
        default: 8
        }
        let entriesPerSector = UInt32(sectorBytes / MemoryLayout<UInt32>.size)
        // Reserve room for both mirrored FATs and the two special entries.
        let sectorsPerFATEntryGroup = entriesPerSector * clusterSectors + 2
        let fatSectors = (logicalSectors - reserved + 2 * clusterSectors + sectorsPerFATEntryGroup - 1) / sectorsPerFATEntryGroup
        guard logicalSectors > reserved + 2 * fatSectors else { throw FileOperationFailure.invalidRequest }
        let clusters = (logicalSectors - reserved - 2 * fatSectors) / clusterSectors
        guard (65_525...0x0fff_ffee).contains(clusters), clusters + 2 <= fatSectors * entriesPerSector else {
            throw FileOperationFailure.invalidRequest
        }
        let volumeLabel = label + String(repeating: " ", count: 11 - label.utf8.count)
        let contents = try FATImageContents(.fat32, labelEntry: fatRootLabel(volumeLabel).prefix(32),
            clusterBytes: Int(clusterSectors) * sectorBytes, clusterCount: Int(clusters), files: files,
            includesEFIDirectory: includesEFIDirectory, check: check)
        guard contents.fat.count <= Int(fatSectors) * sectorBytes else { throw FileOperationFailure.invalidRequest }
        var boot = Data(count: sectorBytes)
        boot.replaceSubrange(0..<3, with: [0xeb, 0x58, 0x90])
        boot.replaceSubrange(3..<11, with: "TRAVERSE".utf8)
        boot.write(UInt16(sectorBytes), at: 11); boot[13] = UInt8(clusterSectors)
        boot.write(UInt16(reserved), at: 14); boot[16] = 2; boot[21] = 0xf8
        boot.write(UInt16(63), at: 24); boot.write(UInt16(255), at: 26)
        boot.write(start / unitsPerSector, at: 28); boot.write(logicalSectors, at: 32); boot.write(fatSectors, at: 36)
        boot.write(UInt32(2), at: 44)
        boot.write(UInt16(1), at: 48); boot.write(UInt16(6), at: 50)
        boot[64] = 0x80; boot[66] = 0x29; boot.write(serial, at: 67)
        boot.replaceSubrange(71..<82, with: volumeLabel.utf8)
        boot.replaceSubrange(82..<90, with: "FAT32   ".utf8)
        boot[90] = 0xf4
        boot.write(UInt16(0xaa55), at: 510)
        let info = FAT32FreeSpaceInformation.sector(freeClusters: contents.freeClusters, nextFree: contents.nextFree)
        boot += info + Data(count: sectorBytes - info.count)
        if fourKiB {
            var extensionSector = Data(count: sectorBytes)
            extensionSector.write(UInt16(0xaa55), at: 510)
            boot += extensionSector
        }
        let firstFAT = UInt64(start + reserved * unitsPerSector)
        let fatStride = UInt64(fatSectors * unitsPerSector)
        let dataStart = firstFAT + 2 * fatStride
        let metadata: [Extent] = [
            .init(sector: UInt64(start), contents: boot),
            .init(sector: UInt64(start + 6 * unitsPerSector), contents: boot),
            .init(sector: firstFAT, contents: contents.fat),
            .init(sector: firstFAT + fatStride, contents: contents.fat),
            .init(sector: dataStart, contents: contents.directory)
        ]
        return metadata + contents.payloads.map {
            .init(sector: dataStart + UInt64($0.firstCluster - 2) * UInt64(clusterSectors * unitsPerSector), contents: $0.data)
        }
    }

    fileprivate static func exFATVolume(start: UInt32, total: UInt32, label: String, files: [DiskImageInput],
                                        serial: UInt32 = .random(in: 1...UInt32.max), sectorSize: BlankDiskImageOptions.LogicalSectorSize = .bytes512,
                                        check: () throws -> Void) throws -> [Extent] {
        guard let upcase = ExFATUpcaseTable.bytes, upcase.count == 5_836,
              exFATChecksum(upcase) == ExFATUpcaseTable.checksum else { throw FileOperationFailure.invalidRequest }
        let sectorBytes = sectorSize.rawValue, unitsPerSector = UInt32(sectorBytes / 512)
        guard start.isMultiple(of: unitsPerSector), total.isMultiple(of: unitsPerSector) else {
            throw FileOperationFailure.invalidRequest
        }
        let firstLBA = start / unitsPerSector, sectorCount = Int(total / unitsPerSector)
        let clusterBytes = 4_096, clusterSectors = clusterBytes / sectorBytes
        let fatOffset = max(32, 128 / Int(unitsPerSector)), entriesPerFATSector = sectorBytes / MemoryLayout<UInt32>.size
        let maximumClusters = (sectorCount - fatOffset) / clusterSectors
        let fatSectors = divideRoundingUp(maximumClusters + 2, by: entriesPerFATSector)
        let dataOffset = divideRoundingUp(fatOffset + fatSectors, by: clusterSectors) * clusterSectors
        let clusters = (sectorCount - dataOffset) / clusterSectors
        let bitmapBytes = divideRoundingUp(clusters, by: 8)
        let bitmapStart = 2, bitmapClusters = divideRoundingUp(bitmapBytes, by: clusterBytes)
        let upcaseStart = bitmapStart + bitmapClusters, upcaseClusters = divideRoundingUp(upcase.count, by: clusterBytes)
        let root = upcaseStart + upcaseClusters
        var directoryHead = Data(count: 96)
        directoryHead[0] = 0x83; directoryHead[1] = UInt8(label.utf16.count)
        for (index, unit) in label.utf16.enumerated() { directoryHead.write(unit, at: 2 + 2 * index) }
        directoryHead[32] = 0x81
        directoryHead.write(UInt32(bitmapStart), at: 52); directoryHead.write(UInt64(bitmapBytes), at: 56)
        directoryHead[64] = 0x82
        directoryHead.write(ExFATUpcaseTable.checksum, at: 68)
        directoryHead.write(UInt32(upcaseStart), at: 84); directoryHead.write(UInt64(upcase.count), at: 88)
        let contents = try ExFATImageContents(metadata: directoryHead, root: root, clusterBytes: clusterBytes, clusters: clusters,
            files: files, check: check)
        let rootEnd = root + contents.rootClusters
        let usedClusters = contents.firstFreeCluster - 2

        var boot = Data(count: 12 * sectorBytes)
        boot.replaceSubrange(0..<3, with: [0xeb, 0x76, 0x90])
        boot.replaceSubrange(3..<11, with: "EXFAT   ".utf8)
        boot.write(UInt64(firstLBA), at: 64); boot.write(UInt64(sectorCount), at: 72)
        boot.write(UInt32(fatOffset), at: 80); boot.write(UInt32(fatSectors), at: 84)
        boot.write(UInt32(dataOffset), at: 88); boot.write(UInt32(clusters), at: 92)
        boot.write(UInt32(root), at: 96)
        boot.write(serial, at: 100)
        boot.write(UInt16(0x0100), at: 104)
        boot[108] = UInt8(sectorBytes.trailingZeroBitCount)
        boot[109] = UInt8(clusterSectors.trailingZeroBitCount)
        boot[110] = 1; boot[111] = 0x80
        boot[112] = UInt8(usedClusters * 100 / clusters)
        boot.replaceSubrange(120..<510, with: repeatElement(UInt8(0xf4), count: 390))
        boot.write(UInt16(0xaa55), at: 510)
        for sector in 1...8 { boot.write(UInt32(0xaa55_0000), at: (sector + 1) * sectorBytes - 4) }
        let checksumOffset = 11 * sectorBytes
        let bootSum = exFATChecksum(boot.prefix(checksumOffset).enumerated().lazy.filter {
            $0.offset != 106 && $0.offset != 107 && $0.offset != 112
        }.map(\.element))
        for offset in stride(from: checksumOffset, to: boot.count, by: 4) { boot.write(bootSum, at: offset) }

        var fat = Data(count: max(sectorBytes, rootEnd * 4))
        guard fat.count <= fatSectors * sectorBytes else { throw FileOperationFailure.invalidRequest }
        fat.write(UInt32(0xffff_fff8), at: 0); fat.write(UInt32.max, at: 4)
        for chain in [bitmapStart..<upcaseStart, upcaseStart..<root, root..<rootEnd] {
            for cluster in chain {
                fat.write(cluster + 1 == chain.upperBound ? UInt32.max : UInt32(cluster + 1), at: cluster * 4)
            }
        }
        var bitmap = Data(count: bitmapBytes)
        for entry in 0..<usedClusters { bitmap[entry / 8] |= UInt8(1 << (entry % 8)) }

        func extentUnits(at logicalOffset: Int) -> UInt64 { UInt64(start) + UInt64(logicalOffset) * UInt64(unitsPerSector) }
        func sector(of cluster: Int) -> UInt64 { extentUnits(at: dataOffset + (cluster - 2) * clusterSectors) }
        let metadata: [Extent] = [
            .init(sector: UInt64(start), contents: boot),
            .init(sector: extentUnits(at: 12), contents: boot),
            .init(sector: extentUnits(at: fatOffset), contents: fat),
            .init(sector: sector(of: bitmapStart), contents: bitmap),
            .init(sector: sector(of: upcaseStart), contents: upcase),
            .init(sector: sector(of: root), contents: contents.directory)
        ]
        return metadata + contents.payloads.map { .init(sector: sector(of: $0.firstCluster), contents: $0.data) }
    }

    private static func divideRoundingUp(_ count: Int, by units: Int) -> Int { (count + units - 1) / units }

    private static func exFATChecksum(_ bytes: some Sequence<UInt8>) -> UInt32 {
        bytes.reduce(UInt32.zero) { checksum, byte in ((checksum >> 1) | (checksum << 31)) &+ UInt32(byte) }
    }

    fileprivate static func mbrPartitionRecord(type: UInt8, start: UInt32, count: UInt32) -> Data {
        func legacyAddress(_ sector: UInt32) -> [UInt8] {
            let track = sector / 63, cylinder = track / 255
            guard cylinder <= 1023 else { return [0xff, 0xff, 0xff] }
            return [UInt8(track % 255), UInt8((sector % 63 + 1) | (cylinder >> 2 & 0xc0)), UInt8(truncatingIfNeeded: cylinder)]
        }
        var entry = Data(count: 16)
        entry[4] = type
        entry.replaceSubrange(1..<4, with: legacyAddress(start))
        entry.replaceSubrange(5..<8, with: legacyAddress(start + count - 1))
        entry.write(start, at: 8)
        entry.write(count, at: 12)
        return entry
    }

    private static func masterBootRecord(partitions: [(type: UInt8, start: UInt32, count: UInt32)]) -> Data {
        var body = Data(count: 512)
        for (index, partition) in partitions.enumerated() {
            let offset = 446 + index * 16
            let entry = mbrPartitionRecord(type: partition.type, start: partition.start, count: partition.count)
            body.replaceSubrange(offset..<(offset + 16), with: entry)
        }
        body.write(UInt16(0xaa55), at: 510)
        return body
    }

    private static func crc(_ bytes: Data) -> UInt32 {
        bytes.withUnsafeBytes { UInt32(truncatingIfNeeded: zlib.crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count))) }
    }
}

extension DiskImageCopyLayout {
    package enum WrappedFilesystem: Equatable, Sendable { case apfs, hfs, ext4, fat16, fat32, exFAT, ntfs }
    package static let wrappedVolumeOffset: UInt64 = 1 << 20

    package static func wrappingVolume(size: UInt64, outputSize: UInt64, filesystem: WrappedFilesystem, name: String,
                                       diskID: UUID, partitionID: UUID, bootPatches: [Replacement],
                                       sectorSize: BlankDiskImageOptions.LogicalSectorSize) throws -> Self {
        let start = wrappedVolumeOffset
        let sector = UInt64(sectorSize.rawValue)
        guard sectorSize == .bytes512 || filesystem == .exFAT || filesystem == .fat32 || filesystem == .apfs,
              filesystem != .ntfs || bootPatches.isEmpty,
              size.isMultiple(of: sector), size >= 1 << 20, outputSize.isMultiple(of: sector), outputSize <= 1 << 30,
              size <= outputSize, outputSize - size >= start + guidBackupBytes(for: sectorSize), diskID != partitionID,
              !name.isEmpty, name.utf16.count <= 35 else { throw FileOperationFailure.invalidRequest }
        let kind: BlankDiskImageProducer.GUIDVolume.Kind = switch filesystem {
        case .apfs: .apfs
        case .hfs: .hfs
        case .ext4: .linux
        case .fat16, .fat32, .exFAT, .ntfs: .basicData
        }
        let extent = UInt32(start / 512)..<UInt32((start + size) / 512)
        let volume = BlankDiskImageProducer.GUIDVolume(sectors: extent, label: name, kind: kind, identity: partitionID)
        let patches = BlankDiskImageProducer.guidMap(sectors: outputSize / 512, volumes: [volume], diskIdentity: diskID,
            logicalSectorSize: sectorSize)
            .map { Replacement(offset: $0.offset, bytes: $0.contents) }
        return .init(range: 0..<size, outputByteCount: outputSize, outputOffset: start,
            replacements: (patches + bootPatches).sorted { $0.offset < $1.offset })
    }

    static func authoredAPFSAndExchangeMap(outputBytes: UInt64, apfs: APFSImageVolume, apfsID: UUID,
        exchange: AuthoredExchangePartition, diskID: UUID, sectorSize: BlankDiskImageOptions.LogicalSectorSize) throws -> [Replacement] {
        let sector = UInt64(sectorSize.rawValue)
        guard outputBytes.isMultiple(of: sector), apfs.fits(in: outputBytes), apfs.label.utf16.count <= 35,
              apfs.extent.lowerBound == wrappedVolumeOffset, apfs.extent.upperBound == exchange.extent.lowerBound,
              exchange.extent.upperBound <= outputBytes - guidBackupBytes(for: sectorSize),
              exchange.format.canCreateEmptyPartition(at: exchange.extent, sectorSize: sectorSize),
              exchange.format.volumeName(exchange.label) == exchange.label,
              Set([apfsID, exchange.id, diskID]).count == 3 else { throw FileOperationFailure.invalidRequest }
        let volumes: [BlankDiskImageProducer.GUIDVolume] = [
            .init(sectors: UInt32(apfs.extent.lowerBound / 512)..<UInt32(apfs.extent.upperBound / 512),
                  label: apfs.label, kind: .apfs, identity: apfsID),
            .init(sectors: UInt32(exchange.extent.lowerBound / 512)..<UInt32(exchange.extent.upperBound / 512),
                  label: exchange.label, identity: exchange.id),
        ]
        return BlankDiskImageProducer.guidMap(sectors: outputBytes / 512, volumes: volumes, diskIdentity: diskID,
            logicalSectorSize: sectorSize).map { .init(offset: $0.offset, bytes: $0.contents) }
    }

    static func authoredTwoAPFSMap(outputBytes: UInt64, first: APFSImageVolume, firstID: UUID,
        second: AuthoredAPFSPartition, diskID: UUID, sectorSize: BlankDiskImageOptions.LogicalSectorSize) throws -> [Replacement] {
        let other = second.volume
        guard outputBytes.isMultiple(of: UInt64(sectorSize.rawValue)), first.fits(in: outputBytes), other.fits(in: outputBytes),
              first.label.utf16.count <= 35, other.label.utf16.count <= 35,
              first.extent.lowerBound == wrappedVolumeOffset, first.extent.upperBound == other.extent.lowerBound,
              other.extent.upperBound <= outputBytes - guidBackupBytes(for: sectorSize),
              Set([firstID, second.id, diskID]).count == 3 else { throw FileOperationFailure.invalidRequest }
        let volumes = [(first, firstID), (other, second.id)].map { volume, id in
            BlankDiskImageProducer.GUIDVolume(sectors: UInt32(volume.extent.lowerBound / 512)..<UInt32(volume.extent.upperBound / 512),
                label: volume.label, kind: .apfs, identity: id)
        }
        return BlankDiskImageProducer.guidMap(sectors: outputBytes / 512, volumes: volumes, diskIdentity: diskID,
            logicalSectorSize: sectorSize).map { .init(offset: $0.offset, bytes: $0.contents) }
    }

    package struct ConvertedPartition {
        package enum Kind: Sendable { case basicData, linux, hfs }

        let number: Int
        let bytes: Range<UInt64>
        let label: String
        let kind: Kind
        let identity: UUID

        package init(number: Int, bytes: Range<UInt64>, label: String, kind: Kind, identity: UUID) {
            self.number = number
            self.bytes = bytes
            self.label = label
            self.kind = kind
            self.identity = identity
        }
    }

    package static let standardGUIDFirstUsableByte = 512 * (2 + BlankDiskImageOptions.guidTableSectors)
    package static let standardGUIDBackupBytes = guidBackupBytes(for: .bytes512)

    package static func guidBackupBytes(for sectorSize: BlankDiskImageOptions.LogicalSectorSize) -> UInt64 {
        512 * BlankDiskImageOptions.guidTableSectors + UInt64(sectorSize.rawValue)
    }

    package static func convertingPrimaryMBR(_ mbr: Data, inputSize: UInt64, outputSize: UInt64, diskIdentity: UUID,
                                             partitions: [ConvertedPartition]) throws -> Self {
        guard (1...4).contains(partitions.count), partitions.allSatisfy({ (1...4).contains($0.number) }) else {
            throw FileOperationFailure.invalidRequest
        }
        return try convertingMBRData(mbr, inputSize: inputSize, outputSize: outputSize, diskIdentity: diskIdentity, partitions: partitions)
    }

    package static func convertingExtendedMBR(_ mbr: Data, records: [Replacement], inputSize: UInt64, outputSize: UInt64,
                                               diskIdentity: UUID, partitions: [ConvertedPartition]) throws -> Self {
        guard partitions.contains(where: { $0.number > 4 }),
              partitions.allSatisfy({ (1...20).contains($0.number) && $0.kind == .basicData }) else {
            throw FileOperationFailure.invalidRequest
        }
        let layout = try convertingMBRData(mbr, inputSize: inputSize, outputSize: outputSize, diskIdentity: diskIdentity, partitions: partitions)
        let checked = Self(range: 0..<inputSize, outputByteCount: outputSize,
            replacements: (layout.replacements + records).sorted { $0.offset < $1.offset })
        guard checked.convertsLegacyMapToGUID(from: inputSize) else { throw FileOperationFailure.invalidRequest }
        return checked
    }

    private static func convertingMBRData(_ mbr: Data, inputSize: UInt64, outputSize: UInt64, diskIdentity: UUID,
                                          partitions: [ConvertedPartition]) throws -> Self {
        guard mbr.count == 512 else { throw FileOperationFailure.invalidRequest }
        let front = mbr + Data(count: Int(standardGUIDFirstUsableByte) - 512)
        return try convertingDataMap(front, inputSize: inputSize, outputSize: outputSize, diskIdentity: diskIdentity, partitions: partitions)
    }

    package static func convertingApplePartitionMap(_ front: Data, inputSize: UInt64, outputSize: UInt64, diskIdentity: UUID,
                                                     partitions: [ConvertedPartition]) throws -> Self {
        guard (1...32).contains(partitions.count), partitions.allSatisfy({ (2...32).contains($0.number) && $0.kind == .hfs }) else {
            throw FileOperationFailure.invalidRequest
        }
        return try convertingDataMap(front, inputSize: inputSize, outputSize: outputSize, diskIdentity: diskIdentity, partitions: partitions)
    }

    private static func convertingDataMap(_ front: Data, inputSize: UInt64, outputSize: UInt64, diskIdentity: UUID,
                                          partitions: [ConvertedPartition]) throws -> Self {
        guard front.count == Int(standardGUIDFirstUsableByte), inputSize >= standardGUIDFirstUsableByte, outputSize <= 1 << 30,
              inputSize.isMultiple(of: 512), outputSize.isMultiple(of: 512),
              inputSize <= outputSize, outputSize - inputSize >= standardGUIDBackupBytes, !partitions.isEmpty,
              Set(partitions.map(\.number)).count == partitions.count,
              Set([diskIdentity] + partitions.map(\.identity)).count == partitions.count + 1,
              partitions.allSatisfy({ !$0.bytes.isEmpty
                  && $0.bytes.lowerBound >= standardGUIDFirstUsableByte && $0.bytes.upperBound <= inputSize
                  && $0.bytes.lowerBound.isMultiple(of: 512) && $0.bytes.upperBound.isMultiple(of: 512)
                  && $0.label.utf16.count <= 35 }) else { throw FileOperationFailure.invalidRequest }
        let volumes = partitions.map { partition in
            let kind: BlankDiskImageProducer.GUIDVolume.Kind = switch partition.kind {
            case .basicData: .basicData
            case .linux: .linux
            case .hfs: .hfs
            }
            return BlankDiskImageProducer.GUIDVolume(sectors: UInt32(partition.bytes.lowerBound / 512)..<UInt32(partition.bytes.upperBound / 512),
                label: partition.label, kind: kind,
                entry: partition.number - 1, identity: partition.identity)
        }
        let patches = BlankDiskImageProducer.guidMap(sectors: outputSize / 512, volumes: volumes, diskIdentity: diskIdentity)
            .map { extent in
                let offset = front.startIndex + Int(extent.offset)
                let expected = extent.offset < standardGUIDFirstUsableByte
                    ? front.subdata(in: offset..<(offset + extent.contents.count)) : nil
                return Replacement(offset: extent.offset, expecting: expected, bytes: extent.contents)
            }
        return .init(range: 0..<inputSize, outputByteCount: outputSize, replacements: patches)
    }

    package static func replacingGUIDWithPrimaryMBR(front: Data, backup: Data, size: UInt64,
        partitions: [(slot: Int, bytes: Range<UInt64>, type: UInt8)]) throws -> Self {
        let tail = UInt64(backup.count)
        guard UInt64(front.count) == standardGUIDFirstUsableByte, tail == standardGUIDBackupBytes,
              size <= 1 << 30, size.isMultiple(of: 512), size > UInt64(front.count) + tail,
              (1...4).contains(partitions.count), Set(partitions.map(\.slot)).count == partitions.count else {
            throw FileOperationFailure.invalidRequest
        }
        var primary = Data(count: front.count)
        for part in partitions {
            let range = part.bytes
            guard (1...4).contains(part.slot), [0x06, 0x07, 0x0c, 0x83, 0xaf].contains(part.type),
                  !range.isEmpty, range.lowerBound >= UInt64(front.count), range.upperBound <= size - tail,
                  range.lowerBound.isMultiple(of: 512), range.upperBound.isMultiple(of: 512) else {
                throw FileOperationFailure.invalidRequest
            }
            let offset = 446 + (part.slot - 1) * 16
            let record = BlankDiskImageProducer.mbrPartitionRecord(type: part.type,
                start: UInt32(range.lowerBound / 512), count: UInt32((range.upperBound - range.lowerBound) / 512))
            primary.replaceSubrange(offset..<(offset + 16), with: record)
        }
        primary.write(UInt16(0xaa55), at: 510)
        return .init(range: 0..<size, replacements: [
            .init(offset: 0, expecting: front, bytes: primary),
            .init(offset: size - tail, expecting: backup, bytes: Data(count: backup.count)),
        ])
    }

    package static func retypePrimaryMBRPartition(_ format: BlankDiskImageOptions.PartitionFormat, slot: Int,
                                                  in sector: Data) throws -> Replacement {
        guard sector.count == 512, (1...4).contains(slot), let type = format.primaryMBRType
        else { throw FileOperationFailure.invalidRequest }
        let offset = 446 + (slot - 1) * 16
        guard sector[offset] == 0, sector[offset + 4] != 0 else { throw FileOperationFailure.sourceChanged }
        var replacement = sector
        replacement[offset + 4] = type
        return .init(offset: 0, expecting: sector, bytes: replacement)
    }

    package static func insertPrimaryMBRPartition(_ format: BlankDiskImageOptions.PartitionFormat, at extent: Range<UInt64>,
                                                  slot: Int, in sector: Data) throws -> Replacement {
        guard sector.count == 512, (1...4).contains(slot), let type = format.primaryMBRType,
              extent.lowerBound >= 1 << 20, extent.upperBound <= 1 << 30, !extent.isEmpty,
              extent.lowerBound.isMultiple(of: 512), extent.upperBound.isMultiple(of: 512) else {
            throw FileOperationFailure.invalidRequest
        }
        let start = UInt32(extent.lowerBound / 512), count = UInt32((extent.upperBound - extent.lowerBound) / 512)
        let offset = 446 + (slot - 1) * 16
        let record = offset..<(offset + 16)
        guard sector[record].allSatisfy({ $0 == 0 }) else { throw FileOperationFailure.sourceChanged }
        var replacement = sector
        replacement.replaceSubrange(record, with: BlankDiskImageProducer.mbrPartitionRecord(type: type,
            start: start, count: count))
        return .init(offset: 0, expecting: sector, bytes: replacement)
    }

    package static func resizePrimaryMBRPartition(_ original: Range<UInt64>, endingAt end: UInt64,
                                                   slot: Int, in sector: Data) throws -> Replacement {
        guard sector.count == 512, (1...4).contains(slot), original.lowerBound >= 512, !original.isEmpty,
              original.lowerBound < end, end <= 1 << 30, original.upperBound <= 1 << 30,
              [original.lowerBound, original.upperBound, end].allSatisfy({ $0.isMultiple(of: 512) })
        else { throw FileOperationFailure.invalidRequest }
        let offset = 446 + (slot - 1) * 16
        let start = UInt32(original.lowerBound / 512), count = UInt32(original.count / 512)
        let record = offset..<(offset + 16)
        let type = sector[offset + 4]
        let resized = UInt32((end - original.lowerBound) / 512)
        guard [0x04, 0x06, 0x07, 0x0b, 0x0c, 0x0e, 0x83].contains(type),
              type != 0x04 || end <= original.upperBound || resized <= UInt16.max else { throw FileOperationFailure.unsupported }
        let old = BlankDiskImageProducer.mbrPartitionRecord(type: type, start: start, count: count)
        var withoutCHS = old
        withoutCHS.resetBytes(in: 1..<4)
        withoutCHS.resetBytes(in: 5..<8)
        let usesLBAOnly = sector[record].elementsEqual(withoutCHS)
        guard usesLBAOnly || sector[record].elementsEqual(old) else { throw FileOperationFailure.unsupported }
        var replacement = sector
        if usesLBAOnly {
            replacement.write(resized, at: offset + 12)
        } else {
            replacement.replaceSubrange(record, with: BlankDiskImageProducer.mbrPartitionRecord(type: type, start: start, count: resized))
        }
        return .init(offset: 0, expecting: sector, bytes: replacement)
    }

    package static func relocatePrimaryMBRPartition(_ original: Range<UInt64>, to destination: Range<UInt64>, slot: Int,
        format: PartitionRelocation.Format, mediaBytes: UInt64, in sector: Data) throws -> Replacement {
        guard sector.count == 512, sector.startIndex == 0, sector[510..<512].elementsEqual([0x55, 0xaa]),
              sector[0..<440].allSatisfy({ $0 == 0 }), sector[444..<446].allSatisfy({ $0 == 0 }),
              (1...4).contains(slot), mediaBytes <= 1 << 30, mediaBytes.isMultiple(of: 512),
              original.count == destination.count, original.count >= 1 << 20, !original.overlaps(destination),
              original.lowerBound >= 512, destination.lowerBound >= 1 << 20,
              [original, destination].allSatisfy({ span in
                  span.upperBound <= mediaBytes && span.lowerBound.isMultiple(of: 512) && span.upperBound.isMultiple(of: 512)
              }) else { throw FileOperationFailure.invalidRequest }
        let allowedTypes: [UInt8] = switch format {
        case .volume(.fat16): [0x04, 0x06, 0x0e]
        case .volume(.fat32): [0x0b, 0x0c]
        case .volume(.exFAT), .ntfs: [0x07]
        case .volume(.ext4): [0x83]
        case .volume(.hfs): [0xaf]
        case .volume(.apfs), .volume(.ntfs): []
        }
        let offset = 446 + (slot - 1) * 16, type = sector[offset + 4]
        guard allowedTypes.contains(type) else { throw FileOperationFailure.unsupported }

        for sibling in stride(from: 446, to: 510, by: 16) {
            // Bootable layouts have a separate contract. Only one inactive,
            // primary data entry may change in the new image.
            guard sector[sibling] == 0 else { throw FileOperationFailure.unsupported }
            if sibling == offset { continue }
            let otherType = sector[sibling + 4]
            if otherType == 0 {
                guard sector[sibling..<(sibling + 16)].allSatisfy({ $0 == 0 }) else { throw FileOperationFailure.unsupported }
                continue
            }
            guard [0x04, 0x06, 0x07, 0x0b, 0x0c, 0x0e, 0x83, 0xaf].contains(otherType)
            else { throw FileOperationFailure.unsupported }
            let (first, length) = sector.withUnsafeBytes { bytes in
                let start = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: sibling + 8, as: UInt32.self))
                let count = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: sibling + 12, as: UInt32.self))
                return (UInt64(start) * 512, UInt64(count) * 512)
            }
            guard first >= 512, length > 0, first + length <= mediaBytes else { throw FileOperationFailure.unsupported }
            let other = first..<(first + length)
            guard !other.overlaps(original), !other.overlaps(destination) else { throw FileOperationFailure.unsupported }
        }

        let mapEntry = offset..<(offset + 16), length = UInt32(original.count / 512)
        let old = BlankDiskImageProducer.mbrPartitionRecord(type: type, start: UInt32(original.lowerBound / 512), count: length)
        var lbaOnly = old
        lbaOnly.resetBytes(in: 1..<4)
        lbaOnly.resetBytes(in: 5..<8)
        let usesLBAOnly = sector[mapEntry].elementsEqual(lbaOnly)
        guard usesLBAOnly || sector[mapEntry].elementsEqual(old) else { throw FileOperationFailure.unsupported }
        var changed = sector
        let newStart = UInt32(destination.lowerBound / 512)
        if usesLBAOnly { changed.write(newStart, at: offset + 8) }
        else { changed.replaceSubrange(mapEntry, with: BlankDiskImageProducer.mbrPartitionRecord(type: type, start: newStart, count: length)) }
        return .init(offset: 0, expecting: sector, bytes: changed)
    }

    package static func relocateAppleMapPartition(_ original: Range<UInt64>, to destination: Range<UInt64>,
        volume: Int, free: Int, mediaBytes: UInt64, records: Data) throws -> Replacement {
        let sector: UInt64 = 512
        guard records.startIndex == 0, (3 * 512...128 * 512).contains(records.count), records.count.isMultiple(of: 512),
              mediaBytes.isMultiple(of: sector), mediaBytes <= 1 << 30, original.upperBound <= mediaBytes,
              destination.upperBound <= mediaBytes, original.count == destination.count,
              original.count >= 1 << 20, !original.overlaps(destination), destination.lowerBound.isMultiple(of: 1 << 20),
              original.lowerBound.isMultiple(of: 4_096), original.count.isMultiple(of: 4_096) else {
            throw FileOperationFailure.invalidRequest
        }
        func field(_ bytes: Data, at offset: Int) -> UInt32 {
            bytes.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
        }
        func range(_ bytes: Data) -> Range<UInt64> {
            let first = UInt64(field(bytes, at: 8)) * sector
            return first..<(first + UInt64(field(bytes, at: 12)) * sector)
        }
        func record(_ id: Int) -> Data { Data(records[((id - 1) * 512)..<(id * 512)]) }
        func hasType(_ bytes: Data, _ type: String) -> Bool {
            bytes[48..<80].elementsEqual(Array(type.utf8) + Array(repeating: 0, count: 32 - type.utf8.count))
        }
        let count = Int(field(records, at: 4))
        guard (3...128).contains(count), (1...count).contains(volume), (1...count).contains(free), volume != free,
              records.count >= count * 512 else { throw FileOperationFailure.invalidRequest }
        let source = record(volume), gap = record(free), target = range(gap)
        guard range(source) == original, destination.lowerBound == target.lowerBound, destination.upperBound <= target.upperBound,
              hasType(source, "Apple_HFS") || hasType(source, "Apple_HFSX"), hasType(gap, "Apple_Free") else {
            throw FileOperationFailure.unsupported
        }
        let splits = destination.upperBound != target.upperBound
        let newCount = count + (splits ? 1 : 0)
        guard newCount <= 128, records.count == newCount * 512,
              !splits || records.suffix(512).allSatisfy({ $0 == 0 }) else { throw FileOperationFailure.unsupported }
        var mapSeen = false, spans: [Range<UInt64>] = []
        for id in 1...count {
            let entry = record(id), extents = range(entry), size = field(entry, at: 12), status = field(entry, at: 88)
            guard entry[0..<4].elementsEqual([0x50, 0x4d, 0, 0]), field(entry, at: 4) == count,
                  !extents.isEmpty, extents.lowerBound >= sector, extents.upperBound <= mediaBytes,
                  field(entry, at: 80) == 0, field(entry, at: 84) == size, entry[92...].allSatisfy({ $0 == 0 })
            else { throw FileOperationFailure.unsupported }
            if hasType(entry, "Apple_partition_map") {
                guard !mapSeen, extents.lowerBound == sector, size >= newCount, status == 0x33
                else { throw FileOperationFailure.unsupported }
                mapSeen = true
            } else if hasType(entry, "Apple_Free") {
                guard status == 0x31 else { throw FileOperationFailure.unsupported }
            } else {
                guard hasType(entry, "Apple_HFS") || hasType(entry, "Apple_HFSX"), [0x33, 0x37].contains(status)
                else { throw FileOperationFailure.unsupported }
            }
            spans.append(extents)
        }
        spans.sort { $0.lowerBound < $1.lowerBound }
        guard mapSeen, spans.first?.lowerBound == sector, spans.last?.upperBound == mediaBytes,
              zip(spans, spans.dropFirst()).allSatisfy({ $0.upperBound == $1.lowerBound })
        else { throw FileOperationFailure.unsupported }

        var updated = records
        func place(_ entry: Data, in slot: Int, at span: Range<UInt64>) {
            var newEntry = entry
            let size = UInt32(span.count / 512)
            newEntry.writeBigEndian(UInt32(span.lowerBound / sector), at: 8)
            newEntry.writeBigEndian(size, at: 12)
            newEntry.writeBigEndian(size, at: 84)
            updated.replaceSubrange(((slot - 1) * 512)..<(slot * 512), with: newEntry)
        }
        place(source, in: volume, at: destination)
        if splits {
            place(gap, in: free, at: destination.upperBound..<target.upperBound)
            place(gap, in: newCount, at: original)
            for index in 0..<newCount { updated.writeBigEndian(UInt32(newCount), at: index * 512 + 4) }
        } else {
            place(gap, in: free, at: original)
        }
        return .init(offset: sector, expecting: records, bytes: updated)
    }

    package static func blankPartition(_ format: BlankDiskImageOptions.PartitionFormat, at extent: Range<UInt64>, label: String,
        sectorSize: BlankDiskImageOptions.LogicalSectorSize, serial: UInt32, volumeID: UUID, timestamp: Date,
        includesEFIDirectory: Bool = false,
        check: () throws -> Void) throws -> [Replacement] {
        try partitionContents(format, at: extent, label: label, sectorSize: sectorSize, serial: serial, volumeID: volumeID,
            timestamp: timestamp, includesEFIDirectory: includesEFIDirectory, files: [], check: check)
    }

    static func authoredExchangePartition(_ partition: AuthoredExchangePartition, sectorSize: BlankDiskImageOptions.LogicalSectorSize,
                                           including files: [DiskImageInput], check: () throws -> Void) throws -> [Replacement] {
        try partitionContents(partition.format, at: partition.extent, label: partition.label, sectorSize: sectorSize,
            serial: .random(in: 1...UInt32.max), volumeID: partition.id, timestamp: Date(), includesEFIDirectory: false,
            files: files, check: check)
    }

    private static func partitionContents(_ format: BlankDiskImageOptions.PartitionFormat, at extent: Range<UInt64>, label: String,
        sectorSize: BlankDiskImageOptions.LogicalSectorSize, serial: UInt32, volumeID: UUID, timestamp: Date,
        includesEFIDirectory: Bool, files: [DiskImageInput], check: () throws -> Void) throws -> [Replacement] {
        let length = extent.upperBound - extent.lowerBound
        guard format.canCreateEmptyPartition(at: extent, sectorSize: sectorSize), serial != 0,
              files.isEmpty || format == .exFAT || format == .fat32, let name = format.volumeName(label) else {
            throw FileOperationFailure.invalidRequest
        }
        if includesEFIDirectory {
            guard format == .fat32, extent.lowerBound.isMultiple(of: 1 << 20),
                  length == UInt64(BlankDiskImageOptions.efiSystemPartitionSizeMiB(for: sectorSize)) << 20
            else { throw FileOperationFailure.invalidRequest }
        }
        let start = UInt32(extent.lowerBound / 512), total = UInt32(length / 512)
        let extents: [BlankDiskImageProducer.Extent] = switch format {
        case .exFAT:
            try BlankDiskImageProducer.exFATVolume(start: start, total: total, label: name, files: files,
                serial: serial, sectorSize: sectorSize, check: check)
        case .fat32:
            try BlankDiskImageProducer.fat32Volume(start: start, total: total, label: name, files: files,
                includesEFIDirectory: includesEFIDirectory, serial: serial, sectorSize: sectorSize, check: check)
        case .fat16: try BlankDiskImageProducer.fat16Volume(start: start, total: total, label: name, files: [], serial: serial, check: check)
        case .hfsPlus, .hfsX:
            try HFSImageVolume.extents(sectors: total, name: name, caseSensitive: format == .hfsX, files: [],
                volumeID: volumeID, timestamp: timestamp, check: check)
                .map { .init(sector: UInt64(start) + $0.sector, contents: $0.bytes) }
        case .ext4:
            try Ext4ImageVolume.extents(sectors: total, name: name, files: [], volumeID: volumeID, timestamp: timestamp, check: check)
                .map { .init(sector: UInt64(start) + $0.sector, contents: $0.bytes) }
        case .apfs, .apfsCaseSensitive: throw FileOperationFailure.invalidRequest
        }
        return extents.sorted { $0.sector < $1.sector }.map { .init(offset: $0.offset, bytes: $0.contents) }
    }
}

private extension Data {
    mutating func write<T: FixedWidthInteger>(_ number: T, at offset: Int) {
        Swift.withUnsafeBytes(of: number.littleEndian) { replaceSubrange(offset..<(offset + $0.count), with: $0) }
    }
}
