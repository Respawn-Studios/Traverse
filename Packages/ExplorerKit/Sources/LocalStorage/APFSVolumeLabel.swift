import Darwin
import Foundation

/// One label change on a checked mounted APFS image. Reads can use native
/// inventory, but the label write itself only receives a held directory.
@_spi(ApplicationOwnership)
public actor APFSVolumeLabel {
    public struct Plan: Sendable {
        public let selected: ManagedVolume
        public let name: String
        fileprivate let id: UUID
        fileprivate let expires: ContinuousClock.Instant
        fileprivate let source: APFSObservedVolume
        fileprivate let mount: LabelMount
    }

    public enum Outcome: Sendable {
        case renamed
        case unchanged
        case refused(APFSVolumeCreationFailure)
        case needsReview
    }

    private let inspector: any VolumeInspecting = VolumeLifecycle.shared
    private let inventory = APFSVolumeTool()
    private let worker = DispatchQueue(label: "Traverse.APFSVolumeLabel", qos: .utility)
    private var offer: UUID?
    private var busy = false

    public init() {}

    public func prepare(_ selected: ManagedVolume, name proposed: String) async throws -> Plan {
        guard !busy else { throw APFSVolumeCreationFailure.busy }
        busy = true
        offer = nil
        defer { busy = false }
        let name = try APFSVolumeCreation.validatedName(proposed)
        let cancellation = APFSVolumeTool.Cancellation()
        let (source, mount) = try await withTaskCancellationHandler {
            try await observe(selected, cancellation: cancellation)
        } onCancel: { cancellation.cancel() }
        try Self.checkName(name, in: source)
        try Task.checkCancellation()
        let id = UUID()
        offer = id
        return Plan(selected: selected, name: name, id: id, expires: .now + .seconds(60), source: source, mount: mount)
    }

    public func perform(_ plan: Plan, permitted: @escaping @Sendable () -> Bool) async -> Outcome {
        guard !busy else { return .refused(.busy) }
        guard offer == plan.id, .now < plan.expires else { return .refused(.changed) }
        offer = nil
        busy = true
        defer { busy = false }
        let cancellation = APFSVolumeTool.Cancellation()
        do {
            return try await withTaskCancellationHandler {
                let (current, mount) = try await observe(plan.selected, cancellation: cancellation)
                guard plan.source.container.sameIdentityAndMembers(as: current.container), mount == plan.mount else {
                    throw APFSVolumeCreationFailure.changed
                }
                try Self.checkName(plan.name, in: current)
                try Task.checkCancellation()
                return await withCheckedContinuation { reply in
                    worker.async {
                        reply.resume(returning: Self.rename(plan, permitted: {
                            permitted() && !cancellation.isCancelled && .now < plan.expires
                        }))
                    }
                }
            } onCancel: { cancellation.cancel() }
        } catch is CancellationError {
            return .refused(.cancelled)
        } catch {
            return .refused((error as? APFSVolumeCreationFailure) ?? .changed)
        }
    }

    private func observe(_ selected: ManagedVolume, cancellation: APFSVolumeTool.Cancellation) async throws
        -> (APFSObservedVolume, LabelMount) {
        // Disk Arbitration can omit DeviceInternal for a positively identified
        // image. The checked diskutil volume projection also requires false.
        guard selected.deviceKind == .diskImage, selected.isInternal != true else { throw APFSVolumeCreationFailure.unsupported }
        let source = try await APFSVolumeObservationReader.observe(selected, inspector: inspector, tool: inventory,
                                                                   cancellation: cancellation, diskImageOnly: true)
        guard let mountURL = source.info.mount else { throw APFSVolumeCreationFailure.changed }
        let mount: LabelMount = try await withCheckedThrowingContinuation { reply in
            worker.async {
                do {
                    let descriptor = try LabelMount.open(mountURL)
                    defer { close(descriptor) }
                    let observed = try LabelMount.observe(descriptor, for: source.info)
                    guard observed.url == mountURL, observed.root.device == selected.fileSystemID,
                          LabelMount.supportsRename(descriptor), LabelMount.name(descriptor)?.utf8.elementsEqual(source.info.name.utf8) == true
                    else { throw APFSVolumeCreationFailure.unsupported }
                    reply.resume(returning: observed)
                } catch { reply.resume(throwing: error) }
            }
        }
        guard !cancellation.isCancelled else { throw CancellationError() }
        return (source, mount)
    }

    private static func checkName(_ name: String, in source: APFSObservedVolume) throws {
        let key = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        guard name.utf8.elementsEqual(source.info.name.utf8) == false,
              !source.container.volumes.contains(where: { volume in
                  volume.uuid != source.info.uuid
                      && volume.name.folding(options: [.caseInsensitive, .diacriticInsensitive],
                                             locale: Locale(identifier: "en_US_POSIX")) == key
              }) else { throw APFSVolumeCreationFailure.nameConflict }
    }

    private static func rename(_ plan: Plan, permitted: () -> Bool) -> Outcome {
        guard permitted() else { return .refused(.cancelled) }
        let source = plan.source.info
        guard let descriptor = try? LabelMount.open(plan.mount.url) else { return .refused(.changed) }
        defer { close(descriptor) }
        guard (try? LabelMount.observe(descriptor, for: source)) == plan.mount,
              LabelMount.supportsRename(descriptor), LabelMount.name(descriptor)?.utf8.elementsEqual(source.name.utf8) == true
        else { return .refused(.changed) }

        let extent = MemoryLayout<attrreference_t>.size
        var reference = attrreference_t(attr_dataoffset: Int32(extent), attr_length: UInt32(plan.name.utf8.count + 1))
        var buffer = withUnsafeBytes(of: &reference, Array.init)
        buffer.append(contentsOf: plan.name.utf8)
        // XNU requires the name to end inside the submitted buffer.
        buffer.append(contentsOf: [0, 0, 0, 0, 0])
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.volattr = UInt32(ATTR_VOL_INFO) | UInt32(ATTR_VOL_NAME)
        guard permitted() else { return .refused(.cancelled) }
        let result = buffer.withUnsafeMutableBytes { fsetattrlist(descriptor, &attributes, $0.baseAddress, $0.count, 0) }
        if result == 0, fsync(descriptor) != 0 { return .needsReview }
        guard let after = try? LabelMount.observe(descriptor, for: source), after.sameVolume(as: plan.mount),
              let observed = LabelMount.name(descriptor),
              (try? LabelMount.observe(descriptor, for: source)) == after else { return .needsReview }
        if result == 0, observed.utf8.elementsEqual(plan.name.utf8) { return .renamed }
        if result != 0, after == plan.mount, observed.utf8.elementsEqual(source.name.utf8) { return .unchanged }
        return .needsReview
    }
}

fileprivate struct LabelMount: Equatable, Sendable {
    let url: URL
    let root: MountScopeObservation.Object
    let fileSystemID: Int32
    let fileSystemIDExtra: Int32

    func sameVolume(as other: Self) -> Bool {
        root == other.root && fileSystemID == other.fileSystemID && fileSystemIDExtra == other.fileSystemIDExtra
    }

    static func open(_ url: URL) throws -> Int32 {
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY) } ?? -1
        }
        guard descriptor >= 0 else { throw APFSVolumeCreationFailure.changed }
        return descriptor
    }

    static func observe(_ descriptor: Int32, for source: APFSVolumeObservation) throws -> Self {
        var mounted = statfs(), held = stat(), named = stat()
        guard fstat(descriptor, &held) == 0, held.st_mode & S_IFMT == S_IFDIR, held.st_uid == geteuid(),
              fstatfs(descriptor, &mounted) == 0, mounted.f_flags & UInt32(MNT_LOCAL) != 0,
              mounted.f_flags & UInt32(MNT_RDONLY) == 0,
              field(mounted.f_fstypename) == "apfs", field(mounted.f_mntfromname) == "/dev/" + source.device,
              (try? ConnectionWorkspaceVolumeIdentity.read(descriptor)) == source.uuid,
              let path = field(mounted.f_mntonname), path.hasPrefix("/"), path != "/",
              lstat(path, &named) == 0, MountScopeObservation.Object(named) == MountScopeObservation.Object(held)
        else { throw APFSVolumeCreationFailure.changed }
        return .init(url: URL(fileURLWithPath: path, isDirectory: true), root: .init(held),
                     fileSystemID: mounted.f_fsid.val.0, fileSystemIDExtra: mounted.f_fsid.val.1)
    }

    static func supportsRename(_ descriptor: Int32) -> Bool {
        withAttribute(descriptor, mask: UInt32(ATTR_VOL_CAPABILITIES), capacity: 56) { bytes, end in
            let interface = Int(VOL_CAPABILITIES_INTERFACES) * MemoryLayout<UInt32>.size
            let capability = 24 + interface
            let valid = capability + 4 * MemoryLayout<UInt32>.size
            let rename = UInt32(VOL_CAP_INT_VOL_RENAME)
            return end == 56 && bytes.loadUnaligned(fromByteOffset: capability, as: UInt32.self) & rename != 0
                && bytes.loadUnaligned(fromByteOffset: valid, as: UInt32.self) & rename != 0
        } ?? false
    }

    static func name(_ descriptor: Int32) -> String? {
        withAttribute(descriptor, mask: UInt32(ATTR_VOL_NAME), capacity: 32 + 1024) { bytes, end in
            guard end >= 32 else { return nil }
            let location = Int(bytes.loadUnaligned(fromByteOffset: 24, as: Int32.self))
            let length = Int(bytes.loadUnaligned(fromByteOffset: 28, as: UInt32.self))
            guard location >= 8, location <= end - 24, (2...1024).contains(length),
                  length <= end - 24 - location else { return nil }
            let value = bytes[(24 + location)..<(24 + location + length)]
            guard value.last == 0, !value.dropLast().contains(0) else { return nil }
            return String(bytes: value.dropLast(), encoding: .utf8)
        }
    }

    private static func withAttribute<T>(_ descriptor: Int32, mask: UInt32, capacity: Int,
                                         decode: (UnsafeRawBufferPointer, Int) -> T?) -> T? {
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS)
        attributes.volattr = UInt32(ATTR_VOL_INFO) | mask
        var data = [UInt8](repeating: 0, count: capacity)
        return data.withUnsafeMutableBytes { writable in
            guard fgetattrlist(descriptor, &attributes, writable.baseAddress, writable.count, 0) == 0 else { return nil }
            let bytes = UnsafeRawBufferPointer(writable)
            let length = Int(bytes.loadUnaligned(as: UInt32.self))
            let returned = bytes.loadUnaligned(fromByteOffset: 4, as: attribute_set_t.self)
            guard (24...capacity).contains(length), returned.commonattr == attributes.commonattr, returned.volattr == mask,
                  returned.dirattr == 0, returned.fileattr == 0, returned.forkattr == 0 else { return nil }
            return decode(bytes, length)
        }
    }

    private static func field<T>(_ value: T) -> String? {
        withUnsafeBytes(of: value) { String(bytes: $0.prefix(while: { $0 != 0 }), encoding: .utf8) }
    }
}
