import AppKit
@_spi(ApplicationOwnership) import DiskImages
import Combine
import Darwin
import ExplorerCore
import FileOperations
import Foundation
import SwiftUI
@_spi(ApplicationOwnership) import LocalStorage
@_spi(ApplicationOwnership) import StorageAnalysis

enum ICloudDownloadRemovalFeature {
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
    var symlinkTarget: String?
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

    let totals: [Category: Int]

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
    let queue: OperationQueue
    let retainAccess: @MainActor @Sendable ([URL]) async -> (any Sendable)?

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

    static func observe(_ url: URL, index: Int, isSingleSelection: Bool,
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
        } else if isLink {
            let capacity = min(max(Int(info.st_size) + 1, 256), 4_096)
            var buffer = [UInt8](repeating: 0, count: capacity)
            let count = url.withUnsafeFileSystemRepresentation { path -> Int in
                guard let path else { return -1 }
                return buffer.withUnsafeMutableBytes { raw in
                    guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return -1 }
                    return Darwin.readlink(path, base, raw.count)
                }
            }
            if count > 0, count <= buffer.count {
                observation.symlinkTarget = String(decoding: buffer.prefix(count), as: UTF8.self)
            }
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
    static func unsharedAllocation(at url: URL, matching expected: stat, upTo allocated: UInt64) -> UInt64? {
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

final class PropertiesReadCancellation: @unchecked Sendable {
    let lock = NSLock()
    var cancelled = false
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
    struct CloudDownloadCandidate {
        let url: URL
        let selection: InlineOnlineFile
        let identity: FilePropertyObservation.Identity
    }
    struct CloudRemovalCandidate {
        let selection: ICloudDownloadRemoval
        let identity: FilePropertyObservation.Identity
        let url: URL
    }
    struct CloudRemovalReview {
        let candidates: [CloudRemovalCandidate]
        let revision: UUID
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
    @Published private(set) var checksum: ChecksumState = .idle {
        didSet {
            if case .calculated = checksum {} else { checksumReport = nil }
        }
    }
    @Published private(set) var checksumReport: FileChecksumReport?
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
    weak var settings: BrowserSettings?
    var allowsDetailMotion: Bool { settings?.motion.allows(.pages) ?? true }
    var detailMotionMode: BrowserMotionMode { settings?.motion.mode ?? .full }
    var scopePreferenceSubscription: AnyCancellable?
    @Published private(set) var analysisMetadataPolicy: AnalysisMetadataPolicy?
    var displayedAnalysisPolicy: AnalysisMetadataPolicy?
    var opensFullAnalysisAfterRestore = false
    let analysisOwner = UUID()
    let chartDrill = StorageBreakdownChartModel()
    var recordedQueries: RecordedAnalysisQueries?
    let analysisAccess: @MainActor ([URL]) async -> (any Sendable)?
    let diskImageVerificationDirectory: URL?
    var hasAPFSVerificationStorage: Bool { diskImageVerificationDirectory != nil }
    let reader: any FilePropertiesReading
    let fileSystem: LocalFileSystem
    var loadTask: Task<Void, Never>?
    var checksumTask: Task<Void, Never>?
    var cloudDownloadTask: Task<Void, Never>?
    var cloudVersionTask: Task<Void, Never>?
    var cloudRemovalTask: Task<Void, Never>?
    var requestedCloudRemovals: [URL: FilePropertyObservation.Identity] = [:]
    let permitsCloudDownloadRemoval: @MainActor () -> Bool
    #if DEBUG
    var cloudRemovalForVerification: ((ICloudDownloadRemoval) async throws -> ICloudDownloadRemoval.Outcome)?
    #endif
    var requestedCloudDownloads: [URL: FilePropertyObservation.Identity] = [:]
    var onCloudAvailabilityChanged: ((Set<URL>) -> Void)?
    var metadataRevision = UUID()
    var revision = UUID()
    struct CloudFinderItem: Equatable {
        let url: URL
        let identity: FilePropertyObservation.Identity
    }
    var cloudFinderRevision = UUID()
    var pendingFinderReturn: CloudFinderItem?
    let copyPaths: ([URL]) -> Void
    let copyText: ((String) -> Void)?
    let revealInFinder: ((URL) -> Bool)?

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

    func withDiskImageAccess<Result>(_ source: DiskImageSource,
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

    static func removalFeedback(total: Int, accepted: Int, skipped: Int, unconfirmed: Int, unavailable: Int) -> String {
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

    func checkVersionMetadata(_ selection: ICloudVersionSelection, online: Bool) {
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

    func finishVersionCheck() {
        cloudVersionTask = nil
        if cloudVersions == .checking || cloudVersions == .stopping { cloudVersions = .idle }
        if onlineCloudVersions == .checking || onlineCloudVersions == .stopping { onlineCloudVersions = .idle }
    }

    func retireVersionCheck() {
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

    var cloudFinderItem: CloudFinderItem? {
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

    var cloudDownloads: [CloudDownloadCandidate] {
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

    func watchRequestedDownloads() {
        guard loadTask == nil, !requestedCloudDownloads.isEmpty else { return }
        loadMetadata(checkingAvailability: true, watchingDownloads: true)
    }

    func stopWatchingDownloads() {
        if isWatchingDownloads { loadTask?.cancel() }
    }

    func loadMetadata(checkingAvailability: Bool, watchingDownloads: Bool = false,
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

    func presentMetadata(_ report: FilePropertiesReport, checkingAvailability: Bool) {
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

    func closeStorageAnalysis() {
        // Closing the coordinator can publish its final stopped observation.
        // Reject that callback before it can reconfigure this closed chart.
        revision = UUID()
        opensFullAnalysisAfterRestore = false
        chartDrill.close()
        recordedQueries = nil
        ApplicationStorageAnalysis.shared.closeProperties(owner: analysisOwner)
    }

    func resetAnalysisPresentation() {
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
                let report = try await fileSystem.checksums(for: selection, retaining: access)
                guard self?.revision == ticket, !Task.isCancelled,
                      let sha256 = report.digests[.sha256] else { return }
                self?.checksumReport = report
                self?.checksum = .calculated(sha256)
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
    func acceptStorageAnalysis(_ value: FolderSummaryValue, attribution incomingAttribution: AnalysisAttributionReport?, token: UUID,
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
    func showFullAnalysisUnavailable() {
        if let previous = analysisValue {
            analysisValue = .init(counts: previous.counts, bytes: previous.bytes, isRunning: false,
                isComplete: previous.isComplete,
                message: "The full breakdown could not be reopened. Choose \(storageScanActionTitle) to check this folder.",
                observedAt: previous.observedAt, scanStatus: previous.scanStatus, coverage: previous.coverage,
                observationIsPrevious: previous.counts != nil, scanElapsed: previous.scanElapsed)
        }
    }
}
