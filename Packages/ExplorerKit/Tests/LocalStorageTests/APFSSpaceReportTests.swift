import Foundation
@testable import LocalStorage
import Testing

struct APFSSpaceReportTests {
    private let container = UUID()
    private let store = UUID()
    private let volume = ManagedVolume(id: UUID(), name: "Generated APFS", url: URL(fileURLWithPath: "/generated/space", isDirectory: true),
        isInternal: false, canMount: false, canUnmount: true, canEject: true, fileSystemID: 42, group: 43, mediaID: 44, volumeUUID: UUID())

    @Test(arguments: [false, true])
    func checksSharedCapacityAndSelectedVolumeLimits(includesLimits: Bool) async throws {
        let wire = Inquiry(info: try info(), report: try report(includesLimits: includesLimits))
        let actual = try await APFSSpaceReportReader(inspector: Inspector(), inquire: wire.read).read(volume)
        #expect(actual.volume == volume && actual.volumeCount == 2 && actual.containerCapacity == 1_000 && actual.sharedFreeBytes == 470)
        #expect(actual.volumeBytesInUse == 320 && actual.reserve == (includesLimits ? 96 : nil))
        #expect(actual.quota == (includesLimits ? 0 : nil))
        #expect(actual.members.map(\.device) == ["disk91s2", "disk91s3"])
        #expect(actual.members.first?.name == "Generated Data" && actual.members.first?.roles == ["Data"])
        #expect(actual.members.first?.bytesInUse == 320 && actual.members.first?.isSelectedVolume == true)
        #expect(actual.members.last?.name == nil && actual.members.last?.roles == []
            && actual.members.last?.bytesInUse == nil && actual.members.last?.isSelectedVolume == false)
        #expect(await wire.calls == [
            ["info", "-plist", "disk91s2"], ["apfs", "list", "-plist", "disk91"], ["info", "-plist", "disk91s2"]])
    }

    @Test
    func rejectsUnboundOrMalformedSpaceReceipts() async throws {
        let initial = try info(), exact = try report(includesLimits: true)
        let changed = Inquiry(info: initial, report: exact, finalInfo: try info(containerName: "disk92"))
        await #expect(throws: APFSSpaceReportReader.Failure.changed) {
            try await APFSSpaceReportReader(inspector: Inspector(), inquire: changed.read).read(volume)
        }
        #expect(await changed.calls.count == 3)
        let different = Inquiry(info: initial, report: try report(includesLimits: true, device: "disk91s5"))
        await #expect(throws: APFSSpaceReportReader.Failure.changed) {
            try await APFSSpaceReportReader(inspector: Inspector(), inquire: different.read).read(volume)
        }
        let invalid = Inquiry(info: initial, report: try report(includesLimits: true, malformed: true))
        await #expect(throws: APFSSpaceReportReader.Failure.unavailable) {
            try await APFSSpaceReportReader(inspector: Inspector(), inquire: invalid.read).read(volume)
        }
        let snapshot = Inquiry(info: try info(snapshot: true), report: exact)
        await #expect(throws: APFSSpaceReportReader.Failure.unsupported) {
            try await APFSSpaceReportReader(inspector: Inspector(), inquire: snapshot.read).read(volume)
        }
        #expect(await snapshot.calls == [["info", "-plist", "disk91s2"]])
    }

    @Test
    func readsOnlyCheckedSingleStoreResizeLimits() async throws {
        let initial = try info()
        let exact = try report(includesLimits: true, store: store)
        let limits = try resizeLimits()
        let wire = Inquiry(info: initial, report: exact, limits: limits)
        let actual = try await APFSSpaceReportReader(inspector: Inspector(), inquire: wire.read).readResizeLimits(volume)
        #expect(actual.volume == volume && actual.currentContainerBytes == 1_000 && actual.currentPartitionBytes == 1_025)
        #expect(actual.minimumBytes == 700 && actual.recommendedMinimumBytes == 900 && actual.maximumBytes == 1_200)
        let limitInquiry = ["apfs", "resizeContainer", "disk91", "limits", "-plist"]
        #expect(await wire.calls == [["info", "-plist", "disk91s2"], ["apfs", "list", "-plist", "disk91"],
            limitInquiry, ["apfs", "list", "-plist", "disk91"], ["info", "-plist", "disk91s2"]])

        let detached = Inquiry(info: initial, report: exact, limits: limits,
            finalReport: try report(includesLimits: true, store: UUID()))
        await #expect(throws: APFSSpaceReportReader.Failure.changed) {
            try await APFSSpaceReportReader(inspector: Inspector(), inquire: detached.read).readResizeLimits(volume)
        }
        let unbound = Inquiry(info: initial, report: try report(includesLimits: false), limits: limits)
        await #expect(throws: APFSSpaceReportReader.Failure.unsupported) {
            try await APFSSpaceReportReader(inspector: Inspector(), inquire: unbound.read).readResizeLimits(volume)
        }
        let unboundCalls = await unbound.calls
        #expect(unboundCalls.count == 2 && !unboundCalls.contains(limitInquiry))

        let invalid = Inquiry(info: initial, report: exact, limits: try resizeLimits(minimum: true))
        await #expect(throws: APFSSpaceReportReader.Failure.unavailable) {
            try await APFSSpaceReportReader(inspector: Inspector(), inquire: invalid.read).readResizeLimits(volume)
        }
        let mismatch = Inquiry(info: initial, report: exact, limits: try resizeLimits(current: 999))
        await #expect(throws: APFSSpaceReportReader.Failure.changed) {
            try await APFSSpaceReportReader(inspector: Inspector(), inquire: mismatch.read).readResizeLimits(volume)
        }
        // These malformed shapes are rejected before any diskutil child exists.
        for arguments in [["apfs", "resizeContainer", "disk91", "1g", "-plist"],
                          ["apfs", "resizeContainer", "disk91s2", "limits", "-plist"],
                          limitInquiry + ["APFS", "Introduced", "1g"]] {
            await #expect(throws: APFSVolumeCreationFailure.unsupported) { try await APFSVolumeTool().inquire(arguments) }
        }
    }

    private func info(containerName: String = "disk91", snapshot: Bool = false) throws -> Data {
        try plist(["DeviceIdentifier": "disk91s2", "FilesystemType": "apfs", "VolumeUUID": try #require(volume.volumeUUID).uuidString,
            "MountPoint": "/generated/space", "APFSContainerReference": containerName, "APFSContainerUUID": container.uuidString,
            "APFSSnapshot": snapshot])
    }

    private func report(includesLimits: Bool, device: String = "disk91s2", malformed: Bool = false, store: UUID? = nil) throws -> Data {
        var row: [String: Any] = ["DeviceIdentifier": device, "APFSVolumeUUID": try #require(volume.volumeUUID).uuidString,
            "CapacityInUse": 320, "Name": "Generated Data", "Roles": ["Data"]]
        if includesLimits {
            row["CapacityReserve"] = malformed ? NSNumber(value: true) : NSNumber(value: 96)
            row["CapacityQuota"] = 0
        }
        let sibling: [String: Any] = ["DeviceIdentifier": "disk91s3", "APFSVolumeUUID": UUID().uuidString,
            "Name": "Bad\u{202E}name", "Roles": ["\u{202E}bad"], "CapacityInUse": 1001]
        var projection: [String: Any] = ["ContainerReference": "disk91", "APFSContainerUUID": container.uuidString,
            "CapacityCeiling": 1_000, "CapacityFree": 470, "Volumes": [row, sibling]]
        if let store { projection["PhysicalStores"] = [["DeviceIdentifier": "disk90s2", "DiskUUID": store.uuidString, "Size": 1_025]] }
        return try plist(["Containers": [projection]])
    }

    private func resizeLimits(current: Int = 1_000, minimum: Any = 700) throws -> Data {
        try plist(["CurrentSize": 1_025, "ContainerCurrentSize": current, "MinimumSizeNoGuard": minimum,
            "MinimumSizePreferred": 900, "MaximumSize": 1_200])
    }

    private func plist(_ values: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
    }

    private struct Inspector: VolumeInspecting {
        func inspect(_ target: ManagedVolume) async throws -> VolumeInspection {
            .init(volume: target, deviceName: "disk91s2", fields: .init(fileSystem: "apfs"))
        }
    }

    private actor Inquiry {
        let info: Data
        let report: Data
        let finalInfo: Data?
        let limits: Data?
        let finalReport: Data?
        private(set) var calls: [[String]] = []

        init(info: Data, report: Data, finalInfo: Data? = nil, limits: Data? = nil, finalReport: Data? = nil) {
            self.info = info
            self.report = report
            self.finalInfo = finalInfo
            self.limits = limits
            self.finalReport = finalReport
        }

        func read(_ arguments: [String], _ cancellation: APFSVolumeTool.Cancellation) async throws -> Data {
            calls.append(arguments)
            guard !cancellation.isCancelled else { throw CancellationError() }
            if arguments == ["info", "-plist", "disk91s2"] { return calls.count == 1 ? info : finalInfo ?? info }
            if arguments == ["apfs", "resizeContainer", "disk91", "limits", "-plist"], let limits { return limits }
            guard arguments == ["apfs", "list", "-plist", "disk91"] else { throw APFSSpaceReportReader.Failure.unavailable }
            return calls.count > 3 ? finalReport ?? report : report
        }
    }
}
