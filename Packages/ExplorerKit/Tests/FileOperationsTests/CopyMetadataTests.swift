import Darwin
import Foundation
import CoreServices
@testable import FileOperations
import Testing

private struct MetadataFixture {
    let root: URL
    let source: URL
    let destination: URL
    let journal: URL
    init(parent: URL? = nil) throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let base = parent ?? package.appendingPathComponent(".build/test-fixtures")
        if parent == nil {
            guard base.resolvingSymlinksInPath().path == base.path else { throw FileOperationFailure.invalidRequest }
            try FileManager().createDirectory(at: base, withIntermediateDirectories: true)
        } else {
            // Explicit /private/tmp spelling is validated by descriptor traversal;
            // Foundation may otherwise rewrite it to the /tmp symlink.
            try DirectoryAnchor(base, resolve: false).validate()
        }
        root = base.appendingPathComponent("copy-metadata-" + UUID().uuidString)
        try FileManager().createDirectory(at: root, withIntermediateDirectories: false)
        source = root.appendingPathComponent("source")
        destination = root.appendingPathComponent("destination")
        journal = root.appendingPathComponent("journal")
        try Data("generated metadata fixture".utf8).write(to: source, options: .withoutOverwriting)
        try FileManager().createDirectory(at: destination, withIntermediateDirectories: false)
    }
    func remove() { try? FileManager().removeItem(at: root) }
    func service(_ hooks: CopyFaultHooks = CopyFaultHooks()) -> RecoverableFileOperations {
        RecoverableFileOperations(journalDirectory: journal, hooks: RecoveryHooks(copyFaults: hooks))
    }
}
private func setMetadataAttribute(_ fd: Int32, _ name: String, _ data: Data) throws {
    guard data.withUnsafeBytes({ fsetxattr(fd, name, $0.baseAddress, data.count, 0, 0) }) == 0 else { throw posixFailure() }
}
private func setMetadataAttribute(_ fd: Int32, _ name: String, _ value: String) throws {
    try setMetadataAttribute(fd, name, Data(value.utf8))
}
private func setMetadataAttribute(_ url: URL, _ name: String, _ value: String) throws {
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw posixFailure() }; defer { close(fd) }
    try setMetadataAttribute(fd, name, value)
}
private let fixtureQuarantine = "0083;67000000;MacExplorerGeneratedFixture;00000000-0000-0000-0000-000000000001"

@Test func checkedSmallAttributeReadsPreserveTheVerifiedTreeDigest() throws {
    let fixture = try MetadataFixture()
    defer { fixture.remove() }
    let parent = try DirectoryAnchor(fixture.root)
    let file = openat(parent.fd, fixture.source.lastPathComponent, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
    guard file >= 0 else { throw posixFailure() }
    defer { close(file) }
    for size in [0, 15, 255, 256, 257, 2048] {
        try setMetadataAttribute(file, "org.traverse.generated-size-\(size)", Data(repeating: UInt8(truncatingIfNeeded: size), count: size))
    }
    try setMetadataAttribute(file, "com.apple.ResourceFork", Data(repeating: 0x76, count: 1024))
    try setMetadataAttribute(file, CopySecurity.quarantineName, fixtureQuarantine)
    let expected = try verifiedTree(parent: parent.fd, name: fixture.source.lastPathComponent, cancellation: .init())
    let checked = try verifiedTree(parent: parent.fd, name: fixture.source.lastPathComponent, cancellation: .init(),
        matchingRootObject: expected.identity, prefersSmallAttributeReads: true)
    #expect(checked == expected)
}

private func markGeneratedPublicQuarantine(_ source: URL) throws {
    var values = URLResourceValues()
    values.quarantineProperties = [kLSQuarantineAgentNameKey as String: "Traverse Generated FAT Review",
        kLSQuarantineTimeStampKey as String: Date(timeIntervalSince1970: 1_700_000_000)]
    var marked = source
    try marked.setResourceValues(values)
    guard try marked.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false else {
        throw FileOperationFailure.copyMetadataMismatch
    }
}

private enum Fat32MountProof {
    static func device(_ value: String, whole: Bool) -> Bool {
        let pattern = whole ? #"^/dev/disk[0-9]+$"# : #"^/dev/disk[0-9]+(s[0-9]+)?$"#
        return value.range(of: pattern, options: .regularExpression) != nil
    }

    static func imageGraph(_ data: Data, imagePath: String, mountPath: String,
                           imageDevice: String, volumeDevice: String, owner: UInt32) -> Bool {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let images = (plist as? [String: Any])?["images"] as? [[String: Any]] else { return false }
        let matches = images.filter { $0["image-path"] as? String == imagePath }
        guard matches.count == 1, matches[0]["owner-uid"] as? Int == Int(owner),
              let entities = matches[0]["system-entities"] as? [[String: Any]],
              let first = entities.first?["dev-entry"] as? String, first == imageDevice,
              device(imageDevice, whole: true), device(volumeDevice, whole: false),
              volumeDevice == imageDevice || volumeDevice.hasPrefix(imageDevice + "s") else { return false }
        let mounted = entities.filter { $0["mount-point"] != nil }
        return mounted.count == 1 && mounted[0]["mount-point"] as? String == mountPath
            && mounted[0]["dev-entry"] as? String == volumeDevice
    }

    static func bootSector(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 512 else { return false }
        func word(_ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
        func doubleWord(_ at: Int) -> Int { word(at) | word(at + 2) << 16 }
        let sectorsPerCluster = Int(bytes[13]), reserved = word(14), fatCount = Int(bytes[16])
        let fatSectors = doubleWord(36)
        let dataSectors = 262_144 - reserved - fatCount * fatSectors
        let clusters = sectorsPerCluster == 0 ? 0 : dataSectors / sectorsPerCluster
        return bytes[510] == 0x55 && bytes[511] == 0xAA
            && Array(bytes[82..<90]) == Array("FAT32   ".utf8)
            && word(11) == 512 && sectorsPerCluster > 0 && sectorsPerCluster <= 128
            && sectorsPerCluster & (sectorsPerCluster - 1) == 0
            && reserved > 0 && (fatCount == 1 || fatCount == 2) && fatSectors > 0
            && word(17) == 0 && word(19) == 0 && word(22) == 0
            && doubleWord(32) == 262_144 && doubleWord(44) >= 2
            && (65_525...0x0FFFFFF5).contains(clusters)
    }

    static func currentImageInfo() throws -> Data {
        let child = Process(), output = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        child.arguments = ["info", "-plist"]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        try child.run()
        try? output.fileHandleForWriting.close()
        defer {
            if child.isRunning { child.terminate() }
            try? output.fileHandleForReading.close()
        }
        var data = Data(), eof = false
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        while !eof {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw FileOperationFailure.unavailable }
            var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor,
                                    events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&descriptor, 1, 100)
            if ready < 0 { if errno == EINTR { continue }; throw posixFailure() }
            if ready == 0 { continue }
            guard descriptor.revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL) != 0 else { continue }
            var buffer = [UInt8](repeating: 0, count: 16_384)
            let count = Darwin.read(descriptor.fd, &buffer, buffer.count)
            if count < 0 { if errno == EINTR || errno == EAGAIN { continue }; throw posixFailure() }
            if count == 0 { eof = true }
            else {
                guard data.count + count <= 2 * 1024 * 1024 else { throw FileOperationFailure.unavailable }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        while child.isRunning {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw FileOperationFailure.unavailable }
            usleep(10_000)
        }
        child.waitUntilExit()
        guard child.terminationReason == .exit, child.terminationStatus == 0 else {
            throw FileOperationFailure.unavailable
        }
        return data
    }
}

/// This opt-in fixture admits only a fresh image whose exact host-side identity
/// was recorded by the separately reviewed image controller. The test also
/// independently checks the live hdiutil graph and FAT32 boot sector. It never
/// mounts or detaches a volume.
private struct Fat32CopyFixture {
    // Rez produced this resource map with one generated TEXT resource.
    static func setRichAttributes(on descriptor: Int32, attribute: String = "generated attribute") throws {
        let encoded = """
        AAABAAAAARYAAAAWAAAAMgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABJHZW5l
        cmF0ZWQgUmVzb3VyY2UAAAEAAAABFgAAABYAAAAyAAAAAAoAAAAAHAAyAABURVhUAAAACgCA//8AAAAAAQAAAA==
        """
        guard let fork = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters), fork.count == 328 else {
            throw FileOperationFailure.invalidRequest
        }
        try setMetadataAttribute(descriptor, "com.macexplorer.generated-test", attribute)
        try setMetadataAttribute(descriptor, "com.apple.ResourceFork", fork)
    }

    private struct Marker: Decodable {
        let version: Int
        let jobID: String
        let imageBytes: Int64
        let imageDev: Int64
        let imageIno: UInt64
        let rootDev: Int64
        let rootIno: UInt64
        let mountDev: Int64
        let mountIno: UInt64
        let mountPath: String
        let imageDevice: String
        let volumeDevice: String
        let filesystem: String
        let format: String
    }
    private let root: DirectoryAnchor
    private let mount: DirectoryAnchor
    private let marker: Marker
    private let markerData: Data
    private static let markerName = ".fat32-copy-owner-v2.json"
    private static let imageBytes: Int64 = 128 * 1024 * 1024
    var diagnosticJobID: String { marker.jobID }

    init() throws {
        guard let raw = ProcessInfo.processInfo.environment["MAC_EXPLORER_FAT32_COPY_TEST_ROOT"] else {
            throw FileOperationFailure.invalidRequest
        }
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let repository = package.deletingLastPathComponent().deletingLastPathComponent()
        let base = repository.appendingPathComponent(".build/integrity-volumes", isDirectory: true)
        let requested = URL(fileURLWithPath: raw, isDirectory: true)
        guard raw == requested.path, requested.deletingLastPathComponent().path == base.path,
              let id = UUID(uuidString: requested.lastPathComponent), id.uuidString == requested.lastPathComponent else {
            throw FileOperationFailure.invalidRequest
        }
        let anchoredRoot = try DirectoryAnchor(requested, resolve: false)
        var rootStat = stat(), markerStat = stat()
        guard fstat(anchoredRoot.fd, &rootStat) == 0, rootStat.st_uid == geteuid(), rootStat.st_mode & 0o077 == 0,
              fstatat(anchoredRoot.fd, Self.markerName, &markerStat, AT_SYMLINK_NOFOLLOW) == 0,
              markerStat.st_mode & S_IFMT == S_IFREG, markerStat.st_uid == geteuid(),
              markerStat.st_nlink == 1, (1...2048).contains(markerStat.st_size) else {
            throw FileOperationFailure.invalidRequest
        }
        let data = try OperationJournal.read(name: Self.markerName, anchor: anchoredRoot)
        guard let shape = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(shape.keys) == Set(["version", "jobID", "imageBytes", "imageDev", "imageIno",
                                      "rootDev", "rootIno", "mountDev", "mountIno", "mountPath",
                                      "imageDevice", "volumeDevice", "filesystem", "format"]) else {
            throw FileOperationFailure.invalidRequest
        }
        let decoded = try JSONDecoder().decode(Marker.self, from: data)
        let mountURL = URL(fileURLWithPath: decoded.mountPath, isDirectory: true)
        guard decoded.version == 2, decoded.jobID == id.uuidString, decoded.imageBytes == Self.imageBytes,
              decoded.rootDev == Int64(anchoredRoot.identity.device), decoded.rootIno == anchoredRoot.identity.inode,
              decoded.filesystem == "msdos", decoded.format == "FAT32",
              decoded.mountPath == mountURL.path,
              mountURL.deletingLastPathComponent().path == "/Volumes",
              Fat32MountProof.device(decoded.imageDevice, whole: true),
              Fat32MountProof.device(decoded.volumeDevice, whole: false) else {
            throw FileOperationFailure.invalidRequest
        }
        let anchoredMount = try DirectoryAnchor(mountURL, resolve: false)
        root = anchoredRoot; mount = anchoredMount; marker = decoded; markerData = data
        try validate()
    }

    func validate() throws {
        try root.validate(); try mount.validate()
        guard try OperationJournal.read(name: Self.markerName, anchor: root) == markerData,
              Int64(mount.identity.device) == marker.mountDev, mount.identity.inode == marker.mountIno,
              mount.identity.device != root.identity.device else { throw FileOperationFailure.destinationChanged }
        var image = stat(), openedImage = stat(), filesystem = statfs()
        guard fstatat(root.fd, "fixture.dmg", &image, AT_SYMLINK_NOFOLLOW) == 0,
              image.st_mode & S_IFMT == S_IFREG, image.st_uid == geteuid(), image.st_nlink == 1,
              image.st_size == Self.imageBytes, Int64(image.st_dev) == marker.imageDev,
              image.st_ino == marker.imageIno, fstatfs(mount.fd, &filesystem) == 0 else {
            throw FileOperationFailure.destinationChanged
        }
        let imageFD = openat(root.fd, "fixture.dmg", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard imageFD >= 0 else { throw FileOperationFailure.destinationChanged }
        defer { close(imageFD) }
        var boot = [UInt8](repeating: 0, count: 512)
        guard fstat(imageFD, &openedImage) == 0,
              openedImage.st_dev == image.st_dev, openedImage.st_ino == image.st_ino,
              pread(imageFD, &boot, boot.count, 0) == boot.count,
              Fat32MountProof.bootSector(boot) else { throw FileOperationFailure.destinationChanged }
        let kind = withUnsafePointer(to: &filesystem.f_fstypename) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MFSNAMELEN)) { String(cString: $0) }
        }
        let mountedFrom = withUnsafePointer(to: &filesystem.f_mntfromname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        let mountedAt = withUnsafePointer(to: &filesystem.f_mntonname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        guard kind == "msdos", filesystem.f_flags & UInt32(MNT_LOCAL) != 0,
              filesystem.f_flags & UInt32(MNT_RDONLY) == 0,
              mountedAt == marker.mountPath, mountedFrom == marker.volumeDevice,
              Fat32MountProof.imageGraph(try Fat32MountProof.currentImageInfo(),
                                         imagePath: root.url.appendingPathComponent("fixture.dmg").path,
                                         mountPath: marker.mountPath,
                                         imageDevice: marker.imageDevice,
                                         volumeDevice: marker.volumeDevice, owner: geteuid()) else {
            throw FileOperationFailure.destinationChanged
        }
    }

    func createCase(_ label: String, rich: Bool) throws -> (source: URL, destination: URL, journal: URL) {
        try validate()
        guard ["plain", "rich", "marked"].contains(label), rich == (label == "rich") else {
            throw FileOperationFailure.invalidRequest
        }
        let name = label + "-" + UUID().uuidString
        let sourceDirectory = root.url.appendingPathComponent(name, isDirectory: true)
        let destinationDirectory = mount.url.appendingPathComponent(name, isDirectory: true)
        try FileManager().createDirectory(at: sourceDirectory, withIntermediateDirectories: false)
        try FileManager().createDirectory(at: destinationDirectory, withIntermediateDirectories: false)
        let source = sourceDirectory.appendingPathComponent("generated.bin")
        try Data("Traverse generated FAT32 copy fixture\n".utf8).write(to: source, options: .withoutOverwriting)
        if label == "marked" {
            try markGeneratedPublicQuarantine(source)
        }
        let fd = open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixFailure() }
        defer { close(fd) }
        if rich { try Self.setRichAttributes(on: fd) }
        var times = [timespec(tv_sec: 1_700_000_001, tv_nsec: 123_456_789),
                     timespec(tv_sec: 1_700_000_001, tv_nsec: 123_456_789)]
        guard futimens(fd, &times) == 0 else { throw posixFailure() }
        let observed = try EntrySnapshot(fd: fd)
        guard observed.modifiedSeconds == 1_700_000_001, observed.modifiedNanos == 123_456_789 else {
            throw FileOperationFailure.unsupported
        }
        try validate()
        return (source, destinationDirectory, root.url.appendingPathComponent("journal-" + name))
    }

    func createIdentityControlDirectory() throws -> (DirectoryAnchor, usesFSKit: Bool) {
        try validate()
        var info = statfs()
        guard fstatfs(mount.fd, &info) == 0 else { throw posixFailure() }
        let name = "identity-controls-" + UUID().uuidString
        guard mkdirat(mount.fd, name, 0o700) == 0 else { throw posixFailure() }
        let directory = try DirectoryAnchor(mount.url.appendingPathComponent(name), resolve: false)
        guard directory.identity.device == mount.identity.device else { throw FileOperationFailure.destinationChanged }
        return (directory, info.f_flags_ext & UInt32(MNT_EXT_FSKIT) != 0)
    }
}

private struct Fat32RawFile: Equatable {
    let identity: EntrySnapshot
    let flags: UInt32
    let bytes: Data

    static func read(in parent: DirectoryAnchor, name: String) throws -> Self? {
        var info = stat()
        guard fstatat(parent.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw posixFailure()
        }
        let observed = EntrySnapshot(info)
        guard observed.type == S_IFREG, (0...65_536).contains(observed.size) else {
            throw FileOperationFailure.destinationChanged
        }
        let fd = openat(parent.fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw posixFailure() }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_flags == info.st_flags,
              EntrySnapshot(opened) == observed else { throw FileOperationFailure.destinationChanged }
        // A native AppleDouble companion is read as opaque data, without
        // asking VFS for attributes of the companion itself.
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while bytes.count < observed.size {
            let count = Darwin.read(fd, &buffer, min(buffer.count, Int(observed.size) - bytes.count))
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw FileOperationFailure.ioFailure }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        var after = stat(), named = stat()
        guard fstat(fd, &after) == 0, fstatat(parent.fd, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              after.st_flags == info.st_flags, named.st_flags == info.st_flags,
              EntrySnapshot(after) == observed, EntrySnapshot(named) == observed else {
            throw FileOperationFailure.destinationChanged
        }
        return Self(identity: observed, flags: info.st_flags, bytes: bytes)
    }

    func matchesAfterRename(_ other: Self) -> Bool {
        identity.sameObject(as: other.identity) && identity.mode == other.identity.mode
            && identity.modifiedSeconds == other.identity.modifiedSeconds
            && identity.modifiedNanos == other.identity.modifiedNanos
            && flags == other.flags && bytes == other.bytes
    }

    static func stillNamed(_ expected: Self?, in parent: DirectoryAnchor, name: String) throws -> Bool {
        var info = stat()
        guard fstatat(parent.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return expected == nil }
            throw posixFailure()
        }
        return expected?.identity == EntrySnapshot(info) && expected?.flags == info.st_flags
    }
}

private final class Fat32CopyErrorObservation {
    private var error: (family: String, code: Int32)?

    func copy(source: Int32, destination: Int32) throws -> (result: Int32, code: Int32) {
        guard let state = copyfile_state_alloc() else { throw FileOperationFailure.ioFailure }
        defer { copyfile_state_free(state) }
        let callback: copyfile_callback_t = { what, stage, state, _, _, context in
            guard stage == COPYFILE_ERR else { return COPYFILE_CONTINUE }
            let code = errno
            defer { errno = code }
            if let context {
                let observation = Unmanaged<Fat32CopyErrorObservation>.fromOpaque(context).takeUnretainedValue()
                var family = what == COPYFILE_COPY_DATA ? "data" : "other"
                if what == COPYFILE_COPY_XATTR, let state {
                    var name: UnsafePointer<CChar>?
                    if copyfile_state_get(state, UInt32(COPYFILE_STATE_XATTRNAME), &name) == 0, let name {
                        if strcmp(name, "com.apple.ResourceFork") == 0 { family = "resourceFork" }
                        else if strcmp(name, "com.macexplorer.generated-test") == 0 { family = "generatedAttribute" }
                        else { family = "otherAttribute" }
                    } else { family = "unidentifiedAttribute" }
                }
                if observation.error == nil { observation.error = (family, code) }
            }
            // Continue can skip a failed attribute. Keep the same strict
            // error behavior as the native descriptor copy used by the app.
            return COPYFILE_QUIT
        }
        guard copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self)) == 0,
              copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(self).toOpaque()) == 0 else {
            throw FileOperationFailure.ioFailure
        }
        let result = fcopyfile(source, destination, state, UInt32(COPYFILE_ALL))
        let code = result == 0 ? 0 : errno
        print("FAT32_NATIVE_ERROR_STAGE family=\(error?.family ?? "none") callbackErrno=\(error?.code ?? 0) returnedErrno=\(code)")
        return (result, code)
    }
}

/// Injects only at the generated payload's publish rename, before its native post-walk.
private final class MetadataPublicationMark: @unchecked Sendable {
    private enum Injection { case publication, laterEdit, none }
    private let lock = NSLock()
    private let target: URL
    private let sourceToRetain: URL?
    private var armed = false
    private var retentionArmed = false
    private var injected = false
    private var laterEdited = false
    private var failed = false
    private var retained: URL?
    init(target: URL, laterEditAfterRetaining source: URL? = nil) {
        self.target = target; sourceToRetain = source
    }
    func before(_ source: URL, _ destination: URL) throws {
        if let sourceToRetain, source == sourceToRetain {
            lock.withLock { retentionArmed = true; retained = destination }
            return
        }
        guard destination == target else { return }
        let fd = open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixFailure() }
        defer { close(fd) }
        guard try CopySecurity.read(fd).quarantine == nil else { throw FileOperationFailure.copyMetadataMismatch }
        lock.withLock { armed = true }
    }
    func after() {
        let injection = lock.withLock { () -> Injection in
            if armed { armed = false; return .publication }
            if retentionArmed { retentionArmed = false; return .laterEdit }
            return .none
        }
        do {
            switch injection {
            case .publication:
                try setMetadataAttribute(target, CopySecurity.quarantineName, fixtureQuarantine)
                lock.withLock { injected = true }
            case .laterEdit:
                try setMetadataAttribute(target, CopySecurity.quarantineName, "0082;67000099;GeneratedLaterChange;")
                lock.withLock { laterEdited = true }
            case .none: break
            }
        } catch { lock.withLock { failed = true } }
    }
    var succeeded: Bool { lock.withLock { injected && !failed } }
    var changedLater: Bool { lock.withLock { laterEdited && !failed } }
    var retainedURL: URL? { lock.withLock { retained } }
}

@Suite(.serialized) struct CopyMetadataTests {
    @Test func richFixturePreservesNativeForkAndOtherMetadataOnLocalStorage() async throws {
        let f = try MetadataFixture()
        defer { f.remove() }
        let fd = open(f.source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        try #require(fd >= 0)
        defer { close(fd) }
        try Fat32CopyFixture.setRichAttributes(on: fd)
        #expect(fgetxattr(fd, "com.apple.ResourceFork", nil, 0, 0, 0) == 328)

        let result = await f.service().perform(.copy(sources: [f.source], destinationDirectory: f.destination))
        #expect(result.result.disposition == .succeeded)
        let source = CopyComparison(diagnoseMetadataFamilies: true)
        let copy = CopyComparison(diagnoseMetadataFamilies: true)
        _ = try verifiedTree(f.source, cancellation: .init(), copyComparison: source)
        _ = try verifiedTree(f.destination.appendingPathComponent("source"), cancellation: .init(), copyComparison: copy)
        #expect(copy.contentDigest == source.contentDigest)
        #expect(try source.differingMetadataFamilies(from: copy).isEmpty)
    }

    @Test func fat32OfflineGraphAndBootProofRejectMismatches() throws {
        var boot = [UInt8](repeating: 0, count: 512)
        boot[11] = 0; boot[12] = 2             // 512-byte sectors
        boot[13] = 1                           // one sector per cluster
        boot[14] = 32; boot[16] = 2             // reserved sectors and FAT count
        boot[32] = 0; boot[33] = 0; boot[34] = 4 // 262144 total sectors
        boot[36] = 0; boot[37] = 8              // 2048 sectors per FAT
        boot[44] = 2                           // root cluster
        boot.replaceSubrange(82..<90, with: "FAT32   ".utf8)
        boot[510] = 0x55; boot[511] = 0xAA
        #expect(Fat32MountProof.bootSector(boot))
        boot[33] = 1
        #expect(!Fat32MountProof.bootSector(boot))
        let image = "/generated/fixture.dmg", mount = "/Volumes/TRVFAT32"
        let graph: [String: Any] = ["images": [["image-path": image, "owner-uid": Int(geteuid()),
            "system-entities": [["dev-entry": "/dev/disk42"],
                                ["dev-entry": "/dev/disk42s1", "mount-point": mount]]]]]
        let data = try PropertyListSerialization.data(fromPropertyList: graph, format: .xml, options: 0)
        func accepted(_ mountPath: String, _ device: String) -> Bool {
            Fat32MountProof.imageGraph(data, imagePath: image, mountPath: mountPath,
                                       imageDevice: "/dev/disk42", volumeDevice: device, owner: geteuid())
        }
        #expect(accepted(mount, "/dev/disk42s1"))
        #expect(!accepted("/Volumes/Another", "/dev/disk42s1"))
        #expect(!accepted(mount, "/dev/disk43s1"))
        #expect(!Fat32MountProof.imageGraph(data, imagePath: "/generated/other.dmg", mountPath: mount,
                                            imageDevice: "/dev/disk42", volumeDevice: "/dev/disk42s1", owner: geteuid()))
    }

    @Test func generatedCopyDifferenceReportsOnlyFixedMetadataFamilies() async throws {
        let f = try MetadataFixture(); defer { f.remove() }
        let result = await f.service().perform(.copy(sources: [f.source], destinationDirectory: f.destination))
        #expect(result.result.disposition == .succeeded)
        let copied = f.destination.appendingPathComponent("source")

        func differences() throws -> (CopyComparison, CopyComparison) {
            let source = CopyComparison(diagnoseMetadataFamilies: true),
                destination = CopyComparison(diagnoseMetadataFamilies: true)
            _ = try verifiedTree(f.source, cancellation: .init(), copyComparison: source)
            _ = try verifiedTree(copied, cancellation: .init(), copyComparison: destination)
            #expect(source.contentDigest == destination.contentDigest)
            return (source, destination)
        }

        let baseline = try differences()
        #expect(baseline.0.metadataDigest == baseline.1.metadataDigest)
        #expect(try baseline.0.differingMetadataFamilies(from: baseline.1).isEmpty)

        try FileManager().setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_001)], ofItemAtPath: copied.path)
        let timeChanged = try differences()
        #expect(timeChanged.0.metadataDigest != timeChanged.1.metadataDigest)
        #expect(try timeChanged.0.differingMetadataFamilies(from: timeChanged.1) == [.modificationTime])

        try setMetadataAttribute(copied, "com.macexplorer.generated-test", "generated attribute")
        let attributeChanged = try differences()
        #expect(try attributeChanged.0.differingMetadataFamilies(from: attributeChanged.1) == [.modificationTime, .otherExtendedAttributes])

        try setMetadataAttribute(copied, "com.apple.ResourceFork", "generated fork")
        let forkChanged = try differences()
        #expect(try forkChanged.0.differingMetadataFamilies(from: forkChanged.1) == [.modificationTime, .resourceFork, .otherExtendedAttributes])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MAC_EXPLORER_RUN_FAT32_COPY_TESTS"] == "1",
                   "Requires one separately admitted owned 128 MiB FAT32 image and fixed fixture marker."))
    func generatedFAT32CopyRefusesBeforeStagingWithoutTouchingOtherVolumes() async throws {
        let fixture = try Fat32CopyFixture()
        // A future separately admitted image may verify the native fstatfs
        // boundary. The former V5 metadata and primitive observations remain
        // in its retained receipt; this test no longer submits a copy to FAT.
        for (label, rich) in [("plain", false), ("rich", true)] {
            let item = try fixture.createCase(label, rich: rich)
            let before = try verifiedTree(item.source, cancellation: .init())
            let destinationBefore = try Set(FileManager.default.contentsOfDirectory(atPath: item.destination.path))
            let operation = RecoverableFileOperations(journalDirectory: item.journal)
            let result = await operation.perform(.copy(sources: [item.source], destinationDirectory: item.destination), metadataPolicy: .strict)
            try fixture.validate()
            let status = result.result.items.first(where: { $0.role == .job })?.status
            let destinationAfter = try Set(FileManager.default.contentsOfDirectory(atPath: item.destination.path))
            guard status == .failed(.fatTransferDestinationUnsupported), result.recordID == nil,
                  result.result.items.first(where: { $0.source == item.source })?.status == .notStarted,
                  before.matches(try verifiedTree(item.source, cancellation: .init())),
                  destinationAfter == destinationBefore,
                  !FileManager.default.fileExists(atPath: item.journal.path) else {
                throw FileOperationFailure.destinationChanged
            }
            print("FAT32_COPY_REFUSAL variant=\(label) status=fatTransferDestinationUnsupported staged=false journal=false destinationUnchanged=true")
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MAC_EXPLORER_RUN_FAT32_COPY_TESTS"] == "1",
                   "Requires a separately admitted generated FAT32 image; observations do not authorize a transfer policy."))
    func generatedFAT32NativeCopyObservesFilesystemMetadataWithoutChangingCopyPolicy() throws {
        let fixture = try Fat32CopyFixture()
        func rawSnapshot(_ url: URL) throws -> Fat32RawFile? {
            let parent = try DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
            return try Fat32RawFile.read(in: parent, name: url.lastPathComponent)
        }
        func quarantineState(_ url: URL) -> String {
            do {
                let fresh = URL(fileURLWithPath: url.path)
                return try fresh.resourceValues(forKeys: [.quarantinePropertiesKey])
                    .quarantineProperties?.isEmpty == false ? "present" : "missing"
            } catch { return "unreadable" }
        }
        func hasProvenance(_ url: URL) throws -> Bool {
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw posixFailure() }; defer { close(fd) }
            let length = fgetxattr(fd, "com.apple.provenance", nil, 0, 0, 0)
            if length >= 0 { return true }
            if errno == ENOATTR { return false }
            throw posixFailure()
        }
        func observeOrphanCompanion() throws {
            var stage = "sourceSetup"
            defer {
                if stage != "finished" { print("FAT32_NAMESPACE_STOP variant=orphan stage=\(stage)") }
            }
            let item = try fixture.createCase("marked", rich: false)
            let seed = try fixture.createCase("rich", rich: true)
            let before = try verifiedTree(item.source, cancellation: .init())
            let seedBefore = try verifiedTree(seed.source, cancellation: .init())
            guard let source = try rawSnapshot(item.source) else { throw FileOperationFailure.sourceChanged }
            let destination = item.destination.appendingPathComponent("native.bin")
            let sidecarURL = item.destination.appendingPathComponent("._native.bin")
            guard try rawSnapshot(destination) == nil, try rawSnapshot(sidecarURL) == nil else {
                throw FileOperationFailure.destinationChanged
            }
            // PACK writes the distinct generated seed's metadata into an owned
            // ordinary file. It does not strip a mark or reuse an old payload.
            stage = "pack"
            errno = 0
            let packed = copyfile(seed.source.path, sidecarURL.path, nil,
                UInt32(COPYFILE_ALL | COPYFILE_PACK | COPYFILE_EXCL | COPYFILE_NOFOLLOW))
            let packedError = packed == 0 ? 0 : errno
            print("FAT32_NAMESPACE_PACK variant=orphan result=\(packed) errno=\(packedError)")
            stage = "packSnapshot"
            guard packed == 0, let baselineSidecar = try rawSnapshot(sidecarURL),
                  baselineSidecar.bytes.count >= 4,
                  Array(baselineSidecar.bytes.prefix(4)) == [0x00, 0x05, 0x16, 0x07] else {
                throw FileOperationFailure.ioFailure
            }
            stage = "namespaceBaseline"
            let baselineNames = try Set(FileManager.default.contentsOfDirectory(atPath: item.destination.path))
            guard try rawSnapshot(destination) == nil, baselineNames == ["._native.bin"],
                  before.matches(try verifiedTree(item.source, cancellation: .init())),
                  seedBefore.matches(try verifiedTree(seed.source, cancellation: .init())) else {
                throw FileOperationFailure.destinationChanged
            }
            try fixture.validate()
            stage = "namespaceCopy"
            errno = 0
            let result = copyfile(item.source.path, destination.path, nil,
                UInt32(COPYFILE_ALL | COPYFILE_EXCL | COPYFILE_NOFOLLOW))
            let nativeError = result == 0 ? 0 : errno
            print("FAT32_NAMESPACE_CALL variant=orphan result=\(result) errno=\(nativeError)")
            stage = "namespaceRecheck"
            let output = try rawSnapshot(destination), sidecar = try rawSnapshot(sidecarURL)
            let names = try Set(FileManager.default.contentsOfDirectory(atPath: item.destination.path))
            let sourceUnchanged = before.matches(try verifiedTree(item.source, cancellation: .init()))
            let seedUnchanged = seedBefore.matches(try verifiedTree(seed.source, cancellation: .init()))
            let refused = result == -1 && nativeError == EEXIST
            print("FAT32_NAMESPACE variant=orphan refused=\(refused) outputPresent=\(output != nil) sidecarUnchanged=\(sidecar == baselineSidecar) namesUnchanged=\(names == baselineNames) sourceUnchanged=\(sourceUnchanged) seedUnchanged=\(seedUnchanged) contentEqual=\(output?.bytes == source.bytes) destinationQuarantine=\(quarantineState(destination)) productionQualified=false")
            guard sourceUnchanged, seedUnchanged, names.count <= 2,
                  names.isSubset(of: ["native.bin", "._native.bin"]),
                  result == 0 || result < 0 && (1...4095).contains(nativeError) else {
                throw FileOperationFailure.destinationChanged
            }
            if result == 0, output?.bytes != source.bytes { throw FileOperationFailure.copyContentMismatch }
            try fixture.validate()
            stage = "finished"
        }
        let comparisons = [("descriptor", "plain", false), ("path", "marked", false),
                           ("descriptor", "marked", false), ("descriptor", "rich", true),
                           ("path", "rich", true)]
        let remainingOnly = ProcessInfo.processInfo.environment["MAC_EXPLORER_FAT32_NATIVE_REMAINDER"] == "1"
        let collisionOnly = ProcessInfo.processInfo.environment["MAC_EXPLORER_FAT32_NATIVE_COLLISION_DIAGNOSTIC"] == "1"
        let occupiedControl: URL? = try collisionOnly ? prepareIdentityControls(in: fixture) : nil
        if collisionOnly { print("FAT32_NATIVE_DIAGNOSTIC_OWNER job=\(fixture.diagnosticJobID)") }
        for (method, label, rich) in comparisons where (!remainingOnly || rich)
            && (!collisionOnly || method == "descriptor" && rich) {
            var stage = "sourceSnapshot"
            defer {
                if stage != "finished" {
                    print("FAT32_NATIVE_STOP method=\(method) variant=\(label) stage=\(stage)")
                }
            }
            let item = try fixture.createCase(label, rich: rich)
            stage = "sourceProtection"
            let sourceQuarantine = quarantineState(item.source)
            let sourceProvenance = try hasProvenance(item.source)
            if label == "marked", sourceQuarantine != "present" { throw FileOperationFailure.copyMetadataMismatch }
            print("FAT32_NATIVE_SOURCE method=\(method) variant=\(label) publicQuarantine=\(sourceQuarantine) provenancePresent=\(sourceProvenance)")
            stage = "sourceSnapshot"
            let sourceComparison = CopyComparison(diagnoseMetadataFamilies: true)
            let before = try verifiedTree(item.source, cancellation: .init(), copyComparison: sourceComparison)
            guard let sourceBytes = try rawSnapshot(item.source), sourceBytes.identity == before.identity else {
                throw FileOperationFailure.sourceChanged
            }
            let destination = item.destination.appendingPathComponent("native.bin")
            let result: Int32
            let nativeError: Int32
            stage = "nativeCopy"
            if method == "path" {
                result = copyfile(item.source.path, destination.path, nil,
                                  UInt32(COPYFILE_ALL | COPYFILE_EXCL | COPYFILE_NOFOLLOW))
                nativeError = result == 0 ? 0 : errno
            } else {
                let sourceFD = open(item.source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                guard sourceFD >= 0 else { throw posixFailure() }
                defer { close(sourceFD) }
                let destinationFD = open(destination.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard destinationFD >= 0 else { throw posixFailure() }
                defer { close(destinationFD) }
                if collisionOnly {
                    (result, nativeError) = try Fat32CopyErrorObservation().copy(source: sourceFD, destination: destinationFD)
                } else {
                    result = fcopyfile(sourceFD, destinationFD, nil, UInt32(COPYFILE_ALL))
                    nativeError = result == 0 ? 0 : errno
                }
            }
            print("FAT32_NATIVE_CALL method=\(method) variant=\(label) result=\(result) errno=\(nativeError)")
            guard result == 0 || result < 0 && (1...4095).contains(nativeError) else {
                throw FileOperationFailure.ioFailure
            }
            stage = "fixtureRecheck"
            try fixture.validate()
            stage = "sourceRecheck"
            guard before.matches(try verifiedTree(item.source, cancellation: .init())) else {
                throw FileOperationFailure.sourceChanged
            }
            stage = "sidecarSnapshot"
            let sidecarURL = item.destination.appendingPathComponent("._native.bin")
            let sidecar = try rawSnapshot(sidecarURL)
            stage = "outputIdentity"
            let rawCopied = try rawSnapshot(destination)
            guard rawCopied != nil || result != 0 else { throw FileOperationFailure.ioFailure }
            guard let rawCopied else {
                print("FAT32_NATIVE method=\(method) variant=\(label) result=\(result) errno=\(nativeError) outputPresent=false appleDouble=\(sidecar != nil)")
                print("FAT32_NATIVE_COLLISION method=\(method) variant=\(label) attempted=false reason=noOutput")
                stage = "finished"
                continue
            }
            stage = "outputSnapshot"
            let destinationQuarantine = quarantineState(destination)
            let destinationProvenance = try hasProvenance(destination)
            let copiedComparison = CopyComparison(diagnoseMetadataFamilies: true)
            let families: String
            do {
                _ = try verifiedTree(destination, cancellation: .init(), copyComparison: copiedComparison)
                families = try sourceComparison.differingMetadataFamilies(from: copiedComparison).map(\.rawValue).joined(separator: ",")
            } catch {
                families = "unreadable"
                print("FAT32_NATIVE_METADATA method=\(method) variant=\(label) readable=false failure=\((error as? FileOperationFailure)?.rawValue ?? "other")")
            }
            let names = try Set(FileManager.default.contentsOfDirectory(atPath: item.destination.path))
            guard names.count <= 2 else { throw FileOperationFailure.destinationChanged }
            print("FAT32_NATIVE method=\(method) variant=\(label) result=\(result) errno=\(nativeError) outputPresent=true contentEqual=\(sourceBytes.bytes == rawCopied.bytes) families=\(families) sourceMode=\(before.identity.mode & 0o7777) destinationMode=\(rawCopied.identity.mode & 0o7777) sourceTime=\(before.identity.modifiedSeconds).\(before.identity.modifiedNanos) destinationTime=\(rawCopied.identity.modifiedSeconds).\(rawCopied.identity.modifiedNanos) appleDouble=\(sidecar != nil)")
            print("FAT32_NATIVE_PROTECTION method=\(method) variant=\(label) sourceQuarantine=\(sourceQuarantine) destinationQuarantine=\(destinationQuarantine) sourceProvenance=\(sourceProvenance) destinationProvenance=\(destinationProvenance)")
            if result == 0, rawCopied.bytes != sourceBytes.bytes { throw FileOperationFailure.copyContentMismatch }
            // This is a diagnostic of native EXCL behavior, not publication
            // or Undo qualification. Metadata inspection may itself update
            // native emulation state, so take the collision baseline last.
            let occupied = occupiedControl ?? destination
            let occupiedParent = occupied.deletingLastPathComponent()
            let occupiedSidecar = occupiedParent.appendingPathComponent("._" + occupied.lastPathComponent)
            stage = "collisionBaselineOutput"
            let baselineOutput = try rawSnapshot(occupied)
            stage = "collisionBaselineCompanion"
            let baselineSidecar = try rawSnapshot(occupiedSidecar)
            stage = "collisionBaselineNames"
            let baselineNames = try Set(FileManager.default.contentsOfDirectory(atPath: occupiedParent.path))
            stage = "collisionBaselineShape"
            guard let baselineOutput, baselineNames.count <= 2 else {
                print("FAT32_NATIVE_COLLISION_BASELINE outputPresent=\(baselineOutput != nil) namesBounded=\(baselineNames.count <= 2)")
                throw FileOperationFailure.destinationChanged
            }
            if collisionOnly {
                let dataMatches = baselineOutput.bytes == Self.fat32OccupiedControlBytes
                let companionAbsent = baselineSidecar == nil
                let namesMatch = baselineNames == ["empty.bin", "allocated.bin"]
                print("FAT32_NATIVE_COLLISION_BASELINE dataMatches=\(dataMatches) companionAbsent=\(companionAbsent) namesMatch=\(namesMatch)")
                guard dataMatches, companionAbsent, namesMatch else {
                    throw FileOperationFailure.destinationChanged
                }
            }
            // Keep the occupied vnode alive during the focused comparison.
            // This distinguishes a changed pathname observation from a
            // changed open object, without relaxing the original guard.
            stage = "collisionBaselineOpen"
            let held = collisionOnly ? open(occupied.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) : -1
            defer { if held >= 0 { close(held) } }
            guard !collisionOnly || held >= 0 else { throw posixFailure() }
            stage = "collisionBaselineDescriptor"
            let heldBefore = try held >= 0 ? EntrySnapshot(fd: held) : nil
            if let heldBefore, heldBefore != baselineOutput.identity {
                print("FAT32_NATIVE_COLLISION_BASELINE descriptorMatches=false deviceMatches=\(heldBefore.device == baselineOutput.identity.device) inodeMatches=\(heldBefore.inode == baselineOutput.identity.inode)")
                throw FileOperationFailure.destinationChanged
            }
            stage = "collision"
            errno = 0
            let collision = copyfile(item.source.path, occupied.path, nil,
                                     UInt32(COPYFILE_ALL | COPYFILE_EXCL | COPYFILE_NOFOLLOW))
            let collisionError = errno
            print("FAT32_NATIVE_COLLISION_CALL method=\(method) variant=\(label) result=\(collision) errno=\(collisionError)")
            stage = "collisionRecheck"
            let afterOutput = try rawSnapshot(occupied)
            let outputUnchanged = baselineOutput == afterOutput
            // Compare the snapshots already required by the collision guard.
            // Fixed booleans distinguish metadata drift from replacement/data
            // changes without logging generated bodies or adding native reads.
            if let afterOutput {
                let a = baselineOutput.identity, b = afterOutput.identity
                let deviceSame = a.device == b.device, inodeSame = a.inode == b.inode
                let modified = a.modifiedSeconds == b.modifiedSeconds && a.modifiedNanos == b.modifiedNanos
                let changed = a.changedSeconds == b.changedSeconds && a.changedNanos == b.changedNanos
                let birth = a.birthSeconds == b.birthSeconds && a.birthNanos == b.birthNanos
                print("FAT32_NATIVE_COLLISION_FIELDS method=\(method) variant=\(label) outputPresent=true identitySame=\(deviceSame && inodeSame) deviceSame=\(deviceSame) inodeSame=\(inodeSame) modeSame=\(a.mode == b.mode) sizeSame=\(a.size == b.size) modifiedSame=\(modified) changedSame=\(changed) birthSame=\(birth) flagsSame=\(baselineOutput.flags == afterOutput.flags) bytesSame=\(baselineOutput.bytes == afterOutput.bytes)")
                if let heldBefore {
                    let heldAfter = try EntrySnapshot(fd: held)
                    print("FAT32_NATIVE_OCCUPIED_DESCRIPTOR method=\(method) variant=\(label) beforeNameMatched=\(a == heldBefore) descriptorUnchanged=\(heldBefore == heldAfter) afterNameMatched=\(b == heldAfter)")
                    guard heldBefore == heldAfter else { throw FileOperationFailure.destinationChanged }
                }
            } else {
                print("FAT32_NATIVE_COLLISION_FIELDS method=\(method) variant=\(label) outputPresent=false")
            }
            let sidecarUnchanged = baselineSidecar == (try rawSnapshot(occupiedSidecar))
            let namesUnchanged = baselineNames == (try Set(FileManager.default.contentsOfDirectory(atPath: occupiedParent.path)))
            let sourceUnchanged = before.matches(try verifiedTree(item.source, cancellation: .init()))
            let refused = collision == -1 && collisionError == EEXIST
            print("FAT32_NATIVE_COLLISION method=\(method) variant=\(label) attempted=true refused=\(refused) outputUnchanged=\(outputUnchanged) sidecarUnchanged=\(sidecarUnchanged) namesUnchanged=\(namesUnchanged) sourceUnchanged=\(sourceUnchanged)")
            guard refused, outputUnchanged, sidecarUnchanged, namesUnchanged, sourceUnchanged else {
                throw FileOperationFailure.destinationChanged
            }
            stage = "fixtureAfterCollision"
            try fixture.validate()
            print("FAT32_NATIVE_COLLISION_VERIFIED method=\(method) variant=\(label) refused=true outputAndSidecarUnchanged=true")
            stage = "finished"
        }
        if !collisionOnly { try observeOrphanCompanion() }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MAC_EXPLORER_RUN_FAT32_COPY_TESTS"] == "1"
        && ProcessInfo.processInfo.environment["MAC_EXPLORER_FAT32_EXCLUSIVE_RENAME_DIAGNOSTIC"] == "1",
        "Requires one separately admitted generated FAT32 image."))
    func generatedFAT32StagedRenameObservesNativeCompanions() throws {
        let fixture = try Fat32CopyFixture()
        print("FAT32_NATIVE_DIAGNOSTIC_OWNER job=\(fixture.diagnosticJobID)")
        let payload = "generated.bin", companion = "._generated.bin"
        let expectedNames: Set<String> = [payload, companion]
        let cancellation = OperationCancellation()

        func names(in directory: DirectoryAnchor) throws -> Set<String> {
            try Set(childNames(in: directory.fd, cancellation: cancellation, limit: expectedNames.count))
        }
        func seed(_ directory: DirectoryAnchor, value: String) throws {
            let fd = openat(directory.fd, payload, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw posixFailure() }
            defer { close(fd) }
            let data = Data(value.utf8)
            let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, data.count) }
            guard written == data.count else { throw FileOperationFailure.ioFailure }
            try Fat32CopyFixture.setRichAttributes(on: fd, attribute: value)
        }
        func hold(_ file: Fat32RawFile, _ name: String, in directory: DirectoryAnchor) throws -> FileHandle {
            let fd = openat(directory.fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { throw posixFailure() }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            guard try EntrySnapshot(fd: fd) == file.identity else { throw FileOperationFailure.destinationChanged }
            return handle
        }
        func verifyGeneratedAttributes(_ handle: FileHandle, value: String) throws {
            let expected = Data(value.utf8)
            var received = Data(count: expected.count)
            let count = received.withUnsafeMutableBytes {
                fgetxattr(handle.fileDescriptor, "com.macexplorer.generated-test", $0.baseAddress, $0.count, 0, 0)
            }
            let forkSize = fgetxattr(handle.fileDescriptor, "com.apple.ResourceFork", nil, 0, 0, 0)
            guard count == expected.count, received == expected, forkSize == 328 else {
                throw FileOperationFailure.copyMetadataMismatch
            }
        }
        func nativeMetadata(in directory: DirectoryAnchor) throws -> VerifiedTree {
            try verifiedTree(parent: directory.fd, name: payload, cancellation: cancellation)
        }
        func companionMatches(_ file: Fat32RawFile) -> Bool {
            file.bytes.starts(with: [0x00, 0x05, 0x16, 0x07])
        }

        for occupied in [false, true] {
            let variant = occupied ? "occupied" : "vacant"
            var stage = "directories"
            defer {
                if stage != "finished" { print("FAT32_RENAME_STOP variant=\(variant) stage=\(stage)") }
            }
            let (source, usesFSKit) = try fixture.createIdentityControlDirectory()
            let (destination, targetUsesFSKit) = try fixture.createIdentityControlDirectory()
            let capabilities = try? destination.url.resourceValues(forKeys: [.volumeSupportsExclusiveRenamingKey])
            let reported = capabilities?.volumeSupportsExclusiveRenaming.map { $0 ? "yes" : "no" } ?? "unknown"
            print("FAT32_RENAME_MOUNT variant=\(variant) usesFSKit=\(usesFSKit) reportsExclusiveRename=\(reported)")
            stage = "mountImplementation"
            guard usesFSKit, targetUsesFSKit else { throw FileOperationFailure.unsupported }
            stage = "seedNativeCompanions"
            try seed(source, value: "staged generated data")
            if occupied { try seed(destination, value: "occupied generated data") }
            stage = "baseline"
            guard try names(in: source) == expectedNames, try names(in: destination) == (occupied ? expectedNames : []),
                  let staged = try Fat32RawFile.read(in: source, name: payload),
                  staged.bytes == Data("staged generated data".utf8),
                  let stagedCompanion = try Fat32RawFile.read(in: source, name: companion),
                  companionMatches(stagedCompanion) else { throw FileOperationFailure.destinationChanged }
            let heldStage = try hold(staged, payload, in: source)
            let heldStageCompanion = try hold(stagedCompanion, companion, in: source)
            stage = "baselineNativeMetadata"
            try verifyGeneratedAttributes(heldStage, value: "staged generated data")
            let stagedMetadata = try nativeMetadata(in: source)
            let priorOccupant = try Fat32RawFile.read(in: destination, name: payload)
            let priorCompanion = try Fat32RawFile.read(in: destination, name: companion)
            let priorMetadata: VerifiedTree?
            let heldOccupant: FileHandle?
            let heldOccupantCompanion: FileHandle?
            if occupied {
                guard let priorOccupant, priorOccupant.bytes == Data("occupied generated data".utf8),
                      let priorCompanion, companionMatches(priorCompanion), priorCompanion.bytes != stagedCompanion.bytes else {
                    throw FileOperationFailure.destinationChanged
                }
                let occupant = try hold(priorOccupant, payload, in: destination)
                try verifyGeneratedAttributes(occupant, value: "occupied generated data")
                heldOccupant = occupant
                heldOccupantCompanion = try hold(priorCompanion, companion, in: destination)
                priorMetadata = try nativeMetadata(in: destination)
            } else {
                guard priorOccupant == nil, priorCompanion == nil else { throw FileOperationFailure.destinationChanged }
                priorMetadata = nil
                heldOccupant = nil
                heldOccupantCompanion = nil
            }
            try fixture.validate(); try source.validate(); try destination.validate()
            stage = "finalNames"
            guard try names(in: source) == expectedNames,
                  try names(in: destination) == (occupied ? expectedNames : []),
                  try Fat32RawFile.stillNamed(staged, in: source, name: payload),
                  try Fat32RawFile.stillNamed(stagedCompanion, in: source, name: companion),
                  try Fat32RawFile.stillNamed(priorOccupant, in: destination, name: payload),
                  try Fat32RawFile.stillNamed(priorCompanion, in: destination, name: companion) else {
                throw FileOperationFailure.destinationChanged
            }
            stage = "exclusiveRename"
            let result = renameatx_np(source.fd, payload, destination.fd, payload, UInt32(RENAME_EXCL))
            let code = result == 0 ? 0 : errno
            print("FAT32_RENAME_CALL variant=\(variant) result=\(result) errno=\(code)")
            stage = "readbackMount"
            try fixture.validate(); try source.validate(); try destination.validate()
            stage = "readbackNames"
            let sourceNames = try names(in: source), targetNames = try names(in: destination)
            stage = "readbackStagePayload"
            let sourceBody = try Fat32RawFile.read(in: source, name: payload)
            stage = "readbackStageCompanion"
            let sourceSidecar = try Fat32RawFile.read(in: source, name: companion)
            stage = "readbackTargetPayload"
            let targetBody = try Fat32RawFile.read(in: destination, name: payload)
            stage = "readbackTargetCompanion"
            let targetSidecar = try Fat32RawFile.read(in: destination, name: companion)
            stage = "readbackStageNativeMetadata"
            let sourceMetadata = try sourceBody.map { _ in try nativeMetadata(in: source) }
            stage = "readbackTargetNativeMetadata"
            let targetMetadata = try targetBody.map { _ in try nativeMetadata(in: destination) }
            stage = "readbackHeldDescriptors"
            let heldStageAfter = try EntrySnapshot(fd: heldStage.fileDescriptor)
            let heldStageCompanionAfter = try EntrySnapshot(fd: heldStageCompanion.fileDescriptor)
            let sourcePreserved = sourceNames == expectedNames && sourceBody == staged
                && sourceSidecar == stagedCompanion && sourceMetadata == stagedMetadata
                && heldStageAfter == staged.identity && heldStageCompanionAfter == stagedCompanion.identity
            let heldOccupantAfter = try heldOccupant.map { try EntrySnapshot(fd: $0.fileDescriptor) }
            let heldOccupantCompanionAfter = try heldOccupantCompanion.map { try EntrySnapshot(fd: $0.fileDescriptor) }
            let targetPreserved = targetNames == (occupied ? expectedNames : []) && targetBody == priorOccupant
                && targetSidecar == priorCompanion && targetMetadata == priorMetadata
                && heldOccupantAfter == priorOccupant?.identity && heldOccupantCompanionAfter == priorCompanion?.identity
            let sourceRetired = sourceNames.isEmpty && sourceBody == nil && sourceSidecar == nil
            let payloadArrived = targetBody.map { staged.matchesAfterRename($0) } == true
                && targetBody?.identity == heldStageAfter && targetMetadata?.identity == heldStageAfter
                && targetMetadata?.digest == stagedMetadata.digest
            let companionArrived = targetSidecar.map { stagedCompanion.matchesAfterRename($0) } == true
                && targetSidecar?.identity == heldStageCompanionAfter
            stage = "finalBinding"
            let bindings = try Fat32RawFile.stillNamed(sourceBody, in: source, name: payload)
                && Fat32RawFile.stillNamed(sourceSidecar, in: source, name: companion)
                && Fat32RawFile.stillNamed(targetBody, in: destination, name: payload)
                && Fat32RawFile.stillNamed(targetSidecar, in: destination, name: companion)
                && names(in: source) == sourceNames && names(in: destination) == targetNames
            let expectedTransition = occupied ? result == -1 && code == EEXIST && sourcePreserved && targetPreserved
                : result == 0 && sourceRetired && targetNames == expectedNames && payloadArrived && companionArrived
            let accepted = bindings && expectedTransition
            print("FAT32_RENAME_READBACK variant=\(variant) sourcePreserved=\(sourcePreserved) targetPreserved=\(targetPreserved) sourceRetired=\(sourceRetired) targetNamesExact=\(targetNames == expectedNames) payloadArrived=\(payloadArrived) companionArrived=\(companionArrived) namesStillBound=\(bindings) accepted=\(accepted)")
            guard accepted else { throw FileOperationFailure.destinationChanged }
            try fixture.validate()
            stage = "finished"
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MAC_EXPLORER_RUN_FAT32_COPY_TESTS"] == "1"
        && ProcessInfo.processInfo.environment["MAC_EXPLORER_FAT32_PAYLOAD_RENAME_DIAGNOSTIC"] == "1",
        "Requires one separately admitted generated FAT32 image; one vacant payload rename only."))
    func generatedFAT32VacantPayloadRenameReachesFilesystemCall() throws {
        let fixture = try Fat32CopyFixture()
        // The inherited one-image controller binds its exact package log to
        // this administrative owner receipt.
        print("FAT32_NATIVE_DIAGNOSTIC_OWNER job=\(fixture.diagnosticJobID)")
        print("FAT32_PAYLOAD_RENAME_OWNER job=\(fixture.diagnosticJobID)")
        var step = "destination"
        defer {
            if step != "finished" { print("FAT32_PAYLOAD_RENAME_STOP step=\(step)") }
        }
        let (destination, usesFSKit) = try fixture.createIdentityControlDirectory()
        print("FAT32_PAYLOAD_RENAME_MOUNT usesFSKit=\(usesFSKit)")
        step = "mount"
        guard usesFSKit else { throw FileOperationFailure.unsupported }

        // Match the production Copy geometry, but leave security metadata and
        // AppleDouble out of this one-payload syscall observation.
        step = "stage"
        let stage = try Stage(in: destination) { _ in }
        let name = "payload", target = "generated.bin"
        let expected = Data("Traverse generated vacant rename\n".utf8)
        step = "seedPayload"
        let fd = openat(stage.fd, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixFailure() }
        defer { close(fd) }
        let written = expected.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, expected.count) }
        guard written == expected.count else { throw FileOperationFailure.ioFailure }
        let heldBefore = try EntrySnapshot(fd: fd)
        guard heldBefore.type == S_IFREG, heldBefore.size == expected.count,
              try EntrySnapshot(parent: stage.fd, name: name) == heldBefore else {
            throw FileOperationFailure.destinationChanged
        }

        step = "beforeCall"
        try fixture.validate()
        try destination.validate()
        try stage.validate(in: destination)
        guard try EntrySnapshot(fd: fd) == heldBefore,
              try EntrySnapshot(parent: stage.fd, name: name) == heldBefore else {
            throw FileOperationFailure.destinationChanged
        }
        var occupied = stat()
        guard fstatat(destination.fd, target, &occupied, AT_SYMLINK_NOFOLLOW) == -1, errno == ENOENT else {
            throw FileOperationFailure.destinationChanged
        }
        print("FAT32_PAYLOAD_RENAME_BEFORE_CALL ownership=true payloadPinned=true targetVacant=true")
        step = "exclusiveRename"
        let result = renameatx_np(stage.fd, name, destination.fd, target, UInt32(RENAME_EXCL))
        let code = result == 0 ? 0 : errno
        print("FAT32_PAYLOAD_RENAME_CALL result=\(result) errno=\(code)")

        step = "readbackOwnership"
        try fixture.validate()
        try destination.validate()
        try stage.validate(in: destination)
        step = "readbackHeld"
        let heldAfter = try EntrySnapshot(fd: fd)
        var heldBytes = [UInt8](repeating: 0, count: expected.count)
        let read = pread(fd, &heldBytes, heldBytes.count, 0)
        let heldStable = heldAfter.sameObject(as: heldBefore) && heldAfter.size == expected.count
            && read == expected.count && heldBytes == Array(expected)
        step = "readbackSourceParent"
        let sourceParent = try DirectoryAnchor(stage.url, resolve: false)
        guard sourceParent.identity.sameObject(as: stage.identity),
              sourceParent.identity.device == destination.identity.device else {
            throw FileOperationFailure.destinationChanged
        }
        step = "readbackSource"
        let sourceAfter = try Fat32RawFile.read(in: sourceParent, name: name)
        step = "readbackTarget"
        let targetAfter = try Fat32RawFile.read(in: destination, name: target)
        step = "finalBinding"
        try fixture.validate()
        try sourceParent.validate()
        try destination.validate()
        try stage.validate(in: destination)
        let sourceStillBound = try Fat32RawFile.stillNamed(sourceAfter, in: sourceParent, name: name)
        let targetStillBound = try Fat32RawFile.stillNamed(targetAfter, in: destination, name: target)
        let namesStillBound = sourceStillBound && targetStillBound
        let sourcePreserved = sourceAfter?.identity.sameObject(as: heldBefore) == true
            && sourceAfter?.bytes == expected
        let targetVacant = targetAfter == nil
        let sourceRetired = sourceAfter == nil
        let targetArrived = targetAfter?.identity.sameObject(as: heldBefore) == true
            && targetAfter?.bytes == expected
        let refusalPreserved = result == -1 && heldStable && sourcePreserved && targetVacant && namesStillBound
        let accepted = result == 0 && code == 0 && heldStable && sourceRetired && targetArrived && namesStillBound
        print("FAT32_PAYLOAD_RENAME_READBACK heldStable=\(heldStable) refusalPreserved=\(refusalPreserved) sourceRetired=\(sourceRetired) targetArrived=\(targetArrived) namesStillBound=\(namesStillBound) accepted=\(accepted)")
        step = "decision"
        guard accepted else { throw FileOperationFailure.destinationChanged }
        step = "finished"
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MAC_EXPLORER_RUN_FAT32_COPY_TESTS"] == "1"
        && ProcessInfo.processInfo.environment["MAC_EXPLORER_FAT32_DIRECT_CREATE_DIAGNOSTIC"] == "1",
        "Requires a fresh separately admitted generated FAT32 image; one empty vacant exclusive create only."))
    func generatedFAT32EmptyDirectCreateObservesEffectiveSecurity() throws {
        let fixture = try Fat32CopyFixture()
        print("FAT32_NATIVE_DIAGNOSTIC_OWNER job=\(fixture.diagnosticJobID)")
        var stage = "destination"
        defer {
            if stage != "finished" { print("FAT32_DIRECT_CREATE_STOP stage=\(stage)") }
        }
        let (parent, usesFSKit) = try fixture.createIdentityControlDirectory()
        print("FAT32_DIRECT_CREATE_MOUNT usesFSKit=\(usesFSKit)")
        stage = "mount"
        guard usesFSKit else { throw FileOperationFailure.unsupported }

        let name = "generated.bin"
        stage = "preflight"
        try fixture.validate()
        try parent.validate()
        let beforeNames = try GroupedCopyFilesystemEvidence.children(in: parent, cancellation: .init(), limit: 4)
        var existing = stat()
        guard beforeNames.isEmpty,
              fstatat(parent.fd, name, &existing, AT_SYMLINK_NOFOLLOW) == -1,
              errno == ENOENT else { throw FileOperationFailure.destinationChanged }
        print("FAT32_DIRECT_CREATE_PRECHECK ownership=true targetVacant=true namespaceEmpty=true")

        // The only final-name file creation in this diagnostic. It writes no
        // payload, changes no mode or mark, and never retries or unlinks.
        stage = "exclusiveCreate"
        let fd = openat(parent.fd, name,
            O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        let callErrno = fd >= 0 ? 0 : errno
        print("FAT32_DIRECT_CREATE_CALL result=\(fd >= 0 ? 0 : -1) errno=\(callErrno)")
        guard fd >= 0 else { throw posixFailure(callErrno) }
        defer { close(fd) }

        stage = "captureHeld"
        let created = try EntrySnapshot(fd: fd)
        var first = stat()
        guard fstat(fd, &first) == 0 else { throw posixFailure() }
        try fixture.validate()
        try parent.validate()
        guard try EntrySnapshot(parent: parent.fd, name: name).sameObject(as: created) else {
            throw FileOperationFailure.destinationChanged
        }

        func rawMark(_ attribute: String) -> String {
            errno = 0
            let length = fgetxattr(fd, attribute, nil, 0, 0, 0)
            if length >= 0 { return "present" }
            if errno == ENOATTR { return "absent" }
            return errno == ENOTSUP ? "unsupported" : "error"
        }
        func xattrState() -> String {
            errno = 0
            let length = flistxattr(fd, nil, 0, 0)
            if length < 0 { return errno == ENOTSUP ? "unsupported" : "error" }
            if length == 0 { return "absent" }
            guard length <= 512 else { return "oversized" }
            var bytes = [CChar](repeating: 0, count: length)
            guard flistxattr(fd, &bytes, length, 0) == length, bytes.last == 0 else {
                return "changed"
            }
            return "present"
        }
        func aclState() -> String {
            errno = 0
            guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else {
                if errno == ENOENT { return "absent" }
                return errno == ENOTSUP ? "unsupported" : "error"
            }
            defer { acl_free(UnsafeMutableRawPointer(acl)) }
            var entry: acl_entry_t?
            errno = 0
            let result = acl_get_entry(acl, Int32(ACL_FIRST_ENTRY.rawValue), &entry)
            if result == 0 { return "present" }
            return result == -1 && errno == EINVAL ? "absent" : "error"
        }

        stage = "security"
        let rawQuarantine = rawMark(CopySecurity.quarantineName)
        let rawProvenance = rawMark(CopySecurity.provenanceName)
        let xattrs = xattrState()
        let acl = aclState()
        stage = "publicMark"
        let output = parent.url.appendingPathComponent(name)
        try parent.validate()
        guard try EntrySnapshot(parent: parent.fd, name: name).sameObject(as: created) else {
            throw FileOperationFailure.destinationChanged
        }
        let publicQuarantine: String
        do {
            let fresh = URL(fileURLWithPath: output.path)
            publicQuarantine = try fresh.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties == nil
                ? "absent" : "present"
        } catch { publicQuarantine = "error" }

        stage = "namespace"
        let afterNames = try GroupedCopyFilesystemEvidence.children(in: parent, cancellation: .init(), limit: 8)
        let namesExact = afterNames.count == 1 && afterNames[0] == name
        let companionPresent = afterNames.contains("._" + name)
        stage = "finalBinding"
        try fixture.validate()
        try parent.validate()
        let heldAfter = try EntrySnapshot(fd: fd)
        let namedAfter = try EntrySnapshot(parent: parent.fd, name: name)
        var final = stat()
        guard fstat(fd, &final) == 0 else { throw posixFailure() }
        let heldSame = heldAfter.sameObject(as: created)
        let namedSame = namedAfter.sameObject(as: heldAfter)
        let sameDevice = heldAfter.device == parent.identity.device
        let snapshotStable = heldAfter == created && first.st_flags == final.st_flags
        let regular = final.st_mode & S_IFMT == S_IFREG
        let empty = final.st_size == 0
        let linkOne = final.st_nlink == 1
        let ownerSelf = final.st_uid == geteuid()
        let flagsZero = final.st_flags == 0
        let ownerExec = final.st_mode & 0o100 != 0
        let groupExec = final.st_mode & 0o010 != 0
        let otherExec = final.st_mode & 0o001 != 0
        print("FAT32_DIRECT_CREATE_FIELDS regular=\(regular) empty=\(empty) linkOne=\(linkOne) ownerSelf=\(ownerSelf) flagsZero=\(flagsZero) ownerExec=\(ownerExec) groupExec=\(groupExec) otherExec=\(otherExec) rawQuarantine=\(rawQuarantine) rawProvenance=\(rawProvenance) publicQuarantine=\(publicQuarantine) acl=\(acl) xattrs=\(xattrs)")
        print("FAT32_DIRECT_CREATE_BINDING heldSame=\(heldSame) namedSame=\(namedSame) sameDevice=\(sameDevice) snapshotStable=\(snapshotStable) namesExact=\(namesExact) companionPresent=\(companionPresent)")
        stage = "decision"
        guard heldSame, namedSame, sameDevice else { throw FileOperationFailure.destinationChanged }
        let outputSubsetEligible = regular && empty && linkOne && ownerSelf && flagsZero
            && !ownerExec && !groupExec && !otherExec && snapshotStable && namesExact && !companionPresent
            && rawQuarantine == "absent" && rawProvenance == "absent" && publicQuarantine == "absent"
            && acl == "absent" && xattrs == "absent"
        print("FAT32_DIRECT_CREATE_DECISION observed=true outputSubsetEligible=\(outputSubsetEligible) productionQualified=false")
        stage = "finished"
    }

    private static let fat32OccupiedControlBytes = Data("Generated allocated control\n".utf8)

    private func prepareIdentityControls(in fixture: Fat32CopyFixture) throws -> URL {
        let (directory, usesFSKit) = try fixture.createIdentityControlDirectory()
        print("FAT32_NATIVE_MOUNT usesFSKit=\(usesFSKit)")
        for (label, bytes) in [("empty", Data()), ("allocated", Self.fat32OccupiedControlBytes)] {
            let name = label + ".bin"
            try bytes.write(to: directory.url.appendingPathComponent(name), options: .withoutOverwriting)
            let namedBefore = try EntrySnapshot(parent: directory.fd, name: name)
            let fd = openat(directory.fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw posixFailure() }
            defer { close(fd) }
            let openedBefore = try EntrySnapshot(fd: fd)
            let namedAfter = try EntrySnapshot(parent: directory.fd, name: name)
            let openedAfter = try EntrySnapshot(fd: fd)
            guard [namedBefore, openedBefore, namedAfter, openedAfter].allSatisfy({
                $0.device == directory.identity.device && $0.type == S_IFREG && $0.size == bytes.count
            }) else { throw FileOperationFailure.destinationChanged }
            let stable = openedBefore == openedAfter && namedBefore == namedAfter && namedAfter == openedAfter
            print("FAT32_NATIVE_IDENTITY_CONTROL variant=\(label) namedStable=\(namedBefore == namedAfter) descriptorStable=\(openedBefore == openedAfter) namedInodeStable=\(namedBefore.inode == namedAfter.inode) descriptorInodeStable=\(openedBefore.inode == openedAfter.inode) matchesBefore=\(namedBefore == openedBefore) matchesAfter=\(namedAfter == openedAfter)")
            if label == "allocated", !stable { throw FileOperationFailure.destinationChanged }
        }
        try directory.validate()
        try fixture.validate()
        return directory.url.appendingPathComponent("allocated.bin")
    }

    @Test func publicQuarantineSetterMarksOnlyTheGeneratedSource() throws {
        let fixture = try MetadataFixture(); defer { fixture.remove() }
        let before = try Data(contentsOf: fixture.source)
        try markGeneratedPublicQuarantine(fixture.source)
        #expect(try fixture.source.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false)
        #expect(try Data(contentsOf: fixture.source) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
    }

    @Test func realNativeQuarantineCopiesWithActualFingerprintAndUndo() async throws {
        let f = try MetadataFixture(); defer { f.remove() }
        try setMetadataAttribute(f.source, CopySecurity.quarantineName, fixtureQuarantine)
        let original = try verifiedTree(f.source, cancellation: OperationCancellation())
        let service = f.service()
        let plan = try await service.prepareTransfer(sources: [f.source], destinationDirectory: f.destination, move: false)
        #expect(plan.metadataPolicy == .strict)
        let result = await service.perform(plan)
        #expect(result.result.disposition == .succeeded)
        #expect(original.matches(try verifiedTree(f.source, cancellation: OperationCancellation())))
        let copied = f.destination.appendingPathComponent("source")
        let copy = try verifiedTree(copied, cancellation: OperationCancellation())
        // Native propagation may legitimately preserve these attributes on another
        // OS. Record transformed-output coverage without requiring the OS to change
        // metadata. When true, the historical digest-equality guard rejects this copy.
        print("NATIVE_SECURITY_TRANSITION_JSON {\"schema\":1,\"transformedNativeOutputExercised\":\(original.digest != copy.digest)}")
        let recordID = try #require(result.recordID)
        let record = try #require(try OperationJournal(f.journal).inspectRecord(recordID))
        #expect(record.steps.last?.after?.matches(copy) == true)
        let undone = await f.service().undo(recordID: record.id)
        #expect(undone.result.disposition == .succeeded)
        #expect(!FileManager().fileExists(atPath: copied.path))
    }

    @Test(arguments: [TransferMetadataPolicy.strict, .destinationOwnership])
    func postReceiptSecurityEditIsRefusedInBothModes(policy: TransferMetadataPolicy) async throws {
        let f = try MetadataFixture(); defer { f.remove() }
        try setMetadataAttribute(f.source, CopySecurity.quarantineName, fixtureQuarantine)
        let original = try verifiedTree(f.source, cancellation: OperationCancellation())
        let service = f.service(CopyFaultHooks(afterSecurityReceipt: { _, destination in
            try setMetadataAttribute(destination, CopySecurity.quarantineName, "0083;67000001;EditedFixture;")
        }))
        let result = await service.perform(.copy(sources: [f.source], destinationDirectory: f.destination), metadataPolicy: policy)
        #expect(result.result.items.contains { $0.status == .failed(.copyMetadataMismatch) })
        #expect(original.matches(try verifiedTree(f.source, cancellation: OperationCancellation())))
        #expect(!FileManager().fileExists(atPath: f.destination.appendingPathComponent("source").path))
    }

    @Test func unknownAttributeAdditionIsMetadataMismatchAndSourceEditIsSourceChanged() async throws {
        for mutateSource in [false, true] {
            let f = try MetadataFixture(); defer { f.remove() }
            let service = f.service(CopyFaultHooks(afterNativeCopy: { source, destination in
                try setMetadataAttribute(mutateSource ? source : destination, "com.macexplorer.generated-test", "changed")
            }))
            let result = await service.perform(.copy(sources: [f.source], destinationDirectory: f.destination))
            #expect(result.result.items.contains { $0.status == .failed(mutateSource ? .sourceChanged : .copyMetadataMismatch) })
        }
    }

    @Test func changedCopyBytesGetContentMismatch() async throws {
        let f = try MetadataFixture(); defer { f.remove() }
        let service = f.service(CopyFaultHooks(afterNativeCopy: { _, destination in
            var byte: UInt8 = 88
            guard pwrite(destination, &byte, 1, 0) == 1 else { throw posixFailure() }
        }))
        let result = await service.perform(.copy(sources: [f.source], destinationDirectory: f.destination))
        #expect(result.result.items.contains { $0.status == .failed(.copyContentMismatch) })
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MAC_EXPLORER_RUN_CROSS_VOLUME_TESTS"] == "1", "Requires marked private temporary ownership fixtures."))
    func destinationOwnershipAllowsOnlyNativeOwnershipDifferenceAndUndoRemainsExact() async throws {
        var groups = [gid_t](repeating: 0, count: Int(getgroups(0, nil)))
        let groupCount = getgroups(Int32(groups.count), &groups)
        #expect(groupCount >= 0)
        let alternate = try #require(groups.first { $0 != getegid() })
        let temporary = try MetadataTemporaryRoot()
        defer { do { try temporary.remove() } catch { Issue.record("Owned metadata fixture cleanup refused.") } }
        for policy in [TransferMetadataPolicy.strict, .destinationOwnership] {
            let f = try MetadataFixture(parent: temporary.url); defer { f.remove() }
            let original = try verifiedTree(f.source, cancellation: OperationCancellation())
            let service = f.service(CopyFaultHooks(afterNativeCopy: { _, destination in
                guard fchown(destination, uid_t.max, alternate) == 0 else { throw posixFailure() }
            }))
            let result = await service.perform(.copy(sources: [f.source], destinationDirectory: f.destination), metadataPolicy: policy)
            if policy == .strict {
                #expect(result.result.items.contains { $0.status == .failed(.copyOwnershipMismatch) }, "Statuses: \(result.result.items.map(\.status))")
            } else {
                #expect(result.result.disposition == .succeeded)
                let copied = f.destination.appendingPathComponent("source")
                try setMetadataAttribute(copied, "com.macexplorer.later-edit", "protect")
                let inverse = await f.service().undo(recordID: try #require(result.recordID))
                #expect(inverse.result.items.contains { $0.status == .failed(.sourceChanged) })
                #expect(FileManager().fileExists(atPath: copied.path))
            }
            #expect(original.matches(try verifiedTree(f.source, cancellation: OperationCancellation())))
        }
    }

    @Test func securityPredicatesRefuseRemovalChangesAndUnprovedAdditions() throws {
        let f = try MetadataFixture(); defer { f.remove() }
        let identity = try verifiedTree(f.source, cancellation: OperationCancellation()).identity
        let q = SecurityAttribute(Data("quarantine".utf8)), p = SecurityAttribute(Data("provenance".utf8))
        let changed = SecurityAttribute(Data("changed".utf8)), empty = SecurityAttribute(Data())
        func allowed(_ before: CopySecurity, _ after: CopySecurity, baseline: CopySecurity = CopySecurity(), sourceAfter: CopySecurity? = nil) -> Bool {
            NativeCopyReceipt(relative: "", source: identity, destination: identity, creation: .written(identity, baseline),
                destinationOwnership: CopyOwnership(uid: geteuid(), gid: getegid()),
                sourceBefore: before, sourceAfter: sourceAfter ?? before, destinationAfter: after).permitsSecurityTransition()
        }
        #expect(allowed(CopySecurity(quarantine: q), CopySecurity(quarantine: changed)))
        #expect(!allowed(CopySecurity(quarantine: q), CopySecurity()))
        #expect(!allowed(CopySecurity(quarantine: q), CopySecurity(quarantine: empty)))
        #expect(!allowed(CopySecurity(), CopySecurity(quarantine: q)))
        #expect(!allowed(CopySecurity(provenance: p), CopySecurity(provenance: changed)))
        #expect(!allowed(CopySecurity(provenance: p), CopySecurity()))
        #expect(allowed(CopySecurity(), CopySecurity(provenance: p)))
        #expect(allowed(CopySecurity(), CopySecurity(provenance: p), baseline: CopySecurity(provenance: p)))
        #expect(!allowed(CopySecurity(), CopySecurity(provenance: changed), baseline: CopySecurity(provenance: p)))
        #expect(!allowed(CopySecurity(quarantine: q), CopySecurity(quarantine: q), sourceAfter: CopySecurity(quarantine: changed)))
    }

    @Test func missingDuplicateOrWrongReceiptCannotValidateArbitraryPayload() throws {
        let f = try MetadataFixture(); defer { f.remove() }
        let source = CopyComparison(), destination = CopyComparison()
        let tree = try verifiedTree(f.source, cancellation: OperationCancellation(), copyComparison: source)
        _ = try verifiedTree(f.source, cancellation: OperationCancellation(), copyComparison: destination)
        let receipts = NativeCopyReceipts()
        #expect(throws: FileOperationFailure.copyMetadataMismatch) { try receipts.validate(source: source, destination: destination, policy: .strict) }
        let security = try #require(source.nodes[""]).security
        let receipt = NativeCopyReceipt(relative: "wrong", source: tree.identity, destination: tree.identity,
            creation: .written(tree.identity, security), destinationOwnership: CopyOwnership(uid: geteuid(), gid: getegid()),
            sourceBefore: security, sourceAfter: security, destinationAfter: security)
        try receipts.append(receipt)
        #expect(throws: FileOperationFailure.copyMetadataMismatch) { try receipts.append(receipt) }
        #expect(throws: FileOperationFailure.copyMetadataMismatch) { try receipts.validate(source: source, destination: destination, policy: .strict) }
    }
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MAC_EXPLORER_RUN_CROSS_VOLUME_TESTS"] == "1", "Requires marked private temporary ownership fixtures."))
    func laterOwnershipChangeIsRefusedEvenInDestinationOwnershipMode() async throws {
        let temporary = try MetadataTemporaryRoot()
        defer { do { try temporary.remove() } catch { Issue.record("Owned metadata fixture cleanup refused.") } }
        let f = try MetadataFixture(parent: temporary.url); defer { f.remove() }
        var groups = [gid_t](repeating: 0, count: Int(getgroups(0, nil)))
        _ = getgroups(Int32(groups.count), &groups)
        let alternate = try #require(groups.first { $0 != getegid() })
        let service = f.service(CopyFaultHooks(afterSecurityReceipt: { _, destination in
            guard fchown(destination, uid_t.max, alternate) == 0 else { throw posixFailure() }
        }))
        let result = await service.perform(.copy(sources: [f.source], destinationDirectory: f.destination), metadataPolicy: .destinationOwnership)
        #expect(result.result.items.contains { $0.status == .failed(.copyMetadataMismatch) }, "Statuses: \(result.result.items.map(\.status))")
    }

    @Test(arguments: [TransferMetadataPolicy.strict, .destinationOwnership])
    func mergeAndReplaceKeepSecurityAndRestoreDisplacedOriginal(policy: TransferMetadataPolicy) async throws {
        let f = try MetadataFixture(); defer { f.remove() }
        let directory = f.root.appendingPathComponent("tree")
        let target = f.destination.appendingPathComponent("tree")
        try FileManager().createDirectory(at: directory, withIntermediateDirectories: false)
        try FileManager().createDirectory(at: target, withIntermediateDirectories: false)
        let child = directory.appendingPathComponent("child")
        try Data("generated new".utf8).write(to: child, options: .withoutOverwriting)
        try setMetadataAttribute(child, CopySecurity.quarantineName, fixtureQuarantine)
        let displaced = target.appendingPathComponent("child")
        let sibling = target.appendingPathComponent("untouched")
        try Data("generated old".utf8).write(to: displaced, options: .withoutOverwriting)
        try Data("generated sibling".utf8).write(to: sibling, options: .withoutOverwriting)
        let original = try verifiedTree(displaced, cancellation: OperationCancellation())
        let untouched = try verifiedTree(sibling, cancellation: OperationCancellation())
        let service = f.service()
        let plan = try await service.prepareTransfer(sources: [directory], destinationDirectory: f.destination, move: false, metadataPolicy: policy)
        let resolutions = Dictionary(uniqueKeysWithValues: plan.conflicts.map { ($0.id, $0.canMerge ? TransferConflictResolution.merge : .replace) })
        let result = await service.perform(plan, resolutions: resolutions)
        #expect(result.result.disposition == .succeeded)
        #expect(untouched.matches(try verifiedTree(sibling, cancellation: OperationCancellation())))
        let undone = await f.service().undo(recordID: try #require(result.recordID))
        #expect(undone.result.disposition == .succeeded)
        #expect(original.matches(try verifiedTree(displaced, cancellation: OperationCancellation())))
        #expect(untouched.matches(try verifiedTree(sibling, cancellation: OperationCancellation())))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MAC_EXPLORER_RUN_CROSS_VOLUME_TESTS"] == "1", "Requires marked private temporary ownership fixtures."))
    func actualInheritedGroupDifferenceRequiresExplicitOwnershipPolicy() async throws {
        let temporary = try MetadataTemporaryRoot()
        defer { do { try temporary.remove() } catch { Issue.record("Owned metadata fixture cleanup refused.") } }
        let sourceFixture = try MetadataFixture(parent: temporary.url)
        defer { sourceFixture.remove() }
        let original = try verifiedTree(sourceFixture.source, cancellation: OperationCancellation())
        for policy in [TransferMetadataPolicy.strict, .destinationOwnership] {
            let destinationFixture = try MetadataFixture(); defer { destinationFixture.remove() }
            let service = destinationFixture.service()
            let result = await service.perform(.copy(sources: [sourceFixture.source], destinationDirectory: destinationFixture.destination), metadataPolicy: policy)
            if policy == .strict {
                #expect(result.result.items.contains { $0.status == .failed(.copyOwnershipMismatch) }, "Statuses: \(result.result.items.map(\.status))")
            } else {
                #expect(result.result.disposition == .succeeded)
                let inverse = await service.undo(recordID: try #require(result.recordID))
                #expect(inverse.result.disposition == .succeeded)
            }
            #expect(original.matches(try verifiedTree(sourceFixture.source, cancellation: OperationCancellation())))
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MAC_EXPLORER_RUN_CROSS_VOLUME_TESTS"] == "1",
                   "Requires explicit generated private temporary fixtures."))
    func crossVolumeQuarantineMoveRetainsOriginalAndUndoUsesActualFingerprint() async throws {
        let f = try MetadataFixture(); defer { f.remove() }
        let temporary = try MetadataTemporaryRoot()
        defer { do { try temporary.remove() } catch { Issue.record("Owned metadata fixture cleanup refused; retained for review.") } }
        #expect(try DirectoryAnchor(f.root).identity.device != temporary.identity.device)
        try setMetadataAttribute(f.source, CopySecurity.quarantineName, fixtureQuarantine)
        let before = try verifiedTree(f.source, cancellation: OperationCancellation())
        let result = await f.service().perform(.move(sources: [f.source], destinationDirectory: temporary.url))
        #expect(result.result.disposition == .succeeded)
        #expect(!FileManager().fileExists(atPath: f.source.path))
        let recordID = try #require(result.recordID)
        let record = try #require(try OperationJournal(f.journal).inspectRecord(recordID))
        let retained = try #require(record.steps.last).destination
        #expect(before.matches(try verifiedTree(retained, cancellation: OperationCancellation())))
        let inverse = await f.service().undo(recordID: record.id)
        #expect(inverse.result.disposition == .succeeded)
        #expect(before.matches(try verifiedTree(f.source, cancellation: OperationCancellation())))
        #expect(!FileManager().fileExists(atPath: temporary.url.appendingPathComponent("source").path))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MAC_EXPLORER_RUN_CROSS_VOLUME_TESTS"] == "1",
                   "Requires owned generated fixtures with genuinely different device identities."))
    func crossVolumeMoveUsesPublishedNativeMarkForBothLaterChecksAndColdUndo() async throws {
        let f = try MetadataFixture()
        var complete = false
        defer { if complete { do { try FileManager().removeItem(at: f.root) } catch { Issue.record("Owned host fixture cleanup refused.") } } }
        let temporary = try MetadataTemporaryRoot()
        defer { if complete { do { try temporary.remove() } catch { Issue.record("Owned destination fixture cleanup refused.") } } }
        try #require(try DirectoryAnchor(f.root).identity.device != temporary.identity.device)
        let original = try verifiedTree(f.source, cancellation: .init())
        let target = temporary.url.appendingPathComponent("source")
        let mark = MetadataPublicationMark(target: target)
        var hooks = RecoveryHooks()
        hooks.beforeExclusiveRename = { from, to in try mark.before(from, to) }
        hooks.afterRename = { mark.after() }
        let service = RecoverableFileOperations(journalDirectory: f.journal, hooks: hooks)
        let moved = await service.perform(.move(sources: [f.source], destinationDirectory: temporary.url))
        try #require(moved.result.disposition == .succeeded && mark.succeeded)
        let id = try #require(moved.recordID)
        let record = try #require(try OperationJournal(f.journal).inspectRecord(id))
        try #require(record.steps.count == 2)
        let publication = record.steps[0], retention = record.steps[1]
        let after = try #require(publication.after)
        let observedPublished = try verifiedTree(target, cancellation: .init())
        try #require(publication.source.lastPathComponent == "payload" && publication.destination == target
            && !publication.before.matches(after) && after.matches(observedPublished))
        let retainedImage = try verifiedTree(retention.destination, cancellation: .init())
        try #require(!FileManager().fileExists(atPath: f.source.path)
            && original.matches(retainedImage))
        let undone = await RecoverableFileOperations(journalDirectory: f.journal).undo(recordID: id)
        let restored = try verifiedTree(f.source, cancellation: .init())
        try #require(undone.result.disposition == .succeeded
            && original.matches(restored)
            && !FileManager().fileExists(atPath: target.path))
        complete = true
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MAC_EXPLORER_RUN_CROSS_VOLUME_TESTS"] == "1",
                   "Requires owned generated fixtures with genuinely different device identities."))
    func laterCrossVolumePublishedMarkEditRefusesSecondRewalk() async throws {
        let f = try MetadataFixture()
        var complete = false
        defer { if complete { do { try FileManager().removeItem(at: f.root) } catch { Issue.record("Owned host fixture cleanup refused.") } } }
        let temporary = try MetadataTemporaryRoot()
        defer { if complete { do { try temporary.remove() } catch { Issue.record("Owned destination fixture cleanup refused.") } } }
        try #require(try DirectoryAnchor(f.root).identity.device != temporary.identity.device)
        let original = try verifiedTree(f.source, cancellation: .init())
        let target = temporary.url.appendingPathComponent("source")
        let mark = MetadataPublicationMark(target: target, laterEditAfterRetaining: f.source)
        var hooks = RecoveryHooks()
        hooks.beforeExclusiveRename = { from, to in try mark.before(from, to) }
        hooks.afterRename = { mark.after() }
        let moved = await RecoverableFileOperations(journalDirectory: f.journal, hooks: hooks)
            .perform(.move(sources: [f.source], destinationDirectory: temporary.url))
        let refusedLaterChange = moved.result.items.contains { $0.status == .failed(.recoveryUncertain) }
        try #require(mark.succeeded && mark.changedLater && refusedLaterChange)
        let id = try #require(moved.recordID)
        let review = try #require(try OperationJournal(f.journal).inspectRecord(id))
        try #require(review.state == "needsReview" && review.steps.count == 2
            && review.steps[0].after != nil && review.steps[1].after != nil)
        let retained = try #require(mark.retainedURL)
        let changedPublished = try verifiedTree(target, cancellation: .init())
        try #require(review.steps[1].destination == retained
            && review.steps[0].after?.matches(changedPublished) == false)
        let retainedImage = try verifiedTree(retained, cancellation: .init())
        try #require(!FileManager().fileExists(atPath: f.source.path)
            && FileManager().fileExists(atPath: target.path)
            && original.matches(retainedImage))
        complete = true
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MAC_EXPLORER_RUN_CROSS_VOLUME_TESTS"] == "1",
                   "Requires owned generated fixtures with genuinely different device identities."))
    func interruptedCrossVolumePublicationKeepsOriginalAndUnacknowledgedImage() async throws {
        let f = try MetadataFixture()
        var complete = false
        defer { if complete { do { try FileManager().removeItem(at: f.root) } catch { Issue.record("Owned host fixture cleanup refused.") } } }
        let temporary = try MetadataTemporaryRoot()
        defer { if complete { do { try temporary.remove() } catch { Issue.record("Owned destination fixture cleanup refused.") } } }
        try #require(try DirectoryAnchor(f.root).identity.device != temporary.identity.device)
        let original = try verifiedTree(f.source, cancellation: .init())
        let target = temporary.url.appendingPathComponent("source")
        let mark = MetadataPublicationMark(target: target)
        var hooks = RecoveryHooks()
        hooks.beforeExclusiveRename = { from, to in try mark.before(from, to) }
        hooks.afterRename = { mark.after() }
        hooks.beforeSync = { url in if url == target { throw FileOperationFailure.ioFailure } }
        let moved = await RecoverableFileOperations(journalDirectory: f.journal, hooks: hooks)
            .perform(.move(sources: [f.source], destinationDirectory: temporary.url))
        let interrupted = moved.result.items.contains { $0.status == .failed(.ioFailure) }
        try #require(mark.succeeded && interrupted)
        let id = try #require(moved.recordID)
        let record = try #require(try OperationJournal(f.journal).inspectRecord(id))
        try #require(record.state == "needsReview" && record.steps.count == 1
            && record.steps[0].destination == target && record.steps[0].after == nil)
        let unchangedOriginal = try verifiedTree(f.source, cancellation: .init())
        try #require(original.matches(unchangedOriginal)
            && FileManager().fileExists(atPath: target.path))
        complete = true
    }

}


private struct MetadataTemporaryRoot {
    let url: URL
    let identity: EntrySnapshot
    let parentIdentity: EntrySnapshot
    let parentURL: URL
    let marker: Data
    let name: String
    private static func selectedParentURL() throws -> URL {
        guard let raw = ProcessInfo.processInfo.environment["MAC_EXPLORER_CROSS_VOLUME_TEST_ROOT"] else {
            return URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        }
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let repository = package.deletingLastPathComponent().deletingLastPathComponent()
        let base = repository.appendingPathComponent(".build/integrity-volumes", isDirectory: true)
        let prefix = base.path + "/"
        guard raw.hasPrefix(prefix) else { throw FileOperationFailure.invalidRequest }
        let components = raw.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard components.count == 2, components[1] == "mount",
              let jobID = UUID(uuidString: String(components[0]))?.uuidString,
              jobID == String(components[0]) else { throw FileOperationFailure.invalidRequest }
        let root = try DirectoryAnchor(base.appendingPathComponent(jobID, isDirectory: true), resolve: false)
        var rootStat = stat(), markerStat = stat()
        guard fstat(root.fd, &rootStat) == 0, rootStat.st_uid == geteuid(), rootStat.st_mode & 0o077 == 0,
              fstatat(root.fd, ".integrity-volume-owner-v1.json", &markerStat, AT_SYMLINK_NOFOLLOW) == 0,
              markerStat.st_mode & S_IFMT == S_IFREG, markerStat.st_uid == geteuid(),
              markerStat.st_nlink == 1, (1...1024).contains(markerStat.st_size),
              let owner = try JSONSerialization.jsonObject(with: OperationJournal.read(
                  name: ".integrity-volume-owner-v1.json", anchor: root)) as? [String: Any],
              owner.count == 3, owner["version"] as? Int == 1,
              owner["jobID"] as? String == jobID,
              owner["imageBytes"] as? Int == 512 * 1024 * 1024 else {
            throw FileOperationFailure.invalidRequest
        }
        let mount = try DirectoryAnchor(root.url.appendingPathComponent("mount", isDirectory: true), resolve: false)
        guard mount.identity.device != root.identity.device else { throw FileOperationFailure.invalidRequest }
        try root.validate(); try mount.validate()
        return mount.url
    }
    init() throws {
        let parent = try DirectoryAnchor(Self.selectedParentURL(), resolve: false)
        parentURL = parent.url
        parentIdentity = parent.identity
        name = "mac-explorer-metadata-" + UUID().uuidString
        url = parent.url.appendingPathComponent(name, isDirectory: true)
        marker = Data(("MacExplorer metadata fixture v1\n" + name).utf8)
        guard mkdirat(parent.fd, name, 0o700) == 0 else { throw posixFailure() }
        let root = try DirectoryAnchor(url, resolve: false)
        identity = root.identity
        let fd = openat(root.fd, ".owned-fixture", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixFailure() }; defer { close(fd) }
        guard marker.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) == marker.count, fsync(fd) == 0 else { throw posixFailure() }
        try syncDirectory(root); try syncDirectory(parent)
    }
    func remove() throws {
        guard url.deletingLastPathComponent() == parentURL,
              url.lastPathComponent == name else { throw FileOperationFailure.invalidRequest }
        let parent = try DirectoryAnchor(parentURL, resolve: false)
        let root = try DirectoryAnchor(url, resolve: false)
        guard root.identity.sameObject(as: identity), parent.identity.sameObject(as: parentIdentity),
              try OperationJournal.read(name: ".owned-fixture", anchor: root) == marker else { throw FileOperationFailure.sourceChanged }
        try root.validate(); try parent.validate()
        try FileManager().removeItem(at: url)
    }
}
