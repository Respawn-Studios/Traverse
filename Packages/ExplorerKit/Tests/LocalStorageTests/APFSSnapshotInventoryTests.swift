import Foundation
@testable import LocalStorage
import Testing

struct APFSSnapshotInventoryTests {
    private let snapshotID = UUID(uuidString: "ABD7A79B-00FF-419D-B01C-C47BAB88DB2C")!

    @Test func checkedVolumeReadsOnlyItsInventory() async throws {
        let target = volume()
        let snapshot: [String: Any] = ["SnapshotUUID": snapshotID.uuidString, "SnapshotName": "Before update",
            "SnapshotXIDRaw": 42, "Purgeable": true, "LimitingContainerShrink": true]
        let inquiry = Inquiry(info: try info(target), snapshots: try plist(["Snapshots": [snapshot]]))
        let reader = APFSSnapshotInventoryReader(inspector: Inspector(), inquire: inquiry.read)
        let result = try await reader.read(target)
        #expect(result.volume == target)
        #expect(result.entries == [.init(id: snapshotID, name: "Before update", transaction: 42,
            isPurgeable: true, limitsContainerShrink: true)])
        #expect(await inquiry.calls == [
            ["info", "-plist", "disk91s2"], ["apfs", "listSnapshots", "-plist", "disk91s2"], ["info", "-plist", "disk91s2"]])
    }

    @Test func missingOrChangedVolumesCannotPublishAnInventory() async throws {
        let target = volume()
        let empty = try plist(["Snapshots": []])
        let rejected = Inquiry(info: try info(target), snapshots: empty)
        let fat = APFSSnapshotInventoryReader(inspector: Inspector(fileSystem: "msdos"), inquire: rejected.read)
        await #expect(throws: APFSSnapshotInventoryReader.Failure.unsupported) { try await fat.read(target) }
        #expect(await rejected.calls.isEmpty)

        let changed = Inquiry(info: try info(target), snapshots: empty, finalInfo: try info(volume()))
        let reader = APFSSnapshotInventoryReader(inspector: Inspector(), inquire: changed.read)
        await #expect(throws: APFSSnapshotInventoryReader.Failure.changed) { try await reader.read(target) }
        #expect(await changed.calls.count == 3)

        let changedBefore = Inquiry(info: try info(volume()), snapshots: empty)
        let denied = APFSSnapshotInventoryReader(inspector: Inspector(), inquire: changedBefore.read)
        await #expect(throws: APFSSnapshotInventoryReader.Failure.changed) { try await denied.read(target) }
        #expect(await changedBefore.calls == [["info", "-plist", "disk91s2"]])
    }

    @Test func inventoryRequiresAnExplicitBoundedListAndUniqueRows() throws {
        #expect(try APFSSnapshotInventoryReader.decode(plist(["Snapshots": []])).isEmpty)
        #expect(throws: APFSSnapshotInventoryReader.Failure.unavailable) {
            try APFSSnapshotInventoryReader.decode(plist([:]))
        }
        let item = ["SnapshotUUID": snapshotID.uuidString, "SnapshotName": "Bounded"]
        let absent = try APFSSnapshotInventoryReader.decode(plist(["Snapshots": [item]]))
        #expect(absent.first?.isPurgeable == nil && absent.first?.limitsContainerShrink == nil)
        #expect(throws: APFSSnapshotInventoryReader.Failure.unavailable) {
            try APFSSnapshotInventoryReader.decode(plist(["Snapshots": [item, item]]))
        }
        #expect(throws: APFSSnapshotInventoryReader.Failure.tooManySnapshots) {
            try APFSSnapshotInventoryReader.decode(plist(["Snapshots": Array(repeating: item, count: 257)]))
        }
        #expect(APFSSnapshotInventoryReader.validDevice("disk91s2s1"))
        for name in ["disk91", "disk91s2s1s1", "-plist", "/dev/disk91s2", "disk91s2\n"] {
            #expect(!APFSSnapshotInventoryReader.validDevice(name))
        }
    }

    private func volume() -> ManagedVolume {
        .init(id: UUID(), name: "Generated", url: URL(fileURLWithPath: "/generated/volume", isDirectory: true),
            isInternal: false, canMount: false, canUnmount: true, canEject: true, fileSystemID: 42, group: 43,
            mediaID: 44, volumeUUID: UUID())
    }

    private func info(_ target: ManagedVolume) throws -> Data {
        try plist(["DeviceIdentifier": "disk91s2", "FilesystemType": "apfs", "VolumeUUID": try #require(target.volumeUUID).uuidString])
    }

    private func plist(_ values: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
    }

    private struct Inspector: VolumeInspecting {
        var fileSystem = "apfs"

        func inspect(_ target: ManagedVolume) async throws -> VolumeInspection {
            .init(volume: target, deviceName: "disk91s2", fields: .init(fileSystem: fileSystem))
        }
    }

    private actor Inquiry {
        let info: Data
        let snapshots: Data
        let finalInfo: Data?
        private(set) var calls: [[String]] = []

        init(info: Data, snapshots: Data, finalInfo: Data? = nil) {
            self.info = info
            self.snapshots = snapshots
            self.finalInfo = finalInfo
        }

        func read(_ arguments: [String], _ cancellation: APFSVolumeTool.Cancellation) async throws -> Data {
            try Task.checkCancellation()
            calls.append(arguments)
            if arguments.first == "apfs" { return snapshots }
            return calls.count == 1 ? info : (finalInfo ?? info)
        }
    }
}
