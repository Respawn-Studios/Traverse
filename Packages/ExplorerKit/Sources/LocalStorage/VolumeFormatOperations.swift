import Foundation

public enum TraverseDiskFormat: String, CaseIterable, Identifiable, Sendable {
    case apfs = "APFS"
    case apfsCaseSensitive = "Case-sensitive APFS"
    case exFAT = "ExFAT"
    case fat32 = "MS-DOS FAT32"
    case hfsPlus = "JHFS+"

    public var id: Self { self }
    public var displayName: String {
        switch self {
        case .apfs: return "APFS (macOS)"
        case .apfsCaseSensitive: return "APFS (Case-sensitive)"
        case .exFAT: return "ExFAT (macOS & Windows)"
        case .fat32: return "FAT32 (Universal)"
        case .hfsPlus: return "Mac OS Extended (Journaled)"
        }
    }
}

public enum TraversePartitionScheme: String, CaseIterable, Identifiable, Sendable {
    case gpt = "GPT"
    case mbr = "MBR"
    public var id: Self { self }
    public var displayName: String {
        switch self {
        case .gpt: return "GUID Partition Map (GPT)"
        case .mbr: return "Master Boot Record (MBR)"
        }
    }
}

public struct DiskOperationOutput: Equatable, Sendable {
    public let succeeded: Bool
    public let exitCode: Int32
    public let log: String
}

/// Non-shell `/usr/sbin/diskutil` wrapper guarded by `DiskMutationGuard`.
public enum VolumeFormatOperations {
    private static let diskutil = URL(fileURLWithPath: "/usr/sbin/diskutil")

    /// Live mutation-time revalidation via `diskutil info -plist` to prevent BSD identifier TOCTOU.
    private static func revalidateLiveTarget(_ target: DiskMutationTarget) async throws {
        try DiskMutationGuard.requireDestructiveMutationAllowed(target)
        let info = try await runDiskUtilRaw(["info", "-plist", target.bsdDevice])
        guard info.exitCode == 0,
              let plist = try? PropertyListSerialization.propertyList(from: info.data, options: [], format: nil) as? [String: Any] else {
            throw DiskMutationRefusal.invalidDeviceIdentifier
        }
        let isInternal = (plist["Internal"] as? Bool) ?? true
        let isOSInternal = (plist["OSInternal"] as? Bool) ?? false
        let isSystemImage = (plist["SystemImage"] as? Bool) ?? false
        let busProtocol = (plist["BusProtocol"] as? String) ?? ""
        let mediaName = (plist["MediaName"] as? String) ?? ""
        let looksLikeDiskImage = busProtocol.localizedCaseInsensitiveContains("Disk Image")
            || mediaName.localizedCaseInsensitiveContains("Disk Image")
            || target.isDiskImage
        let liveMount = (plist["MountPoint"] as? String).flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        let liveTarget = DiskMutationTarget(
            bsdDevice: target.bsdDevice,
            isInternal: isInternal,
            isDiskImage: looksLikeDiskImage,
            isSystemOrBoot: target.isSystemOrBoot || isOSInternal || isSystemImage,
            mountPoint: liveMount ?? target.mountPoint,
            mountPoints: target.mountPoints + (liveMount.map { [$0] } ?? []),
            isUserProtected: target.isUserProtected
        )
        try DiskMutationGuard.requireDestructiveMutationAllowed(liveTarget)
    }

    public static func quickFormatVolume(
        target: DiskMutationTarget,
        format: TraverseDiskFormat,
        newName: String,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) async throws -> DiskOperationOutput {
        try await revalidateLiveTarget(target)
        let safeName = try DiskMutationGuard.validateVolumeName(newName, format: format)
        _ = try? await runDiskUtil(["unmount", target.bsdDevice])
        return try await runDiskUtilStreaming(["eraseVolume", format.rawValue, safeName, target.bsdDevice], onProgress: onProgress)
    }

    public static func quickFormatWholeDisk(
        target: DiskMutationTarget,
        format: TraverseDiskFormat,
        scheme: TraversePartitionScheme,
        newName: String,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) async throws -> DiskOperationOutput {
        try await revalidateLiveTarget(target)
        let safeName = try DiskMutationGuard.validateVolumeName(newName, format: format)
        _ = try? await runDiskUtil(["unmountDisk", target.bsdDevice])
        return try await runDiskUtilStreaming(["eraseDisk", format.rawValue, safeName, scheme.rawValue, target.bsdDevice], onProgress: onProgress)
    }

    public static func addAPFSVolume(
        container: DiskMutationTarget,
        name: String,
        caseSensitive: Bool = false,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) async throws -> DiskOperationOutput {
        try await revalidateLiveTarget(container)
        let safeName = try DiskMutationGuard.validateVolumeName(name, format: caseSensitive ? .apfsCaseSensitive : .apfs)
        let fs = caseSensitive ? "Case-sensitive APFS" : "APFS"
        return try await runDiskUtilStreaming(["apfs", "addVolume", container.bsdDevice, fs, safeName], onProgress: onProgress)
    }

    public static func deleteAPFSVolume(
        target: DiskMutationTarget,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) async throws -> DiskOperationOutput {
        try await revalidateLiveTarget(target)
        _ = try? await runDiskUtil(["unmount", target.bsdDevice])
        return try await runDiskUtilStreaming(["apfs", "deleteVolume", target.bsdDevice], onProgress: onProgress)
    }

    public static func renameVolume(target: DiskMutationTarget, newName: String) async throws -> DiskOperationOutput {
        try DiskMutationGuard.validateBSDDevice(target.bsdDevice)
        let safeName = try DiskMutationGuard.validateVolumeName(newName)
        return try await runDiskUtil(["renameVolume", target.bsdDevice, safeName])
    }

    private static func runDiskUtilRaw(_ arguments: [String]) async throws -> (exitCode: Int32, data: Data) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = diskutil
                proc.arguments = arguments
                let pipe = Pipe()
                proc.standardOutput = pipe
                proc.standardError = FileHandle.nullDevice
                do {
                    try proc.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    proc.waitUntilExit()
                    continuation.resume(returning: (proc.terminationStatus, data))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    fileprivate static func runDiskUtil(_ arguments: [String]) async throws -> DiskOperationOutput {
        try await runDiskUtilStreaming(arguments, onProgress: nil)
    }

    /// Serialized streaming runner avoiding concurrent `readabilityHandler` vs `terminationHandler` FileHandle races.
    fileprivate static func runDiskUtilStreaming(
        _ arguments: [String],
        onProgress: (@Sendable (String) -> Void)?
    ) async throws -> DiskOperationOutput {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = diskutil
                proc.arguments = arguments
                let pipe = Pipe()
                proc.standardOutput = pipe
                proc.standardError = pipe
                do {
                    try proc.run()
                    let reader = pipe.fileHandleForReading
                    var collected = ""
                    while true {
                        let chunk = reader.availableData
                        if chunk.isEmpty { break }
                        let text = String(decoding: chunk, as: UTF8.self)
                        collected += text
                        onProgress?(text)
                    }
                    proc.waitUntilExit()
                    continuation.resume(returning: DiskOperationOutput(
                        succeeded: proc.terminationStatus == 0,
                        exitCode: proc.terminationStatus,
                        log: collected.trimmingCharacters(in: .whitespacesAndNewlines)
                    ))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

/// Live-streaming First Aid (`diskutil verifyVolume` / `repairVolume` / `verifyDisk` / `repairDisk`).
public enum VolumeFirstAid {
    public enum Mode: String, CaseIterable, Identifiable, Sendable {
        case verifyVolume = "Verify Volume"
        case repairVolume = "Repair Volume"
        case verifyDisk = "Verify Disk"
        case repairDisk = "Repair Disk"
        public var id: Self { self }
        var verb: String {
            switch self {
            case .verifyVolume: return "verifyVolume"
            case .repairVolume: return "repairVolume"
            case .verifyDisk: return "verifyDisk"
            case .repairDisk: return "repairDisk"
            }
        }
    }

    public static func run(
        bsdDevice: String,
        mode: Mode,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) async throws -> DiskOperationOutput {
        try DiskMutationGuard.validateBSDDevice(bsdDevice)
        return try await VolumeFormatOperations.runDiskUtilStreaming([mode.verb, bsdDevice], onProgress: onProgress)
    }
}
