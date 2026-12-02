import CoreFoundation
import Darwin
import DiskArbitration
import Foundation

/// Captured presentation metadata only. This result grants no disk-operation
/// authority and must never substitute for a freshly prepared native action.
public struct VolumeInspection: Sendable {
    public let volume: ManagedVolume
    public let deviceName: String
    public let fields: Fields
    public let space: Space?
    public let fatMount: FATMount?
    public let capturedAt: Date
    public init(volume: ManagedVolume, deviceName: String, fields: Fields, space: Space? = nil,
                fatMount: FATMount? = nil, capturedAt: Date = Date()) {
        self.volume = volume
        self.deviceName = deviceName
        self.fields = fields
        self.space = space
        self.fatMount = fatMount
        self.capturedAt = capturedAt
    }

    /// Capabilities reported for the selected mounted FAT filesystem.
    /// Neither an observed flag nor this type authorizes publication.
    public struct FATMount: Equatable, Sendable {
        public let usesFSKit: Bool
        public let exclusiveRename: Bool?
        public let posixPermissions: Bool?
        public let extendedSecurity: Bool?

        fileprivate static func read(_ mount: VolumeMountedRoot) -> Self? {
            guard VolumeMountedRoot.matches(mount.fileSystem.f_fstypename, "msdos") else { return nil }
            return mount.withHeldDirectory { _ in
                let fresh = URL(fileURLWithPath: mount.url.path, isDirectory: true)
                let values = try? fresh.resourceValues(forKeys: [.volumeSupportsExclusiveRenamingKey,
                    .volumeSupportsAccessPermissionsKey, .volumeSupportsExtendedSecurityKey])
                return .init(usesFSKit: mount.fileSystem.f_flags_ext & UInt32(MNT_EXT_FSKIT) != 0,
                    exclusiveRename: values?.volumeSupportsExclusiveRenaming, posixPermissions: values?.volumeSupportsAccessPermissions,
                    extendedSecurity: values?.volumeSupportsExtendedSecurity)
            }
        }
    }

    static func mountedFacts(_ volume: ManagedVolume, deviceName: String) -> (Space?, FATMount?) {
        guard let mount = VolumeMountedRoot.observe(volume, deviceName: deviceName) else { return (nil, nil) }
        return (Space.read(at: mount.url, matching: mount.observed, filesystem: mount.fileSystem), FATMount.read(mount))
    }

    /// The filesystem's capacity and space available to an unprivileged user.
    /// The difference is not per-volume usage on space-sharing filesystems.
    public struct Space: Sendable, Equatable {
        public let capacity: UInt64
        public let available: UInt64
        public let free: UInt64?
        public let observedAt: Date
        public let reportedUsed: NativeVolumeUsedSpace?
        public var used: UInt64? { reportedUsed?.bytes }
        public var capacityMinusFree: UInt64? { free.map { capacity - $0 } }
        public var freeUnavailableToApps: UInt64? { free.flatMap { $0 >= available ? $0 - available : nil } }

        public static func observed(blocks: UInt64, available: UInt64, blockSize: UInt64, freeBlocks: UInt64? = nil,
                                    reportedUsed: NativeVolumeUsedSpace? = nil) -> Self? {
            let (capacity, capacityOverflow) = blocks.multipliedReportingOverflow(by: blockSize)
            let (availableBytes, availableOverflow) = available.multipliedReportingOverflow(by: blockSize)
            guard blockSize > 0, capacity > 0, !capacityOverflow, !availableOverflow, availableBytes <= capacity else { return nil }
            let free = freeBlocks.flatMap { blocks -> UInt64? in
                let (bytes, overflow) = blocks.multipliedReportingOverflow(by: blockSize)
                return !overflow && bytes >= availableBytes && bytes <= capacity ? bytes : nil
            }
            return .init(capacity: capacity, available: availableBytes, free: free, observedAt: Date(), reportedUsed: reportedUsed)
        }

        /// Blocking metadata for the exact mounted root. The caller owns the
        /// access lifetime and calls this from its existing inspection lane.
        public static func read(at url: URL, matching expected: stat, filesystem: statfs) -> Self? {
            guard url.isFileURL, expected.st_mode & S_IFMT == S_IFDIR, filesystem.f_bsize > 0,
                  VolumeMountedRoot.matches(filesystem.f_mntonname, url.standardizedFileURL.path) else { return nil }
            let identity = MountScopeObservation.Object(expected)
            let mount = VolumeMountedRoot(url: url, observed: expected, fileSystem: filesystem)
            let used = mount.withHeldDirectory { NativeVolumeUsedSpace.read(directoryDescriptor: $0) } ?? nil
            var named = stat()
            guard url.withUnsafeFileSystemRepresentation({ $0.map { lstat($0, &named) } ?? -1 }) == 0,
                  identity == MountScopeObservation.Object(named) else { return nil }
            return observed(blocks: filesystem.f_blocks, available: filesystem.f_bavail, blockSize: UInt64(filesystem.f_bsize),
                freeBlocks: filesystem.f_bfree, reportedUsed: used)
        }

    }

    public enum PartitionScheme: String, Sendable, Equatable {
        case guid = "GUID_partition_scheme"
        case masterBootRecord = "FDisk_partition_scheme"
        case apple = "Apple_partition_scheme"
    }

    public struct Fields: Sendable, Equatable {
        public let fileSystem: String?
        public let model: String?
        public let vendor: String?
        public let transport: String?
        public let mediaBytes: UInt64?
        public let outerDeviceBytes: UInt64?
        public let blockBytes: UInt64?
        public let writable: Bool?
        public let removable: Bool?
        public let partitionScheme: PartitionScheme?
        public init(fileSystem: String? = nil, model: String? = nil, vendor: String? = nil, transport: String? = nil,
                    mediaBytes: UInt64? = nil, outerDeviceBytes: UInt64? = nil, blockBytes: UInt64? = nil,
                    writable: Bool? = nil, removable: Bool? = nil, partitionScheme: PartitionScheme? = nil) {
            self.fileSystem = fileSystem; self.model = model; self.vendor = vendor; self.transport = transport
            self.mediaBytes = mediaBytes; self.outerDeviceBytes = outerDeviceBytes; self.blockBytes = blockBytes
            self.writable = writable; self.removable = removable
            self.partitionScheme = partitionScheme
        }
        internal static func read(_ volume: NSDictionary, outer: NSDictionary?) -> Self {
            func text(_ key: CFString) -> String? { string(volume[key]) ?? string(outer?[key]) }
            let wholeMedia = boolean(volume[kDADiskDescriptionMediaWholeKey]) == true
                ? volume : outer.flatMap { boolean($0[kDADiskDescriptionMediaWholeKey]) == true ? $0 : nil }
            return .init(fileSystem: string(volume[kDADiskDescriptionVolumeKindKey]),
                model: text(kDADiskDescriptionDeviceModelKey), vendor: text(kDADiskDescriptionDeviceVendorKey),
                transport: text(kDADiskDescriptionDeviceProtocolKey), mediaBytes: unsigned(volume[kDADiskDescriptionMediaSizeKey]),
                outerDeviceBytes: outer.flatMap { unsigned($0[kDADiskDescriptionMediaSizeKey]) },
                blockBytes: unsigned(volume[kDADiskDescriptionMediaBlockSizeKey]),
                writable: boolean(volume[kDADiskDescriptionMediaWritableKey]),
                removable: boolean(outer?[kDADiskDescriptionMediaRemovableKey] ?? volume[kDADiskDescriptionMediaRemovableKey]),
                partitionScheme: wholeMedia.flatMap { string($0[kDADiskDescriptionMediaContentKey]) }.flatMap(PartitionScheme.init(rawValue:)))
        }
        private static func string(_ value: Any?) -> String? {
            guard let value = value as? String, value.utf8.count <= 512,
                  !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        private static func boolean(_ value: Any?) -> Bool? {
            guard let value, CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() else { return nil }
            return value as? Bool
        }
        internal static func unsigned(_ value: Any?) -> UInt64? {
            guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                  ["c", "C", "s", "S", "i", "I", "l", "L", "q", "Q"].contains(String(cString: value.objCType)),
                  value.compare(0) != .orderedAscending, value.compare(NSNumber(value: Int64.max)) != .orderedDescending else { return nil }
            return value.uint64Value
        }
    }
}

private struct VolumeMountedRoot {
    let url: URL
    let observed: stat
    let fileSystem: statfs

    static func observe(_ volume: ManagedVolume, deviceName: String) -> Self? {
        guard volume.deviceKind != .unknown, let url = volume.url, let device = volume.fileSystemID else { return nil }
        var observed = stat(), mounted = statfs()
        guard lstat(url.path, &observed) == 0, observed.st_mode & S_IFMT == S_IFDIR, Int64(observed.st_dev) == device,
              statfs(url.path, &mounted) == 0, mounted.f_flags & UInt32(MNT_LOCAL) != 0,
              matches(mounted.f_mntonname, url.standardizedFileURL.path),
              matches(mounted.f_mntfromname, "/dev/" + deviceName) else { return nil }
        return .init(url: url, observed: observed, fileSystem: mounted)
    }

    func withHeldDirectory<Value>(_ read: (Int32) -> Value) -> Value? {
        let descriptor = url.withUnsafeFileSystemRepresentation {
            $0.map { open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY) } ?? -1
        }
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        let identity = MountScopeObservation.Object(observed)
        func matchesHeldMount() -> Bool {
            var held = stat(), named = stat(), mounted = statfs()
            return fstat(descriptor, &held) == 0 && lstat(url.path, &named) == 0
                && identity == MountScopeObservation.Object(held) && identity == MountScopeObservation.Object(named)
                && fstatfs(descriptor, &mounted) == 0
                && fileSystem.f_fsid.val.0 == mounted.f_fsid.val.0 && fileSystem.f_fsid.val.1 == mounted.f_fsid.val.1
                && fileSystem.f_flags_ext == mounted.f_flags_ext
                && Self.same(fileSystem.f_mntonname, mounted.f_mntonname)
                && Self.same(fileSystem.f_mntfromname, mounted.f_mntfromname)
                && Self.same(fileSystem.f_fstypename, mounted.f_fstypename)
        }
        guard matchesHeldMount() else { return nil }
        let value = read(descriptor)
        return matchesHeldMount() ? value : nil
    }

    static func matches<T>(_ field: T, _ value: String) -> Bool {
        withUnsafeBytes(of: field) { $0.prefix(while: { $0 != 0 }).elementsEqual(value.utf8) }
    }

    private static func same<T>(_ lhs: T, _ rhs: T) -> Bool {
        withUnsafeBytes(of: lhs) { left in
            withUnsafeBytes(of: rhs) { right in
                left.prefix(while: { $0 != 0 }).elementsEqual(right.prefix(while: { $0 != 0 }))
            }
        }
    }
}

public protocol VolumeInspecting: Sendable {
    func inspect(_ target: ManagedVolume) async throws -> VolumeInspection
}
