import Foundation

public struct APFSSpaceReport: Sendable {
    public struct Member: Identifiable, Sendable {
        public let id: UUID
        public let device: String
        public let name: String?
        public let roles: [String]
        public let bytesInUse: UInt64?
        public let isSelectedVolume: Bool

        public init(id: UUID, device: String, name: String?, roles: [String], bytesInUse: UInt64?, isSelectedVolume: Bool) {
            self.id = id
            self.device = device
            self.name = name
            self.roles = roles
            self.bytesInUse = bytesInUse
            self.isSelectedVolume = isSelectedVolume
        }
    }

    public let volume: ManagedVolume
    public let containerCapacity: UInt64
    public let sharedFreeBytes: UInt64
    public let volumeCount: Int
    public let volumeBytesInUse: UInt64?
    public let quota: UInt64?
    public let reserve: UInt64?
    public let capturedAt: Date
    public let members: [Member]

    public init(volume: ManagedVolume, containerCapacity: UInt64, sharedFreeBytes: UInt64, volumeCount: Int,
                volumeBytesInUse: UInt64?, quota: UInt64?, reserve: UInt64?, capturedAt: Date, members: [Member] = []) {
        self.volume = volume
        self.containerCapacity = containerCapacity
        self.sharedFreeBytes = sharedFreeBytes
        self.volumeCount = volumeCount
        self.volumeBytesInUse = volumeBytesInUse
        self.quota = quota
        self.reserve = reserve
        self.capturedAt = capturedAt
        self.members = members
    }
}

public struct APFSResizeLimitsReport: Sendable {
    public let volume: ManagedVolume
    public let currentContainerBytes: UInt64
    public let currentPartitionBytes: UInt64
    public let minimumBytes: UInt64
    public let recommendedMinimumBytes: UInt64?
    public let maximumBytes: UInt64
    public let capturedAt: Date

    public init(volume: ManagedVolume, currentContainerBytes: UInt64, currentPartitionBytes: UInt64, minimumBytes: UInt64,
                recommendedMinimumBytes: UInt64?, maximumBytes: UInt64, capturedAt: Date) {
        self.volume = volume; self.currentContainerBytes = currentContainerBytes; self.currentPartitionBytes = currentPartitionBytes
        self.minimumBytes = minimumBytes; self.recommendedMinimumBytes = recommendedMinimumBytes
        self.maximumBytes = maximumBytes; self.capturedAt = capturedAt
    }
}

/// Read capacity for one selected mounted APFS volume. The report carries no
/// authority to change the volume or its container.
public struct APFSSpaceReportReader: Sendable {
    public enum Failure: Error, Sendable, Equatable {
        case unsupported, changed, unavailable

        public var userMessage: String {
            switch self {
            case .unsupported: "Choose a mounted APFS volume to check its shared space."
            case .changed: "The selected volume or container changed. Open Drive Details again."
            case .unavailable: "macOS did not return a readable APFS space report."
            }
        }
    }

    private struct Location: Equatable, Sendable {
        let container: String
        let uuid: UUID?
    }

    private struct SelectedVolume: Sendable {
        let volume: ManagedVolume
        let device: String
        let uuid: UUID
        let location: Location
    }

    private struct ResizeIdentity: Equatable {
        let containerUUID: UUID
        let containerBytes: UInt64
        let store: APFSContainerObservation.Store
    }

    typealias Inquiry = @Sendable ([String], APFSVolumeTool.Cancellation) async throws -> Data
    private let inspector: any VolumeInspecting
    private let inquire: Inquiry

    public init(inspector: any VolumeInspecting = VolumeLifecycle.shared) {
        let tool = APFSVolumeTool()
        self.init(inspector: inspector, inquire: { try await tool.inquire($0, cancellation: $1) })
    }

    init(inspector: any VolumeInspecting, inquire: @escaping Inquiry) {
        self.inspector = inspector
        self.inquire = inquire
    }

    public func read(_ volume: ManagedVolume) async throws -> APFSSpaceReport {
        try await checking(volume) { selected, cancellation in
            let container = try await readContainer(selected, cancellation: cancellation)
            return try Self.decode(container, location: selected.location, device: selected.device, uuid: selected.uuid, volume: volume)
        }
    }

    /// One fixed read-only limits command on the container of a selected volume.
    /// The response is informational and cannot be converted into a resize plan.
    public func readResizeLimits(_ volume: ManagedVolume) async throws -> APFSResizeLimitsReport {
        try await checking(volume) { selected, cancellation in
            let before = try Self.resizeIdentity(try await readContainer(selected, cancellation: cancellation), selected: selected)
            let limits = try await readTool(["apfs", "resizeContainer", selected.location.container, "limits", "-plist"],
                                            cancellation: cancellation)
            let after = try Self.resizeIdentity(try await readContainer(selected, cancellation: cancellation), selected: selected)
            guard before == after else { throw Failure.changed }
            return try Self.resizeReport(limits, identity: before, volume: volume)
        }
    }

    private func checking<Report: Sendable>(_ volume: ManagedVolume,
        report: (SelectedVolume, APFSVolumeTool.Cancellation) async throws -> Report) async throws -> Report {
        guard let url = volume.url, let uuid = volume.volumeUUID, volume.mediaID != nil, volume.fileSystemID != nil else {
            throw Failure.unsupported
        }
        let cancellation = APFSVolumeTool.Cancellation()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let before = try await inspector.inspect(volume)
            guard before.volume == volume else { throw Failure.changed }
            let device = before.deviceName
            guard before.fields.fileSystem?.lowercased() == "apfs", APFSSnapshotInventoryReader.validDevice(device) else {
                throw Failure.unsupported
            }
            func location() async throws -> Location {
                let info = try await readTool(["info", "-plist", device], cancellation: cancellation)
                return try Self.location(from: info, device: device, uuid: uuid, mount: url)
            }
            let initial = try await location()
            let value = try await report(.init(volume: volume, device: device, uuid: uuid, location: initial), cancellation)
            guard try await location() == initial else { throw Failure.changed }
            let after = try await inspector.inspect(volume)
            try Task.checkCancellation()
            guard after.volume == volume, after.deviceName == device, after.fields.fileSystem?.lowercased() == "apfs" else {
                throw Failure.changed
            }
            return value
        } onCancel: { cancellation.cancel() }
    }

    private func readContainer(_ selected: SelectedVolume, cancellation: APFSVolumeTool.Cancellation) async throws -> [String: Any] {
        try await readTool(["apfs", "list", "-plist", selected.location.container], cancellation: cancellation)
    }

    private static func resizeIdentity(_ root: [String: Any], selected: SelectedVolume) throws -> ResizeIdentity {
        let space = try decode(root, location: selected.location, device: selected.device, uuid: selected.uuid, volume: selected.volume)
        guard let container = (root["Containers"] as? [[String: Any]])?.first,
              let containerUUID = (container["APFSContainerUUID"] as? String).flatMap(UUID.init(uuidString:)),
              let stores = container["PhysicalStores"] as? [[String: Any]], stores.count == 1, let store = stores.first,
              let storeDevice = store["DeviceIdentifier"] as? String, APFSSnapshotInventoryReader.validDevice(storeDevice),
              storeDevice != selected.device,
              let storeUUID = (store["DiskUUID"] as? String).flatMap(UUID.init(uuidString:)),
              let storeBytes = APFSContainerObservation.unsigned(store["Size"]), storeBytes >= space.containerCapacity
        else { throw Failure.unsupported }
        return .init(containerUUID: containerUUID, containerBytes: space.containerCapacity,
            store: .init(device: storeDevice, uuid: storeUUID, capacity: storeBytes))
    }

    private static func resizeReport(_ values: [String: Any], identity: ResizeIdentity, volume: ManagedVolume) throws -> APFSResizeLimitsReport {
        guard let partition = APFSContainerObservation.unsigned(values["CurrentSize"]),
              let container = APFSContainerObservation.unsigned(values["ContainerCurrentSize"]),
              let minimum = APFSContainerObservation.unsigned(values["MinimumSizeNoGuard"]),
              let maximum = APFSContainerObservation.unsigned(values["MaximumSize"]),
              minimum > 0, minimum <= container, container <= partition, partition <= maximum
        else { throw Failure.unavailable }
        guard partition == identity.store.capacity, container == identity.containerBytes else { throw Failure.changed }
        let preferred = APFSContainerObservation.unsigned(values["MinimumSizePreferred"])
        guard values["MinimumSizePreferred"] == nil || preferred.map({ (minimum...maximum).contains($0) }) == true
        else { throw Failure.unavailable }
        return .init(volume: volume, currentContainerBytes: container, currentPartitionBytes: partition,
            minimumBytes: minimum, recommendedMinimumBytes: preferred, maximumBytes: maximum, capturedAt: Date())
    }

    private func readTool(_ arguments: [String], cancellation: APFSVolumeTool.Cancellation) async throws -> [String: Any] {
        do {
            let data = try await inquire(arguments, cancellation)
            try Task.checkCancellation()
            return try APFSContainerObservation.plist(data)
        } catch {
            try Task.checkCancellation()
            throw Failure.unavailable
        }
    }

    private static func location(from info: [String: Any], device: String, uuid: UUID, mount: URL) throws -> Location {
        guard APFSContainerObservation.boolean(info["APFSSnapshot"]) != true else { throw Failure.unsupported }
        guard info["DeviceIdentifier"] as? String == device, info["FilesystemType"] as? String == "apfs",
              (info["VolumeUUID"] as? String).flatMap(UUID.init(uuidString:)) == uuid,
              let path = info["MountPoint"] as? String, path.hasPrefix("/"),
              URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL == mount.standardizedFileURL,
              let container = info["APFSContainerReference"] as? String, APFSContainerObservation.validContainer(container)
        else { throw Failure.changed }
        let containerUUID = (info["APFSContainerUUID"] as? String).flatMap(UUID.init(uuidString:))
        guard info["APFSContainerUUID"] == nil || containerUUID != nil else { throw Failure.unavailable }
        return .init(container: container, uuid: containerUUID)
    }

    private static func decode(_ root: [String: Any], location: Location, device: String, uuid: UUID,
                               volume: ManagedVolume) throws -> APFSSpaceReport {
        guard let containers = root["Containers"] as? [[String: Any]], containers.count == 1,
              let container = containers.first, let volumes = container["Volumes"] as? [[String: Any]],
              (1...128).contains(volumes.count), let id = (container["APFSContainerUUID"] as? String).flatMap(UUID.init(uuidString:)),
              let capacity = APFSContainerObservation.unsigned(container["CapacityCeiling"]), capacity > 0,
              let free = APFSContainerObservation.unsigned(container["CapacityFree"]), free <= capacity else { throw Failure.unavailable }
        guard container["ContainerReference"] as? String == location.container, location.uuid.map({ $0 == id }) != false
        else { throw Failure.changed }
        var identities = Set<UUID>(), devices = Set<String>()
        var selected: [String: Any]?
        var members: [APFSSpaceReport.Member] = []
        for row in volumes {
            guard let identifier = (row["APFSVolumeUUID"] as? String).flatMap(UUID.init(uuidString:)),
                  let address = row["DeviceIdentifier"] as? String, APFSSnapshotInventoryReader.validDevice(address),
                  identities.insert(identifier).inserted, devices.insert(address).inserted else { throw Failure.unavailable }
            let isSelected = identifier == uuid && address == device
            if isSelected { selected = row }
            let roles = (row["Roles"] as? [String]).flatMap { $0.count <= 16 ? $0 : nil } ?? []
            let bytes = APFSContainerObservation.unsigned(row["CapacityInUse"]).flatMap { $0 <= capacity ? $0 : nil }
            members.append(.init(id: identifier, device: address, name: label(row["Name"], upTo: 255),
                roles: roles.compactMap { label($0, upTo: 64) }, bytesInUse: bytes, isSelectedVolume: isSelected))
        }
        guard let selected else { throw Failure.changed }
        func limit(_ key: String) throws -> UInt64? {
            guard let value = selected[key] else { return nil }
            guard let amount = APFSContainerObservation.unsigned(value), amount <= capacity else { throw Failure.unavailable }
            return amount
        }
        let used = try limit("CapacityInUse"), quota = try limit("CapacityQuota"), reserve = try limit("CapacityReserve")
        if let quota, quota > 0, let reserve, reserve > quota { throw Failure.unavailable }
        return .init(volume: volume, containerCapacity: capacity, sharedFreeBytes: free, volumeCount: volumes.count,
            volumeBytesInUse: used, quota: quota, reserve: reserve, capturedAt: Date(), members: members)
    }

    private static func label(_ raw: Any?, upTo length: Int) -> String? {
        guard let value = (raw as? String)?.trimmingCharacters(in: .whitespaces),
              (1...length).contains(value.utf8.count), !value.unicodeScalars.contains(where: {
                  switch $0.properties.generalCategory {
                  case .control, .format, .lineSeparator, .paragraphSeparator: true
                  default: false
                  }
              }) else { return nil }
        return value
    }
}
