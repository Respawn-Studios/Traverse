import Darwin
import Foundation

// Transient observations used only to validate an explicitly requested copy.
// No user-file metadata, contents, or symbolic-link targets are logged or persisted.
internal struct TreeNode: Equatable {
    let snapshot: EntrySnapshot
    let linkTarget: [UInt8]?
}

/// Internal fixture seam. Production always uses native copy without injection.
internal struct CopyFaultHooks: Sendable {
    var beforeNativeCopy: (@Sendable (_ sourceFD: Int32, _ destinationFD: Int32) throws -> Void)?
    var afterNativeCopy: (@Sendable (_ sourceFD: Int32, _ destinationFD: Int32) throws -> Void)?
    var afterSecurityReceipt: (@Sendable (_ sourceFD: Int32, _ destinationFD: Int32) throws -> Void)?
    var hasNativeCopyHooks: Bool { beforeNativeCopy != nil || afterNativeCopy != nil || afterSecurityReceipt != nil }
}

/// Only a vacant, strict ordinary Copy with an application-private stage supplies this.
internal struct PrivateDirectoryCopyClones {
    let source: OrdinaryCloudSource
    let stage: URL
    let didCloneFile: (@Sendable () -> Void)?

    func copyFile(sourceParent: Int32, name: String, destinationParent: Int32, destinationName: String,
                  relative: String, snapshot: EntrySnapshot, cancellation: OperationCancellation) throws -> NativeCopyReceipt? {
        guard !relative.isEmpty, supportsPrivateRegularClone(snapshot) else { return nil }
        let from = try DirectoryAnchor(source.root.appendingPathComponent(relative).deletingLastPathComponent(), resolve: false)
        let into = try DirectoryAnchor(stage.appendingPathComponent(relative).deletingLastPathComponent(), resolve: false)
        guard try EntrySnapshot(fd: sourceParent).sameObject(as: from.identity) else { throw FileOperationFailure.sourceChanged }
        guard try EntrySnapshot(fd: destinationParent).sameObject(as: into.identity) else { throw FileOperationFailure.destinationChanged }
        return try clonePrivateRegularCopy(from: from, name: name, expecting: snapshot,
            into: into, targetName: destinationName, relative: relative, cloud: source.access, cancellation: cancellation)
    }
}

internal func copyNode(sourceParent: Int32, sourceName: String, destinationParent: Int32,
                       destinationName: String, relative: String, originalDevice: dev_t,
                       cancellation: OperationCancellation, observations: inout [String: TreeNode], depth: Int = 0,
                       ordinarySource: OrdinaryCloudSource? = nil) throws {
    var optional: [String: TreeNode]? = observations
    defer { observations = optional ?? [:] }
    try copyNodeImpl(sourceParent: sourceParent, sourceName: sourceName, destinationParent: destinationParent,
        destinationName: destinationName, relative: relative, originalDevice: originalDevice,
        cancellation: cancellation, observations: &optional, depth: depth, budget: TraversalBudget(), onDataProgress: nil,
        faults: CopyFaultHooks(), nativeProfile: .ordinary, completed: nil, securityReceipt: nil,
        ordinarySource: ordinarySource, preferringSparseData: false, sparseDataExperiment: nil)
}

internal func copyVerifiedNode(sourceParent: Int32, sourceName: String, destinationParent: Int32,
                              destinationName: String, originalDevice: dev_t, cancellation: OperationCancellation,
                              onDataProgress: (@Sendable (Int64) -> Void)? = nil,
                              nativeProfile: NativeCopyProfile = .ordinary,
                              faults: CopyFaultHooks = CopyFaultHooks(),
                              completed: (@Sendable (String, EntrySnapshot) throws -> Void)? = nil,
                              securityReceipt: (@Sendable (NativeCopyReceipt) throws -> Void)? = nil,
                              ordinarySource: OrdinaryCloudSource? = nil,
                              preferringSparseData: Bool = false,
                              sparseDataExperiment: (@Sendable (Bool, OperationCancellation) -> Void)? = nil,
                              discardIncompleteRoot: ((Int32, EntrySnapshot) throws -> Void)? = nil,
                              matchingRoot: EntrySnapshot? = nil,
                              matchingSourceTree: [String: EntrySnapshot]? = nil,
                              privateDirectoryClones: PrivateDirectoryCopyClones? = nil) throws {
    var observations: [String: TreeNode]? = nil
    try copyNodeImpl(sourceParent: sourceParent, sourceName: sourceName, destinationParent: destinationParent,
        destinationName: destinationName, relative: "", originalDevice: originalDevice,
        cancellation: cancellation, observations: &observations, depth: 0, budget: TraversalBudget(), onDataProgress: onDataProgress,
        faults: faults, nativeProfile: nativeProfile, completed: completed, securityReceipt: securityReceipt,
        ordinarySource: ordinarySource, preferringSparseData: preferringSparseData, sparseDataExperiment: sparseDataExperiment,
        discardIncompleteRoot: discardIncompleteRoot, matchingRoot: matchingRoot, matchingSourceTree: matchingSourceTree,
        privateDirectoryClones: privateDirectoryClones)
}

private func copyNodeImpl(sourceParent: Int32, sourceName: String, destinationParent: Int32,
                         destinationName: String, relative: String, originalDevice: dev_t,
                         cancellation: OperationCancellation, observations: inout [String: TreeNode]?,
                         depth: Int, budget: TraversalBudget, onDataProgress: (@Sendable (Int64) -> Void)?,
                         faults: CopyFaultHooks, nativeProfile: NativeCopyProfile, completed: (@Sendable (String, EntrySnapshot) throws -> Void)?,
                         securityReceipt: (@Sendable (NativeCopyReceipt) throws -> Void)?,
                         ordinarySource: OrdinaryCloudSource?,
                         preferringSparseData: Bool,
                         sparseDataExperiment: (@Sendable (Bool, OperationCancellation) -> Void)?,
                         discardIncompleteRoot: ((Int32, EntrySnapshot) throws -> Void)? = nil,
                         matchingRoot: EntrySnapshot? = nil,
                         matchingSourceTree: [String: EntrySnapshot]? = nil,
                         privateDirectoryClones: PrivateDirectoryCopyClones? = nil) throws {
    try cancellation.check()
    let before = try EntrySnapshot(parent: sourceParent, name: sourceName)
    if let matchingRoot, before != matchingRoot { throw FileOperationFailure.sourceChanged }
    if let matchingSourceTree, matchingSourceTree[relative] != before { throw FileOperationFailure.sourceChanged }
    try budget.consume(before, depth: depth)
    cancellation.progress?.visit(relative: relative)
    guard before.device == originalDevice else { throw FileOperationFailure.unsupported }
    let type = before.type
    guard type == S_IFREG || type == S_IFDIR || type == S_IFLNK else { throw FileOperationFailure.unsupported }
    try ordinarySource?.requireEntry(parent: sourceParent, name: sourceName, relative: relative, matching: before)
    if let privateDirectoryClones,
       let cloned = try privateDirectoryClones.copyFile(sourceParent: sourceParent, name: sourceName,
           destinationParent: destinationParent, destinationName: destinationName, relative: relative,
           snapshot: before, cancellation: cancellation) {
        try securityReceipt?(cloned)
        try completed?(relative, cloned.destination)
        privateDirectoryClones.didCloneFile?()
        return
    }
    // O_SYMLINK opens the link itself; O_NOFOLLOW combined with it rejects links.
    if nativeProfile == .privateTextRevisionV1 { try preflightPrivateTextCopyEntry(parent: sourceParent, name: sourceName) }
    let flags = type == S_IFDIR ? O_RDONLY | O_DIRECTORY | O_NOFOLLOW
        : type == S_IFLNK ? O_RDONLY | O_SYMLINK : O_RDONLY | O_NOFOLLOW
    let source = openat(sourceParent, sourceName, flags | O_NONBLOCK | O_CLOEXEC)
    guard source >= 0 else { throw copyPOSIXFailure() }
    defer { close(source) }
    guard try EntrySnapshot(fd: source) == before else { throw FileOperationFailure.sourceChanged }
    if nativeProfile == .privateTextRevisionV1 {
        try validatePrivateTextCopySource(source, destinationParent: destinationParent, depth: depth, relative: relative)
    }
    var target: [UInt8]?
    if type == S_IFLNK { target = try linkBytes(parent: sourceParent, name: sourceName) }
    if observations != nil { observations?[relative] = TreeNode(snapshot: before, linkTarget: target) }

    let destination: Int32
    if type == S_IFDIR {
        guard mkdirat(destinationParent, destinationName, 0o700) == 0 else { throw copyPOSIXFailure() }
        destination = openat(destinationParent, destinationName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    } else if let target {
        let terminated = target.map { CChar(bitPattern: $0) } + [0]
        let result = terminated.withUnsafeBufferPointer { symlinkat($0.baseAddress!, destinationParent, destinationName) }
        guard result == 0 else { throw copyPOSIXFailure() }
        destination = openat(destinationParent, destinationName, O_RDONLY | O_SYMLINK | O_NONBLOCK | O_CLOEXEC)
    } else {
        destination = openat(destinationParent, destinationName, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    }
    guard destination >= 0 else { throw copyPOSIXFailure() }
    defer { close(destination) }
    let destinationCreated = try EntrySnapshot(fd: destination)
    guard destinationCreated.type == type else { throw FileOperationFailure.destinationChanged }

    if type == S_IFDIR {
        for child in try childNames(in: source, cancellation: cancellation, limit: budget.remaining) {
            let childRelative = relative.isEmpty ? child : relative + "/" + child
            try copyNodeImpl(sourceParent: source, sourceName: child, destinationParent: destination,
                         destinationName: child, relative: childRelative, originalDevice: originalDevice,
                         cancellation: cancellation, observations: &observations, depth: depth + 1, budget: budget,
                         onDataProgress: onDataProgress, faults: faults, nativeProfile: nativeProfile, completed: completed,
                         securityReceipt: securityReceipt, ordinarySource: ordinarySource,
                         preferringSparseData: false, sparseDataExperiment: nil, matchingSourceTree: matchingSourceTree,
                         privateDirectoryClones: privateDirectoryClones)
        }
    }
    let sourceSecurity: CopySecurity?
    let destinationSecurity: CopySecurity?
    do {
        try cancellation.check()
        try faults.beforeNativeCopy?(source, destination)
        var copyFlags = UInt32(type == S_IFREG ? COPYFILE_ALL : COPYFILE_METADATA)
        if preferringSparseData, type == S_IFREG, nativeProfile == .ordinary,
           destinationCreated.size == 0, destinationCreated.device == before.device {
            let requestsSparseData = try hasLargeInteriorHole(source, expecting: before)
            if requestsSparseData { copyFlags |= UInt32(COPYFILE_DATA_SPARSE) }
            sparseDataExperiment?(requestsSparseData, cancellation)
            try cancellation.check()
            guard try EntrySnapshot(fd: destination) == destinationCreated,
                  try EntrySnapshot(parent: destinationParent, name: destinationName) == destinationCreated else {
                throw FileOperationFailure.destinationChanged
            }
        }
        try ordinarySource?.requireEntry(parent: sourceParent, name: sourceName, relative: relative, matching: before)
        sourceSecurity = try securityReceipt.map { _ in try CopySecurity.read(source) }
        destinationSecurity = try securityReceipt.map { _ in try CopySecurity.read(destination) }
        try nativeCopy(from: source, to: destination, flags: copyFlags, cancellation: cancellation,
            logicalSize: type == S_IFREG ? before.size : 0, onDataProgress: onDataProgress)
    } catch {
        if let discardIncompleteRoot, relative.isEmpty, type == S_IFREG {
            switch operationStatus(error) {
            case .cancelled, .failed(.outOfSpace), .failed(.quotaExceeded):
                if (try? EntrySnapshot(fd: source)) == before,
                   (try? EntrySnapshot(parent: sourceParent, name: sourceName)) == before {
                    // The existing empty-area proof decides whether the refusal settled.
                    try? discardIncompleteRoot(destination, destinationCreated)
                }
            default: break
            }
        }
        throw error
    }
    try preserveCopiedDocumentTracking(source: source, destination: destination)
    if nativeProfile == .privateTextRevisionV1 {
        try preservePrivateTextCopyBirth(source: source, destination: destination, created: destinationCreated)
    }
    try faults.afterNativeCopy?(source, destination)
    let afterSourceSecurity = try securityReceipt.map { _ in try CopySecurity.read(source) }
    let afterDestinationSecurity = try securityReceipt.map { _ in try CopySecurity.read(destination) }
    let destinationOwnership = try securityReceipt.map { _ in try CopyOwnership.read(destination) }
    cancellation.progress?.advance(items: 1)
    guard try EntrySnapshot(fd: source) == before,
          try EntrySnapshot(parent: sourceParent, name: sourceName) == before else { throw FileOperationFailure.sourceChanged }
    if type == S_IFREG {
        guard try EntrySnapshot(fd: destination).size == before.size else { throw FileOperationFailure.ioFailure }
    }
    let copied = try EntrySnapshot(fd: destination)
    guard try EntrySnapshot(parent: destinationParent, name: destinationName).sameObject(as: copied) else {
        throw FileOperationFailure.destinationChanged
    }
    // The exclusively created descriptor remains open through this receipt. Only a
    // fully completed copy can supply receipts for every node, including its root.
    if let securityReceipt, let sourceSecurity, let destinationSecurity, let afterSourceSecurity, let afterDestinationSecurity, let destinationOwnership {
        try securityReceipt(NativeCopyReceipt(relative: relative, source: before, destination: copied,
            creation: .written(destinationCreated, destinationSecurity), destinationOwnership: destinationOwnership,
            sourceBefore: sourceSecurity,
            sourceAfter: afterSourceSecurity, destinationAfter: afterDestinationSecurity))
    }
    try faults.afterSecurityReceipt?(source, destination)
    try completed?(relative, copied)
}

/// Use a copy-on-write clone for a large, plain file in this job's private APFS area.
/// The caller still syncs, hashes and verifies the stage before any public rename.
internal func clonePrivateRegularCopy(from sourceParent: DirectoryAnchor, name: String, expecting original: EntrySnapshot,
                                      into area: DirectoryAnchor, targetName payload: String = "payload", relative: String = "",
                                      cloud: OrdinaryCloudAccess,
                                      cancellation: OperationCancellation) throws -> NativeCopyReceipt? {
    guard supportsPrivateRegularClone(original), original.device == area.device,
          let volume = try PersistentVolumeBinding.qualified(in: sourceParent),
          try PersistentVolumeBinding.qualified(in: area) == volume else { return nil }
    try validateName(name)
    try validateName(payload)
    try cancellation.check()
    try cloud.requireItem(in: sourceParent, name: name, matching: original)
    let source = openat(sourceParent.fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard source >= 0 else { throw copyPOSIXFailure() }
    defer { close(source) }

    var facts = stat(), destinationParent = stat()
    guard fstat(source, &facts) == 0, fstat(area.fd, &destinationParent) == 0 else { throw copyPOSIXFailure() }
    guard EntrySnapshot(facts) == original else { throw FileOperationFailure.sourceChanged }
    guard facts.st_uid == geteuid(), facts.st_nlink == 1, facts.st_flags == 0,
          destinationParent.st_uid == facts.st_uid, destinationParent.st_gid == facts.st_gid,
          destinationParent.st_mode & 0o7777 == 0o700, lacksExtendedACL(source), lacksExtendedACL(area.fd) else { return nil }
    let security = try CopySecurity.read(source)
    let sourceURL = sourceParent.url.appendingPathComponent(name)
    guard (try? security.requireOnlyProvenanceAttributes(on: source, allowProvenance: true)) != nil,
          let resources = try? sourceURL.resourceValues(forKeys: [.quarantinePropertiesKey]),
          resources.quarantineProperties?.isEmpty != false else { return nil }

    func requireSource() throws {
        try sourceParent.validate()
        guard try EntrySnapshot(fd: source) == original, try EntrySnapshot(parent: sourceParent.fd, name: name) == original,
              try CopySecurity.read(source) == security else { throw FileOperationFailure.sourceChanged }
    }
    try cloud.requireDirectory(area)
    try cloud.requireItem(in: sourceParent, name: name, matching: original)
    try requireSource()
    try requireAbsent(payload, in: area.fd)
    try cancellation.check()
    if fclonefileat(source, area.fd, payload, 0) != 0 {
        let error = errno
        if error == ENOTSUP || error == EOPNOTSUPP {
            try area.validate()
            try requireAbsent(payload, in: area.fd)
            try requireSource()
            return nil
        }
        throw copyPOSIXFailure(error)
    }
    let destination = openat(area.fd, payload, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard destination >= 0 else { throw copyPOSIXFailure() }
    defer { close(destination) }
    var copiedFacts = stat()
    guard fstat(destination, &copiedFacts) == 0 else { throw copyPOSIXFailure() }
    let copied = EntrySnapshot(copiedFacts)
    guard copied.type == S_IFREG, copied.device == original.device, copied.inode != original.inode,
          copied.size == original.size, copied.mode == original.mode, copiedFacts.st_nlink == 1,
          copiedFacts.st_uid == facts.st_uid, copiedFacts.st_gid == facts.st_gid,
          copiedFacts.st_flags == 0, lacksExtendedACL(destination) else { throw FileOperationFailure.copyMetadataMismatch }
    let installedSecurity = try CopySecurity.read(destination)
    try installedSecurity.requireOnlyProvenanceAttributes(on: destination, allowProvenance: true)
    guard installedSecurity == security,
          try area.url.appendingPathComponent(payload).resourceValues(forKeys: [.quarantinePropertiesKey])
              .quarantineProperties?.isEmpty != false else { throw FileOperationFailure.copyMetadataMismatch }
    try requireSource()
    try area.validate()
    guard try EntrySnapshot(fd: destination) == copied, try EntrySnapshot(parent: area.fd, name: payload) == copied else {
        throw FileOperationFailure.destinationChanged
    }
    cancellation.progress?.visit(relative: relative)
    cancellation.progress?.advance(bytes: original.size, items: 1)
    return NativeCopyReceipt(relative: relative, source: original, destination: copied, creation: .cloned,
        destinationOwnership: CopyOwnership(uid: copiedFacts.st_uid, gid: copiedFacts.st_gid),
        sourceBefore: security, sourceAfter: security, destinationAfter: installedSecurity)
}

private func supportsPrivateRegularClone(_ snapshot: EntrySnapshot) -> Bool {
    snapshot.type == S_IFREG && snapshot.size >= 8 * 1_024 * 1_024
        && (snapshot.mode & 0o7777 == 0o600 || snapshot.mode & 0o7777 == 0o644)
}

private func lacksExtendedACL(_ descriptor: Int32) -> Bool {
    errno = 0
    if let acl = acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED) {
        acl_free(UnsafeMutableRawPointer(acl))
        return false
    }
    return errno == ENOENT
}

/// Probe only the owned regular-file descriptor and restore the native copy's input offset.
/// Require a positive extent of at least 1 MiB before selecting sparse data copying.
private func hasLargeInteriorHole(_ source: Int32, expecting original: EntrySnapshot) throws -> Bool {
    let minimumHole: off_t = 1 << 20
    guard original.size > minimumHole else { return false }
    var facts = stat()
    guard fstat(source, &facts) == 0 else { throw copyPOSIXFailure() }
    guard EntrySnapshot(facts) == original else { throw FileOperationFailure.sourceChanged }
    guard facts.st_nlink == 1, facts.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0,
          lseek(source, 0, SEEK_CUR) == 0 else { return false }
    let firstHole = lseek(source, 0, SEEK_HOLE)
    let nextData = firstHole >= 0 && firstHole < original.size ? lseek(source, firstHole, SEEK_DATA) : -1
    guard lseek(source, 0, SEEK_SET) == 0 else { throw copyPOSIXFailure() }
    guard try EntrySnapshot(fd: source) == original else { throw FileOperationFailure.sourceChanged }
    return firstHole >= 0 && nextData > firstHole && nextData < original.size && nextData - firstHole >= minimumHole
}

internal func snapshotTree(parent: Int32, name: String, cancellation: OperationCancellation,
                           ordinarySource: OrdinaryCloudSource? = nil) throws -> [String: TreeNode] {
    var result: [String: TreeNode] = [:]
    let budget = TraversalBudget()
    let root = try EntrySnapshot(parent: parent, name: name)
    func visit(_ parent: Int32, _ name: String, _ relative: String, _ depth: Int) throws {
        try cancellation.check()
        let snapshot = try EntrySnapshot(parent: parent, name: name)
        try budget.consume(snapshot, depth: depth)
        guard snapshot.device == root.device else { throw FileOperationFailure.unsupported }
        try ordinarySource?.requireEntry(parent: parent, name: name, relative: relative, matching: snapshot)
        let target = snapshot.type == S_IFLNK ? try linkBytes(parent: parent, name: name) : nil
        result[relative] = TreeNode(snapshot: snapshot, linkTarget: target)
        if snapshot.isDirectory {
            let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw copyPOSIXFailure() }
            defer { close(fd) }
            guard try EntrySnapshot(fd: fd) == snapshot else { throw FileOperationFailure.sourceChanged }
            for child in try childNames(in: fd, cancellation: cancellation, limit: budget.remaining) {
                try visit(fd, child, relative.isEmpty ? child : relative + "/" + child, depth + 1)
            }
            guard try EntrySnapshot(fd: fd) == snapshot else { throw FileOperationFailure.sourceChanged }
        }
    }
    try visit(parent, name, "", 0)
    return result
}

internal func equivalentCopies(_ source: [String: TreeNode], _ destination: [String: TreeNode]) -> Bool {
    guard source.count == destination.count else { return false }
    return source.allSatisfy { key, original in
        guard let copied = destination[key], original.snapshot.type == copied.snapshot.type else { return false }
        if original.snapshot.type == S_IFREG && original.snapshot.size != copied.snapshot.size { return false }
        return original.linkTarget == copied.linkTarget
    }
}

internal func childNames(in fd: Int32, cancellation: OperationCancellation, limit: Int? = nil) throws -> [String] {
    try childNames(in: fd, limit: limit, checking: cancellation.check)
}

/// DirectoryAnchor grants search-only access. Enumeration uses a separate
/// readable descriptor for that same directory and checks it after listing.
package func checkedDirectoryNames(in anchor: DirectoryAnchor, limit: Int, checking: () throws -> Void) throws -> [String] {
    try checking()
    try anchor.validate()
    let descriptor = openat(anchor.fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { throw posixFailure() }
    defer { close(descriptor) }
    let before = try EntrySnapshot(fd: descriptor)
    guard before.sameObject(as: anchor.identity) else { throw FileOperationFailure.destinationChanged }
    let names = try childNames(in: descriptor, limit: limit, checking: checking)
    guard try EntrySnapshot(fd: descriptor) == before else { throw FileOperationFailure.destinationChanged }
    try anchor.validate()
    return names
}

private func childNames(in fd: Int32, limit: Int?, checking: () throws -> Void) throws -> [String] {
    let duplicated = dup(fd)
    guard duplicated >= 0 else { throw copyPOSIXFailure() }
    guard let directory = fdopendir(duplicated) else { close(duplicated); throw copyPOSIXFailure() }
    defer { closedir(directory) }
    // dup shares the directory offset; rewind before each independent traversal.
    rewinddir(directory)
    var names: [String] = []
    while true {
        try checking()
        errno = 0
        guard let entry = readdir(directory) else {
            guard errno == 0 else { throw copyPOSIXFailure() }
            break
        }
        let name: String? = withUnsafePointer(to: &entry.pointee.d_name) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(validatingCString: $0) }
        }
        guard let name else { throw FileOperationFailure.unsupported }
        if name != "." && name != ".." {
            if let limit, names.count >= limit { throw FileOperationFailure.unsupported }
            names.append(name)
        }
    }
    return names.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
}

internal func linkBytes(parent: Int32, name: String) throws -> [UInt8] {
    var bytes = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
    let capacity = bytes.count
    let count = bytes.withUnsafeMutableBufferPointer { readlinkat(parent, name, $0.baseAddress!, capacity) }
    guard count >= 0 else { throw copyPOSIXFailure() }
    guard count < capacity else { throw FileOperationFailure.unsupported }
    return bytes.prefix(count).map { UInt8(bitPattern: $0) }
}

private final class CopyProgressContext {
    let cancellation: OperationCancellation
    let logicalSize: Int64
    var completed: Int64 = 0
    var firstError: Int32?
    let onDataProgress: (@Sendable (Int64) -> Void)?
    init(_ cancellation: OperationCancellation, size: Int64, onDataProgress: (@Sendable (Int64) -> Void)?) {
        self.cancellation = cancellation; logicalSize = size; self.onDataProgress = onDataProgress
    }
    func observe(_ count: Int64) {
        let next = min(logicalSize, max(completed, count))
        cancellation.progress?.advance(bytes: next - completed); completed = next
    }
}

private func nativeCopy(from source: Int32, to destination: Int32, flags: UInt32, cancellation: OperationCancellation, logicalSize: Int64, onDataProgress: (@Sendable (Int64) -> Void)?) throws {
    guard let state = copyfile_state_alloc() else { throw FileOperationFailure.ioFailure }
    defer { copyfile_state_free(state) }
    let context = CopyProgressContext(cancellation, size: logicalSize, onDataProgress: onDataProgress)
    let callback: copyfile_callback_t = { what, stage, state, _, _, context in
        let callbackErrno = errno
        defer { errno = callbackErrno }
        guard let context else { return COPYFILE_QUIT }
        let value = Unmanaged<CopyProgressContext>.fromOpaque(context).takeUnretainedValue()
        // copyfile(3) defines errno at COPYFILE_ERR. There is no public STATE_ERR.
        // Preserve it before progress observers/state queries can alter thread errno.
        if stage == COPYFILE_ERR, value.firstError == nil, callbackErrno != 0 { value.firstError = callbackErrno }
        if what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS, let state {
            var copied: off_t = 0
            if copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied) == 0 {
                value.observe(Int64(copied)); value.onDataProgress?(Int64(copied))
            }
        }
        return value.cancellation.isCancelled || stage == COPYFILE_ERR ? COPYFILE_QUIT : COPYFILE_CONTINUE
    }
    let callbackPointer = unsafeBitCast(callback, to: UnsafeRawPointer.self)
    guard copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), callbackPointer) == 0,
          copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(context).toOpaque()) == 0 else {
        throw FileOperationFailure.ioFailure
    }
    let result = fcopyfile(source, destination, state, flags)
    let failure = errno
    try validateNativeCopyResult(result: result, error: failure, callbackError: context.firstError, cancellation: cancellation)
    context.observe(logicalSize)
}

internal func validateNativeCopyResult(result: Int32, error: Int32, callbackError: Int32?, cancellation: OperationCancellation) throws {
    if result != 0 {
        // Prefer the native call's concrete final error. Some metadata callbacks
        // precede the library assigning its final error (notably quarantine).
        // Recover callback errno only when QUIT replaced it with cancellation.
        let cause = (error == ECANCELED || error == 0) ? (callbackError ?? error) : error
        if cause == ECANCELED || cause == 0 { try cancellation.check() }
        throw posixFailure(cause)
    }
    try cancellation.check()
}

private func copyPOSIXFailure(_ code: Int32 = errno) -> FileOperationFailure { posixFailure(code) }
