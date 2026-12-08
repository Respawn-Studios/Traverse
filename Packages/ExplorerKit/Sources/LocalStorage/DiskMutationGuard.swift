import Foundation

public struct DiskMutationTarget: Equatable, Sendable {
    public let bsdDevice: String
    public let isInternal: Bool
    public let isDiskImage: Bool
    public let isSystemOrBoot: Bool
    public let mountPoint: URL?
    public let mountPoints: [URL]
    public let isUserProtected: Bool

    public init(
        bsdDevice: String,
        isInternal: Bool,
        isDiskImage: Bool,
        isSystemOrBoot: Bool,
        mountPoint: URL? = nil,
        mountPoints: [URL] = [],
        isUserProtected: Bool = false
    ) {
        self.bsdDevice = bsdDevice
        self.isInternal = isInternal
        self.isDiskImage = isDiskImage
        self.isSystemOrBoot = isSystemOrBoot
        self.mountPoint = mountPoint
        self.mountPoints = mountPoints.isEmpty ? (mountPoint.map { [$0] } ?? []) : mountPoints
        self.isUserProtected = isUserProtected
    }
}

public enum DiskMutationRefusal: Error, LocalizedError, Equatable, Sendable {
    case invalidDeviceIdentifier
    case invalidVolumeName
    case internalDiskBlocked
    case systemOrBootVolumeBlocked
    case protectedPathBlocked
    case userProtectedDrive

    public var errorDescription: String? {
        switch self {
        case .invalidDeviceIdentifier: return "Invalid BSD disk identifier."
        case .invalidVolumeName: return "Volume name contains disallowed characters or is empty."
        case .internalDiskBlocked: return "Traverse blocks destructive formatting on internal system disks."
        case .systemOrBootVolumeBlocked: return "Traverse blocks destructive operations on macOS boot or system volumes."
        case .protectedPathBlocked: return "Target volume contains your Home folder or the running Traverse app."
        case .userProtectedDrive: return "This drive is protected in Traverse Drive Protection settings."
        }
    }
}

/// Hard safety gate for all destructive disk operations (`eraseVolume`, `eraseDisk`, `deleteVolume`).
/// Re-validated immediately before invoking `/usr/sbin/diskutil`.
public enum DiskMutationGuard {
    private static let bsdPattern = #"^disk[0-9]{1,5}(s[0-9]{1,5}){0,2}$"#

    public static func validateBSDDevice(_ device: String) throws {
        guard device.range(of: bsdPattern, options: .regularExpression) != nil else {
            throw DiskMutationRefusal.invalidDeviceIdentifier
        }
    }

    public static func validateVolumeName(_ name: String, format: TraverseDiskFormat? = nil) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 64,
              trimmed != ".", trimmed != "..", !trimmed.hasPrefix("-") else {
            throw DiskMutationRefusal.invalidVolumeName
        }
        let forbidden = CharacterSet(charactersIn: "/:\0\n\r\t`$;|&<>").union(.controlCharacters)
        guard trimmed.rangeOfCharacter(from: forbidden) == nil else {
            throw DiskMutationRefusal.invalidVolumeName
        }
        if let format {
            switch format {
            case .fat32:
                guard trimmed.utf8.count <= 11,
                      trimmed.unicodeScalars.allSatisfy({ $0.isASCII && !CharacterSet(charactersIn: "\"*+,./:;<=>?[\\]|").contains($0) }) else {
                    throw DiskMutationRefusal.invalidVolumeName
                }
            case .exFAT:
                guard trimmed.utf16.count <= 15 else {
                    throw DiskMutationRefusal.invalidVolumeName
                }
            case .apfs, .apfsCaseSensitive, .hfsPlus:
                break
            }
        }
        return trimmed
    }

    /// Validates that `target` is safe for destructive format/erase/delete.
    public static func requireDestructiveMutationAllowed(_ target: DiskMutationTarget) throws {
        try validateBSDDevice(target.bsdDevice)
        if target.bsdDevice == "disk0" || target.bsdDevice.hasPrefix("disk0s") {
            throw DiskMutationRefusal.systemOrBootVolumeBlocked
        }
        if target.isSystemOrBoot {
            throw DiskMutationRefusal.systemOrBootVolumeBlocked
        }
        if target.isInternal && !target.isDiskImage {
            throw DiskMutationRefusal.internalDiskBlocked
        }
        if target.isUserProtected {
            throw DiskMutationRefusal.userProtectedDrive
        }
        let allMounts = Set(target.mountPoints.map { $0.standardizedFileURL.path } + (target.mountPoint.map { [$0.standardizedFileURL.path] } ?? []))
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let app = Bundle.main.bundleURL.standardizedFileURL.path
        for mount in allMounts {
            if mount == "/" || mount == "/System/Volumes/Data" || mount.hasPrefix("/System/") {
                throw DiskMutationRefusal.systemOrBootVolumeBlocked
            }
            if home == mount || home.hasPrefix(mount + "/") || app == mount || app.hasPrefix(mount + "/") {
                throw DiskMutationRefusal.protectedPathBlocked
            }
        }
    }
}
