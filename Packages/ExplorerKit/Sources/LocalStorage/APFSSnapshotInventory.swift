import Foundation

public struct APFSSnapshotInventory: Sendable {
    public struct Entry: Identifiable, Equatable, Sendable {
        public let id: UUID
        public let name: String
        public let transaction: UInt64?
        public let isPurgeable: Bool?
        public let limitsContainerShrink: Bool?

        public init(id: UUID, name: String, transaction: UInt64?, isPurgeable: Bool?, limitsContainerShrink: Bool?) {
            self.id = id
            self.name = name
            self.transaction = transaction
            self.isPurgeable = isPurgeable
            self.limitsContainerShrink = limitsContainerShrink
        }
    }

    public let volume: ManagedVolume
    public let entries: [Entry]
    public let capturedAt: Date

    public init(volume: ManagedVolume, entries: [Entry], capturedAt: Date) {
        self.volume = volume
        self.entries = entries
        self.capturedAt = capturedAt
    }
}

/// The inventory invokes only Apple's read-only tools for one checked mounted
/// volume. It never opens a snapshot or returns authority for a disk action.
public struct APFSSnapshotInventoryReader: Sendable {
    public enum Failure: Error, Sendable, Equatable {
        case unsupported, changed, unavailable, tooManySnapshots

        public var userMessage: String {
            switch self {
            case .unsupported: "Choose a mounted APFS volume to check its snapshots."
            case .changed: "The selected volume changed. Open Drive Details again."
            case .unavailable: "macOS did not return a readable snapshot inventory."
            case .tooManySnapshots: "This volume has too many snapshots to show here. Open Disk Utility to view the list."
            }
        }
    }

    private let inspector: any VolumeInspecting
    typealias Inquiry = @Sendable ([String], APFSVolumeTool.Cancellation) async throws -> Data
    private let inquire: Inquiry

    public init(inspector: any VolumeInspecting = VolumeLifecycle.shared) {
        let tool = APFSVolumeTool()
        self.init(inspector: inspector, inquire: { arguments, cancellation in
            try await tool.inquire(arguments, cancellation: cancellation)
        })
    }

    init(inspector: any VolumeInspecting, inquire: @escaping Inquiry) {
        self.inspector = inspector
        self.inquire = inquire
    }

    public func read(_ volume: ManagedVolume) async throws -> APFSSnapshotInventory {
        guard volume.url != nil, volume.mediaID != nil, volume.fileSystemID != nil, let uuid = volume.volumeUUID else {
            throw Failure.unsupported
        }
        let cancellation = APFSVolumeTool.Cancellation()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let before = try await inspector.inspect(volume)
            guard before.volume == volume else { throw Failure.changed }
            guard before.fields.fileSystem?.lowercased() == "apfs",
                  Self.validDevice(before.deviceName) else { throw Failure.unsupported }
            let device = before.deviceName
            try await validateInfo(for: device, volume: uuid, cancellation: cancellation)
            try Task.checkCancellation()
            let data = try await readTool(["apfs", "listSnapshots", "-plist", device], cancellation: cancellation)
            let entries = try Self.decode(data)
            try await validateInfo(for: device, volume: uuid, cancellation: cancellation)
            try Task.checkCancellation()
            let after = try await inspector.inspect(volume)
            try Task.checkCancellation()
            guard after.volume == volume, after.deviceName == device, after.fields.fileSystem?.lowercased() == "apfs" else {
                throw Failure.changed
            }
            return .init(volume: volume, entries: entries, capturedAt: Date())
        } onCancel: { cancellation.cancel() }
    }

    private func validateInfo(for device: String, volume: UUID, cancellation: APFSVolumeTool.Cancellation) async throws {
        let data = try await readTool(["info", "-plist", device], cancellation: cancellation)
        let info = try Self.plist(data)
        guard info["DeviceIdentifier"] as? String == device, info["FilesystemType"] as? String == "apfs",
              (info["VolumeUUID"] as? String).flatMap(UUID.init(uuidString:)) == volume else { throw Failure.changed }
    }

    private func readTool(_ arguments: [String], cancellation: APFSVolumeTool.Cancellation) async throws -> Data {
        do { return try await inquire(arguments, cancellation) }
        catch {
            try Task.checkCancellation()
            throw Failure.unavailable
        }
    }

    static func validDevice(_ value: String) -> Bool {
        APFSContainerObservation.validDevice(value) && !APFSContainerObservation.validContainer(value)
    }

    private static func plist(_ data: Data) throws -> [String: Any] {
        do { return try APFSContainerObservation.plist(data) }
        catch { throw Failure.unavailable }
    }

    static func decode(_ data: Data) throws -> [APFSSnapshotInventory.Entry] {
        let root = try plist(data)
        guard let items = root["Snapshots"] as? [[String: Any]] else { throw Failure.unavailable }
        guard items.count <= 256 else { throw Failure.tooManySnapshots }
        var identities = Set<UUID>()
        return try items.map { item in
            guard let id = (item["SnapshotUUID"] as? String).flatMap(UUID.init(uuidString:)), identities.insert(id).inserted,
                  let name = item["SnapshotName"] as? String, !name.isEmpty, name.utf8.count <= 1_024,
                  !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw Failure.unavailable
            }
            let transaction = APFSContainerObservation.unsigned(item["SnapshotXIDRaw"])
            return .init(id: id, name: name, transaction: transaction,
                isPurgeable: APFSContainerObservation.boolean(item["Purgeable"]),
                limitsContainerShrink: APFSContainerObservation.boolean(item["LimitingContainerShrink"]))
        }
    }
}
