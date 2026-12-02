import AppKit
import Combine
import Darwin
import ExplorerCore
import Foundation
import SwiftUI
@_spi(ApplicationOwnership) import LocalStorage
@_spi(ApplicationOwnership) import StorageAnalysis

private enum ICloudDownloadRemovalFeature {
    static let maximumItems = 8

    static var available: Bool {
        AppFeatureAvailability.policy.edition == .development && TraverseAccessPolicy.current == .localUser
    }
}

struct FilePropertyObservation: Identifiable, Sendable {
    struct Identity: Hashable, Sendable {
        let device: dev_t
        let inode: ino_t
        let birthSeconds: Int
        let birthNanoseconds: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            birthSeconds = info.st_birthtimespec.tv_sec
            birthNanoseconds = info.st_birthtimespec.tv_nsec
        }
    }

    let id: Int
    let url: URL
    let kind: String
    let byteCount: Int64?
    let createdAt: Date?
    let modifiedAt: Date?
    let accessedAt: Date?
    let mode: UInt16?
    let ownerID: UInt32?
    let groupID: UInt32?
    let isSymbolicLink: Bool
    let isDirectory: Bool
    let isImmutable: Bool?
    let isVolumeReadOnly: Bool?
    let failure: String?
    var volumeCapacity: PropertyVolumeCapacity?
    var allocatedByteCount: UInt64?
    var unsharedAllocationBytes: UInt64?
    var linkedNameCount: UInt64?
    var checksumSelection: LocalFileChecksumSelection?
    var cloudAvailability: LocalCloudAvailability?
    var cloudDownloadSelection: InlineOnlineFile?
    var cloudVersionSelection: ICloudVersionSelection?
    var cloudDownloadRemoval: ICloudDownloadRemoval?
    var identity: Identity?

    var name: String { url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent }
    var cloudCategory: FileSelectionCloudSummary.Category {
        cloudAvailability?.isExcludedFromSync == true ? .excluded : .init(cloudAvailability?.download)
    }
    var sizeDescription: String {
        if isDirectory { return "Not calculated (folder contents are not read)" }
        guard let byteCount else { return "Unavailable" }
        let size = FileSizeText.string(byteCount, includesActualByteCount: true)
        return isSymbolicLink ? size + " · link itself" : size
    }
    var allocatedSizeDescription: String {
        allocatedByteCount.map(Self.allocationDescription) ?? "Unavailable"
    }

    var unsharedAllocationDescription: String? {
        unsharedAllocationBytes.map(Self.allocationDescription)
    }

    static func allocationDescription(_ bytes: UInt64) -> String {
        guard let signed = Int64(exactly: bytes) else { return "\(bytes) bytes" }
        return FileSizeText.string(signed, includesActualByteCount: true)
    }

    var permissionDescription: String {
        guard let mode else { return "Unavailable" }
        var characters = Array("---------")
        for (index, mask) in [UInt16(0o400), 0o200, 0o100, 0o040, 0o020, 0o010, 0o004, 0o002, 0o001].enumerated() {
            if mode & mask != 0 { characters[index] = [Character("r"), "w", "x"][index % 3] }
        }
        if mode & 0o4000 != 0 { characters[2] = mode & 0o100 != 0 ? "s" : "S" }
        if mode & 0o2000 != 0 { characters[5] = mode & 0o010 != 0 ? "s" : "S" }
        if mode & 0o1000 != 0 { characters[8] = mode & 0o001 != 0 ? "t" : "T" }
        return "\(String(characters)) (\(String(format: "%04o", UInt32(mode))))"
    }

    var accessDescription: String {
        guard let mode, let isImmutable else { return "Unavailable" }
        var observations: [String] = []
        if isSymbolicLink { observations.append("Target permissions are not inspected") }
        else { observations.append(mode & 0o222 == 0 ? "No POSIX write bits" : "POSIX write bits present") }
        if isImmutable { observations.append("Immutable flag set") }
        switch isVolumeReadOnly {
        case true: observations.append("Volume is marked read only")
        case false: observations.append("Volume is not marked read only")
        case nil: observations.append("Volume access details unavailable")
        }
        return observations.joined(separator: " · ")
    }
}

typealias PropertyVolumeCapacity = VolumeInspection.Space

struct FilePropertiesReport: Sendable {
    static let maximumCloudRequestItems = 16
    static let maximumAllocationItems = 16
    let selectedCount: Int
    let observations: [FilePropertyObservation]
    var cloudSummary: FileSelectionCloudSummary?
    var omittedCount: Int { max(0, selectedCount - observations.count) }
    var unavailableCount: Int { observations.filter { $0.failure != nil }.count }
    var directoryCount: Int { observations.filter(\.isDirectory).count }
    var linkCount: Int { observations.filter(\.isSymbolicLink).count }

    /// A subtotal of inspected regular files. Folder contents and link targets are excluded.
    var regularFileBytes: Int64? {
        var total: Int64 = 0
        for item in observations where !item.isDirectory && !item.isSymbolicLink {
            guard let size = item.byteCount else { continue }
            let (sum, overflow) = total.addingReportingOverflow(size)
            if overflow { return nil }
            total = sum
        }
        return total
    }

    /// APFS reports this per object. Blocks shared by two selected files are
    /// still shared, so this is not a prediction of freed space.
    var unsharedSelectionBytes: UInt64? {
        guard (2...Self.maximumAllocationItems).contains(selectedCount), observations.count == selectedCount,
              let device = observations.first?.identity?.device else { return nil }
        var inodes = Set<ino_t>()
        var total: UInt64 = 0
        for item in observations {
            guard let amount = item.unsharedAllocationBytes, let identity = item.identity,
                  identity.device == device, inodes.insert(identity.inode).inserted else { return nil }
            let (sum, overflow) = total.addingReportingOverflow(amount)
            guard !overflow else { return nil }
            total = sum
        }
        return total
    }
}

struct FileSelectionCloudSummary: Sendable {
    enum Category: String, CaseIterable, Sendable {
        case onThisMac = "on this Mac"
        case onlineOnly = "online only"
        case pending = "queued or downloading"
        case older = "with older local data"
        case failed = "with download errors"
        case excluded = "excluded from sync"
        case unknown = "unknown or unavailable"

        init(_ state: LocalCloudAvailability.Download?) {
            switch state {
            case .localData, .current: self = .onThisMac
            case .onlineOnly: self = .onlineOnly
            case .requested, .downloading: self = .pending
            case .olderCopy: self = .older
            case .failed: self = .failed
            case .unknown, nil: self = .unknown
            }
        }

        var pickerTitle: String {
            switch self {
            case .onThisMac: "On This Mac"
            case .onlineOnly: "Online Only"
            case .pending: "Queued or Downloading"
            case .older: "Older Local Copy"
            case .failed: "Download Error"
            case .excluded: "Excluded from Sync"
            case .unknown: "Unknown or Unavailable"
            }
        }
    }

    private let totals: [Category: Int]

    init?(observations: [FilePropertyObservation], recognizedFolder: Bool) {
        guard recognizedFolder || observations.contains(where: { $0.cloudAvailability != nil }) else { return nil }
        var totals: [Category: Int] = [:]
        for item in observations { totals[item.cloudCategory, default: 0] += 1 }
        self.totals = totals
    }

    func count(_ category: Category) -> Int { totals[category, default: 0] }

    var description: String {
        Category.allCases.compactMap { category in
            let count = count(category)
            return count > 0 ? "\(count) \(category.rawValue)" : nil
        }.joined(separator: " · ")
    }
}

protocol FilePropertiesReading: Sendable {
    func read(_ urls: [URL]) async throws -> FilePropertiesReport
}

/// A small read-only adapter. POSIX metadata calls never open file bodies, recurse,
/// request thumbnails or download cloud content. At most two reads run concurrently.
final class FilePropertiesReader: FilePropertiesReading, @unchecked Sendable {
    static let maximumInspectedItems = 256
    private let queue: OperationQueue
    private let retainAccess: @MainActor @Sendable ([URL]) async -> (any Sendable)?

    static func allocatedBytes(blocks:Int64)->UInt64? {
        guard let blocks = UInt64(exactly:blocks) else {return nil}
        let (bytes,overflow) = blocks.multipliedReportingOverflow(by:512)
        return overflow ? nil : bytes
    }

    init(retainAccess: @escaping @MainActor @Sendable ([URL]) async -> (any Sendable)? = { _ in nil }) {
        self.retainAccess = retainAccess
        queue = OperationQueue()
        queue.name = "MacExplorer.PropertiesMetadata"
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
    }

    func read(_ urls: [URL]) async throws -> FilePropertiesReport {
        let requestedCount = urls.count
        let inspected = Array(urls.prefix(Self.maximumInspectedItems))
        try Task.checkCancellation()
        let accessToken = await retainAccess(inspected)
        try Task.checkCancellation()
        let cancellation = PropertiesReadCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Queued closures still run their cancellation check. Cancelling a
                // BlockOperation itself could strand its checked continuation.
                queue.addOperation {
                    // Keep security-scoped access alive until the actual worker exits,
                    // including when its consumer cancels or changes selection.
                    defer { withExtendedLifetime(accessToken) {} }
                    do {
                        try cancellation.check()
                        let activity = try ApplicationFileActivity.gate.begin()
                        defer { withExtendedLifetime(activity) {} }
                        let parent = requestedCount > 1 ? LocalPaneFileSelection.commonParent(of: inspected) : nil
                        let recognizedFolder = parent.map(KnownCloudLocation.contains) ?? false
                        // A small, explicitly inspected group can include native
                        // iCloud files at paths such as Desktop or Documents.
                        let observesCloud = recognizedFolder
                            || (parent != nil && requestedCount <= FilePropertiesReport.maximumCloudRequestItems)
                        let isSingle = requestedCount == 1
                        let offersDownloadRemoval = ICloudDownloadRemovalFeature.available
                            && (isSingle || parent != nil && requestedCount <= ICloudDownloadRemovalFeature.maximumItems)
                        let measuresAllocation = isSingle || (!recognizedFolder && parent != nil
                            && requestedCount <= FilePropertiesReport.maximumAllocationItems)
                        let observations = try LocalFileSystem.withoutMaterializingDatalessFiles {
                            try inspected.enumerated().map { index, url in
                                try cancellation.check()
                                return Self.observe(url, index: index, isSingleSelection: isSingle,
                                    observeCloud: observesCloud, checkDataless: parent != nil,
                                    measureAllocation: measuresAllocation, offersDownloadRemoval: offersDownloadRemoval)
                            }
                        }
                        try cancellation.check()
                        let summary = parent.flatMap { _ in
                            FileSelectionCloudSummary(observations: observations, recognizedFolder: recognizedFolder)
                        }
                        continuation.resume(returning: FilePropertiesReport(selectedCount: requestedCount,
                            observations: observations, cloudSummary: summary))
                    } catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: { cancellation.cancel() }
    }

    private static func observe(_ url: URL, index: Int, isSingleSelection: Bool,
                                observeCloud: Bool, checkDataless: Bool, measureAllocation: Bool,
                                offersDownloadRemoval: Bool) -> FilePropertyObservation {
        func unavailable(_ message: String) -> FilePropertyObservation {
            FilePropertyObservation(id: index, url: url, kind: "Unavailable", byteCount: nil,
                                    createdAt: nil, modifiedAt: nil, accessedAt: nil, mode: nil,
                                    ownerID: nil, groupID: nil, isSymbolicLink: false, isDirectory: false,
                                    isImmutable: nil, isVolumeReadOnly: nil, failure: message)
        }
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
              url.query == nil, url.fragment == nil, !url.path.utf8.contains(0) else {
            return unavailable("Only local file paths can be inspected.")
        }
        var info = stat()
        let result = url.withUnsafeFileSystemRepresentation { path in path.map { lstat($0, &info) } ?? -1 }
        guard result == 0 else {
            switch errno {
            case EACCES, EPERM: return unavailable("Access to this item was denied. Its metadata is unavailable.")
            case ENOENT, ENOTDIR: return unavailable("This item is no longer at the selected path.")
            case EDEADLK: return unavailable("Make this item’s containing folder available to read its metadata.")
            default: return unavailable("This item is unavailable. Check its connection and permissions.")
            }
        }
        let fileType = info.st_mode & S_IFMT
        let isLink = fileType == S_IFLNK
        let isDirectory = fileType == S_IFDIR
        let kind: String
        switch fileType {
        case S_IFDIR: kind = "Folder"
        case S_IFREG: kind = url.pathExtension.isEmpty ? "File" : "\(url.pathExtension.uppercased()) file"
        case S_IFLNK: kind = "Symbolic link"
        case S_IFIFO: kind = "Named pipe"
        case S_IFSOCK: kind = "Socket"
        case S_IFCHR: kind = "Character device"
        case S_IFBLK: kind = "Block device"
        default: kind = "Filesystem item"
        }
        // Observe the containing volume for a link; do not query its target.
        let volumePath = isLink ? url.deletingLastPathComponent() : url
        var volume = statfs()
        let volumeResult = volumePath.withUnsafeFileSystemRepresentation { path in path.map { statfs($0, &volume) } ?? -1 }
        let readOnly = volumeResult == 0 ? volume.f_flags & UInt32(MNT_RDONLY) != 0 : nil
        func date(_ value: timespec) -> Date {
            Date(timeIntervalSince1970: Double(value.tv_sec) + Double(value.tv_nsec) / 1_000_000_000)
        }
        var observation = FilePropertyObservation(
            id: index, url: url, kind: kind,
            byteCount: fileType == S_IFREG || isLink ? Int64(info.st_size) : nil,
            createdAt: info.st_birthtimespec.tv_sec == 0 && info.st_birthtimespec.tv_nsec == 0 ? nil : date(info.st_birthtimespec),
            modifiedAt: date(info.st_mtimespec), accessedAt: date(info.st_atimespec),
            mode: UInt16(info.st_mode & 0o7777), ownerID: info.st_uid, groupID: info.st_gid,
            isSymbolicLink: isLink, isDirectory: isDirectory,
            isImmutable: info.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) != 0,
            isVolumeReadOnly: readOnly, failure: nil
        )
        observation.identity = .init(info)
        if fileType == S_IFREG {
            observation.allocatedByteCount = allocatedBytes(blocks:info.st_blocks)
            observation.linkedNameCount = info.st_nlink>0 ? UInt64(info.st_nlink) : nil
            if isSingleSelection { observation.checksumSelection = .init(matching: url, observed: info) }
        }
        if isSingleSelection || observeCloud || (checkDataless && info.st_flags & UInt32(SF_DATALESS) != 0) {
            let cloud = LocalCloudAvailability.inspect(at: url, matching: info, includeSyncStatus: isSingleSelection,
                includeDownloadRemoval: offersDownloadRemoval)
            observation.cloudAvailability = cloud?.availability
            observation.cloudDownloadSelection = cloud?.downloadSelection
            observation.cloudVersionSelection = cloud?.versionSelection
            observation.cloudDownloadRemoval = cloud?.downloadRemoval
        }
        if measureAllocation, fileType == S_IFREG, let allocated = observation.allocatedByteCount,
           observation.cloudAvailability == nil, !KnownCloudLocation.contains(url) {
            observation.unsharedAllocationBytes = unsharedAllocation(at: url, matching: info, upTo: allocated)
        }
        if isDirectory, volumeResult == 0 {
            observation.volumeCapacity = .read(at: url, matching: info, filesystem: volume)
        }
        return observation
    }

    /// The selected-file observation runs under the metadata worker's
    /// no-materialization policy. Event-only access cannot read file contents.
    private static func unsharedAllocation(at url: URL, matching expected: stat, upTo allocated: UInt64) -> UInt64? {
        guard expected.st_nlink == 1, expected.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK | UF_COMPRESSED) == 0
        else { return nil }
        let identity = FilePropertyObservation.Identity(expected)
        func matches(_ file: stat) -> Bool {
            file.st_mode == expected.st_mode && file.st_flags == expected.st_flags
                && file.st_nlink == expected.st_nlink && file.st_size == expected.st_size
                && file.st_blocks == expected.st_blocks && FilePropertyObservation.Identity(file) == identity
                && file.st_mtimespec.tv_sec == expected.st_mtimespec.tv_sec
                && file.st_mtimespec.tv_nsec == expected.st_mtimespec.tv_nsec
                && file.st_ctimespec.tv_sec == expected.st_ctimespec.tv_sec
                && file.st_ctimespec.tv_nsec == expected.st_ctimespec.tv_nsec
        }
        return url.withUnsafeFileSystemRepresentation { path -> UInt64? in
            guard let path else { return nil }
            let descriptor = open(path, O_EVTONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard descriptor >= 0 else { return nil }
            defer { close(descriptor) }
            var current = stat(), filesystem = statfs()
            guard fstat(descriptor, &current) == 0, matches(current),
                  fstatfs(descriptor, &filesystem) == 0, filesystem.f_flags & UInt32(MNT_LOCAL) != 0,
                  withUnsafeBytes(of: filesystem.f_fstypename, { $0.prefix(while: { $0 != 0 }).elementsEqual("apfs".utf8) })
            else { return nil }

            var query = attrlist()
            query.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
            query.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS)
            query.forkattr = UInt32(ATTR_CMNEXT_PRIVATESIZE)
            let maskOffset = MemoryLayout<UInt32>.size
            let amountOffset = maskOffset + MemoryLayout<attribute_set_t>.size
            let length = amountOffset + MemoryLayout<off_t>.size
            var response = [UInt8](repeating: 0, count: length)
            let value = response.withUnsafeMutableBytes { bytes -> UInt64? in
                guard fgetattrlist(descriptor, &query, bytes.baseAddress, bytes.count, UInt32(FSOPT_ATTR_CMN_EXTENDED)) == 0,
                      bytes.loadUnaligned(as: UInt32.self) == UInt32(length) else { return nil }
                let returned = bytes.loadUnaligned(fromByteOffset: maskOffset, as: attribute_set_t.self)
                guard returned.commonattr == query.commonattr, returned.volattr == 0, returned.dirattr == 0,
                      returned.fileattr == 0, returned.forkattr == query.forkattr,
                      let privateBytes = UInt64(exactly: bytes.loadUnaligned(fromByteOffset: amountOffset, as: off_t.self)),
                      privateBytes <= allocated else { return nil }
                return privateBytes
            }
            guard let value, fstat(descriptor, &current) == 0, matches(current),
                  lstat(path, &current) == 0, matches(current) else { return nil }
            return value
        }
    }
}

private final class PropertiesReadCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.withLock { cancelled = true } }
    func check() throws { if lock.withLock({ cancelled }) { throw CancellationError() } }
}

@MainActor
final class FilePropertiesModel: ObservableObject {
    enum ChecksumState: Equatable { case idle, calculating, stopping, calculated(String), unavailable }
    enum CloudVersionState: Equatable { case idle, checking, stopping, reported(ICloudVersionReport), unavailable }
    enum OnlineVersionState: Equatable { case idle, checking, stopping, reported(ICloudOnlineVersionReport), unavailable }
    struct CloudFileCheck {
        let entry: FileEntry
        let folder: CloudFolderObservation
    }
    struct DiskImageSource: Identifiable {
        let id = UUID()
        let entry: FileEntry
        let excludedCloudRoots: [URL]

        var isVHDX: Bool { VHDXDiskImage.supports(entry) }
        static func supports(_ file: FileEntry) -> Bool { RawDiskImageLayout.supports(file) || VHDXDiskImage.supports(file) }
    }
    private struct CloudDownloadCandidate {
        let url: URL
        let selection: InlineOnlineFile
        let identity: FilePropertyObservation.Identity
    }
    fileprivate struct CloudRemovalCandidate {
        let selection: ICloudDownloadRemoval
        let identity: FilePropertyObservation.Identity
        let url: URL
    }
    struct CloudRemovalReview {
        fileprivate let candidates: [CloudRemovalCandidate]
        fileprivate let revision: UUID
        var count: Int { candidates.count }
    }

    @Published private(set) var urls: [URL] = []
    @Published private(set) var report: FilePropertiesReport?
    @Published private(set) var cloudFile: CloudFileCheck?
    @Published private(set) var diskImageSource: DiskImageSource?
    @Published private(set) var cloudFileAvailability: LocalCloudAvailability?
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var isCheckingAvailability = false
    @Published private(set) var isWatchingDownloads = false
    @Published private(set) var availabilityCheckFailed = false
    @Published private(set) var isSubmittingCloudDownloads = false
    @Published private(set) var cloudDownloadFeedback: String?
    @Published private(set) var isRemovingCloudDownload = false
    @Published private(set) var cloudRemovalFeedback: String?
    @Published private(set) var cloudVersions: CloudVersionState = .idle
    @Published private(set) var onlineCloudVersions: OnlineVersionState = .idle
    @Published private(set) var checksum: ChecksumState = .idle
    @Published var selectedObservationID = 0 {
        didSet {
            if oldValue != selectedObservationID {
                retireCloudFinderReveal()
                pendingFinderReturn = nil
                retireVersionCheck()
            }
        }
    }
    @Published private(set) var inspectionCloudFilter: FileSelectionCloudSummary.Category?
    @Published private(set) var checksFolderAvailability = false
    @Published private(set) var analysisValue: FolderSummaryValue?
    @Published private(set) var attribution: AnalysisAttributionReport?
    @Published private(set) var startupAccounting: StartupStorageAccounting?
    @Published private(set) var canAnalyzeStartupData = false
    @Published var includeApplicationData = false
    @Published var rememberAnalysisScope = false
    private weak var settings: BrowserSettings?
    var allowsDetailMotion: Bool { settings?.motion.allows(.pages) ?? true }
    var detailMotionMode: BrowserMotionMode { settings?.motion.mode ?? .full }
    private var scopePreferenceSubscription: AnyCancellable?
    @Published private(set) var analysisMetadataPolicy: AnalysisMetadataPolicy?
    private var displayedAnalysisPolicy: AnalysisMetadataPolicy?
    private var opensFullAnalysisAfterRestore = false
    private let analysisOwner = UUID()
    let chartDrill = StorageBreakdownChartModel()
    private var recordedQueries: RecordedAnalysisQueries?
    private let analysisAccess: @MainActor ([URL]) async -> (any Sendable)?
    private let diskImageVerificationDirectory: URL?
    var hasAPFSVerificationStorage: Bool { diskImageVerificationDirectory != nil }
    private let reader: any FilePropertiesReading
    private let fileSystem: LocalFileSystem
    private var loadTask: Task<Void, Never>?
    private var checksumTask: Task<Void, Never>?
    private var cloudDownloadTask: Task<Void, Never>?
    private var cloudVersionTask: Task<Void, Never>?
    private var cloudRemovalTask: Task<Void, Never>?
    private var requestedCloudRemovals: [URL: FilePropertyObservation.Identity] = [:]
    private let permitsCloudDownloadRemoval: @MainActor () -> Bool
    #if DEBUG
    var cloudRemovalForVerification: ((ICloudDownloadRemoval) async throws -> ICloudDownloadRemoval.Outcome)?
    #endif
    private var requestedCloudDownloads: [URL: FilePropertyObservation.Identity] = [:]
    private var onCloudAvailabilityChanged: ((Set<URL>) -> Void)?
    private var metadataRevision = UUID()
    private var revision = UUID()
    private struct CloudFinderItem: Equatable {
        let url: URL
        let identity: FilePropertyObservation.Identity
    }
    private var cloudFinderRevision = UUID()
    private var pendingFinderReturn: CloudFinderItem?
    let copyPaths: ([URL]) -> Void
    let copyText: ((String) -> Void)?
    private let revealInFinder: ((URL) -> Bool)?

    init(reader: any FilePropertiesReading = FilePropertiesReader(),
         analysisAccess: @escaping @MainActor ([URL]) async -> (any Sendable)? = { _ in nil },
         fileSystem: LocalFileSystem = .init(activityGate: ApplicationFileActivity.gate),
         settings: BrowserSettings? = nil,
         diskImageVerificationDirectory: URL? = nil,
         copyText: ((String) -> Void)? = nil,
         revealInFinder: ((URL) -> Bool)? = nil,
         permitsCloudDownloadRemoval: @escaping @MainActor () -> Bool = { false },
         copyPaths: @escaping ([URL]) -> Void) {
        self.reader = reader
        self.analysisAccess = analysisAccess
        self.settings = settings
        self.diskImageVerificationDirectory = diskImageVerificationDirectory
        self.fileSystem = fileSystem
        self.copyText = copyText
        self.revealInFinder = revealInFinder
        self.permitsCloudDownloadRemoval = permitsCloudDownloadRemoval
        self.copyPaths = copyPaths
        if let settings {
            scopePreferenceSubscription = Publishers.CombineLatest(settings.$analysisIncludesApplicationDataByDefault, settings.$analysisLocationChoices)
                .dropFirst().receive(on: RunLoop.main).sink { [weak self, weak settings] _ in
                    guard let self, let settings, self.urls.count == 1, let root = self.urls.first else { return }
                    self.includeApplicationData = settings.analysisPolicy(for: root) == .applicationData
                    self.rememberAnalysisScope = settings.hasAnalysisChoice(for: root)
                }
        }
    }

    deinit {
        loadTask?.cancel(); checksumTask?.cancel(); cloudDownloadTask?.cancel(); cloudVersionTask?.cancel(); cloudRemovalTask?.cancel()
    }

    func update(urls: [URL], checkingFolderAvailability: Bool = false, cloudFile: CloudFileCheck? = nil, diskImage: DiskImageSource? = nil,
                onCloudAvailabilityChanged: ((Set<URL>) -> Void)? = nil) {
        cancel()
        self.urls = urls
        checksFolderAvailability = checkingFolderAvailability && urls.count == 1
        self.cloudFile = cloudFile
        if let diskImage, cloudFile == nil, urls == [diskImage.entry.url], DiskImageSource.supports(diskImage.entry) {
            diskImageSource = .init(entry: diskImage.entry, excludedCloudRoots: diskImage.excludedCloudRoots)
        }
        self.onCloudAvailabilityChanged = onCloudAvailabilityChanged
        report = nil
        errorMessage = nil
        selectedObservationID = 0
        inspectionCloudFilter = nil
        resetAnalysisPresentation()
        if urls.count == 1, let root = urls.first {
            includeApplicationData = settings?.analysisPolicy(for: root) == .applicationData
            rememberAnalysisScope = settings?.hasAnalysisChoice(for: root) == true
        }
        guard !urls.isEmpty else { return }
        loadMetadata(checkingAvailability: false)
    }

    func retryMetadata() {
        update(urls: urls, checkingFolderAvailability: checksFolderAvailability, cloudFile: cloudFile,
               diskImage: diskImageSource, onCloudAvailabilityChanged: onCloudAvailabilityChanged)
    }

    func readDiskImage(_ source: DiskImageSource) async throws -> RawDiskImageLayout {
        try await withDiskImageAccess(source) { access in
            try await RawDiskImageLayout.inspect(source.entry, excluding: source.excludedCloudRoots, retaining: access)
        }
    }

    func readVHDX(_ source: DiskImageSource) async throws -> VHDXDiskImage {
        try await withDiskImageAccess(source) { access in
            try await VHDXDiskImage.inspect(source.entry, excluding: source.excludedCloudRoots, retaining: access)
        }
    }

    func readVHDXLayout(_ source: DiskImageSource, metadata: VHDXDiskImage) async throws -> RawDiskImageLayout {
        try await withDiskImageAccess(source) { access in
            try await metadata.inspectGuestLayout(source.entry, excluding: source.excludedCloudRoots, retaining: access)
        }
    }

    func verifyAPFS(_ source: DiskImageSource, layout: RawDiskImageLayout, partition: Int?, vhdx: VHDXDiskImage?) async throws -> Bool {
        try await withDiskImageAccess(source) { access in
            if partition != nil || layout.imageFormat != .raw || vhdx != nil, let diskImageVerificationDirectory {
                try await PrivateStateDirectory(directory: diskImageVerificationDirectory).prepare()
            }
            return try await layout.verifyAPFSImage(source.entry, partitionID: partition,
                scratchDirectory: diskImageVerificationDirectory, observingVHDX: vhdx,
                excluding: source.excludedCloudRoots, retaining: access)
        }
    }

    private func withDiskImageAccess<Result>(_ source: DiskImageSource,
        read: @MainActor ((any Sendable)?) async throws -> Result) async throws -> Result {
        guard diskImageSource?.id == source.id, let observation = selectedObservation,
              observation.url == source.entry.url, observation.failure == nil else {
            throw RawDiskImageLayout.Failure.changed
        }
        let activity = try ApplicationFileActivity.beginOperation()
        defer { withExtendedLifetime(activity) {} }
        let access = await analysisAccess([source.entry.url])
        try Task.checkCancellation()
        guard diskImageSource?.id == source.id else { throw RawDiskImageLayout.Failure.changed }
        let result = try await read(access)
        guard diskImageSource?.id == source.id else { throw RawDiskImageLayout.Failure.changed }
        return result
    }

    var showsAvailabilityCheck: Bool {
        if cloudFile != nil { return !isLoading && errorMessage == nil }
        guard let report else { return false }
        if report.cloudSummary != nil { return true }
        if report.selectedCount == 1, let item = report.observations.first {
            return item.cloudAvailability != nil || KnownCloudLocation.contains(item.url) || showsUnreportedFolderAvailability
        }
        return false
    }

    var showsUnreportedFolderAvailability: Bool {
        checksFolderAvailability && selectedObservation?.isDirectory == true && selectedObservation?.cloudAvailability == nil
    }

    var canCheckAvailability: Bool {
        showsAvailabilityCheck && loadTask == nil && checksumTask == nil && cloudDownloadTask == nil
            && cloudVersionTask == nil && cloudRemovalTask == nil
    }

    var cloudRemovalReview: CloudRemovalReview? {
        guard ICloudDownloadRemovalFeature.available, permitsCloudDownloadRemoval(),
              let report, report.selectedCount == urls.count,
              (1...ICloudDownloadRemovalFeature.maximumItems).contains(urls.count),
              report.observations.count == urls.count,
              urls.count == 1 || report.cloudSummary != nil && LocalPaneFileSelection.commonParent(of: urls) != nil
        else { return nil }
        var seen = Set<FilePropertyObservation.Identity>()
        let candidates = report.observations.compactMap { item -> CloudRemovalCandidate? in
            guard let selection = item.cloudDownloadRemoval, selection.url.path.utf8.elementsEqual(item.url.path.utf8),
                  item.cloudAvailability?.isICloud == true, let identity = item.identity,
                  requestedCloudRemovals[item.url] != identity, seen.insert(identity).inserted else { return nil }
            return .init(selection: selection, identity: identity, url: item.url)
        }
        guard candidates.map(\.url) == urls else { return nil }
        return .init(candidates: candidates, revision: metadataRevision)
    }

    var canRemoveCloudDownload: Bool {
        cloudRemovalReview != nil && canCheckAvailability && !ApplicationFileActivity.gate.isClosed
    }

    func removeCloudDownloads(_ review: CloudRemovalReview) {
        guard review.revision == metadataRevision, canRemoveCloudDownload, let fresh = cloudRemovalReview,
              fresh.count == review.count, zip(fresh.candidates, review.candidates).allSatisfy({ current, reviewed in
                  current.selection === reviewed.selection
              }) else { return }
        let ticket = metadataRevision
        isRemovingCloudDownload = true
        cloudRemovalFeedback = nil
        checksum = .idle
        cloudRemovalTask = Task { [weak self, analysisAccess, fileSystem] in
            var accepted = 0, skipped = 0, unconfirmed = 0, unavailable = 0
            defer {
                self?.cloudRemovalTask = nil
                if let self, metadataRevision == ticket {
                    isRemovingCloudDownload = false
                    let attempted = accepted + skipped + unconfirmed + unavailable
                    cloudRemovalFeedback = Self.removalFeedback(total: fresh.count, accepted: accepted, skipped: skipped,
                        unconfirmed: unconfirmed, unavailable: unavailable)
                    if attempted > 0 && !Task.isCancelled { checkAvailability() }
                }
            }
            let access = await analysisAccess(fresh.candidates.map(\.url))
            for candidate in fresh.candidates {
                guard let self, metadataRevision == ticket, permitsCloudDownloadRemoval(), !Task.isCancelled,
                      !ApplicationFileActivity.gate.isClosed else { break }
                do {
                    let result: ICloudDownloadRemoval.Outcome
                    #if DEBUG
                    if let verify = cloudRemovalForVerification { result = try await verify(candidate.selection) }
                    else { result = try await fileSystem.removeICloudDownload(candidate.selection, retaining: access) }
                    #else
                    result = try await fileSystem.removeICloudDownload(candidate.selection, retaining: access)
                    #endif
                    guard metadataRevision == ticket else { break }
                    switch result {
                    case .requested:
                        requestedCloudRemovals[candidate.url] = candidate.identity
                        accepted += 1
                    case .unconfirmed:
                        requestedCloudRemovals[candidate.url] = candidate.identity
                        unconfirmed += 1
                    case .noLongerEligible:
                        skipped += 1
                    }
                } catch is CancellationError { break }
                catch { unavailable += 1 }
            }
        }
    }

    func stopCloudRemovals() { cloudRemovalTask?.cancel() }

    private static func removalFeedback(total: Int, accepted: Int, skipped: Int, unconfirmed: Int, unavailable: Int) -> String {
        if total == 1 {
            if accepted == 1 { return "macOS accepted the removal request." }
            if skipped == 1 { return "The file or its sync status changed. Check availability before trying again." }
            if unconfirmed == 1 { return "macOS didn’t confirm the removal. Check availability." }
            if unavailable == 1 { return "The local download couldn’t be checked." }
            return "No removal request sent."
        }
        let remaining = total - accepted - skipped - unconfirmed - unavailable
        var parts = [accepted == 1 ? "1 removal request accepted" : "\(accepted.formatted()) removal requests accepted"]
        if skipped > 0 { parts.append("\(skipped.formatted()) skipped after recheck") }
        if unconfirmed > 0 { parts.append("\(unconfirmed.formatted()) unconfirmed") }
        if unavailable > 0 { parts.append("\(unavailable.formatted()) couldn’t be checked") }
        if remaining > 0 { parts.append("\(remaining.formatted()) not requested") }
        return parts.joined(separator: " · ")
    }

    var canCheckICloudVersions: Bool {
        urls.count == 1 && selectedObservation?.cloudVersionSelection != nil && canCheckAvailability
            && !ApplicationFileActivity.gate.isClosed
    }

    var showsOnlineICloudHistory: Bool {
        guard selectedObservation?.cloudVersionSelection?.canCheckOnlineHistory == true,
              case .reported(.reported(_, _, _, false, _)) = cloudVersions else { return false }
        return true
    }

    var canCheckOnlineICloudHistory: Bool { showsOnlineICloudHistory && canCheckICloudVersions }

    func checkICloudVersions() {
        guard canCheckICloudVersions, let selection = selectedObservation?.cloudVersionSelection else { return }
        onlineCloudVersions = .idle
        checkVersionMetadata(selection, online: false)
    }

    func checkICloudOnlineVersions() {
        guard canCheckOnlineICloudHistory, let selection = selectedObservation?.cloudVersionSelection else { return }
        checkVersionMetadata(selection, online: true)
    }

    private func checkVersionMetadata(_ selection: ICloudVersionSelection, online: Bool) {
        let ticket = metadataRevision
        if online { onlineCloudVersions = .checking }
        else { cloudVersions = .checking }
        cloudVersionTask = Task { [weak self, analysisAccess, fileSystem] in
            defer { self?.finishVersionCheck() }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && self?.metadataRevision == ticket && self?.selectedObservation?.cloudVersionSelection == selection
            }
            do {
                let access = await analysisAccess([selection.url])
                guard isCurrent() else { return }
                if online {
                    let result = try await fileSystem.readICloudOnlineVersions(selection, retaining: access)
                    if isCurrent() { self?.onlineCloudVersions = .reported(result) }
                } else {
                    let result = try await fileSystem.readICloudVersions(selection, retaining: access)
                    if isCurrent() { self?.cloudVersions = .reported(result) }
                }
            } catch {
                guard isCurrent() else { return }
                if online { self?.onlineCloudVersions = .unavailable }
                else { self?.cloudVersions = .unavailable }
            }
        }
    }

    func stopCheckingICloudVersions() {
        if cloudVersions == .checking { cloudVersions = .stopping }
        else if onlineCloudVersions == .checking { onlineCloudVersions = .stopping }
        else { return }
        cloudVersionTask?.cancel()
    }

    private func finishVersionCheck() {
        cloudVersionTask = nil
        if cloudVersions == .checking || cloudVersions == .stopping { cloudVersions = .idle }
        if onlineCloudVersions == .checking || onlineCloudVersions == .stopping { onlineCloudVersions = .idle }
    }

    private func retireVersionCheck() {
        cloudVersionTask?.cancel()
        cloudVersions = .idle
        onlineCloudVersions = .idle
    }

    var inspectionCloudCategories: [FileSelectionCloudSummary.Category] {
        guard let summary = report?.cloudSummary else { return [] }
        return FileSelectionCloudSummary.Category.allCases.filter { summary.count($0) > 0 }
    }

    var inspectableObservations: [FilePropertyObservation] {
        guard let report else { return [] }
        guard let inspectionCloudFilter else { return report.observations }
        return report.observations.filter { $0.cloudCategory == inspectionCloudFilter }
    }

    func filterInspection(by category: FileSelectionCloudSummary.Category?) {
        guard category != inspectionCloudFilter else { return }
        if let category {
            guard let report, report.cloudSummary?.count(category) ?? 0 > 0,
                  let first = report.observations.first(where: { $0.cloudCategory == category }) else { return }
            if selectedObservation?.cloudCategory != category { selectedObservationID = first.id }
        }
        inspectionCloudFilter = category
    }

    func checkAvailability() {
        guard canCheckAvailability else { return }
        loadMetadata(checkingAvailability: true)
    }

    var showsCloudFinderAction: Bool {
        revealInFinder != nil && cloudFinderItem != nil
            && report.map { (1...FilePropertiesReport.maximumCloudRequestItems).contains($0.selectedCount) } == true
    }

    private var cloudFinderItem: CloudFinderItem? {
        guard let selected = selectedObservation, selected.cloudAvailability != nil,
              let identity = selected.identity else { return nil }
        return .init(url: selected.url, identity: identity)
    }

    func revealCloudItem() {
        guard canCheckAvailability, showsCloudFinderAction, let item = cloudFinderItem else { return }
        pendingFinderReturn = nil
        loadMetadata(checkingAvailability: true, reveal: (item, cloudFinderRevision))
    }

    func retireCloudFinderReveal() { cloudFinderRevision = UUID() }

    func checkAfterFinderReturn() {
        guard let item = pendingFinderReturn else { return }
        pendingFinderReturn = nil
        guard canCheckAvailability, cloudFinderItem == item else { return }
        checkAvailability()
    }

    private var cloudDownloads: [CloudDownloadCandidate] {
        guard let report, (1...FilePropertiesReport.maximumCloudRequestItems).contains(report.selectedCount), report.omittedCount == 0,
              report.selectedCount == 1 || report.cloudSummary != nil else { return [] }
        var examined = Set<URL>()
        return report.observations.compactMap { observation in
            guard let selection = observation.cloudDownloadSelection, let identity = observation.identity,
                  identity != requestedCloudDownloads[observation.url],
                  examined.insert(observation.url).inserted else { return nil }
            return .init(url: observation.url, selection: selection, identity: identity)
        }
    }

    var cloudDownloadCount: Int { cloudDownloads.count }
    var cloudDownloadTitle: String? {
        let requests = cloudDownloads
        guard let request = requests.first else { return nil }
        if requests.count == 1 {
            return request.selection.downloadAction == .latestVersion ? "Get Latest Version" : "Download from iCloud"
        }
        return "Download \(requests.count) Files from iCloud"
    }
    var canSubmitCloudDownloads: Bool {
        cloudDownloadTask == nil && loadTask == nil && checksumTask == nil && cloudVersionTask == nil && cloudRemovalTask == nil
            && !ApplicationFileActivity.gate.isClosed && cloudDownloadCount > 0
    }

    func submitCloudDownloads() {
        guard canSubmitCloudDownloads else { return }
        let selection = cloudDownloads, ticket = metadataRevision
        checksum = .idle
        isSubmittingCloudDownloads = true
        cloudDownloadFeedback = nil
        cloudDownloadTask = Task { [weak self, fileSystem, analysisAccess] in
            var submitted = 0, skipped = 0, failed = 0
            defer {
                if let self {
                    self.cloudDownloadTask = nil
                    self.isSubmittingCloudDownloads = false
                    if self.metadataRevision == ticket {
                        let remaining = selection.count - submitted - skipped - failed
                        var parts = [submitted == 1 ? "1 download requested" : "\(submitted) downloads requested"]
                        if skipped > 0 { parts.append("\(skipped) skipped after recheck") }
                        if failed > 0 { parts.append("\(failed) could not be requested") }
                        if remaining > 0 { parts.append("\(remaining) not requested") }
                        self.cloudDownloadFeedback = parts.joined(separator: " · ")
                        if !Task.isCancelled {
                            if submitted > 0 { self.watchRequestedDownloads() }
                            else { self.checkAvailability() }
                        }
                    }
                }
            }
            let access = await analysisAccess(selection.map(\.url))
            for candidate in selection {
                guard self?.metadataRevision == ticket, !Task.isCancelled, !ApplicationFileActivity.gate.isClosed else { break }
                do {
                    if try await fileSystem.submitICloudDownload(candidate.selection, retaining: access) {
                        submitted += 1
                        if self?.metadataRevision == ticket { self?.requestedCloudDownloads[candidate.url] = candidate.identity }
                    } else { skipped += 1 }
                } catch is CancellationError { break }
                catch { failed += 1 }
            }
        }
    }

    func stopCloudDownloads() { cloudDownloadTask?.cancel() }

    private func watchRequestedDownloads() {
        guard loadTask == nil, !requestedCloudDownloads.isEmpty else { return }
        loadMetadata(checkingAvailability: true, watchingDownloads: true)
    }

    func stopWatchingDownloads() {
        if isWatchingDownloads { loadTask?.cancel() }
    }

    private func loadMetadata(checkingAvailability: Bool, watchingDownloads: Bool = false,
                              reveal: (item: CloudFinderItem, revision: UUID)? = nil) {
        retireVersionCheck()
        isLoading = !checkingAvailability
        isCheckingAvailability = checkingAvailability && !watchingDownloads
        isWatchingDownloads = watchingDownloads
        availabilityCheckFailed = false
        let token = metadataRevision
        let urls = self.urls
        let cloudFile = self.cloudFile
        let schedule = watchingDownloads ? CloudAvailabilityTiming.rechecks : [.zero]
        loadTask = Task { [weak self, reader, fileSystem, analysisAccess] in
            defer {
                if let self, self.metadataRevision == token {
                    self.loadTask = nil
                    self.isLoading = false
                    self.isCheckingAvailability = false
                    self.isWatchingDownloads = false
                }
            }
            for delay in schedule {
                do {
                    if delay > .zero { try await Task.sleep(for: delay) }
                    guard self?.metadataRevision == token, !Task.isCancelled, !ApplicationFileActivity.gate.isClosed else { return }
                    if let cloudFile {
                        let access = await analysisAccess([cloudFile.entry.url])
                        guard self?.metadataRevision == token, !Task.isCancelled else { return }
                        let status = try await fileSystem.chosenCloudFileAvailability(cloudFile.entry, in: cloudFile.folder, retaining: access)
                        guard let self, self.metadataRevision == token, !Task.isCancelled else { return }
                        self.cloudFileAvailability = status
                        return
                    }
                    let report = try await reader.read(urls)
                    guard let self, self.metadataRevision == token, !Task.isCancelled else { return }
                    self.presentMetadata(report, checkingAvailability: checkingAvailability)
                    if let reveal, self.cloudFinderRevision == reveal.revision, self.cloudFinderItem == reveal.item,
                       !ApplicationFileActivity.gate.isClosed, self.revealInFinder?(reveal.item.url) == true {
                        self.pendingFinderReturn = reveal.item
                    }
                    if watchingDownloads && self.requestedCloudDownloads.isEmpty { return }
                } catch {
                    guard let self, self.metadataRevision == token, !Task.isCancelled else { return }
                    if cloudFile != nil {
                        self.cloudFileAvailability = nil
                        self.errorMessage = "The file’s availability could not be checked. Reopen the cloud location from the browser’s Locations menu and select the file again."
                    } else if checkingAvailability { self.availabilityCheckFailed = true }
                    else { self.errorMessage = "Metadata could not be loaded. Check the selected paths and try again." }
                    return
                }
            }
        }
    }

    private func presentMetadata(_ report: FilePropertiesReport, checkingAvailability: Bool) {
        if checkingAvailability {
            checksum = .idle
            if let previous = selectedObservation, urls.count == 1, previous.isDirectory,
               report.observations.first?.isDirectory != true || report.observations.first?.identity != previous.identity {
                closeStorageAnalysis()
                resetAnalysisPresentation()
            }
        }
        var availabilityChanged = Set(report.observations.compactMap { item -> URL? in
            guard let identity = requestedCloudDownloads[item.url], item.identity == identity,
                  let availability = item.cloudAvailability, availability.isICloud, availability.download == .current,
                  !availability.isExcludedFromSync else { return nil }
            return item.url
        })
        requestedCloudDownloads = requestedCloudDownloads.filter { url, identity in
            report.observations.contains {
                $0.url == url && $0.identity == identity && $0.cloudAvailability?.download != .failed
                    && $0.cloudAvailability?.download != .current
                    && $0.cloudAvailability?.isExcludedFromSync != true
            }
        }
        let removedDownloads = Set(report.observations.compactMap { item -> URL? in
            guard let identity = requestedCloudRemovals[item.url], item.identity == identity,
                  item.cloudAvailability?.isICloud == true, item.cloudAvailability?.download == .onlineOnly else { return nil }
            return item.url
        })
        let sameObjects = requestedCloudRemovals.filter { url, identity in
            report.observations.contains { $0.url == url && $0.identity == identity }
        }
        if sameObjects.count != requestedCloudRemovals.count { cloudRemovalFeedback = nil }
        if report.selectedCount == 1 && !removedDownloads.isEmpty {
            cloudRemovalFeedback = "This file is online only."
        }
        requestedCloudRemovals = sameObjects.filter { !removedDownloads.contains($0.key) }
        availabilityChanged.formUnion(removedDownloads)
        self.report = report
        if let filter = inspectionCloudFilter,
           selectedObservation?.cloudCategory != filter || inspectionCloudCategories.count < 2 {
            // Keep inspecting the same item if a background check changes its state.
            inspectionCloudFilter = nil
        }
        if !checkingAvailability { restoreCachedStorageAnalysis() }
        if !availabilityChanged.isEmpty { onCloudAvailabilityChanged?(availabilityChanged) }
    }

    #if DEBUG
    func watchAcceptedDownloadForVerification(_ item: FilePropertyObservation) {
        guard let identity = item.identity else { return }
        requestedCloudDownloads[item.url] = identity
        watchRequestedDownloads()
    }
    #endif

    func cancel() {
        metadataRevision = UUID()
        retireVersionCheck()
        retireCloudFinderReveal()
        pendingFinderReturn = nil
        closeStorageAnalysis()
        includeApplicationData = false
        rememberAnalysisScope = false
        loadTask?.cancel()
        loadTask = nil
        stopCloudDownloads()
        stopCloudRemovals()
        isRemovingCloudDownload = false
        cloudRemovalFeedback = nil
        requestedCloudRemovals.removeAll()
        isSubmittingCloudDownloads = false
        cloudDownloadFeedback = nil
        requestedCloudDownloads.removeAll()
        onCloudAvailabilityChanged = nil
        isLoading = false
        isCheckingAvailability = false
        isWatchingDownloads = false
        availabilityCheckFailed = false
        cloudFile = nil
        diskImageSource = nil
        cloudFileAvailability = nil
        stopChecksum()
        if checksumTask == nil { checksum = .idle }
    }

    private func closeStorageAnalysis() {
        // Closing the coordinator can publish its final stopped observation.
        // Reject that callback before it can reconfigure this closed chart.
        revision = UUID()
        opensFullAnalysisAfterRestore = false
        chartDrill.close()
        recordedQueries = nil
        ApplicationStorageAnalysis.shared.closeProperties(owner: analysisOwner)
    }

    private func resetAnalysisPresentation() {
        analysisValue = nil; attribution = nil; startupAccounting = nil; canAnalyzeStartupData = false
        displayedAnalysisPolicy = nil
        analysisMetadataPolicy = nil
    }

    var selectedObservation: FilePropertyObservation? {
        report?.observations.first { $0.id == selectedObservationID }
    }

    var canCalculateChecksum: Bool {
        checksumTask == nil && loadTask == nil && cloudDownloadTask == nil && cloudVersionTask == nil && cloudRemovalTask == nil
            && urls.count == 1 && selectedObservation?.checksumSelection != nil
    }

    func calculateChecksum() {
        guard canCalculateChecksum, let observation = selectedObservation,
              let selection = observation.checksumSelection else { return }
        checksum = .calculating
        let ticket = revision
        checksumTask = Task { [weak self, fileSystem, analysisAccess] in
            defer {
                self?.checksumTask = nil
                if self?.checksum == .stopping || self?.checksum == .calculating { self?.checksum = .idle }
            }
            let access = await analysisAccess([observation.url])
            guard self?.revision == ticket, !Task.isCancelled else { return }
            do {
                let value = try await fileSystem.sha256(for: selection, retaining: access)
                guard self?.revision == ticket, !Task.isCancelled else { return }
                self?.checksum = .calculated(value)
            } catch is CancellationError {
            } catch {
                guard self?.revision == ticket, !Task.isCancelled else { return }
                self?.checksum = .unavailable
            }
        }
    }

    func stopChecksum() {
        guard let checksumTask else { return }
        checksum = .stopping
        checksumTask.cancel()
    }

    var canAnalyzeStorage: Bool {
        urls.count == 1 && selectedObservation?.isDirectory == true && selectedObservation?.failure == nil
    }
    var storageScanActionTitle: String { analysisValue?.counts == nil ? "Scan Storage" : "Refresh" }
    var canOpenFullAnalysis: Bool {
        analysisValue?.isRunning == true || analysisValue?.counts != nil || attribution != nil
    }

    #if DEBUG
    /// In-memory observations only, for native layout/motion inspection.
    func showStartupCapacityForVerification(_ value: StartupStorageAccounting) { startupAccounting = value }
    func showScanForVerification(_ value: FolderSummaryValue?, report attribution: AnalysisAttributionReport?) {
        urls = [URL(fileURLWithPath: "/Generated/Orion")]
        report = .init(selectedCount: 1, observations: [.init(id: 0, url: urls[0], kind: "Folder", byteCount: nil,
            createdAt: nil, modifiedAt: nil, accessedAt: nil, mode: nil, ownerID: nil, groupID: nil,
            isSymbolicLink: false, isDirectory: true, isImmutable: nil, isVolumeReadOnly: nil, failure: nil)])
        isLoading = false; errorMessage = nil; selectedObservationID = 0
        analysisValue = value; self.attribution = attribution; analysisMetadataPolicy = .standard
        displayedAnalysisPolicy = value?.counts == nil ? nil : .standard
        chartDrill.close()
    }
    #endif
    var canRememberAnalysisScope: Bool { settings != nil }
    func analyzeStorage(scanEveryFolder: Bool = false) {
        guard canAnalyzeStorage, let root = urls.first else { return }
        opensFullAnalysisAfterRestore = false
        startupAccounting = nil
        canAnalyzeStartupData = false
        let policy: AnalysisMetadataPolicy = includeApplicationData ? .applicationData : .standard
        settings?.rememberAnalysisPolicy(policy, for: root, remember: rememberAnalysisScope)
        includeApplicationData = settings?.analysisPolicy(for: root) == .applicationData; analysisMetadataPolicy = policy
        ApplicationStorageAnalysis.shared.configureScopePreferences(settings)
        // Reject callbacks from the previous explicit request even when this
        // same Properties selection remains open across Analyze Again.
        revision = UUID()
        let token = revision
        ApplicationStorageAnalysis.shared.analyzeProperties(owner: analysisOwner, root: root, metadataPolicy: policy,
        scanEveryFolder: scanEveryFolder, access: { [analysisAccess] in
            await analysisAccess([root]) ?? FileAccessLifetimes(leases: [])
        }, drainQueries: { [chartDrill] in chartDrill.close(); await chartDrill.waitUntilQueriesDrained() },
        onChange: { [weak self] value, attribution in
            self?.acceptStorageAnalysis(value, attribution: attribution, token: token, policy: policy)
        })
    }
    @discardableResult private func restoreCachedStorageAnalysis(policy requestedPolicy: AnalysisMetadataPolicy? = nil) -> Bool {
        guard canAnalyzeStorage, let root = urls.first else { return false }
        let policy = requestedPolicy ?? settings?.analysisPolicy(for: root) ?? .standard
        analysisMetadataPolicy = policy
        let token = revision
        ApplicationStorageAnalysis.shared.configureScopePreferences(settings)
        return ApplicationStorageAnalysis.shared.restoreProperties(owner: analysisOwner, root: root, metadataPolicy: policy, access: { [analysisAccess] in
            await analysisAccess([root]) ?? FileAccessLifetimes(leases: [])
        }, drainQueries: { [chartDrill] in chartDrill.close(); await chartDrill.waitUntilQueriesDrained() },
        onChange: { [weak self] value, attribution in
            guard let self, self.revision == token else { return }
            if value.counts == nil, !value.isRunning, value.scanStatus == nil,
               self.analysisValue?.counts == nil, !self.opensFullAnalysisAfterRestore {
                // A best-effort saved lookup is invisible when there is no
                // result. Keep the ordinary first-use Scan Storage prompt;
                // never leave an idle cache miss labelled as an active scan.
                self.analysisValue = nil; self.attribution = nil
                self.recordedQueries = nil; self.chartDrill.close()
                return
            }
            self.acceptStorageAnalysis(value, attribution: attribution, token: token, policy: policy)
            if self.opensFullAnalysisAfterRestore, !value.isRunning {
                // Clear before the handoff's synchronous revocation callback.
                self.opensFullAnalysisAfterRestore = false
                if value.counts == nil || attribution == nil || !ApplicationStorageAnalysis.shared.openFullAnalysis(
                    owner: self.analysisOwner, root: root, metadataPolicy: policy) {
                    self.showFullAnalysisUnavailable()
                }
            }
        })
    }
    private func acceptStorageAnalysis(_ value: FolderSummaryValue, attribution incomingAttribution: AnalysisAttributionReport?, token: UUID,
                                       policy: AnalysisMetadataPolicy) {
        guard revision == token else { return }
        canAnalyzeStartupData = ApplicationStorageAnalysis.shared.canOfferStartupDataVolume(owner: analysisOwner)
        let attribution = incomingAttribution
            // A superseded view keeps only its compact last observation. It
            // never retains another full folder tree after losing scan ownership.
            if value.counts == nil, displayedAnalysisPolicy == policy, let previous = analysisValue {
                let message = value.isRunning && previous.counts != nil
                    ? "Previous observation · " + value.message : value.message
                analysisValue = .init(counts: previous.counts, bytes: previous.bytes, isRunning: value.isRunning,
                    isComplete: !value.isRunning && previous.isComplete, message: message, observedAt: previous.observedAt,
                    scanStatus: value.scanStatus ?? previous.scanStatus, coverage: previous.coverage,
                    observationIsPrevious: previous.counts != nil, scanElapsed: previous.scanElapsed)
            } else {
                analysisValue = value
                displayedAnalysisPolicy = value.counts == nil ? nil : policy
            }
            self.attribution = attribution
            let accounting = ApplicationStorageAnalysis.shared.startupAccountingForProperties(owner: analysisOwner)
            if startupAccounting?.id != accounting?.id { startupAccounting = accounting }
            if attribution == nil || attribution?.isProvisional == true {
                chartDrill.close(); recordedQueries = nil
            } else if let live = ApplicationStorageAnalysis.shared.resultForProperties(owner: analysisOwner) {
                recordedQueries = nil; chartDrill.configure(live)
            } else if let queries = ApplicationStorageAnalysis.shared.recordedQueriesForProperties(owner: analysisOwner) {
                recordedQueries = queries; chartDrill.configureRecorded(queries)
            } else {
                chartDrill.close(); recordedQueries = nil
            }
    }

    func stopAnalysis() { ApplicationStorageAnalysis.shared.stopProperties(owner: analysisOwner) }
    func analyzeStartupDataVolume() {
        ApplicationStorageAnalysis.shared.chooseStartupDataVolume(owner: analysisOwner)
    }
    func openFullAnalysis() {
        guard let root = urls.first else { return }
        opensFullAnalysisAfterRestore = false
        if ApplicationStorageAnalysis.shared.openFullAnalysis(owner: analysisOwner, root: root,
            metadataPolicy: analysisMetadataPolicy ?? .standard) { return }
        revision = UUID()
        opensFullAnalysisAfterRestore = true
        if !restoreCachedStorageAnalysis(policy: analysisMetadataPolicy) {
            opensFullAnalysisAfterRestore = false
            showFullAnalysisUnavailable()
        }
    }
    private func showFullAnalysisUnavailable() {
        if let previous = analysisValue {
            analysisValue = .init(counts: previous.counts, bytes: previous.bytes, isRunning: false,
                isComplete: previous.isComplete,
                message: "The full breakdown could not be reopened. Choose \(storageScanActionTitle) to check this folder.",
                observedAt: previous.observedAt, scanStatus: previous.scanStatus, coverage: previous.coverage,
                observationIsPrevious: previous.counts != nil, scanElapsed: previous.scanElapsed)
        }
    }
}

/// Retain one controller in the browser. Opening again replaces its selection;
/// closing cancels the pending metadata session and rejects any late completion.
@MainActor
final class FilePropertiesWindowController: NSWindowController, NSWindowDelegate {
    let model: FilePropertiesModel
    let namesEditor: PrivateNamesEditorModel?
    private var choosingDiscard = false
    #if DEBUG
    var isChoosingDiscardForVerification: Bool { choosingDiscard }
    #endif

    init(reader: (any FilePropertiesReading)? = nil,
         retainAccess: @escaping @MainActor @Sendable ([URL]) async -> (any Sendable)? = { _ in nil },
         settings: BrowserSettings? = nil,
         namesOwner: ApplicationPrivateNames? = nil,
         fileSystem: LocalFileSystem = .init(activityGate: ApplicationFileActivity.gate),
         diskImageVerificationDirectory: URL? = AppStorageLocations.stateDirectory,
         copyText: ((String) -> Void)? = nil,
         revealInFinder: ((URL) -> Bool)? = nil,
         permitsCloudDownloadRemoval: @escaping @MainActor () -> Bool = { false },
         copyPaths: @escaping ([URL]) -> Void) {
        if let namesOwner, let settings {
            namesEditor = PrivateNamesEditorModel(owner: namesOwner, settings: settings, access: { url in await retainAccess([url]) })
        } else { namesEditor = nil }
        model = FilePropertiesModel(reader: reader ?? FilePropertiesReader(retainAccess: retainAccess),
            analysisAccess: retainAccess, fileSystem: fileSystem, settings: settings,
            diskImageVerificationDirectory: diskImageVerificationDirectory, copyText: copyText,
            revealInFinder: revealInFinder, permitsCloudDownloadRemoval: permitsCloudDownloadRemoval, copyPaths: copyPaths)
        let window = ToolWindowChrome.makeWindow(title: "Properties", size: .init(width: 580, height: 600),
            minimumSize: .init(width: 440, height: 460),
            content: InterfaceHostingController(rootView: FilePropertiesView(model: model, namesEditor: namesEditor)))
        window.acceptsMouseMovedEvents = true
        super.init(window: window)
        window.delegate = self
        ToolWindowChrome.install(in: window, settings: settings)
        namesEditor?.clearNativeUndo = { [weak window] in clearPrivateTextUndo(in: window) }
    }

    required init?(coder: NSCoder) { nil }

    func show(urls: [URL], relativeTo parent: NSWindow? = nil, checkingFolderAvailability: Bool = false,
              cloudFile: FilePropertiesModel.CloudFileCheck? = nil, diskImage: FilePropertiesModel.DiskImageSource? = nil,
              onCloudAvailabilityChanged: ((Set<URL>) -> Void)? = nil) {
        guard !urls.isEmpty, let window else { return }
        update(urls: urls, checkingFolderAvailability: checkingFolderAvailability, cloudFile: cloudFile, diskImage: diskImage,
               onCloudAvailabilityChanged: onCloudAvailabilityChanged)
        if !window.isVisible {
            ToolWindowChrome.position(window, relativeTo: parent)
        }
        window.makeKeyAndOrderFront(nil)
    }

    func update(urls: [URL], checkingFolderAvailability: Bool = false, cloudFile: FilePropertiesModel.CloudFileCheck? = nil,
                diskImage: FilePropertiesModel.DiskImageSource? = nil,
                onCloudAvailabilityChanged: ((Set<URL>) -> Void)? = nil) {
        guard namesEditor?.saving != true else { return }
        if namesEditor?.hasChanges == true, cloudFile != nil || namesEditor?.source != urls.first, let window {
            confirmDiscard(in: window) { [weak self] in
                self?.update(urls: urls, checkingFolderAvailability: checkingFolderAvailability, cloudFile: cloudFile, diskImage: diskImage,
                             onCloudAvailabilityChanged: onCloudAvailabilityChanged)
            }
            return
        }
        model.update(urls: urls, checkingFolderAvailability: checkingFolderAvailability, cloudFile: cloudFile, diskImage: diskImage,
                     onCloudAvailabilityChanged: onCloudAvailabilityChanged)
        if cloudFile == nil, urls.count == 1, let first = urls.first {
            if namesEditor?.source != first || (namesEditor?.itemID == nil && namesEditor?.hasChanges != true) { namesEditor?.select(first) }
        } else { namesEditor?.cancel() }
    }
    func cancel() { namesEditor?.cancel(); model.cancel() }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard namesEditor?.saving != true else { return false }
        guard namesEditor?.hasChanges == true else { return true }
        confirmDiscard(in: sender) { sender.performClose(nil) }; return false
    }
    private func confirmDiscard(in window: NSWindow, action: @escaping @MainActor () -> Void) {
        guard !choosingDiscard else { return }; choosingDiscard = true
        let alert = NSAlert(); alert.messageText = "Discard changes to names and labels?"
        alert.informativeText = "The saved description stays unchanged."; alert.addButton(withTitle: "Discard Changes"); alert.addButton(withTitle: "Keep Editing")
        Task { [weak self] in
            let response = await alert.beginSheetModal(for: window)
            self?.choosingDiscard = false
            if response == .alertFirstButtonReturn { self?.namesEditor?.cancel(); action() }
        }
    }
    func windowWillClose(_ notification: Notification) { cancel() }
    func windowDidResignKey(_ notification: Notification) { model.retireCloudFinderReveal() }
    func windowDidBecomeKey(_ notification: Notification) {
        if window?.attachedSheet == nil { model.checkAfterFinderReturn() }
    }
}

private struct FilePropertiesView: View {
    @ObservedObject var model: FilePropertiesModel
    var namesEditor: PrivateNamesEditorModel? = nil
    @State private var scrollPosition = ScrollPosition()
    @State private var chartViewport = ChartViewport()
    @State private var confirmingDownloadRemoval: FilePropertiesModel.CloudRemovalReview?

    private final class ChartViewport {
        var visibleY: CGFloat = 0
        var pendingY: CGFloat?
    }

    private func preserveChartViewport() {
        chartViewport.pendingY = chartViewport.visibleY
        restoreChartViewport()
    }
    private func restoreChartViewport() {
        Task { @MainActor in
            await Task.yield() // Let the chart's new SwiftUI layout settle first.
            guard let y = chartViewport.pendingY else { return }
            withTransaction(Transaction(animation: nil)) { scrollPosition.scrollTo(y: y) }
            if !model.chartDrill.loading { chartViewport.pendingY = nil }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(model.cloudFile != nil ? "Cloud Availability" : model.urls.count == 1 ? "Properties" : "\(model.urls.count) items selected")
                    .interfaceFont(.title2.weight(.semibold))
                Spacer()
                if model.isWatchingDownloads {
                    Text("Checking iCloud availability…").interfaceFont(.caption).foregroundStyle(.secondary)
                }
                DelayedActivityIndicator(active: model.isLoading || model.isCheckingAvailability,
                    label: model.isCheckingAvailability ? "Checking availability" : nil)
            }.padding(20)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if model.isLoading {
                        Text("Reading selected-item metadata…").foregroundStyle(.secondary)
                    } else if let error = model.errorMessage {
                        Text(error).foregroundStyle(.secondary)
                        Button("Retry", action: model.retryMetadata)
                        if model.cloudFile == nil { Button("Review Access…") { ApplicationStorageAnalysis.shared.reviewAccess() } }
                    } else if let file = model.cloudFile {
                        property("Name", file.entry.name)
                        property("Path", file.entry.url.path)
                        if let availability = model.cloudFileAvailability { cloudDetails(availability, isDirectory: false) }
                        else { property("Sync status", "macOS did not report sync status for this file.") }
                    } else if let report = model.report {
                        if model.availabilityCheckFailed {
                            Text("Availability could not be checked. These are the earlier details.")
                                .interfaceFont(.callout).foregroundStyle(.secondary)
                        }
                        if report.selectedCount > 1 { summary(report) }
                        if report.observations.count > 1 {
                            inspectionPicker
                        }
                        driveCapacitySection
                        if model.canAnalyzeStorage { storageSection }
                        else if report.observations.contains(where: { $0.failure != nil }) {
                            Button("Review Access…") { ApplicationStorageAnalysis.shared.reviewAccess() }
                        }
                        if let item = model.selectedObservation { details(item).toolPageEntrance(item.url, enabled: model.allowsDetailMotion, mode: model.detailMotionMode) }
                        if report.selectedCount == 1, let namesEditor {
                            Divider()
                            PrivateNamesEditorView(model: namesEditor, embedded: true)
                        }
                    } else {
                        Text("No items selected.").foregroundStyle(.secondary)
                    }
                    Text("Inspecting storage doesn’t change your files.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                        .help("Properties reads selected-item metadata. Folder scans read names and sizes. Checking a disk image reads its partition and filesystem headers. macOS privacy and file permissions can restrict access.")
                }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollPosition($scrollPosition)
            .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y }) { _, y in
                chartViewport.visibleY = y
            }
            .onScrollPhaseChange { _, phase in
                if phase == .tracking || phase == .interacting || phase == .decelerating {
                    chartViewport.pendingY = nil
                }
            }
            .onReceive(model.chartDrill.$loading.removeDuplicates()) { loading in
                if !loading { restoreChartViewport() }
            }
            .onReceive(model.chartDrill.$canBrowse) { _ in chartViewport.pendingY = nil }
            Divider()
            HStack {
                Button(model.urls.count > 1 ? "Copy Paths" : "Copy Path") { model.copyPaths(model.urls) }
                    .disabled(model.urls.isEmpty)
                if model.isWatchingDownloads {
                    Button("Stop Checking", action: model.stopWatchingDownloads)
                        .help("Stop checking availability. macOS can continue downloads already requested.")
                        .accessibilityIdentifier("properties-stop-checking")
                } else if model.showsAvailabilityCheck {
                    Button("Check Availability", action: model.checkAvailability)
                        .disabled(!model.canCheckAvailability)
                        .help("Check the selected items’ status without requesting downloads.")
                        .accessibilityIdentifier("properties-check-availability")
                }
                Spacer()
                Text("File details are read-only").interfaceFont(.caption).foregroundStyle(.secondary)
            }.padding(16)
        }
        .frame(minWidth: 400, minHeight: 400)
        .textSelection(.enabled)
    }

    private var storageSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text("Storage").interfaceFont(.headline)
                    Spacer()
                    storageActions
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Storage").interfaceFont(.headline)
                    storageActions
                }
            }
            if model.canAnalyzeStartupData {
                Button("Analyze Data Volume…") { model.analyzeStartupDataVolume() }
                    .accessibilityIdentifier("properties-startup-data")
                    .help("Choose a volume or folder to analyze separately, without the macOS System volume.")
            }
            if let value = model.analysisValue {
                if let root = model.urls.first {
                    Text(StorageScanPresentation.location(root)).interfaceFont(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(root.path)
                        .accessibilityLabel("Scanned location: " + root.path)
                }
                if let timing = StorageScanPresentation.scanTime(value.scanElapsed,
                    working: value.isRunning, previous: value.observationIsPrevious) {
                    Text(timing)
                        .interfaceFont(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                if value.observationIsPrevious {
                    Text(value.message).interfaceFont(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("properties-analysis-last-analyzed")
                }
                let presentation = StorageScanPresentation(status: value.observationIsPrevious ? nil : value.scanStatus,
                    working: value.isRunning, coverage: value.coverage, hasCurrentResults: !value.observationIsPrevious,
                    fallback: value.observationIsPrevious
                        ? (value.scanStatus == .partial ? "Previous partial analysis" : "Previous analysis") : value.message)
                HStack(alignment: .top) {
                    if value.isRunning { ProgressView().controlSize(.small) }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(value.observationIsPrevious && value.isRunning ? "Refreshing…" : presentation.title)
                            .interfaceFont(.callout.weight(.medium))
                        if value.observationIsPrevious && value.isRunning {
                            Text("Previous results remain visible while this location is checked.")
                                .interfaceFont(.caption).foregroundStyle(.secondary)
                        } else if !presentation.guidance.isEmpty {
                            Text(presentation.guidance).interfaceFont(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if let counts = value.counts, let bytes = value.bytes {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(StorageScanPresentation.size(bytes, files: counts.regularFiles, live: value.isRunning && !value.observationIsPrevious))
                            .interfaceFont(.title3.weight(.semibold)).monospacedDigit()
                        Text(StorageScanPresentation.counts(counts) + (value.observationIsPrevious ? " · previous scan" : ""))
                            .interfaceFont(.caption).foregroundStyle(.secondary)
                    }.help(StorageScanPresentation.sizeHelp())
                }
                if let report = model.attribution {
                    StorageAttributionView(report: report, compact: true, drill: model.chartDrill,
                        folderRootTitle: model.selectedObservation?.name ?? "Selected folder", onOpenFullAnalysis: { model.openFullAnalysis() },
                        onNavigation: preserveChartViewport)
                        .toolPageEntrance("storage-breakdown", enabled: model.allowsDetailMotion,
                            mode: model.detailMotionMode, initiallyRevealed: false)
                }
                else if value.counts != nil && !value.isRunning {
                    Text("Recorded totals. Open Full Analysis for the breakdown.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                } else { StorageScanPlaceholder(working: value.isRunning) }
                HStack {
                    Spacer()
                    Button("Review Access…") { ApplicationStorageAnalysis.shared.reviewAccess() }
                        .accessibilityIdentifier("properties-review-access")
                }
                DisclosureGroup("Scan details") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(value.message).interfaceFont(.caption).foregroundStyle(.secondary)
                        if let policy = model.analysisMetadataPolicy {
                            Text(policy.title).interfaceFont(.caption).foregroundStyle(.secondary)
                                .accessibilityIdentifier("properties-analysis-metadata-policy")
                        }
                        if value.coverage.hasExplanation {
                            Text(StorageAnalysisCoverageText.details(value.coverage, root: model.urls.first,
                                paired: model.startupAccounting != nil)).interfaceFont(.caption).foregroundStyle(.secondary)
                        }
                        if let counts = value.counts, let bytes = value.bytes {
                            StorageAccountingView(bytes: bytes, regularFiles: counts.regularFiles)
                        }
                    }.padding(.top, 4)
                }
            } else {
                Text("See what takes up space here. Scanning doesn’t change your files.")
                    .interfaceFont(.callout).foregroundStyle(.secondary)
            }
            DisclosureGroup("Scan options") {
                Toggle("Include application data", isOn: $model.includeApplicationData)
                    .toggleStyle(.checkbox)
                    .disabled(!ApplicationStorageAnalysis.shared.applicationDataControlsQualified)
                    .accessibilityIdentifier("properties-include-app-data")
                    .help(AnalysisMetadataPolicy.applicationDataHelp)
                Toggle("Remember for this location", isOn: $model.rememberAnalysisScope).toggleStyle(.checkbox).disabled(!model.canRememberAnalysisScope)
                    .help("Use this application-data choice next time you scan this location. Change defaults or clear remembered choices in Settings.")
                Text("Includes more local app folders. Private and online-only data stay excluded.")
                    .interfaceFont(.caption).foregroundStyle(.secondary).help(AnalysisMetadataPolicy.applicationDataHelp)
                Button("Scan Every Folder") { model.analyzeStorage(scanEveryFolder: true) }
                    .disabled(model.analysisValue?.isRunning == true)
                    .accessibilityIdentifier("properties-scan-every-folder")
                    .help(StorageScanPresentation.fullScanHelp)
            }
        }
    }

    private var inspectionPicker: some View {
        let categories = model.inspectionCloudCategories
        let items = model.inspectableObservations
        return VStack(alignment: .leading, spacing: 8) {
            if categories.count > 1 {
                Picker("Show availability", selection: Binding(get: { model.inspectionCloudFilter },
                    set: { model.filterInspection(by: $0) })) {
                    Text("All statuses").tag(Optional<FileSelectionCloudSummary.Category>.none)
                    ForEach(categories, id: \.self) { category in
                        let count = model.report?.cloudSummary?.count(category) ?? 0
                        Text("\(category.pickerTitle) (\(count))").tag(Optional(category))
                    }
                }
                .pickerStyle(.menu)
                .help("Filter the items you can inspect below.")
                .accessibilityIdentifier("properties-cloud-inspection-filter")
            }
            Picker("Inspect item", selection: $model.selectedObservationID) {
                ForEach(items) { item in
                    Text(item.name).lineLimit(1).tag(item.id)
                }
            }
            .disabled(items.count < 2)
        }
    }

    private var storageActions: some View {
        HStack(spacing: 8) {
            if model.canOpenFullAnalysis {
                Button("Open Full Analysis") { model.openFullAnalysis() }
                    .accessibilityIdentifier("properties-open-full-analysis")
            }
            if model.analysisValue?.isRunning == true {
                Button("Stop") { model.stopAnalysis() }.accessibilityIdentifier("properties-stop-storage")
            } else {
                Button(model.storageScanActionTitle) { model.analyzeStorage() }
                    .accessibilityIdentifier("properties-analyze-storage")
                    .help(StorageScanPresentation.refreshHelp)
            }
        }
    }

    @ViewBuilder private var driveCapacitySection: some View {
        if model.startupAccounting != nil || model.selectedObservation?.volumeCapacity != nil {
            VStack(alignment:.leading,spacing:8) {
                Text("Drive capacity").interfaceFont(.headline)
                if let startup = model.startupAccounting { StartupStorageAccountingView(value:startup) }
                else if let volume = model.selectedObservation?.volumeCapacity { StorageVolumeAccountingView(value:volume) }
            }.help("Drive capacity comes from macOS. It includes storage that a file scan may not be able to count.")
        }
    }

    @ViewBuilder private func summary(_ report: FilePropertiesReport) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Selection").interfaceFont(.headline)
            property("Metadata available",
                "\(report.observations.count - report.unavailableCount) of \(report.selectedCount) selected items")
            if report.omittedCount > 0 {
                Text("The remaining \(report.omittedCount) items were not inspected. Subtotals below cover only the inspected items.")
                    .interfaceFont(.caption).foregroundStyle(.secondary)
            }
            property("Observed folders / links", "\(report.directoryCount) folders · \(report.linkCount) symbolic links")
            property("Known file sizes", report.regularFileBytes.map(FileSizeText.string) ?? "Subtotal exceeds supported size")
            Text("Size subtotal excludes folders, package contents, symbolic links and unavailable sizes.")
                .interfaceFont(.caption).foregroundStyle(.secondary)
            if let total = report.unsharedSelectionBytes {
                property("Unshared APFS allocation", FilePropertyObservation.allocationDescription(total))
                Text("Blocks shared by selected files are excluded. Snapshots can retain storage after deletion.")
                    .interfaceFont(.caption).foregroundStyle(.secondary)
            }
            if report.unavailableCount > 0 {
                property("Unavailable metadata", report.unavailableCount == 1 ? "1 item" : "\(report.unavailableCount) items")
            }
            if let cloud = report.cloudSummary {
                property("Cloud availability", cloud.description)
                if report.directoryCount > 0 {
                    Text("Folder status covers the folder itself. Each folder counts as one item.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                }
                if report.selectedCount > FilePropertiesReport.maximumCloudRequestItems,
                   report.observations.contains(where: { $0.cloudDownloadSelection != nil }) {
                    Text("Select up to \(FilePropertiesReport.maximumCloudRequestItems.formatted()) items to request iCloud downloads together.")
                        .interfaceFont(.caption).foregroundStyle(.secondary)
                }
                cloudDownloadControls
                cloudRemovalControls
            }
        }
    }

    @ViewBuilder private var cloudDownloadControls: some View {
        let submitting = model.isSubmittingCloudDownloads
        if let title = submitting ? "Stop Requests" : model.cloudDownloadTitle {
            Button(title) {
                if submitting { model.stopCloudDownloads() }
                else { model.submitCloudDownloads() }
            }
            .disabled(!submitting && !model.canSubmitCloudDownloads)
            .help(submitting ? "Downloads already requested may continue in iCloud."
                : "Request the latest versions of the eligible files. macOS handles the downloads.")
            .accessibilityIdentifier("properties-icloud-downloads")
        }
        if let feedback = model.cloudDownloadFeedback {
            Text(feedback).interfaceFont(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var cloudRemovalControls: some View {
        if model.isRemovingCloudDownload {
            HStack {
                ProgressView("Requesting removal…").controlSize(.small)
                Button("Stop Requests", action: model.stopCloudRemovals)
                    .help("macOS may finish requests already sent.")
            }
        } else if let review = model.cloudRemovalReview {
            Button(review.count == 1 ? "Remove Download…" : "Remove \(review.count.formatted()) Downloads…") {
                confirmingDownloadRemoval = review
            }
                .disabled(!model.canRemoveCloudDownload)
                .accessibilityIdentifier("properties-icloud-remove-download")
                .confirmationDialog(removalPrompt, isPresented: Binding(get: { confirmingDownloadRemoval != nil },
                    set: { if !$0 { confirmingDownloadRemoval = nil } }), titleVisibility: .visible) {
                        if let confirmingDownloadRemoval {
                            Button(confirmingDownloadRemoval.count == 1 ? "Remove Download" : "Remove Downloads") {
                                model.removeCloudDownloads(confirmingDownloadRemoval)
                            }
                        }
                        Button("Cancel", role: .cancel) { confirmingDownloadRemoval = nil }
                    } message: {
                        Text("Files stay in iCloud. You may need to download them again to open them.")
                    }
        }
        if let feedback = model.cloudRemovalFeedback {
            Text(feedback).interfaceFont(.caption).foregroundStyle(.secondary)
        }
    }

    private var removalPrompt: String {
        guard let review = confirmingDownloadRemoval, review.count > 1 else { return "Remove this download?" }
        return "Remove \(review.count.formatted()) local downloads?"
    }

    @ViewBuilder private func details(_ item: FilePropertyObservation) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.urls.count > 1 { Text("Item metadata").interfaceFont(.headline) }
            property("Name", item.name)
            property("Kind", item.kind)
            property("Path", item.url.path)
            if let failure = item.failure {
                property("Status", failure)
            } else {
                if let cloud = item.cloudAvailability {
                    cloudDetails(cloud, isDirectory: item.isDirectory)
                    if model.urls.count == 1 {
                        cloudDownloadControls
                        cloudRemovalControls
                    }
                    if item.cloudVersionSelection != nil { ICloudVersionDetailsView(model: model) }
                    if model.showsCloudFinderAction {
                        Button("Reveal in Finder", action: model.revealCloudItem)
                            .disabled(!model.canCheckAvailability)
                            .accessibilityIdentifier("properties-cloud-reveal")
                            .help("Show this item in Finder to use the sync app’s controls.")
                    }
                } else if model.showsUnreportedFolderAvailability {
                    property("Cloud Folder Availability", "macOS did not report sync status for this folder.")
                }
                property("Size", item.isDirectory && model.analysisValue != nil
                    ? "See Storage above for the separate descendant observation." : item.sizeDescription)
                if let source = model.diskImageSource, item.url == source.entry.url {
                    DiskImageProperties(source: source, read: model.readDiskImage, readVHDX: model.readVHDX,
                        readVHDXLayout: model.readVHDXLayout, hasAPFSVerificationStorage: model.hasAPFSVerificationStorage,
                        verifyAPFS: model.verifyAPFS, copyReport: model.copyText).id(source.id)
                }
                if item.checksumSelection != nil {
                    FilePropertyChecksumView(model: model).id(item.url)
                }
                if !item.isDirectory && !item.isSymbolicLink && item.byteCount != nil {
                    property("Size on disk",item.allocatedSizeDescription)
                    if let unshared = item.unsharedAllocationDescription {
                        property("Unshared allocation", unshared)
                    }
                    Text("Shared blocks and snapshots may remain after a file is deleted.")
                        .interfaceFont(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    if let names = item.linkedNameCount,names>1 {
                        property("Linked names","\(names) names refer to this same file")
                    }
                }
                property("Created", formatted(item.createdAt))
                property("Modified", formatted(item.modifiedAt))
                property("Accessed", formatted(item.accessedAt))
                property("POSIX permissions", item.permissionDescription)
                if let owner = item.ownerID, let group = item.groupID {
                    property("Owner / group IDs", "\(owner) / \(group)")
                }
                property("Access observations", item.accessDescription)
                if item.isSymbolicLink {
                    property("Symbolic link", "These observations describe the link itself. Its target is not inspected.")
                }
            }
        }
    }

    @ViewBuilder private func cloudDetails(_ cloud: LocalCloudAvailability, isDirectory: Bool) -> some View {
        let download = switch cloud.download {
        case .onlineOnly: "Online only"
        case .localData: "Local data is present"
        case .current: "Up to date on this Mac"
        case .olderCopy: "An older copy is on this Mac"
        case .requested: "Download requested"
        case .downloading: "Downloading"
        case .failed: "Download failed"
        case .unknown: "Download state unavailable"
        }
        let title = isDirectory ? "Cloud Folder Availability" : (cloud.isICloud ? "iCloud Download" : "Storage Availability")
        property(title, download,
                 tone: cloud.download == .failed ? .error : nil)
        if cloud.isSyncPaused == true { property("iCloud Sync", "Paused", tone: .warning) }
        if let support = cloud.syncSupport {
            let value = switch support {
            case .unavailable: "Sync pause unavailable"
            case .pause: "Pause sync supported"
            case .pauseAndFailOnConflict: "Pause and conflict-checked upload supported"
            }
            property("iCloud Sync Controls", value)
        }
        if cloud.isExcludedFromSync { property("Sync Status", "Excluded from sync") }
        if let sharing = cloud.sharing {
            let role: String? = switch sharing.role {
            case .owner: "Owner"
            case .participant: "Participant"
            case nil: nil
            }
            let access: String? = switch sharing.access {
            case .readOnly: "View only"
            case .readWrite: "Can make changes"
            case nil: nil
            }
            property("iCloud Sharing", (["Shared"] + [role, access].compactMap { $0 }).joined(separator: " · "))
        }
        if isDirectory {
            Text("This status covers the folder itself. Open it to check individual files.")
                .interfaceFont(.caption).foregroundStyle(.secondary)
        }
        if let upload = cloud.upload {
            let value = switch upload {
            case .waiting: "Waiting to upload"
            case .uploading: "Uploading"
            case .uploaded: "Stored in iCloud"
            case .failed: "Upload failed"
            }
            property("iCloud Upload", value, tone: upload == .failed ? .error : nil)
        }
        if cloud.hasConflicts { property("iCloud Versions", "Unresolved versions were reported by macOS.", tone: .warning) }
    }

    private func property(_ name: String, _ value: String, tone: InterfaceStatusTone? = nil) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(name).interfaceFont(.caption).foregroundStyle(.secondary)
            Text(value).interfaceFont(.body).foregroundStyle(tone?.textColor ?? Color.primary)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
        }.accessibilityElement(children: .combine)
    }

    private func formatted(_ date: Date?) -> String {
        date?.formatted(date: .abbreviated, time: .standard) ?? "Unavailable"
    }
}

private struct FilePropertyChecksumView: View {
    @ObservedObject var model: FilePropertiesModel
    @State private var expected = ""

    var body: some View {
        switch model.checksum {
        case .idle:
            Button("Calculate SHA-256", action: model.calculateChecksum)
                .disabled(!model.canCalculateChecksum)
        case .calculating, .stopping:
            HStack {
                ProgressView().controlSize(.small)
                Text(model.checksum == .stopping ? "Stopping checksum…" : "Calculating SHA-256…")
                    .interfaceFont(.callout).foregroundStyle(.secondary)
                if model.checksum == .calculating { Button("Stop", action: model.stopChecksum) }
            }
        case .calculated(let digest):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("SHA-256").interfaceFont(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if let copy = model.copyText { Button("Copy Checksum") { copy(digest) } }
                }
                Text(digest).interfaceFont(.callout.monospaced()).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                TextField("Expected SHA-256", text: $expected, prompt: Text("Paste an expected SHA-256"))
                    .textFieldStyle(.roundedBorder).interfaceFont(.callout.monospaced())
                if let message = comparison(with: digest) {
                    Label(message.text, systemImage: message.symbol).interfaceFont(.caption)
                }
            }
        case .unavailable:
            VStack(alignment: .leading, spacing: 6) {
                Text("The file changed or could not be read. Refresh its metadata before trying again.")
                    .interfaceFont(.callout).foregroundStyle(.secondary)
                Button("Refresh Item") { model.update(urls: model.urls) }
            }
        }
    }

    private func comparison(with digest: String) -> (text: String, symbol: String)? {
        let invalid = ("Enter 64 hexadecimal digits.", "info.circle")
        guard expected.utf8.prefix(256).count < 256 else { return invalid }
        let input = expected.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return nil }
        guard input.utf8.count == 64, input.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
        else { return invalid }
        return input.lowercased() == digest ? ("Checksum matches", "checkmark.circle")
                                             : ("Checksum differs", "exclamationmark.circle")
    }
}

/// All values already belong to the observation. Expanding this explanation
/// performs no I/O and never subtracts logical sizes from physical volume use.
struct StorageAccountingView: View {
    let bytes: AnalysisByteSubtotals
    let regularFiles: UInt64
    var body: some View {
        DisclosureGroup("Storage accounting") {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(AnalysisByteMetric.allCases, id: \.self) { metric in
                    HStack {
                        Text(title(metric))
                        Spacer()
                        Text(storageMetricText(bytes[metric], files: regularFiles)).monospacedDigit()
                    }.interfaceFont(.caption)
                    let value = bytes[metric]
                    if value.notReturnedCount > 0 || value.failedCount > 0 || value.overflowed {
                        Text("\(value.notReturnedCount) missing · \(value.failedCount) unavailable" + (value.overflowed ? " · total overflowed" : ""))
                            .interfaceFont(.caption2).foregroundStyle(.secondary)
                    }
                }
                Text("These are observed regular-file names. Hard links, APFS clones, compression and sparse files mean logical size and allocated bytes differ. Allocated bytes are not exclusive or reclaimable space. Native volume usage also includes storage this scan cannot attribute; no unknown-byte estimate is invented.")
                    .interfaceFont(.caption).foregroundStyle(.secondary)
            }.padding(.top, 4)
        }.interfaceFont(.callout)
    }
    private func title(_ metric: AnalysisByteMetric) -> String {
        switch metric {
        case .dataLogical: "Logical file data"
        case .allForkLogical: "Logical data + resource forks"
        case .dataAllocated: "Allocated file data"
        case .allForkAllocated: "Allocated data + resource forks"
        }
    }
}

func storageMetricText(_ subtotal: AnalysisMetricSubtotal, files: UInt64) -> String {
    guard let value = subtotal.knownBytes, !subtotal.overflowed else { return "Unavailable" }
    let missing = subtotal.notReturnedCount + subtotal.failedCount
    if files > 0, missing >= files { return "Unknown" }
    let text = storageByteText(value)
    return missing > 0 ? "Known " + text : text
}

private func storageByteText(_ value: UInt64) -> String {
    value > UInt64(Int64.max) ? "\(value) bytes" : FileSizeText.string(Int64(value))
}

/// Shared read-only projection. Drill-down queries the existing catalog only.
struct StorageAttributionView: View {
    private enum Group: String, CaseIterable { case fileTypes = "File Types", roles = "Purpose", layouts = "App Libraries", projects = "Projects", folders = "Folders" }
    private struct Slice {
        let title: String
        let explanation: String
        let bytes: AnalysisByteSubtotals
        let files: UInt64
        let target: StoredAnalysisDrillTarget?
        var purposeTarget: StoredPurposeJourneyTarget? = nil
        var location: StoredPurposeLocation? = nil
    }
    let report: AnalysisAttributionReport
    var compact = false
    var overview = false
    @ObservedObject var drill: StorageBreakdownChartModel
    @ObservedObject private var chartAppearance = StorageChartIntegration.appearance
    var folderRootTitle: String
    var onOpenFullAnalysis: (() -> Void)? = nil
    var onNavigation: (() -> Void)? = nil
    var onRankLargestFiles: ((AnalysisFileType, AnalysisLargestFileMetric) -> Void)? = nil
    var onRankFolderFiles: ((UInt64, AnalysisLargestFileMetric) -> Void)? = nil
    var onRankPurposeFolder: ((StorageBreakdownChartModel.PurposeLocationSelection, AnalysisLargestFileMetric) -> Void)? = nil
    var rankableOverviewTypes: [AnalysisFileType] = []
    var onRankOverviewType: ((AnalysisFileType, AnalysisLargestFileMetric) -> Void)? = nil
    @State private var chosenGroup: Group?
    @State private var allocated = false
    @State private var showsSizeMap = false
    @State private var showsOtherExplanation = false
    @State private var projectFacet = StoredAnalysisFacet.storageRoles
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    private var metric: AnalysisByteMetric { allocated ? .allForkAllocated : .dataLogical }
    private var group: Group {
        if let chosenGroup { return chosenGroup }
        #if DEBUG
        if StorageChartIntegration.startAtFileTypesForQualification { return .fileTypes }
        if StorageChartIntegration.startAtStorageRolesForQualification { return .roles }
        #endif
        return overview || !StoragePurposeJourneyFeature.isEnabled ? .fileTypes : .roles
    }
    private var displayGroup: Group { report.isProvisional ? .fileTypes : group }
    private var baseRows: [Slice] {
        let values: [AnalysisAttributionSlice]
        switch displayGroup {
        case .fileTypes, .folders: values = report.fileTypes
        case .roles: values = report.categories
        case .projects: values = report.projects
        case .layouts: values = drill.applicationLayouts?.attributionSlices(scopeName: folderRootTitle) ?? []
        }
        return values.filter { $0.files > 0 }.map {
            Slice(title: $0.title, explanation: $0.explanation, bytes: $0.bytes, files: $0.files, target: $0.storedTarget,
                purposeTarget: drill.canUsePurposeJourney && $0.storedTarget != .steamLibraries ? $0.purposeTarget : nil)
        }.sorted {
            let a = $0.bytes[metric].knownBytes ?? 0, b = $1.bytes[metric].knownBytes ?? 0
            return a == b ? $0.title < $1.title : a > b
        }
    }
    private func slices(_ breakdown: StoredAnalysisBreakdown) -> [Slice] {
        var values = breakdown.rows.filter { $0.value.counts.regularFiles > 0 }.map {
            Slice(title: $0.title, explanation: $0.explanation, bytes: $0.value.bytes, files: $0.value.counts.regularFiles,
                  target: $0.folder.map { breakdown.target(for: $0) })
        }
        if breakdown.remainder.counts.regularFiles > 0 {
            values.append(.init(title: "Other folders", explanation: "Remaining observed folders. Explore the folder table for individual totals.",
                                bytes: breakdown.remainder.bytes, files: breakdown.remainder.counts.regularFiles, target: nil))
        }
        return values
    }
    private func slices(_ level: StorageBreakdownChartModel.Level) -> [Slice] {
        if let projects = level.purposeProjects {
            return projects.slices(scopeName: folderRootTitle).map {
                Slice(title: $0.title, explanation: $0.explanation, bytes: $0.bytes, files: $0.files, target: nil, purposeTarget: $0.purposeTarget)
            }
        }
        if let locations = level.purposeLocations {
            var values = drill.visiblePurposeLocations.map {
                Slice(title: $0.title(scopeName: folderRootTitle), explanation: $0.recordedPath(scopeName: folderRootTitle)
                    + ($0.matchesWholeRecordedLocation ? ". Select to review this whole recorded location." : ". Includes other purposes; the matching portion cannot authorize moving the whole folder."),
                    bytes: $0.matchingValue.bytes, files: $0.matchingValue.counts.regularFiles, target: nil, location: $0)
            }
            if locations.remainder.counts.regularFiles > 0 {
                values.append(.init(title: "Other locations", explanation: "Remaining matching locations are included in this total. Scan a smaller project folder to inspect them individually.",
                    bytes: locations.remainder.bytes, files: locations.remainder.counts.regularFiles, target: nil))
            }
            return values
        }
        guard let composition = level.composition else { return slices(level.value) }
        return composition.slices(projectFacet).map {
            Slice(title: $0.title, explanation: $0.explanation, bytes: $0.bytes, files: $0.files, target: nil)
        }.sorted { ($0.bytes[metric].knownBytes ?? 0) > ($1.bytes[metric].knownBytes ?? 0) }
    }
    private var rows: [Slice] { report.isProvisional ? baseRows : drill.current.map(slices) ?? baseRows }
    private var overviewTypes: [AnalysisFileType] {
        guard overview, displayGroup == .fileTypes, !report.isProvisional, drill.levels.isEmpty else { return [] }
        return baseRows.compactMap { row in
            guard case .filtered(folder: 0, facet: .fileTypes, key: let key)? = row.target,
                  let type = Int(exactly: key).flatMap(AnalysisFileType.init(rawValue:)), rankableOverviewTypes.contains(type)
            else { return nil }
            return type
        }
    }
    private var backEnabled: Bool { !drill.levels.isEmpty && (group != .folders || drill.levels.count > 1) }
    private var emptyChartMessage: String {
        if !report.hasLayoutAttribution && (displayGroup == .roles || displayGroup == .projects) {
            return "Layout attribution was not completed. File Types and stored folder totals remain available."
        }
        if drill.loading {
            switch displayGroup {
            case .folders: return "Reading stored folder totals…"
            case .layouts: return "Reading stored app library totals…"
            default: return "Reading stored breakdown…"
            }
        }
        if !drill.message.isEmpty { return drill.message }
        if drill.hasConfirmedPurposeChanges && drill.current?.purposeLocations != nil {
            return "Shown locations were moved since this scan. Scan again to update the recorded totals."
        }
        return "No regular-file bytes were observed."
    }
    private func selectGroup(_ value: Group) {
        guard !report.isProvisional, value != group else { return }
        onNavigation?()
        drill.reset(); drill.setMetric(metric)
        if value == .folders { drill.openRootFolder(title: folderRootTitle) }
        if value == .layouts { drill.loadApplicationLayouts() }
        chosenGroup = value
    }
    private func open(_ row: Slice) {
        guard !report.isProvisional, !drill.loading, !drill.locationActionRunning else { return }
        onNavigation?()
        if let location = row.location { drill.selectPurposeLocation(location.id); return }
        drill.setMetric(metric)
        if let purpose = row.purposeTarget { drill.openPurpose(purpose, title: row.title); return }
        guard let target = row.target else { return }
        if displayGroup == .projects && drill.levels.isEmpty { drill.openProject(target, title: row.title) }
        else { drill.open(target, title: row.title) }
    }
    private func sliceID(_ row: Slice, _ index: Int) -> String {
        if let purpose = row.purposeTarget { return StorageChartIntegration.key(purpose) }
        if let location = row.location { return "purpose-location-\(location.id)" }
        return row.target.map(StorageChartIntegration.key) ?? "static-\(index)"
    }
    private func chartFrame(_ values: [Slice], id: String, title: String) -> StorageChartFrame {
        .init(id: id, title: title, slices: values.enumerated().map { index, row in
            .init(id: sliceID(row, index), title: row.title, amount: storageMetricText(row.bytes[metric], files: row.files),
                bytes: row.bytes[metric].overflowed ? nil : row.bytes[metric].knownBytes,
                canOpen: (row.target != nil || row.purposeTarget != nil || row.location != nil) && drill.canBrowse && !drill.loading && !drill.locationActionRunning && !report.isProvisional,
                tint: .init(red: 0.5, green: 0.5, blue: 0.5))
        })
    }
    private var dimensionalFrames: [StorageChartFrame] {
        let root = "root-\(drill.scopeIdentity?.uuidString ?? "provisional")-\(displayGroup.rawValue)-\(allocated)"
        var frames = displayGroup == .folders && !report.isProvisional ? []
            : [chartFrame(baseRows, id: root, title: displayGroup.rawValue)]
        if !report.isProvisional {
            frames += drill.levels.map { level in
                let key = level.purposeTarget.map(StorageChartIntegration.key) ?? level.target.map(StorageChartIntegration.key) ?? level.id.uuidString
                return chartFrame(slices(level), id: key, title: level.title)
            }
        }
        return StorageChartIntegration.colored(frames)
    }
    private func returnToFrame(_ index: Int) {
        onNavigation?()
        drill.returnToLevelCount(displayGroup == .folders ? index + 1 : index)
    }
    private func openNativeSlice(_ index: Int, frames: [StorageChartFrame]) {
        guard let current = frames.last, current.slices.indices.contains(index),
              let row = rows.enumerated().first(where: { sliceID($0.element, $0.offset) == current.slices[index].id })?.element else { return }
        open(row)
    }
    private func explanation(for slice: StorageChartSlice) -> String {
        rows.enumerated().first { sliceID($0.element, $0.offset) == slice.id }?.element.explanation
            ?? "Remaining observed groups; individual totals are available in the full folder table."
    }
    private var nativeBreadcrumbs: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
              if displayGroup == .folders && drill.levels.count == 1 {
                Text(folderRootTitle).fontWeight(.semibold)
              } else {
                Button(displayGroup == .folders ? folderRootTitle : displayGroup.rawValue) { returnToFrame(0) }.buttonStyle(.plain)
                ForEach(Array(drill.levels.dropLast().enumerated()), id: \.element.id) { index, level in
                    if displayGroup != .folders || index > 0 {
                        Image(systemName: "chevron.right").interfaceFont(.caption2).foregroundStyle(.secondary)
                        Button(level.title) { onNavigation?(); drill.returnToLevelCount(index + 1) }.buttonStyle(.plain)
                    }
                }
                Image(systemName: "chevron.right").interfaceFont(.caption2).foregroundStyle(.secondary)
                Text(drill.current?.title ?? "").fontWeight(.semibold)
              }
            }.lineLimit(1)
        }.scrollIndicators(.hidden).interfaceFont(.caption)
    }
    private var sizePicker: some View {
        Picker("Size", selection: $allocated) { Text("File size").tag(false); Text("On disk").tag(true) }.frame(maxWidth: 210)
            .help("File size counts file data. On disk shows reported allocation, including resource forks. Shared blocks, hard links and snapshots mean neither is space guaranteed to be freed by deletion.")
    }
    /// Navigation controls and query details live beside the chart, so revealing
    /// a breadcrumb cannot move the chart under the pointer.
    @ViewBuilder private func breakdownContext(chartReady: Bool) -> some View {
        if !report.isProvisional, displayGroup == .projects {
            Text(drill.levels.isEmpty ? "Recognized project roots" : drill.current?.composition != nil ? "Project composition" : "Recorded folders within this project")
                .interfaceFont(.callout.weight(.medium))
            Text("Select a project to see what’s inside.").interfaceFont(.caption).foregroundStyle(.secondary)
                .help("Projects are recognized from marker names. Nested projects keep their own totals. Folder browsing is available separately.")
            if drill.current?.composition != nil {
                HStack {
                    Picker("Within project", selection: $projectFacet) {
                        Text("Purpose").tag(StoredAnalysisFacet.storageRoles)
                        Text("File Types").tag(StoredAnalysisFacet.fileTypes)
                    }.pickerStyle(.menu).fixedSize()
                    Spacer(minLength: 8)
                    Button("Browse Recorded Folders…") { onNavigation?(); drill.browseRecordedProjectFolders() }.disabled(drill.loading)
                }
            }
        }
        if drill.current?.purposeProjects != nil {
            Text("Inside project").interfaceFont(.callout.weight(.medium))
                .help("These are the selected purpose’s files inside recognized project folders. Shared and outside-project locations stay separate. This does not establish ownership or active use.")
        } else if drill.current?.purposeLocations != nil {
            Text("Matching locations").interfaceFont(.callout.weight(.medium))
            Text("Choose one location to inspect. Folder browsing stays separate.").interfaceFont(.caption).foregroundStyle(.secondary)
        }
        if !report.isProvisional, let level = drill.current {
            HStack(spacing: 8) {
                Button { onNavigation?(); drill.back() } label: { Image(systemName: "chevron.left") }.disabled(!backEnabled).help("Previous breakdown")
                nativeBreadcrumbs
                Spacer()
                Text(storageMetricText(level.value.value.bytes[metric], files: level.value.value.counts.regularFiles))
                    .interfaceFont(.caption).monospacedDigit()
            }
        }
        if overview, drill.offersOpenCurrentFolder {
            Button("Open Folder in Traverse") { drill.openCurrentFolder() }
                .disabled(drill.loading || drill.locationActionRunning)
                .accessibilityIdentifier("storage-open-chart-folder")
        }
        let types = overviewTypes
        if let onRankOverviewType, !types.isEmpty {
            Menu("Largest by Type") {
                ForEach(types, id: \.self) { type in
                    Button(type.title) { onRankOverviewType(type, allocated ? .allocated : .logical) }
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .disabled(drill.loading || drill.locationActionRunning)
            .accessibilityIdentifier("analysis-largest-by-type")
        }
        if let onRankLargestFiles, case .filtered(folder: 0, facet: .fileTypes, key: let key)? = drill.current?.target,
           let type = Int(exactly: key).flatMap(AnalysisFileType.init(rawValue:)) {
            Button("Show Largest Files") { onRankLargestFiles(type, allocated ? .allocated : .logical) }
                .disabled(drill.loading || drill.locationActionRunning)
                .accessibilityIdentifier("analysis-largest-from-chart")
        }
        if let onRankFolderFiles, case .folder(let folder)? = drill.current?.target, folder != 0 {
            Button("Largest Files in This Folder") { onRankFolderFiles(folder, allocated ? .allocated : .logical) }
                .disabled(drill.loading || drill.locationActionRunning)
                .accessibilityIdentifier("analysis-largest-folder-from-chart")
        }
        if !drill.message.isEmpty && chartReady { Text(drill.message).interfaceFont(.caption).foregroundStyle(.secondary) }
        if drill.canExplainOther {
            Button("Why are these files Other?") { showsOtherExplanation = true; drill.explainOther() }
                .disabled(drill.loading).help("Explain filename patterns and storage roles using this scan; no rescan or file-content reads.")
                .accessibilityIdentifier("storage-explain-other")
                .popover(isPresented: $showsOtherExplanation, arrowEdge: .top) {
                    if let explanation = drill.current?.otherExplanation {
                        StorageOtherExplanationView(value: explanation, metric: metric).padding(10).frame(width: compact ? 360 : 420)
                    } else {
                        VStack(alignment: .leading, spacing: 10) {
                            if drill.loading { ProgressView("Reading stored explanation…").controlSize(.small) }
                            else { Text(drill.message.isEmpty ? "This explanation is unavailable. Select Other again." : drill.message).interfaceFont(.callout) }
                            Text("No new scan or file-content reads.").interfaceFont(.caption).foregroundStyle(.secondary)
                        }.padding(18).frame(width: 300, alignment: .leading)
                    }
                }
        }
    }
    var body: some View {
        let frames = dimensionalFrames
        let missingLayout = !report.hasLayoutAttribution && (displayGroup == .roles || displayGroup == .projects)
        let chartReady = !missingLayout && !rows.isEmpty && !frames.isEmpty && frames.last?.slices.isEmpty == false
        let presentedFrames = chartReady ? frames : []
        let chartHeight: CGFloat = compact || overview ? 220 : 300
        let showsMap = overview && showsSizeMap && !report.isProvisional
        let content = VStack(alignment: .leading, spacing: 10) {
            if report.isProvisional {
                Text("Counted so far").interfaceFont(.callout.weight(.semibold))
            }
            HStack {
              Picker("Group", selection: Binding(get: { displayGroup }, set: { selectGroup($0) })) {
                ForEach(Group.allCases.filter { ($0 != .folders || drill.canBrowse) && ($0 != .layouts || drill.canShowApplicationLayouts) }, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.menu).fixedSize(horizontal: true, vertical: false).disabled(report.isProvisional)
                .help(report.isProvisional ? "More views and folder details become available when scanning finishes." : "File Types groups by filename. Purpose and App Libraries use known folder layouts. Projects opens each recognized project’s own composition. These are clues, not a cleanup recommendation.")
              if overview {
                  Spacer()
                  DelayedActivityIndicator(active: drill.loading && chartReady, label: "Loading stored totals")
                  if !report.isProvisional {
                      Picker("Chart view", selection: $showsSizeMap) {
                          Text("Ring").tag(false)
                          Text("Map").tag(true)
                      }.pickerStyle(.segmented).labelsHidden().frame(width: 138)
                          .accessibilityIdentifier("storage-chart-view")
                          .help("Use rectangles or a ring to compare observed sizes.")
                  }
                  sizePicker
              }
            }
            if !overview { HStack {
                sizePicker
                Spacer()
                DelayedActivityIndicator(active: drill.loading && chartReady, label: "Loading stored totals")
            } }
            HStack(alignment: .top, spacing: 18) {
                    ZStack {
                        if showsMap {
                            if let frame = presentedFrames.last {
                                StorageTileMap(slices: frame.slices, onOpen: { openNativeSlice($0, frames: frames) })
                            }
                        } else {
                            StorageDimensionalChart(frames: presentedFrames, scopeIdentity: drill.scopeIdentity, style: chartAppearance.style,
                                interactive: chartReady && !report.isProvisional && !drill.loading,
                                reduceMotion: reduceMotion || !chartAppearance.motion.allows(.charts),
                                reduceTransparency: reduceTransparency, motionMode: chartAppearance.motion.mode,
                                onOpen: { openNativeSlice($0, frames: frames) },
                                onReturn: returnToFrame, onStyle: { chartAppearance.choose($0) })
                                .opacity(chartReady ? 1 : 0).accessibilityHidden(!chartReady)
                        }
                        if !chartReady {
                            VStack(spacing: 8) {
                                DelayedActivityIndicator(active: drill.loading)
                                Text(emptyChartMessage).interfaceFont(.caption).multilineTextAlignment(.center)
                                    .foregroundStyle(.secondary)
                            }.padding(12).accessibilityIdentifier("storage-chart-placeholder")
                        }
                    }.frame(width: showsMap ? 325 : compact ? 200 : overview ? 250 : 300, height: chartHeight)
                    VStack(alignment: .leading, spacing: 5) {
                      breakdownContext(chartReady: chartReady)
                      if chartReady, let frame = frames.last {
                        ForEach(Array(frame.slices.prefix(compact ? 5 : 15).enumerated()), id: \.element.id) { index, slice in
                            if slice.canOpen {
                                Button { openNativeSlice(index, frames: frames) } label: { nativeLegend(slice) }
                                    .buttonStyle(.plain).disabled(drill.loading).help(explanation(for: slice) + " Open stored breakdown.")
                            } else { nativeLegend(slice).help(explanation(for: slice)) }
                        }
                        if compact && frame.slices.count > 5 { Text("\(frame.slices.count - 5) more groups in Full Analysis").interfaceFont(.caption).foregroundStyle(.secondary) }
                        if displayGroup == .layouts, drill.levels.isEmpty, baseRows.count > 5 {
                            Menu("All \(baseRows.count) layouts") {
                                ForEach(Array(baseRows.enumerated()), id: \.offset) { _, row in
                                    Button("\(row.title) · \(storageMetricText(row.bytes[metric], files: row.files))") { open(row) }
                                }
                            }.fixedSize(horizontal: true, vertical: false).disabled(drill.loading)
                        }
                      }
                      if let selection = drill.selectedPurposeLocation {
                          purposeLocationDetails(selection)
                      }
                    }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(minHeight: chartHeight, alignment: .top)
            if !drill.locationMessage.isEmpty { Text(drill.locationMessage).interfaceFont(.caption).foregroundStyle(.secondary) }
            if drill.hasConfirmedPurposeChanges, drill.current?.purposeTarget != nil {
                Text("Confirmed moved locations are hidden · sizes remain recorded until the next scan.").interfaceFont(.caption).foregroundStyle(.secondary)
            }
            Text(report.isProvisional ? "The chart shows counted files, not scan progress." : report.isComplete ? "Sizes from this scan" : "Counted files only · some items weren’t included")
                .interfaceFont(.caption).foregroundStyle(.secondary)
            if displayGroup == .projects {
                Text("\(report.projectCount) observed project scopes · nested projects excluded from their parent.").interfaceFont(.caption).foregroundStyle(.secondary)
            } else if displayGroup == .fileTypes {
                Text("Grouped by filename.").interfaceFont(.caption).foregroundStyle(.secondary)
                    .help("File contents were not read. Unfamiliar or missing extensions remain Other.")
            } else if displayGroup == .roles {
                Text("Purpose is inferred from folder layouts.").interfaceFont(.caption).foregroundStyle(.secondary)
                    .help("These hints do not verify app ownership or cleanup safety. Select a section to inspect its stored subtotals.")
            } else if displayGroup == .layouts {
                Text("Recognized app and library folders.").interfaceFont(.caption).foregroundStyle(.secondary)
                    .help("An alternate view of the same counted files. Unclassified layouts lack a supported rule or enough context. No file contents or manifests were read.")
            } else {
                Text("Select a chart segment or folder row to explore stored subtotals. Other folders remain available in the full folder table.").interfaceFont(.caption).foregroundStyle(.secondary)
            }
            if report.crossFolderHardlinkObjects > 0 {
                let count = report.crossFolderHardlinkObjects
                let summary = count == 1 ? "One file has names in multiple folders." : "\(count.formatted()) files have names in multiple folders."
                Text(summary + " Group totals may overlap physical storage.").interfaceFont(.caption).foregroundStyle(.secondary)
            } else if !report.crossFolderHardlinkCountIsKnown {
                Text("Shared storage may be counted more than once.").interfaceFont(.caption).foregroundStyle(.secondary)
                    .help("Hard links and shared APFS data can overlap physical storage. These totals do not measure exclusive or reclaimable space.")
            }
        }
        .onChange(of: allocated) { _, _ in drill.setMetric(metric) }
        .onChange(of: drill.current?.id) { _, _ in showsOtherExplanation = false }
        .onDisappear { showsOtherExplanation = false }
        .onChange(of: drill.scopeIdentity) { _, _ in
            if group == .folders && drill.canBrowse { drill.openRootFolder(title: folderRootTitle) }
            if group == .layouts && drill.canShowApplicationLayouts { drill.loadApplicationLayouts() }
        }
        .onChange(of: drill.canBrowse) { _, available in if !available && group == .folders { chosenGroup = .fileTypes } }
        .onChange(of: drill.canShowApplicationLayouts) { _, available in if !available && group == .layouts { chosenGroup = .fileTypes } }
        #if DEBUG
        return content.onReceive(StorageChartIntegration.groupSelectionForQualification) { selection in
            let (scope, name) = selection
            if (compact || overview) && drill.scopeIdentity == scope, let value = Group(rawValue: name) { selectGroup(value) }
        }
        #else
        return content
        #endif
    }
    @ViewBuilder private func purposeLocationDetails(_ selection: StorageBreakdownChartModel.PurposeLocationSelection) -> some View {
        let location = selection.location
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 12) {
                    purposeLocationHeading(location)
                    Spacer(minLength: 6)
                    purposeLocationActions(selection)
                }
                VStack(alignment: .leading, spacing: 8) {
                    purposeLocationHeading(location)
                    purposeLocationActions(selection)
                }
            }
            Text(location.recordedPath(scopeName: folderRootTitle)).interfaceFont(.caption).foregroundStyle(.secondary)
                .lineLimit(3).textSelection(.enabled)
                .help("Recorded location label. An ellipsis means earlier components are hidden. Actions resolve the exact recorded identity and check the current location; this label is never used as a path.")
            if !location.matchesWholeRecordedLocation {
                Text("The matching portion is \(storageMetricText(location.matchingValue.bytes[metric], files: location.matchingValue.counts.regularFiles)); the whole recorded folder is \(storageMetricText(location.wholeRecordedValue.bytes[metric], files: location.wholeRecordedValue.counts.regularFiles)). Open it to choose specific items.")
                    .interfaceFont(.caption).foregroundStyle(.secondary)
            }
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            .toolPageEntrance(location.id, enabled: chartAppearance.motion.allows(.pages), mode: chartAppearance.motion.mode, initiallyRevealed: false)
    }
    private func purposeLocationHeading(_ location: StoredPurposeLocation) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 7) {
                Image(systemName: "folder")
                Text(location.title(scopeName: folderRootTitle)).fontWeight(.medium)
                if !location.matchesWholeRecordedLocation { Text("Mixed").foregroundStyle(.secondary) }
            }.interfaceFont(.callout)
            if location.matchesWholeRecordedLocation {
                Text("\(storageMetricText(location.wholeRecordedValue.bytes[metric], files: location.wholeRecordedValue.counts.regularFiles)) · \(location.wholeRecordedValue.counts.regularFiles.formatted()) recorded \(location.wholeRecordedValue.counts.regularFiles == 1 ? "file" : "files")")
                    .interfaceFont(.caption).monospacedDigit()
                    .help(location.isSourceRoot ? "Scan and drive roots stay protected." : "Review acts on the entire folder. Apps may still need these files; current contents and access are checked again.")
            }
        }
    }
    @ViewBuilder private func purposeLocationActions(_ selection: StorageBreakdownChartModel.PurposeLocationSelection) -> some View {
        if drill.onLocationAction != nil || onRankPurposeFolder != nil && !selection.location.isSourceRoot {
            ViewThatFits(in: .horizontal) {
                purposeLocationButtons(selection, vertical: false)
                purposeLocationButtons(selection, vertical: true)
            }
        } else if let onOpenFullAnalysis {
            Button("Open Full Analysis") { onOpenFullAnalysis() }
        }
    }
    @ViewBuilder private func purposeLocationButtons(_ selection: StorageBreakdownChartModel.PurposeLocationSelection, vertical: Bool) -> some View {
        let location = selection.location
        let content = SwiftUI.Group {
            if let onRankPurposeFolder, !location.isSourceRoot {
                Button("Largest Files in This Folder") { onRankPurposeFolder(selection, allocated ? .allocated : .logical) }
                    .disabled(drill.loading || drill.locationActionRunning)
                    .help("Rank all files recorded in this folder, including files with another purpose.")
            }
            if drill.onLocationAction != nil {
                Button("Show in Explorer") { drill.actOnPurposeLocation(selection, action: .showInExplorer) }
                    .disabled(!drill.canActOnPurposeLocation(selection, action: .showInExplorer))
                Menu("More") {
                    Button("Properties") { drill.actOnPurposeLocation(selection, action: .properties) }
                        .disabled(!drill.canActOnPurposeLocation(selection, action: .properties))
                    Button("Copy Path") { drill.actOnPurposeLocation(selection, action: .copyPath) }
                        .disabled(!drill.canActOnPurposeLocation(selection, action: .copyPath))
                }
            }
            if drill.onLocationAction != nil, StoredLocationAction.reviewTrash.availableInCurrentBuild,
               location.matchesWholeRecordedLocation, !location.isSourceRoot {
                Button("Review whole folder…") { drill.actOnPurposeLocation(selection, action: .reviewTrash) }
                    .disabled(!drill.canActOnPurposeLocation(selection, action: .reviewTrash))
                    .help("Review moving the entire folder to Trash, including files outside this filter.")
                    .background {
                        #if DEBUG
                        if StoragePurposeLocationProbe.enabled { StoragePurposeReviewBounds(node: location.id) }
                        #endif
                    }
            }
        }
        if vertical { VStack(alignment: .leading, spacing: 7) { content } }
        else { HStack(spacing: 8) { content } }
    }
    #if DEBUG
    static func verificationView(report: AnalysisAttributionReport, drill: StorageBreakdownChartModel) -> Self {
        var view = Self(report: report, drill: drill, folderRootTitle: "Generated layout sample")
        view._chosenGroup = State(initialValue: .roles)
        return view
    }
    static func applicationLayoutsVerificationView(report: AnalysisAttributionReport, drill: StorageBreakdownChartModel) -> Self {
        var view = Self(report: report, drill: drill, folderRootTitle: "Generated layout sample")
        view._chosenGroup = State(initialValue: .layouts)
        return view
    }
    #endif
    private func nativeLegend(_ slice: StorageChartSlice) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Circle().fill(Color(red: slice.tint.red, green: slice.tint.green, blue: slice.tint.blue)).frame(width: 7, height: 7)
            Text(slice.title).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            Text(slice.amount).monospacedDigit()
            if slice.canOpen { Image(systemName: slice.id.hasPrefix("purpose-location-") ? "info.circle" : "chevron.right").interfaceFont(.caption2).foregroundStyle(.secondary) }
        }.interfaceFont(.caption).contentShape(Rectangle()).accessibilityElement(children: .combine)
    }
}

struct AppStorageAccountingView: View {
    let rows: [AppStorageComponent]
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("App-owned components").interfaceFont(.headline)
            Text("Declared app-state components and the separately measured temporary-analysis pool. These interval observations do not add to the directory chart or describe reclaimable space.")
                .interfaceFont(.caption).foregroundStyle(.secondary)
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(row.title).interfaceFont(.callout.weight(.medium))
                        Spacer()
                        Text(row.logical).monospacedDigit().interfaceFont(.callout)
                    }
                    Text("Observed allocation: \(row.allocation)").interfaceFont(.caption)
                    Text(row.note).interfaceFont(.caption).foregroundStyle(.secondary)
                }.accessibilityElement(children: .combine)
            }
        }
    }
}
