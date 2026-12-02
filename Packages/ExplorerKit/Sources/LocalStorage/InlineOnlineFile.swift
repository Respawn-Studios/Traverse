import Darwin
import ExplorerCore
import FileOperations
import Foundation

public struct InlineOnlineFile: Equatable, Sendable {
    public enum ICloudDownloadFailure: Error, Equatable, Sendable { case requestRejected, downloadFailed }
    public enum DownloadAction: Equatable, Sendable { case download, latestVersion }
    enum Availability: Equatable, Sendable {
        case requestable(DownloadAction), observe, finder

        var action: DownloadAction? {
            if case .requestable(let action) = self { return action }
            return nil
        }

        func matchingFileFlags(_ flags: UInt32) -> Self {
            if self == .requestable(.latestVersion), flags & UInt32(SF_DATALESS) != 0 {
                return .requestable(.download)
            }
            return self
        }
    }
    typealias ObservedStatus = (download: LocalCloudAvailability.Download, action: DownloadAction?)

    struct Observation {
        let download: LocalCloudAvailability.Download
        let file: AvailableFile?
        let request: InlineOnlineFile?

        init(_ download: LocalCloudAvailability.Download, file: AvailableFile? = nil, request: InlineOnlineFile? = nil) {
            self.download = download
            self.file = file
            self.request = request
        }
    }
    struct AvailableFile {
        let parent: DirectoryAnchor
        let identity: EntrySnapshot
        let entry: FileEntry

        fileprivate init(parent: DirectoryAnchor, identity: EntrySnapshot, entry: FileEntry) {
            self.parent = parent
            self.identity = identity
            self.entry = entry
        }

        func validate() throws {
            try parent.validate()
            let latest = try InlineOnlineFile.snapshot(named: entry.name, in: parent)
            guard EntrySnapshot(latest) == identity, latest.st_flags & UInt32(SF_DATALESS) == 0 else {
                throw LocalStorageError.unavailable
            }
        }
    }
    public var downloadAction: DownloadAction? { availability.action }
    public var canRequest: Bool { downloadAction != nil }
    public var isICloud: Bool { availability != .finder }

    @_spi(ApplicationOwnership)
    public func refersToSameICloudFile(as other: Self) -> Bool {
        isICloud && other.isICloud && url.path.utf8.elementsEqual(other.url.path.utf8)
            && directory.sameObject(as: other.directory) && file.sameObject(as: other.file)
            && iCloudFolder == other.iCloudFolder
    }

    @_spi(ApplicationOwnership)
    public var canPreviewOlderText: Bool {
        downloadAction == .latestVersion && fileFlags & UInt32(SF_DATALESS) == 0
            && (0...Int64(LocalTextPreviewCopySource.maximumBytes)).contains(fileByteCount)
    }

    private let availability: Availability
    private let url: URL
    private let directory: EntrySnapshot
    private let file: EntrySnapshot
    private let fileFlags: UInt32
    private let fileByteCount: Int64
    let iCloudFolder: CloudFolderObservation?

    private init(availability: Availability, url: URL, parent: DirectoryAnchor, observed: stat,
                 iCloudFolder: CloudFolderObservation? = nil) {
        self.availability = availability.matchingFileFlags(observed.st_flags)
        self.url = url
        directory = parent.identity
        file = EntrySnapshot(observed)
        fileFlags = observed.st_flags
        fileByteCount = observed.st_size
        self.iCloudFolder = iCloudFolder
    }

    static func iCloudRequest(at url: URL, in parent: DirectoryAnchor, observing value: stat,
                              item: LocalCloudAvailability.ICloudItem, isSyncPaused: Bool?) -> Self? {
        let availability = downloadAdmission(for: item, isSyncPaused: isSyncPaused)
        guard value.st_mode & S_IFMT == S_IFREG, availability.action != nil else { return nil }
        return Self(availability: availability, url: url, parent: parent, observed: value)
    }

    static func prepare(_ entry: FileEntry, inICloudDrive folder: CloudFolderObservation? = nil, check: () throws -> Void,
                        availability: (URL) throws -> Availability? = downloadAvailability) throws -> Self? {
        try check()
        let url = URL(fileURLWithPath: entry.url.path)
        let parent = try openParent(of: url, in: folder)
        guard parent.isOnLocalVolume else { return nil }
        let observed = try snapshot(named: url.lastPathComponent, in: parent)
        guard entry.matchesListedFile(observed),
              let state = try availability(url) else { return nil }
        let selection = Self(availability: state, url: url, parent: parent, observed: observed, iCloudFolder: folder)
        try check()
        try selection.validate(in: parent)
        return selection
    }

    @discardableResult
    func request(check: () throws -> Void, availability: (URL) throws -> Availability? = downloadAvailability,
                 start: (URL) throws -> Void = { try FileManager.default.startDownloadingUbiquitousItem(at: $0) }) throws -> Bool {
        guard canRequest else { throw LocalStorageError.unavailable }
        let (parent, state) = try withoutMaterialization {
            try check()
            let parent = try Self.openParent(of: url, in: iCloudFolder)
            try validate(in: parent)
            guard parent.isOnLocalVolume, let state = try availability(URL(fileURLWithPath: url.path)), state != .finder else {
                throw LocalStorageError.unavailable
            }
            try check()
            try validate(in: parent)
            return (parent, state)
        }
        defer { withExtendedLifetime(parent) {} }
        try check()
        guard state.matchingFileFlags(fileFlags) == self.availability else { return false }
        if iCloudFolder != nil { try withoutMaterialization { try validate(in: parent) } }
        try check()
        do { try start(url) }
        catch { throw ICloudDownloadFailure.requestRejected }
        return true
    }

    func observeAvailability(for entry: FileEntry, check: () throws -> Void,
                             readStatus: (URL, Bool, Bool) throws -> ObservedStatus = downloadStatus)
        throws -> Observation {
        try withoutMaterialization {
            try check()
            guard url.path.utf8.elementsEqual(entry.url.path.utf8) else { throw LocalStorageError.unavailable }
            let parent = try Self.openParent(of: url, in: iCloudFolder)
            let name = url.lastPathComponent
            let observed = try Self.snapshot(named: name, in: parent)
            let identity = EntrySnapshot(observed)
            guard parent.isOnLocalVolume, parent.identity.sameObject(as: directory), identity.sameObject(as: file) else {
                throw LocalStorageError.unavailable
            }
            // iCloud can report a download failure while the bytes remain
            // dataless. Read its result under the same metadata-only policy.
            let onlineOnly = observed.st_flags & UInt32(SF_DATALESS) != 0
            guard isICloud || !onlineOnly else { return Observation(.onlineOnly) }
            let status = Result { try readStatus(URL(fileURLWithPath: url.path), isICloud, onlineOnly) }
            try check()
            try iCloudFolder?.revalidate()
            try parent.validate()
            let latest = try Self.snapshot(named: name, in: parent)
            let latestIdentity = EntrySnapshot(latest)
            guard latestIdentity.sameObject(as: identity) else {
                throw LocalStorageError.unavailable
            }
            // macOS can update the same inode while this probe is running.
            guard identity == latestIdentity, latest.st_size >= 0, observed.st_flags == latest.st_flags else {
                return Observation(.unknown)
            }
            let (download, action): ObservedStatus
            switch status {
            case .success(let observation):
                (download, action) = observation
            case .failure(let error as CancellationError):
                throw error
            case .failure:
                // A provider can temporarily withhold URL metadata during
                // materialization. Keep polling the same item without opening it.
                return Observation(.unknown)
            }
            if download == .failed { throw ICloudDownloadFailure.downloadFailed }
            guard download == (isICloud ? .current : .localData) else {
                let request = action.map { Self(availability: .requestable($0), url: url, parent: parent,
                    observed: latest, iCloudFolder: iCloudFolder) }
                return Observation(download, request: request)
            }
            guard !onlineOnly else { return Observation(.onlineOnly) }
            func date(_ time: timespec) -> Date {
                Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000)
            }
            var listed = FileEntry(url: entry.url, name: name, kind: .file,
                byteCount: latest.st_size, modifiedAt: date(latest.st_mtimespec),
                createdAt: observedCreationDate(latest.st_birthtimespec), accessedAt: date(latest.st_atimespec))
            listed.listedIdentity = .init(latest)
            return Observation(download, file: .init(parent: parent, identity: latestIdentity, entry: listed))
        }
    }

    func readOlderText(for entry: FileEntry, check: () throws -> Void,
                       readStatus: (URL, Bool, Bool) throws -> ObservedStatus = downloadStatus) throws -> TextDocumentValue {
        guard canPreviewOlderText, entry.kind == .file, InlineFilePreview.isLocalURL(entry.url),
              url.path.utf8.elementsEqual(entry.url.path.utf8) else {
            throw LocalStorageError.unavailable
        }
        return try withoutMaterialization {
            try check()
            let parent = try Self.openParent(of: url, in: iCloudFolder)
            guard parent.isOnLocalVolume else { throw LocalStorageError.unavailable }
            func recheck() throws {
                try validate(in: parent)
                let status = try readStatus(URL(fileURLWithPath: url.path), true, false)
                try check()
                guard status.download == .olderCopy, status.action == .latestVersion else { throw LocalStorageError.unavailable }
                try validate(in: parent)
            }
            try recheck()
            let bytes = try LocalTextComparisonRead.fileBytes(at: url, within: parent,
                maximumBytes: LocalTextPreviewCopySource.maximumBytes, expecting: file, checkCancellation: check)
            let text = try TextDocumentValue.original(bytes)
            try recheck()
            return text
        }
    }

    private func validate(in parent: DirectoryAnchor) throws {
        try iCloudFolder?.revalidate()
        try parent.validate()
        let current = try Self.snapshot(named: url.lastPathComponent, in: parent)
        guard parent.identity.sameObject(as: directory),
              EntrySnapshot(current) == file, current.st_flags == fileFlags else {
            throw LocalStorageError.unavailable
        }
    }

    private static func openParent(of url: URL, in folder: CloudFolderObservation?) throws -> DirectoryAnchor {
        let directory = url.deletingLastPathComponent()
        guard let folder else { return try DirectoryAnchor(directory, resolve: false) }
        guard folder.isICloudDriveRoot, directory.path.utf8.elementsEqual(folder.url.path.utf8)
        else { throw LocalStorageError.unavailable }
        return try folder.openCurrentDirectory().current
    }

    private static func snapshot(named name: String, in parent: DirectoryAnchor) throws -> stat {
        var observed = stat()
        guard fstatat(parent.fd, name, &observed, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw LocalStorageError.unavailable
        }
        return observed
    }

    private static func fileResourceValues(at url: URL) throws -> URLResourceValues {
        try url.resourceValues(forKeys: LocalCloudAvailability.ICloudItem.downloadKeys.union([.isAliasFileKey, .isRegularFileKey]))
    }

    private static func downloadAvailability(at url: URL) throws -> Availability? {
        let values = try fileResourceValues(at: url)
        guard values.isAliasFile == false, values.isRegularFile == true else { return nil }
        guard let iCloud = LocalCloudAvailability.ICloudItem.read(from: values) else { return .finder }
        let isPaused = try? LocalCloudAvailability.ICloudSyncState.read(at: url)?.isPaused
        return downloadAdmission(for: iCloud, isSyncPaused: isPaused)
    }

    static func downloadAdmission(for item: LocalCloudAvailability.ICloudItem, isSyncPaused: Bool? = nil) -> Availability {
        guard isSyncPaused != true, item.downloadRequested == false,
              item.isDownloading == false, item.hasConflicts == false else { return .observe }
        switch item.status {
        case .notDownloaded: return .requestable(.download)
        case .downloaded: return .requestable(.latestVersion)
        default: return .observe
        }
    }

    private static func downloadStatus(at url: URL, iCloud: Bool, onlineOnly: Bool) throws -> ObservedStatus {
        let values = try fileResourceValues(at: url)
        let item = LocalCloudAvailability.ICloudItem.read(from: values)
        guard values.isAliasFile == false, values.isRegularFile == true, (item != nil) == iCloud else {
            throw LocalStorageError.unavailable
        }
        guard let item else { return (onlineOnly ? .onlineOnly : .localData, nil) }
        let download = item.summary(onlineOnly: onlineOnly).download
        guard [.onlineOnly, .olderCopy].contains(download) else { return (download, nil) }
        let isPaused = try? LocalCloudAvailability.ICloudSyncState.read(at: url)?.isPaused
        return (download, downloadAdmission(for: item, isSyncPaused: isPaused).action)
    }
}
