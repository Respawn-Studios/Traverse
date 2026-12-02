import Darwin
import FileOperations
import Foundation
import os

/// A single, checked request to release a fully synced file's local download.
/// macOS keeps authority over the cache and reports availability separately.
@_spi(ApplicationOwnership)
public final class ICloudDownloadRemoval: Sendable, CustomReflectable {
    public enum Outcome: Equatable, Sendable { case requested, noLongerEligible, unconfirmed }

    public let url: URL
    private let parent: EntrySnapshot
    private let file: EntrySnapshot
    private let flags: UInt32
    private let submitted = OSAllocatedUnfairLock(initialState: false)

    init?(at url: URL, in parent: DirectoryAnchor, observing info: stat,
          item: LocalCloudAvailability.ICloudItem, isSyncPaused: Bool?) {
        guard Self.isEligible(item, isSyncPaused: isSyncPaused), Self.isEligible(info), info.st_dev == parent.device else { return nil }
        self.url = url
        self.parent = parent.identity
        file = EntrySnapshot(info)
        flags = info.st_flags
    }

    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .class) }

    static func isEligible(_ item: LocalCloudAvailability.ICloudItem, isSyncPaused: Bool?) -> Bool {
        if #available(macOS 26, *), isSyncPaused != false { return false }
        return item.status == .current && item.isUploaded == true && item.isUploading == false && !item.uploadFailed
            && item.downloadRequested == false && item.isDownloading == false && !item.downloadFailed
            && item.hasConflicts == false && item.isExcludedFromSync == false
    }

    private static func isEligible(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_uid == geteuid() && info.st_nlink == 1
            && info.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK | UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) == 0
    }

    func request(check: () throws -> Void, readStatus: (URL) throws -> Bool = nativeAdmitsRemoval,
                 evict: (URL) throws -> Void = { try FileManager.default.evictUbiquitousItem(at: $0) }) throws -> Outcome {
        try withoutMaterialization {
            try check()
            let anchor = try DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
            guard anchor.isOnLocalVolume, anchor.identity.sameObject(as: parent) else { return .noLongerEligible }
            let name = url.lastPathComponent
            func matches(_ info: stat) -> Bool {
                Self.isEligible(info) && info.st_flags == flags && EntrySnapshot(info) == file
            }
            func nameIsCurrent() throws -> Bool {
                try anchor.validate()
                var named = stat()
                return fstatat(anchor.fd, name, &named, AT_SYMLINK_NOFOLLOW) == 0 && matches(named)
            }
            guard try nameIsCurrent() else { return .noLongerEligible }
            let descriptor = openat(anchor.fd, name, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { return .noLongerEligible }
            defer { close(descriptor) }
            var held = stat()
            guard fstat(descriptor, &held) == 0, matches(held),
                  try readStatus(URL(fileURLWithPath: url.path)) else { return .noLongerEligible }
            try check()
            guard fstat(descriptor, &held) == 0, matches(held), try nameIsCurrent() else { return .noLongerEligible }
            try check()
            guard submitted.withLock({ used in
                guard !used else { return false }
                used = true
                return true
            }) else { return .noLongerEligible }
            do {
                try evict(url)
                return .requested
            } catch { return .unconfirmed }
        }
    }

    private static func nativeAdmitsRemoval(_ url: URL) throws -> Bool {
        guard case .iCloud(let item) = try LocalCloudAvailability.NativeItem.read(at: url) else { return false }
        let sync = try LocalCloudAvailability.ICloudSyncState.read(at: url)
        let values = try url.resourceValues(forKeys: [.isAliasFileKey])
        return values.isAliasFile == false && isEligible(item, isSyncPaused: sync?.isPaused)
    }

    #if DEBUG
    public static func generatedForProperties(at url: URL) throws -> ICloudDownloadRemoval? {
        try withoutMaterialization {
            let parent = try DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
            var info = stat()
            guard fstatat(parent.fd, url.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
            let item = LocalCloudAvailability.ICloudItem(status: .current, downloadRequested: false, isDownloading: false,
                isUploaded: true, isUploading: false, hasConflicts: false, isExcludedFromSync: false)
            return .init(at: url, in: parent, observing: info, item: item, isSyncPaused: false)
        }
    }
    #endif
}
