import Darwin
import ExplorerCore
import Foundation

/// On-demand, descriptor-anchored metadata search. One worker and one active
/// session per instance; starting again cancels obsolete queued/running work.
/// No file-body descriptor, download, index, log, or persistence is created.
public final class LocalMetadataSearch: @unchecked Sendable {
    private let queue: OperationQueue
    private let activityGate: FileActivityGate?
    private let lock = NSLock()
    private var active: SearchSession?
    private var pending: Work?
    private var workerScheduled = false
    private let qualificationVisit: (@Sendable () -> Void)?

    private struct Work: Sendable {
        let request: SearchRequest
        let scope: SearchScope
        let state: SearchSessionState
        let lifetime: (any Sendable)?
        let cloudFolder: CloudSearchFolder?
    }

    public convenience init(activityGate: FileActivityGate? = nil) {
        self.init(activityGate: activityGate, checkpoint: nil)
    }
    private init(activityGate: FileActivityGate?, checkpoint: (@Sendable () -> Void)?) {
        self.activityGate = activityGate
        qualificationVisit = checkpoint
        queue = OperationQueue()
        queue.name = "MacExplorer.Search.Metadata"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
    }
    #if DEBUG
    /// Delays actual observation only. No result, authority or policy can be
    /// injected; the native qualifier still owns a bounded generated root.
    @_spi(Qualification) public convenience init(activityGate: FileActivityGate?, qualificationVisit: @escaping @Sendable () -> Void) {
        self.init(activityGate: activityGate, checkpoint: qualificationVisit)
    }
    #endif

    public func start(request: SearchRequest, scope: SearchScope, policy: SearchPolicy = SearchPolicy(),
                      retaining lifetime: (any Sendable)? = nil, matchingCloudFolder cloudFolder: CloudSearchFolder? = nil) -> SearchSession {
        lock.withLock {
            active?.cancel()
            let session = SearchSession(roots: [scope.root], policy: policy, source: .recursiveMetadata)
            active = session
            // Replace the sole waiting request, rather than adding one operation
            // per keystroke behind a potentially slow filesystem syscall.
            pending = Work(request: request, scope: scope, state: session.state, lifetime: lifetime, cloudFolder: cloudFolder)
            if !workerScheduled {
                workerScheduled = true
                queue.addOperation { [self] in drain() }
            }
            return session
        }
    }

    /// Cancels the current session and joins its actual reader before the
    /// owning view releases its last folder access or shuts down.
    public func cancelAndDrain() async {
        lock.withLock {
            active?.cancel()
            active = nil
            pending = nil
        }
        await withCheckedContinuation { continuation in
            queue.addBarrierBlock { continuation.resume() }
        }
    }

    private func drain() {
        while let work = lock.withLock({ () -> Work? in
            let work = pending
            pending = nil
            if work == nil { workerScheduled = false }
            return work
        }) {
            withExtendedLifetime(work.lifetime) {
                guard !work.state.isStopped else { return }
                do {
                    let activity = try activityGate?.begin()
                    defer { withExtendedLifetime(activity) {} }
                    try DatalessFilePolicy.withoutMaterialization {
                        Self.search(request: work.request, scope: work.scope, cloudFolder: work.cloudFolder,
                                    state: work.state, checkpoint: qualificationVisit)
                    }
                } catch { work.state.issue(work.scope.root, .unavailable); work.state.finish(.failed) }
            }
        }
    }

    private static func search(request: SearchRequest, scope: SearchScope, cloudFolder: CloudSearchFolder?,
                               state: SearchSessionState, checkpoint: (@Sendable () -> Void)?) {
        guard !MetadataObservation.isCredentialLocation(scope.root) else {
            state.issue(scope.root, .credentialLocation); state.finish(.failed); return
        }
        guard cloudFolder.map({ $0.directory.path.utf8.elementsEqual(scope.root.path.utf8) }) ?? true else {
            state.issue(scope.root, .changedDuringSearch); state.finish(.failed); return
        }
        let includesCloudMetadata = scope.includesKnownCloudMetadata || cloudFolder != nil
        let descriptor = MetadataObservation.openPermittedDirectory(scope.root, reporting: scope.root,
            includingKnownCloudMetadata: scope.includesKnownCloudMetadata, matchingCloudFolder: cloudFolder, state: state)
        guard descriptor >= 0 else {
            state.finish(.failed); return
        }
        defer { close(descriptor) }
        var rootStat = stat()
        guard fstat(descriptor, &rootStat) == 0 else {
            state.issue(scope.root, .unavailable); state.finish(.failed); return
        }
        if includesCloudMetadata {
            var filesystem = statfs()
            guard fstatfs(descriptor, &filesystem) == 0, filesystem.f_flags & UInt32(MNT_LOCAL) != 0 else {
                state.issue(scope.root, .unavailable); state.finish(.failed); return
            }
        }
        do {
            let values = try scope.root.resourceValues(forKeys: [.isPackageKey, .isUbiquitousItemKey])
            if values.isPackage == true { state.issue(scope.root, .package); state.finish(.failed); return }
            if (values.isUbiquitousItem == true && !includesCloudMetadata) || MetadataObservation.isDataless(rootStat) {
                state.issue(scope.root, .cloudItem); state.finish(.failed); return
            }
        } catch { state.issue(scope.root, .metadataUnavailable); state.finish(.failed); return }
        walk(descriptor, url: scope.root, depth: 0, rootDevice: rootStat.st_dev, scope: scope,
             inChosenCloudFolder: cloudFolder != nil, request: request, state: state, checkpoint: checkpoint)
        state.finish()
    }

    private static func walk(_ descriptor: Int32, url: URL, depth: Int, rootDevice: dev_t,
                             scope: SearchScope, inChosenCloudFolder: Bool, request: SearchRequest,
                             state: SearchSessionState, checkpoint: (@Sendable () -> Void)?) {
        guard !state.isStopped else { return }
        guard MetadataObservation.descriptorPath(descriptor) == url.path else {
            state.issue(url, .changedDuringSearch); return
        }
        let parentIdentity: ListedEntryIdentity?
        if inChosenCloudFolder {
            var observed = stat()
            guard fstat(descriptor, &observed) == 0,
                  observed.st_flags & UInt32(SF_FIRMLINK | SF_DATALESS) == 0 else {
                state.issue(url, .changedDuringSearch); return
            }
            parentIdentity = ListedEntryIdentity(observed)
        } else { parentIdentity = nil }
        let includesCloudMetadata = scope.includesKnownCloudMetadata || inChosenCloudFolder
        let copied = dup(descriptor)
        guard copied >= 0, let directory = fdopendir(copied) else {
            if copied >= 0 { close(copied) }
            state.issue(url, MetadataObservation.failure(errno)); return
        }
        defer { closedir(directory) }
        state.directory()
        while !state.isStopped {
            // Foundation metadata creates autoreleased URL/resource temporaries.
            // Bound them to one observation, including recursive entry lifetime;
            // published Swift values retain their normal strong ownership.
            let continueWalking = autoreleasepool { () -> Bool in
                // A renamed/replaced parent must not redirect subsequent observation.
                guard let actualParent = MetadataObservation.descriptorPath(descriptor),
                      actualParent == url.path || actualParent.caseInsensitiveCompare(url.path) == .orderedSame else {
                    state.issue(url, .changedDuringSearch); return false
                }
                errno = 0
                guard let item = readdir(directory) else {
                    if errno != 0 { state.issue(url, MetadataObservation.failure(errno)) }
                    return false
                }
                let name = withUnsafePointer(to: &item.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
                }
                if name == "." || name == ".." { return true }
                guard state.visit() else { return false }
                checkpoint?()
                guard !state.isStopped else { return false }
                let child = url.appendingPathComponent(name)
                guard scope.permits(child) else { state.issue(child, .excluded); return true }
                guard !MetadataObservation.isCredentialLocation(child) else { state.issue(child, .credentialLocation); return true }
                if !scope.showHidden && name.hasPrefix(".") { state.issue(child, .hidden); return true }
                var observed = stat()
                guard fstatat(descriptor, name, &observed, AT_SYMLINK_NOFOLLOW) == 0 else {
                    state.issue(child, MetadataObservation.failure(errno)); return true
                }
                if !scope.showHidden && observed.st_flags & UInt32(UF_HIDDEN) != 0 { state.issue(child, .hidden); return true }
                guard observed.st_dev == rootDevice else { state.issue(child, .nestedVolume); return true }
                if inChosenCloudFolder && observed.st_flags & UInt32(SF_FIRMLINK) != 0 {
                    state.issue(child, .excluded); return true
                }
                if MetadataObservation.isDataless(observed) {
                    if let entry = MetadataObservation.onlineOnlyFile(child, name: name, observed: observed,
                                                                      scope: scope, inChosenParent: parentIdentity) {
                        if request.matches(entry) { state.match(SearchMatch(entry: entry)) }
                    } else { state.issue(child, .cloudItem) }
                    return true
                }
                var kind = MetadataObservation.kind(observed)
                // Fast-path: skip expensive LaunchServices resourceValues + second fstatat
                // for regular files that cannot match the filename/size/date request.
                if kind == .file && request.finderTag == nil {
                    let preliminary = MetadataObservation.entry(child, name: name, kind: .file, observed: observed)
                    if !request.matches(preliminary) { return true }
                }
                var finderTags: [String] = []
                var finderTagItems: [FinderTagItem] = []
                if kind == .symbolicLink {
                    state.issue(child, .symbolicLink)
                } else {
                    do {
                        let values = try child.resourceValues(forKeys: [.isPackageKey, .isUbiquitousItemKey, .isHiddenKey, .tagNamesKey])
                        if values.isUbiquitousItem == true && !includesCloudMetadata {
                            state.issue(child, .cloudItem); return true
                        }
                        if !scope.showHidden && values.isHidden == true { state.issue(child, .hidden); return true }
                        if kind == .directory && values.isPackage == true { kind = .package }
                        if let tags = values.tagNames, !tags.isEmpty {
                            finderTags = tags
                            finderTagItems = FinderTagItem.readFromExtendedAttribute(at: child) ?? tags.map { FinderTagItem(name: $0) }
                        } else if request.finderTag != nil, let xattrItems = FinderTagItem.readFromExtendedAttribute(at: child), !xattrItems.isEmpty {
                            finderTagItems = xattrItems
                            finderTags = xattrItems.map(\.name)
                        }
                    } catch {
                        // Do not descend when package/provider boundaries are unknown.
                        state.issue(child, .metadataUnavailable); return true
                    }
                    var rechecked = stat()
                    guard fstatat(descriptor, name, &rechecked, AT_SYMLINK_NOFOLLOW) == 0,
                          MetadataObservation.sameObject(observed, rechecked) else {
                        state.issue(child, .changedDuringSearch); return true
                    }
                    guard !MetadataObservation.isDataless(rechecked) else {
                        state.issue(child, .changedDuringSearch); return true
                    }
                }
                var entry = MetadataObservation.entry(child, name: name, kind: kind, observed: observed,
                                                      finderTags: finderTags, finderTagItems: finderTagItems)
                if inChosenCloudFolder {
                    if kind == .directory { entry.recordListedIdentity(observed) }
                    entry.listedSearchParent = parentIdentity
                }
                if request.matches(entry) { state.match(SearchMatch(entry: entry)) }
                guard !state.isStopped else { return false }
                if kind == .package { state.issue(child, .package); return true }
                guard kind == .directory else { return true }
                guard depth < state.policy.maximumDepth else { state.issue(child, .depthLimit); return true }
                let childFD = openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard childFD >= 0 else { state.issue(child, MetadataObservation.failure(errno)); return true }
                var opened = stat()
                if fstat(childFD, &opened) == 0 && MetadataObservation.sameObject(observed, opened)
                    && !MetadataObservation.isDataless(opened) {
                    walk(childFD, url: child, depth: depth + 1, rootDevice: rootDevice, scope: scope,
                         inChosenCloudFolder: inChosenCloudFolder, request: request, state: state, checkpoint: checkpoint)
                } else { state.issue(child, .changedDuringSearch) }
                close(childFD)
                return true
            }
            if !continueWalking { return }
        }
    }
}

enum MetadataObservation {
    /// Deny known credential boundaries before asking for any metadata below them.
    static func isCredentialLocation(_ url: URL) -> Bool {
        AutomaticMetadataPolicy.excludes(url)
    }
    static func isDataless(_ value: stat) -> Bool { value.st_flags & UInt32(SF_DATALESS) != 0 }
    static func kind(_ value: stat) -> FileKind {
        switch value.st_mode & S_IFMT {
        case S_IFDIR: .directory
        case S_IFREG: .file
        case S_IFLNK: .symbolicLink
        default: .other
        }
    }
    static func sameObject(_ left: stat, _ right: stat) -> Bool {
        left.st_dev == right.st_dev && left.st_ino == right.st_ino && (left.st_mode & S_IFMT) == (right.st_mode & S_IFMT)
    }

    static func onlineOnlyFile(_ url: URL, name: String, observed: stat, scope: SearchScope,
                               inChosenParent parentIdentity: ListedEntryIdentity? = nil) -> FileEntry? {
        guard scope.includesKnownCloudMetadata || parentIdentity != nil, kind(observed) == .file,
              isDataless(observed), scope.permits(url) else { return nil }
        var match = entry(url, name: name, kind: .file, observed: observed)
        match.listedSearchParent = parentIdentity
        return match
    }
    static func entry(_ url: URL, name: String, kind: FileKind, observed: stat,
                      finderTags: [String] = [], finderTagItems: [FinderTagItem]? = nil) -> FileEntry {
        func date(_ time: timespec) -> Date {
            Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000)
        }
        let birth = observed.st_birthtimespec
        var entry = FileEntry(url: url, name: name, kind: kind,
                         byteCount: kind == .file || kind == .symbolicLink ? Int64(observed.st_size) : nil,
                         modifiedAt: date(observed.st_mtimespec),
                         createdAt: birth.tv_sec == 0 && birth.tv_nsec == 0 ? nil : date(birth),
                         accessedAt: date(observed.st_atimespec), isDataless: isDataless(observed),
                         finderTags: finderTags, finderTagItems: finderTagItems)
        if kind == .file { entry.recordListedIdentity(observed) }
        return entry
    }
    static func failure(_ code: Int32) -> SearchBoundary {
        switch code {
        case EACCES, EPERM: .denied
        case ELOOP: .symbolicLink
        case EDEADLK: .cloudItem
        default: .unavailable
        }
    }
    static func descriptorPath(_ descriptor: Int32) -> String? {
        var bytes = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH, &bytes) == 0 else { return nil }
        return String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
    /// Check each package/provider boundary before opening an ancestor, and
    /// bind every step to its no-follow descriptor observation.
    static func openPermittedDirectory(_ url: URL, reporting result: URL,
                                       includingKnownCloudMetadata: Bool = false, matchingCloudFolder: CloudSearchFolder? = nil,
                                       state: SearchSessionState) -> Int32 {
        var descriptor = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { state.issue(result, failure(errno)); return -1 }
        var path = URL(fileURLWithPath: "/", isDirectory: true)
        for component in url.standardizedFileURL.pathComponents.dropFirst() {
            guard !state.isStopped else { close(descriptor); return -1 }
            path.appendPathComponent(component, isDirectory: true)
            var observed = stat()
            guard fstatat(descriptor, component, &observed, AT_SYMLINK_NOFOLLOW) == 0 else {
                state.issue(result, failure(errno)); close(descriptor); return -1
            }
            if kind(observed) == .symbolicLink { state.issue(result, .symbolicLink); close(descriptor); return -1 }
            if isDataless(observed) { state.issue(result, .cloudItem); close(descriptor); return -1 }
            let chosen = matchingCloudFolder?.contains(path) == true
            let expected = matchingCloudFolder?.identity(at: path)
            if chosen && observed.st_flags & UInt32(SF_FIRMLINK) != 0
                || (expected.map { $0 != ListedEntryIdentity(observed) } ?? false) {
                state.issue(result, .changedDuringSearch); close(descriptor); return -1
            }
            do {
                let values = try path.resourceValues(forKeys: [.isPackageKey, .isUbiquitousItemKey])
                if values.isPackage == true { state.issue(result, .package); close(descriptor); return -1 }
                if values.isUbiquitousItem == true && !chosen && !(includingKnownCloudMetadata && KnownCloudLocation.contains(path)) {
                    state.issue(result, .cloudItem); close(descriptor); return -1
                }
            } catch { state.issue(result, .metadataUnavailable); close(descriptor); return -1 }
            let next = openat(descriptor, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let errorCode = errno
            close(descriptor)
            guard next >= 0 else { state.issue(result, failure(errorCode)); return -1 }
            var opened = stat()
            guard fstat(next, &opened) == 0, sameObject(observed, opened), !isDataless(opened), descriptorPath(next) == path.path,
                  expected.map({ $0 == ListedEntryIdentity(opened) }) ?? true else {
                state.issue(result, .changedDuringSearch); close(next); return -1
            }
            descriptor = next
        }
        return descriptor
    }
}
