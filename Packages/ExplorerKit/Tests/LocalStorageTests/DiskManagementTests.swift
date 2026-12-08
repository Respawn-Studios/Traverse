import Foundation
import LocalStorage
import Testing

@Suite("DiskManagementTests")
struct DiskManagementTests {
    @Test func mutationGuardHardBlocksSystemInternalAndInjectionTargets() {
        let bootTarget = DiskMutationTarget(bsdDevice: "disk0s1", isInternal: true, isDiskImage: false, isSystemOrBoot: true, mountPoint: URL(fileURLWithPath: "/"))
        #expect(throws: DiskMutationRefusal.systemOrBootVolumeBlocked) {
            try DiskMutationGuard.requireDestructiveMutationAllowed(bootTarget)
        }

        let internalTarget = DiskMutationTarget(bsdDevice: "disk3s1", isInternal: true, isDiskImage: false, isSystemOrBoot: false, mountPoint: URL(fileURLWithPath: "/Volumes/Data"))
        #expect(throws: DiskMutationRefusal.internalDiskBlocked) {
            try DiskMutationGuard.requireDestructiveMutationAllowed(internalTarget)
        }

        let injectionTarget = DiskMutationTarget(bsdDevice: "disk9; touch /tmp/pwn", isInternal: false, isDiskImage: true, isSystemOrBoot: false)
        #expect(throws: DiskMutationRefusal.invalidDeviceIdentifier) {
            try DiskMutationGuard.requireDestructiveMutationAllowed(injectionTarget)
        }

        #expect(throws: DiskMutationRefusal.invalidVolumeName) {
            _ = try DiskMutationGuard.validateVolumeName("Bad;Name$(id)")
        }

        let homeTarget = DiskMutationTarget(bsdDevice: "disk9s1", isInternal: false, isDiskImage: false, isSystemOrBoot: false,
                                            mountPoint: FileManager.default.homeDirectoryForCurrentUser)
        #expect(throws: DiskMutationRefusal.protectedPathBlocked) {
            try DiskMutationGuard.requireDestructiveMutationAllowed(homeTarget)
        }
    }

    @Test func quickFormatAndFirstAidOnDisposableDiskImageOnly() async throws {
        let fixtureDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/fixtures/drive-mgr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: fixtureDir, withIntermediateDirectories: true)
        let dmgURL = fixtureDir.appendingPathComponent("fixture.dmg")
        var attachedWholeDisk: String?
        defer {
            if let dev = attachedWholeDisk {
                let detach = Process()
                detach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                detach.arguments = ["detach", dev, "-force"]
                try? detach.run()
                detach.waitUntilExit()
            }
            try? FileManager.default.removeItem(at: fixtureDir)
        }

        // Create a disposable 64 MiB GPT APFS disk image strictly inside .build/fixtures/
        let create = Process()
        create.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        create.arguments = ["create", "-size", "64m", "-fs", "APFS", "-volname", "TraverseTestVol", "-layout", "GPTSPUD", dmgURL.path]
        try create.run()
        create.waitUntilExit()
        #expect(create.terminationStatus == 0)

        let attach = Process()
        attach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        attach.arguments = ["attach", "-plist", "-nobrowse", dmgURL.path]
        let pipe = Pipe()
        attach.standardOutput = pipe
        try attach.run()
        let plistData = pipe.fileHandleForReading.readDataToEndOfFile()
        attach.waitUntilExit()
        #expect(attach.terminationStatus == 0)

        let parsed = try #require(PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any])
        let entities = try #require(parsed["system-entities"] as? [[String: Any]])
        let whole = try #require(entities.first(where: { ($0["dev-entry"] as? String)?.hasPrefix("/dev/disk") == true })?["dev-entry"] as? String)
        let wholeBSD = whole.replacingOccurrences(of: "/dev/", with: "")
        attachedWholeDisk = wholeBSD

        // Find mounted volume BSD identifier (e.g., diskNs1 or APFS synthesized volume)
        let mounted = try #require(entities.first(where: { $0["mount-point"] != nil }))
        let volBSD = try #require(mounted["dev-entry"] as? String).replacingOccurrences(of: "/dev/", with: "")

        let target = DiskMutationTarget(
            bsdDevice: volBSD,
            isInternal: false,
            isDiskImage: true,
            isSystemOrBoot: false,
            mountPoint: (mounted["mount-point"] as? String).map { URL(fileURLWithPath: $0) }
        )

        // 1. Run native First Aid Verify on the disposable disk image volume
        let verify = try await VolumeFirstAid.run(bsdDevice: volBSD, mode: .verifyVolume)
        #expect(verify.succeeded)

        // 2. Quick Format disposable APFS volume in-place
        let apfsVol = try await VolumeFormatOperations.quickFormatVolume(target: target, format: .apfs, newName: "TraverseReformatted")
        #expect(apfsVol.succeeded, "\(apfsVol.log)")

        // 3. Quick Format whole disposable disk image to ExFAT (GPT), then back to APFS (GPT)
        let wholeTarget = DiskMutationTarget(bsdDevice: wholeBSD, isInternal: false, isDiskImage: true, isSystemOrBoot: false)
        let exfat = try await VolumeFormatOperations.quickFormatWholeDisk(
            target: wholeTarget, format: .exFAT, scheme: .gpt, newName: "TRAV_EXFAT"
        )
        #expect(exfat.succeeded, "\(exfat.log)")

        let backToAPFS = try await VolumeFormatOperations.quickFormatWholeDisk(
            target: wholeTarget, format: .apfs, scheme: .gpt, newName: "TraverseAPFS"
        )
        #expect(backToAPFS.succeeded, "\(backToAPFS.log)")
    }
}
