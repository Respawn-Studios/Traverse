import CoreFoundation
import Darwin
import DiskArbitration
import Foundation
import Testing
@testable import LocalStorage

struct VolumeInspectionTests {
    @Test func nativeFieldsKeepVolumeAndOuterDeviceCapacitiesDistinct() {
        let value = VolumeInspection.Fields.read([
            kDADiskDescriptionVolumeKindKey: "apfs", kDADiskDescriptionDeviceModelKey: "  Generated drive  ",
            kDADiskDescriptionMediaSizeKey: NSNumber(value: 1000), kDADiskDescriptionMediaBlockSizeKey: NSNumber(value: 4096),
            kDADiskDescriptionMediaWritableKey: kCFBooleanTrue as Any
        ] as NSDictionary, outer: [kDADiskDescriptionMediaSizeKey: NSNumber(value: 8_000_000_000_000),
            kDADiskDescriptionDeviceProtocolKey: "USB", kDADiskDescriptionMediaRemovableKey: kCFBooleanFalse as Any] as NSDictionary)
        #expect(value.fileSystem == "apfs" && value.model == "Generated drive" && value.transport == "USB")
        #expect(value.mediaBytes == 1000 && value.outerDeviceBytes == 8_000_000_000_000 && value.blockBytes == 4096)
        #expect(value.writable == true && value.removable == false)
    }
    @Test func unknownAndUnexpectedNativeTypesStayUnavailable() {
        let value = VolumeInspection.Fields.read([
            kDADiskDescriptionDeviceModelKey: "bad\nmodel", kDADiskDescriptionDeviceVendorKey: String(repeating: "x", count: 513),
            kDADiskDescriptionMediaSizeKey: NSNumber(value: -1), kDADiskDescriptionMediaBlockSizeKey: NSNumber(value: 1.5),
            kDADiskDescriptionMediaWritableKey: NSNumber(value: 2), kDADiskDescriptionMediaRemovableKey: "true"
        ] as NSDictionary, outer: nil)
        #expect(value == .init())
        let boolSize = VolumeInspection.Fields.read([kDADiskDescriptionMediaSizeKey: kCFBooleanTrue as Any] as NSDictionary, outer: nil)
        #expect(boolSize.mediaBytes == nil)
        let overflow = VolumeInspection.Fields.read([kDADiskDescriptionMediaSizeKey: NSNumber(value: UInt64.max)] as NSDictionary, outer: nil)
        #expect(overflow.mediaBytes == nil)
    }

    @Test func partitionSchemeComesFromReportedWholeMedia() {
        let slice = [kDADiskDescriptionMediaContentKey: "GUID_partition_scheme",
            kDADiskDescriptionMediaWholeKey: kCFBooleanFalse as Any] as NSDictionary
        let outer = [kDADiskDescriptionMediaContentKey: "FDisk_partition_scheme",
            kDADiskDescriptionMediaWholeKey: kCFBooleanTrue as Any] as NSDictionary
        #expect(VolumeInspection.Fields.read(slice, outer: nil).partitionScheme == nil)
        #expect(VolumeInspection.Fields.read(slice, outer: outer).partitionScheme == .masterBootRecord)
        #expect(VolumeInspection.Fields.read(outer, outer: nil).partitionScheme == .masterBootRecord)
        let unknown = [kDADiskDescriptionMediaContentKey: "unrecognized",
            kDADiskDescriptionMediaWholeKey: kCFBooleanTrue as Any] as NSDictionary
        #expect(VolumeInspection.Fields.read(unknown, outer: outer).partitionScheme == nil)
    }

    @Test func nativeMountAndUUIDMustMatchTheDisplayedObservation() {
        let uuid = UUID(), url = URL(fileURLWithPath: "/generated/Volume")
        let nativeUUID = CFUUIDCreateFromString(nil, uuid.uuidString as CFString)!
        let target = ManagedVolume(id: UUID(), name: "Generated", url: url, isInternal: false,
            canMount: false, canUnmount: true, canEject: true, fileSystemID: 42, group: 43, mediaID: 44, volumeUUID: uuid)
        let data = [kDADiskDescriptionVolumePathKey: url, kDADiskDescriptionVolumeUUIDKey: nativeUUID] as NSDictionary
        #expect(VolumeLifecycle.matchesInspectionMount(data, target: target))
        #expect(!VolumeLifecycle.matchesInspectionMount([kDADiskDescriptionVolumePathKey: url] as NSDictionary, target: target))
        #expect(!VolumeLifecycle.matchesInspectionMount([kDADiskDescriptionVolumePathKey: URL(fileURLWithPath: "/generated/Other"),
            kDADiskDescriptionVolumeUUIDKey: nativeUUID] as NSDictionary, target: target))
    }

    @Test func spaceTotalsKeepReportedUseSeparateAndRejectInvalidBlocks() throws {
        let space = try #require(VolumeInspection.Space.observed(blocks: 100, available: 20, blockSize: 1024,
            freeBlocks: 30, reportedUsed: .init(bytes: 9 * 1024)))
        #expect(space.capacity == 100 * 1024)
        #expect(space.used == 9 * 1024 && space.capacityMinusFree == 70 * 1024)
        #expect(space.available == 20 * 1024 && space.freeUnavailableToApps == 10 * 1024)
        #expect(VolumeInspection.Space.observed(blocks: .max, available: 1, blockSize: 4096) == nil)
        #expect(VolumeInspection.Space.observed(blocks: 1, available: 2, blockSize: 4096) == nil)
        #expect(VolumeInspection.Space.observed(blocks: 10, available: 5, blockSize: 4096, freeBlocks: 3)?.free == nil)
    }

    @Test func containingFilesystemIsNotTheSelectedMountRoot() throws {
        let fixture = try LocalStorageTestFixtures.directory()
        var directory = stat(), filesystem = statfs()
        try #require(lstat(fixture.path, &directory) == 0 && statfs(fixture.path, &filesystem) == 0)
        #expect(VolumeInspection.Space.read(at: fixture, matching: directory, filesystem: filesystem) == nil)
        let target = ManagedVolume(id: UUID(), name: "Generated", url: fixture, isInternal: false, canMount: false,
            canUnmount: true, canEject: true, fileSystemID: Int64(directory.st_dev), group: nil, deviceKind: .diskImage)
        let facts = VolumeInspection.mountedFacts(target, deviceName: "disk0")
        #expect(facts.0 == nil && facts.1 == nil)
    }
}
