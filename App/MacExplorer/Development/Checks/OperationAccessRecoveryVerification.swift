#if DEBUG || TRAVERSE_SFTP_EDITOR_QA || TRAVERSE_ARCHIVE_DRIVE_QA
import Darwin
@_spi(ApplicationOwnership) @_spi(Qualification) @_spi(ArchiveProduction) @testable import NetworkStorage
@_spi(ApplicationOwnership) @_spi(Qualification) @_spi(ArchiveProduction) @testable import CloudStorage
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) import ArchiveStorage
@_spi(ApplicationOwnership) import DiskImages
import Foundation

/// Shared bounded reads for these generated access/recovery fixtures only.
enum OperationAccessFixtureIO {
    nonisolated static func readRegular(_ url: URL, maximum: Int) -> Data? {
        guard maximum > 0, maximum <= 32 << 20 else { return nil }
        return withRegularFile(url, maximum: maximum) { fd, length in
            var bytes = [UInt8](repeating: 0, count: length), offset = 0
            while offset < bytes.count {
                let count = bytes.withUnsafeMutableBytes { raw in
                    Darwin.read(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                }
                guard count > 0 else { return nil }
                offset += count
            }
            return Data(bytes)
        }
    }

    nonisolated static func matchesRegular(_ url: URL, bytes: Data) -> Bool {
        guard !bytes.isEmpty, bytes.count <= 256 << 20 else { return false }
        return withRegularFile(url, maximum: bytes.count) { fd, length in
            guard length == bytes.count else { return false }
            var offset = 0
            var chunk = [UInt8](repeating: 0, count: min(length, 64 << 10))
            return bytes.withUnsafeBytes { expected in
                while offset < length {
                    let count = chunk.withUnsafeMutableBytes { raw -> Int in
                        let count = Darwin.read(fd, raw.baseAddress!, min(raw.count, length - offset))
                        guard count > 0, memcmp(raw.baseAddress!, expected.baseAddress!.advanced(by: offset), count) == 0 else { return 0 }
                        return count
                    }
                    guard count > 0 else { return false }
                    offset += count
                }
                return true
            }
        } ?? false
    }

    private nonisolated static func withRegularFile<Value>(_ url: URL, maximum: Int,
        _ read: (Int32, Int) -> Value?) -> Value? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var before = stat(), after = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_uid == geteuid(), before.st_nlink == 1,
              before.st_size > 0, UInt64(before.st_size) <= UInt64(maximum) else { return nil }
        guard let value = read(fd, Int(before.st_size)), fstat(fd, &after) == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { return nil }
        return value
    }
}

#endif

#if DEBUG
import AppKit
import CryptoKit
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) @testable import FileOperations
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage

@MainActor enum OperationAccessRecoveryVerification {
    enum FocusedCase: String {
        case driveBrowser = "drive-browser", driveVersionDownload = "drive-version-download", driveVersionRetention = "drive-version-retention"
        case driveVersionCopy = "drive-version-copy"
        case driveVersionDraft = "drive-version-draft"
        case driveWorkspaceHistory = "drive-workspace-history"
        case driveWorkspacePDF = "drive-workspace-pdf"
        case driveFolderColor = "drive-folder-color"
        case driveSharingDetails = "drive-sharing-details"
        case driveComments = "drive-comments"
        case driveMediaProperties = "drive-media-properties"
        case driveFileShortcut = "drive-file-shortcut"
        case sharedDrives = "shared-drives", driveTrash = "drive-trash"
        case driveChildFolderDrop = "drive-child-folder-drop"
        case driveFolderTrash = "drive-folder-trash"
        case sharedDriveTrash = "shared-drive-trash"
        case drivePaneMove = "drive-pane-move"
        case driveFolderDownload = "drive-folder-download"
        case driveFolderPaneCopy = "drive-folder-pane-copy"
        case driveCrossAccountFolderCopy = "drive-cross-account-folder-copy"
        case driveNextcloudFolderCopy = "drive-nextcloud-folder-copy"
        case driveOneDrivePaneCopy = "drive-onedrive-pane-copy"
        case driveOneDriveNestedPaneCopy = "drive-onedrive-nested-pane-copy"
        case oneDriveDrivePaneCopy = "onedrive-drive-pane-copy"
        case oneDriveDriveNestedPaneCopy = "onedrive-drive-nested-pane-copy"
        case driveSignIn = "drive-sign-in"
        case diskImageCreate = "disk-image-create"
        case diskImageCreateMBR = "disk-image-create-mbr"
        case diskImageCreateFourKiB = "disk-image-create-4kn"
        case diskImageCreateFiles = "disk-image-create-files"
        case diskImageCreateFAT32FourKiB = "disk-image-create-fat32-4kn"
        case diskImageCreateFAT16Files = "disk-image-create-fat16-files"
        case diskImageCreateExFATFiles = "disk-image-create-exfat-files"
        case diskImageCreateExFATFourKiB = "disk-image-create-exfat-4kn"
        case diskImageCreateEFIFiles = "disk-image-create-efi-files"
        case diskImageCreateUDIFFiles = "disk-image-create-udif-files"
        case diskImageCreateHFS = "disk-image-create-hfs"
        case diskImageCreateAPFS = "disk-image-create-apfs"
        case diskImageCreateAPFSAllocation = "disk-image-create-apfs-allocation"
        case diskImageCreateAPFSPair = "disk-image-create-apfs-pair"
        case diskImageCreateAPFSFAT32 = "disk-image-create-apfs-fat32"
        case diskImageCreateTwoAPFS = "disk-image-create-two-apfs"
        case diskImageCreateHFSFiles = "disk-image-create-hfs-files"
        case diskImageCreateExt4Files = "disk-image-create-ext4-files"
        case diskImageCopyExt4Partition = "disk-image-copy-ext4-partition"
        case diskImageCopyQCOW2Partition = "disk-image-copy-qcow2-partition"
        case diskImageCopyMBRQCOW2Partition = "disk-image-copy-mbr-qcow2-partition"
        case diskImageCopyFAT32Partition = "disk-image-copy-fat32-partition-4kn"
        case diskImageCopyNTFSPartition = "disk-image-copy-ntfs-partition"
        case diskImageCreateAppleMap = "disk-image-create-apple-map"
        case diskImageCreateISOFiles = "disk-image-create-iso-files"
        case diskImageRebuildGUIDBackup = "disk-image-rebuild-guid-backup"
        case diskImageRebuildGUIDPrimary = "disk-image-rebuild-guid-primary"
        case diskImageRepairGUIDChecksum = "disk-image-repair-guid-checksum"
        case diskImageRelocateGUIDBackup = "disk-image-relocate-guid-backup"
        case diskImageRebuildProtectiveMBR = "disk-image-rebuild-protective-mbr"
        case diskImageRebuildFAT = "disk-image-rebuild-fat"
        case diskImageRebuildFATFourKiB = "disk-image-rebuild-fat-4kn"
        case diskImageRebuildFAT32Boot = "disk-image-rebuild-fat32-boot"
        case diskImageRebuildFAT32BootFourKiB = "disk-image-rebuild-fat32-boot-4kn"
        case diskImageRebuildFAT32Information = "disk-image-rebuild-fat32-information"
        case diskImageRebuildFAT32InformationFourKiB = "disk-image-rebuild-fat32-information-4kn"
        case diskImageRebuildExFATBackup = "disk-image-rebuild-exfat-backup"
        case diskImageRebuildExFATMain = "disk-image-rebuild-exfat-main"
        case diskImageRebuildExFATFourKiB = "disk-image-rebuild-exfat-4kn"
        case diskImageRenameExFATVolume = "disk-image-rename-exfat-volume"
        case diskImageRenameExFATFourKiB = "disk-image-rename-exfat-4kn"
        case diskImageRenameExFATVHD = "disk-image-rename-exfat-vhd"
        case diskImageRenameExFATVHDX = "disk-image-rename-exfat-vhdx"
        case diskImageRenameExFATDMG = "disk-image-rename-exfat-dmg"
        case diskImageRenameFATVolume = "disk-image-rename-fat-volume"
        case diskImageRenameFATFourKiB = "disk-image-rename-fat-4kn"
        case diskImageRenameFATVHDX = "disk-image-rename-fat-vhdx"
        case diskImageRenameExt4FourKiB = "disk-image-rename-ext4-4kn"
        case diskImageRenameExt4DMG = "disk-image-rename-ext4-dmg"
        case diskImageResizeExt4 = "disk-image-resize-ext4"
        case diskImageRenameHFSXFourKiB = "disk-image-rename-hfsx-4kn"
        case diskImageRenameHFSXDMG = "disk-image-rename-hfsx-dmg"
        case diskImageRenameAPFS = "disk-image-rename-apfs-volume"
        case diskImageRenameAPFSPartition = "disk-image-rename-apfs-partition"
        case diskImageRenameAPFSVHD = "disk-image-rename-apfs-vhd"
        case diskImageRenameAPFSVHDX = "disk-image-rename-apfs-vhdx"
        case diskImageRenameAPFSDMG = "disk-image-rename-apfs-dmg"
        case diskImageRenameNTFS = "disk-image-rename-ntfs-volume"
        case diskImageRenameNTFSPartition = "disk-image-rename-ntfs-partition"
        case diskImageRebuildAPFS = "disk-image-rebuild-apfs"
        case diskImageRebuildAppleFormattedAPFS = "disk-image-rebuild-apple-formatted-apfs"
        case diskImageRebuildHFS = "disk-image-rebuild-hfs"
        case diskImageRebuildExt4 = "disk-image-rebuild-ext4"
        case diskImageRebuildWrappedExt4 = "disk-image-rebuild-ext4-wrapped"
        case diskImageGrowGUID = "disk-image-grow-guid"
        case diskImageGrowAppleMap = "disk-image-grow-apple-map"
        case diskImageShrinkAppleMap = "disk-image-shrink-apple-map"
        case diskImageShrinkAppleMapVHD = "disk-image-shrink-apple-map-vhd"
        case diskImageShrinkGUID = "disk-image-shrink-guid"
        case diskImageShrinkDMG = "disk-image-shrink-dmg"
        case diskImageShrinkMBR = "disk-image-shrink-mbr"
        case diskImageShrinkMBRRaw = "disk-image-shrink-mbr-raw"
        case diskImageShrinkMBRVHD = "disk-image-shrink-mbr-vhd"
        case diskImageShrinkMBRVHDX = "disk-image-shrink-mbr-vhdx"
        case diskImageShrinkMBRQCOW2 = "disk-image-shrink-mbr-qcow2"
        case diskImageGrowVHD = "disk-image-grow-vhd"
        case diskImageShrinkVHD = "disk-image-shrink-vhd"
        case diskImageShrinkFAT32 = "disk-image-shrink-fat32-4kn"
        case diskImageShrinkFAT16 = "disk-image-shrink-fat16"
        case diskImageGrowFAT16 = "disk-image-grow-fat16"
        case diskImageShrinkExFAT = "disk-image-shrink-exfat"
        case diskImageShrinkExFAT4Kn = "disk-image-shrink-exfat-4kn"
        case diskImageGrowExFAT = "disk-image-grow-exfat"
        case diskImageGrowExFAT4Kn = "disk-image-grow-exfat-4kn"
        case diskImageGrowExFATPartition = "disk-image-grow-exfat-partition"
        case diskImageGrowExFATPartition4Kn = "disk-image-grow-exfat-partition-4kn"
        case diskImageShrinkExFATPartition = "disk-image-shrink-exfat-partition"
        case diskImageShrinkExFATPartition4Kn = "disk-image-shrink-exfat-partition-4kn"
        case diskImageShrinkExFATPartitionDMG = "disk-image-shrink-exfat-partition-dmg"
        case diskImageGrowFAT32Partition = "disk-image-grow-fat32-partition"
        case diskImageGrowFAT32Partition4Kn = "disk-image-grow-fat32-partition-4kn"
        case diskImageGrowFAT32PartitionQCOW2 = "disk-image-grow-fat32-partition-qcow2"
        case diskImageGrowExt4Partition4Kn = "disk-image-grow-ext4-partition-4kn"
        case diskImageShrinkExt4PartitionMBR = "disk-image-shrink-ext4-partition-mbr"
        case diskImageShrinkExt4PartitionQCOW2 = "disk-image-shrink-ext4-partition-qcow2"
        case diskImageShrinkExt4PartitionVHD = "disk-image-shrink-ext4-partition-vhd"
        case diskImageShrinkFAT16Partition = "disk-image-shrink-fat16-partition"
        case diskImageGrowFAT16Partition = "disk-image-grow-fat16-partition"
        case diskImageShrinkFAT32Partition = "disk-image-shrink-fat32-partition"
        case diskImageShrinkFAT32Partition4Kn = "disk-image-shrink-fat32-partition-4kn"
        case diskImageGrowFAT32PrimaryPartition = "disk-image-grow-fat32-partition-mbr"
        case diskImageShrinkFAT32PrimaryPartition = "disk-image-shrink-fat32-partition-mbr"
        case diskImageGrowExFATPrimaryPartition = "disk-image-grow-exfat-partition-mbr"
        case diskImageShrinkExFATPrimaryPartition = "disk-image-shrink-exfat-partition-mbr"
        case diskImageGrowFAT32 = "disk-image-grow-fat32-4kn"
        case diskImageChangeGUIDSectorSize = "disk-image-change-guid-sector-size"
        case diskImageConvertMBR = "disk-image-convert-mbr"
        case diskImageConvertMBRDMG = "disk-image-convert-mbr-dmg"
        case diskImageConvertExtendedMBR = "disk-image-convert-extended-mbr"
        case diskImageConvertAppleMap = "disk-image-convert-apple-map"
        case diskImageConvertMBRQCOW2 = "disk-image-convert-mbr-qcow2"
        case diskImageGUIDToMBR = "disk-image-guid-to-mbr"
        case diskImageGUIDToMBRVHD = "disk-image-guid-to-mbr-vhd"
        case diskImageGUIDToMBRQCOW2 = "disk-image-guid-to-mbr-qcow2"
        case diskImageGUIDToMBRDMG = "disk-image-guid-to-mbr-dmg"
        case diskImageConvertToVHD = "disk-image-convert-to-vhd"
        case diskImageConvertToRaw = "disk-image-convert-to-raw"
        case diskImageConvertVHDX = "disk-image-convert-vhdx"
        case diskImageQCOW2RoundTrip = "disk-image-qcow2-round-trip"
        case diskImageWriteVHDX = "disk-image-write-vhdx"
        case diskImageWriteVHDX512 = "disk-image-write-vhdx-512"
        case diskImageConvertToDMG = "disk-image-convert-to-dmg"
        case diskImageConvertFromDMG = "disk-image-convert-from-dmg"
        case diskImageWrapVolume = "disk-image-wrap-volume"
        case diskImageWrapFAT32 = "disk-image-wrap-fat32"
        case diskImageWrapFAT32FourKiB = "disk-image-wrap-fat32-4kn"
        case diskImageWrapExFAT = "disk-image-wrap-exfat"
        case diskImageWrapExFATFourKiB = "disk-image-wrap-exfat-4kn"
        case diskImageAddExFAT = "disk-image-add-exfat"
        case diskImageAddFAT32 = "disk-image-add-fat32"
        case diskImageAddExt4 = "disk-image-add-ext4"
        case diskImageAddEFI = "disk-image-add-efi"
        case diskImageAddEFIFourKiB = "disk-image-add-efi-4kn"
        case diskImageAddEFIFromVHDX = "disk-image-add-efi-vhdx"
        case diskImageAddAPFS = "disk-image-add-apfs"
        case diskImageAddAPFSFromDMG = "disk-image-add-apfs-from-dmg"
        case diskImageAddAPFSFourKiB = "disk-image-add-apfs-4kn"
        case diskImageAddGap = "disk-image-add-gap"
        case diskImageAddFourKiB = "disk-image-add-4kn"
        case diskImageAddExFATFourKiB = "disk-image-add-exfat-4kn"
        case diskImageAddFAT32FourKiB = "disk-image-add-fat32-4kn"
        case diskImageAddMBR = "disk-image-add-mbr"
        case diskImageFormatPartition = "disk-image-format-partition"
        case diskImageInitializeVHDPartition = "disk-image-initialize-vhd-partition"
        case diskImageInitializeVHDXPartition = "disk-image-initialize-vhdx-partition"
        case diskImageRemoveEmptyPartition = "disk-image-remove-empty-partition"
        case diskImageFormatExactPartition = "disk-image-format-exact-partition"
        case diskImageFormatAPFSPartition = "disk-image-format-apfs"
        case diskImageFormatAPFSFourKiB = "disk-image-format-apfs-4kn"
        case diskImageFormatVHDPartition = "disk-image-format-vhd-partition"
        case diskImageFormatVHDXPartition = "disk-image-format-vhdx-partition"
        case diskImageFormatQCOW2Partition = "disk-image-format-qcow2-partition"
        case diskImageFormatDMGPartition = "disk-image-format-dmg-partition"
        case diskImageRemoveDMGPartition = "disk-image-remove-dmg-partition"
        case diskImageRenameDMGPartition = "disk-image-rename-dmg-partition"
        case diskImageAddVHDPartition = "disk-image-add-vhd-partition"
        case diskImageAddVHDXPartition = "disk-image-add-vhdx-partition"
        case diskImageAddVHDXMBRPartition = "disk-image-add-vhdx-mbr-partition"
        case diskImageRemoveVHDPartition = "disk-image-remove-vhd-partition"
        case diskImageRemoveVHDXPartition = "disk-image-remove-vhdx-partition"
        case diskImageRenamePartition = "disk-image-rename-partition"
        case diskImageRenameVHDPartition = "disk-image-rename-vhd-partition"
        case diskImageRenameVHDXPartition = "disk-image-rename-vhdx-partition"
        case diskImageRenameQCOW2Partition = "disk-image-rename-qcow2-partition"
        case diskImageRenameAppleQCOW2Partition = "disk-image-rename-apple-qcow2-partition"
        case diskImageShrinkQCOW2 = "disk-image-shrink-qcow2"
        case diskImageMovePartition = "disk-image-move-vhd-partition"
        case diskImageMoveVHDXPartition = "disk-image-move-vhdx-partition"
        case diskImageMoveDMGPartition = "disk-image-move-dmg-partition"
        case diskImageMoveQCOW2Partition = "disk-image-move-qcow2-partition"
        case diskImageMoveMBRPartition = "disk-image-move-mbr-partition"
        case diskImageMoveApplePartition = "disk-image-move-apple-partition"
        case diskImageMoveAppleVHDPartition = "disk-image-move-apple-vhd-partition"
        case diskImageMoveAppleQCOW2Partition = "disk-image-move-apple-qcow2-partition"
        case diskImageVerifyVHDXAPFS = "disk-image-verify-vhdx-apfs"
        case diskImageFormatApplePartition = "disk-image-format-apple-partition"
        case diskImageFormatAppleVHDPartition = "disk-image-format-apple-vhd-partition"
        case diskImageFormatAppleVHDXPartition = "disk-image-format-apple-vhdx-partition"
        case diskImageFormatVolume = "disk-image-format-volume"
        case diskImageFormatZeroFilledRaw = "disk-image-format-zero-filled-raw"
        case diskImageFormatZeroFilledVHD = "disk-image-format-zero-filled-vhd"
        case diskImageFormatNTFSVolume = "disk-image-format-ntfs-volume"
        case diskImageFormatDMGVolume = "disk-image-format-dmg-volume"
        case diskImageFormatVHDXVolume = "disk-image-format-vhdx-volume"
        case diskImageFormatVHDVolume = "disk-image-format-vhd-volume"
        case diskImageFormatFixedVHDXOutput = "disk-image-format-fixed-vhdx-output"
        case diskImageFormatQCOW2Output = "disk-image-format-qcow2-output"
        case diskImageEditAppleSlots = "disk-image-edit-apple-slots"
        case diskImageRemovePartition = "disk-image-remove-partition"
        case binaryPlistCopy = "binary-plist-copy"
        case driveStarred = "drive-starred"
        case nextcloudBrowser = "nextcloud-browser"
        case nextcloudRecentFiles = "nextcloud-recent-files"
        case nextcloudIncomingShares = "nextcloud-incoming-shares"
        case nextcloudPublicLinks = "nextcloud-public-links"
        case nextcloudComments = "nextcloud-comments"
        case nextcloudCommentPost = "nextcloud-comment-post"
        case nextcloudItemActivity = "nextcloud-item-activity"
        case ownCloudPublicLinks = "owncloud-public-links"
        case ownCloudIncomingShares = "owncloud-incoming-shares"
        case nextcloudReadOnly = "nextcloud-read-only"
        case nextcloudPreviewFolders = "nextcloud-preview-folders"
        case nextcloudFileCopy = "nextcloud-file-copy"
        case nextcloudRename = "nextcloud-rename"
        case nextcloudOriginalSave = "nextcloud-original-save"
        case nextcloudVersionRestore = "nextcloud-version-restore"
        case ownCloudOriginalSave = "owncloud-original-save"
        case openCloudOriginalSave = "opencloud-original-save"
        case seafileRefreshFolder = "seafile-refresh-folder"
        case seafileSubfolderUpload = "seafile-subfolder-upload"
        case seafileSubfolderCreation = "seafile-subfolder-creation"
        case seafileSubfolderDuplicate = "seafile-subfolder-duplicate"
        case seafileVersionCopy = "seafile-version-copy"
        case seafileVersionDraft = "seafile-version-draft"
        case seafileFolderUpload = "seafile-folder-upload"
        case seafileFolderDownload = "seafile-folder-download"
        case seafileLargeDownload = "seafile-large-download"
        case seafileLargeVersion = "seafile-large-version"
        case seafileFolderPaneCopy = "seafile-folder-pane-copy"
        case seafileFolderTab = "seafile-folder-tab"
        case seafilePaneCopy = "seafile-pane-copy"
        case seafileCrossAccountPaneCopy = "seafile-cross-account-pane-copy"
        case seafileLibraryFolderCopy = "seafile-library-folder-copy"
        case ownCloudBrowser = "owncloud-browser"
        case ownCloudVersion = "owncloud-version"
        case ownCloudTrash = "owncloud-trash"
        case ownCloudTrashWithDifferentName = "owncloud-trash-with-different-name"
        case ownCloudRename = "owncloud-rename"
        case ownCloudDuplicate = "owncloud-duplicate"
        case ownCloudChunkedUpload = "owncloud-chunked-upload"
        case ownCloudLargeUpload = "owncloud-large-upload"
        case ownCloudFolderUpload = "owncloud-folder-upload"
        case ownCloudNameSearch = "owncloud-name-search"
        case ownCloudEmptyFile = "owncloud-empty-file"
        case ownCloudPaneCopy = "owncloud-pane-copy"
        case ownCloudPaneMove = "owncloud-pane-move"
        case ownCloudPreviewFolders = "owncloud-preview-folders"
        case infiniteScaleBrowser = "infinite-scale-browser"
        case infiniteScaleTrash = "infinite-scale-trash"
        case infiniteScaleNameSearch = "infinite-scale-name-search"
        case infiniteScaleFolderCreate = "infinite-scale-folder-create"
        case infiniteScaleNestedFolderCreate = "infinite-scale-nested-folder-create"
        case infiniteScaleFolderTab = "infinite-scale-folder-tab"
        case infiniteScaleLargeDownload = "infinite-scale-large-download"
        case infiniteScaleLargeFolder = "infinite-scale-large-folder"
        case infiniteScaleProjectDownload = "infinite-scale-project-download"
        case infiniteScaleProjectFolderTab = "infinite-scale-project-folder-tab"
        case infiniteScaleLargeVersion = "infinite-scale-large-version"
        case openCloudBrowser = "opencloud-browser"
        case openCloudPrivateLinks = "opencloud-private-links"
        case openCloudProjectLinks = "opencloud-project-links"
        case openCloudIncomingShares = "opencloud-incoming-shares"
        case openCloudNameSearch = "opencloud-name-search"
        case openCloudProjectNameSearch = "opencloud-project-name-search"
        case openCloudTrash = "opencloud-trash"
        case openCloudFolderCreate = "opencloud-folder-create"
        case openCloudLargeDownload = "opencloud-large-download"
        case openCloudLargeFolder = "opencloud-large-folder"
        case openCloudProjectDownload = "opencloud-project-download"
        case openCloudProjectFolderTab = "opencloud-project-folder-tab"
        case openCloudLargeVersion = "opencloud-large-version"
        case ownCloudLargeDownload = "owncloud-large-download"
        case nextcloudLargeFolder = "nextcloud-large-folder"
        case ownCloudLargeFolder = "owncloud-large-folder"
        case standardWebDAVBrowser = "webdav-browser"
        case standardWebDAVRootFolderCreate = "webdav-root-folder-create"
        case standardWebDAVRootFileCreate = "webdav-root-file-create"
        case standardWebDAVFolderTab = "webdav-folder-tab"
        case standardWebDAVFolderPaneCopy = "webdav-folder-pane-copy"
        case standardWebDAVLargeDownload = "webdav-large-download"
        case standardWebDAVLargeFolder = "webdav-large-folder"
        case pydioCellsBrowser = "pydio-cells-browser"
        case dropboxBrowser = "dropbox-browser"
        case dropboxFileLock = "dropbox-file-lock"
        case dropboxChecksum = "dropbox-checksum"
        case dropboxDeletedEntries = "dropbox-deleted-entries"
        case dropboxDeletedCopy = "dropbox-deleted-copy"
        case dropboxLargeUpload = "dropbox-large-upload"
        case dropboxPersonal = "dropbox-personal"
        case dropboxPersonalFolder = "dropbox-personal-folder"
        case dropboxPersonalFile = "dropbox-personal-file"
        case dropboxPersonalSave = "dropbox-personal-save"
        case dropboxPersonalFolderSave = "dropbox-personal-folder-save"
        case dropboxVersionCopy = "dropbox-version-copy"
        case dropboxStoredVersionRestore = "dropbox-stored-version-restore"
        case dropboxFolderUpload = "dropbox-folder-upload"
        case dropboxFolderRowUpload = "dropbox-folder-row-upload"
        case dropboxFolderDownload = "dropbox-folder-download"
        case dropboxFolderPaneCopy = "dropbox-folder-pane-copy"
        case dropboxDuplicateFolder = "dropbox-duplicate-folder"
        case dropboxNestedSave = "dropbox-nested-save"
        case dropboxNestedRename = "dropbox-nested-rename"
        case dropboxPaneMove = "dropbox-pane-move"
        case dropboxPaneMoveActivity = "dropbox-pane-move-activity"
        case dropboxFolderPaneMove = "dropbox-folder-pane-move"
        case dropboxFolderRename = "dropbox-folder-rename"
        case oneDriveBrowser = "onedrive-browser"
        case oneDriveDraftReplacement = "onedrive-draft-replacement"
        case oneDriveDraftFinish = "onedrive-draft-finish"
        case oneDriveLargeUpload = "onedrive-large-upload"
        case oneDriveLargeDownload = "onedrive-large-download"
        case oneDriveThumbnail = "onedrive-thumbnail"
        case oneDriveLargeVersion = "onedrive-large-version"
        case oneDriveStoredVersionRestore = "onedrive-stored-version-restore"
        case oneDriveSharing = "onedrive-sharing"
        case oneDriveMedia = "onedrive-media-details"
        case oneDriveChecksum = "onedrive-checksum"
        case oneDriveFolderRename = "onedrive-folder-rename"
        case oneDriveFolderTrash = "onedrive-folder-trash"
        case oneDriveCreateText = "onedrive-create-text"
        case oneDriveFolderUpload = "onedrive-folder-upload"
        case oneDriveFolderDownload = "onedrive-folder-download"
        case oneDriveFolderPaneCopy = "onedrive-folder-pane-copy"
        case oneDriveNextcloudFolderCopy = "onedrive-nextcloud-folder-copy"
        case nextcloudDriveFolderCopy = "nextcloud-drive-folder-copy"
        case nextcloudTrashFormerFolder = "nextcloud-trash-former-folder"
        case oneDriveSiblingCopy = "onedrive-sibling-copy"
        case oneDriveSiblingMove = "onedrive-sibling-move"
        case oneDriveSiblingFolderMove = "onedrive-sibling-folder-move"
        case oneDriveSiblingFolderCopy = "onedrive-sibling-folder-copy"
        case oneDriveDuplicateFolder = "onedrive-duplicate-folder"
        case oneDriveVersionCopy = "onedrive-version-copy"
        case oneDriveVersionReport = "onedrive-version-report"
        case seafileBrowser = "seafile-browser"
        case seafileStarChanges = "seafile-star-changes"
        case seafileCreateLibrary = "seafile-create-library"
        case seafileRenameLibrary = "seafile-rename-library"
        case seafileReadOnly = "seafile-read-only"
        case seafileTrashDownload = "seafile-trash-download"
        case seafileTrashFolderDownload = "seafile-trash-folder-download"
        case seafileTrashFormerFolder = "seafile-trash-former-folder"
        case seafileTrashComparison = "seafile-trash-comparison"
        case seafileTrashCopy = "seafile-trash-copy"
        case seafileLibraryHistory = "seafile-library-history"
        case cloudSorting = "cloud-sorting"
        case connectedFolderTabs = "connected-folder-tabs"
        case networkConnectionWizard = "network-connection-wizard"
        case syncedDrivePaneCopy = "synced-drive-pane-copy"
        case iCloudDrivePaneCopy = "icloud-drive-pane-copy"
        case folderComparisonEditor = "folder-comparison-editor"
        case iCloudPaneDrop = "icloud-pane-drop"
        case iCloudGroupDownloadRemoval = "icloud-group-remove-downloads"
        case s3Browser = "s3-browser"
        case s3Versions = "s3-versions"
        case s3DeletedObjects = "s3-deleted-objects"
        case s3LargeDeletedObjects = "s3-deleted-large"
        case wasabiBucketCompliance = "wasabi-bucket-compliance"
        case wasabiVersionHistory = "wasabi-version-history"
        case backblazeBucketLifecycle = "backblaze-bucket-lifecycle"
        case backblazeVersionHistory = "backblaze-version-history"
        case scalewayBucketVersioning = "scaleway-bucket-versioning"
        case s3BucketVersioning = "s3-bucket-versioning"
        case s3VersionCopy = "s3-version-copy"
        case s3OriginalTextSave = "s3-original-text-save"
        case s3EarlierTextPromotion = "s3-earlier-text-promotion"
        case s3LargeUpload = "s3-large-upload"
        case cloudflareUpload = "cloudflare-single-upload"
        case cloudflareLocalImport = "cloudflare-local-import"
        case cloudflareOriginalSave = "cloudflare-original-save"
        case scalewaySingleUpload = "scaleway-single-upload", scalewayGroupUpload = "scaleway-group-upload"
        case scalewayEditorCopy = "scaleway-editor-copy"
        case s3LargeDownload = "s3-large-download"
        case s3LargeSelection = "s3-large-selection"
        case s3NameSearch = "s3-name-search"
        case s3NewItems = "s3-new-items"
        case s3FolderUpload = "s3-folder-upload"
        case s3FolderDownload = "s3-folder-download"
        case s3FolderPaneCopy = "s3-folder-pane-copy"
        case s3ArchiveAvailability = "s3-archive-availability"
        case s3ArchiveRestore = "s3-archive-restore"
        case s3SiblingCopy = "s3-sibling-copy"
        case s3ChecksummedDuplicate = "s3-checksummed-duplicate"
        case s3ChecksummedPaneCopy = "s3-checksummed-pane-copy"
        case cloudCopyReview = "cloud-copy-review"
        case cloudPaneCopy = "cloud-pane-copy"
        case driveDropboxPaneCopy = "drive-dropbox-pane-copy"
        case driveNextcloudPaneCopy = "drive-nextcloud-pane-copy"
        case driveOfficeNextcloudPaneCopy = "drive-office-nextcloud-pane-copy"
        case driveOfficeDropboxPaneCopy = "drive-office-dropbox-pane-copy"
        case kDriveAPIBrowser = "kdrive-api-browser"
        case pCloudAPIBrowser = "pcloud-api-browser"
        case pCloudGroupUpload = "pcloud-group-upload"
        case pCloudColdActivity = "pcloud-cold-activity"
        case pCloudNextcloudPaneCopy = "pcloud-nextcloud-pane-copy"
        case koofrAPIBrowser = "koofr-api-browser"
        case koofrOriginalSave = "koofr-original-save"
        case koofrFolderOriginalSave = "koofr-folder-original-save"
        case koofrFileRename = "koofr-file-rename"
        case koofrFolderFileRename = "koofr-folder-file-rename"
        case koofrPaneCopy = "koofr-pane-copy"
        case koofrPaneMove = "koofr-pane-move"
        case koofrColdActivity = "koofr-cold-activity"
        case nextcloudPaneCopy = "nextcloud-pane-copy"
        case nextcloudSiblingCopy = "nextcloud-sibling-copy"
        case nextcloudFolderPaneCopy = "nextcloud-folder-pane-copy"
        case nextcloudOneDriveFolderCopy = "nextcloud-onedrive-folder-copy"
        case nextcloudDropboxFolderCopy = "nextcloud-dropbox-folder-copy"
        case nextcloudToDropboxFolderCopy = "nextcloud-to-dropbox-folder-copy"
        case nextcloudPaneMove = "nextcloud-pane-move"
        case nextcloudLargeSiblingCopy = "nextcloud-large-sibling-copy"
        case nextcloudS3Copy = "nextcloud-s3-copy"
        case s3NextcloudCopy = "s3-nextcloud-copy"
        case s3LargeNextcloudCopy = "s3-nextcloud-large-copy"
        case nextcloudDropboxCopy = "nextcloud-dropbox-copy"
        case cloudLocalPaneUpload = "cloud-local-pane-upload"
        case nextcloudVersionCopy = "nextcloud-version-copy"
        case ownCloudVersionCopy = "owncloud-version-copy"
        case nextcloudVersionLabel = "nextcloud-version-label"
        case nextcloudVersionDraft = "nextcloud-version-draft"
        case ownCloudVersionDraft = "owncloud-version-draft"
        case nextcloudFolderUpload = "nextcloud-folder-upload"
        case nextcloudLargeDownload = "nextcloud-large-download"
        case nextcloudLargeSelection = "nextcloud-large-selection"
        case nextcloudChunkedUpload = "nextcloud-chunked-upload"
        case nextcloudLargeVersion = "nextcloud-large-version"
        case nextcloudEditTags = "nextcloud-edit-tags"
        case nextcloudFolderTab = "nextcloud-folder-tab"
        case nextcloudTrashCopy = "nextcloud-trash-copy"
        case nextcloudTrashLargeCopy = "nextcloud-trash-large-copy"
        case nextcloudTrashFolderCopy = "nextcloud-trash-folder-copy"
        case nextcloudTrashPaneCopy = "nextcloud-trash-pane-copy"
        case recoveryLocationCheck = "recovery-location-check"
        case recoveryFolderLink = "recovery-folder-link"
        case trashSidebarDrop = "trash-sidebar-drop"
        case trashRestoreCheckReopen = "trash-restore-check-reopen"
    }

    static func run() async {
        var owner: BrowserWindowController?
        do {
            guard let text=ProcessInfo.processInfo.environment["MAC_EXPLORER_TEST_ROOT"] else { throw Failure.invalid }
            let root=URL(fileURLWithPath:text)
            let repo=URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let oldRoot = root.deletingLastPathComponent() == repo.appendingPathComponent(".build/traverse-release")
            let ordinaryRoot = root.deletingLastPathComponent() == repo.appendingPathComponent(".build/traverse-development")
            let arguments = ProcessInfo.processInfo.arguments
            let focused: FocusedCase?
            if let flag = arguments.firstIndex(of: "--operation-case") {
                guard ordinaryRoot, let value = arguments.dropFirst(flag + 1).first, let requested = FocusedCase(rawValue: value) else {
                    throw Failure.invalid
                }
                focused = requested
            } else { focused = nil }
            guard oldRoot || ordinaryRoot,
                  root.resolvingSymlinksInPath()==root, UUID(uuidString:root.lastPathComponent)?.uuidString==root.lastPathComponent
            else { throw Failure.invalid }
            if ordinaryRoot {
                let reservation = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("reservation.json"))) as? [String: String]
                try require(reservation?["action"] == "operation-access-recovery", "Unmarked native access fixture")
                try require(reservation?["operationCase"] == focused?.rawValue, "Operation-access case does not match its reservation")
            }
            let settings=BrowserSettings(persist:false); settings.autoRefreshFolders=false; settings.reviewsRecoveryAtStartup=false
            settings.motion.mode = .off
            let controller=BrowserWindowController(settings:settings);owner=controller
            let browser=controller.browser
            browser.permitsBackgroundVerification=true
            browser.folderAccess=FolderAccessController(stateDirectory:nil)
            browser.recoverableFileOperations=RecoverableFileOperations(journalDirectory:root.appendingPathComponent("unused-history"))
            controller.window?.setFrameOrigin(.init(x:-12000,y:-12000))
            let fixture=root.appendingPathComponent("source")
            controller.beginBrowsing();browser.navigate(to:.directory(fixture))
            try await wait("Generated initial folder listing") { !browser.isLoading && browser.orderingTask==nil }
            if let focused {
                let foregroundCases: [FocusedCase] = [.folderComparisonEditor, .diskImageMovePartition,
                    .syncedDrivePaneCopy, .iCloudDrivePaneCopy, .trashRestoreCheckReopen, .koofrOriginalSave,
                    .koofrFolderOriginalSave, .koofrFileRename, .koofrFolderFileRename, .koofrPaneCopy, .pCloudGroupUpload]
                let foreground = foregroundCases.contains(focused)
                    && browser.isVerificationSession && !arguments.contains("--offscreen")
                try require(browser.isControlledVerification || foreground, "Focused access checks require the generated app flow")
                let check = focusedAction(focused, in: browser, root: root, fixture: fixture)
                try await check()
                controller.suspendBrowsing()
                controller.window?.close()
                owner = nil
                try await wait { ApplicationFileActivity.gate.activeCount == 0 }
                var report: [String: Any] = ["passed": true, "operationCase": focused.rawValue,
                    "activityCount": ApplicationFileActivity.gate.activeCount, "realOSGrants": 0, "personalMutations": 0]
                if focused == .scalewayEditorCopy {
                    report["editorBufferAndCheckedPublisherExercised"] = true
                    report["nativeEditorPublishSheetExercised"] = false
                }
                try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                    .write(to: root.appendingPathComponent("result.json"), options: .withoutOverwriting)
                NSApplication.shared.terminate(nil)
                return
            }
            let go = BrowserMenus.menu(.go, target: browser)
            guard let openCloud = BrowserMenus.commandItem(#selector(BrowserViewController.openCloudFolder(_:)), in: go),
                  openCloud.action == #selector(BrowserViewController.openCloudFolder(_:)),
                  openCloud.keyEquivalent.lowercased() == "i", openCloud.keyEquivalentModifierMask == [.command, .shift],
                  browser.validateMenuItem(openCloud) else { throw Failure.missingButton }
            try require(go.item(withTitle: "Open Cloud Folder…") == nil
                && go.item(withTitle: "Connect to Cloud Storage…") == nil
                && BrowserMenus.commandItem(#selector(BrowserViewController.openCloudConnectionChooser(_:)), in: go) != nil,
                "Connection setup should be grouped under Connections")
            let checkedGoogleDrive = await ApplicationGoogleDrive.shared.verifyInitialInterface(from: browser)
            try require(checkedGoogleDrive, "Google Drive settings or private window drain failed")
            try await verifyGoogleDriveBrowserTab(in: browser, state: root.appendingPathComponent("drive-publication-state"))
            let checkedSharedDrive = browser.isControlledVerification
            if checkedSharedDrive {
                try await verifySharedDriveBrowser(in: browser, root: root)
                try await verifyDrivePaneMove(in: browser, root: root)
            }
            let stoppedCopies = BrowserICloudFolderActivity.Phase.groupFinished(completed: 1, total: 3, outcome: .stopped)
            let blockedCopies = BrowserICloudFolderActivity.Phase.groupFinished(completed: 1, total: 3, outcome: .blocked)
            try require(stoppedCopies.isSettled && !stoppedCopies.canStop && stoppedCopies.message.hasSuffix("· Stopped")
                && blockedCopies.isSettled && !blockedCopies.needsCopyReview && blockedCopies.message.hasSuffix("· Copy interrupted"),
                "The settled cloud footer hid the outcome of a partial copy")
            let fatRefusal = FileOperationResult(items: [
                .init(source: fixture.appendingPathComponent("Generated.txt"), destination: nil,
                      status: .notStarted, recoveryURLs: []),
                .init(source: nil, destination: nil, status: .failed(.fatTransferDestinationUnsupported),
                      recoveryURLs: [], role: .job),
            ], cancellationRequested: false)
            var revealedFolder: URL?
            let fatResults = OperationResultsView(result: fatRefusal, refusedFATFolder: fixture,
                reveal: { revealedFolder = $0 }, copyText: { _ in })
            guard let revealFolder = find("Reveal Destination Folder", in: fatResults) else { throw Failure.missingButton }
            try require(revealFolder.isEnabled, "A preflight FAT refusal lost its captured destination folder")
            revealFolder.performClick(nil)
            try require(revealedFolder == fixture, "A preflight FAT refusal used another branch or destination")
            let (picker, remember) = FolderAccessController(stateDirectory: root.appendingPathComponent("unused-bookmarks"))
                .folderPicker(initialDirectory: fixture, remember: false, purpose: .cloudBrowsing)
            try require(picker.directoryURL?.pathComponents == fixture.pathComponents && picker.canChooseDirectories
                && !picker.canChooseFiles && !picker.allowsMultipleSelection && !picker.canCreateDirectories
                && !picker.canDownloadUbiquitousContents && !picker.canResolveUbiquitousConflicts
                && picker.isAccessoryViewDisclosed && remember?.isEnabled == true && remember?.state == .off,
                "Cloud picker changed folder-only admission, opt-in persistence, or the requested start")
            let cloud = fixture.appendingPathComponent("CloudStorage/Generated Sync", isDirectory: true)
            let reference = FolderAccessRestoreResult(id: UUID(), url: cloud, state: .resolvedUnverified)
            let remembered = RememberedFolderSidebar().group(for: [reference]).children?.first
            let pins = BrowserPinsController(stateDirectory: nil)
            await pins.restoreIfNeeded()
            pins.edit { _ = try $0.add(url: cloud, label: "Generated Sync") }
            let pinned = BrowserPinnedSidebar().group(controller: pins).children?.first
            try require(remembered?.icon == "icloud" && remembered?.detail == "Cloud folder"
                && pinned?.icon == "icloud" && pinned?.detail == "Cloud folder" && pinned?.location == .directory(cloud)
                && browser.folderAccess.locations.isEmpty, "Cloud sidebar presentation lost its saved destination or made a grant")
            var requests:[URL?]=[]
            browser.operationFolderAccessRequestForVerification={ requests.append($0) }
            let denied=FileOperationResult(items:[.init(source:fixture.appendingPathComponent("Generated.txt"),
                destination:fixture.appendingPathComponent("Destination/Generated.txt"),status:.failed(.accessDenied),recoveryURLs:[])],cancellationRequested:false)
            browser.showOperationResultSheet(denied)
            guard let sheet=controller.window?.attachedSheet, let button=find("Choose Folder Access…",in:sheet.contentView) else { throw Failure.missingButton }
            try require(button.isEnabled,"Denied result access action disabled")
            try require(!browser.validateMenuItem(openCloud), "Cloud browsing admitted a second sheet")
            button.performClick(nil)
            try await wait { requests.count==1 && controller.window?.attachedSheet==nil }
            try require(requests[0]==fixture,"Access chooser guessed mutation authority from an item path")
            try require(browser.operationCoordinator.transfers.state.outstandingCount==0 && browser.operationTask==nil
                && browser.folderAccess.locations.isEmpty,"Selecting access retried work or invented a grant")
            let other=FileOperationResult(items:[.init(source:nil,destination:nil,status:.failed(.ioFailure),recoveryURLs:[],role:.job)],cancellationRequested:false)
            browser.showOperationResultSheet(other)
            guard let ordinary=controller.window?.attachedSheet else { throw Failure.missingSheet }
            try require(find("Choose Folder Access…",in:ordinary.contentView)==nil,"Nonpermission failure offered a misleading access fix")
            controller.window?.endSheet(ordinary,returnCode:.alertFirstButtonReturn)
            try await wait { controller.window?.attachedSheet==nil }
            browser.showOperationError(FileOperationFailure.accessDenied)
            guard let initial=controller.window?.attachedSheet,let access=find("Choose Folder Access…",in:initial.contentView) else { throw Failure.missingButton }
            access.performClick(nil)
            try await wait { requests.count==2 && controller.window?.attachedSheet==nil }
            let token=UUID()
            try require(browser.operationCoordinator.beginPreparation(owner:token),"Generated busy control failed")
            browser.requestOperationFolderAccess(initialDirectory:fixture)
            browser.operationCoordinator.finishPreparation(owner:token)
            try require(requests.count==2,"Busy command admitted a second chooser")
            if ordinaryRoot { try await verifyColdUndoAdmission(root: root, browser: browser) }
            controller.suspendBrowsing();controller.window?.close();owner=nil
            browser.requestOperationFolderAccess(initialDirectory:fixture)
            try require(requests.count==2,"Closed browser admitted access UI")
            try await wait { ApplicationFileActivity.gate.activeCount==0 }
            let report:[String:Any]=["passed":true,"checks":["Actual denied Results action tears down before chooser dispatch",
                "Actual admission-error action uses the same route","Other failures offer no permission guess",
                "No automatic retry, fabricated grant or queue resume","Busy and closed hosts refuse the chooser",
                "Go offers a keyboard shortcut for the native cloud chooser, with opt-in remembering and no automatic iCloud file downloads",
                "Pinned and remembered cloud locations share their cloud cue without requesting a grant",
                "A FAT preflight refusal can reveal its original destination folder without resubmitting work",
                "Google Drive opens with empty selected files, admits a registered client-ID form, and drains its unopened session",
                "Generated Drive folder opens in Locations and a native tab with Back and Forward and no persisted remote path",
                "A selected Drive folder opens in a separate tab or pane, and closing the pane keeps the checked connection with its tab",
                "A folder Copy drop opens one review with the selected inventory, and Cancel submits nothing",
                "The File menu and checked Drive Copy drags share the review, refuse stale or forged offers, and verify a new receiving file",
                "Selected Drive file opens through the shared read-only text snapshot, exposes Download and a local draft, and drains when disconnected",
                "Drive new-item, Review, and disconnect actions use the native folder and connection footer",
                "Only the matching Drive folder restores its Review footer from a retained local record",
                "A verified Drive creation selects the reserved ID among equal names and preserves an active filter",
                "Multiple selected Drive files use one destination and separate recoverable local results",
                "A checked Drive drop shares progress and Stop with the receiving pane, downloads once after a fresh gesture, and refuses stale and forged input",
                "The native name field filters only its loaded Drive page and keeps the selected provider ID"] + (checkedSharedDrive ? [
                "The connected Drive account opens a separate native Shared with Me tab and a read-only selected text snapshot",
                "Shared Drives opens independent tabs, copies a checked link, inspects properties and text, and drops a marked local copy",
                "Go opens an independent Drive Trash tab. One approved restore recovers from an uncertain readback through its same-ID local record"] : []) + (ordinaryRoot ? [
                "Cold extraction and authored ZIP/TAR Undo request the recorded parent before submission",
                "Cancel, wrong folder and stale engine preserve committed history",
                "Selected access permits the exact inverse and drains its leases"] : []),
                "chooserDispatches":requests.count,"realOSGrants":0,"personalMutations":0,
                "generatedExtractions":ordinaryRoot ? 1 : 0,"generatedArchiveCreations":ordinaryRoot ? 2 : 0,
                "generatedUndos":ordinaryRoot ? 3 : 0,
                "activityCount":ApplicationFileActivity.gate.activeCount]
            try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys])
                .write(to:root.appendingPathComponent("result.json"),options:.withoutOverwriting)
        } catch {
            owner?.suspendBrowsing();owner?.window?.close()
            if let text=ProcessInfo.processInfo.environment["MAC_EXPLORER_TEST_ROOT"] {
                let report:[String:Any]=["passed":false,"failure":String(describing:error)]
                try? JSONSerialization.data(withJSONObject:report).write(to:URL(fileURLWithPath:text).appendingPathComponent("result.json"),options:.withoutOverwriting)
            }
        }
        NSApplication.shared.terminate(nil)
    }

    // Resolve the case synchronously so each journey owns its own suspension points.
    private static func focusedAction(_ focused: FocusedCase, in browser: BrowserViewController,
                                      root: URL, fixture: URL) -> @MainActor () async throws -> Void {
        switch focused {
        case .driveBrowser:
            return {
                try await verifyGoogleDriveBrowserTab(in: browser, state: root.appendingPathComponent("drive-publication-state"))
            }
        case .driveVersionDownload:
            return {
                try await verifyDriveVersionDownload(in: browser, root: root)
            }
        case .driveVersionDraft:
            return {
                try await verifyDriveVersionDraft(in: browser, root: root)
            }
        case .driveVersionCopy:
            return {
                try await verifyDriveVersionCopy(in: browser, root: root)
            }
        case .driveVersionRetention:
            return {
                try await verifyDriveVersionRetention(in: browser)
            }
        case .driveFolderColor:
            return {
                try await verifyDriveFolderColor(in: browser)
            }
        case .driveSharingDetails:
            return {
                try await verifyDriveSharingDetails(in: browser)
            }
        case .driveComments:
            return {
                try await verifyDriveComments(in: browser)
            }
        case .driveMediaProperties:
            return {
                try await verifyDriveMediaProperties(in: browser)
            }
        case .driveFileShortcut:
            return {
                try await verifyDriveFileShortcut(in: browser)
            }
        case .driveChildFolderDrop:
            return {
                try await verifyDriveChildFolderDrop(in: browser, under: root)
            }
        case .sharedDrives:
            return {
                try await verifySharedDriveBrowser(in: browser, root: root)
            }
        case .driveWorkspaceHistory, .driveWorkspacePDF:
            return {
                try await verifyDriveWorkspaceHistory(in: browser, checksPDFExport: focused == .driveWorkspacePDF)
            }
        case .sharedDriveTrash:
            return {
                try await verifySharedDriveTrash(in: browser, under: root)
            }
        case .driveStarred:
            return {
                try await verifySharedDriveBrowser(in: browser, root: root, starredOnly: true)
            }
        case .driveTrash, .driveFolderTrash:
            return {
                try await verifySharedDriveBrowser(in: browser, root: root, trashOnly: true,
                    folderTrash: focused == .driveFolderTrash)
            }
        case .drivePaneMove:
            return {
                try await verifyDrivePaneMove(in: browser, root: root)
            }
        case .driveFolderDownload, .driveFolderPaneCopy:
            return {
                try await verifyDriveFolderDownload(in: browser, root: root, paneCopy: focused == .driveFolderPaneCopy)
            }
        case .driveCrossAccountFolderCopy:
            return {
                try await verifyDriveCrossAccountFolderCopy(in: browser, root: root)
            }
        case .driveNextcloudFolderCopy:
            return {
                try await verifyDriveNextcloudFolderCopy(in: browser, root: root)
            }
        case .driveOneDrivePaneCopy, .driveOneDriveNestedPaneCopy:
            return {
                try await verifyDriveOneDrivePaneCopy(in: browser, root: root, nested: focused == .driveOneDriveNestedPaneCopy)
            }
        case .oneDriveDrivePaneCopy, .oneDriveDriveNestedPaneCopy:
            return {
                try await verifyOneDriveDrivePaneCopy(in: browser, root: root, nested: focused == .oneDriveDriveNestedPaneCopy)
            }
        case .nextcloudDriveFolderCopy:
            return {
                try await verifyNextcloudDriveFolderCopy(in: browser, root: root)
            }
        case .nextcloudTrashFormerFolder:
            return {
                try await verifyNextcloudTrashFormerFolder(in: browser, root: root)
            }
        case .driveSignIn:
            return {
                let checked = await ApplicationGoogleDrive.shared.verifyInitialInterface(from: browser)
                try require(checked, "Google Drive sign-in, browser continuation or private window drain failed")
            }
        case .diskImageCreate, .diskImageCreateMBR:
            return {
                try await verifyBlankDiskImageCreation(in: browser, root: root, mbr: focused == .diskImageCreateMBR)
            }
        case .diskImageCreateFourKiB:
            return {
                try await verifyFourKiBImageCreation(in: browser, root: root)
            }
        case .diskImageCreateHFS, .diskImageCreateAppleMap:
            return {
                try await verifyBlankHFSImages(in: browser, root: root, appleMap: focused == .diskImageCreateAppleMap)
            }
        case .diskImageCreateAPFS, .diskImageCreateAPFSAllocation, .diskImageCreateAPFSPair, .diskImageCreateAPFSFAT32, .diskImageCreateTwoAPFS:
            return {
                try await verifyBlankAPFSImages(in: browser, root: root, allocationOnly: focused == .diskImageCreateAPFSAllocation,
                    paired: focused == .diskImageCreateAPFSPair || focused == .diskImageCreateAPFSFAT32,
                    dualAPFS: focused == .diskImageCreateTwoAPFS, fat32Pair: focused == .diskImageCreateAPFSFAT32)
            }
        case .diskImageRebuildGUIDBackup:
            return {
                try await verifyGUIDTableRebuild(in: browser, root: root, mode: .backupTable)
            }
        case .diskImageRebuildGUIDPrimary:
            return {
                try await verifyGUIDTableRebuild(in: browser, root: root, mode: .primaryTable)
            }
        case .diskImageRepairGUIDChecksum:
            return {
                try await verifyGUIDTableRebuild(in: browser, root: root, mode: .backupChecksum)
            }
        case .diskImageRelocateGUIDBackup:
            return {
                try await verifyGUIDTableRebuild(in: browser, root: root, mode: .relocation)
            }
        case .diskImageRebuildProtectiveMBR:
            return {
                try await verifyGUIDTableRebuild(in: browser, root: root, mode: .protectiveMBR)
            }
        case .diskImageRebuildFAT, .diskImageRebuildFATFourKiB:
            return {
                try await verifyFATRebuild(in: browser, root: root, mode: .allocation, fourKiB: focused == .diskImageRebuildFATFourKiB)
            }
        case .diskImageRebuildFAT32Boot, .diskImageRebuildFAT32BootFourKiB:
            return {
                try await verifyFATRebuild(in: browser, root: root, mode: .boot, fourKiB: focused == .diskImageRebuildFAT32BootFourKiB)
            }
        case .diskImageRebuildFAT32Information, .diskImageRebuildFAT32InformationFourKiB:
            return {
                try await verifyFATRebuild(in: browser, root: root, mode: .information,
                    fourKiB: focused == .diskImageRebuildFAT32InformationFourKiB)
            }
        case .diskImageRebuildExFATBackup, .diskImageRebuildExFATMain, .diskImageRebuildExFATFourKiB,
            .diskImageRenameExFATVolume, .diskImageRenameExFATFourKiB, .diskImageRenameExFATVHD, .diskImageRenameExFATVHDX,
            .diskImageRenameExFATDMG, .diskImageRenameFATVolume, .diskImageRenameFATFourKiB, .diskImageRenameFATVHDX:
            return {
                let legacyFAT = [.diskImageRenameFATVolume, .diskImageRenameFATFourKiB, .diskImageRenameFATVHDX].contains(focused)
                let fixedVHDX = [.diskImageRenameExFATVHDX, .diskImageRenameFATVHDX].contains(focused)
                let readOnlyDMG = focused == .diskImageRenameExFATDMG
                let renaming = legacyFAT || fixedVHDX || readOnlyDMG
                    || [.diskImageRenameExFATVolume, .diskImageRenameExFATFourKiB, .diskImageRenameExFATVHD].contains(focused)
                let fourKiB = focused == .diskImageRenameExFATVHDX
                    || [.diskImageRebuildExFATFourKiB, .diskImageRenameExFATFourKiB, .diskImageRenameFATFourKiB].contains(focused)
                try await verifyFATImageEdit(in: browser, root: root,
                    renaming: renaming, legacyFAT: legacyFAT,
                    reconstructingMain: focused == .diskImageRebuildExFATMain, fourKiB: fourKiB,
                    fixedVHD: focused == .diskImageRenameExFATVHD, fixedVHDX: fixedVHDX, readOnlyDMG: readOnlyDMG)
            }
        case .diskImageRebuildAPFS:
            return {
                try await verifyAPFSHeaderRebuild(in: browser, root: root)
            }
        case .diskImageRebuildAppleFormattedAPFS:
            return {
                try await verifyAppleFormattedAPFSHeaderRebuild(in: browser, root: root)
            }
        case .diskImageRebuildHFS:
            return {
                try await verifyStandaloneHeaderRebuild(in: browser, root: root, ext4: false)
            }
        case .diskImageRebuildExt4:
            return {
                try await verifyStandaloneHeaderRebuild(in: browser, root: root, ext4: true)
            }
        case .diskImageRebuildWrappedExt4:
            return {
                try await verifyStandaloneHeaderRebuild(in: browser, root: root, ext4: true, wrapped: true)
            }
        case .diskImageRenameExt4FourKiB, .diskImageRenameExt4DMG:
            return {
                try await verifyImageLabel(in: browser, root: root, format: .ext4, container: focused == .diskImageRenameExt4DMG ? .dmg : .raw)
            }
        case .diskImageRenameHFSXFourKiB, .diskImageRenameHFSXDMG:
            return {
                try await verifyImageLabel(in: browser, root: root, format: .hfsX, container: focused == .diskImageRenameHFSXDMG ? .dmg : .raw)
            }
        case .diskImageRenameAPFS, .diskImageRenameAPFSPartition, .diskImageRenameAPFSVHD, .diskImageRenameAPFSVHDX, .diskImageRenameAPFSDMG:
            return {
                let container: LabelFixtureContainer = switch focused {
                case .diskImageRenameAPFSVHD: .fixedVHD
                case .diskImageRenameAPFSVHDX: .fixedVHDX
                case .diskImageRenameAPFSDMG: .dmg
                default: .raw
                }
                try await verifyImageLabel(in: browser, root: root, format: .apfs,
                    partitionedAPFS: focused != .diskImageRenameAPFS, container: container)
            }
        case .diskImageRenameNTFS, .diskImageRenameNTFSPartition:
            return {
                try await verifyImageLabel(in: browser, root: root, format: .ntfs, partitionedNTFS: focused == .diskImageRenameNTFSPartition)
            }
        case .diskImageResizeExt4:
            return {
                try await verifyExt4VolumeResize(in: browser, root: root)
            }
        case .diskImageGrowGUID, .diskImageGrowVHD:
            return {
                try await verifyPartitionImageEditing(in: browser, root: root, fixedVHD: focused == .diskImageGrowVHD)
            }
        case .diskImageGrowAppleMap, .diskImageShrinkAppleMap, .diskImageShrinkAppleMapVHD:
            return {
                try await verifyPartitionImageEditing(in: browser, root: root, appleMap: true,
                    shrinking: focused != .diskImageGrowAppleMap, fixedVHD: focused == .diskImageShrinkAppleMapVHD)
            }
        case .diskImageShrinkFAT32, .diskImageGrowFAT32, .diskImageShrinkFAT16, .diskImageGrowFAT16:
            return {
                try await verifyFATVolumeResize(in: browser, root: root,
                    growing: focused == .diskImageGrowFAT32 || focused == .diskImageGrowFAT16,
                    fat16: focused == .diskImageShrinkFAT16 || focused == .diskImageGrowFAT16)
            }
        case .diskImageShrinkExFAT, .diskImageShrinkExFAT4Kn:
            return {
                try await verifyExFATVolumeResize(in: browser, root: root, fourKiB: focused == .diskImageShrinkExFAT4Kn)
            }
        case .diskImageGrowExFAT, .diskImageGrowExFAT4Kn:
            return {
                try await verifyExFATVolumeResize(in: browser, root: root, fourKiB: focused == .diskImageGrowExFAT4Kn, growing: true)
            }
        case .diskImageGrowExFATPartition, .diskImageGrowExFATPartition4Kn:
            return {
                try await verifyPartitionResize(in: browser, root: root, fourKiB: focused == .diskImageGrowExFATPartition4Kn, growing: true)
            }
        case .diskImageShrinkExFATPartition, .diskImageShrinkExFATPartition4Kn:
            return {
                try await verifyPartitionResize(in: browser, root: root, fourKiB: focused == .diskImageShrinkExFATPartition4Kn, growing: false)
            }
        case .diskImageShrinkExFATPartitionDMG:
            return {
                try await verifyPartitionResize(in: browser, root: root, fourKiB: false, growing: false, wrapper: .dmg)
            }
        case .diskImageGrowFAT32Partition, .diskImageGrowFAT32Partition4Kn:
            return {
                try await verifyPartitionResize(in: browser, root: root, fourKiB: focused == .diskImageGrowFAT32Partition4Kn,
                    growing: true, format: .fat32)
            }
        case .diskImageGrowFAT32PartitionQCOW2:
            return {
                try await verifyPartitionResize(in: browser, root: root, fourKiB: false,
                    growing: true, format: .fat32, wrapper: .qcow2)
            }
        case .diskImageGrowExt4Partition4Kn, .diskImageShrinkExt4PartitionMBR:
            return {
                let gpt = focused == .diskImageGrowExt4Partition4Kn
                try await verifyPartitionResize(in: browser, root: root, fourKiB: gpt, growing: gpt, format: .ext4, primaryMBR: !gpt)
            }
        case .diskImageShrinkExt4PartitionQCOW2, .diskImageShrinkExt4PartitionVHD:
            return {
                try await verifyPartitionResize(in: browser, root: root, fourKiB: false, growing: false,
                    format: .ext4, primaryMBR: true, wrapper: focused == .diskImageShrinkExt4PartitionVHD ? .vhd : .qcow2)
            }
        case .diskImageShrinkFAT16Partition, .diskImageGrowFAT16Partition:
            return {
                try await verifyPartitionResize(in: browser, root: root, fourKiB: false,
                    growing: focused == .diskImageGrowFAT16Partition, format: .fat16)
            }
        case .diskImageShrinkFAT32Partition, .diskImageShrinkFAT32Partition4Kn:
            return {
                try await verifyPartitionResize(in: browser, root: root, fourKiB: focused == .diskImageShrinkFAT32Partition4Kn,
                    growing: false, format: .fat32)
            }
        case .diskImageGrowFAT32PrimaryPartition, .diskImageShrinkFAT32PrimaryPartition:
            return {
                try await verifyPartitionResize(in: browser, root: root, fourKiB: false,
                    growing: focused == .diskImageGrowFAT32PrimaryPartition, format: .fat32, primaryMBR: true)
            }
        case .diskImageGrowExFATPrimaryPartition, .diskImageShrinkExFATPrimaryPartition:
            return {
                try await verifyPartitionResize(in: browser, root: root, fourKiB: false,
                    growing: focused == .diskImageGrowExFATPrimaryPartition, primaryMBR: true)
            }
        case .diskImageConvertVHDX:
            return {
                try await verifyVHDXRawCopy(in: browser, root: root)
            }
        case .diskImageQCOW2RoundTrip:
            return {
                try await verifyQCOW2RoundTrip(in: browser, root: root)
            }
        case .diskImageWriteVHDX, .diskImageWriteVHDX512:
            return {
                try await verifyVHDXFixedCopy(in: browser, root: root, fourKiB: focused == .diskImageWriteVHDX)
            }
        case .diskImageShrinkGUID, .diskImageShrinkVHD, .diskImageShrinkDMG:
            return {
                try await verifyPartitionImageEditing(in: browser, root: root, shrinking: true,
                    fixedVHD: focused == .diskImageShrinkVHD, readOnlyDMG: focused == .diskImageShrinkDMG)
            }
        case .diskImageShrinkMBR, .diskImageShrinkMBRRaw, .diskImageShrinkMBRVHD, .diskImageShrinkMBRVHDX, .diskImageShrinkMBRQCOW2:
            return {
                try await verifyPartitionImageEditing(in: browser, root: root, masterBootRecord: true, shrinking: true,
                    fixedVHD: focused == .diskImageShrinkMBRVHD, fixedVHDX: focused == .diskImageShrinkMBRVHDX,
                    qcow2: focused == .diskImageShrinkMBRQCOW2, rawSuffix: focused == .diskImageShrinkMBRRaw)
            }
        case .diskImageShrinkQCOW2:
            return {
                try await verifyPartitionImageEditing(in: browser, root: root, shrinking: true, qcow2: true)
            }
        case .diskImageConvertMBR, .diskImageConvertMBRDMG, .diskImageConvertMBRQCOW2, .diskImageConvertExtendedMBR:
            return {
                try await verifyDetachedGUIDCopy(in: browser, root: root, mode: .primaryMBR,
                    qcow2Source: focused == .diskImageConvertMBRQCOW2 || focused == .diskImageConvertExtendedMBR,
                    extendedMBR: focused == .diskImageConvertExtendedMBR, readOnlyDMGForMBR: focused == .diskImageConvertMBRDMG)
            }
        case .diskImageConvertAppleMap:
            return {
                try await verifyDetachedGUIDCopy(in: browser, root: root, mode: .appleMap, qcow2Source: true)
            }
        case .diskImageGUIDToMBR, .diskImageGUIDToMBRVHD:
            return {
                try await verifyDetachedGUIDCopy(in: browser, root: root, mode: .toMBR, fixedVHDForMBR: focused == .diskImageGUIDToMBRVHD)
            }
        case .diskImageGUIDToMBRQCOW2:
            return {
                try await verifyDetachedGUIDCopy(in: browser, root: root, mode: .toMBR, qcow2Source: true)
            }
        case .diskImageGUIDToMBRDMG:
            return {
                try await verifyDetachedGUIDCopy(in: browser, root: root, mode: .toMBR, readOnlyDMGForMBR: true)
            }
        case .diskImageWrapVolume:
            return {
                try await verifyDetachedGUIDCopy(in: browser, root: root, mode: .standaloneVolume)
            }
        case .diskImageWrapFAT32, .diskImageWrapFAT32FourKiB, .diskImageWrapExFAT, .diskImageWrapExFATFourKiB:
            return {
                let format: BlankDiskImageOptions.Layout = [.diskImageWrapFAT32, .diskImageWrapFAT32FourKiB].contains(focused)
                    ? .volumeFAT32 : .volumeExFAT
                try await verifyDetachedGUIDCopy(in: browser, root: root, mode: .standaloneVolume, wrapping: format,
                    fourKiB: [.diskImageWrapFAT32FourKiB, .diskImageWrapExFATFourKiB].contains(focused))
            }
        case .diskImageChangeGUIDSectorSize:
            return {
                try await verifyDetachedGUIDCopy(in: browser, root: root, mode: .sectorSize)
            }
        case .diskImageConvertToVHD, .diskImageConvertToRaw:
            return {
                try await verifyDetachedGUIDCopy(in: browser, root: root, mode: focused == .diskImageConvertToVHD ? .toVHD : .toRaw)
            }
        case .diskImageConvertToDMG, .diskImageConvertFromDMG:
            return {
                try await verifyDetachedGUIDCopy(in: browser, root: root, mode: focused == .diskImageConvertToDMG ? .toDMG : .fromDMG)
            }
        case .diskImageAddExFAT:
            return {
                try await verifyPartitionImageEditing(in: browser, root: root, adding: .exFAT)
            }
        case .diskImageAddVHDPartition:
            return {
                try await verifyPartitionImageEditing(in: browser, root: root, adding: .exFAT, fixedVHD: true)
            }
        case .diskImageAddVHDXPartition:
            return {
                try await verifyPartitionImageEditing(in: browser, root: root, adding: .exFAT, fixedVHDX: true)
            }
        case .diskImageAddVHDXMBRPartition:
            return {
                try await verifyPartitionImageEditing(in: browser, root: root, adding: .fat32, masterBootRecord: true, fixedVHDX: true)
            }
        case .diskImageAddFAT32:
            return {
                try await verifyPartitionImageEditing(in: browser, root: root, adding: .fat32)
            }
        case .diskImageAddExt4:
            return {
                try await verifyPartitionImageEditing(in: browser, root: root, adding: .ext4)
            }
        case .diskImageAddEFI:
            return {
                try await verifyPartitionImageEditing(in: browser, root: root, addingEFI: true)
            }
        case .diskImageAddEFIFourKiB:
            return {
                try await verifyPartitionImageEditing(in: browser, root: root, addingEFI: true,
                    multipleGaps: true, sectorBytes: 4_096)
            }
        case .diskImageAddEFIFromVHDX:
            return {
                try await verifyPartitionImageEditing(in: browser, root: root, addingEFI: true, fixedVHDX: true)
            }
        case .diskImageAddAPFS:
            return {
                try await verifyPartitionImageEditing(in: browser, root: root, adding: .apfs)
            }
        case .diskImageAddAPFSFromDMG:
            return {
                try await verifyPartitionImageEditing(in: browser, root: root, adding: .apfs, readOnlyDMG: true)
            }
        case .diskImageAddAPFSFourKiB:
            return {
                try await verifyPartitionImageEditing(in: browser, root: root, adding: .apfs, multipleGaps: true, sectorBytes: 4_096)
            }
        case .diskImageAddGap:
            return {
                try await verifyPartitionImageEditing(in: browser, root: root, adding: .ext4, multipleGaps: true)
            }
        case .diskImageAddFourKiB:
            return {
                try await verifyPartitionImageEditing(in: browser, root: root, adding: .ext4, multipleGaps: true, sectorBytes: 4_096)
            }
        case .diskImageAddExFATFourKiB:
            return {
                try await verifyPartitionImageEditing(in: browser, root: root, adding: .exFAT, multipleGaps: true, sectorBytes: 4_096)
            }
        case .diskImageAddFAT32FourKiB:
            return {
                try await verifyPartitionImageEditing(in: browser, root: root, adding: .fat32, multipleGaps: true, sectorBytes: 4_096)
            }
        case .diskImageAddMBR:
            return {
                try await verifyPartitionImageEditing(in: browser, root: root, adding: .fat32, masterBootRecord: true)
            }
        case .diskImageFormatPartition:
            return {
                try await verifyEditPartitionInImage(in: browser, root: root, edit: .format)
            }
        case .diskImageInitializeVHDPartition:
            return {
                try await verifyEditPartitionInImage(in: browser, root: root, edit: .format, formatAPFS: true,
                    fixedVHD: true, unformatted: true)
            }
        case .diskImageInitializeVHDXPartition:
            return {
                try await verifyEditPartitionInImage(in: browser, root: root, edit: .format, formatAPFS: true,
                    fourKiB: true, fixedVHDX: true, unformatted: true)
            }
        case .diskImageRemoveEmptyPartition:
            return {
                try await verifyEditPartitionInImage(in: browser, root: root, edit: .remove, unformatted: true)
            }
        case .diskImageFormatExactPartition:
            return {
                try await verifyEditPartitionInImage(in: browser, root: root, edit: .format, nonMiBVolume: true)
            }
        case .diskImageFormatAPFSPartition:
            return {
                try await verifyEditPartitionInImage(in: browser, root: root, edit: .format, formatAPFS: true)
            }
        case .diskImageFormatAPFSFourKiB:
            return {
                try await verifyEditPartitionInImage(in: browser, root: root, edit: .format, formatAPFS: true, fourKiB: true)
            }
        case .diskImageFormatVHDPartition:
            return {
                try await verifyEditPartitionInImage(in: browser, root: root, edit: .format, formatAPFS: true, fixedVHD: true)
            }
        case .diskImageFormatVHDXPartition:
            return {
                try await verifyEditPartitionInImage(in: browser, root: root, edit: .format, formatAPFS: true,
                    fourKiB: true, fixedVHDX: true)
            }
        case .diskImageFormatQCOW2Partition:
            return {
                try await verifyEditPartitionInImage(in: browser, root: root, edit: .format, formatAPFS: true, qcow2: true)
            }
        case .diskImageFormatDMGPartition, .diskImageRemoveDMGPartition:
            return {
                let formatting = focused == .diskImageFormatDMGPartition
                try await verifyEditPartitionInImage(in: browser, root: root, edit: formatting ? .format : .remove,
                    formatAPFS: formatting, readOnlyDMG: true)
            }
        case .diskImageRenameDMGPartition:
            return {
                try await verifyEditPartitionInImage(in: browser, root: root, edit: .rename, readOnlyDMG: true)
            }
        case .diskImageRenamePartition, .diskImageRenameVHDPartition:
            return {
                try await verifyEditPartitionInImage(in: browser, root: root, edit: .rename,
                    fixedVHD: focused == .diskImageRenameVHDPartition)
            }
        case .diskImageRenameVHDXPartition:
            return {
                try await verifyEditPartitionInImage(in: browser, root: root, edit: .rename, fourKiB: true, fixedVHDX: true)
            }
        case .diskImageRenameQCOW2Partition:
            return {
                try await verifyEditPartitionInImage(in: browser, root: root, edit: .rename, qcow2: true)
            }
        case .diskImageRenameAppleQCOW2Partition:
            return {
                try await verifyEditPartitionInImage(in: browser, root: root, edit: .rename, appleMap: true, qcow2: true)
            }
        case .diskImageMovePartition, .diskImageMoveVHDXPartition, .diskImageMoveDMGPartition, .diskImageMoveQCOW2Partition,
             .diskImageMoveMBRPartition, .diskImageMoveApplePartition, .diskImageMoveAppleVHDPartition, .diskImageMoveAppleQCOW2Partition:
            return {
                try await verifyMovePartitionImage(in: browser, root: root, scenario: focused)
            }
        case .diskImageVerifyVHDXAPFS:
            return {
                try await verifyVHDXAPFSImageProperties(settings: browser.settings, root: root)
            }
        case .diskImageFormatApplePartition, .diskImageFormatAppleVHDPartition, .diskImageFormatAppleVHDXPartition:
            return {
                try await verifyEditPartitionInImage(in: browser, root: root, edit: .format, appleMap: true,
                    fixedVHD: focused == .diskImageFormatAppleVHDPartition, fixedVHDX: focused == .diskImageFormatAppleVHDXPartition)
            }
        case .diskImageFormatVolume, .diskImageFormatZeroFilledRaw, .diskImageFormatZeroFilledVHD, .diskImageFormatNTFSVolume,
             .diskImageFormatVHDXVolume, .diskImageFormatVHDVolume, .diskImageFormatDMGVolume,
             .diskImageFormatFixedVHDXOutput, .diskImageFormatQCOW2Output:
            return {
                try await verifyFormatStandaloneVolume(in: browser, root: root, scenario: focused)
            }
        case .diskImageEditAppleSlots:
            return {
                try await verifyEditPartitionInImage(in: browser, root: root, edit: .remove, appleMap: true)
            }
        case .diskImageRemovePartition, .diskImageRemoveVHDPartition:
            return {
                try await verifyEditPartitionInImage(in: browser, root: root, edit: .remove, fixedVHD: focused == .diskImageRemoveVHDPartition)
            }
        case .diskImageRemoveVHDXPartition:
            return {
                try await verifyEditPartitionInImage(in: browser, root: root, edit: .remove, fixedVHDX: true)
            }
        case .diskImageCopyExt4Partition, .diskImageCopyFAT32Partition, .diskImageCopyQCOW2Partition, .diskImageCopyMBRQCOW2Partition:
            return {
                try await verifyDetachedPartitionCopy(in: browser, root: root,
                    fat32: focused == .diskImageCopyFAT32Partition,
                    qcow2: focused == .diskImageCopyQCOW2Partition || focused == .diskImageCopyMBRQCOW2Partition,
                    mbr: focused == .diskImageCopyMBRQCOW2Partition)
            }
        case .diskImageCopyNTFSPartition:
            return {
                try await verifyDetachedNTFSCopy(in: browser, root: root)
            }
        case .diskImageCreateFiles, .diskImageCreateFAT32FourKiB, .diskImageCreateFAT16Files, .diskImageCreateExFATFiles, .diskImageCreateExFATFourKiB,
            .diskImageCreateEFIFiles, .diskImageCreateUDIFFiles, .diskImageCreateISOFiles,
            .diskImageCreateHFSFiles, .diskImageCreateExt4Files:
            return {
                let format: BlankDiskImageOptions.IncludedFilesVolume = switch focused {
                case .diskImageCreateFAT16Files, .diskImageCreateUDIFFiles: .fat16
                case .diskImageCreateExFATFiles, .diskImageCreateExFATFourKiB, .diskImageCreateEFIFiles: .exFAT
                case .diskImageCreateISOFiles: .opticalISO
                case .diskImageCreateHFSFiles: .hfsX
                case .diskImageCreateExt4Files: .ext4
                default: .fat32
                }
                try await verifyDiskImageWithSelectedFiles(in: browser, root: root, format: format,
                    efi: focused == .diskImageCreateEFIFiles, asUDIF: focused == .diskImageCreateUDIFFiles,
                    fourKiB: focused == .diskImageCreateExFATFourKiB || focused == .diskImageCreateFAT32FourKiB)
            }
        case .binaryPlistCopy:
            return {
                try await verifyBinaryPropertyListCopy(in: browser, root: root)
            }
        case .nextcloudBrowser:
            return {
                try await verifyWebDAVBrowser(.nextcloud, in: browser, root: root)
            }
        case .nextcloudRecentFiles:
            return {
                try await verifyWebDAVBrowser(.nextcloud, in: browser, root: root, reportJourney: .recentFiles)
            }
        case .nextcloudIncomingShares:
            return {
                try await verifyWebDAVBrowser(.nextcloud, in: browser, root: root, reportJourney: .incomingShares)
            }
        case .nextcloudPublicLinks:
            return {
                try await verifyWebDAVBrowser(.nextcloud, in: browser, root: root, reportJourney: .publicLinks)
            }
        case .nextcloudComments:
            return {
                try await verifyWebDAVBrowser(.nextcloud, in: browser, root: root, serverChanges: .readOnly, reportJourney: .comments)
            }
        case .nextcloudCommentPost:
            return {
                try await verifyWebDAVBrowser(.nextcloud, in: browser, root: root, serverChanges: .previewCheckedChanges, reportJourney: .commentPost)
            }
        case .nextcloudItemActivity:
            return {
                try await verifyWebDAVBrowser(.nextcloud, in: browser, root: root, serverChanges: .readOnly, reportJourney: .itemActivity)
            }
        case .ownCloudPublicLinks:
            return {
                try await verifyWebDAVBrowser(.ownCloudServer, in: browser, root: root, reportJourney: .publicLinks)
            }
        case .ownCloudIncomingShares:
            return {
                try await verifyWebDAVBrowser(.ownCloudServer, in: browser, root: root, reportJourney: .incomingShares)
            }
        case .nextcloudReadOnly:
            return {
                try await verifyWebDAVBrowser(.nextcloud, in: browser, root: root, serverChanges: .readOnly)
            }
        case .nextcloudPreviewFolders:
            return {
                try await verifyWebDAVBrowser(.nextcloud, in: browser, root: root, serverChanges: .previewCheckedChanges)
            }
        case .nextcloudFileCopy:
            return {
                try await verifyNextcloudFileCopy(in: browser, root: root)
            }
        case .nextcloudRename:
            return {
                try await verifyClassicDAVRename(in: browser, root: root)
            }
        case .nextcloudOriginalSave, .nextcloudVersionRestore, .ownCloudOriginalSave, .openCloudOriginalSave:
            return {
                let provider: WebDAVProvider = switch focused {
                case .ownCloudOriginalSave: .ownCloudServer
                case .openCloudOriginalSave: .openCloud
                default: .nextcloud
                }
                try await verifyWebDAVOriginalSave(in: browser, root: root, provider: provider,
                    restoringEarlier: focused == .nextcloudVersionRestore)
            }
        case .ownCloudBrowser:
            return {
                try await verifyWebDAVBrowser(.ownCloudServer, in: browser, root: root)
            }
        case .ownCloudVersion:
            return {
                try await verifyWebDAVBrowser(.ownCloudServer, in: browser, root: root, onlyClassicVersions: true)
            }
        case .ownCloudTrash, .ownCloudTrashWithDifferentName:
            return {
                try await verifyWebDAVBrowser(.ownCloudServer, in: browser, root: root,
                    serverChanges: focused == .ownCloudTrash ? .previewCheckedChanges : .qualifiedWrites, onlyClassicTrash: true)
            }
        case .ownCloudRename:
            return {
                try await verifyClassicDAVRename(in: browser, root: root, provider: .ownCloudServer)
            }
        case .ownCloudDuplicate:
            return {
                try await verifyOwnCloudDuplicate(in: browser, root: root)
            }
        case .ownCloudChunkedUpload:
            return {
                try await verifyWebDAVChunkedUpload(in: browser, root: root, classic: true)
            }
        case .ownCloudLargeUpload:
            return {
                try await verifyWebDAVChunkedUpload(in: browser, root: root, classic: true, largeClassic: true)
            }
        case .ownCloudFolderUpload:
            return {
                try await verifyOwnCloudFolderUpload(in: browser, root: root)
            }
        case .ownCloudNameSearch:
            return {
                try await verifyOwnCloudNameSearch(in: browser)
            }
        case .ownCloudEmptyFile:
            return {
                try await verifyOwnCloudEmptyFile(in: browser, root: root)
            }
        case .ownCloudPaneCopy:
            return {
                try await verifyNextcloudSiblingPaneCopy(in: browser, root: root, classic: true)
            }
        case .ownCloudPreviewFolders:
            return {
                try await verifyWebDAVBrowser(.ownCloudServer, in: browser, root: root, serverChanges: .previewCheckedChanges)
            }
        case .infiniteScaleBrowser:
            return {
                try await verifyPersonalSpace(.ownCloudInfiniteScale, in: browser, root: root)
            }
        case .infiniteScaleTrash:
            return {
                try await verifyPersonalSpace(.ownCloudInfiniteScale, in: browser, root: root, onlyTrash: true)
            }
        case .infiniteScaleNameSearch:
            return {
                try await verifyPersonalSpace(.ownCloudInfiniteScale, in: browser, root: root, onlySearch: .personal)
            }
        case .infiniteScaleFolderCreate:
            return {
                try await verifyPersonalSpace(.ownCloudInfiniteScale, in: browser, root: root, onlyCreation: true)
            }
        case .infiniteScaleNestedFolderCreate:
            return {
                try await verifyPersonalSpace(.ownCloudInfiniteScale, in: browser, root: root, onlyNestedCreation: true)
            }
        case .infiniteScaleFolderTab:
            return {
                try await verifyPersonalSpace(.ownCloudInfiniteScale, in: browser, root: root, onlyFolderTab: true)
            }
        case .infiniteScaleLargeDownload:
            return {
                try await verifyPersonalSpace(.ownCloudInfiniteScale, in: browser, root: root, streamed: .file)
            }
        case .infiniteScaleLargeFolder:
            return {
                try await verifyPersonalSpace(.ownCloudInfiniteScale, in: browser, root: root, streamed: .folder)
            }
        case .infiniteScaleProjectDownload:
            return {
                try await verifyPersonalSpace(.ownCloudInfiniteScale, in: browser, root: root, streamed: .projectFolder)
            }
        case .infiniteScaleProjectFolderTab:
            return {
                try await verifyPersonalSpace(.ownCloudInfiniteScale, in: browser, root: root, onlyProjectFolderTab: true)
            }
        case .infiniteScaleLargeVersion:
            return {
                try await verifyPersonalSpace(.ownCloudInfiniteScale, in: browser, root: root, streamed: .version)
            }
        case .openCloudBrowser:
            return {
                try await verifyPersonalSpace(.openCloud, in: browser, root: root)
            }
        case .openCloudPrivateLinks:
            return {
                try await verifyPersonalSpace(.openCloud, in: browser, root: root, onlyLinks: true)
            }
        case .openCloudProjectLinks:
            return {
                try await verifyPersonalSpace(.openCloud, in: browser, root: root, onlyProjectLinks: true)
            }
        case .openCloudIncomingShares:
            return {
                try await verifyPersonalSpace(.openCloud, in: browser, root: root, onlyIncomingShares: true)
            }
        case .openCloudNameSearch:
            return {
                try await verifyPersonalSpace(.openCloud, in: browser, root: root, onlySearch: .personal)
            }
        case .openCloudProjectNameSearch:
            return {
                try await verifyPersonalSpace(.openCloud, in: browser, root: root, onlySearch: .project)
            }
        case .openCloudTrash:
            return {
                try await verifyPersonalSpace(.openCloud, in: browser, root: root, onlyTrash: true)
            }
        case .openCloudFolderCreate:
            return {
                try await verifyPersonalSpace(.openCloud, in: browser, root: root, onlyCreation: true)
            }
        case .openCloudLargeDownload:
            return {
                try await verifyPersonalSpace(.openCloud, in: browser, root: root, streamed: .file)
            }
        case .openCloudLargeFolder:
            return {
                try await verifyPersonalSpace(.openCloud, in: browser, root: root, streamed: .folder)
            }
        case .openCloudProjectDownload:
            return {
                try await verifyPersonalSpace(.openCloud, in: browser, root: root, streamed: .projectFolder)
            }
        case .openCloudProjectFolderTab:
            return {
                try await verifyPersonalSpace(.openCloud, in: browser, root: root, onlyProjectFolderTab: true)
            }
        case .openCloudLargeVersion:
            return {
                try await verifyPersonalSpace(.openCloud, in: browser, root: root, streamed: .version)
            }
        case .ownCloudLargeDownload:
            return {
                try await verifyNextcloudLargeDownload(in: browser, root: root, provider: .ownCloudServer)
            }
        case .nextcloudLargeFolder:
            return {
                try await verifyLargeWebDAVFolder(in: browser, root: root, provider: .nextcloud)
            }
        case .ownCloudLargeFolder:
            return {
                try await verifyLargeWebDAVFolder(in: browser, root: root, provider: .ownCloudServer)
            }
        case .standardWebDAVBrowser:
            return {
                try await verifyStandardWebDAVBrowser(in: browser, root: root)
            }
        case .standardWebDAVRootFolderCreate:
            return {
                try await verifyCustomWebDAVRootFolder(in: browser, root: root)
            }
        case .standardWebDAVRootFileCreate:
            return {
                try await WebDAVRootFileVerification.run(in: browser, root: root)
            }
        case .standardWebDAVFolderTab:
            return {
                try await verifyStandardWebDAVBrowser(in: browser, root: root, onlyFolderTab: true)
            }
        case .standardWebDAVFolderPaneCopy:
            return {
                try await verifyWebDAVFolderPaneCopy(in: browser, root: root)
            }
        case .standardWebDAVLargeDownload:
            return {
                try await verifyStandardWebDAVBrowser(in: browser, root: root, staged: true)
                try await verifyNamedWebDAVBrowsers(in: browser, root: root)
            }
        case .standardWebDAVLargeFolder:
            return {
                try await verifyLargeWebDAVFolder(in: browser, root: root, provider: .standard)
            }
        case .pydioCellsBrowser:
            return {
                try await verifyStandardWebDAVBrowser(in: browser, root: root, provider: .pydioCells)
            }
        case .dropboxBrowser, .dropboxVersionCopy, .dropboxStoredVersionRestore, .dropboxLargeUpload, .dropboxFileLock, .dropboxChecksum:
            return {
                try await verifyDropboxBrowser(in: browser, root: root, onlyEarlierCopy: focused == .dropboxVersionCopy,
                    onlyStagedUpload: focused == .dropboxLargeUpload, onlyStoredRestore: focused == .dropboxStoredVersionRestore,
                    onlyFileLock: focused == .dropboxFileLock, onlyChecksum: focused == .dropboxChecksum)
            }
        case .dropboxDeletedEntries, .dropboxDeletedCopy:
            return {
                try await verifyDropboxDeletedEntries(in: browser, root: root, copying: focused == .dropboxDeletedCopy)
            }
        case .dropboxPersonal:
            return {
                try await verifyDropboxPersonal(in: browser, root: root)
            }
        case .dropboxPersonalFolder:
            return {
                try await verifyDropboxPersonalFolder(in: browser, root: root)
            }
        case .dropboxPersonalFile:
            return {
                try await verifyDropboxPersonalFile(in: browser, root: root)
            }
        case .dropboxFolderUpload:
            return {
                try await verifyDropboxFolderUpload(in: browser, root: root)
            }
        case .dropboxDuplicateFolder:
            return {
                try await verifyDropboxFolderDuplicate(in: browser, root: root)
            }
        case .dropboxFolderRowUpload:
            return {
                try await verifyDropboxFolderRowUpload(in: browser, root: root)
            }
        case .dropboxFolderDownload, .dropboxFolderPaneCopy:
            return {
                try await verifyDropboxFolderDownload(in: browser, root: root, paneCopy: focused == .dropboxFolderPaneCopy)
            }
        case .dropboxNestedSave, .dropboxPersonalSave, .dropboxPersonalFolderSave:
            return {
                try await verifyDropboxNestedSave(in: browser, root: root, personal: focused != .dropboxNestedSave,
                    personalFolder: focused == .dropboxPersonalFolderSave)
            }
        case .dropboxPaneMove, .dropboxPaneMoveActivity, .dropboxFolderPaneMove:
            return {
                try await verifyDropboxPaneMove(in: browser, root: root, coldActivity: focused == .dropboxPaneMoveActivity,
                    folder: focused == .dropboxFolderPaneMove)
            }
        case .dropboxNestedRename:
            return {
                try await verifyDropboxNestedSave(in: browser, root: root, onlyRename: true)
            }
        case .dropboxFolderRename:
            return {
                try await verifyDropboxNestedSave(in: browser, root: root, renamingFolder: true)
            }
        case .oneDriveBrowser, .oneDriveVersionReport, .oneDriveDraftReplacement:
            return {
                try await verifyOneDriveBrowser(in: browser, root: root, onlyVersionReport: focused == .oneDriveVersionReport,
                    onlyDraftReplacement: focused == .oneDriveDraftReplacement)
            }
        case .oneDriveDraftFinish:
            return {
                try await OneDriveDraftFinishVerification.run(in: browser, root: root)
            }
        case .oneDriveLargeUpload:
            return {
                try await verifyLargeOneDriveUpload(in: browser, root: root)
            }
        case .oneDriveLargeDownload, .oneDriveLargeVersion:
            return {
                try await verifyOneDriveBrowser(in: browser, root: root, onlyLargeDownload: true,
                    earlier: focused == .oneDriveLargeVersion)
            }
        case .oneDriveStoredVersionRestore:
            return {
                try await verifyOneDriveBrowser(in: browser, root: root, onlyVersionRestore: true)
            }
        case .oneDriveThumbnail:
            return {
                try await verifyOneDriveThumbnail(in: browser, root: root)
            }
        case .oneDriveSharing:
            return {
                try await verifyOneDriveBrowser(in: browser, root: root, onlySharing: true)
            }
        case .oneDriveMedia:
            return {
                try await verifyOneDriveMediaDetails(in: browser, root: root)
            }
        case .oneDriveChecksum:
            return {
                try await verifyOneDriveChecksum(in: browser, root: root)
            }
        case .oneDriveFolderRename:
            return {
                try await verifyOneDriveBrowser(in: browser, root: root, onlyFolderRename: true)
            }
        case .oneDriveFolderTrash:
            return {
                try await verifyOneDriveBrowser(in: browser, root: root, onlyFolderTrash: true)
            }
        case .oneDriveCreateText:
            return {
                try await verifyOneDriveCreateText(in: browser, root: root)
            }
        case .oneDriveFolderUpload:
            return {
                try await verifyOneDriveFolderUpload(in: browser, root: root)
            }
        case .oneDriveFolderDownload, .oneDriveFolderPaneCopy:
            return {
                try await verifyOneDriveFolderDownload(in: browser, root: root, paneCopy: focused == .oneDriveFolderPaneCopy)
            }
        case .oneDriveSiblingCopy:
            return {
                try await verifyOneDriveSiblingCopy(in: browser, root: root)
            }
        case .oneDriveSiblingMove, .oneDriveSiblingFolderMove:
            return {
                try await verifyOneDriveSiblingMove(in: browser, root: root, movingFolder: focused == .oneDriveSiblingFolderMove)
            }
        case .oneDriveSiblingFolderCopy:
            return {
                try await verifyOneDriveSiblingFolderCopy(in: browser, root: root)
            }
        case .oneDriveDuplicateFolder:
            return {
                try await verifyOneDriveFolderDuplicate(in: browser, root: root)
            }
        case .oneDriveVersionCopy:
            return {
                try await verifyOneDriveVersionCopy(in: browser, root: root)
            }
        case .connectedFolderTabs:
            return {
                try await verifyConnectedFolderTabs(in: browser)
            }
        case .networkConnectionWizard:
            return {
                try await NetworkConnectionWizardVerification.run(in: browser, root: root)
            }
        case .syncedDrivePaneCopy, .iCloudDrivePaneCopy:
            return {
                try await verifySyncedDrivePaneCopy(in: browser, root: root, drive: focused == .iCloudDrivePaneCopy ? .iCloud : .oneDrive)
            }
        case .folderComparisonEditor:
            return {
                #if !TRAVERSE_NETWORK_QUALIFICATION
                try await WorkspaceNavigationVerification.verifyComparisonEditorJourney(in: browser, root: fixture)
                #else
                throw Failure.invalid
                #endif
            }
        case .iCloudPaneDrop:
            return {
                try await verifyICloudPaneDrop(in: browser, root: root)
            }
        case .iCloudGroupDownloadRemoval:
            return {
                try await UIVerification.verifyICloudGroupedDownloadRemoval(under: root)
            }
        case .seafileBrowser:
            return {
                try await verifySeafileBrowser(in: browser, root: root)
            }
        case .seafileVersionDraft:
            return {
                try await verifySeafileBrowser(in: browser, root: root, onlyEarlierDraft: true)
            }
        case .seafileStarChanges:
            return {
                try await verifySeafileBrowser(in: browser, root: root, onlyStarChanges: true)
            }
        case .seafileCreateLibrary:
            return {
                try await verifySeafileCreateLibrary(in: browser, root: root)
            }
        case .seafileRenameLibrary:
            return {
                try await verifySeafileRenameLibrary(in: browser, root: root)
            }
        case .seafileLibraryHistory:
            return {
                try await verifySeafileLibraryHistory(in: browser)
            }
        case .seafileLargeDownload, .seafileLargeVersion:
            return {
                try await verifySeafileBrowser(in: browser, root: root, allowingServerChanges: false,
                    largeDownload: focused == .seafileLargeVersion ? .earlier : .current)
            }
        case .seafileReadOnly:
            return {
                try await verifySeafileBrowser(in: browser, root: root, allowingServerChanges: false)
            }
        case .seafileTrashFormerFolder:
            return {
                try await verifySeafileBrowser(in: browser, root: root, allowingServerChanges: false, openTrashFolder: true)
            }
        case .seafileTrashComparison:
            return {
                try await verifySeafileBrowser(in: browser, root: root, allowingServerChanges: false, compareTrashText: true)
            }
        case .seafileTrashDownload, .seafileTrashFolderDownload:
            return {
                try await verifySeafileBrowser(in: browser, root: root, allowingServerChanges: false,
                    trashDownload: focused == .seafileTrashFolderDownload ? .folder : .file)
            }
        case .seafileTrashCopy:
            return {
                try await verifySeafileBrowser(in: browser, root: root, copyTrashToFolder: true)
            }
        case .seafilePaneCopy, .seafileCrossAccountPaneCopy:
            return {
                try await verifySeafilePaneCopy(in: browser, root: root, acrossAccounts: focused == .seafileCrossAccountPaneCopy)
            }
        case .seafileLibraryFolderCopy:
            return {
                try await verifySeafileLibraryFolderCopy(in: browser, root: root)
            }
        case .seafileRefreshFolder, .seafileSubfolderUpload, .seafileSubfolderCreation, .seafileSubfolderDuplicate,
             .seafileFolderUpload, .seafileFolderDownload, .seafileFolderPaneCopy, .seafileFolderTab, .seafileVersionCopy:
            return {
                let journey: SeafileFolderJourney = switch focused {
                case .seafileSubfolderUpload: .upload
                case .seafileSubfolderCreation: .create
                case .seafileSubfolderDuplicate: .duplicate
                case .seafileVersionCopy: .versionCopy
                case .seafileFolderUpload: .folderUpload
                case .seafileFolderDownload: .folderDownload
                case .seafileFolderPaneCopy: .folderPaneCopy
                case .seafileFolderTab: .folderTab
                default: .refresh
                }
                try await verifySeafileRefreshFolder(in: browser, root: root, journey: journey)
            }
        case .cloudSorting:
            return {
                try await verifyCloudSorting(in: browser, root: root)
            }
        case .s3Browser:
            return {
                try await verifyS3Browser(in: browser, root: root)
            }
        case .s3FolderDownload, .s3FolderPaneCopy:
            return {
                try await verifyS3Browser(in: browser, root: root, folderDownloadOnly: true, paneCopy: focused == .s3FolderPaneCopy)
            }
        case .s3ArchiveAvailability:
            return {
                try await verifyS3ArchiveAvailability(in: browser, root: root)
            }
        case .s3ArchiveRestore:
            return {
                try await verifyS3ArchiveRestore(in: browser, root: root)
            }
        case .s3Versions:
            return {
                try await verifyS3Versions(in: browser, root: root)
            }
        case .s3DeletedObjects, .s3LargeDeletedObjects:
            return {
                try await verifyS3DeletedObjects(in: browser, root: root, large: focused == .s3LargeDeletedObjects)
            }
        case .wasabiBucketCompliance:
            return {
                try await verifyWasabiBucketCompliance(in: browser)
            }
        case .wasabiVersionHistory:
            return {
                try await S3ProviderVersionVerification.readOnlyHistory(.wasabi, in: browser, root: root)
            }
        case .backblazeBucketLifecycle:
            return {
                try await S3ProviderVersionVerification.backblazeLifecycle(in: browser)
            }
        case .backblazeVersionHistory:
            return {
                try await S3ProviderVersionVerification.backblaze(in: browser, root: root)
            }
        case .scalewayBucketVersioning:
            return {
                try await S3ProviderVersionVerification.scaleway(in: browser)
            }
        case .s3BucketVersioning:
            return {
                try await verifyS3BucketVersioning(in: browser)
            }
        case .s3OriginalTextSave:
            return {
                try await S3AWSOriginalTextSaveVerification.run(in: browser, root: root)
            }
        case .s3EarlierTextPromotion:
            return {
                try await S3EarlierTextPromotionVerification.run(in: browser, root: root)
            }
        case .s3VersionCopy:
            return {
                try await verifyS3Versions(in: browser, root: root, copying: true)
            }
        case .s3LargeUpload:
            return {
                try await verifyS3Upload(in: browser, root: root, larger: true)
            }
        case .cloudflareUpload, .cloudflareLocalImport:
            return {
                try await verifyCloudflareUpload(in: browser, root: root, localImportsOnly: focused == .cloudflareLocalImport)
            }
        case .cloudflareOriginalSave:
            return {
                try await verifyCloudflareOriginalSave(in: browser, root: root)
            }
        case .scalewaySingleUpload, .scalewayGroupUpload, .scalewayEditorCopy:
            return {
                let journey: ScalewayFileVerification.Journey = switch focused {
                case .scalewayGroupUpload: .groupedUpload
                case .scalewayEditorCopy: .editor
                default: .upload
                }
                try await ScalewayFileVerification.run(in: browser, root: root, journey: journey)
            }
        case .s3LargeDownload:
            return {
                try await verifyS3Versions(in: browser, root: root, large: true)
            }
        case .s3LargeSelection:
            return {
                try await verifyS3Versions(in: browser, root: root, large: true, grouped: true)
            }
        case .s3NameSearch:
            return {
                try await verifyS3NameSearch(in: browser)
            }
        case .s3NewItems:
            return {
                try await verifyS3NewItems(in: browser, root: root)
            }
        case .s3FolderUpload:
            return {
                try await verifyS3FolderUpload(in: browser, root: root)
            }
        case .s3SiblingCopy:
            return {
                try await verifyS3SiblingPaneCopy(in: browser, root: root)
            }
        case .s3ChecksummedDuplicate:
            return {
                try await verifyS3ChecksummedDuplicate(in: browser, root: root)
            }
        case .s3ChecksummedPaneCopy:
            return {
                try await verifyS3SiblingPaneCopy(in: browser, root: root, usingServerChecksum: true)
            }
        case .cloudCopyReview:
            return {
                try await verifyColdICloudCopyReview(in: browser, root: root)
            }
        case .cloudPaneCopy:
            return {
                try await verifyDropboxOneDrivePaneCopy(in: browser, root: root)
            }
        case .driveDropboxPaneCopy:
            return {
                try await verifyDriveDropboxPaneCopy(in: browser, root: root)
            }
        case .driveNextcloudPaneCopy:
            return {
                try await verifyDriveNextcloudPaneCopy(in: browser, root: root, exportingOffice: false)
            }
        case .driveOfficeNextcloudPaneCopy:
            return {
                try await verifyDriveNextcloudPaneCopy(in: browser, root: root, exportingOffice: true)
            }
        case .driveOfficeDropboxPaneCopy:
            return {
                try await verifyDriveDropboxPaneCopy(in: browser, root: root, exportingOffice: true)
            }
        case .kDriveAPIBrowser:
            return {
                try await KDriveAPIVerification.run(in: browser, root: root)
            }
        case .pCloudAPIBrowser:
            return {
                try await PCloudAPIVerification.run(in: browser, root: root)
            }
        case .pCloudGroupUpload:
            return {
                try await PCloudAPIVerification.runGroupUpload(in: browser, root: root)
            }
        case .pCloudColdActivity:
            return {
                try await PCloudAPIVerification.runColdActivity(in: browser, root: root)
            }
        case .pCloudNextcloudPaneCopy:
            return {
                try await verifyPCloudNextcloudPaneCopy(in: browser, root: root)
            }
        case .koofrAPIBrowser:
            return {
                try await KoofrAPIVerification.run(in: browser, root: root)
            }
        case .koofrOriginalSave, .koofrFolderOriginalSave:
            return {
                try await KoofrAPIVerification.runOriginalSave(in: browser, root: root, insideFolder: focused == .koofrFolderOriginalSave)
            }
        case .koofrFileRename, .koofrFolderFileRename:
            return {
                try await KoofrAPIVerification.runFileRename(in: browser, root: root, insideFolder: focused == .koofrFolderFileRename)
            }
        case .koofrPaneCopy:
            return {
                try await KoofrAPIVerification.runPaneCopy(in: browser, root: root)
            }
        case .koofrPaneMove:
            return {
                try await KoofrAPIVerification.runPaneMove(in: browser, root: root)
            }
        case .koofrColdActivity:
            return {
                try await KoofrAPIVerification.runColdActivity(in: browser, root: root)
            }
        case .nextcloudPaneCopy:
            return {
                try await verifyOneDriveNextcloudPaneCopy(in: browser, root: root)
            }
        case .oneDriveNextcloudFolderCopy:
            return {
                try await verifyOneDriveNextcloudFolderCopy(in: browser, root: root)
            }
        case .nextcloudSiblingCopy:
            return {
                try await verifyNextcloudSiblingPaneCopy(in: browser, root: root)
            }
        case .nextcloudFolderPaneCopy:
            return {
                try await verifyNextcloudFolderPaneCopy(in: browser, root: root)
            }
        case .nextcloudOneDriveFolderCopy:
            return {
                try await verifyNextcloudOneDriveFolderCopy(in: browser, root: root)
            }
        case .nextcloudDropboxFolderCopy:
            return {
                try await verifyDropboxNextcloudFolderCopy(in: browser, root: root)
            }
        case .nextcloudToDropboxFolderCopy:
            return {
                try await verifyNextcloudDropboxFolderCopy(in: browser, root: root)
            }
        case .nextcloudPaneMove, .ownCloudPaneMove:
            return {
                try await verifyClassicDAVPaneMove(in: browser, root: root,
                    provider: focused == .ownCloudPaneMove ? .ownCloudServer : .nextcloud)
            }
        case .nextcloudLargeSiblingCopy:
            return {
                try await verifyNextcloudSiblingPaneCopy(in: browser, root: root, streaming: true)
            }
        case .nextcloudS3Copy:
            return {
                try await verifyNextcloudAmazonS3PaneCopy(in: browser, root: root)
            }
        case .s3NextcloudCopy:
            return {
                try await verifyAmazonS3NextcloudPaneCopy(in: browser, root: root)
            }
        case .s3LargeNextcloudCopy:
            return {
                try await verifyAmazonS3NextcloudPaneCopy(in: browser, root: root, streaming: true)
            }
        case .nextcloudDropboxCopy:
            return {
                try await verifyNextcloudDropboxPaneCopy(in: browser, root: root)
            }
        case .cloudLocalPaneUpload:
            return {
                try await verifyLocalToNextcloudPaneCopy(in: browser, root: root)
            }
        case .nextcloudVersionCopy:
            return {
                try await verifyWebDAVVersionCopy(in: browser, root: root, classic: false)
            }
        case .ownCloudVersionCopy:
            return {
                try await verifyWebDAVVersionCopy(in: browser, root: root, classic: true)
            }
        case .nextcloudVersionLabel:
            return {
                try await verifyNextcloudVersionLabel(in: browser, root: root)
            }
        case .nextcloudVersionDraft:
            return {
                try await verifyWebDAVVersionDraft(in: browser, root: root, classic: false)
            }
        case .ownCloudVersionDraft:
            return {
                try await verifyWebDAVVersionDraft(in: browser, root: root, classic: true)
            }
        case .nextcloudFolderUpload:
            return {
                try await verifyNextcloudFolderUpload(in: browser, root: root)
            }
        case .nextcloudLargeDownload:
            return {
                try await verifyNextcloudLargeDownload(in: browser, root: root)
            }
        case .nextcloudLargeSelection:
            return {
                try await verifyNextcloudLargeDownload(in: browser, root: root, grouped: true)
            }
        case .nextcloudChunkedUpload:
            return {
                try await verifyWebDAVChunkedUpload(in: browser, root: root)
            }
        case .nextcloudLargeVersion:
            return {
                try await verifyNextcloudLargeVersion(in: browser, root: root)
            }
        case .nextcloudEditTags:
            return {
                try await verifyNextcloudEditTags(in: browser)
            }
        case .nextcloudFolderTab:
            return {
                try await verifyNextcloudFolderTab(in: browser)
            }
        case .nextcloudTrashCopy, .nextcloudTrashLargeCopy:
            return {
                try await verifyNextcloudTrashCopy(in: browser, root: root, large: focused == .nextcloudTrashLargeCopy)
            }
        case .nextcloudTrashFolderCopy:
            return {
                try await verifyNextcloudTrashFolderCopy(in: browser, root: root)
            }
        case .nextcloudTrashPaneCopy:
            return {
                try await verifyNextcloudSiblingPaneCopy(in: browser, root: root, fromTrash: true)
            }
        case .recoveryLocationCheck:
            return {
                try await verifyRecoveryLocationCheck(in: browser, root: root)
            }
        case .recoveryFolderLink:
            return {
                try await verifyRecoveryFolderLink(in: browser, root: root)
            }
        case .trashSidebarDrop:
            return {
                try await verifyTrashSidebarDrop(in: browser, root: root)
            }
        case .trashRestoreCheckReopen:
            return {
                try await OwnedTrashWindowVerification.verifyRestoreCheckAfterReopen(in: browser, fixture: root)
            }
        }
    }

    private static func verifyICloudPaneDrop(in browser: BrowserViewController, root: URL) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        let container = root.appendingPathComponent("source/Cloud Root", isDirectory: true)
        let origin = container.appendingPathComponent("Origin", isDirectory: true)
        let destination = container.appendingPathComponent("Destination", isDirectory: true)
        for directory in [container, origin, destination] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let file = origin.appendingPathComponent("Budget.txt"), data = Data("Generated pane drag\n".utf8)
        try data.write(to: file, options: .withoutOverwriting)
        let history = root.appendingPathComponent("icloud-pane-drop-history", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history)
        let admitting: ICloudTextCopyFolder.NativeAdmission = { [container.path, origin.path, destination.path].contains($0.path) }
        let chosen = try await engine.observeICloudTextCopyFolder(container, admitting: admitting)
        let children = try await LocalFileSystem().boundedEntries(in: container, within: container).entries
        guard let originRow = children.first(where: { $0.url == origin }),
              let destinationRow = children.first(where: { $0.url == destination }),
              let left = try await engine.observeNeighboringICloudTextCopyFolder(origin, from: chosen, matching: originRow, admitting: admitting),
              let right = try await engine.observeNeighboringICloudTextCopyFolder(destination, from: chosen, matching: destinationRow, admitting: admitting) else {
            throw Failure.invalid
        }
        browser.recoverableFileOperations = engine
        browser.dragDrop.permitsVerification = true
        browser.navigate(to: .directory(origin), fromCloudChooser: true,
            iCloudTextFolder: .init(folder: left, access: .init(leases: [])))
        workspace.activate(browser, focus: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(destination)), "Split the generated iCloud workspace")
        let peer = workspace.activeBrowser
        peer.permitsBackgroundVerification = true
        peer.recoverableFileOperations = engine
        peer.dragDrop.permitsVerification = true
        peer.navigate(to: .directory(destination), fromCloudChooser: true,
            iCloudTextFolder: .init(folder: right, access: .init(leases: [])))
        try await wait("Both chosen iCloud folders listed") { !browser.isLoading && !peer.isLoading && browser.rowsByURL[file] != nil }
        workspace.activate(browser, focus: false)
        browser.setFileSelection([file]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
        let duplicate = #selector(BrowserViewController.duplicateSelection(_:))
        let cloudMenu = BrowserMenus.menu(.file, target: browser)
        guard let duplicateItem = BrowserMenus.commandItem(duplicate, in: cloudMenu) else { throw Failure.missingButton }
        try require(duplicateItem.title == "Duplicate…" && browser.validateMenuItem(duplicateItem)
            && browser.iCloudDuplicateSelection?.row.url == file,
            "Offer reviewed Duplicate only from the selected resident file in its chosen folder")
        browser.dragDrop.selectionDidChange(); peer.dragDrop.selectionDidChange()
        try await wait("Prepare the exact source file and destination") {
            browser.dragDrop.verificationState.readySource && peer.dragDrop.hasPreparedDestinationForVerification(destination)
        }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); browser.dragDrop.endSourceForVerification() }
        try require(board.writeObjects([file as NSURL]) && browser.dragDrop.registerSourceForVerification(sequence: 1_374),
            "Prepare an authenticated in-process drag")
        func validate(_ source: NSView?, sequence: Int = 1_374, allowed: NSDragOperation = [.copy, .move]) -> NSDragOperation {
            peer.dragDrop.validateDrop(FixtureDraggingInfo(board: board, source: source, sequence: sequence, allowed: allowed),
                row: -1, operation: .on)
        }
        try require(validate(browser.table) == .move && validate(browser.table, allowed: .copy).isEmpty
            && validate(browser.table, sequence: 1_375).isEmpty && validate(nil).isEmpty,
            "Only the in-process file and same-root target may offer Move")
        let distinctVisit = try await engine.observeICloudTextCopyFolder(destination, admitting: admitting)
        peer.navigate(to: .directory(destination), fromCloudChooser: true,
            iCloudTextFolder: .init(folder: distinctVisit, access: .init(leases: [])))
        try await wait("The distinct chosen root has a new visit") {
            !peer.isLoading && peer.chosenICloudTextFolder?.folder.supportsPaneMove(to: left) == false
        }
        try require(validate(browser.table).isEmpty, "An independent cloud root admitted the Move")
        try require(OperationAccessFixtureIO.readRegular(file, maximum: 64) == data
            && !FileManager.default.fileExists(atPath: destination.appendingPathComponent(file.lastPathComponent).path),
            "Hovering a provider drop touched a file")

        let outside = root.appendingPathComponent("New Local Copy.txt")
        try data.write(to: outside, options: .withoutOverwriting)
        browser.navigate(to: .directory(container), fromCloudChooser: true,
            iCloudTextFolder: .init(folder: chosen, access: .init(leases: [])))
        workspace.activate(browser, focus: false)
        try await wait("List the exact generated iCloud children") {
            !browser.isLoading && !browser.dragDrop.verificationState.preparing && browser.rowsByURL[destination] != nil
        }
        guard let row = browser.rowsByURL[destination], let otherRow = browser.rowsByURL[origin] else { throw Failure.invalid }
        browser.focusBrowserContent()
        board.clearContents()
        try require(board.writeObjects([outside as NSURL]), "Offer one ordinary local file to the iCloud child")
        let localDrop = FixtureDraggingInfo(board: board, source: nil, sequence: 1_376, allowed: .copy)
        try require(!browser.dragDrop.acceptDrop(localDrop, row: row, operation: .on)
            && browser.dragDrop.validateDrop(localDrop, row: row, operation: .on) == .copy
            && !browser.dragDrop.acceptDrop(localDrop, row: -1, operation: .on),
            "A child-folder proposal was missing or fell back to the whole iCloud folder")
        try require(browser.dragDrop.validateDrop(localDrop, row: row, operation: .on) == .copy
            && !browser.dragDrop.acceptDrop(localDrop, row: otherRow, operation: .on),
            "The drop retargeted to a different iCloud child at admission")
        let rootDrop = browser.dragDrop.validateDrop(localDrop, row: -1, operation: .on)
        try require(rootDrop == .copy && !browser.dragDrop.acceptDrop(localDrop, row: row, operation: .on),
            "The whole-folder offer was expanded to an unreviewed child")
        try require(!FileManager.default.fileExists(atPath: destination.appendingPathComponent(outside.lastPathComponent).path),
            "A refused iCloud drop created a file")
    }

    private static func verifyTrashSidebarDrop(in browser: BrowserViewController, root: URL) async throws {
        #if DEBUG
        try await OwnedTrashWindowVerification.verifyIndicatorChangeDelivery()
        try await OwnedTrashWindowVerification.verifyOpenHomeWatch(fixture: root)
        try await OwnedTrashWindowVerification.verifyHomeAccessReview()
        try OwnedTrashWindowVerification.verifyRecordedGroupFilter(fixture: root)
        #endif
        let parent = root.appendingPathComponent("source", isDirectory: true)
        let item = parent.appendingPathComponent("Trash drop.txt")
        let retained = parent.appendingPathComponent("Held original.txt")
        let body = Data("Generated trash drop\n".utf8)
        try await Task.detached { try body.write(to: item, options: .withoutOverwriting) }.value
        browser.dragDrop.permitsVerification = true
        browser.navigate(to: .directory(parent))
        try await wait("Generated file and sidebar Trash are listed") {
            !browser.isLoading && browser.rowsByURL[item] != nil
        }
        guard let row = browser.rowsByURL[item], let window = browser.viewIfLoaded?.window,
              let trash = browser.sidebarLayout.root(for: .places)?.children?.first(where: { $0.action == .openTrash })
        else { throw Failure.invalid }
        browser.view.layoutSubtreeIfNeeded()
        let trashRow = browser.outline.row(forItem: trash)
        guard trashRow >= 0 else { throw Failure.invalid }
        browser.outline.scrollRowToVisible(trashRow)
        browser.table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        browser.focusBrowserContent()
        browser.dragDrop.selectionDidChange()
        try await wait("Exact generated drag source is prepared") { browser.dragDrop.verificationState.readySource }
        let board = NSPasteboard.withUniqueName()
        defer {
            board.releaseGlobally(); browser.dragDrop.endSourceForVerification()
            browser.dragDrop.permitsVerification = false; browser.operationTrashPrompt = nil
        }
        let external = FixtureDraggingInfo(board: board, source: nil, sequence: 3400)
        external.destinationWindow = window
        let index = NSOutlineViewDropOnItemIndex
        try require(browser.outlineView(browser.outline, validateDrop: external, proposedItem: trash, proposedChildIndex: index).isEmpty
            && !browser.outlineView(browser.outline, acceptDrop: external, item: trash, childIndex: index)
            && external.pasteboardReadCount == 0, "Trash accepted an outside drag or read its pasteboard")

        var prompts = 0
        browser.operationTrashPrompt = { _ in prompts += 1; return false }
        let internalDrag = FixtureDraggingInfo(board: board, source: browser.activeFileView, sequence: 3401, allowed: .move)
        internalDrag.destinationWindow = window
        try require(browser.dragDrop.registerSourceForVerification(sequence: 3401), "Generated Trash drag couldn’t register")
        try require(browser.outlineView(browser.outline, validateDrop: internalDrag, proposedItem: trash, proposedChildIndex: index) == .move
            && browser.outlineView(browser.outline, acceptDrop: internalDrag, item: trash, childIndex: index)
            && !browser.outlineView(browser.outline, acceptDrop: internalDrag, item: trash, childIndex: index),
            "Trash did not take the prepared drag exactly once")
        try await wait("Cancelled Trash Drop drains") { prompts == 1 && browser.operationPreparationTask == nil }
        try require(browser.operationTask == nil && internalDrag.pasteboardReadCount == 0,
            "Cancel started Trash or read a local pasteboard")

        let changed = FixtureDraggingInfo(board: board, source: browser.activeFileView, sequence: 3402, allowed: .move)
        changed.destinationWindow = window
        try require(browser.dragDrop.registerSourceForVerification(sequence: 3402), "Generated late-change drag couldn’t register")
        try await Task.detached {
            try FileManager.default.moveItem(at: item, to: retained)
            try body.write(to: item, options: .withoutOverwriting)
        }.value
        try require(browser.outlineView(browser.outline, acceptDrop: changed, item: trash, childIndex: index),
            "The current drag didn’t reach the fresh identity check")
        try await wait("A different occupant drains without a prompt") { browser.operationPreparationTask == nil }
        try require(prompts == 1 && browser.operationTask == nil && browser.status.stringValue.contains("The dragged items changed"),
            "The replacement inherited the earlier Trash gesture")
        let bothPreserved = await Task.detached {
            OperationAccessFixtureIO.matchesRegular(item, bytes: body)
                && OperationAccessFixtureIO.matchesRegular(retained, bytes: body)
        }.value
        try require(bothPreserved, "The generated trash refusal changed a file")
    }

    private static func verifyRecoveryFolderLink(in browser: BrowserViewController, root: URL) async throws {
        let source = root.appendingPathComponent("source/Generated.txt")
        let destination = root.appendingPathComponent("source/Destination", isDirectory: true)
        let state = root.appendingPathComponent("state", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: state.appendingPathComponent("history"),
            protecting: [state], prefersPrivateTransferStorage: false)
        let transfer = try await engine.prepareTransfer(sources: [source], destinationDirectory: destination, move: false)
        let result = await engine.perform(transfer)
        guard result.result.disposition == .succeeded, let id = result.recordID else { throw Failure.invalid }
        let retained = try await engine.retentionRecord(recordID: id)
        try require(retained.holdsOnlyEmptyStaging && retained.canCleanup, "A verified empty area was presented as a retained copy")
        guard let folder = retained.areas.first?.url else { throw Failure.invalid }
        let lookalike = destination.appendingPathComponent(".mac-explorer-recovery-" + UUID().uuidString, isDirectory: true)
        try await Task.detached { try FileManager.default.copyItem(at: folder, to: lookalike) }.value
        let previous = browser.recoverableFileOperations, hidden = browser.settings.showsHiddenFiles
        browser.recoverableFileOperations = engine
        browser.settings.showsHiddenFiles = true
        defer {
            browser.settings.showsHiddenFiles = hidden
            browser.recoveryWindow?.close()
            browser.recoverableFileOperations = previous
        }
        browser.navigate(to: .directory(destination))
        try await wait("List the actual recovery folder and its lookalike") {
            !browser.isLoading && browser.rowsByURL.keys.contains(where: { $0.path == folder.path })
                && browser.rowsByURL.keys.contains(where: { $0.path == lookalike.path })
        }
        let action = #selector(BrowserViewController.reviewSelectedRecoveryFolder(_:))
        func review(_ target: URL) throws {
            guard let listed = browser.rowsByURL.keys.first(where: { $0.path == target.path }) else { throw Failure.invalid }
            browser.focusBrowserContent()
            browser.renderFilePresentation(selection: [listed])
            let menu = BrowserMenus.fileContextMenu(target: browser)
            guard let item = BrowserMenus.commandItem(action, in: menu),
                  browser.validateMenuItem(item), NSApp.sendAction(action, to: browser, from: item) else { throw Failure.missingButton }
        }
        try review(lookalike)
        try await wait("Refuse a copied folder with the same marker") {
            browser.operationPreparationTask == nil && browser.status.stringValue.contains("doesn’t match an operation")
        }
        try require(browser.recoveryWindow?.selectedRecordID == nil, "A copied marker opened a different operation")
        try review(folder)
        try await wait("Open exactly the operation that retained this folder") {
            browser.recoveryWindow?.selectedRecordID == id && browser.operationPreparationTask == nil
        }
        guard let review = browser.recoveryWindow, let content = review.window?.contentView else { throw Failure.invalid }
        review.showStorageDetailsForVerification(true)
        try await wait("Explain that the verified folder contains only empty staging") {
            UIVerification.viewTree(from: content).compactMap { $0 as? NSTextView }.contains {
                $0.string.contains("This operation retains only empty staging folders. These folders support Undo.")
            }
        }
        let current = try await engine.inspectExistingHistory()
        try require(current.records.map(\.id) == [id] && current.unfinishedCount == 0,
            "Reviewing a retention folder changed history")
    }

    private static func verifyRecoveryLocationCheck(in browser: BrowserViewController, root: URL) async throws {
        let state = root.appendingPathComponent("location-check-state", isDirectory: true)
        let source = root.appendingPathComponent("source/Recorded.txt")
        let parent = root.appendingPathComponent("location-check-destination", isDirectory: true)
        let target = parent.appendingPathComponent(source.lastPathComponent)
        let journal = state.appendingPathComponent("operation-recovery", isDirectory: true)
        let payload = Data("Exact generated copy\n".utf8)
        try await Task.detached {
            for folder in [state, parent] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700])
            }
            try payload.write(to: source, options: .withoutOverwriting)
        }.value
        let hooks = RecoveryHooks(beforeSync: { location in
            if location == target { throw FileOperationFailure.ioFailure }
        })
        let forward = RecoverableFileOperations(journalDirectory: journal, hooks: hooks,
            protecting: [state], prefersPrivateTransferStorage: true)
        let earlier = parent.appendingPathComponent("Earlier Completed Folder", isDirectory: true)
        let earlierResult = await forward.perform(.createFolder(parent: parent, name: earlier.lastPathComponent))
        let earlierID = earlierResult.recordID
        try require(earlierResult.result.disposition == .succeeded && earlierID != nil, "Seed an earlier Undo-capable operation")
        let result = await forward.perform(.copy(sources: [source], destinationDirectory: parent))
        guard let id = result.recordID, !result.transferIsSettled else { throw Failure.invalid }
        let cold = RecoverableFileOperations(journalDirectory: journal, protecting: [state],
            receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let previous = browser.recoverableFileOperations
        browser.recoverableFileOperations = cold
        defer { browser.recoveryWindow?.close(); browser.recoverableFileOperations = previous }
        browser.inspectOperationRecovery()
        try await wait("Latest pending and earlier verified history") {
            browser.recoveryRecords.first?.id == id
                && browser.recoveryRecords.contains { $0.id == earlierID && $0.canUndo }
        }
        browser.focusBrowserContent()
        let undoAction = #selector(BrowserViewController.undoFileOperation(_:))
        guard let command = BrowserMenus.commandItem(undoAction, in: BrowserMenus.menu(.file, target: browser)) else {
            throw Failure.missingButton
        }
        try require(browser.validateMenuItem(command) && command.title == "Review Latest File Operation…"
            && NSApp.sendAction(undoAction, to: browser, from: command), "Undo did not address the latest unverified result")
        try await wait("Location check button for the selected interrupted copy") {
            browser.recoveryWindow?.selectedRecordID == id && browser.recoveryWindow?.selectedLocationCheck != nil
        }
        guard let content = browser.recoveryWindow?.window?.contentView,
              let button = UIVerification.viewTree(from: content).compactMap({ $0 as? NSButton })
                  .first(where: { $0.accessibilityIdentifier() == "operation-recovery-check-locations" }),
              button.isEnabled, !button.isHidden else { throw Failure.missingButton }
        button.performClick(nil)
        try await wait("Recorded copy identity and retained path shown inline") {
            UIVerification.viewTree(from: content).compactMap { ($0 as? NSTextField)?.stringValue }.contains {
                $0.contains("Previous location (recovery storage) · Empty") && $0.contains("New location · Recorded item found")
            }
        }
        let after = try await cold.inspectExistingHistory()
        try require(after.unfinishedCount == 1 && after.records.first?.id == id && after.records.first?.state == "needsReview",
            "A read-only check changed the operation result")
        let preserved = await Task.detached {
            OperationAccessFixtureIO.matchesRegular(source, bytes: payload)
                && OperationAccessFixtureIO.matchesRegular(target, bytes: payload)
        }.value
        try require(preserved && browser.operationTask == nil && FileManager().fileExists(atPath: earlier.path),
            "Undo review changed generated data or undid the earlier operation")

        guard let recovery = browser.recoveryWindow,
              let reveal = UIVerification.viewTree(from: content).compactMap({ $0 as? NSButton })
                  .first(where: { $0.accessibilityIdentifier() == "operation-recovery-reveal-locations" }),
              reveal.title == "Reveal Item in Finder", !reveal.isHidden else { throw Failure.missingButton }
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: state.appendingPathComponent("missing-history"))
        recovery.showStorageDetailsForVerification(true)
        guard let storageButton = UIVerification.viewTree(from: content).compactMap({ $0 as? NSButton })
            .first(where: { $0.accessibilityIdentifier() == "operation-recovery-check-storage" }),
              let storageMessage = UIVerification.viewTree(from: content).compactMap({ $0 as? NSTextField })
            .first(where: { $0.accessibilityIdentifier() == "operation-recovery-storage-status" }) else { throw Failure.missingButton }
        try await wait("Report unavailable recovery storage for the selected operation") {
            recovery.selectedStorageRecordID == id && storageButton.title == "Check Storage Again" && !storageButton.isHidden
                && storageMessage.stringValue.hasPrefix("Recovery storage couldn’t be checked.")
        }
        browser.recoverableFileOperations = cold
        storageButton.performClick(nil)
        try await wait("Check recovery storage again in the original history") {
            recovery.selectedStorageRecordID == id && storageButton.isHidden
                && browser.retentionRecords.contains { $0.id == id } && browser.retentionInspectionTask == nil
        }
        try require(browser.operationTask == nil, "The storage recheck started a recovery mutation")
        recovery.showStorageDetailsForVerification(false)
        var revealed: [[URL]] = []
        recovery.revealFoundItemsForVerification = { revealed.append($0) }
        defer { recovery.revealFoundItemsForVerification = nil }
        reveal.performClick(nil)
        try await wait("Recheck the same public item before Finder handoff") { revealed == [[target]] }
        let displaced = parent.appendingPathComponent("Displaced Checked Item.txt")
        let replacement = parent.appendingPathComponent("Generated Replacement.txt")
        try await Task.detached {
            try FileManager().moveItem(at: target, to: displaced)
            try payload.write(to: target, options: .withoutOverwriting)
        }.value
        reveal.performClick(nil)
        try await wait("A replacement retires the checked Finder handoff") {
            reveal.isHidden && UIVerification.viewTree(from: content).compactMap { ($0 as? NSTextField)?.stringValue }
                .contains { $0.contains("New location · Occupied by a different item") }
        }
        try require(revealed == [[target]] && browser.operationTask == nil, "Reveal handed off an unrelated item or started a mutation")
        try await Task.detached {
            try FileManager().moveItem(at: target, to: replacement)
            try FileManager().moveItem(at: displaced, to: target)
        }.value

        let stoppedSource = source.deletingLastPathComponent().appendingPathComponent("Stopped Copy.txt")
        let stoppedOutput = parent.appendingPathComponent(stoppedSource.lastPathComponent)
        try await Task.detached { try payload.write(to: stoppedSource, options: .withoutOverwriting) }.value
        let stopping = RecoverableFileOperations(journalDirectory: journal,
            hooks: RecoveryHooks(beforeExclusiveRename: { _, _ in throw CancellationError() }),
            protecting: [state], prefersPrivateTransferStorage: true)
        let stopped = await stopping.perform(.copy(sources: [stoppedSource], destinationDirectory: parent))
        guard let stoppedID = stopped.recordID, stopped.transferIsSettled,
              stopped.continuation?.remainingSources == [stoppedSource] else { throw Failure.invalid }
        let stoppedHistory = try await cold.inspectExistingHistory()
        try require(stoppedHistory.unfinishedCount == 1 && stoppedHistory.records.contains {
            $0.id == stoppedID && $0.transferStoppedBeforePublication && !$0.canUndo && !$0.canRecover
        }, "Stopping before publication added a Recovery notification or offered Undo")
        browser.openOperationRecovery(recordID: stoppedID, presentingWindow: false)
        try await wait("A verified stopped Copy opens as History") {
            browser.recoveryWindow?.selectedRecordID == stoppedID && browser.recoveryWindow?.selectedLocationCheck == nil
                && UIVerification.viewTree(from: content).compactMap { ($0 as? NSTextField)?.stringValue }.contains {
                    $0.contains("The destination received no output from this transfer.")
                }
        }
        let stoppedPreserved = await Task.detached {
            OperationAccessFixtureIO.matchesRegular(stoppedSource, bytes: payload)
                && !FileManager.default.fileExists(atPath: stoppedOutput.path)
        }.value
        try require(stoppedPreserved, "Verified Stop unexpectedly changed the generated source or destination")

        let occupied = source.deletingLastPathComponent().appendingPathComponent("Occupied Rename.txt")
        let canary = Data("An unrelated generated item\n".utf8)
        let rename = RecoverableFileOperations(journalDirectory: journal,
            hooks: RecoveryHooks(beforeRename: { try! canary.write(to: occupied, options: .withoutOverwriting) }),
            protecting: [state])
        let refusal = await rename.perform(.rename(source: source, name: occupied.lastPathComponent))
        guard let refusalID = refusal.recordID, refusal.transferIsSettled,
              refusal.result.items.first?.status == .failed(.conflict) else { throw Failure.invalid }
        let conflictPresenter = browser.operationResultPresenter
        browser.operationResultPresenter = nil
        browser.presentOperationResult(refusal.result, transferIsSettled: refusal.transferIsSettled)
        browser.operationResultPresenter = conflictPresenter
        try require(browser.viewIfLoaded?.window?.attachedSheet == nil
            && browser.status.stringValue.contains("Name already in use") && browser.canInspectLastOperationResult,
            "The checked name conflict interrupted browsing or lost Results")
        let history = try await cold.inspectExistingHistory()
        try require(history.unfinishedCount == 1 && history.records.contains {
            $0.id == refusalID && $0.renameRefusedBeforePublication && !$0.canUndo && !$0.canRecover
        }, "An exclusive name refusal added an unnecessary Recovery action")
        browser.openOperationRecovery(recordID: refusalID, presentingWindow: false)
        try await wait("The refused Rename opens in History with its next action") {
            browser.recoveryWindow?.selectedRecordID == refusalID
                && browser.recoveryWindow?.selectedLocationCheck == nil
                && UIVerification.viewTree(from: content).compactMap { ($0 as? NSTextField)?.stringValue }.contains {
                    $0.contains("Both items stayed in place. Choose a different name")
                }
        }
        let originalAndOccupant = await Task.detached {
            OperationAccessFixtureIO.matchesRegular(source, bytes: payload)
                && OperationAccessFixtureIO.matchesRegular(occupied, bytes: canary)
        }.value
        try require(originalAndOccupant, "The late Rename refusal affected a generated file")

        let newName = "Renamed before sync.txt"
        let renameSource = source.deletingLastPathComponent().appendingPathComponent("Rename Source.txt")
        let renamed = renameSource.deletingLastPathComponent().appendingPathComponent(newName)
        try await Task.detached { try payload.write(to: renameSource, options: .withoutOverwriting) }.value
        await browser.recoveryInspectionTask?.value
        await browser.retentionInspectionTask?.value
        let interrupted = RecoverableFileOperations(journalDirectory: journal,
            hooks: RecoveryHooks(beforeSync: { _ in throw FileOperationFailure.ioFailure }), protecting: [state])
        let outcome = await interrupted.perform(.rename(source: renameSource, name: newName))
        try require(outcome.recordID != nil && outcome.result.disposition == .failed,
            "The generated interrupted rename did not reach its journal (\(String(describing: outcome.result.items.first?.status)))")
        guard let renameID = outcome.recordID, outcome.result.disposition == .failed else { throw Failure.invalid }
        browser.openOperationRecovery(recordID: renameID, presentingWindow: false)
        try await wait("Select the interrupted Rename for a location check") {
            browser.recoveryWindow?.selectedRecordID == renameID && button.isEnabled && !button.isHidden
        }
        button.performClick(nil)
        try await wait("The interrupted Rename shows the actual names") {
            UIVerification.viewTree(from: content).compactMap { ($0 as? NSTextField)?.stringValue }.contains {
                $0.contains("Previous location · Empty") && $0.contains("New location · Recorded item found")
            }
            && UIVerification.viewTree(from: content).compactMap { ($0 as? NSTextView)?.string }.contains {
                $0.contains(renamed.path) && !$0.contains("Backup verification has not finished")
            }
        }
        let latestHistory = try await cold.inspectExistingHistory()
        let renamedBytesPreserved = await Task.detached { OperationAccessFixtureIO.matchesRegular(renamed, bytes: payload) }.value
        try require(latestHistory.unfinishedCount == 2 && renamedBytesPreserved
            && latestHistory.records.contains { $0.id == renameID && $0.state == "needsReview" && $0.canRecover },
            "Checking a Rename changed its generated file or review state")
        guard let keep = UIVerification.viewTree(from: content).compactMap({ $0 as? NSButton }).first(where: {
            $0.accessibilityIdentifier() == "operation-recovery-verify-output" && $0.title == "Keep New Name"
        }), !keep.isHidden, keep.isEnabled else { throw Failure.missingButton }
        keep.performClick(nil)
        try await wait("Keep the existing new name and expose Undo") {
            browser.recoveryRecords.contains { $0.id == renameID && $0.state == "committed" && $0.canUndo }
        }
        let kept = try await cold.inspectExistingHistory()
        let exactName = await Task.detached {
            OperationAccessFixtureIO.matchesRegular(renamed, bytes: payload) && !FileManager.default.fileExists(atPath: renameSource.path)
        }.value
        try require(kept.unfinishedCount == 1 && exactName, "Keeping the verified new name changed the live entry")

        await browser.recoveryInspectionTask?.value
        let originalName = "Original after interruption.txt"
        let original = source.deletingLastPathComponent().appendingPathComponent(originalName)
        let unsubmittedName = "Unsubmitted Rename.txt"
        let unsubmitted = original.deletingLastPathComponent().appendingPathComponent(unsubmittedName)
        try await Task.detached { try payload.write(to: original, options: .withoutOverwriting) }.value
        let earlyInterrupt = RecoverableFileOperations(journalDirectory: journal,
            hooks: RecoveryHooks(beforeExclusiveRename: { _, _ in throw FileOperationFailure.ioFailure }), protecting: [state])
        let early = await earlyInterrupt.perform(.rename(source: original, name: unsubmittedName))
        guard let earlyID = early.recordID, early.result.disposition == .failed else { throw Failure.invalid }
        browser.openOperationRecovery(recordID: earlyID, presentingWindow: false)
        try await wait("Select the interrupted Rename at its original spelling") {
            browser.recoveryWindow?.selectedRecordID == earlyID && button.isEnabled && !button.isHidden
        }
        button.performClick(nil)
        try await wait("The exact original name is offered before any changes") { keep.title == "Keep Original Name" && !keep.isHidden && keep.isEnabled }
        keep.performClick(nil)
        try await wait("The original name becomes ordinary History") {
            browser.recoveryRecords.contains {
                $0.id == earlyID && $0.renameOriginalNameVerified && !$0.canUndo && !$0.canRecover
            }
        }
        let originalPreserved = await Task.detached {
            OperationAccessFixtureIO.matchesRegular(original, bytes: payload) && !FileManager.default.fileExists(atPath: unsubmitted.path)
        }.value
        let originalHistory = try await cold.inspectExistingHistory()
        try require(originalPreserved && originalHistory.unfinishedCount == 1,
            "Verifying the original spelling changed the generated file or left unnecessary attention")

        await browser.recoveryInspectionTask?.value
        let download = parent.appendingPathComponent("Generated Download.txt")
        let downloadEngine = RecoverableFileOperations(journalDirectory: journal,
            hooks: RecoveryHooks(beforeSync: { location in
                if location == download { throw FileOperationFailure.ioFailure }
            }), protecting: [state], prefersPrivateTransferStorage: true,
            receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let destination = try await downloadEngine.observeLocalPublicationDirectory(parent, chosenCloudRoots: [])
        let plan = try await downloadEngine.prepareLocalDownload(destination, name: download.lastPathComponent) { _ in
            CloudDownloadProducer(body: payload, access: true)
        }
        let delivered = await downloadEngine.performReceivedFile(plan)
        guard let downloadID = delivered.recordID, delivered.result.disposition == .failed else { throw Failure.invalid }
        browser.openOperationRecovery(recordID: downloadID, presentingWindow: false)
        try await wait("Select the interrupted Download for a read-only location check") {
            browser.recoveryWindow?.selectedRecordID == downloadID && button.isEnabled && !button.isHidden
        }
        button.performClick(nil)
        try await wait("The Download explains the read-only action and shows the checked destination") {
            UIVerification.viewTree(from: content).compactMap { ($0 as? NSTextField)?.stringValue }.contains {
                $0.contains("Check Locations shows whether the recorded item is still in staging")
                    && $0.contains("Previous location (recovery storage) · Empty")
                    && $0.contains("New location · Recorded item found")
            }
        }
        let finalHistory = try await cold.inspectExistingHistory()
        let downloadPreserved = await Task.detached { OperationAccessFixtureIO.matchesRegular(download, bytes: payload) }.value
        try require(finalHistory.unfinishedCount == 2 && downloadPreserved && finalHistory.records.contains {
            $0.id == downloadID && $0.state == "needsReview" && !$0.canRecover && !$0.canUndo
        }, "Checking a Download changed its generated file or overstated its outcome")
        guard let verify = UIVerification.viewTree(from: content).compactMap({ $0 as? NSButton }).first(where: {
            $0.accessibilityIdentifier() == "operation-recovery-verify-output"
        }), !verify.isHidden, verify.isEnabled else { throw Failure.missingButton }
        verify.performClick(nil)
        try await wait("Verify the existing output and refresh Undo") {
            browser.recoveryRecords.contains { $0.id == downloadID && $0.state == "committed" && $0.canUndo }
        }
        let verified = try await cold.inspectExistingHistory()
        let stillThere = await Task.detached { OperationAccessFixtureIO.matchesRegular(download, bytes: payload) }.value
        try require(verified.unfinishedCount == 1 && stillThere && browser.operationCoordinator.preparationOwner == nil,
            "The verification changed the output or failed to settle and drain")

        await browser.recoveryInspectionTask?.value
        let createdFolder = parent.appendingPathComponent("Generated Folder", isDirectory: true)
        let folderEngine = RecoverableFileOperations(journalDirectory: journal,
            hooks: RecoveryHooks(beforeSync: { location in
                if location.path == createdFolder.path { throw FileOperationFailure.ioFailure }
            }), protecting: [state], prefersPrivateTransferStorage: true)
        let created = await folderEngine.perform(.createFolder(parent: parent, name: createdFolder.lastPathComponent))
        guard let folderID = created.recordID, created.result.disposition == .failed else { throw Failure.invalid }
        browser.openOperationRecovery(recordID: folderID, presentingWindow: false)
        try await wait("Select the interrupted New Folder for a location check") {
            browser.recoveryWindow?.selectedRecordID == folderID && button.isEnabled && !button.isHidden
        }
        button.performClick(nil)
        try await wait("The private folder publication offers Verify Output") {
            verify.title == "Verify Output" && verify.isEnabled && !verify.isHidden
        }
        verify.performClick(nil)
        try await wait("The verified empty folder becomes a normal Undo record") {
            browser.recoveryRecords.contains { $0.id == folderID && $0.state == "committed" && $0.canUndo }
        }
        let folderHistory = try await cold.inspectExistingHistory()
        let folderKept = await Task.detached {
            (try? FileManager.default.contentsOfDirectory(atPath: createdFolder.path)) == []
        }.value
        try require(folderHistory.unfinishedCount == 1 && folderKept,
            "Verification removed the generated folder or closed a different unresolved operation")
        await browser.recoveryInspectionTask?.value
        let undo = await cold.undo(recordID: folderID)
        let folderReversed = await Task.detached { !FileManager.default.fileExists(atPath: createdFolder.path) }.value
        try require(undo.result.disposition == .succeeded && folderReversed,
            "The verified generated folder could not be undone")

        let pendingFolder = parent.appendingPathComponent("Pending Folder", isDirectory: true)
        let stoppedEngine = RecoverableFileOperations(journalDirectory: journal,
            hooks: RecoveryHooks(beforeExclusiveRename: { _, _ in throw FileOperationFailure.ioFailure }),
            protecting: [state], prefersPrivateTransferStorage: true)
        let interruptedFolder = await stoppedEngine.perform(.createFolder(parent: parent, name: pendingFolder.lastPathComponent))
        guard let pendingID = interruptedFolder.recordID, interruptedFolder.result.disposition == .failed else { throw Failure.invalid }
        browser.openOperationRecovery(recordID: pendingID, presentingWindow: false)
        try await wait("Open the staged folder's Recovery record") {
            browser.recoveryWindow?.selectedRecordID == pendingID && button.isEnabled && !button.isHidden
        }
        button.performClick(nil)
        try await wait("Check Locations offers Finish Saving for the vacant destination") {
            verify.title == "Finish Saving" && verify.isEnabled && !verify.isHidden
        }
        let stillVacant = await Task.detached { !FileManager.default.fileExists(atPath: pendingFolder.path) }.value
        try require(stillVacant, "The location check published the staged output")
        verify.performClick(nil)
        try await wait("Finish Saving publishes the recorded empty folder") {
            browser.recoveryRecords.contains { $0.id == pendingID && $0.state == "committed" && $0.canUndo }
        }
        let finished = try await cold.inspectExistingHistory()
        let isEmpty = await Task.detached { (try? FileManager.default.contentsOfDirectory(atPath: pendingFolder.path)) == [] }.value
        try require(finished.unfinishedCount == 1 && isEmpty, "Finish Saving affected another result or the recorded folder")
        await browser.recoveryInspectionTask?.value
        let reversed = await cold.undo(recordID: pendingID)
        try require(reversed.result.disposition == .succeeded, "Undo did not settle the resumed folder publication")

        let archiveInput = source.deletingLastPathComponent().appendingPathComponent("Changing Archive Source.txt")
        let archiveOutput = parent.appendingPathComponent("Refused Archive.zip")
        try await Task.detached { try payload.write(to: archiveInput, options: .withoutOverwriting) }.value
        var archiveHooks = RecoveryHooks()
        archiveHooks.archiveProduction.stage = { stage, _ in
            if stage == .synced { try Data("Changed outside Traverse".utf8).write(to: archiveInput, options: .atomic) }
        }
        let archiveEngine = RecoverableFileOperations(journalDirectory: journal, hooks: archiveHooks,
            protecting: [state], prefersPrivateTransferStorage: true)
        let archiveSource = try await archiveEngine.observeSelection([archiveInput])
        let archivePlan = try await archiveEngine.prepareZIPCreation(sources: [archiveInput], parent: parent,
            name: archiveOutput.lastPathComponent, observing: archiveSource)
        let refusedArchive = await archiveEngine.performArchiveCreation(archivePlan)
        guard let archiveID = refusedArchive.recordID, refusedArchive.transferIsSettled,
              refusedArchive.result.items.first?.status == .failed(.sourceChanged) else { throw Failure.invalid }
        let archiveHistory = try await cold.inspectExistingHistory()
        let archiveVacant = await Task.detached { !FileManager.default.fileExists(atPath: archiveOutput.path) }.value
        try require(archiveHistory.unfinishedCount == 1 && archiveVacant,
            "The private archive refusal added Recovery or published an output")
        browser.openOperationRecovery(recordID: archiveID, presentingWindow: false)
        try await wait("Changed archive inputs are shown in History with no published output") {
            browser.recoveryWindow?.selectedRecordID == archiveID && button.isHidden && verify.isHidden
                && UIVerification.viewTree(from: content).compactMap { ($0 as? NSTextField)?.stringValue }.contains {
                    $0.contains("Review the current files and destination before starting again.")
                }
        }

        // Keep the unresolved Copy, then write more settled records than the
        // recent page can display. The generated file is the only rename input.
        var name = original
        var firstRename: UUID?, lastRename: UUID?
        for index in 0..<65 {
            let next = "History Item \(index).txt"
            let receipt = await cold.perform(.rename(source: name, name: next))
            try require(receipt.result.disposition == .succeeded, "Prepare a completed history row")
            if index == 0 { firstRename = receipt.recordID }
            lastRename = receipt.recordID
            name = name.deletingLastPathComponent().appendingPathComponent(next)
        }
        let controls = UIVerification.viewTree(from: content)
        guard let filter = controls.compactMap({ $0 as? NSSegmentedControl })
            .first(where: { $0.accessibilityIdentifier() == "operation-recovery-filter" }),
              let change = filter.action,
              let acknowledge = controls.compactMap({ $0 as? NSButton })
                .first(where: { $0.accessibilityIdentifier() == "operation-recovery-acknowledge" }),
              let search = controls.compactMap({ $0 as? NSSearchField })
                .first(where: { $0.accessibilityIdentifier() == "operation-recovery-search" }), let searchAction = search.action,
              let firstRename, let lastRename
        else { throw Failure.missingButton }
        filter.selectedSegment = 2
        NSApp.sendAction(change, to: filter.target, from: filter)
        browser.inspectOperationRecovery()
        try await wait("Refresh the recent History rows") { browser.recoveryRecords.contains { $0.id == lastRename } }
        func findOperation(_ term: String) {
            search.stringValue = term
            NSApp.sendAction(searchAction, to: search.target, from: search)
        }
        findOperation("no earlier fixture name")
        findOperation("history item 64.txt")
        try await wait("Find the matching recent operation by filename") {
            browser.recoveryWindow?.selectedRecordID == lastRename
        }
        guard let recoverySearch = browser.recoveryWindow,
              let historyTable = controls.compactMap({ $0 as? NSTableView }).first else { throw Failure.missingButton }
        findOperation("history item")
        try await wait("Show more than one matching History operation") {
            !recoverySearch.isSearchingForVerification && historyTable.numberOfRows > 3
        }
        let selectedHistoryRows = IndexSet([1, 2])
        historyTable.selectRowIndexes(selectedHistoryRows, byExtendingSelection: false)
        let displayedHistoryRows = historyTable.numberOfRows
        let currentHistory = browser.recoveryRecords
        for _ in 0..<2 {
            recoverySearch.update(records: currentHistory, refusedEntries: [])
            try require(recoverySearch.isSearchingForVerification && historyTable.numberOfRows == displayedHistoryRows
                && historyTable.selectedRowIndexes == selectedHistoryRows,
                "Refreshing the same search cleared visible matches or their multiple selection")
        }
        try await wait("Keep the same History result selection when the refresh settles") {
            !recoverySearch.isSearchingForVerification && historyTable.numberOfRows == displayedHistoryRows
                && historyTable.selectedRowIndexes == selectedHistoryRows
        }
        findOperation("name that never existed.txt")
        try await wait("Explain that the loaded History has no match") {
            browser.recoveryWindow?.selectedRecordID == nil
                && UIVerification.viewTree(from: content).contains { ($0 as? NSTextField)?.stringValue == "No loaded operations match" }
        }
        browser.openOperationRecovery(recordID: id, presentingWindow: false)
        try await wait("Open an exact older Review despite the current search") {
            search.stringValue.isEmpty && browser.recoveryWindow?.selectedRecordID == id
        }
        filter.selectedSegment = 0
        NSApp.sendAction(change, to: filter.target, from: filter)
        browser.inspectOperationRecovery()
        try await wait("An older unresolved Copy appears without paging through successful history") {
            !browser.recoveryRecords.contains { $0.id == id }
                && browser.operationHistory.attentionRecords.contains { $0.id == id }
                && browser.recoveryWindow?.selectedRecordID == id && !acknowledge.isHidden && !button.isHidden
        }
        acknowledge.performClick(nil)
        try await wait("Acknowledging an older review keeps the selected History record") {
            filter.selectedSegment == 2 && browser.recoveryAttentionCount == 0
                && browser.recoveryWindow?.selectedRecordID == id && acknowledge.title == "Return to Needs Attention"
        }
        acknowledge.performClick(nil)
        filter.selectedSegment = 0
        NSApp.sendAction(change, to: filter.target, from: filter)
        try await wait("Return an older review to Needs Attention") {
            browser.recoveryAttentionCount == 1 && browser.recoveryWindow?.selectedRecordID == id
        }
        await browser.recoveryInspectionTask?.value
        try await verifyDeferredRecoveryRefresh(in: browser, journal: journal, selected: id, acknowledge: acknowledge, locations: button)
        let earlyStopResult = FileOperationResult(items: [.init(source: nil, destination: pendingFolder,
            status: .cancelled, recoveryURLs: [])], cancellationRequested: true)
        let quiet = OperationResultDescription(result: earlyStopResult, transferIsSettled: true)
        let unfinished = OperationResultDescription(result: earlyStopResult)
        try require(quiet.isVerifiedStopWithoutChanges && !quiet.itemNeedsAttention(earlyStopResult.items[0])
            && !unfinished.isVerifiedStopWithoutChanges && unfinished.itemNeedsAttention(earlyStopResult.items[0]),
            "An unverified Stop lost its review, or a checked Stop was treated as uncertain")
        let presenter = browser.operationResultPresenter
        browser.operationResultPresenter = nil
        defer { browser.operationResultPresenter = presenter }
        guard let host = browser.view.window, host.attachedSheet == nil else { throw Failure.invalid }
        browser.presentOperationResult(earlyStopResult, transferIsSettled: true)
        try require(host.attachedSheet == nil && browser.status.stringValue == "Stopped before changing files."
            && browser.canInspectLastOperationResult, "A checked Stop interrupted browsing or lost its Results")
        let refusedResult = FileOperationResult(items: [.init(source: pendingFolder, destination: pendingFolder,
            status: .failed(.destinationChanged), recoveryURLs: [])], cancellationRequested: false)
        browser.presentOperationResult(refusedResult, transferIsSettled: true)
        try require(host.attachedSheet == nil && browser.status.stringValue == "0 of 1 items completed · Destination changed."
            && browser.canInspectLastOperationResult, "A checked refusal interrupted browsing or lost its Results")
        try require(!OperationResultDescription(result: refusedResult).canStayInFooter,
                    "An unverified refusal was eligible for a quiet result")
        browser.openOperationRecovery(recordID: id, presentingWindow: false)
        try await wait("Open the earlier interrupted Copy by its exact record") {
            browser.recoveryWindow?.selectedRecordID == id && button.isEnabled && !button.isHidden
        }
        button.performClick(nil)
        try await wait("Offer Verify Output for the checked single Copy") {
            verify.title == "Verify Output" && verify.isEnabled && !verify.isHidden
        }
        verify.performClick(nil)
        try await wait("The verified Copy exposes ordinary Undo") {
            let checked = browser.recoverySummary(for: id)
            return browser.recoveryWindow?.selectedRecordID == id && checked?.state == "committed"
                && checked?.canUndo == true && browser.recoveryAttentionCount == 0
        }
        await browser.recoveryInspectionTask?.value
        let copyUndo = await cold.undo(recordID: id)
        let originalKept = await Task.detached {
            OperationAccessFixtureIO.matchesRegular(source, bytes: payload) && !FileManager.default.fileExists(atPath: target.path)
        }.value
        try require(copyUndo.result.disposition == .succeeded && originalKept,
            "Cold Undo of the checked Copy did not remove only its generated destination")

        guard let workspace = browser.workspace, workspace.splitActive(at: .trailing, showing: .directory(parent)),
              let peer = workspace.browsers.values.first(where: { $0 !== browser }) else { throw Failure.invalid }
        peer.recoverableFileOperations = cold
        defer { peer.recoveryWindow?.close() }
        await browser.operationHistory.recoveryInspectionTask?.value
        let heldLookup = AsyncStream<Void>.makeStream()
        var lookupStarted = false
        browser.beforeRecoveryInspectionReturnsForVerification = {
            lookupStarted = true
            for await _ in heldLookup.stream { break }
        }
        defer {
            heldLookup.continuation.finish()
            browser.beforeRecoveryInspectionReturnsForVerification = nil
        }
        browser.openOperationRecovery(recordID: archiveID, presentingWindow: false)
        guard let firstLookup = browser.recoveryLookupTask else { throw Failure.invalid }
        try await wait("Hold the first pane's older archive lookup") { lookupStarted }
        browser.beforeRecoveryInspectionReturnsForVerification = nil
        peer.openOperationRecovery(recordID: firstRename, presentingWindow: false)
        try await wait("Select a different older operation in the second pane") { peer.recoveryWindow?.selectedRecordID == firstRename }
        workspace.refreshRecoveryViews()
        await browser.operationHistory.recoveryInspectionTask?.value
        try require(!firstLookup.isCancelled && browser.recoveryWindow?.selectedRecordID == nil
            && peer.recoveryWindow?.selectedRecordID == firstRename,
            "A peer lookup or recent-history refresh cancelled or replaced the pending exact selection")
        heldLookup.continuation.finish()
        await firstLookup.value
        try require(browser.recoveryWindow?.selectedRecordID == archiveID,
            "The first pane did not select the exact older operation after its lookup drained")
        workspace.refreshRecoveryViews()
        await browser.recoveryInspectionTask?.value
        try require(browser.recoveryWindow?.selectedRecordID == archiveID && peer.recoveryWindow?.selectedRecordID == firstRename
            && Set(browser.operationHistory.retainedRecoverySelections.map(\.id)) == [archiveID, firstRename]
            && !browser.recoveryRecords.contains { $0.id == archiveID || $0.id == firstRename },
            "A shared Recovery refresh displaced an older selection or changed the recent page")
        peer.recoveryWindow?.close()
        workspace.refreshRecoveryViews()
        await browser.recoveryInspectionTask?.value
        try require(browser.recoveryWindow?.selectedRecordID == archiveID
            && browser.operationHistory.retainedRecoverySelections.map(\.id) == [archiveID],
            "Closing the second review did not retire its selection")

        var refuseRename = RecoveryHooks()
        refuseRename.beforeExclusiveRename = { _, _ in throw FileOperationFailure.ioFailure }
        let interruptedRenames = RecoverableFileOperations(journalDirectory: journal, hooks: refuseRename, protecting: [state])
        var reminds = Set<UUID>()
        for index in 0..<65 {
            let receipt = await interruptedRenames.perform(.rename(source: name, name: "Deferred Rename \(index).txt"))
            guard let id = receipt.recordID, receipt.result.disposition == .failed else { throw Failure.invalid }
            reminds.insert(id)
        }
        filter.selectedSegment = 0
        NSApp.sendAction(change, to: filter.target, from: filter)
        browser.inspectOperationRecovery()
        let buttons = controls.compactMap { $0 as? NSButton }
        guard let dismissAll = buttons.first(where: { $0.accessibilityIdentifier() == "operation-recovery-dismiss-all" }),
              let earlier = buttons.first(where: { $0.accessibilityIdentifier() == "operation-recovery-load-earlier" }),
              let native = browser.recoveryWindow?.window else { throw Failure.missingButton }
        try await wait("Display Dismiss All for the complete unfiltered review") {
            browser.recoveryAttentionCount == 65 && browser.operationHistory.attentionNextCursor != nil
                && !dismissAll.isHidden && dismissAll.isEnabled && dismissAll.title == "Dismiss All Reminders"
        }
        do {
            let previousSize = browser.settings.interfaceSize
            let previousBinding = InterfacePresentation.shared.settings
            let previousFrame = native.frame
            defer {
                browser.settings.interfaceSize = previousSize
                if let previousBinding { InterfacePresentation.shared.bind(previousBinding) }
                native.setFrame(previousFrame, display: false)
            }
            InterfacePresentation.shared.bind(browser.settings)
            browser.settings.interfaceSize = .init(150)
            try await UIVerification.waitUntil("Apply enlarged Recovery text") { InterfaceMetrics.scale == browser.settings.interfaceSize.scale }
            native.setContentSize(native.contentMinSize)
            content.layoutSubtreeIfNeeded()
            let searchFrame = content.convert(search.bounds, from: search)
            let earlierFrame = content.convert(earlier.bounds, from: earlier)
            let dismissFrame = content.convert(dismissAll.bounds, from: dismissAll)
            try require(!earlier.isHidden && !dismissAll.isHidden && [searchFrame, earlierFrame, dismissFrame].allSatisfy {
                !$0.isEmpty && content.bounds.insetBy(dx: -1, dy: -1).contains($0)
            } && !dismissFrame.intersects(earlierFrame) && !dismissFrame.intersects(searchFrame),
                "Recovery search and both list actions must fit at 150% in the narrow window")
        }
        dismissAll.performClick(nil)
        try await wait("Dismiss reminders on both visible and earlier pages") {
            browser.recoveryAttentionCount == 0 && Set(browser.settings.operationReviewAcknowledgements.map(\.recordID)) == reminds
        }
        guard let recorded = reminds.first else { throw Failure.invalid }
        let retained = try await cold.inspectExistingHistory(page: .record(recorded))
        let unchanged = await Task.detached { [name] in OperationAccessFixtureIO.matchesRegular(name, bytes: payload) }.value
        try require(retained.records.first?.state == "needsReview" && unchanged,
                    "Dismissing all reminders changed a journal record or moved the generated source")
    }

    private static func verifyDeferredRecoveryRefresh(in browser: BrowserViewController, journal: URL, selected id: UUID,
                                                      acknowledge: NSButton, locations: NSButton) async throws {
        await browser.retentionInspectionTask?.value
        let marker = journal.appendingPathComponent(".mac-explorer-journal-v1")
        let descriptor = await Task.detached { () -> Int32 in
            let descriptor = open(marker.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { return -1 }
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return descriptor }
            close(descriptor)
            return -1
        }.value
        guard descriptor >= 0 else { throw Failure.invalid }
        defer { close(descriptor) }
        let records = browser.recoveryRecords.map(\.id)
        browser.inspectOperationRecovery()
        await browser.recoveryInspectionTask?.value
        try require(browser.recoveryHistoryReadiness == .busy && browser.recoveryRecords.map(\.id) == records
            && browser.recoveryAttentionCount == 1 && browser.recoveryWindow?.selectedRecordID == id
            && !acknowledge.isEnabled && !locations.isEnabled
            && browser.operationHistoryMessage?.contains("Showing last checked results") == true,
            "A busy history cleared known review or let a cached row change")
        try require(flock(descriptor, LOCK_UN) == 0, "Release the generated history lock")
        browser.inspectOperationRecovery()
        await browser.recoveryInspectionTask?.value
        try require(browser.operationHistoryMessage == nil && browser.recoveryRecords.map(\.id) == records && acknowledge.isEnabled,
            "Refresh did not reenable confirmed Recovery actions")

        // An unknown entry makes this generated catalog unreadable without touching its records.
        let canary = journal.appendingPathComponent("unrecognized-\(UUID().uuidString)")
        let canaryBytes = Data("Preserve this generated history canary".utf8)
        try await Task.detached { try canaryBytes.write(to: canary, options: .withoutOverwriting) }.value
        browser.inspectOperationRecovery()
        await browser.recoveryInspectionTask?.value
        try require(browser.recoveryHistoryReadiness == .unavailable && browser.recoveryRecords.map(\.id) == records
            && browser.recoveryWindow?.selectedRecordID == id && browser.recoveryAttentionCount == 1
            && !acknowledge.isEnabled && !locations.isEnabled
            && browser.operationHistoryMessage?.contains("Showing last checked results") == true,
            "Unreadable history cleared the checked review or allowed a cached action")
        try await Task.detached {
            guard OperationAccessFixtureIO.matchesRegular(canary, bytes: canaryBytes) else { throw Failure.invalid }
            try FileManager.default.removeItem(at: canary)
        }.value
        browser.inspectOperationRecovery()
        await browser.recoveryInspectionTask?.value
        try require(browser.operationHistoryMessage == nil && browser.recoveryRecords.map(\.id) == records
            && browser.recoveryWindow?.selectedRecordID == id && acknowledge.isEnabled && locations.isEnabled,
            "A readable refresh did not restore the selected review and its actions")

        let gate = AsyncStream<Void>.makeStream()
        var waiting = false
        browser.beforeRecoveryInspectionReturnsForVerification = {
            waiting = true
            for await _ in gate.stream { break }
        }
        defer { gate.continuation.finish(); browser.beforeRecoveryInspectionReturnsForVerification = nil }
        browser.openOperationRecovery(recordID: id, presentingWindow: false)
        let request = browser.recoveryInspectionTask
        try await wait("Exact cached Recovery request reached the return gate") { waiting }
        try require(browser.recoveryWindow?.selectedRecordID == nil && acknowledge.isHidden && locations.isHidden,
            "A cached operation was actionable before its exact request completed")
        gate.continuation.finish()
        await request?.value
        try require(browser.recoveryWindow?.selectedRecordID == id && !acknowledge.isHidden && acknowledge.isEnabled
            && !locations.isHidden, "The checked operation did not return to its exact Recovery result")
    }

    private static func verifyColdICloudCopyReview(in browser: BrowserViewController, root: URL) async throws {
        let signedPreviewActions: [ApplicationLocalTextEditors.ICloudFolderAction] = [
            .createItem, .renameFile, .copyFiles, .copyActivity, .renameActivity,
        ]
        try require(signedPreviewActions.allSatisfy { $0.available(inDevelopment: false, inPreview: true) }
            && signedPreviewActions.allSatisfy { !$0.available(inDevelopment: false, inPreview: false) }
            && !ApplicationLocalTextEditors.ICloudFolderAction.developmentOnly.available(inDevelopment: false, inPreview: true),
            "Preview admitted an unrelated iCloud action or omitted a checked action")
        let draftPolicy = ApplicationLocalTextEditors.ICloudDraftCopyAdmission.self
        try require(draftPolicy.select(inDevelopment: false, inPreview: true, fromCheckedFolder: true) == .checkedOriginalFolder
             && draftPolicy.select(inDevelopment: false, inPreview: true, fromCheckedFolder: false) == nil
             && draftPolicy.select(inDevelopment: false, inPreview: false, fromCheckedFolder: true) == nil
             && draftPolicy.select(inDevelopment: true, inPreview: false, fromCheckedFolder: false) == .chooseFolder,
            "The iCloud draft publication policy escaped its original Preview folder")
        let state = root.appendingPathComponent("icloud-review-state", isDirectory: true)
        let history = state.appendingPathComponent("operation-recovery", isDirectory: true)
        let parent = root.appendingPathComponent("source/Chosen Folder", isDirectory: true)
        let child = parent.appendingPathComponent("Folder Copy", isDirectory: true)
        let other = root.appendingPathComponent("source/Unrelated Cloud Folder", isDirectory: true)
        let manager = FileManager.default
        for directory in [state, parent, child, other] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let original = parent.appendingPathComponent("Original.txt")
        try Data("Generated original\n".utf8).write(to: original, options: .withoutOverwriting)
        let admitting: ICloudTextCopyFolder.NativeAdmission = { [parent.path, child.path, other.path].contains($0.path) }
        var hooks = RecoveryHooks()
        hooks.textEditor.boundary = { step, _ in
            if step == "afterICloudCopyRename" { throw FileOperationFailure.ioFailure }
        }
        let first = RecoverableFileOperations(journalDirectory: history, hooks: hooks, protecting: [state])
        let destination = try await first.observeICloudTextCopyFolder(child, admitting: admitting)
        let draft = try TextDocumentValue.original(Data("Generated iCloud review\n".utf8))
        let plan = try await first.prepareICloudTextCopy(draft, in: destination, name: "Example.txt", admitting: admitting)
        guard case .needsReview = try await first.publishICloudTextCopy(plan, admitting: admitting) else { throw Failure.invalid }
        var cleanupHooks = RecoveryHooks()
        cleanupHooks.textEditor.boundary = { step, _ in
            if step == "beforeICloudCopyRetirement" { throw FileOperationFailure.ioFailure }
        }
        let settled = RecoverableFileOperations(journalDirectory: history, hooks: cleanupHooks, protecting: [state])
        let completedFolder = try await settled.observeICloudTextCopyFolder(other, admitting: admitting)
        let completedPlan = try await settled.prepareICloudTextCopy(draft, in: completedFolder, name: "Already Created.txt",
            admitting: admitting)
        guard case .createdLocally(_, privateReviewPending: true) = try await settled.publishICloudTextCopy(completedPlan, admitting: admitting)
        else { throw Failure.invalid }

        let cold = RecoverableFileOperations(journalDirectory: history, protecting: [state])
        let chosen = try await cold.observeICloudTextCopyFolder(parent, admitting: admitting)
        browser.recoverableFileOperations = cold
        browser.navigate(to: .directory(parent), fromCloudChooser: true,
            iCloudTextFolder: .init(folder: chosen, access: .init(leases: [])))
        try await wait {
            browser.currentICloudFolderActivity?.phase.savedReview == .init(kinds: [.copies], hasUnavailableStore: false)
                && browser.statusContextButton.title == "Review…"
                && !browser.isLoading && browser.orderingTask == nil
        }
        try require(browser.commandEnabled(#selector(BrowserViewController.createFolder(_:)))
            && browser.commandEnabled(#selector(BrowserViewController.createTextFile(_:)))
            && browser.commandEnabled(#selector(BrowserViewController.uploadLocalFileToICloud(_:)))
            && browser.commandEnabled(#selector(BrowserViewController.reviewICloudFolderCopies(_:))),
            "The chosen root omitted checked New Folder, New Text File or Activity")
        let copyCommand = #selector(BrowserViewController.uploadLocalFileToICloud(_:))
        let fileMenu = BrowserMenus.menu(.file, target: browser)
        try require(BrowserMenus.commandItem(copyCommand, in: fileMenu)?.title == "Copy Local Files to iCloud…",
            "The browser did not present the grouped iCloud command")
        let observation = try await browser.fileSystem.observeChosenCloudFolder(parent)
        guard let originalRow = browser.displayedEntries.first(where: { $0.url == original }),
              case .sourceText(_, editingSelection: nil, copySelection: let source?) =
                try await browser.fileSystem.prepareChosenCloudTextPreview(originalRow, asSourceText: false, in: observation,
                                                                          offersLocalCopy: true),
              let draftBinding = ApplicationLocalTextEditors.captureICloudDraftBindingForVerification(source, in: browser) else {
            throw Failure.invalid
        }
        try require(draftBinding(), "The draft did not retain its chosen folder visit")
        browser.setFileSelection([child]); browser.fileSelectionDidChange()
        try require(browser.iCloudRenameItemSelection?.row.kind == .directory && browser.iCloudRenameSelection == nil,
            "The checked folder did not have its own rename admission")
        let pending = BrowserICloudFolderActivity.Phase.folderCopyFinished(completed: 1, total: 2, outcome: .needsReview)
        try require(pending.reviews == [.copies] && pending.message.contains("1 of 2"),
            "The interrupted folder copy lost Review or its confirmed count")

        guard let savedActivity = browser.currentICloudFolderActivity else { throw Failure.invalid }
        var localCleanup = savedActivity
        localCleanup.phase = .localRecordReview(.copies, "Created on this Mac · Review the local record")
        browser.iCloudFolderActivity = localCleanup
        browser.updateLocalStatusContext()
        try require(localCleanup.phase.isSettled && localCleanup.phase.reviews == [.copies]
            && browser.statusContext.stringValue.contains("Created on this Mac")
            && browser.statusContextButton.title == "Review…",
            "A confirmed local creation was presented as an unfinished copy")
        var active = savedActivity
        active.phase = .creating
        browser.iCloudFolderActivity = active
        browser.updateICloudStagedBytes(1 << 20, of: 4 << 20, command: UUID())
        try require(browser.currentICloudFolderActivity?.phase == .creating, "An unrelated command entered the iCloud footer")
        browser.updateICloudStagedBytes(2 << 20, of: 4 << 20, command: active.command)
        browser.updateICloudStagedBytes(1 << 20, of: 4 << 20, command: active.command)
        try require(browser.currentICloudFolderActivity?.phase == .stagingFile(completed: 2 << 20, total: 4 << 20)
            && !browser.statusContextProgress.isHidden && browser.statusContextProgress.doubleValue == Double(2 << 20)
            && browser.statusContextButton.title == "Stop", "Local stage progress or its Stop action did not appear")
        browser.updateICloudStagedBytes(4 << 20, of: 4 << 20, command: active.command)
        try require(browser.statusContext.stringValue.contains("Checking the new copy on this Mac"),
            "The staged byte total was presented as a finished upload")
        browser.iCloudFolderActivity?.phase = .stopping
        browser.updateLocalStatusContext()
        browser.updateICloudStagedBytes(4 << 20, of: 4 << 20, command: active.command)
        try require(browser.currentICloudFolderActivity?.phase == .stopping && browser.statusContextProgress.isHidden,
            "A late staged-byte event revived a stopping command")
        browser.iCloudFolderActivity = savedActivity
        browser.updateLocalStatusContext()

        let unreadable = state.appendingPathComponent("icloud-renames")
        try Data("Generated unavailable rename store".utf8).write(to: unreadable, options: .withoutOverwriting)
        browser.restoreICloudFolderReview()
        try await wait {
            browser.currentICloudFolderActivity?.phase.savedReview == .init(kinds: [.copies], hasUnavailableStore: true)
                && browser.statusContext.stringValue.contains("Some records could not be read")
                && browser.statusContextButton.title == "Review…"
        }
        let unrelated = try await cold.observeICloudTextCopyFolder(other, admitting: admitting)
        let exactCompleted = try await cold.pendingICloudTextCopies(in: unrelated)
        try require(exactCompleted.count == 1 && exactCompleted.first?.locallyVerified == true,
            "The completed publication lost its private record")
        browser.navigate(to: .directory(other), fromCloudChooser: true,
            iCloudTextFolder: .init(folder: unrelated, access: .init(leases: [])))
        try await wait {
            browser.currentICloudFolderActivity?.phase.savedReview == .init(kinds: [], hasUnavailableStore: true)
                && browser.statusContext.stringValue.contains("Local activity could not be read")
                && browser.statusContextButton.title == "Check Again"
        }
        try require(!draftBinding(), "The draft followed a different chosen folder")
        try manager.removeItem(at: unreadable)
        browser.restoreICloudFolderReview()
        try await wait { browser.currentICloudFolderActivity == nil && browser.statusContextButton.title != "Check Again" }
        browser.navigate(to: .directory(parent))
        try await wait { !browser.isLoading && browser.orderingTask == nil }
        try require(browser.chosenICloudTextFolder == nil && browser.statusContextButton.title != "Review…" && !draftBinding(),
            "An ordinary visit retained the iCloud recovery presentation")

        let local = root.appendingPathComponent("source", isDirectory: true)
        let localFile = local.appendingPathComponent("Local Copy.txt")
        try Data("Generated pane selection\n".utf8).write(to: localFile, options: .withoutOverwriting)
        browser.navigate(to: .directory(local))
        try await wait("List the ordinary local source for Copy to Other Pane") {
            !browser.isLoading && browser.orderingTask == nil && browser.rowsByURL[localFile] != nil
        }
        guard let workspace = browser.workspace, workspace.splitActive(at: .trailing, showing: .directory(parent)),
              let peer = workspace.browsers.values.first(where: { $0 !== browser }) else { throw Failure.invalid }
        peer.recoverableFileOperations = cold
        peer.navigate(to: .directory(parent), fromCloudChooser: true,
            iCloudTextFolder: .init(folder: chosen, access: .init(leases: [])))
        try await wait("List the chosen cloud pane") { !peer.isLoading && peer.orderingTask == nil }
        workspace.activate(browser, focus: false)
        browser.setFileSelection([localFile]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
        guard let offer = browser.captureLocalFilesForICloudPaneCopy(), offer.urls == [localFile],
              offer.listedRow(for: localFile)?.hasListedFileIdentity == true,
              let receiving = browser.iCloudPaneCopyDestinations.first, receiving.pane.pane == peer.paneID,
              let copyItem = BrowserMenus.commandItem(#selector(BrowserViewController.copyToOtherPane(_:)),
                in: BrowserMenus.menu(.file, target: browser)), browser.validateMenuItem(copyItem) else { throw Failure.invalid }
        peer.navigate(to: .directory(parent))
        try await wait("Retire the chosen cloud target on ordinary same-folder navigation") { !peer.isLoading && peer.orderingTask == nil }
        try require(offer.isCurrent && browser.iCloudPaneCopyDestinations.isEmpty && receiving.pane.currentBrowser(from: browser) == nil,
            "A retired iCloud pane remained available for a new local copy")
    }
    /// Extraction and authored v3 jobs share the ordinary Browser command and
    /// controlled scope backend. This is not macOS grant acceptance.
    private static func verifyColdUndoAdmission(root: URL, browser: BrowserViewController) async throws {
        let destination = root.appendingPathComponent("source/Destination")
        let history = root.appendingPathComponent("state/history")
        let forward = RecoverableFileOperations(journalDirectory: history, zipOneFilePublicExtractionPolicy: .sourceQualification)
        let session = try await ZIPArchiveReader().open(root.appendingPathComponent("source/Access.zip"))
        let page = try await session.page(in: session.root)
        guard page.items.count == 1, let item = page.items.first else { throw Failure.invalid }
        let roots = try await session.rootsForExport([item.id])
        await session.close()
        guard let selected = roots.first, roots.count == 1 else { throw Failure.invalid }
        let observation = try await forward.checkReceivedFileDestination(parent: destination, name: selected.name)
        let plan = try await forward.prepareZIPRootFilePublicExtraction(selected, parent: destination,
            name: selected.name, observing: observation)
        let made = await forward.performZIPRootExport(plan)
        guard made.result.disposition == .succeeded, let id = made.recordID else { throw Failure.invalid }
        let engine = RecoverableFileOperations(journalDirectory: history, zipOneFilePublicExtractionPolicy: .sourceQualification)
        try await verifyColdUndoAccess(root: root, browser: browser, engine: engine, id: id,
            output: plan.destination, expectedBody: Data("Generated cold Undo access.\n".utf8))

        let input = root.appendingPathComponent("source/Authored.txt")
        try await Task.detached {
            try Data("Generated authored archive access.\n".utf8).write(to: input, options: .withoutOverwriting)
        }.value
        for tar in [false, true] {
            let archiveHistory = root.appendingPathComponent(tar ? "state/tar-history" : "state/zip-history")
            let writer = RecoverableFileOperations(journalDirectory: archiveHistory,
                strictPortableTARCreationPolicy: tar ? .developmentExactSource : .held)
            let observed = try await writer.observeSelection([input])
            let archive = tar
                ? try await writer.prepareTARCreation(sources: [input], parent: destination, name: "Created.tar", observing: observed)
                : try await writer.prepareZIPCreation(sources: [input], parent: destination, name: "Created.zip", observing: observed)
            let created = await writer.performArchiveCreation(archive)
            guard created.result.disposition == .succeeded, let archiveID = created.recordID else { throw Failure.invalid }
            guard let expected = await Task.detached(priority: .utility, operation: {
                OperationAccessFixtureIO.readRegular(archive.destination, maximum: 1 << 20)
            }).value else { throw Failure.invalid }
            let cold = RecoverableFileOperations(journalDirectory: archiveHistory)
            try await verifyColdUndoAccess(root: root, browser: browser, engine: cold, id: archiveID,
                output: archive.destination, expectedBody: expected)
        }
    }
    private static func verifyColdUndoAccess(root: URL, browser: BrowserViewController,
        engine: RecoverableFileOperations, id: UUID, output: URL, expectedBody: Data) async throws {
        let destination = output.deletingLastPathComponent()
        guard let record = try await engine.inspectExistingHistory().records.first(where: { $0.id == id }) else { throw Failure.invalid }
        browser.requiresUndoFolderSelectionForVerification = true
        defer {
            browser.requiresUndoFolderSelectionForVerification = false
            browser.undoFolderSelectionForVerification = nil
        }
        let backend = RecoveryScopeProbe(root: destination)
        var choices = 0
        var requested: [URL] = []
        for mode in 0..<3 {
            browser.recoverableFileOperations = engine
            browser.folderAccess = FolderAccessController(stateDirectory: nil, backend: backend)
            browser.undoFolderSelectionForVerification = { directory in
                choices += 1
                requested.append(directory)
                if mode == 0 { return nil }
                if mode == 1 {
                    return await browser.folderAccess.acceptChosenFolder(root.appendingPathComponent("source"))
                }
                browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("unused-history"))
                return nil
            }
            var outcome: RecoverableOperationResult?
            browser.startRecoveryOperation(record, rollback: false, presentsResult: false) { outcome = $0 }
            await browser.operationPreparationTask?.value
            try require(outcome != nil && outcome?.result.disposition != .succeeded
                && requested.last?.standardizedFileURL.pathComponents == destination.standardizedFileURL.pathComponents,
                "Undo admission did not settle its callback")
            let retained = try await engine.inspectExistingHistory().records.first { $0.id == id }
            try require(retained?.state == "committed" && retained?.canUndo == true
                && browser.operationTask == nil && browser.operationCoordinator.activeOwner == nil
                && browser.operationCoordinator.preparationOwner == nil && backend.active == 0,
                "Unsubmitted Undo changed history or retained its operation/access owner")
            guard let body = await Task.detached(priority: .utility, operation: {
                OperationAccessFixtureIO.readRegular(output, maximum: expectedBody.count)
            }).value else { throw Failure.invalid }
            try require(body == expectedBody, "Refused Undo changed the generated output")
        }
        browser.recoverableFileOperations = engine
        browser.folderAccess = FolderAccessController(stateDirectory: nil, backend: backend)
        browser.undoFolderSelectionForVerification = { directory in
            choices += 1
            requested.append(directory)
            return await browser.folderAccess.acceptChosenFolder(directory)
        }
        var outcome: RecoverableOperationResult?
        browser.startRecoveryOperation(record, rollback: false, presentsResult: false) { outcome = $0 }
        await browser.operationPreparationTask?.value
        await browser.operationTask?.value
        try require(outcome?.result.disposition == .succeeded && choices == 4 && backend.active == 0
            && requested.allSatisfy { $0.standardizedFileURL.pathComponents == destination.standardizedFileURL.pathComponents },
            "Exact selected destination did not complete Undo or release its scope")
        let removed = await Task.detached { !FileManager().fileExists(atPath: output.path) }.value
        try require(removed, "Confirmed Undo left the generated output visible")
    }
    static func find(_ title:String,in root:NSView?)->NSButton? {
        guard let root else { return nil }
        if let button=root as? NSButton,button.title==title { return button }
        return root.subviews.lazy.compactMap { find(title,in:$0) }.first
    }
    static func verifyProviderGroupDownload(in browser: BrowserViewController, root: URL, names: [String], contents: Data,
        table: RemoteFileTableView, reads: GeneratedProviderBodyReads, idle: @MainActor () -> Bool,
        progress: @MainActor () -> BrowserViewController.StatusContextProgress?, stop: @MainActor () -> Void,
        release: GeneratedUploadRelease) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        let history = root.appendingPathComponent("provider-group-history", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history, activity: ApplicationFileActivity.beginOperation,
            receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let previous = browser.recoverableFileOperations
        browser.recoverableFileOperations = engine
        defer { browser.recoverableFileOperations = previous }
        let occupied = root.appendingPathComponent("group-occupied", isDirectory: true)
        let vacant = root.appendingPathComponent("group-vacant", isDirectory: true)
        let stopping = root.appendingPathComponent("group-stopping", isDirectory: true)
        for folder in [occupied, vacant, stopping] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
        let canary = occupied.appendingPathComponent(names[1]), original = Data("Keep this local file.\n".utf8)
        try original.write(to: canary, options: .withoutOverwriting)
        workspace.activate(browser, focus: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(occupied)), "No generated receiving pane")
        let peer = workspace.activeBrowser
        peer.permitsBackgroundVerification = true
        peer.folderAccess = FolderAccessController(stateDirectory: nil)
        peer.recoverableFileOperations = engine
        try await wait("Group receiving pane") { !peer.isLoading && peer.orderingTask == nil }
        workspace.activate(browser, focus: false)
        try require(table.contextMenuProvider?()?.item(withTitle: "Download Selected Files…") != nil
            && browser.canCopyToOtherPane, "The selected provider group did not expose group downloads")
        browser.copyToOtherPane(nil)
        try await wait("Preflight all group names") { idle() && browser.status.stringValue == FileOperationFailure.conflict.userMessage }
        try require(await reads.count == 0 && OperationAccessFixtureIO.readRegular(canary, maximum: 64) == original,
            "An occupied second name allowed a provider body read or changed the local file")

        peer.navigate(to: .directory(vacant))
        try await wait("Vacant group receiving pane") { !peer.isLoading && peer.orderingTask == nil }
        browser.copyToOtherPane(nil)
        try await wait("Publish both selected provider copies") {
            idle() && browser.operationHistory.downloadBatch?.completed == 2
        }
        for name in names {
            let output = vacant.appendingPathComponent(name)
            try require(try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false
                && OperationAccessFixtureIO.readRegular(output, maximum: 64) == contents,
                "A generated group copy missed the verified bytes or public quarantine")
        }
        try require(await reads.count == 2, "Group download fetched an unselected provider body")

        peer.navigate(to: .directory(stopping))
        try await wait("Second group receiving pane") { !peer.isLoading && peer.orderingTask == nil }
        browser.copyToOtherPane(nil)
        try await wait("Group download footer at the second file") {
            progress() == .init(completed: 1, total: 2) && !browser.statusContextProgress.isHidden
                && browser.statusContextButton.title == "Stop"
        }
        // A hidden generated window cannot activate a key-window-only button.
        stop()
        await release.release()
        try await wait("Group stopped with one durable copy") {
            idle() && browser.operationHistory.downloadBatch?.stopped == true && browser.operationHistory.downloadBatch?.completed == 1
        }
        guard let first = browser.operationHistory.downloadBatch?.items.first, let recordID = first.outcome?.recordID else {
            throw Failure.invalid
        }
        let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let inspection = try await cold.inspectExistingHistory()
        try require(inspection.records.count == 3 && inspection.records.contains { $0.id == recordID && $0.canUndo },
            "The partial download did not retain independent cold history")
        let result = await cold.undo(recordID: recordID)
        try require(result.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: first.destination.path)
            && !FileManager.default.fileExists(atPath: stopping.appendingPathComponent(names[1]).path)
            && names.allSatisfy { FileManager.default.fileExists(atPath: vacant.appendingPathComponent($0).path) },
            "Cold Undo changed another downloaded file or confirmed an unstarted copy")
        peer.closeTab(id: peer.activeID)
        workspace.activate(browser, focus: false)
    }

    private static func verifySyncedDrivePaneCopy(in browser: BrowserViewController, root: URL, drive: MacSyncedCloudDrive) async throws {
        guard let workspace = browser.workspace, let window = browser.viewIfLoaded?.window else { throw Failure.invalid }
        let home = root.appendingPathComponent("generated-drive-home")
        let base = drive.pickerDirectory(in: home)
        let source = drive == .iCloud ? base : base.appendingPathComponent("OneDrive-Generated", isDirectory: true)
        let child = source.appendingPathComponent("Work", isDirectory: true)
        let local = root.appendingPathComponent("synced-text-receiving-pane", isDirectory: true)
        let name = "Notes.txt"
        let input = source.appendingPathComponent(name), output = local.appendingPathComponent(name)
        let picture = source.appendingPathComponent("Available.png")
        let frames = source.appendingPathComponent("Available.gif")
        let pdf = source.appendingPathComponent("Available.pdf")
        let bytes = Data([0xEF, 0xBB, 0xBF]) + Data("Duplicate café\r\n".utf8)
        let occupied = Data("Existing notes\n".utf8)
        guard let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAQAAAADCAIAAAA7ljmRAAAAD0lEQVR4nGNgcGhAIJwcAKmnCQGuf4SDAAAAAElFTkSuQmCC"),
              let gif = Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAQGAAAALAAAAAABAAEAAAICRAEAIfkEBAYAAAAsAAAAAAEAAQAAAgJMAQA7")
        else { throw Failure.invalid }
        try await Task.detached {
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
            try bytes.write(to: input, options: .withoutOverwriting)
            try png.write(to: picture, options: .withoutOverwriting)
            try gif.write(to: frames, options: .withoutOverwriting)
            var media = CGRect(x: 0, y: 0, width: 240, height: 320)
            guard let consumer = CGDataConsumer(url: pdf as CFURL),
                  let writer = CGContext(consumer: consumer, mediaBox: &media, nil) else { throw Failure.invalid }
            for size in [40.0, 120.0] {
                writer.beginPDFPage(nil)
                writer.fill(CGRect(x: 10, y: 10, width: size, height: size))
                writer.endPDFPage()
            }
            writer.closePDF()
            try occupied.write(to: output, options: .withoutOverwriting)
        }.value
        let state = root.appendingPathComponent("state", isDirectory: true)
        let history = state.appendingPathComponent("synced-text-pane-history", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history, protecting: [state],
            activity: ApplicationFileActivity.beginOperation, prefersPrivateTransferStorage: true)
        browser.recoverableFileOperations = engine
        guard let choice = await browser.folderAccess.acceptChosenFolder(source) else { throw Failure.invalid }
        let observed = try await browser.fileSystem.observeChosenCloudFolder(source, retaining: choice.lease)
        try require(browser.registerSyncedCloudDrive(drive, in: home, choice: choice, folder: observed, writableICloudFolder: nil)
            && browser.focusCloudStorageLocation(.directory(source)), "Open the named generated drive")
        try await wait("Listed available text, image and PDF") {
            !browser.isLoading && browser.rowsByURL[input] != nil && browser.rowsByURL[picture] != nil && browser.rowsByURL[pdf] != nil
        }
        guard let named = browser.currentSyncedDrive else { throw Failure.invalid }
        let originTab = browser.activeID, originalCount = browser.tabs.count
        let rootTab = browser.tabStrip.presentationForVerification(id: originTab)
        try require(rootTab?.image != nil && rootTab?.accessibility?.contains(drive.name) == true,
            "The opened drive must identify its provider in the tab strip")
        window.center()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        try await wait("Focus the generated drive window") { window.isKeyWindow }
        func openFolderInNewTab(_ url: URL) throws {
            browser.setFileSelection([url]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
            let action = #selector(BrowserViewController.openSelectionInNewTab(_:))
            guard let item = BrowserMenus.commandItem(action, in: BrowserMenus.fileContextMenu(target: browser)) else {
                throw Failure.missingButton
            }
            try require(browser.validateMenuItem(item) && NSApp.sendAction(action, to: browser, from: item),
                "Open the selected folder through the file context menu")
        }
        try openFolderInNewTab(child)
        try await wait("Open the checked child while preserving named-drive context") {
            browser.activeID != originTab && browser.location.directoryURL == child && !browser.isLoading
                && browser.currentSyncedDrive?.connection.matches(named.connection) == true
                && browser.currentSyncedDrive?.folder.rootURL == source && browser.tabs.count == originalCount + 1
        }
        let childTab = browser.tabStrip.presentationForVerification(id: browser.activeID)
        try require(childTab?.accessibility?.contains(drive.name) == true && childTab?.tooltip?.contains(drive.name) == true,
            "A child tab must keep the identity of its checked drive")
        browser.closeTab(id: browser.activeID)
        try await wait("Return to the checked root after closing the child tab") {
            browser.activeID == originTab && !browser.isLoading && browser.currentSyncedDrive?.folder.url == source
                && browser.rowsByURL[child] != nil && browser.tabs.count == originalCount
        }
        let unobserved = source.appendingPathComponent("Unobserved Directory", isDirectory: true)
        browser.rawEntries.append(FileEntry(url: unobserved, name: unobserved.lastPathComponent, kind: .directory))
        browser.requestOrdering()
        try await wait("Present a directory row with no native identity") { browser.rowsByURL[unobserved] != nil }
        try openFolderInNewTab(unobserved)
        try require(browser.tabs.count == originalCount && browser.activeID == originTab
            && browser.status.stringValue == "Refresh this folder and select the child folder again.",
            "An unobserved row must not fall back to an ordinary folder tab")
        browser.rawEntries.removeAll { $0.url == unobserved }
        browser.requestOrdering()
        try await wait("Restore the checked root listing") { browser.rowsByURL[unobserved] == nil && browser.orderingTask == nil }
        try require(workspace.splitActive(at: .trailing, showing: .directory(local)), "Open the ordinary receiving pane")
        let peer = workspace.activeBrowser
        peer.recoverableFileOperations = engine
        try await wait("Receiving pane loaded") { !peer.isLoading && peer.orderingTask == nil }
        workspace.activate(browser)
        window.makeKeyAndOrderFront(nil)
        try await wait("Focus the generated copy window") { window.isKeyWindow }
        browser.setFileSelection([picture]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
        workspace.setPreviewEnabled(true)
        try await wait("Preview the selected named-drive image as pixels") {
            workspace.preview.state == .previewing && workspace.preview.renderedRasterSize == NSSize(width: 4, height: 3)
                && workspace.preview.renderedURL == nil
        }
        try require(!workspace.preview.canEditLocalCopy(from: browser), "The raster preview exposed an editor copy action")
        if drive != .iCloud {
            browser.setFileSelection([frames]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
            try await wait("Preview the first GIF image inside the named drive") {
                workspace.preview.contextNameForVerification == frames.lastPathComponent && workspace.preview.state == .previewing
                    && workspace.preview.renderedRasterSize == .init(width: 1, height: 1)
                    && workspace.preview.renderedStatusForVerification.contains("First image") && workspace.preview.renderedURL == nil
            }
        }
        browser.setFileSelection([pdf]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
        try require(browser.orderedSelectedURLs(upTo: 2) == [pdf], "The generated PDF row was not selected")
        try await wait("Prepare the checked first PDF page") {
            workspace.preview.contextNameForVerification == pdf.lastPathComponent && workspace.preview.state != .preparing
        }
        try require(workspace.preview.state == .previewing && workspace.preview.renderedURL == nil
            && workspace.preview.renderedRasterSize != nil, "PDF render result: \(workspace.preview.renderedStatusForVerification)")
        guard let pages = workspace.preview.followupButtonForVerification,
              pages.accessibilityIdentifier() == "preview-view-pdf-pages", let openPages = pages.action else {
            throw UIVerification.Failure(message: "The rendered PDF did not offer its page action")
        }
        try require(NSApp.sendAction(openPages, to: pages.target, from: pages), "Dispatch the checked PDF page action")
        try await wait("Present the checked PDF pages") { workspace.preview.rasterSnapshotWindowForVerification != nil }
        guard let report = workspace.preview.rasterSnapshotWindowForVerification?.contentView,
              let next = UIVerification.viewTree(from: report).compactMap({ $0 as? NSButton }).first(where: {
                  $0.accessibilityLabel() == "Next Page"
              }), let nextPage = next.action else {
            throw UIVerification.Failure(message: "The PDF snapshot window did not offer Next Page")
        }
        try require(NSApp.sendAction(nextPage, to: next.target, from: next), "Go to the second checked PDF page")
        try await wait("Render the second PDF page") {
            UIVerification.viewTree(from: report).compactMap { ($0 as? NSTextField)?.stringValue }.contains("Page 2 of 2")
        }
        workspace.setPreviewEnabled(false)
        try require(workspace.preview.rasterSnapshotWindowForVerification == nil, "Closing Preview left its PDF snapshot open")
        window.makeKeyAndOrderFront(nil)
        try await wait("Return to the generated drive window") { window.isKeyWindow }
        let online = source.appendingPathComponent("Online Only.txt")
        browser.rawEntries.append(FileEntry(url: online, name: online.lastPathComponent, kind: .file, isDataless: true))
        browser.requestOrdering()
        try await wait("Listed positive online-only metadata") { browser.rowsByURL[online] != nil && browser.orderingTask == nil }
        guard let filter = browser.folderFilter.displayedField.searchMenuTemplate?.item(withTitle: "Hide Online-Only Files"),
              let action = filter.action else { throw Failure.missingButton }
        try require(NSApp.sendAction(action, to: filter.target, from: filter), "Use the named drive availability filter")
        try await wait("Hide the online-only file and keep the folder and available text") {
            browser.orderingTask == nil && browser.fileAvailabilityFilter == .hideOnlineFiles
                && browser.rowsByURL[online] == nil && browser.rowsByURL[child] != nil && browser.rowsByURL[input] != nil
        }
        browser.setFileSelection([input]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
        var unexpectedRefusal: String?
        browser.operationErrorPresenter = { unexpectedRefusal = $0 }
        defer { browser.operationErrorPresenter = nil }
        let command = #selector(BrowserViewController.copyToOtherPane(_:))
        func dispatch(title: String = "Copy Available Text to Local Pane…") throws {
            guard let menu = BrowserMenus.commandItem(command, in: BrowserMenus.menu(.file, target: browser)) else {
                throw Failure.missingButton
            }
            try require(BrowserMenus.commandItem(command, in: BrowserMenus.fileContextMenu(target: browser))?.title == title,
                "The selected cloud file context menu did not describe its checked local copy")
            try require(menu.title == title && browser.validateMenuItem(menu)
                && NSApp.sendAction(command, to: browser, from: menu), "Dispatch the File menu copy for the checked row")
            try require(browser.operationTask != nil, "The checked route did not start an operation")
        }
        try dispatch()
        try await wait("Occupied output refused before review") {
            browser.operationTask == nil && (unexpectedRefusal != nil
                || browser.status.stringValue == FileOperationFailure.conflict.userMessage)
        }
        try require(unexpectedRefusal == nil, unexpectedRefusal ?? "Only an ordinary filename conflict was expected")
        try require(window.attachedSheet == nil && OperationAccessFixtureIO.readRegular(output, maximum: 64) == occupied,
            "The occupied file was replaced or presented as an available name")
        try await Task.detached { try FileManager.default.removeItem(at: output) }.value
        try dispatch()
        try await wait("Show checked copy review") { window.attachedSheet != nil }
        guard let cancelled = window.attachedSheet else { throw Failure.invalid }
        window.endSheet(cancelled, returnCode: .alertSecondButtonReturn)
        try await wait("Cancelled copy drains") { browser.operationTask == nil && window.attachedSheet == nil }
        try require(!FileManager.default.fileExists(atPath: output.path), "Cancel created a local file")

        window.makeKeyAndOrderFront(nil)
        browser.focusBrowserContent()
        try dispatch()
        try await wait("Show reviewed copy after cancel") { window.attachedSheet != nil }
        guard let accepted = window.attachedSheet else { throw Failure.invalid }
        window.endSheet(accepted, returnCode: .alertFirstButtonReturn)
        try await wait("The confirmed copy worker drained") { browser.operationTask == nil }
        try require(browser.lastOperationResult?.disposition == .succeeded && unexpectedRefusal == nil,
            unexpectedRefusal ?? "The confirmed copy did not publish. \(browser.status.stringValue)")
        try await wait("The receiving pane refreshed") { peer.rowsByURL[output] != nil }
        let matches = try await Task.detached {
            let mode = try FileManager.default.attributesOfItem(atPath: output.path)[.posixPermissions] as? NSNumber
            let destinationNames = try FileManager.default.contentsOfDirectory(atPath: local.path)
            return mode?.intValue == 0o600 && OperationAccessFixtureIO.readRegular(output, maximum: 64) == bytes
                && OperationAccessFixtureIO.readRegular(input, maximum: 64) == bytes && destinationNames == [name]
        }.value
        try require(matches, "The local copy lost exact bytes, owner-only permissions or private staging")
        try await wait("The foreground history refresh drained") {
            browser.recoveryInspectionTask == nil && peer.recoveryInspectionTask == nil
        }
        let reader = RecoverableFileOperations(journalDirectory: history, protecting: [state])
        let inspection = try await reader.inspectExistingHistory()
        try require(inspection.records.count == 1, "Expected one checked Copy record, got \(inspection.readiness)")
        guard let record = inspection.records.first else { throw Failure.invalid }
        try require(record.id == browser.lastRecoveryRecordID && record.operation == "Copy Available Text" && record.canUndo,
            "The checked Copy record did not expose cold Undo")
        let undone = await reader.undo(recordID: record.id)
        try require(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path)
            && OperationAccessFixtureIO.readRegular(input, maximum: 64) == bytes,
            "A fresh worker could not undo just the checked local copy")

        peer.loadLocation(preservingVisibleRows: true)
        try await wait("The receiving pane refreshes after independent Undo") { !peer.isLoading && peer.rowsByURL[output] == nil }
        window.makeKeyAndOrderFront(nil)
        workspace.activate(browser)
        browser.setFileSelection([pdf]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
        try require(workspace.canPerformDividerAction(.copy), "Offer the checked file through the pane divider")
        browser.dragDrop.windowWillClose(); peer.dragDrop.windowWillClose()
        browser.dragDrop.permitsVerification = true; peer.dragDrop.permitsVerification = true
        let board = NSPasteboard.withUniqueName()
        defer {
            browser.dragDrop.endSourceForVerification()
            browser.dragDrop.permitsVerification = false; peer.dragDrop.permitsVerification = false
            board.releaseGlobally()
        }
        browser.dragDrop.selectionDidChange()
        peer.dragDrop.selectionDidChange()
        try await wait("Prepare the exact named-drive drop source") { browser.dragDrop.verificationState.readySource }
        let sequence = 7531
        guard let writer = browser.dragDrop.pasteboardWriter(for: pdf) else {
            throw UIVerification.Failure(message: "The named-drive row did not expose its prepared drag writer")
        }
        try require(board.writeObjects([writer]) && browser.dragDrop.registerSourceForVerification(sequence: sequence),
            "Bind the selected PDF to the local drag source")
        let sourceView = browser.activeFileView
        let wrongSequence = FixtureDraggingInfo(board: board, source: sourceView, sequence: sequence + 1)
        let moveOnly = FixtureDraggingInfo(board: board, source: sourceView, sequence: sequence, allowed: [.move])
        let drop = FixtureDraggingInfo(board: board, source: sourceView, sequence: sequence)
        for info in [wrongSequence, moveOnly, drop] { info.destinationWindow = window }
        try require(peer.dragDrop.validateDrop(wrongSequence, row: -1, operation: .on).isEmpty
            && peer.dragDrop.validateDrop(moveOnly, row: -1, operation: .on).isEmpty,
            "An unrelated drag or a Move-only offer gained synced Copy")
        try require(peer.dragDrop.validateDrop(drop, row: -1, operation: .on) == .copy
            && peer.dragDrop.acceptDrop(drop, row: -1, operation: .on)
            && !peer.dragDrop.acceptDrop(drop, row: -1, operation: .on),
            "Admit one checked Copy from a named-drive row to the local pane")
        try await wait("Show the available PDF copy review") { window.attachedSheet != nil }
        guard let acceptedPDF = window.attachedSheet else { throw Failure.invalid }
        let targetVisit = peer.locationVisitID, targetListing = peer.sessionID
        peer.loadLocation(preservingVisibleRows: true)
        try require(peer.sessionID != targetListing && peer.locationVisitID == targetVisit,
            "The checked local pane should refresh its listing in the same folder visit")
        window.endSheet(acceptedPDF, returnCode: .alertFirstButtonReturn)
        try await wait("The available PDF worker drains") { browser.operationTask == nil }
        guard unexpectedRefusal == nil, browser.lastOperationResult?.disposition == .succeeded,
              let pdfRecord = browser.lastRecoveryRecordID, pdfRecord != record.id else {
            throw UIVerification.Failure(message: "Available PDF copy: \(unexpectedRefusal ?? browser.status.stringValue)")
        }
        let localPDF = local.appendingPathComponent(pdf.lastPathComponent)
        try await wait("The receiving pane displays the copied PDF") {
            browser.operationTask == nil && peer.rowsByURL[localPDF] != nil
                && browser.recoveryInspectionTask == nil && peer.recoveryInspectionTask == nil
        }
        let pdfMatches = try await Task.detached {
            let mode = try FileManager.default.attributesOfItem(atPath: localPDF.path)[.posixPermissions] as? NSNumber
            let names = try FileManager.default.contentsOfDirectory(atPath: local.path)
            let rightBytes = try Data(contentsOf: localPDF) == Data(contentsOf: pdf)
            return mode?.intValue == 0o600 && rightBytes && names == [localPDF.lastPathComponent]
        }.value
        try require(pdfMatches, "The available PDF lost exact bytes, owner-only permissions or private staging")
        let access = try await reader.undoAccessRequirement(recordID: pdfRecord)
        try require(access?.directory.path.utf8.elementsEqual(local.path.utf8) == true,
            "Cold PDF Undo did not identify the exact receiving folder")
        let undonePDF = await reader.undo(recordID: pdfRecord)
        try require(undonePDF.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: localPDF.path)
            && FileManager.default.fileExists(atPath: pdf.path), "Undo changed the synced PDF or left its published copy")
    }

    static func verifyProviderCopyToLocalPane(in browser: BrowserViewController, root: URL, name: String, contents: Data,
                                                      additional: [(String, Data)] = [],
                                                      readCount: (() async -> Int)? = nil, idle: @MainActor () -> Bool) async throws {
        guard let workspace = browser.workspace else { throw Failure.invalid }
        let history = root.appendingPathComponent("provider-pane-history", isDirectory: true)
        let operations = RecoverableFileOperations(journalDirectory: history, activity: ApplicationFileActivity.beginOperation,
            receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let previous = browser.recoverableFileOperations
        browser.recoverableFileOperations = operations
        defer { browser.recoverableFileOperations = previous }
        let available = root.appendingPathComponent("local-pane-vacant", isDirectory: true)
        let occupied = root.appendingPathComponent("local-pane-occupied", isDirectory: true)
        try FileManager.default.createDirectory(at: available, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: occupied, withIntermediateDirectories: false)
        let copies = ([(name, contents)] + additional).map { (available.appendingPathComponent($0.0), $0.1) }
        let canary = occupied.appendingPathComponent(additional.last?.0 ?? name)
        let original = Data("Existing local bytes.\n".utf8)
        try original.write(to: canary, options: .withoutOverwriting)
        workspace.activate(browser, focus: false)
        try require(workspace.splitActive(at: .trailing, showing: .directory(readCount == nil ? available : occupied)), "Could not open a local pane")
        let peer = workspace.activeBrowser
        peer.permitsBackgroundVerification = true
        peer.folderAccess = FolderAccessController(stateDirectory: nil)
        peer.recoverableFileOperations = operations
        try await wait("Local pane listing") { !peer.isLoading && peer.orderingTask == nil }
        workspace.activate(browser, focus: false)
        let command = #selector(BrowserViewController.copyToOtherPane(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(command, in: menu) else { throw Failure.missingButton }
        try require(browser.validateMenuItem(item) && item.title == "Copy to Local Pane…", "The checked provider file could not copy to the local pane")
        if let readCount {
            let before = await readCount()
            try require(NSApp.sendAction(command, to: browser, from: item), "The local copy command was not dispatched")
            try await wait("Refuse occupied local name") { idle() && browser.status.stringValue == FileOperationFailure.conflict.userMessage }
            try require(await readCount() == before && OperationAccessFixtureIO.readRegular(canary, maximum: 64) == original,
                "The occupied local name allowed a provider body read or changed the original")
            browser.copyToOtherPane(nil)
            peer.navigate(to: .directory(available))
            try await wait("Reject changed local pane") { idle() && !peer.isLoading && peer.orderingTask == nil }
            try require(await readCount() == before && copies.allSatisfy { !FileManager.default.fileExists(atPath: $0.0.path) },
                "A newly visited local folder received an earlier Copy")
        }
        try require(NSApp.sendAction(command, to: browser, from: item), "The verified local pane copy was not dispatched")
        try await wait("Publish checked provider files in local pane") {
            idle() && copies.allSatisfy { FileManager.default.fileExists(atPath: $0.0.path) }
        }
        let caption = additional.isEmpty ? "Copied to the local pane." : "\(copies.count) files downloaded."
        try require(browser.status.stringValue == caption, "The local copies did not report their verified result")
        let copiesMatch = try await Task.detached {
            try copies.allSatisfy { url, expected in
                let marked = try url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false
                return marked && OperationAccessFixtureIO.readRegular(url, maximum: max(1 << 20, expected.count)) == expected
            }
        }.value
        try require(copiesMatch, "The local pane did not receive marked checked copies with exact bytes")
        await browser.recoveryInspectionTask?.value
        let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let inspection = try await cold.inspectExistingHistory()
        let records = inspection.records
        try require(records.count == copies.count && records.allSatisfy(\.canUndo),
            "Expected \(copies.count) local copy Undo records, got \(inspection.readiness) with \(records.count) records")
        for record in records {
            let undone = await cold.undo(recordID: record.id)
            try require(undone.result.disposition == .succeeded, "Cold Undo refused a checked local provider copy")
        }
        try require(copies.allSatisfy { !FileManager.default.fileExists(atPath: $0.0.path) }
            && OperationAccessFixtureIO.readRegular(canary, maximum: 64) == original,
            "Cold Undo did not remove just the published pane copy")
        try require(peer.tabs.count == 1, "The generated destination acquired another tab")
        peer.closeTab(id: peer.activeID)
        try require(workspace.browsers[peer.paneID] == nil, "Closing the generated destination did not retire its pane")
        workspace.activate(browser, focus: false)
    }

    static func verifyProviderLocalDraft(in browser: BrowserViewController, root: URL, contents: Data,
                                                 idle: @MainActor () -> Bool) async throws {
        let editors = ApplicationLocalTextEditors.shared
        let output = root.appendingPathComponent("Generated Provider Draft.txt")
        let state = root.appendingPathComponent("state", isDirectory: true)
        let previousEngine = browser.recoverableFileOperations
        browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: state.appendingPathComponent("history"),
            protecting: [state], activity: ApplicationFileActivity.beginOperation)
        var choices = 0
        editors.previewCopyDestinationForVerification = { _, _ in
            choices += 1
            return .init(directory: root, name: output.lastPathComponent, access: FileAccessLifetimes(leases: []))
        }
        defer {
            editors.previewCopyDestinationForVerification = nil
            browser.recoverableFileOperations = previousEngine
        }
        browser.focusBrowserContent()
        let action = #selector(BrowserViewController.editTextInTraverse(_:))
        let menu = BrowserMenus.menu(.file, target: browser)
        guard let item = BrowserMenus.commandItem(action, in: menu) else { throw Failure.invalid }
        try require(browser.validateMenuItem(item) && item.title == "Edit a Local Copy…"
            && NSApp.sendAction(action, to: browser, from: item), "File menu did not dispatch the selected provider draft")
        try await wait("Provider local draft") { idle() }
        try require(choices == 1, "The provider draft did not reach the selected local destination")
        try require(browser.status.stringValue.contains("Saved a local copy."),
            "The local draft did not complete: \(browser.status.stringValue)")
        let saved = try await Task.detached { try Data(contentsOf: output) }.value
        try require(saved == contents, "The provider draft did not contain the checked snapshot bytes")
    }

    static func require(_ value:Bool,_ message:String)throws { if !value { throw UIVerification.Failure(message:message) } }
    static func wait(_ stage: String = "Generated access UI", _ condition: @MainActor () async -> Bool) async throws {
        let end=ProcessInfo.processInfo.systemUptime+8
        while !(await condition()) {
            try require(ProcessInfo.processInfo.systemUptime < end, stage + " did not finish before the deadline")
            try await Task.sleep(for:.milliseconds(10))
        }
    }
    enum Failure:Error { case invalid,missingButton,missingSheet }
}
/// Generated native review: prove lease ownership without requesting real grants.
@MainActor enum RecoveryAccessQualification {
    @MainActor private final class Hold {
        var pending: CheckedContinuation<Void, Never>?
        func wait() async { await withCheckedContinuation { pending = $0 } }
        func release() { pending?.resume(); pending = nil }
    }
    static func run() async {
        var owner: BrowserWindowController?
        let hold = Hold()
        do {
            guard let text = ProcessInfo.processInfo.environment["MAC_EXPLORER_TEST_ROOT"] else { throw Failure.invalid }
            let root = URL(fileURLWithPath: text)
            let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            guard root.deletingLastPathComponent() == repo.appendingPathComponent(".build/traverse-release"),
                  root.resolvingSymlinksInPath() == root,
                  UUID(uuidString: root.lastPathComponent)?.uuidString == root.lastPathComponent else { throw Failure.invalid }
            let fixture = root.appendingPathComponent("source"), source = fixture.appendingPathComponent("Source/Generated.txt")
            let destination = fixture.appendingPathComponent("Destination")
            let engine = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("state/operations"))
            let plan = try await engine.prepareTransfer(sources: [source], destinationDirectory: destination, move: false)
            let copied = await engine.perform(plan, resolutions: [:])
            guard copied.result.disposition == .succeeded, let id = copied.recordID else { throw Failure.invalid }
            let undone = await engine.undo(recordID: id)
            try require(undone.result.disposition == .succeeded, "Generated Copy/Undo preparation failed")
            let backend = RecoveryScopeProbe(root: fixture)
            let settings = BrowserSettings(persist: false)
            settings.autoRefreshFolders = false; settings.reviewsRecoveryAtStartup = false; settings.motion.mode = .off
            let controller = BrowserWindowController(settings: settings); owner = controller
            let browser = controller.browser
            browser.permitsBackgroundVerification = true
            browser.folderAccess = FolderAccessController(stateDirectory: nil, backend: backend)
            browser.recoverableFileOperations = engine
            controller.window?.setFrameOrigin(.init(x: -12000, y: -12000))
            controller.beginBrowsing(); browser.navigate(to: .computer)
            try await wait { !browser.isLoading && browser.orderingTask == nil }
            guard let selected = await browser.folderAccess.acceptChosenFolder(fixture) else { throw Failure.invalid }
            selected.lease.close()
            try require(backend.active == 0, "Grant selection retained an unrelated browsing lease")
            let passiveStarts = backend.starts
            browser.showOperationRecovery(nil)
            await browser.recoveryInspectionTask?.value
            browser.inspectRecoveryRetention(id)
            try require(backend.starts == passiveStarts && browser.retentionInspectionTask == nil
                && browser.recoveryWindow?.selectedRecordID == id,
                "Showing History with storage collapsed started a file inspection")
            browser.recoveryWindow?.showStorageDetailsForVerification(true)
            await browser.retentionInspectionTask?.value
            let first = browser.retentionRecords.first(where: { $0.id == id })
            try require(first?.areas.count == 1 && first?.areas.allSatisfy(\.verified) == true
                        && first?.canCleanup == true && first?.logicalBytes.map({ $0 >= 44 }) == true,
                        "Selected backup did not verify from This Mac")
            browser.beforeRetentionInspectionForVerification = { await hold.wait() }
            let initialStarts = backend.starts
            browser.inspectRecoveryRetention(id)
            let collapsed = browser.retentionInspectionTask
            try await wait { hold.pending != nil }
            try require(backend.active == 1 && backend.starts == initialStarts + 1, "Storage inspection lacked its exact saved root")
            browser.recoveryWindow?.showStorageDetailsForVerification(false)
            try require(backend.active == 1, "Collapsing storage released access before its work drained")
            hold.release(); await collapsed?.value
            try require(backend.active == 0 && browser.retentionInspectionTask == nil
                && browser.retentionRecords.allSatisfy { $0.id != id }, "Collapsed storage published a late inspection")
            let restarted = backend.starts
            browser.recoveryWindow?.showStorageDetailsForVerification(true)
            browser.inspectRecoveryRetention(id)
            let blocked = browser.retentionInspectionTask
            try await wait { hold.pending != nil }
            try require(backend.active == 1 && backend.starts == restarted + 1,
                        "Selected verification did not retain exactly its remembered root")
            browser.recoveryWindow?.close()
            try require(backend.active == 1, "Closing review released access before its work drained")
            hold.release(); await blocked?.value
            try require(backend.active == 0 && browser.retentionRecords.allSatisfy { $0.id != id },
                        "Closed review published stale verification or leaked its lease")
            browser.beforeRetentionInspectionForVerification = nil
            let closedStarts = backend.starts
            browser.inspectOperationRecovery(); await browser.recoveryInspectionTask?.value
            try require(backend.starts == closedStarts, "Closed history refresh read historical file trees")
            browser.showOperationRecovery(nil)
            await browser.recoveryInspectionTask?.value
            try require(backend.starts == closedStarts && browser.retentionInspectionTask == nil,
                "Reopening History expanded the old storage scope")
            browser.recoveryWindow?.showStorageDetailsForVerification(true)
            await browser.retentionInspectionTask?.value
            try require(browser.retentionRecords.first(where: { $0.id == id })?.areas.allSatisfy(\.verified) == true
                        && backend.active == 0, "Reopened selected verification failed or retained access")
            browser.beforeRetentionInspectionForVerification = { await hold.wait() }
            browser.inspectRecoveryRetention(id)
            let changedSelection = browser.retentionInspectionTask
            try await wait { hold.pending != nil }
            browser.recoveryWindow?.showRequestedRecordUnavailable("Generated selection change")
            hold.release(); await changedSelection?.value
            try require(browser.retentionRecords.allSatisfy { $0.id != id } && backend.active == 0,
                        "Changed selection published stale verification")
            browser.recoveryWindow?.selectKnownRecordForVerification(id)
            browser.inspectRecoveryRetention(id)
            let stale = browser.retentionInspectionTask
            try await wait { hold.pending != nil }
            browser.recoverableFileOperations = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("unused-history"))
            hold.release(); await stale?.value
            try require(browser.retentionRecords.allSatisfy { $0.id != id } && backend.active == 0,
                        "Changed engine published stale verification")
            controller.suspendBrowsing(); controller.window?.close(); owner = nil
            try await wait { ApplicationFileActivity.gate.activeCount == 0 }
            let report: [String: Any] = ["passed": true, "checks": ["This Mac selected-backup verification uses remembered root",
                "Opening History with storage collapsed acquires no file scope",
                "One selected root, no whole-history access", "Collapsing retains access through drain and rejects late results",
                "Close retains access through drain and rejects late results",
                "Closed metadata refresh acquires no file roots",
                "Reopen verifies again", "Changed selection rejects stale completion", "Changed engine rejects stale completion"],
                "scopeStarts": backend.starts, "remainingScopes": backend.active, "realOSGrants": 0,
                "personalMutations": 0, "activityCount": ApplicationFileActivity.gate.activeCount]
            try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                .write(to: root.appendingPathComponent("result.json"), options: .withoutOverwriting)
        } catch {
            hold.release(); owner?.suspendBrowsing(); owner?.window?.close()
            if let text = ProcessInfo.processInfo.environment["MAC_EXPLORER_TEST_ROOT"] {
                try? JSONSerialization.data(withJSONObject: ["passed": false, "failure": String(describing: error)])
                    .write(to: URL(fileURLWithPath: text).appendingPathComponent("result.json"), options: .withoutOverwriting)
            }
        }
        NSApplication.shared.terminate(nil)
    }
    private static func require(_ value: Bool, _ message: String) throws {
        if !value { throw UIVerification.Failure(message: message) }
    }
    private static func wait(_ condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        while !condition() {
            try require(ProcessInfo.processInfo.systemUptime < deadline, "Selected recovery control deadline")
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    private enum Failure: Error { case invalid }
}

private final class RecoveryScopeProbe: FolderAccessBackend, @unchecked Sendable {
    let root: URL
    private let lock = NSLock()
    private var current = 0, count = 0
    init(root: URL) { self.root = root }
    var active: Int { lock.withLock { current } }
    var starts: Int { lock.withLock { count } }
    func startAccess(to url: URL) -> Bool {
        guard url == root else { return false }
        lock.withLock { current += 1; count += 1 }; return true
    }
    func stopAccess(to url: URL) { lock.withLock { current -= 1 } }
    func bookmark(for url: URL) throws -> Data { throw CocoaError(.fileReadUnsupportedScheme) }
    func resolve(_ bookmark: Data) throws -> FolderBookmarkResolution { throw CocoaError(.fileReadUnsupportedScheme) }
}
#endif

#if TRAVERSE_SFTP_EDITOR_QA
import AppKit
import CoreServices
import CryptoKit
import Darwin
import ExplorerCore
@_spi(ArchiveProduction) @_spi(Qualification) import FileOperations
import Foundation
@_spi(ArchiveProduction) @_spi(Qualification) import LocalStorage

/// A separate, counted signed visit through actual Launch Services folder
/// delivery. The generated fixture and every receipt stay outside the old
/// signed21 ZIP case; this route never grants access by constructing a URL.
@MainActor enum OperationAccessRecoverySignedVerification {
    nonisolated private static let body = Data("Generated cold Undo access.\n".utf8)
    nonisolated private static let leaf = "Received.txt"
    nonisolated private static let archiveName = "Access.zip"
    nonisolated private static let receiptFormat = "zip-one-file-access-v1"
    private enum Refusal: Error { case invalid }

    private struct Receipt: Codable, Sendable {
        let format: String
        let phase: String
        let fixtureID: String
        let recordID: String?
        let archiveSHA256: String?
        let inputSHA256: String?
        let catalog: GeneratedPublicCatalogObservation?
        let outputLeaf: String?
        let pid: Int32
        init(_ phase: String, fixtureID: String, recordID: UUID? = nil,
             archiveSHA256: String? = nil, format: String = receiptFormat, inputSHA256: String? = nil,
             catalog: GeneratedPublicCatalogObservation? = nil, outputLeaf: String? = nil) {
            self.format = format; self.phase = phase; self.fixtureID = fixtureID
            self.recordID = recordID?.uuidString; self.archiveSHA256 = archiveSHA256
            self.inputSHA256 = inputSHA256; self.catalog = catalog; self.outputLeaf = outputLeaf; pid = getpid()
        }
    }

    /// The files are private, exclusive and small. An interrupted attempt is
    /// retained and makes a later automatic retry refuse before any mutation.
    private struct ReceiptStore: Sendable {
        let directory: URL
        let format: String
        init(directory: URL, format: String = receiptFormat) { self.directory = directory; self.format = format }
        private func openedDirectory() throws -> Int32 {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { throw Refusal.invalid }
            var facts = stat()
            guard fstat(fd, &facts) == 0, facts.st_mode & S_IFMT == S_IFDIR,
                  facts.st_uid == geteuid(), facts.st_mode & 0o077 == 0 else {
                close(fd); throw Refusal.invalid
            }
            return fd
        }
        func read(_ name: String) async throws -> Receipt? {
            try await Task.detached { [self] in
                let parent = try openedDirectory(); defer { close(parent) }
                let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                if fd < 0 && errno == ENOENT { return nil }
                guard fd >= 0 else { throw Refusal.invalid }
                defer { close(fd) }
                var before = stat(), after = stat()
                guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
                      before.st_uid == geteuid(), before.st_mode & 0o077 == 0,
                      before.st_nlink == 1, (1...4096).contains(before.st_size) else { throw Refusal.invalid }
                let count = Int(before.st_size)
                var bytes = [UInt8](repeating: 0, count: count), offset = 0
                while offset < count {
                    let readCount = bytes.withUnsafeMutableBytes { raw in
                        Darwin.read(fd, raw.baseAddress!.advanced(by: offset), count - offset)
                    }
                    guard readCount > 0 else { throw Refusal.invalid }
                    offset += readCount
                }
                guard fstat(fd, &after) == 0, before.st_dev == after.st_dev,
                      before.st_ino == after.st_ino, before.st_size == after.st_size,
                      before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
                      before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else { throw Refusal.invalid }
                let value = try JSONDecoder().decode(Receipt.self, from: Data(bytes))
                guard value.format == format else { throw Refusal.invalid }
                return value
            }.value
        }
        func write(_ name: String, _ value: Receipt) async throws {
            guard value.format == format else { throw Refusal.invalid }
            try await Task.detached { [self] in
                let parent = try openedDirectory(); defer { close(parent) }
                let data = try JSONEncoder().encode(value)
                guard data.count <= 4096 else { throw Refusal.invalid }
                let fd = openat(parent, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw Refusal.invalid }
                defer { close(fd) }
                let complete = data.withUnsafeBytes { raw -> Bool in
                    guard let base = raw.baseAddress else { return false }
                    var offset = 0
                    while offset < raw.count {
                        let count = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                        guard count > 0 else { return false }
                        offset += count
                    }
                    return true
                }
                guard complete, fsync(fd) == 0, fsync(parent) == 0 else { throw Refusal.invalid }
            }.value
        }
    }

    nonisolated private static var repository: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }
    nonisolated private static func fixtureRoot(_ id: String) throws -> URL {
        guard let uuid = UUID(uuidString: id), uuid.uuidString == id else { throw Refusal.invalid }
        return repository.appendingPathComponent(".build/traverse-development", isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
    }
    nonisolated private static func sameFolder(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.isFileURL && rhs.isFileURL && lhs.standardizedFileURL.pathComponents == rhs.standardizedFileURL.pathComponents
    }
    nonisolated private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    nonisolated private static func readGeneratedRegular(_ url: URL, maximum: Int) throws -> Data {
        guard let bytes = OperationAccessFixtureIO.readRegular(url, maximum: maximum) else { throw Refusal.invalid }
        return bytes
    }
    nonisolated private static func require(_ condition: Bool) throws {
        if !condition { throw Refusal.invalid }
    }
    private static func wait(seconds: Double, until condition: @MainActor () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while !condition() {
            try require(ProcessInfo.processInfo.systemUptime < deadline && !Task.isCancelled)
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private static func validateFixture(_ root: URL, expecting expectedSHA: String? = nil,
        archiveLeaf: String = archiveName, hashKey: String = "archiveSHA256",
        action: String = "operation-access-recovery",
        retaining access: FileAccessLifetimes) async throws -> String {
        try await Task.detached { [access] in
            defer { withExtendedLifetime(access) {} }
            let id = root.lastPathComponent
            guard (try? fixtureRoot(id)).map({ sameFolder(root, $0) }) == true,
                  sameFolder(root.resolvingSymlinksInPath(), root) else { throw Refusal.invalid }
            let markerURL = root.appendingPathComponent("reservation.json")
            let source = root.appendingPathComponent("source", isDirectory: true)
            let archive = source.appendingPathComponent(archiveLeaf)
            let destination = source.appendingPathComponent("Destination", isDirectory: true)
            var rootFacts = stat(), sourceFacts = stat(), markerFacts = stat(), archiveFacts = stat(), destinationFacts = stat()
            guard lstat(root.path, &rootFacts) == 0, rootFacts.st_mode & S_IFMT == S_IFDIR,
                  lstat(source.path, &sourceFacts) == 0, sourceFacts.st_mode & S_IFMT == S_IFDIR,
                  lstat(destination.path, &destinationFacts) == 0,
                  destinationFacts.st_mode & S_IFMT == S_IFDIR,
                  lstat(markerURL.path, &markerFacts) == 0, markerFacts.st_mode & S_IFMT == S_IFREG,
                  markerFacts.st_size <= 4096, markerFacts.st_nlink == 1,
                  lstat(archive.path, &archiveFacts) == 0, archiveFacts.st_mode & S_IFMT == S_IFREG,
                  archiveFacts.st_size <= 1 << 20, archiveFacts.st_nlink == 1,
                  [rootFacts, sourceFacts, destinationFacts, markerFacts, archiveFacts].allSatisfy({ $0.st_uid == geteuid() }) else {
                throw Refusal.invalid
            }
            let marker = try JSONSerialization.jsonObject(with: readGeneratedRegular(markerURL,
                maximum: 4096)) as? [String: String]
            let claimed = marker?[hashKey] ?? ""
            guard marker?["packet"] == "traverse-development-v1",
                  marker?["action"] == action,
                  claimed.utf8.count == 64,
                  claimed.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }),
                  expectedSHA == nil || claimed == expectedSHA else { throw Refusal.invalid }
            let bytes = try readGeneratedRegular(archive, maximum: 1 << 20)
            guard digest(bytes) == claimed,
                  try archive.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false else {
                throw Refusal.invalid
            }
            return claimed
        }.value
    }

    private static func verifyPublished(_ output: URL, archive: URL, archiveSHA: String,
        retaining access: FileAccessLifetimes) async throws {
        try await Task.detached { [access] in
            defer { withExtendedLifetime(access) {} }
            guard try readGeneratedRegular(output, maximum: body.count) == body,
                  try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false,
                  digest(try readGeneratedRegular(archive, maximum: 1 << 20)) == archiveSHA else { throw Refusal.invalid }
        }.value
    }

    static func run(controller: BrowserWindowController, incoming: IncomingFolderOpening) async {
        var stage = "admission", phase = "unknown"
        do {
            try require(GeneratedSandboxReview.zipOneFileAccessAdmitted)
            guard let state = AppStorageLocations.stateDirectory else { throw Refusal.invalid }
            let store = ReceiptStore(directory: state.appendingPathComponent("zip-one-file-access-qa", isDirectory: true))
            let warmReceipt = try await store.read("warm.json")
            if let warmReceipt {
                phase = "cold"
                stage = "coldAdmission"
                try await cold(controller: controller, incoming: incoming, store: store, warm: warmReceipt,
                    stage: &stage)
                stage = "coldUndone"
            } else {
                phase = "warm"
                stage = "warmAdmission"
                try require(try await store.read("warm-attempt.json") == nil)
                try await warm(controller: controller, incoming: incoming, store: store,
                    stage: &stage)
                stage = "warmCommitted"
            }
            fputs("TRAVERSE_ZIP_ACCESS phase=\(phase) stage=\(stage) result=appChecksSatisfied pid=\(getpid())\n", stderr)
        } catch {
            // Fail closed. Diagnostics contain only fixed stage tokens; the
            // generated paths, archive body and private OS marks stay private.
            fputs("TRAVERSE_ZIP_ACCESS phase=\(phase) stage=\(stage) result=refused pid=\(getpid())\n", stderr)
        }
        NSApplication.shared.terminate(nil)
    }

    private static func warm(controller: BrowserWindowController, incoming: IncomingFolderOpening,
        store: ReceiptStore, stage: inout String) async throws {
        let browser = controller.browser
        stage = "awaitNativeOpen"
        try await wait(seconds: 20) { incoming.openedCount == 1 && browser.location.directoryURL != nil }
        guard let root = browser.location.directoryURL,
              let engine = browser.recoverableFileOperations else { throw Refusal.invalid }
        let access = await browser.accessLifetime(for: [root])
        defer { withExtendedLifetime(access) {} }
        try require(access.leases.count == 1 && sameFolder(access.leases[0].url, root)
            && browser.folderAccess.selectedRootCovering(root).map({ sameFolder($0, root) }) == true)
        stage = "fixture"
        let archiveSHA = try await validateFixture(root, retaining: access)
        let fixtureID = root.lastPathComponent
        let archive = root.appendingPathComponent("source", isDirectory: true).appendingPathComponent(archiveName)
        let destination = root.appendingPathComponent("source/Destination", isDirectory: true)
        let output = destination.appendingPathComponent(leaf)
        let reader = ZIPArchiveReader(activity: ApplicationFileActivity.gate)
        let session = try await reader.open(archive, retaining: access)
        let selected: ZIPRootExportSelection
        do {
            let page = try await session.page(in: session.root)
            try require(page.items.count == 1 && page.items[0].kind == .file && page.items[0].name == leaf)
            let previewSelection = try await session.selectionForTextPreview(page.items[0].id)
            let preview = try await reader.previewText(previewSelection, retaining: access)
            try require(Data(preview.text.utf8) == body)
            let roots = try await session.rootsForExport([page.items[0].id])
            guard roots.count == 1, let root = roots.first else { throw Refusal.invalid }
            selected = root
            await session.close()
        } catch {
            await session.close(); throw error
        }
        let observation = try await engine.checkReceivedFileDestination(parent: destination, name: leaf)
        let bound = ArchiveExtractionDestination(directory: destination, observation: observation,
            access: await browser.accessLifetime(for: [destination]))
        try require(bound.matchesObservedDirectory && bound.access.leases.count == 1)
        let model = ArchiveExtractionModel(source: archive, browser: browser, engine: engine,
            zipRoot: selected, destination: bound)
        stage = "warmAttempt"
        try await store.write("warm-attempt.json", Receipt("warmAttempt", fixtureID: fixtureID,
            archiveSHA256: archiveSHA))
        do {
            model.requestPreview()
            try await wait(seconds: 15) { model.canExtract }
            stage = "extract"
            model.extract()
            try require(model.isRunning && browser.operationTask != nil)
            await browser.operationTask?.value
            guard let result = model.outcome, result.result.disposition == .succeeded,
                  let recordID = result.recordID,
                  result.result.items.first?.destination.map({ sameFolder($0, output) }) == true else {
                throw Refusal.invalid
            }
            await model.closeAndDrain()
            stage = "warmVerify"
            try await verifyPublished(output, archive: archive, archiveSHA: archiveSHA, retaining: access)
            let history = try await engine.inspectExistingHistory()
            try require(history.records.contains { $0.id == recordID && $0.operation == "Extract ZIP"
                && $0.state == "committed" && $0.canUndo })
            let requirement = try await engine.undoAccessRequirement(recordID: recordID)
            try require(requirement.map({ sameFolder($0.directory, destination) }) == true)
            try await store.write("warm.json", Receipt("warmCommitted", fixtureID: fixtureID,
                recordID: recordID, archiveSHA256: archiveSHA))
        } catch {
            await model.closeAndDrain(); throw error
        }
    }

    private static func cold(controller: BrowserWindowController, incoming: IncomingFolderOpening,
        store: ReceiptStore, warm: Receipt, stage: inout String) async throws {
        try require(warm.phase == "warmCommitted" && warm.format == receiptFormat)
        guard let idText = warm.recordID, let recordID = UUID(uuidString: idText),
              let archiveSHA = warm.archiveSHA256,
              archiveSHA.utf8.count == 64 else { throw Refusal.invalid }
        let root = try fixtureRoot(warm.fixtureID)
        let archive = root.appendingPathComponent("source", isDirectory: true).appendingPathComponent(archiveName)
        let destination = root.appendingPathComponent("source/Destination", isDirectory: true)
        let output = destination.appendingPathComponent(leaf)
        let browser = controller.browser
        // Let the ordinary workspace finish restoration before replacing its
        // access owner. A still-running startup must not reintroduce a grant.
        await controller.workspace.startupTask?.value
        try require(controller.workspace.sessionReady && controller.workspace.browsers.count == 1
            && controller.workspace.activeBrowser === browser)
        guard let engine = browser.recoverableFileOperations,
              TraverseAccessPolicy.requiresFolderSelection else { throw Refusal.invalid }
        // A transient controller deliberately removes any earlier remembered
        // grant from this generated browser only. Saved references stay on disk.
        browser.folderAccess = FolderAccessController(stateDirectory: nil)
        try require(incoming.openedCount == 0 && !browser.folderAccess.hasSelectedAccess(to: destination))
        try require(try await store.read("cold-attempt.json") == nil)
        let initial = try await engine.inspectExistingHistory()
        guard let record = initial.records.first(where: { $0.id == recordID }),
              record.operation == "Extract ZIP", record.state == "committed", record.canUndo,
              let requirement = try await engine.undoAccessRequirement(recordID: recordID),
              sameFolder(requirement.directory, destination) else { throw Refusal.invalid }
        stage = "coldAttempt"
        try await store.write("cold-attempt.json", Receipt("coldAttempt", fixtureID: warm.fixtureID,
            recordID: recordID, archiveSHA256: archiveSHA))
        var refused: RecoverableOperationResult?
        browser.startRecoveryOperation(record, rollback: false, presentsResult: false) { refused = $0 }
        stage = "nativePanel"
        try await wait(seconds: 12) { controller.window?.attachedSheet is NSOpenPanel }
        guard let panel = controller.window?.attachedSheet as? NSOpenPanel else { throw Refusal.invalid }
        try require(browser.folderAccess.pendingUndoDirectoryForQualification
            .map({ sameFolder($0, destination) }) == true
            && panel.canChooseDirectories && !panel.canChooseFiles
            && !browser.folderAccess.hasSelectedAccess(to: destination))
        browser.folderAccess.invalidatePendingRequests()
        try await wait(seconds: 12) { refused != nil && browser.operationPreparationTask == nil }
        try require(refused?.result.items.first?.status == .cancelled && browser.operationTask == nil
            && browser.operationCoordinator.activeOwner == nil
            && browser.operationCoordinator.preparationOwner == nil)
        let afterCancel = try await engine.inspectExistingHistory()
        try require(afterCancel.records.contains { $0.id == recordID && $0.state == "committed" && $0.canUndo })
        let renewed = try await engine.undoAccessRequirement(recordID: recordID)
        try require(renewed == requirement && incoming.openedCount == 0)
        try await store.write("cold-cancel.json", Receipt("nativePanelCancelled", fixtureID: warm.fixtureID,
            recordID: recordID, archiveSHA256: archiveSHA))
        fputs("TRAVERSE_ZIP_ACCESS phase=cold stage=awaitingOSRegrant pid=\(getpid())\n", stderr)
        stage = "awaitOSRegrant"
        try await wait(seconds: 45) { incoming.openedCount == 1 && browser.folderAccess.hasSelectedAccess(to: destination) }
        guard let opened = browser.location.directoryURL, sameFolder(opened, root) else { throw Refusal.invalid }
        let access = await browser.accessLifetime(for: [destination])
        defer { withExtendedLifetime(access) {} }
        try require(access.leases.count == 1 && sameFolder(access.leases[0].url, root)
            && browser.folderAccess.selectedRootCovering(destination).map({ sameFolder($0, root) }) == true)
        stage = "regrantVerify"
        _ = try await validateFixture(root, expecting: archiveSHA, retaining: access)
        try await verifyPublished(output, archive: archive, archiveSHA: archiveSHA, retaining: access)
        let current = try await engine.inspectExistingHistory()
        guard let fresh = current.records.first(where: { $0.id == recordID }),
              fresh.state == "committed", fresh.canUndo else { throw Refusal.invalid }
        let finalRequirement = try await engine.undoAccessRequirement(recordID: recordID)
        try require(finalRequirement == requirement)
        var undone: RecoverableOperationResult?
        stage = "undo"
        browser.startRecoveryOperation(fresh, rollback: false, presentsResult: false) { undone = $0 }
        try await wait(seconds: 30) { undone != nil || controller.window?.attachedSheet != nil }
        if controller.window?.attachedSheet != nil {
            browser.folderAccess.invalidatePendingRequests(); throw Refusal.invalid
        }
        try require(undone?.result.disposition == .succeeded)
        await browser.operationTask?.value
        let final = try await engine.inspectExistingHistory()
        try require(final.records.contains { $0.id == recordID && $0.state == "undone" && !$0.canUndo })
        try await Task.detached { [access] in
            defer { withExtendedLifetime(access) {} }
            guard !FileManager.default.fileExists(atPath: output.path),
                  digest(try readGeneratedRegular(archive, maximum: 1 << 20)) == archiveSHA else { throw Refusal.invalid }
        }.value
        try await store.write("cold.json", Receipt("coldUndone", fixtureID: warm.fixtureID,
            recordID: recordID, archiveSHA256: archiveSHA))
    }
}


/// The same signed access owner covers concrete ZIP/TAR file/tree jobs. One
/// actual OS grant and one cold regrant replace repeated per-format choosers.
@MainActor private extension OperationAccessRecoverySignedVerification {
    nonisolated static let archiveReceiptFormat = "archive-public-access-v1"
    nonisolated static let childBody = Data("Generated tree child.\n".utf8)
    enum ArchiveJob: String, CaseIterable, Sendable {
        case zipTree, zipFile, zipCode, tarTree, tarFile, tarCode, compressedTree, compressedFile, compressedCode
        var isTree: Bool { self == .zipTree || self == .tarTree || self == .compressedTree }
        var isZIP: Bool { self == .zipTree || self == .zipFile || self == .zipCode }
        var compressed: Bool { self == .compressedTree || self == .compressedFile || self == .compressedCode }
        var isCode: Bool { self == .zipCode || self == .tarCode || self == .compressedCode }
        var entryName: String { isCode ? "InertCode" : leaf }
        var sourceName: String { isZIP ? "Access.zip" : compressed ? "Access.tar.gz" : "Access.tar" }
        var hashKey: String { isZIP ? "archiveSHA256" : compressed ? "compressedSHA256" : "tarSHA256" }
        var outputName: String { rawValue + (isTree ? "" : isCode ? "-NeverRun" : ".txt") }
        var operation: String { isZIP ? "Extract ZIP" : "Extract TAR" }
        var version: Int { isTree ? 16 : isZIP ? 15 : 17 }
        var purpose: String { isTree ? isZIP ? "zipTree" : "tarTree" : isZIP ? "zipFile" : "tarFile" }
    }
    private static func archiveReceipt(_ phase: String, root: URL, record: UUID? = nil, sha: String? = nil,
        catalog: GeneratedPublicCatalogObservation? = nil, outputLeaf: String? = nil) -> Receipt {
        Receipt(phase, fixtureID: root.lastPathComponent, recordID: record, archiveSHA256: sha,
            format: archiveReceiptFormat, catalog: catalog, outputLeaf: outputLeaf)
    }
    private static func clipboardOutputLeaf(_ job: ArchiveJob, receipt: Receipt) throws -> String {
        guard let name = receipt.outputLeaf else { return job.outputName }
        try require(job == .compressedFile && name == leaf)
        return name
    }
    static func archiveFixture(_ root: URL, job: ArchiveJob, expected: String? = nil,
        access: FileAccessLifetimes) async throws -> String {
        try await validateFixture(root, expecting: expected, archiveLeaf: job.sourceName,
            hashKey: job.hashKey, action: "archive-public-completion", retaining: access)
    }
    static func verifyArchiveOutput(_ output: URL, job: ArchiveJob, root: URL, access: FileAccessLifetimes) async throws {
        try await Task.detached { [access] in
            defer { withExtendedLifetime(access) {} }
            let code: Data
            if job.isTree || job.isCode {
                code = try readGeneratedRegular(root.appendingPathComponent("source/InertCode"), maximum: 16_880)
                guard code.count == 16_880,
                      digest(code) == "fe5ac89a4e3d903399c4b585b85bd9e458b1530144a25713cde88e037c53d6ae" else {
                    throw Refusal.invalid
                }
            } else { code = Data() }
            let files = job.isTree ? [output.appendingPathComponent(leaf): body,
                output.appendingPathComponent("Folder/Child.txt"): childBody,
                output.appendingPathComponent("InertCode"): code] : [output: job.isCode ? code : body]
            let directories = job.isTree ? [output, output.appendingPathComponent("Folder"),
                output.appendingPathComponent("Folder/Empty")] : []
            for directory in directories {
                var facts = stat()
                guard lstat(directory.path, &facts) == 0, facts.st_mode & S_IFMT == S_IFDIR,
                      facts.st_mode & 0o7777 == 0o755, facts.st_uid == geteuid(),
                      try directory.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false else {
                    throw Refusal.invalid
                }
            }
            if job.isTree {
                guard Set(try FileManager.default.contentsOfDirectory(atPath: output.path)) == [leaf, "Folder", "InertCode"],
                      Set(try FileManager.default.contentsOfDirectory(atPath: output.appendingPathComponent("Folder").path)) == ["Child.txt", "Empty"],
                      try FileManager.default.contentsOfDirectory(atPath: output.appendingPathComponent("Folder/Empty").path).isEmpty else {
                    throw Refusal.invalid
                }
            }
            for (file, expected) in files {
                var facts = stat()
                guard lstat(file.path, &facts) == 0, facts.st_mode & 0o7777 == 0o644,
                      try readGeneratedRegular(file, maximum: expected.count) == expected,
                      try file.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false else {
                    throw Refusal.invalid
                }
            }
        }.value
    }
    static func archiveModel(_ job: ArchiveJob, root: URL, browser: BrowserViewController,
        engine: RecoverableFileOperations, access: FileAccessLifetimes,
        stage: inout String) async throws -> ArchiveExtractionModel {
        let source = root.appendingPathComponent("source").appendingPathComponent(job.sourceName)
        let parent = root.appendingPathComponent("source/Destination", isDirectory: true)
        stage = "destination-" + job.rawValue
        let observation = job.isTree
            ? try await engine.checkReceivedDirectoryDestination(parent: parent, name: job.outputName)
            : try await engine.checkReceivedFileDestination(parent: parent, name: job.outputName)
        let destination = ArchiveExtractionDestination(directory: parent, observation: observation,
            access: await browser.accessLifetime(for: [parent]))
        try require(destination.matchesObservedDirectory && destination.access.leases.count == 1)
        var zip: ZIPRootExportSelection?, tar: TARExtractionSelection?
        if job.isZIP && !job.isTree {
            stage = "catalog-" + job.rawValue
            let session = try await ZIPArchiveReader(activity: ApplicationFileActivity.gate).open(source, retaining: access)
            do {
                let page = try await session.page(in: session.root)
                guard let file = page.items.first(where: { $0.name == job.entryName && $0.kind == .file }) else { throw Refusal.invalid }
                let roots = try await session.rootsForExport([file.id])
                guard roots.count == 1 else { throw Refusal.invalid }; zip = roots[0]
                await session.close()
            } catch { await session.close(); throw error }
        } else if !job.isZIP {
            let reader: TARArchiveReader
            if job.compressed {
                reader = ApplicationCompressedArchives.shared.reader(excluding: ApplicationOperationCoordinator.shared.protectedStorageLocations)
                stage = "cache-" + job.rawValue
                try await ApplicationCompressedArchives.shared.prepareStorage()
            } else { reader = TARArchiveReader(activity: ApplicationFileActivity.gate) }
            stage = "catalog-" + job.rawValue
            let session = job.compressed ? try await reader.prepareCompressed(source, retaining: access,
                publicQuarantineSource: true, progress: { progress in
                let phase: String
                switch progress.phase {
                case .checkingSource: phase = "checkingSource"
                case .preparingStorage: phase = "preparingStorage"
                case .checkingOrphans: phase = "checkingOrphans"
                case .checkingSpace: phase = "checkingSpace"
                case .checkingRoot: phase = "checkingRoot"
                case .decoding: phase = "decoding"
                case .validating: phase = "validating"
                case .cataloging: phase = "cataloging"
                }
                fputs("TRAVERSE_ARCHIVE_PREPARATION job=\(job.rawValue) phase=\(phase)\n", stderr)
            })
                : try await reader.open(source, retaining: access)
            do {
                stage = "selection-" + job.rawValue
                if job.isTree { tar = try await session.selectionForWholeExtraction() }
                else {
                    let page = try await session.page(in: session.root)
                    guard let file = page.items.first(where: { $0.name == job.entryName && $0.kind == .file }) else { throw Refusal.invalid }
                    tar = try await session.selectionForExtraction([file.id])
                }
                await session.close()
            } catch { await session.close(); throw error }
        }
        stage = "model-" + job.rawValue
        let model = ArchiveExtractionModel(source: source, browser: browser, engine: engine,
            tarMembers: tar, zipRoot: zip, destination: destination)
        model.name = job.outputName
        return model
    }
    private static func warmArchives(controller: BrowserWindowController, incoming: IncomingFolderOpening,
        store: ReceiptStore, continuing: Bool = false, diagnosisOnly: Bool = false, repairing: Bool = false,
        stage: inout String) async throws {
        let browser = controller.browser
        stage = "awaitNativeOpen"
        try await wait(seconds: 20) { incoming.openedCount == 1 && browser.location.directoryURL != nil }
        guard let root = browser.location.directoryURL, let engine = browser.recoverableFileOperations else { throw Refusal.invalid }
        let access = await browser.accessLifetime(for: [root])
        defer { withExtendedLifetime(access) {} }
        try require(access.leases.count == 1 && sameFolder(access.leases[0].url, root)
            && browser.folderAccess.selectedRootCovering(root).map { sameFolder($0, root) } == true)
        for job in ArchiveJob.allCases { _ = try await archiveFixture(root, job: job, access: access) }
        var diagnosisAttemptName = "compressed-diagnostic-attempt.json"
        let continuationAttemptName = repairing ? "warm-public-source-repair-attempt.json" : "warm-continuation-attempt.json"
        if continuing {
            guard let earlier = try await store.read("warm-attempt.json"), earlier.fixtureID == root.lastPathComponent,
                  earlier.phase == "warmAttempt" else { throw Refusal.invalid }
            if repairing {
                try require(!diagnosisOnly)
                guard let earlierContinuation = try await store.read("warm-continuation-attempt.json"),
                      earlierContinuation.fixtureID == earlier.fixtureID, earlierContinuation.phase == "continuationAttempt",
                      let diagnostic = try await store.read("compressed-diagnostic2-attempt.json"),
                      diagnostic.fixtureID == earlier.fixtureID, diagnostic.phase == "compressedDiagnosticAttempt",
                      try await store.read(continuationAttemptName) == nil else { throw Refusal.invalid }
            } else if diagnosisOnly {
                guard let attempt = try await store.read("warm-continuation-attempt.json"),
                      attempt.fixtureID == earlier.fixtureID, attempt.phase == "continuationAttempt",
                      try await store.read("compressed-diagnostic.json") == nil else { throw Refusal.invalid }
                if let first = try await store.read(diagnosisAttemptName) {
                    try require(first.fixtureID == earlier.fixtureID && first.phase == "compressedDiagnosticAttempt")
                    diagnosisAttemptName = "compressed-diagnostic2-attempt.json"
                    try require(try await store.read(diagnosisAttemptName) == nil)
                }
            } else { try require(try await store.read("warm-continuation-attempt.json") == nil) }
            let history = try await engine.inspectExistingHistory()
            for job in ArchiveJob.allCases where !job.compressed {
                guard let receipt = try await store.read(job.rawValue + ".json"), receipt.fixtureID == earlier.fixtureID,
                      receipt.phase == "committed", let text = receipt.recordID, let id = UUID(uuidString: text), id.uuidString == text,
                      let sha = receipt.archiveSHA256, let expected = receipt.catalog else { throw Refusal.invalid }
                let observed = try await engine.inspectGeneratedPublicCatalog(recordID: id)
                try require(observed == expected && observed.state == "committed" && observed.version == job.version
                    && observed.purpose == job.purpose && observed.requiresPublicQuarantine
                    && history.records.contains { $0.id == id && $0.state == "committed" && $0.canUndo })
                _ = try await archiveFixture(root, job: job, expected: sha, access: access)
                try await verifyArchiveOutput(root.appendingPathComponent("source/Destination").appendingPathComponent(job.outputName),
                    job: job, root: root, access: access)
            }
            for job in ArchiveJob.allCases where job.compressed {
                try require(try await store.read(job.rawValue + ".json") == nil)
                let output = root.appendingPathComponent("source/Destination").appendingPathComponent(job.outputName)
                try await Task.detached { [access] in
                    defer { withExtendedLifetime(access) {} }; var facts = stat()
                    guard lstat(output.path, &facts) != 0, errno == ENOENT else { throw Refusal.invalid }
                }.value
            }
            try await store.write(diagnosisOnly ? diagnosisAttemptName : continuationAttemptName,
                archiveReceipt(diagnosisOnly ? "compressedDiagnosticAttempt"
                    : repairing ? "publicSourceRepairAttempt" : "continuationAttempt", root: root))
        } else { try await store.write("warm-attempt.json", archiveReceipt("warmAttempt", root: root)) }
        do {
            for job in ArchiveJob.allCases {
                if continuing && !job.compressed { continue }
                stage = "prepare-" + job.rawValue
                let sha = try await archiveFixture(root, job: job, access: access)
                let model = try await archiveModel(job, root: root, browser: browser, engine: engine, access: access, stage: &stage)
                do {
                    stage = "preview-" + job.rawValue
                    model.requestPreview()
                    try await wait(seconds: 20) { model.canExtract || !model.isPreparing && model.notice != "Checking the archive and destination…" }
                    if !model.canExtract, let error = model.previewFailureForQualification {
                        fputs("TRAVERSE_ARCHIVE_PREVIEW job=\(job.rawValue) domain=\(error.domain.rawValue) code=\(error.code)\n", stderr)
                    }
                    try require(model.canExtract)
                    // A reserved startup/grant completion visit may establish
                    // preparation readiness without creating another output or
                    // submitting a journal. It cannot retry the spent warm job.
                    if diagnosisOnly {
                        await model.closeAndDrain()
                        guard await ApplicationCompressedArchives.shared.closeAndDrain() else { throw Refusal.invalid }
                        try await store.write("compressed-diagnostic.json", archiveReceipt("compressedPreparationReady", root: root))
                        stage = "compressedPreparationReady"
                        return
                    }
                    stage = "extract-" + job.rawValue
                    model.extract()
                    guard model.isRunning, let work = browser.operationTask else { throw Refusal.invalid }
                    try await wait(seconds: 45) { browser.operationTask == nil || controller.window?.attachedSheet != nil }
                    try require(controller.window?.attachedSheet == nil)
                    await work.value
                    guard model.outcome?.result.disposition == .succeeded, let id = model.outcome?.recordID else { throw Refusal.invalid }
                    await model.closeAndDrain()
                    let output = root.appendingPathComponent("source/Destination").appendingPathComponent(job.outputName)
                    try await verifyArchiveOutput(output, job: job, root: root, access: access)
                    _ = try await archiveFixture(root, job: job, expected: sha, access: access)
                    let history = try await engine.inspectExistingHistory()
                    try require(history.records.contains { $0.id == id && $0.operation == job.operation && $0.state == "committed" && $0.canUndo })
                    let lead = try await engine.undoAccessRequirement(recordID: id)
                    try require(lead.map { sameFolder($0.directory, output.deletingLastPathComponent()) } == true)
                    let catalog = try await engine.inspectGeneratedPublicCatalog(recordID: id)
                    try require(catalog.version == job.version && catalog.purpose == job.purpose
                        && catalog.state == "committed" && catalog.requiresPublicQuarantine)
                    let receipt = archiveReceipt("committed", root: root, record: id, sha: sha, catalog: catalog)
                    try await store.write(job.rawValue + ".json", receipt)
                    try await ReceiptStore(directory: root.appendingPathComponent("evidence"), format: store.format)
                        .write("warm-" + job.rawValue + ".json", receipt)
                    fputs("TRAVERSE_ARCHIVE_ACCESS phase=warm job=\(job.rawValue) result=committed pid=\(getpid())\n", stderr)
                } catch { await model.closeAndDrain(); throw error }
            }
            guard await ApplicationCompressedArchives.shared.closeAndDrain() else { throw Refusal.invalid }
            try await store.write("warm.json", archiveReceipt("archivesCommitted", root: root))
            stage = "archivesCommitted"
        } catch { _ = await ApplicationCompressedArchives.shared.closeAndDrain(); throw error }
    }
    private struct RecordedOutput: Sendable {
        let key: String, leaf: String, operation: String
        let id: UUID
        let receipt: Receipt
    }
    /// Shared real-access/relaunch inverse flow for independently recorded
    /// archive outputs and received selections. This grants no producer rights.
    private static func coldOutputs(controller: BrowserWindowController, incoming: IncomingFolderOpening,
        store: ReceiptStore, root: URL, outputs: [RecordedOutput], label: String, stage: inout String,
        verify: @escaping @MainActor (RecordedOutput, FileAccessLifetimes) async throws -> Void) async throws {
        try require((1...16).contains(outputs.count) && Set(outputs.map(\.id)).count == outputs.count)
        let parent = root.appendingPathComponent("source/Destination", isDirectory: true)
        let browser = controller.browser
        try await wait(seconds: 20) { controller.workspace.sessionReady }
        try require(controller.workspace.sessionReady && controller.workspace.browsers.count == 1
            && controller.workspace.activeBrowser === browser)
        guard let engine = browser.recoverableFileOperations else { throw Refusal.invalid }
        browser.folderAccess = FolderAccessController(stateDirectory: nil)
        try require(incoming.openedCount == 0 && !browser.folderAccess.hasSelectedAccess(to: parent))
        try require(try await store.read("cold-attempt.json") == nil)
        let history = try await engine.inspectExistingHistory()
        for output in outputs {
            try require(history.records.contains { $0.id == output.id && $0.operation == output.operation
                && $0.state == "committed" && $0.canUndo })
        }
        try await store.write("cold-attempt.json", Receipt("coldAttempt", fixtureID: root.lastPathComponent, format: store.format))
        guard let first = history.records.first(where: { $0.id == outputs[0].id }),
              let lead = try await engine.undoAccessRequirement(recordID: first.id), sameFolder(lead.directory, parent) else { throw Refusal.invalid }
        var cancelled: RecoverableOperationResult?
        browser.startRecoveryOperation(first, rollback: false, presentsResult: false) { cancelled = $0 }
        stage = "nativeCancel"
        try await wait(seconds: 12) { browser.folderAccess.pendingUndoDirectoryForQualification != nil }
        try require(browser.folderAccess.pendingUndoDirectoryForQualification.map { sameFolder($0, parent) } == true
            && controller.window?.attachedSheet is NSOpenPanel)
        browser.folderAccess.invalidatePendingRequests()
        try await wait(seconds: 12) { cancelled != nil && browser.operationPreparationTask == nil }
        try require(cancelled?.result.items.first?.status == .cancelled && browser.operationTask == nil
            && browser.operationCoordinator.activeOwner == nil && browser.operationCoordinator.preparationOwner == nil)
        let afterCancel = try await engine.inspectExistingHistory()
        var cancelledCatalogs: [UUID: GeneratedPublicCatalogObservation] = [:]
        for output in outputs {
            let observed = try await engine.inspectGeneratedPublicCatalog(recordID: output.id)
            try require(afterCancel.records.contains { $0.id == output.id && $0.state == "committed" && $0.canUndo }
                && observed == output.receipt.catalog)
            cancelledCatalogs[output.id] = observed
        }
        try await store.write("cold-cancel.json", Receipt("nativePanelCancelled", fixtureID: root.lastPathComponent, format: store.format))
        stage = "awaitOSRegrant"
        fputs("\(label) phase=cold stage=awaitingOSRegrant pid=\(getpid())\n", stderr)
        try await wait(seconds: 45) { incoming.openedCount == 1 && browser.folderAccess.hasSelectedAccess(to: parent) }
        try require(browser.location.directoryURL.map { sameFolder($0, root) } == true)
        let access = await browser.accessLifetime(for: [parent])
        defer { withExtendedLifetime(access) {} }
        try require(access.leases.count == 1 && sameFolder(access.leases[0].url, root)
            && browser.folderAccess.selectedRootCovering(root).map { sameFolder($0, root) } == true)
        let exported = ReceiptStore(directory: root.appendingPathComponent("evidence"), format: store.format)
        for output in outputs {
            guard let cancelledCatalog = cancelledCatalogs[output.id] else { throw Refusal.invalid }
            try await exported.write("cancel-" + output.key + ".json", Receipt("nativePanelCancelled", fixtureID: root.lastPathComponent,
                recordID: output.id, format: store.format, catalog: cancelledCatalog))
            stage = "undo-" + output.key
            try await verify(output, access)
            let current = try await engine.inspectExistingHistory()
            guard let record = current.records.first(where: { $0.id == output.id }), record.canUndo, record.state == "committed",
                  let lead = try await engine.undoAccessRequirement(recordID: record.id), sameFolder(lead.directory, parent) else { throw Refusal.invalid }
            var undone: RecoverableOperationResult?
            browser.startRecoveryOperation(record, rollback: false, presentsResult: false) { undone = $0 }
            try await wait(seconds: 30) { undone != nil || controller.window?.attachedSheet != nil }
            try require(undone?.result.disposition == .succeeded && browser.operationTask == nil && controller.window?.attachedSheet == nil)
            try await Task.detached { [access] in
                defer { withExtendedLifetime(access) {} }
                var remaining = stat()
                guard lstat(parent.appendingPathComponent(output.leaf).path, &remaining) != 0,
                      errno == ENOENT else { throw Refusal.invalid }
            }.value
            let final = try await engine.inspectExistingHistory()
            try require(final.records.contains { $0.id == record.id && $0.state == "undone" && !$0.canUndo })
            let observed = try await engine.inspectGeneratedPublicCatalog(recordID: record.id)
            guard let earlier = output.receipt.catalog else { throw Refusal.invalid }
            try require(observed.version == earlier.version && observed.purpose == earlier.purpose
                && observed.requiresPublicQuarantine == earlier.requiresPublicQuarantine && observed.state == "undone")
            let receipt = Receipt("undone", fixtureID: root.lastPathComponent,
                recordID: record.id, archiveSHA256: output.receipt.archiveSHA256, format: store.format,
                inputSHA256: output.receipt.inputSHA256, catalog: observed, outputLeaf: output.receipt.outputLeaf)
            try await store.write("cold-" + output.key + ".json", receipt)
            try await exported.write("cold-" + output.key + ".json", receipt)
            fputs("\(label) phase=cold job=\(output.key) result=undone pid=\(getpid())\n", stderr)
        }
    }
    private static func coldArchives(controller: BrowserWindowController, incoming: IncomingFolderOpening,
        store: ReceiptStore, warm: Receipt, stage: inout String) async throws {
        try require(warm.phase == "archivesCommitted")
        let root = try fixtureRoot(warm.fixtureID)
        var outputs: [RecordedOutput] = []
        for job in ArchiveJob.allCases {
            guard let receipt = try await store.read(job.rawValue + ".json"), receipt.fixtureID == warm.fixtureID,
                  receipt.phase == "committed", let idText = receipt.recordID, let id = UUID(uuidString: idText),
                  id.uuidString == idText, receipt.archiveSHA256 != nil else { throw Refusal.invalid }
            outputs.append(.init(key: job.rawValue, leaf: job.outputName, operation: job.operation, id: id, receipt: receipt))
        }
        try await coldOutputs(controller: controller, incoming: incoming, store: store, root: root,
            outputs: outputs, label: "TRAVERSE_ARCHIVE_ACCESS", stage: &stage) { output, access in
                guard let job = ArchiveJob(rawValue: output.key), let sha = output.receipt.archiveSHA256 else { throw Refusal.invalid }
                _ = try await archiveFixture(root, job: job, expected: sha, access: access)
                try await verifyArchiveOutput(root.appendingPathComponent("source/Destination").appendingPathComponent(job.outputName),
                    job: job, root: root, access: access)
            }
        try await store.write("cold.json", archiveReceipt("archivesUndone", root: root))
    }

}

@MainActor extension OperationAccessRecoverySignedVerification {
    static func runArchives(controller: BrowserWindowController, incoming: IncomingFolderOpening) async {
        var stage = "admission", phase = "unknown"
        do {
            try require(GeneratedSandboxReview.archivePublicAccessAdmitted)
            guard let state = AppStorageLocations.stateDirectory else { throw Refusal.invalid }
            let store = ReceiptStore(directory: state.appendingPathComponent("archive-public-access-qa"), format: archiveReceiptFormat)
            if let warm = try await store.read("warm.json") {
                try require(!GeneratedSandboxReview.archivePublicContinuationAdmitted)
                phase = "cold"
                try await coldArchives(controller: controller, incoming: incoming, store: store, warm: warm, stage: &stage)
                stage = "archivesUndone"
            } else {
                let continuing = GeneratedSandboxReview.archivePublicContinuationAdmitted
                let repairing = GeneratedSandboxReview.archivePublicRepairedContinuationAdmitted
                let priorContinuation = try await store.read("warm-continuation-attempt.json")
                let diagnosisOnly = continuing && priorContinuation != nil && !repairing
                phase = diagnosisOnly ? "diagnostic" : "warm"
                if !continuing { try require(try await store.read("warm-attempt.json") == nil) }
                try await warmArchives(controller: controller, incoming: incoming, store: store,
                    continuing: continuing, diagnosisOnly: diagnosisOnly, repairing: repairing, stage: &stage)
            }
            fputs("TRAVERSE_ARCHIVE_ACCESS phase=\(phase) stage=\(stage) result=appChecksSatisfied pid=\(getpid())\n", stderr)
        } catch {
            let pending = cancelPublicationWork(controller)
            for work in pending { await work.value }
            if !publicationIdle(controller.browser) { stage = "drainUncertain" }
            // Fixed categories only: never emit a URL, body or free-form
            // Foundation description from the selected folder.
            let kind: String
            if let failure = error as? TARArchiveFailure { kind = "tar-" + failure.rawValue }
            else if let failure = error as? ZIPArchiveFailure {
                switch failure {
                case .malformed: kind = "zip-malformed"
                case .unsupported: kind = "zip-unsupported"
                case .unsafeName: kind = "zip-unsafeName"
                case .ambiguousNames: kind = "zip-ambiguousNames"
                case .unsupportedEncoding: kind = "zip-encoding"
                case .limited: kind = "zip-limited"
                case .unavailable: kind = "zip-unavailable"
                case .changed: kind = "zip-changed"
                case .stopped: kind = "zip-stopped"
                case .busy: kind = "zip-busy"
                case .closed: kind = "zip-closed"
                case .invalidFolder: kind = "zip-folder"
                case .invalidFilter: kind = "zip-filter"
                }
            }
            else if let failure = error as? StateDirectoryPreparationError {
                switch failure {
                case .invalidLocation: kind = "storage-location"
                case .unavailable: kind = "storage-unavailable"
                case .unsafeState: kind = "storage-unsafe"
                case .changed: kind = "storage-changed"
                case .busy: kind = "storage-busy"
                case .requiresBackgroundWorker: kind = "storage-worker"
                }
            } else if error is CancellationError { kind = "cancelled" }
            else { kind = "review-refusal" }
            fputs("TRAVERSE_ARCHIVE_ACCESS phase=\(phase) stage=\(stage) result=refused kind=\(kind) pid=\(getpid())\n", stderr)
        }
        NSApplication.shared.terminate(nil)
    }
}

/// Exact generated endpoint metadata. No saved server, credential store,
/// replacement connector or filesystem permission backend is used here.
@MainActor private extension OperationAccessRecoverySignedVerification {
    struct RemoteInput: Decodable, Sendable {
        let protocolName: String, host: String, port: Int, account: String
        let startPath: String
        let share: String?, fingerprint: String?
    }
    nonisolated static let primaryBody = Data("Traverse selected primary.\n".utf8)
    nonisolated static let secondBody = Data("Traverse selected second.\n".utf8)
    nonisolated static let folderBody = Data("Traverse folder child.\n".utf8)
    nonisolated static let remoteCodeSHA = "fe5ac89a4e3d903399c4b585b85bd9e458b1530144a25713cde88e037c53d6ae"
    private static func remoteInput(_ root: URL, isSMB: Bool, expected: String? = nil,
        access: FileAccessLifetimes) async throws -> (RemoteInput, String) {
        try await Task.detached { [access] in
            defer { withExtendedLifetime(access) {} }
            try require((try? fixtureRoot(root.lastPathComponent)).map { sameFolder($0, root) } == true
                && sameFolder(root.resolvingSymlinksInPath(), root))
            let marker = try JSONSerialization.jsonObject(with: readGeneratedRegular(root.appendingPathComponent("reservation.json"), maximum: 4096)) as? [String: String]
            let kind = isSMB ? "smb" : "sftp"
            guard marker?["packet"] == "traverse-development-v1",
                  marker?["action"] == "received-selection-completion-" + kind,
                  let claimed = marker?["connectionSHA256"], claimed.utf8.count == 64,
                  claimed.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 || $0 >= 97 && $0 <= 102 }),
                  expected == nil || claimed == expected else { throw Refusal.invalid }
            let path = root.appendingPathComponent("source/Connection.json")
            var facts = stat()
            guard lstat(path.path, &facts) == 0, facts.st_mode & 0o7777 == 0o600 else { throw Refusal.invalid }
            let bytes = try readGeneratedRegular(path, maximum: 4096)
            guard digest(bytes) == claimed,
                  let fields = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                  Set(fields.keys) == Set(["protocolName", "host", "port", "account", "startPath", isSMB ? "share" : "fingerprint"]) else {
                throw Refusal.invalid
            }
            let input = try JSONDecoder().decode(RemoteInput.self, from: bytes)
            guard input.protocolName == kind, input.host == "127.0.0.1", (1024...65535).contains(input.port),
                  (1...64).contains(input.account.utf8.count),
                  input.account.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 || $0 >= 65 && $0 <= 90 || $0 >= 97 && $0 <= 122 || $0 == 45 || $0 == 95 }),
                  isSMB ? input.share == "GroupFolderEncryptedQA" && input.startPath.isEmpty && input.fingerprint == nil
                    : input.share == nil && input.startPath == "/fixture" && input.fingerprint?.hasPrefix("SHA256:") == true && input.fingerprint?.utf8.count == 50 else { throw Refusal.invalid }
            return (input, claimed)
        }.value
    }
    private static func generatedSMBPassword() async throws -> String {
        try await Task.detached {
            // Only a directly spawned QA visit receives this private pipe.
            // Require its exact generated payload and EOF within five seconds.
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            var bytes: [UInt8] = []
            while true {
                try Task.checkCancellation()
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { throw Refusal.invalid }
                var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN | POLLHUP), revents: 0)
                let ready = poll(&input, 1, Int32(max(1, min(5000, remaining * 1000))))
                if ready < 0 && errno == EINTR { continue }
                guard ready > 0, input.revents & Int16(POLLERR | POLLNVAL) == 0 else { throw Refusal.invalid }
                var chunk = [UInt8](repeating: 0, count: 65 - bytes.count)
                let count = chunk.withUnsafeMutableBytes { raw in Darwin.read(STDIN_FILENO, raw.baseAddress!, raw.count) }
                if count < 0 && errno == EINTR { continue }
                guard count >= 0 else { throw Refusal.invalid }
                if count == 0 { break }
                bytes.append(contentsOf: chunk.prefix(count))
                guard bytes.count <= 64 else { throw Refusal.invalid }
            }
            guard bytes.count == 64, bytes.allSatisfy({ $0 >= 48 && $0 <= 57 || $0 >= 97 && $0 <= 102 }),
                  let value = String(bytes: bytes, encoding: .utf8) else { throw Refusal.invalid }
            return value
        }.value
    }
    private static func connectGenerated(_ input: RemoteInput, browser: BrowserViewController,
        isSMB: Bool, stage: inout String) async throws {
        let service = ApplicationSMBConnections.shared
        stage = "connectForm"
        service.present(in: browser)
        try await wait(seconds: 20) { service.verificationWindow?.model.managing == false }
        guard let form = service.verificationWindow else { throw Refusal.invalid }
        let model = form.model
        model.connectionProtocol = isSMB ? .smb : .sftp
        model.address = isSMB ? "smb://127.0.0.1:\(input.port)/GroupFolderEncryptedQA" : "sftp://127.0.0.1:\(input.port)/fixture"
        model.account = input.account; model.name = "Generated received selection"
        model.rememberServer = false; model.rememberPassword = false
        model.transferBehavior = .readOnly
        if isSMB { model.password = try await generatedSMBPassword() }
        else { model.sftpAuthentication = .serverPrompts }
        try require(!model.rememberServer && !model.rememberPassword && !model.freshUploads && !model.reviewsUploads)
        stage = "connect"
        model.connect()
        if !isSMB {
            try await wait(seconds: 30) { service.verificationSFTPTrust != nil || !model.busy }
            guard let trust = service.verificationSFTPTrust else { throw Refusal.invalid }
            try require(trust.model.review.kind == .first && trust.model.review.fingerprint == input.fingerprint)
            trust.model.rememberKey = false; trust.model.proceed()
            stage = "generatedPrompt"
            try await wait(seconds: 30) { service.verificationSFTPInteractive != nil || !model.busy }
            guard let prompt = service.verificationSFTPInteractive, prompt.model.challenge.prompts.count == 1,
                  prompt.model.challenge.host == input.host, Int(prompt.model.challenge.port) == input.port,
                  prompt.model.challenge.prompts.allSatisfy({ !$0.echo }) else { throw Refusal.invalid }
            prompt.model.answers = ["123456"]; prompt.model.submit()
        }
        try await wait(seconds: 45) { !model.busy }
        try require(model.connected && !model.rememberingIncomplete)
    }
    private static func verifyRemoteOutput(_ output: URL, name: String, access: FileAccessLifetimes) async throws {
        try await Task.detached { [access] in
            defer { withExtendedLifetime(access) {} }
            let files: [URL: (Int, String)]
            if name == "Folder" {
                for directory in [output, output.appendingPathComponent("Empty")] {
                    var facts = stat()
                    guard lstat(directory.path, &facts) == 0, facts.st_mode & S_IFMT == S_IFDIR,
                          facts.st_mode & 0o7777 == 0o755, facts.st_uid == geteuid(),
                          try directory.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false else { throw Refusal.invalid }
                }
                try require(Set(try FileManager.default.contentsOfDirectory(atPath: output.path)) == ["Child.txt", "Empty", "InertCode"]
                    && (try FileManager.default.contentsOfDirectory(atPath: output.appendingPathComponent("Empty").path)).isEmpty)
                files = [output.appendingPathComponent("Child.txt"): (folderBody.count, digest(folderBody)),
                    output.appendingPathComponent("InertCode"): (16_880, remoteCodeSHA)]
            } else {
                guard name == "Primary.txt" || name == "Second.txt" else { throw Refusal.invalid }
                let body = name == "Primary.txt" ? primaryBody : secondBody
                files = [output: (body.count, digest(body))]
            }
            for (file, expected) in files {
                var facts = stat()
                guard lstat(file.path, &facts) == 0, facts.st_mode & S_IFMT == S_IFREG,
                      facts.st_mode & 0o7777 == 0o644,
                      digest(try readGeneratedRegular(file, maximum: expected.0)) == expected.1,
                      try file.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false else { throw Refusal.invalid }
            }
        }.value
    }
}

@MainActor private extension OperationAccessRecoverySignedVerification {
    private static func remoteReceipt(_ phase: String, root: URL, id: UUID? = nil, proof: String? = nil,
        store: ReceiptStore, catalog: GeneratedPublicCatalogObservation? = nil) -> Receipt {
        Receipt(phase, fixtureID: root.lastPathComponent, recordID: id, format: store.format, inputSHA256: proof, catalog: catalog)
    }
    private static func retainRemoteCommit(_ name: String, id: UUID, root: URL, proof: String,
        browser: BrowserViewController, engine: RecoverableFileOperations, store: ReceiptStore,
        access: FileAccessLifetimes) async throws {
        let output = root.appendingPathComponent("source/Destination").appendingPathComponent(name)
        try await verifyRemoteOutput(output, name: name, access: access)
        let expectedOperation = name == "Folder" ? "Download Folder" : "Download"
        let history = try await engine.inspectExistingHistory()
        try require(history.records.contains { $0.id == id && $0.operation == expectedOperation && $0.state == "committed" && $0.canUndo })
        let lead = try await engine.undoAccessRequirement(recordID: id)
        try require(lead.map { sameFolder($0.directory, output.deletingLastPathComponent()) } == true
            && browser.operationCoordinator.activeOwner == nil && browser.operationCoordinator.preparationOwner == nil)
        let catalog = try await engine.inspectGeneratedPublicCatalog(recordID: id)
        try require(catalog.version == (name == "Folder" ? 16 : 14)
            && catalog.purpose == (name == "Folder" ? "receivedFolder" : "receivedFile")
            && catalog.state == "committed" && catalog.requiresPublicQuarantine)
        let receipt = remoteReceipt("committed", root: root, id: id, proof: proof, store: store, catalog: catalog)
        try await store.write(name + ".json", receipt)
        try await ReceiptStore(directory: root.appendingPathComponent("evidence"), format: store.format)
            .write("warm-" + name + ".json", receipt)
    }
    private static func warmRemote(controller: BrowserWindowController, incoming: IncomingFolderOpening,
        store: ReceiptStore, isSMB: Bool, stage: inout String) async throws -> Receipt {
        let browser = controller.browser, workspace = controller.workspace
        stage = "awaitNativeOpen"
        try await wait(seconds: 20) { incoming.openedCount == 1 && browser.location.directoryURL != nil }
        guard let root = browser.location.directoryURL, let engine = browser.recoverableFileOperations else { throw Refusal.invalid }
        let access = await browser.accessLifetime(for: [root])
        defer { withExtendedLifetime(access) {} }
        try require(access.leases.count == 1 && sameFolder(access.leases[0].url, root)
            && browser.folderAccess.selectedRootCovering(root).map { sameFolder($0, root) } == true)
        let (input, proof) = try await remoteInput(root, isSMB: isSMB, access: access)
        let parent = root.appendingPathComponent("source/Destination", isDirectory: true)
        try await Task.detached { [access] in
            defer { withExtendedLifetime(access) {} }
            try require((try FileManager.default.contentsOfDirectory(atPath: parent.path)).isEmpty)
        }.value
        try await wait(seconds: 20) { workspace.sessionReady }
        controller.window?.setContentSize(.init(width: 1280, height: 760))
        try require(workspace.sessionReady && workspace.browsers.count == 1 && workspace.splitActive(at: .trailing))
        let peer = workspace.activeBrowser
        try require(peer !== browser && peer.folderAccess === browser.folderAccess && peer.recoverableFileOperations === engine)
        peer.navigate(to: .directory(parent))
        try await wait(seconds: 20) { !peer.isLoading && peer.folderAccess.hasSelectedAccess(to: parent) }
        try require(peer.location.directoryURL.map { sameFolder($0, parent) } == true)
        workspace.activate(browser)
        // One exclusive attempt per actually granted fixture, before any
        // connection/authentication. A repair uses a separately scoped root;
        // earlier attempts and records are never cleared or reused.
        try await store.write("warm-attempt.json", remoteReceipt("warmAttempt", root: root, proof: proof, store: store))
        try await connectGenerated(input, browser: browser, isSMB: isSMB, stage: &stage)
        stage = "listedSelection"
        let primary: Int, second: Int, folder: Int
        var sftp: SFTPTabController?, smb: SMBTabController?
        let table: NSTableView
        if isSMB {
            guard let owner = browser.smbTabs[browser.activeID] else { throw Refusal.invalid }; smb = owner
            try await wait(seconds: 30) { owner.rows.cache.snapshot?.state == .complete && owner.rows.cache.retainedCount == 3 && !owner.hasPendingPages }
            let rows = owner.rows.cache.loadedEntries
            guard Set(rows.map { $0.row.name.displayName }) == ["Primary.txt", "Second.txt", "Folder"],
                  let a = rows.first(where: { $0.row.name.displayName == "Primary.txt" }),
                  let b = rows.first(where: { $0.row.name.displayName == "Second.txt" }),
                  let c = rows.first(where: { $0.row.name.displayName == "Folder" }) else { throw Refusal.invalid }
            primary = Int(a.offset); second = Int(b.offset); folder = Int(c.offset); table = owner.rows.table
            try require(!owner.reviewsUploads && !owner.session.allowsSelectedUploads && !owner.session.allowsFolderUploads && owner.downloads != nil)
        } else {
            guard let owner = browser.sftpTabs[browser.activeID] else { throw Refusal.invalid }; sftp = owner
            try await wait(seconds: 30) { owner.rows.cache.snapshot?.state == .complete && owner.rows.cache.retainedCount == 3 && !owner.hasPendingPages }
            let rows = owner.rows.cache.loadedEntries
            guard Set(rows.map { $0.row.entry.name.displayName }) == ["Primary.txt", "Second.txt", "Folder"],
                  let a = rows.first(where: { $0.row.entry.name.displayName == "Primary.txt" }),
                  let b = rows.first(where: { $0.row.entry.name.displayName == "Second.txt" }),
                  let c = rows.first(where: { $0.row.entry.name.displayName == "Folder" }) else { throw Refusal.invalid }
            primary = Int(a.offset); second = Int(b.offset); folder = Int(c.offset); table = owner.rows.table
            try require(!owner.reviewsUploads && !owner.session.allowsFreshUploads && owner.downloads != nil)
        }
        let initialSpools: Set<UUID>
        if let smb, let storage = smb.downloads { initialSpools = Set(try await storage.inspect().map(\.id)) }
        else if let sftp, let storage = sftp.downloads { initialSpools = Set(try await storage.inspect().map(\.id)) }
        else { throw Refusal.invalid }
        controller.window?.makeKeyAndOrderFront(nil); controller.window?.makeFirstResponder(table)
        table.selectRowIndexes(IndexSet([primary, second]), byExtendingSelection: false)
        stage = "groupDownload"
        if let smb { try require(browser.remoteBatchDownload.canRequest(from: smb, toPane: true)); browser.remoteBatchDownload.request(from: smb, toPane: true) }
        else if let sftp { try require(browser.remoteBatchDownload.canRequest(from: sftp, toPane: true)); browser.remoteBatchDownload.request(from: sftp, toPane: true) }
        else { throw Refusal.invalid }
        guard let groupWork = browser.remoteBatchDownload.work else { throw Refusal.invalid }
        try await wait(seconds: 45) { browser.remoteBatchDownload.work == nil || controller.window?.attachedSheet != nil }
        try require(controller.window?.attachedSheet == nil)
        await groupWork.value
        guard let batch = browser.operationHistory.downloadBatch, batch.items.count == 2, batch.completed == 2,
              !batch.retainedStaging, !batch.stopped, browser.operationTask == nil,
              Set(batch.items.map { $0.destination.lastPathComponent }) == ["Primary.txt", "Second.txt"] else { throw Refusal.invalid }
        for item in batch.items {
            guard let id = item.outcome?.recordID, item.outcome?.result.disposition == .succeeded else { throw Refusal.invalid }
            try await retainRemoteCommit(item.destination.lastPathComponent, id: id, root: root, proof: proof,
                browser: browser, engine: engine, store: store, access: access)
        }
        stage = "folderDownload"
        table.selectRowIndexes(IndexSet(integer: folder), byExtendingSelection: false)
        controller.window?.makeFirstResponder(table)
        let folderWork: Task<Void, Never>
        if let smb {
            try require(browser.smbFolderDownload.canRequest(from: smb, toPane: true))
            browser.smbFolderDownload.request(from: smb, toPane: true)
            guard let task = browser.smbFolderDownload.qualificationWork else { throw Refusal.invalid }; folderWork = task
        } else if let sftp {
            try require(browser.sftpFolderDownload.canRequest(from: sftp, toPane: true))
            browser.sftpFolderDownload.request(from: sftp, toPane: true)
            guard let task = browser.sftpFolderDownload.qualificationWork else { throw Refusal.invalid }; folderWork = task
        } else { throw Refusal.invalid }
        // Normal connections must not require a second confirmation sheet.
        try await wait(seconds: 45) {
            (isSMB ? browser.smbFolderDownload.qualificationWork == nil : browser.sftpFolderDownload.qualificationWork == nil)
                || controller.window?.attachedSheet != nil
        }
        try require(controller.window?.attachedSheet == nil)
        await folderWork.value
        guard browser.lastOperationResult?.disposition == .succeeded, let id = browser.lastRecoveryRecordID,
              browser.operationTask == nil else { throw Refusal.invalid }
        try await retainRemoteCommit("Folder", id: id, root: root, proof: proof, browser: browser, engine: engine,
            store: store, access: access)
        if let smb, let storage = smb.downloads {
            let remaining = Set(try await storage.inspect().map(\.id))
            try require(smb.session.latest.failure == nil && remaining == initialSpools)
        }
        if let sftp, let storage = sftp.downloads {
            let remaining = Set(try await storage.inspect().map(\.id))
            try require(sftp.session.latest.failure == nil && remaining == initialSpools)
        }
        _ = try await remoteInput(root, isSMB: isSMB, expected: proof, access: access)
        return remoteReceipt("receivedCommitted", root: root, proof: proof, store: store)
    }
    private static func coldRemote(controller: BrowserWindowController, incoming: IncomingFolderOpening,
        store: ReceiptStore, warm: Receipt, isSMB: Bool, stage: inout String) async throws -> Receipt {
        guard warm.phase == "receivedCommitted", let proof = warm.inputSHA256 else { throw Refusal.invalid }
        let root = try fixtureRoot(warm.fixtureID)
        var outputs: [RecordedOutput] = []
        for name in ["Primary.txt", "Second.txt", "Folder"] {
            guard let receipt = try await store.read(name + ".json"), receipt.fixtureID == warm.fixtureID,
                  receipt.phase == "committed", receipt.inputSHA256 == proof,
                  let text = receipt.recordID, let id = UUID(uuidString: text), id.uuidString == text else { throw Refusal.invalid }
            outputs.append(.init(key: name, leaf: name, operation: name == "Folder" ? "Download Folder" : "Download", id: id, receipt: receipt))
        }
        let label = isSMB ? "TRAVERSE_SMB_SELECTION_DOWNLOAD" : "TRAVERSE_SFTP_SELECTION_DOWNLOAD"
        try await coldOutputs(controller: controller, incoming: incoming, store: store, root: root,
            outputs: outputs, label: label, stage: &stage) { output, access in
                _ = try await remoteInput(root, isSMB: isSMB, expected: proof, access: access)
                try await verifyRemoteOutput(root.appendingPathComponent("source/Destination").appendingPathComponent(output.leaf),
                    name: output.leaf, access: access)
            }
        return remoteReceipt("receivedUndone", root: root, proof: proof, store: store)
    }
}
@MainActor private extension OperationAccessRecoverySignedVerification {
    private static func cancelPublicationWork(_ controller: BrowserWindowController) -> [Task<Void, Never>] {
        let browser = controller.browser
        browser.folderAccess.invalidatePendingRequests()
        let pending = [browser.operationPreparationTask, browser.operationTask, browser.remoteBatchDownload.work,
            browser.sftpFolderDownload.qualificationWork, browser.smbFolderDownload.qualificationWork].compactMap { $0 }
        browser.cancelFileOperation(nil); pending.forEach { $0.cancel() }
        if let review = controller.window?.attachedSheet?.windowController as? SFTPFolderDownloadPreview { review.finish(.cancel) }
        return pending
    }
    private static func publicationIdle(_ browser: BrowserViewController) -> Bool {
        browser.operationTask == nil && browser.operationPreparationTask == nil
            && browser.operationCoordinator.activeOwner == nil && browser.operationCoordinator.preparationOwner == nil
    }
    private static func drainGeneratedRemote(_ controller: BrowserWindowController, cancelling: Bool) async -> Bool {
        let browser = controller.browser
        let pending: [Task<Void, Never>]
        if cancelling { pending = cancelPublicationWork(controller) }
        else { guard publicationIdle(browser) else { return false }; pending = [] }
        let sftp = Array(browser.sftpTabs.values).map { $0.close() }
        let smb = Array(browser.smbTabs.values).map { $0.close() }
        await ApplicationSMBConnections.shared.closeAndDrain()
        for task in pending { await task.value }
        var drained = true
        for task in sftp {
            let result = await task.value
            drained = drained && result.localResourcesEnded && result.protocolValid && !result.contained
        }
        for task in smb {
            let result = await task.value
            drained = drained && result.actualExit && result.pipeDrained && result.socketAndCatalogDrained
                && result.ownerReleased && !result.forcedContainment && result.temporaryCatalogRemoved != false
        }
        return drained && publicationIdle(browser)
    }
}
@MainActor extension OperationAccessRecoverySignedVerification {
    static func runRemoteDownloads(controller: BrowserWindowController, incoming: IncomingFolderOpening, isSMB: Bool) async {
        var stage = "admission", phase = "unknown"
        let kind = isSMB ? "smb" : "sftp"
        let label = isSMB ? "TRAVERSE_SMB_SELECTION_DOWNLOAD" : "TRAVERSE_SFTP_SELECTION_DOWNLOAD"
        do {
            try require(isSMB ? GeneratedSandboxReview.smbPublicSelectionDownloadAdmitted : GeneratedSandboxReview.sftpPublicSelectionDownloadAdmitted)
            guard let fixtureID = GeneratedSandboxReview.reviewFixtureID else { throw Refusal.invalid }
            let directory = try await GeneratedSandboxReview.prepareFixtureStateDirectory()
            let store = ReceiptStore(directory: directory, format: "received-selection-" + kind + "-v1")
            if let warm = try await store.read("warm.json") {
                phase = "cold"
                _ = try fixtureRoot(fixtureID)
                try require(warm.fixtureID == fixtureID)
                let completed = try await coldRemote(controller: controller, incoming: incoming, store: store, warm: warm, isSMB: isSMB, stage: &stage)
                try require(await drainGeneratedRemote(controller, cancelling: false))
                try await store.write("cold.json", completed)
                stage = "receivedUndone"
            } else {
                phase = "warm"
                stage = "awaitNativeOpen"
                try await wait(seconds: 20) { incoming.openedCount == 1 && controller.browser.location.directoryURL != nil }
                guard let root = controller.browser.location.directoryURL,
                      root.lastPathComponent == fixtureID else { throw Refusal.invalid }
                _ = try fixtureRoot(root.lastPathComponent)
                try require(try await store.read("warm-attempt.json") == nil)
                let completed = try await warmRemote(controller: controller, incoming: incoming, store: store, isSMB: isSMB, stage: &stage)
                stage = "drain"
                try require(await drainGeneratedRemote(controller, cancelling: false))
                // Terminal completion and cold selection only become durable
                // after the actual ordinary connection owners have drained.
                try await store.write("warm.json", completed)
                stage = "receivedCommitted"
            }
            fputs("\(label) phase=\(phase) stage=\(stage) result=appChecksSatisfied pid=\(getpid())\n", stderr)
        } catch {
            let drained = await drainGeneratedRemote(controller, cancelling: true)
            if !drained { stage = "drainUncertain" }
            fputs("\(label) phase=\(phase) stage=\(stage) result=refused pid=\(getpid())\n", stderr)
        }
        NSApplication.shared.terminate(nil)
    }
}
#endif

#if TRAVERSE_SFTP_EDITOR_QA
@MainActor extension OperationAccessRecoverySignedVerification {
    /// Ordinary inline archives, a private clipboard, the shared copy review
    /// and restart Undo. No ZIP writer or external promise is admitted here.
    static func runArchiveClipboard(controller: BrowserWindowController, incoming: IncomingFolderOpening) async {
        let browser = controller.browser, jobs = ArchiveJob.allCases.filter { !$0.isCode }
        let continuingPrefix = ProcessInfo.processInfo.arguments.contains("--qualify-archive-internal-continue-prefix-four")
        var phase = "warm", stage = "admission"
        do {
            guard GeneratedSandboxReview.archiveInternalAdmitted,
                  let root = GeneratedSandboxReview.reviewFixtureRoot else { throw Refusal.invalid }
            let directory = try await GeneratedSandboxReview.prepareFixtureStateDirectory()
            let store = ReceiptStore(directory: directory, format: archiveReceiptFormat)
            let engine = browser.operationCoordinator.engine(at: directory.appendingPathComponent("history"))
            browser.recoverableFileOperations = engine
            browser.transferPasteboard = NSPasteboard.withUniqueName()
            if let warm = try await store.read("warm.json") {
                try require(!continuingPrefix)
                phase = "cold"
                try require(warm.phase == "clipboardCommitted" && warm.fixtureID == root.lastPathComponent)
                var outputs: [RecordedOutput] = []
                for job in jobs {
                    guard let receipt = try await store.read(job.rawValue + ".json"),
                          receipt.phase == "committed", receipt.fixtureID == root.lastPathComponent,
                          let text = receipt.recordID, let id = UUID(uuidString: text), id.uuidString == text else {
                        throw Refusal.invalid
                    }
                    outputs.append(.init(key: job.rawValue, leaf: try clipboardOutputLeaf(job, receipt: receipt),
                        operation: job.operation, id: id, receipt: receipt))
                }
                try await coldOutputs(controller: controller, incoming: incoming, store: store, root: root,
                    outputs: outputs, label: "TRAVERSE_ARCHIVE_INTERNAL", stage: &stage) { output, access in
                    guard let job = ArchiveJob(rawValue: output.key), let sha = output.receipt.archiveSHA256 else {
                        throw Refusal.invalid
                    }
                    _ = try await archiveFixture(root, job: job, expected: sha, access: access)
                    try await verifyArchiveOutput(root.appendingPathComponent("source/Destination").appendingPathComponent(output.leaf),
                        job: job, root: root, access: access)
                }
                stage = "clipboardUndone"
            } else {
                let earlierAttempt = try await store.read("warm-attempt.json")
                if continuingPrefix {
                    let completionAttempt = try await store.read("warm-prefix-completion-attempt.json")
                    try require(earlierAttempt?.phase == "warmAttempt" && earlierAttempt?.fixtureID == root.lastPathComponent
                        && completionAttempt == nil)
                } else { try require(earlierAttempt == nil) }
                stage = "awaitNativeOpen"
                fputs("TRAVERSE_ARCHIVE_INTERNAL phase=warm stage=awaitNativeOpen result=ready pid=\(getpid())\n", stderr)
                try await wait(seconds: 45) { incoming.openedCount == 1 && browser.location.directoryURL.map { sameFolder($0, root) } == true }
                let access = await browser.accessLifetime(for: [root])
                defer { withExtendedLifetime(access) {} }
                try require(access.leases.count == 1 && sameFolder(access.leases[0].url, root))
                try await store.write(continuingPrefix ? "warm-prefix-completion-attempt.json" : "warm-attempt.json",
                    archiveReceipt("warmAttempt", root: root))
                var kept = Set<ArchiveJob>()
                if continuingPrefix {
                    stage = "validateCommittedPrefix"
                    let expected: [ArchiveJob] = [.zipTree, .zipFile, .tarTree, .tarFile]
                    var destinationNames = Set<String>()
                    var recoveryMarkers = Set<Data>()
                    for job in expected {
                        guard let receipt = try await store.read(job.rawValue + ".json"), receipt.phase == "committed",
                              receipt.fixtureID == root.lastPathComponent, receipt.outputLeaf == nil,
                              let text = receipt.recordID, let id = UUID(uuidString: text), id.uuidString == text,
                              let sourceSHA = receipt.archiveSHA256 else { throw Refusal.invalid }
                        let catalog = try await engine.inspectGeneratedPublicCatalog(recordID: id)
                        try require(catalog == receipt.catalog && catalog.state == "committed" && catalog.version == job.version
                            && catalog.requiresPublicQuarantine && catalog.purpose == job.purpose)
                        _ = try await archiveFixture(root, job: job, expected: sourceSHA, access: access)
                        try await verifyArchiveOutput(root.appendingPathComponent("source/Destination").appendingPathComponent(job.outputName),
                            job: job, root: root, access: access)
                        destinationNames.insert(job.outputName)
                        recoveryMarkers.insert(Data(("MacExplorer recovery v1\n" + id.uuidString
                            + "\nRetained until explicit cleanup.\n").utf8))
                        kept.insert(job)
                    }
                    for job in jobs where job.compressed { try require(try await store.read(job.rawValue + ".json") == nil) }
                    try await Task.detached { [access, destinationNames, recoveryMarkers] in
                        defer { withExtendedLifetime(access) {} }
                        let parent = root.appendingPathComponent("source/Destination")
                        let names = Set(try FileManager.default.contentsOfDirectory(atPath: parent.path))
                        guard destinationNames.isSubset(of: names), names.count == destinationNames.count + recoveryMarkers.count else { throw Refusal.invalid }
                        var found = Set<Data>()
                        for name in names.subtracting(destinationNames) {
                            guard name.hasPrefix(".mac-explorer-recovery-"),
                                  UUID(uuidString: String(name.dropFirst(".mac-explorer-recovery-".count))) != nil else { throw Refusal.invalid }
                            let area = parent.appendingPathComponent(name)
                            var facts = stat()
                            guard lstat(area.path, &facts) == 0, facts.st_mode & S_IFMT == S_IFDIR,
                                  facts.st_uid == geteuid(),
                                  Set(try FileManager.default.contentsOfDirectory(atPath: area.path)) == [".mac-explorer-recovery-v1"] else { throw Refusal.invalid }
                            let marker = try readGeneratedRegular(area.appendingPathComponent(".mac-explorer-recovery-v1"), maximum: 256)
                            guard recoveryMarkers.contains(marker), found.insert(marker).inserted else { throw Refusal.invalid }
                        }
                        guard found == recoveryMarkers else { throw Refusal.invalid }
                    }.value
                }
                let workspace = controller.workspace
                stage = "sourceReady"
                try await wait(seconds: 10) { workspace.sessionReady && !browser.isLoading && browser.orderingTask == nil }
                if let window = controller.window, window.frame.width < 1140 {
                    window.setContentSize(.init(width: 1140, height: window.contentLayoutRect.height))
                }
                try require(workspace.splitActive(at: .trailing))
                let target = workspace.activeBrowser
                target.recoverableFileOperations = engine
                target.navigate(to: .directory(root.appendingPathComponent("source/Destination")))
                stage = "destinationReady"
                try await wait(seconds: 10) { !target.isLoading && target.orderingTask == nil && target.canModifyCurrentFolder }
                for job in jobs {
                    if kept.contains(job) {
                        fputs("TRAVERSE_ARCHIVE_INTERNAL phase=warm job=\(job.rawValue) result=previouslyCommitted pid=\(getpid())\n", stderr)
                        continue
                    }
                    stage = "browse-" + job.rawValue
                    let sha = try await archiveFixture(root, job: job, access: access)
                    workspace.activate(browser)
                    browser.navigate(to: .archive(try ArchiveLocation(source: root.appendingPathComponent("source").appendingPathComponent(job.sourceName),
                        format: job.isZIP ? .zip : .tar)))
                    try await wait(seconds: 15) { browser.currentArchive.map { $0.current || $0.presentingPreparation } == true }
                    guard let archive = browser.currentArchive, let table = archive.table else { throw Refusal.invalid }
                    if job.compressed && archive.presentingPreparation {
                        guard let tar = archive.tarModelForVerification else { throw Refusal.invalid }
                        stage = "prepare-" + job.rawValue
                        try await wait(seconds: 15) { tar.canPrepareCompressed }
                        tar.prepareCompressed()
                        try await wait(seconds: 20) { archive.current && !archive.busy }
                    }
                    try require(archive.current && !archive.busy)
                    if let zip = archive.zipModelForVerification {
                        let selected = zip.visibleItems.filter { job.isTree || $0.name == job.entryName }
                        try require(selected.count == (job.isTree ? 3 : 1))
                        zip.selection = Set(selected.map(\.id))
                        try require(!zip.canCaptureClipboardMembers(.move))
                    } else if let tar = archive.tarModelForVerification {
                        let selected = tar.items.filter { job.isTree || $0.name == job.entryName }
                        try require(selected.count == (job.isTree ? 3 : 1))
                        tar.selection = Set(selected.map(\.id))
                    } else { throw Refusal.invalid }
                    stage = "copy-" + job.rawValue
                    controller.window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
                    controller.window?.makeFirstResponder(table)
                    try await wait(seconds: 10) { browser.canCaptureArchiveClipboard(.copy) }
                    browser.copyFileURLs(nil)
                    try await wait(seconds: 10) { browser.clipboardState.scopedItem != nil && !archive.busy }
                    workspace.activate(target)
                    controller.window?.makeFirstResponder(target.table)
                    try await wait(seconds: 10) { target.canPasteScopedItem }
                    stage = "paste-" + job.rawValue
                    let direct = job == .compressedFile
                    browser.settings.alwaysReviewArchiveCopies = !direct
                    let earlierID = target.lastRecoveryRecordID
                    target.pasteFileURLs(nil)
                    let id: UUID
                    let outputName = direct ? leaf : job.outputName
                    if direct {
                        try await wait(seconds: 45) { ApplicationArchiveExtraction.shared.canAcceptPreparedSelection
                            && target.operationTask == nil && target.lastRecoveryRecordID != earlierID }
                        guard target.lastOperationResult?.disposition == .succeeded, let recorded = target.lastRecoveryRecordID else { throw Refusal.invalid }
                        id = recorded
                    } else {
                        try await wait(seconds: 15) { ApplicationArchiveExtraction.shared.controller != nil }
                        guard let review = ApplicationArchiveExtraction.shared.controller else { throw Refusal.invalid }
                        let model = review.model
                        model.name = outputName
                        try await wait(seconds: 20) { model.canExtract }
                        try require(sameFolder(model.parent, root.appendingPathComponent("source/Destination")))
                        model.extract()
                        try await wait(seconds: 45) { !model.isRunning && model.outcome != nil && target.operationTask == nil }
                        guard model.outcome?.result.disposition == .succeeded, let recorded = model.outcome?.recordID else { throw Refusal.invalid }
                        id = recorded
                    }
                    await ApplicationArchiveExtraction.shared.closeAndDrain()
                    try await verifyArchiveOutput(root.appendingPathComponent("source/Destination").appendingPathComponent(outputName),
                        job: job, root: root, access: access)
                    let catalog = try await engine.inspectGeneratedPublicCatalog(recordID: id)
                    try require(catalog.version == job.version && catalog.purpose == job.purpose
                        && catalog.state == "committed" && catalog.requiresPublicQuarantine)
                    let receipt = archiveReceipt("committed", root: root, record: id, sha: sha, catalog: catalog,
                        outputLeaf: direct ? outputName : nil)
                    try await store.write(job.rawValue + ".json", receipt)
                    try await ReceiptStore(directory: root.appendingPathComponent("evidence"), format: store.format)
                        .write("warm-" + job.rawValue + ".json", receipt)
                    browser.clipboardState.clear()
                    fputs("TRAVERSE_ARCHIVE_INTERNAL phase=warm job=\(job.rawValue) result=committed pid=\(getpid())\n", stderr)
                }
                stage = "clipboardCommitted"
            }
            let finished = stage
            stage = "drain"
            try await drainPromiseReview(controller)
            guard await ApplicationCompressedArchives.shared.closeAndDrain() else { throw Refusal.invalid }
            try await store.write(phase == "warm" ? "warm.json" : "cold.json", archiveReceipt(finished, root: root))
            stage = finished
            fputs("TRAVERSE_ARCHIVE_INTERNAL phase=\(phase) stage=\(stage) result=appChecksSatisfied pid=\(getpid())\n", stderr)
        } catch {
            await ApplicationArchiveExtraction.shared.closeAndDrain()
            try? await drainPromiseReview(controller)
            _ = await ApplicationCompressedArchives.shared.closeAndDrain()
            fputs("TRAVERSE_ARCHIVE_INTERNAL phase=\(phase) stage=\(stage) result=refused pid=\(getpid())\n", stderr)
        }
        NSApp.terminate(nil)
    }

    /// Uses ordinary archive rows and real receiver callbacks. Only Source is
    /// opened initially; the destination must be chosen after the first drop.
    static func runArchivePromises(controller: BrowserWindowController, incoming: IncomingFolderOpening) async {
        let browser = controller.browser
        var phase = "warm", stage = "admission"
        do {
            guard GeneratedSandboxReview.archivePromiseAdmitted,
                  let root = GeneratedSandboxReview.reviewFixtureRoot else { throw Refusal.invalid }
            let directory = try await GeneratedSandboxReview.prepareFixtureStateDirectory()
            let store = ReceiptStore(directory: directory, format: "archive-promise-receiver-v1")
            let engine = browser.operationCoordinator.engine(at: store.directory.appendingPathComponent("history"))
            browser.recoverableFileOperations = engine
            let warm = try await store.read("warm.json")
            let attempt = try await store.read("warm-attempt.json")
            let file = try await store.read("file.json"), folder = try await store.read("folder.json")
            if warm != nil || (attempt != nil && file != nil && folder != nil) {
                phase = "cold"
                if let warm {
                    try require(warm.fixtureID == root.lastPathComponent && warm.phase == "promisesCommitted")
                } else {
                    // Publication receipts precede the final review checkpoint.
                    // A teardown-check failure must not repeat either drag or
                    // manufacture a passing warm result. Validate both real
                    // committed records, then use ordinary cold access/Undo.
                    try require(attempt?.fixtureID == root.lastPathComponent && attempt?.phase == "warmAttempt")
                    fputs("TRAVERSE_ARCHIVE_PROMISE phase=cold stage=retainedPublications result=ready pid=\(getpid())\n", stderr)
                }
                var outputs: [RecordedOutput] = []
                for key in ["file", "folder"] {
                    guard let receipt = try await store.read(key + ".json"), receipt.fixtureID == root.lastPathComponent,
                          let text = receipt.recordID, let id = UUID(uuidString: text), id.uuidString == text,
                          receipt.phase == "committed", receipt.catalog?.state == "committed",
                          receipt.catalog?.version == (key == "file" ? 15 : 16), receipt.catalog?.requiresPublicQuarantine == true else { throw Refusal.invalid }
                    outputs.append(.init(key: key, leaf: promiseLeaf(key), operation: "Extract ZIP", id: id, receipt: receipt))
                }
                try await coldOutputs(controller: controller, incoming: incoming, store: store, root: root,
                    outputs: outputs, label: "TRAVERSE_ARCHIVE_PROMISE", stage: &stage) { output, access in
                    try await verifyPromiseOutput(root.appendingPathComponent("source/Destination").appendingPathComponent(output.leaf),
                        folder: output.key == "folder", access: access)
                }
                stage = "promisesUndone"
            } else {
                stage = "newWarmAdmission"
                try require(attempt == nil && file == nil && folder == nil)
                stage = "awaitSourceOpen"
                fputs("TRAVERSE_ARCHIVE_PROMISE phase=warm stage=awaitSourceOpen result=ready pid=\(getpid())\n", stderr)
                let source = root.appendingPathComponent("source/Source", isDirectory: true)
                try await wait(seconds: 45) { incoming.openedCount == 1 && browser.location.directoryURL.map { sameFolder($0, source) } == true }
                let access = await browser.accessLifetime(for: [source])
                defer { withExtendedLifetime(access) {} }
                try require(access.leases.count == 1 && sameFolder(access.leases[0].url, source)
                    && !browser.folderAccess.hasSelectedAccess(to: root.appendingPathComponent("source/Destination")))
                try require(try await store.read("warm-attempt.json") == nil)
                let archive = source.appendingPathComponent("Generated.zip")
                let sha = try await preparePromiseSource(source, fixtureID: root.lastPathComponent, access: access)
                try await store.write("warm-attempt.json", Receipt("warmAttempt", fixtureID: root.lastPathComponent, format: store.format))
                ApplicationZIPBrowser.shared.show(archive, from: browser)
                guard let shown = ApplicationZIPBrowser.shared.controller, let window = shown.window else { throw Refusal.invalid }
                let model = shown.model
                try await wait(seconds: 20) { !model.isLoading && !model.isPaging && model.viewIsCurrent }
                try require(Set(model.visibleItems.map(\.name)) == ["Generated Promise.txt", "Generated Folder"])
                window.title = "Generated signed ZIP drag · " + root.lastPathComponent.prefix(8)
                window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
                for key in ["file", "folder"] {
                    guard let item = model.visibleItems.first(where: { $0.name == promiseLeaf(key) }) else { throw Refusal.invalid }
                    let previous = model.lastHandedExportForVerification?.id
                    model.selection = [item.id]
                    try await wait(seconds: 20) { model.externalExportReady && model.rowsForVerification?.selectedIDs == [item.id] }
                    stage = key + "Ready"
                    fputs("TRAVERSE_ARCHIVE_PROMISE phase=warm stage=\(stage) result=ready pid=\(getpid())\n", stderr)
                    try await wait(seconds: 600) {
                        guard let export = model.lastHandedExportForVerification, export.id != previous else { return false }
                        // An offered but unrequested promise is idle too. Wait
                        // for actual publication or terminal refusal, never
                        // mistake mouse-down admission for a completed drop.
                        return (export.completedForVerification > 0 || export.terminalForVerification) && export.drainedForVerification
                    }
                    guard let export = model.lastHandedExportForVerification,
                          export.completedForVerification == 1, export.outcomesForVerification.count == 1,
                          export.parentChoicesForVerification == (key == "file" ? 1 : 0),
                          let result = export.outcomesForVerification.first, result.result.disposition == .succeeded,
                          let record = result.recordID else { throw Refusal.invalid }
                    stage = "verify-" + key
                    let parent = root.appendingPathComponent("source/Destination", isDirectory: true)
                    let destinationAccess = await browser.accessLifetime(for: [parent])
                    try require(destinationAccess.leases.count == 1 && sameFolder(destinationAccess.leases[0].url, parent))
                    try await verifyPromiseOutput(parent.appendingPathComponent(promiseLeaf(key)), folder: key == "folder", access: destinationAccess)
                    let catalog = try await engine.inspectGeneratedPublicCatalog(recordID: record)
                    try require(catalog.version == (key == "file" ? 15 : 16) && catalog.requiresPublicQuarantine && catalog.state == "committed")
                    let receipt = Receipt("committed", fixtureID: root.lastPathComponent, recordID: record,
                        archiveSHA256: sha, format: store.format, catalog: catalog)
                    try await store.write(key + ".json", receipt)
                    fputs("TRAVERSE_ARCHIVE_PROMISE phase=warm stage=\(key)Committed result=ready pid=\(getpid())\n", stderr)
                    withExtendedLifetime(destinationAccess) {}
                }
                stage = "promisesCommitted"
            }
            let finished = stage
            stage = "drain"
            try await drainPromiseReview(controller)
            try await store.write(phase == "warm" ? "warm.json" : "cold.json",
                Receipt(finished, fixtureID: root.lastPathComponent, format: store.format))
            stage = finished
            fputs("TRAVERSE_ARCHIVE_PROMISE phase=\(phase) stage=\(stage) result=appChecksSatisfied pid=\(getpid())\n", stderr)
        } catch {
            try? await drainPromiseReview(controller)
            fputs("TRAVERSE_ARCHIVE_PROMISE phase=\(phase) stage=\(stage) result=refused pid=\(getpid())\n", stderr)
        }
        NSApp.terminate(nil)
    }

    private static func drainPromiseReview(_ controller: BrowserWindowController) async throws {
        await ApplicationArchiveExports.shared.closeAndDrain(); await ApplicationZIPBrowser.shared.stopAndDrain()
        let browsers = Array(controller.workspace.browsers.values)
        let observations = browsers.compactMap(\.directoryObservation)
        controller.suspendBrowsing()
        for browser in browsers { await browser.listingTask?.value; await browser.recoveryInspectionTask?.value }
        for observation in observations { await observation.waitUntilStopped() }
        await ArchiveTabCatalogPool.shared.closeAndDrain()
        await controller.flushSession()
        try await wait(seconds: 5) {
            ApplicationFileActivity.gate.activeCount == 0 && ApplicationArchiveExports.shared.countForVerification == 0
        }
    }

    private static func promiseLeaf(_ key: String) -> String { key == "file" ? "Generated Promise.txt" : "Generated Folder" }
    private static func preparePromiseSource(_ source: URL, fixtureID: String, access: FileAccessLifetimes) async throws -> String {
        try await Task.detached { [access] in
            defer { withExtendedLifetime(access) {} }
            let input = try JSONDecoder().decode([String: String].self,
                from: readGeneratedRegular(source.appendingPathComponent("Fixture.json"), maximum: 2048))
            guard Set(input.keys) == ["format", "fixtureID", "archiveSHA256", "action", "master"],
                  input["format"] == "archive-promise-generated-v1", input["fixtureID"] == fixtureID,
                  input["action"] == "signed-archive-promise-receiver",
                  input["master"] == "887B77DA-8583-42B1-9055-32B91A60641F",
                  let expected = input["archiveSHA256"], expected.utf8.count == 64 else { throw Refusal.invalid }
            var archive = source.appendingPathComponent("Generated.zip")
            guard digest(try readGeneratedRegular(archive, maximum: 65536)) == expected else { throw Refusal.invalid }
            var values = URLResourceValues()
            values.quarantineProperties = [kLSQuarantineAgentNameKey as String: "Traverse generated fixture",
                kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String,
                kLSQuarantineTimeStampKey as String: Date()]
            try archive.setResourceValues(values)
            guard try archive.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false,
                  digest(try readGeneratedRegular(archive, maximum: 65536)) == expected else { throw Refusal.invalid }
            return expected
        }.value
    }
    private static func verifyPromiseOutput(_ output: URL, folder: Bool, access: FileAccessLifetimes) async throws {
        try await Task.detached { [access] in
            defer { withExtendedLifetime(access) {} }
            let bodies = folder ? ["Report.txt": "Generated folder report.\n", "Deep/More.txt": "Generated nested report.\n"]
                : ["": "Generated file promise.\n"]
            let directories = folder ? ["", "Deep", "Empty"] : []
            // The independent receiver owner checks the complete literal tree,
            // including the empty folder. Here read only the fixed known nodes.
            for child in directories {
                let directory = child.isEmpty ? output : output.appendingPathComponent(child)
                var facts = stat()
                guard lstat(directory.path, &facts) == 0, facts.st_mode & S_IFMT == S_IFDIR,
                      facts.st_uid == geteuid(), facts.st_mode & 0o7777 == 0o755,
                      try directory.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false else { throw Refusal.invalid }
            }
            for (child, text) in bodies {
                let file = child.isEmpty ? output : output.appendingPathComponent(child)
                var facts = stat()
                guard lstat(file.path, &facts) == 0, facts.st_mode & S_IFMT == S_IFREG,
                      facts.st_uid == geteuid(), facts.st_mode & 0o7777 == 0o644,
                      try readGeneratedRegular(file, maximum: 1024) == Data(text.utf8),
                      try file.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false else { throw Refusal.invalid }
            }
        }.value
    }
}

@MainActor extension OperationAccessRecoverySignedVerification {
    nonisolated private static let retirementFormat = "retained-editor-v5-qa-v1"
    nonisolated private static let retirementOriginal = Data("Generated retirement original\n".utf8)
    nonisolated private static let retirementEdited = Data("Generated retirement saved\n".utf8)

    /// One fixture-bound API journey through the ordinary editor file session.
    /// The physical Saved Versions button remains a separate UI qualification.
    static func runRetainedEditorRetirement(controller: BrowserWindowController) async {
        var phase = "admission", stage = "scope"
        do {
            guard GeneratedSandboxReview.retainedEditorRetirementV5Admitted,
                  let fixture = GeneratedSandboxReview.reviewFixtureID,
                  let engine = controller.browser.recoverableFileOperations else { throw Refusal.invalid }
            let file = try await retirementDocument(fixture)
            let directory = try await GeneratedSandboxReview.prepareFixtureStateDirectory()
            let store = ReceiptStore(directory: directory, format: retirementFormat)
            let warm = try await store.read("warm.json")
            let attempt = try await store.read("warm-attempt.json")
            if let warm {
                phase = "cold"; stage = "coldAdmission"
                let cold = try await store.read("cold.json")
                try require(attempt?.phase == "warmAttempt" && attempt?.fixtureID == fixture
                    && warm.phase == "warmCommitted" && warm.fixtureID == fixture
                    && cold == nil)
                try await retirementCold(engine: engine, file: file, fixture: fixture, store: store, warm: warm)
                stage = "coldVerified"
            } else {
                phase = "warm"; stage = "warmAdmission"
                try require(attempt == nil)
                try await store.write("warm-attempt.json", Receipt("warmAttempt", fixtureID: fixture,
                    format: retirementFormat))
                stage = "warmAttempt"
                try await retirementWarm(controller: controller, engine: engine, file: file,
                    fixture: fixture, store: store, stage: &stage)
                stage = "warmCommitted"
            }
            fputs("TRAVERSE_EDITOR_RETIREMENT_V5 phase=\(phase) stage=\(stage) result=appChecksSatisfied pid=\(getpid())\n", stderr)
        } catch {
            // A partial warm attempt never becomes an automatic second Trash call.
            fputs("TRAVERSE_EDITOR_RETIREMENT_V5 phase=\(phase) stage=\(stage) result=refused pid=\(getpid())\n", stderr)
        }
        NSApplication.shared.terminate(nil)
    }

    /// Inspect the one spent warm attempt under a distinct launch selector.
    /// This does not retry the warm route or synthesize its missing receipt.
    static func runRetainedEditorReadOnly(controller: BrowserWindowController) async {
        var stage = "scope"
        do {
            guard GeneratedSandboxReview.retainedEditorReadOnlyAdmitted,
                  let fixture = GeneratedSandboxReview.reviewFixtureID,
                  let engine = controller.browser.recoverableFileOperations else { throw Refusal.invalid }
            let directory = try await GeneratedSandboxReview.prepareFixtureStateDirectory()
            let store = ReceiptStore(directory: directory, format: retirementFormat)
            stage = "receiptAdmission"
            let attempt = try await store.read("warm-attempt.json")
            let warm = try await store.read("warm.json")
            let cold = try await store.read("cold.json")
            let previous = try await store.read("read-only.json")
            try require(attempt?.phase == "warmAttempt" && attempt?.fixtureID == fixture
                && attempt?.recordID == nil && warm == nil && cold == nil && previous == nil)

            stage = "documentAdmission"
            let file = try await retirementDocument(fixture)
            try await verifyRetirementDocument(file)
            let session = LocalEditorFileSession(engine: engine)
            defer { try? session.closeAfterDrain() }
            let opened = try await session.open(file)
            try require(opened.url == file && opened.contents.encoded == retirementEdited)
            let page = try await session.revisions()
            guard page.records.count == 1, page.nextRecordID == nil,
                  let summary = page.records.first, summary.targetURL == file else { throw Refusal.invalid }
            stage = "selectedInspect"
            let inspection = try await session.inspectRevision(summary.recordID)
            try require(inspection.recordID == summary.recordID && inspection.targetURL == file
                && inspection.state == summary.state && inspection.retention == summary.retention
                && inspection.undoDisposition == summary.undoDisposition
                && !session.isWorking && engine.isIdleForCopyPreview)
            let rebound = try await retirementDocument(fixture)
            try require(rebound == file)
            try await verifyRetirementDocument(file)
            stage = "receiptWrite"
            try await store.write("read-only.json", Receipt("readOnlyInspected", fixtureID: fixture,
                recordID: summary.recordID, format: retirementFormat))
            stage = "readOnlyInspected"
            let undoEnded = inspection.undoDisposition == .endedByRetirement
            fputs("TRAVERSE_EDITOR_RETIREMENT_V5 phase=readOnly stage=\(stage) result=inspected state=\(inspection.state.rawValue) retention=\(inspection.retention.rawValue) metadataIsDurable=\(inspection.metadataIsDurable) canUndo=\(inspection.canUndo) undoEnded=\(undoEnded) documentUnchanged=true pid=\(getpid())\n", stderr)
        } catch {
            fputs("TRAVERSE_EDITOR_RETIREMENT_V5 phase=readOnly stage=\(stage) result=refused pid=\(getpid())\n", stderr)
        }
        NSApplication.shared.terminate(nil)
    }

    private static func retirementDocument(_ fixture: String) async throws -> URL {
        guard UUID(uuidString: fixture)?.uuidString == fixture else { throw Refusal.invalid }
        return try await Task.detached {
            guard let data = GeneratedSandboxReview.retainedEditorBoundDataRoot else { throw Refusal.invalid }
            let documents = data.appendingPathComponent("Documents", isDirectory: true)
            guard FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.standardizedFileURL.path
                    == documents.standardizedFileURL.path else { throw Refusal.invalid }
            return documents.appendingPathComponent(fixture, isDirectory: true)
                .appendingPathComponent("Generated Retirement.txt")
        }.value
    }

    private static func prepareRetirementDocument(_ file: URL) async throws {
        try await Task.detached {
            let documents = file.deletingLastPathComponent().deletingLastPathComponent()
            if mkdir(documents.path, 0o700) != 0 && errno != EEXIST { throw Refusal.invalid }
            var facts = stat()
            guard lstat(documents.path, &facts) == 0, facts.st_mode & S_IFMT == S_IFDIR,
                  facts.st_uid == geteuid(), facts.st_mode & 0o022 == 0 else { throw Refusal.invalid }
            let root = file.deletingLastPathComponent()
            guard mkdir(root.path, 0o700) == 0 else { throw Refusal.invalid }
            guard lstat(root.path, &facts) == 0, facts.st_mode & S_IFMT == S_IFDIR,
                  facts.st_uid == geteuid(), facts.st_mode & 0o077 == 0 else { throw Refusal.invalid }
            try retirementOriginal.write(to: file, options: .withoutOverwriting)
            guard chmod(file.path, 0o600) == 0,
                  try readGeneratedRegular(file, maximum: 1024) == retirementOriginal else { throw Refusal.invalid }
        }.value
    }

    private static func verifyRetirementDocument(_ file: URL) async throws {
        try await Task.detached {
            let root = file.deletingLastPathComponent()
            var facts = stat(), parent = stat()
            guard lstat(root.deletingLastPathComponent().path, &parent) == 0,
                  parent.st_mode & S_IFMT == S_IFDIR, parent.st_uid == geteuid(),
                  parent.st_mode & 0o022 == 0,
                  lstat(root.path, &facts) == 0, facts.st_mode & S_IFMT == S_IFDIR,
                  facts.st_uid == geteuid(), facts.st_mode & 0o077 == 0,
                  try readGeneratedRegular(file, maximum: 1024) == retirementEdited else { throw Refusal.invalid }
        }.value
    }

    /// The prospective one-call scope is at most 16 generated entries/64 KiB.
    /// The engine independently revalidates the complete tree at mutation time.
    private static func requireTinyRetainedDirectory(_ root: URL) async throws {
        try await Task.detached {
            var pending = [root], entries = 0, bytes: Int64 = 0
            while let item = pending.popLast() {
                var facts = stat()
                guard lstat(item.path, &facts) == 0, facts.st_uid == geteuid() else { throw Refusal.invalid }
                entries += 1
                guard entries <= 16 else { throw Refusal.invalid }
                switch facts.st_mode & S_IFMT {
                case S_IFDIR:
                    let children = try FileManager.default.contentsOfDirectory(at: item,
                        includingPropertiesForKeys: nil, options: [])
                    guard children.count <= 16 - entries else { throw Refusal.invalid }
                    pending.append(contentsOf: children)
                case S_IFREG:
                    guard facts.st_nlink == 1, facts.st_size >= 0,
                          facts.st_size <= 65_536 - bytes else { throw Refusal.invalid }
                    bytes += facts.st_size
                default: throw Refusal.invalid
                }
            }
        }.value
    }

    private static func retirementWarm(controller: BrowserWindowController, engine: RecoverableFileOperations,
        file: URL, fixture: String, store: ReceiptStore, stage: inout String) async throws {
        try await prepareRetirementDocument(file)
        stage = "generatedDocument"
        let session = LocalEditorFileSession(engine: engine)
        defer { try? session.closeAfterDrain() }
        let opened = try await session.open(file)
        try require(opened.contents.encoded == retirementOriginal)
        let visible = TextDocumentState(value: opened.contents, binding: opened.binding)
        let edit = try visible.beginEdit()
        try visible.acceptEdit(edit, value: TextDocumentValue.original(retirementEdited))
        guard let snapshot = try visible.beginSave() else { throw Refusal.invalid }
        let coordinator = controller.browser.operationCoordinator
        try await coordinator.prepareOperationState(for: engine)
        stage = "savePrepared"
        let saved: (UUID, TextDocumentBinding)
        do {
            let owner = UUID()
            guard coordinator.begin(owner: owner) else { throw Refusal.invalid }
            defer { coordinator.finish(owner: owner) }
            guard case .confirmed(let generation, let binding, let target, let recordID, let baselineAdopted)
                    = await session.saveOriginal(snapshot),
                  generation == snapshot.id, target == file, let recordID, !baselineAdopted else { throw Refusal.invalid }
            saved = (recordID, binding)
        }
        try visible.finishSave(snapshot, result: .confirmed(saved.1))
        stage = "saved"
        try await verifyRetirementDocument(file)
        let before = try await session.inspectRevision(saved.0)
        try require(before.state == .committed && before.retention == .retained
            && before.metadataIsDurable && before.canUndo
            && before.recoveryLocation.deletingLastPathComponent().standardizedFileURL.path
                == file.deletingLastPathComponent().standardizedFileURL.path)
        let retired: LocalTextRetirementResult
        do {
            let owner = UUID()
            guard coordinator.begin(owner: owner) else { throw Refusal.invalid }
            defer { coordinator.finish(owner: owner) }
            let plan = try await session.prepareRetirement(saved.0)
            try require(plan.review.canCleanup && plan.review.areas.count == 1
                && plan.review.areas[0].url == before.recoveryLocation)
            try await requireTinyRetainedDirectory(before.recoveryLocation)
            let rebound = try await retirementDocument(fixture)
            try require(rebound == file)
            stage = "nativeDispatch"
            retired = try await session.retire(plan)
        }
        stage = "nativeReturned"
        // macOS may return a raw URL without a directory hint. The engine
        // preserves both that observation and its confirmed directory URL.
        try require(retired.recordID == saved.0 && retired.status == .succeeded
            && retired.retention == .retired && retired.undoEnded == true
            && retired.knownLocations.count >= 2
            && retired.knownLocations[0] == before.recoveryLocation
            && retired.unconfirmedReportedLocations.isEmpty)
        let after = try await session.inspectRevision(saved.0)
        try require(retirementConfirmed(after, recordID: saved.0, file: file)
            && !session.isWorking && engine.isIdleForCopyPreview && coordinator.activeOwner == nil)
        try await verifyRetirementDocument(file)
        stage = "warmReceipt"
        try await store.write("warm.json", Receipt("warmCommitted", fixtureID: fixture,
            recordID: saved.0, format: retirementFormat))
    }

    private static func retirementCold(engine: RecoverableFileOperations, file: URL,
        fixture: String, store: ReceiptStore, warm: Receipt) async throws {
        guard let raw = warm.recordID, let recordID = UUID(uuidString: raw),
              recordID.uuidString == raw else { throw Refusal.invalid }
        let rebound = try await retirementDocument(fixture)
        try require(rebound == file)
        let session = LocalEditorFileSession(engine: engine, selectedHistoricalRecordID: recordID)
        defer { try? session.closeAfterDrain() }
        let inspection = try await session.inspectRevision(recordID)
        try require(retirementConfirmed(inspection, recordID: recordID, file: file)
            && !session.isWorking && engine.isIdleForCopyPreview)
        try await verifyRetirementDocument(file)
        try await store.write("cold.json", Receipt("coldVerified", fixtureID: fixture,
            recordID: recordID, format: retirementFormat))
    }

    private static func retirementConfirmed(_ value: LocalTextRevisionInspection,
        recordID: UUID, file: URL) -> Bool {
        value.recordID == recordID && value.targetURL == file && value.state == .committed
            && value.retention == .retired && value.metadataIsDurable && !value.canUndo
            && value.undoDisposition == .endedByRetirement
    }
}
#endif

#if TRAVERSE_ARCHIVE_DRIVE_QA && !TRAVERSE_SFTP_EDITOR_QA && !DEBUG
import AppKit
import CoreServices
import CryptoKit
@_spi(Qualification) import FileOperations
import LocalStorage

/// The authored phase of the existing signed access/recovery checks. It drives
/// the real creation review, native editor and browser recovery command. There
/// is no alternate writer or executable command supplied by fixture data.
@MainActor enum OperationAccessRecoverySignedVerification {
    private enum Refusal: Error { case check(String) }
    private struct Observation: Codable, Equatable, Sendable {
        let sha256: String
        let bytes: Int
        let publiclyMarked: Bool
        let device: Int64
        let inode: UInt64
        let mode: UInt32
        let modifiedSeconds: Int64
        let modifiedNanoseconds: Int64
    }
    private struct Member: Codable, Equatable, Sendable {
        let kind: String
        let bytes: Int
        let sha256: String?
    }
    private struct Step: Codable, Sendable {
        let recordID: UUID
        let kind: String
        let format: String
        let output: String
        let before: Observation?
        let after: Observation
        let membersBefore: [String: Member]?
        let membersAfter: [String: Member]?
    }
    private struct Receipt: Codable, Sendable {
        let phase: String
        let pid: Int32
        let inputs: [String: Observation]
        let steps: [Step]
    }
    private struct Outcome: Codable, Sendable {
        let passed: Bool
        let phase: String
        let stage: String
        let refusal: String?
        let pid: Int32
    }
    private struct DriveReceipt: Codable, Sendable {
        let jobID: UUID
        let phase: String
        let unresolved: Bool
        let beforeSHA256: String
        let afterSHA256: String
        let nativeMutationHeld: Bool
    }
    private struct PromiseStep: Codable, Sendable {
        let recordID: UUID
        let route: String
        let nodes: [String: Observation]
    }
    private struct PromiseReceipt: Codable, Sendable {
        let phase: String
        let pid: Int32
        let inputs: [String: Observation]
        let steps: [PromiseStep]
    }
    private struct PromiseRoute: Sendable {
        let format: String
        let kind: String
        let destination: String
        var id: String { format + "/" + kind }
        var leaf: String { kind == "file" ? "Generated Promise.txt" : "Generated Folder" }
    }
    private static let promiseRoutes: [PromiseRoute] = [
        ("tar", "Finder TAR Destination"), ("tar.gz", "Finder GZIP Destination"),
        ("tar.bz2", "Finder BZIP2 Destination")
    ].flatMap { format, destination in ["file", "folder"].map {
        PromiseRoute(format: format, kind: $0, destination: destination)
    } }
    nonisolated private static let expectedInputs = [
        "Source/Notes.txt": Data("before\n".utf8),
        "Source/Nested/Config.json": Data("{\"generated\":true}\n".utf8)
    ]
    private static func require(_ value: Bool, _ code: String) throws {
        if !value { throw Refusal.check(code) }
    }
    private static func wait(_ code: String, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !ready() {
            try Task.checkCancellation()
            guard .now < deadline else { throw Refusal.check(code) }
            try await Task.sleep(for: .milliseconds(15))
        }
    }
    private nonisolated static func observe(_ file: URL) throws -> Observation {
        var before = stat(), after = stat()
        guard lstat(file.path, &before) == 0 else { throw Refusal.check("generated-file-observation") }
        guard let bytes = OperationAccessFixtureIO.readRegular(file, maximum: 1 << 20) else {
            throw Refusal.check("bounded-generated-file")
        }
        // Do not reuse a URL's resource cache across archive replacement.
        let fresh = URL(fileURLWithPath: file.path)
        let properties = try fresh.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
        guard lstat(file.path, &after) == 0, before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              before.st_size == after.st_size, before.st_mode == after.st_mode,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else {
            throw Refusal.check("generated-file-changed-during-observation")
        }
        return Observation(sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
            bytes: bytes.count, publiclyMarked: properties?.isEmpty == false,
            device: Int64(after.st_dev), inode: after.st_ino, mode: UInt32(after.st_mode),
            modifiedSeconds: Int64(after.st_mtimespec.tv_sec), modifiedNanoseconds: Int64(after.st_mtimespec.tv_nsec))
    }
    private static func observeFile(_ file: URL) async throws -> Observation {
        try await Task.detached { try observe(file) }.value
    }
    private static func inputs(_ fixture: URL) async throws -> [String: Observation] {
        try await Task.detached {
            var result: [String: Observation] = [:]
            for (name, expected) in expectedInputs {
                let file = fixture.appendingPathComponent(name)
                guard OperationAccessFixtureIO.readRegular(file, maximum: 4096) == expected else {
                    throw Refusal.check("generated-source-content")
                }
                result[name] = try observe(file)
            }
            guard Set(try FileManager.default.contentsOfDirectory(atPath: fixture.appendingPathComponent("Source").path))
                    == Set(["Notes.txt", "Nested", "Empty"]),
                  try FileManager.default.contentsOfDirectory(atPath: fixture.appendingPathComponent("Source/Nested").path)
                    == ["Config.json"] else { throw Refusal.check("exact-generated-source-tree") }
            var empty = stat()
            let folder = fixture.appendingPathComponent("Source/Empty")
            guard lstat(folder.path, &empty) == 0, empty.st_mode & S_IFMT == S_IFDIR,
                  empty.st_uid == geteuid(),
                  try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty else {
                throw Refusal.check("generated-empty-folder")
            }
            return result
        }.value
    }
    private static func requireInputs(_ fixture: URL, unchanged before: [String: Observation]) async throws {
        let after = try await inputs(fixture)
        try require(after == before, "source-inputs-preserved")
    }
    private static func markGeneratedInputs(_ fixture: URL) async throws {
        let initial = try await inputs(fixture)
        try require(initial.values.allSatisfy { !$0.publiclyMarked }, "fresh-generated-input-marks")
        try await Task.detached {
            for name in expectedInputs.keys {
                var file = fixture.appendingPathComponent(name)
                var values = URLResourceValues()
                values.quarantineProperties = [
                    kLSQuarantineAgentNameKey as String: "Traverse Generated Archive Check",
                    kLSQuarantineTimeStampKey as String: Date()
                ]
                try file.setResourceValues(values)
                guard try observe(file).publiclyMarked else { throw Refusal.check("generated-public-mark") }
            }
        }.value
    }
    private static func write<T: Encodable & Sendable>(_ value: T, name: String, root: URL) async throws {
        try await Task.detached {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(value)
            guard data.count <= 1 << 20, !name.contains("/"), name.hasSuffix(".json") else {
                throw Refusal.check("receipt-size-or-name")
            }
            let directory = root.appendingPathComponent("evidence")
            let parent = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard parent >= 0 else { throw Refusal.check("receipt-parent") }
            defer { close(parent) }
            var facts = stat()
            guard fstat(parent, &facts) == 0, facts.st_uid == geteuid(), facts.st_mode & 0o077 == 0 else {
                throw Refusal.check("receipt-owner")
            }
            let fd = openat(parent, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw Refusal.check("receipt-replay") }
            defer { close(fd) }
            var offset = 0
            while offset < data.count {
                let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!.advanced(by: offset), data.count - offset) }
                guard written > 0 else { throw Refusal.check("receipt-write") }
                offset += written
            }
            guard fsync(fd) == 0, fsync(parent) == 0 else { throw Refusal.check("receipt-durability") }
        }.value
    }
    private static func nativeEditor() -> NativeTextEditorWindow? {
        let editors = NSApp.windows.filter(\.isVisible).compactMap { $0.windowController as? NativeTextEditorWindow }
        return editors.count == 1 ? editors.first : nil
    }
    private static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }
    private static func copyChoice(_ native: NativeTextEditorWindow, name: String?, cancel: Bool) async throws {
        native.saveAsButton.performClick(nil)
        try await wait("native-copy-review") { native.window?.attachedSheet != nil }
        guard let sheet = native.window?.attachedSheet, let content = sheet.contentView else {
            throw Refusal.check("native-copy-sheet")
        }
        if let name {
            guard let field = descendants(content).compactMap({ $0 as? NSTextField })
                .first(where: { $0.accessibilityLabel() == "Archive copy name" }) else {
                throw Refusal.check("native-copy-name")
            }
            try require(sheet.makeFirstResponder(field), "native-copy-focus")
            field.selectText(nil)
            guard let editor = field.currentEditor() as? NSTextView else { throw Refusal.check("native-copy-editor") }
            editor.insertText(name, replacementRange: .init(location: 0, length: editor.string.utf16.count))
            _ = sheet.makeFirstResponder(nil)
            try require(field.stringValue == name, "native-copy-typed-name")
        }
        guard let button = descendants(content).compactMap({ $0 as? NSButton })
            .first(where: { $0.title == (cancel ? "Cancel" : "Save Copy") }) else {
            throw Refusal.check("native-copy-button")
        }
        button.performClick(nil)
        try await wait("native-copy-sheet-finished") { native.window?.attachedSheet == nil }
    }
    private static func openEditor(_ output: URL, format: ArchiveCreationFormat,
        browser: BrowserViewController) async throws {
        let access = await browser.accessLifetime(for: [output])
        if format == .zip {
            let reader = ZIPArchiveReader(activity: ApplicationFileActivity.gate)
            let session = try await reader.open(output, retaining: access)
            do {
                let folder = try await session.folder(at: ["Source"])
                let page = try await session.page(in: folder)
                guard let item = page.items.first(where: { $0.name == "Notes.txt" }) else { throw Refusal.check("zip-note") }
                let selection = try await session.selectionForTextPreview(item.id)
                ApplicationLocalTextEditors.shared.openArchiveText(selection, source: output,
                    path: "Source/Notes.txt", reader: reader, retaining: access, from: browser)
                try await wait("zip-native-editor") { nativeEditor()?.surface.textView.string == "before\n" }
                await session.close()
            } catch { await session.close(); throw error }
        } else {
            let reader = ApplicationCompressedArchives.shared.reader(excluding: AppStorageLocations.protectedDirectories)
            if format != .tar { try await ApplicationCompressedArchives.shared.prepareStorage() }
            let session = try await (format == .tar ? reader.open(output, retaining: access)
                : reader.prepareCompressed(output, retaining: access))
            do {
                let folder = try await session.folder(at: ["Source"])
                let page = try await session.page(in: folder)
                guard let item = page.items.first(where: { $0.name == "Notes.txt" }) else { throw Refusal.check("tar-note") }
                let selection = try await session.selectionForTextPreview(item.id)
                ApplicationLocalTextEditors.shared.openArchiveText(selection, source: output,
                    path: "Source/Notes.txt", reader: reader, retaining: access, from: browser)
                try await wait("tar-native-editor") { nativeEditor()?.surface.textView.string == "before\n" }
                await session.close()
            } catch { await session.close(); throw error }
        }
    }
    private static func retainedStep(_ id: UUID, kind: String, format: ArchiveCreationFormat,
        file: URL, before: Observation?, engine: RecoverableFileOperations,
        membersBefore: [String: Member]? = nil, membersAfter: [String: Member]? = nil) async throws -> Step {
        let history = try await engine.inspectExistingHistory()
        guard let record = history.records.first(where: { $0.id == id }) else { throw Refusal.check("record-missing") }
        try require(record.state == "committed" && record.canUndo && !record.canRecover,
            "committed-record-not-uncertain")
        if kind == "update" || kind.hasPrefix("member-") {
            try require(!record.canRestoreOriginalArchive && record.operation == "Update " + format.displayName,
                "format-specific-update-contract")
        }
        let observation = try await observeFile(file)
        try require(observation.publiclyMarked && observation.bytes <= 1 << 20, "authored-public-mark")
        return Step(recordID: id, kind: kind, format: format.rawValue,
            output: file.lastPathComponent, before: before, after: observation,
            membersBefore: membersBefore, membersAfter: membersAfter)
    }
    private static func formats(for suite: GeneratedArchiveDriveReview.Suite) -> [ArchiveCreationFormat] {
        let tarFormats: [ArchiveCreationFormat] = [.tar, .tarGzip, .tarBzip2]
        return suite == .authored ? [.zip] + tarFormats : tarFormats
    }
    private static let memberActions = ["new-folder", "new-file", "add", "replace", "duplicate", "rename", "batch-rename",
                                        "group", "copy", "cut", "delegate-drag", "remove"]
    private static func members(of file: URL, format: ArchiveCreationFormat) async throws -> [String: Member] {
        let reader = ApplicationCompressedArchives.shared.reader(excluding: AppStorageLocations.protectedDirectories)
        if format != .tar { try await ApplicationCompressedArchives.shared.prepareStorage() }
        let session = try await (format == .tar ? reader.open(file) : reader.prepareCompressed(file))
        do {
            let page = try await session.searchNames("")
            try require(!page.hasNext && page.total <= 32, "bounded-member-namespace")
            var result: [String: Member] = [:]
            for item in page.items {
                try require(result[item.path] == nil, "unique-member-path")
                switch item.kind {
                case .directory:
                    result[item.path] = Member(kind: "directory", bytes: 0, sha256: nil)
                case .file:
                    let selection = try await session.selectionForTextPreview(item.id)
                    let document = try await reader.openTextForEdit(selection)
                    let bytes = Data(document.contents.text.utf8)
                    try require(bytes.count <= 1024 && UInt64(bytes.count) == item.logicalBytes, "bounded-member-text")
                    result[item.path] = Member(kind: "file", bytes: bytes.count,
                        sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
                default: throw Refusal.check("unexpected-generated-member-kind")
                }
            }
            await session.close()
            return result
        } catch { await session.close(); throw error }
    }
    private static func textMember(_ text: String) -> Member {
        let bytes = Data(text.utf8)
        return Member(kind: "file", bytes: bytes.count,
            sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
    }
    private static func initialMembers(notes: String) -> [String: Member] {
        let directory = Member(kind: "directory", bytes: 0, sha256: nil)
        return ["Source": directory, "Source/Empty": directory, "Source/Nested": directory,
            "Source/Nested/Config.json": textMember("{\"generated\":true}\n"),
            "Source/Notes.txt": textMember(notes)]
    }
    private static func memberSuffix(_ selection: GeneratedArchiveDriveReview.Selection,
        browser: BrowserViewController, engine: RecoverableFileOperations, inputs: [String: Observation],
        steps: inout [Step], stage: inout String) async throws {
        let directory = Member(kind: "directory", bytes: 0, sha256: nil)
        let config = textMember("{\"generated\":true}\n")
        for format in formats(for: .tarMembers) {
            let source = selection.fixtureRoot.appendingPathComponent("Review." + format.rawValue)
            var expected = initialMembers(notes: "before\nsigned edit " + format.rawValue + "\n")
            func move(_ from: String, to: String) throws {
                guard let member = expected.removeValue(forKey: from), expected[to] == nil else {
                    throw Refusal.check("fixed-member-sequence")
                }
                expected[to] = member
            }
            for action in memberActions {
                stage = format.rawValue + "/member-" + action
                try require(try await members(of: source, format: format) == expected, "exact-members-before-action")
                let beforeMembers = expected
                let before = try await observeFile(source)
                let id: UUID
                switch action {
                case "new-folder":
                    id = try await TARMemberActionDriver.perform(.newFolder, source: source, browser: browser,
                        folder: ["Source"], name: "Destination")
                    expected["Source/Destination"] = directory
                case "new-file":
                    id = try await TARMemberActionDriver.perform(.newFile, source: source, browser: browser,
                        folder: ["Source"], name: "Created.json")
                    expected["Source/Created.json"] = textMember("")
                    try await wait("created-member-native-editor") {
                        guard let document = ApplicationLocalTextEditors.shared.archiveDocumentForVerification(
                            source: source, path: "Source/Created.json") else { return false }
                        return document.opened.archiveURL == source && document.opened.archivePath == "Source/Created.json"
                            && nativeEditor() === document.window && document.window.surface.textView.string == ""
                            && document.window.language.titleOfSelectedItem == "JSON"
                    }
                    guard let editor = nativeEditor(), editor.window?.isDocumentEdited == false else {
                        throw Refusal.check("created-member-editor-is-clean")
                    }
                    editor.window?.performClose(nil)
                    try await wait("created-member-editor-close-drain") {
                        ApplicationLocalTextEditors.shared.documentReservationCount == 0
                            && !ApplicationLocalTextEditors.shared.hasFileWork
                    }
                case "add":
                    id = try await TARMemberActionDriver.perform(.add, source: source, browser: browser,
                        folder: ["Source"], addedSource: selection.fixtureRoot.appendingPathComponent("Source/Nested/Config.json"),
                        nativeAddDrop: true)
                    expected["Source/Config.json"] = config
                case "replace":
                    id = try await TARMemberActionDriver.perform(.add, source: source, browser: browser,
                        folder: ["Source"], addedSource: selection.fixtureRoot.appendingPathComponent("Source/Notes.txt"), replaceFiles: true)
                    expected["Source/Notes.txt"] = textMember("before\n")
                case "duplicate":
                    id = try await TARMemberActionDriver.perform(.duplicate, source: source, browser: browser,
                        folder: ["Source"], names: ["Config.json"])
                    expected["Source/Config (1).json"] = config
                case "rename":
                    id = try await TARMemberActionDriver.perform(.rename, source: source, browser: browser,
                        folder: ["Source"], names: ["Notes.txt"], name: "Renamed.txt")
                    try move("Source/Notes.txt", to: "Source/Renamed.txt")
                case "batch-rename":
                    id = try await TARMemberActionDriver.perform(.rename, source: source, browser: browser,
                        folder: ["Source"], names: ["Renamed.txt", "Config (1).json"], batchPrefix: "Batch ")
                    try move("Source/Renamed.txt", to: "Source/Batch Renamed.txt")
                    try move("Source/Config (1).json", to: "Source/Batch Config (1).json")
                case "group":
                    id = try await TARMemberActionDriver.perform(.group, source: source, browser: browser,
                        folder: ["Source"], names: ["Batch Renamed.txt", "Batch Config (1).json"], name: "Grouped")
                    expected["Source/Grouped"] = directory
                    try move("Source/Batch Renamed.txt", to: "Source/Grouped/Batch Renamed.txt")
                    try move("Source/Batch Config (1).json", to: "Source/Grouped/Batch Config (1).json")
                case "copy":
                    id = try await TARMemberActionDriver.transfer(.copy, source: source, browser: browser,
                        from: ["Source", "Grouped"], names: ["Batch Renamed.txt"], destination: ["Source", "Destination"])
                    expected["Source/Destination/Batch Renamed.txt"] = textMember("before\n")
                case "cut":
                    id = try await TARMemberActionDriver.transfer(.cut, source: source, browser: browser,
                        from: ["Source", "Grouped"], names: ["Batch Config (1).json"], destination: ["Source", "Destination"])
                    try move("Source/Grouped/Batch Config (1).json", to: "Source/Destination/Batch Config (1).json")
                case "delegate-drag":
                    id = try await TARMemberActionDriver.transfer(.drag, source: source, browser: browser,
                        from: ["Source"], names: ["Config.json"], destination: ["Source", "Destination"])
                    try move("Source/Config.json", to: "Source/Destination/Config.json")
                case "remove":
                    id = try await TARMemberActionDriver.perform(.remove, source: source, browser: browser,
                        folder: ["Source", "Grouped"], names: ["Batch Renamed.txt"])
                    try require(expected.removeValue(forKey: "Source/Grouped/Batch Renamed.txt") != nil, "fixed-removed-member")
                default: throw Refusal.check("fixed-member-action")
                }
                let actual = try await members(of: source, format: format)
                try require(actual == expected, "exact-members-after-action")
                steps.append(try await retainedStep(id, kind: "member-" + action, format: format,
                    file: source, before: before, engine: engine, membersBefore: beforeMembers, membersAfter: actual))
                try await requireInputs(selection.fixtureRoot, unchanged: inputs)
                try await write(Receipt(phase: format.rawValue + "-member-" + action, pid: getpid(), inputs: inputs, steps: steps),
                    name: "authored-prefix-" + String(steps.count) + ".json", root: selection.caseRoot)
            }
        }
    }
    private static func promiseReport(_ event: String, _ values: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: ["event": event, "values": values,
            "monotonicSeconds": ProcessInfo.processInfo.systemUptime], options: [.sortedKeys]) else { return }
        FileHandle.standardOutput.write(Data("TRAVERSE_PROMISE ".utf8) + data + Data([10]))
    }
    private static func promiseInputs(_ selection: GeneratedArchiveDriveReview.Selection) async throws -> [String: Observation] {
        try await Task.detached {
            let names = ["Promise.tar", "Promise.tar.gz", "Promise.tar.bz2"]
            let parents = ["Finder TAR Destination", "Finder GZIP Destination", "Finder BZIP2 Destination"]
            let entries = Set(try FileManager.default.contentsOfDirectory(atPath: selection.fixtureRoot.path))
            if entries.contains(".DS_Store") {
                var facts = stat()
                let metadata = selection.fixtureRoot.appendingPathComponent(".DS_Store")
                guard lstat(metadata.path, &facts) == 0, facts.st_mode & S_IFMT == S_IFREG,
                      facts.st_uid == geteuid(), facts.st_nlink == 1, facts.st_mode & 0o111 == 0,
                      facts.st_size <= 64 << 10 else {
                    throw Refusal.check("promise-finder-metadata")
                }
            }
            guard entries.subtracting([".DS_Store"]) == Set(names + parents) else {
                throw Refusal.check("promise-exact-fixture-root")
            }
            let result = try Dictionary(uniqueKeysWithValues: names.map { ($0, try observe(selection.fixtureRoot.appendingPathComponent($0))) })
            guard let hashes = selection.promiseSourceSHA256,
                  result.mapValues(\.sha256) == hashes,
                  result.values.reduce(0, { $0 + $1.bytes }) == selection.promiseInputBytesTotal else {
                throw Refusal.check("promise-presealed-source-hashes")
            }
            return result
        }.value
    }
    private static func promiseNodes(_ route: PromiseRoute, selection: GeneratedArchiveDriveReview.Selection) async throws -> [String: Observation] {
        try await Task.detached {
            let parent = selection.fixtureRoot.appendingPathComponent(route.destination)
            let bodies = route.kind == "file" ? ["Generated Promise.txt": "Generated first root\n"]
                : ["Generated Folder/Report.txt": "Generated folder member\n",
                   "Generated Folder/Deep/More.txt": "Generated nested member\n"]
            var result: [String: Observation] = [:]
            for (name, text) in bodies {
                let file = parent.appendingPathComponent(name)
                guard OperationAccessFixtureIO.readRegular(file, maximum: 1024) == Data(text.utf8) else {
                    throw Refusal.check("promise-delivered-content")
                }
                result[name] = try observe(file)
            }
            if route.kind == "folder" {
                let folders = ["Generated Folder": ["Report.txt", "Deep", "Empty"],
                               "Generated Folder/Deep": ["More.txt"], "Generated Folder/Empty": []]
                for (name, children) in folders {
                    let file = parent.appendingPathComponent(name)
                    var before = stat(), after = stat()
                    guard lstat(file.path, &before) == 0, before.st_uid == geteuid(), before.st_mode & S_IFMT == S_IFDIR,
                          Set(try FileManager.default.contentsOfDirectory(atPath: file.path)) == Set(children) else {
                        throw Refusal.check("promise-delivered-directory")
                    }
                    let marked = try URL(fileURLWithPath: file.path).resourceValues(forKeys: [.quarantinePropertiesKey])
                        .quarantineProperties?.isEmpty == false
                    guard lstat(file.path, &after) == 0, before.st_dev == after.st_dev, before.st_ino == after.st_ino,
                          before.st_mode == after.st_mode, before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
                          before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else {
                        throw Refusal.check("promise-directory-changed-during-observation")
                    }
                    result[name] = Observation(sha256: "", bytes: 0, publiclyMarked: marked,
                        device: Int64(after.st_dev), inode: after.st_ino, mode: UInt32(after.st_mode),
                        modifiedSeconds: Int64(after.st_mtimespec.tv_sec), modifiedNanoseconds: Int64(after.st_mtimespec.tv_nsec))
                }
            }
            guard result.values.allSatisfy(\.publiclyMarked) else { throw Refusal.check("promise-public-property") }
            return result
        }.value
    }
    private static func promiseWarm(_ selection: GeneratedArchiveDriveReview.Selection,
        browser: BrowserViewController, engine: RecoverableFileOperations, stage: inout String) async throws {
        try require(GeneratedArchiveDriveReview.tarPromisesForwardAdmitted && TARPromiseExportFeature.available
            && !ArchiveCreationActivation.available && !TARArchiveEditingFeature.available
            && !ZIPMemberRenameFeature.available, "promise-only-forward-capabilities")
        let fresh = try await promiseInputs(selection)
        let freshHistory = try await engine.inspectExistingHistory()
        try require(fresh.values.allSatisfy { !$0.publiclyMarked }
            && freshHistory.records.isEmpty, "promise-fresh-source-and-history")
        try await write(PromiseReceipt(phase: "warm-attempt", pid: getpid(), inputs: fresh, steps: []),
            name: "promise-warm-attempt.json", root: selection.caseRoot)
        try await Task.detached {
            for name in fresh.keys {
                var source = selection.fixtureRoot.appendingPathComponent(name), values = URLResourceValues()
                values.quarantineProperties = [kLSQuarantineAgentNameKey as String: "Traverse generated fixture",
                    kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String,
                    kLSQuarantineTimeStampKey as String: Date()]
                try source.setResourceValues(values)
            }
        }.value
        let inputs = try await promiseInputs(selection)
        try require(inputs.values.allSatisfy(\.publiclyMarked), "promise-source-public-property")
        // Check every codec in the read-only role before requesting any manual
        // drag, so a later opening refusal cannot strand earlier deliveries.
        for format in ["tar", "tar.gz", "tar.bz2"] {
            stage = format + "/readiness-preflight"
            let source = selection.fixtureRoot.appendingPathComponent("Promise." + format)
            let context = try await TARMemberActionDriver.open(source, browser: browser, folder: ["Archive"])
            try require(context.model.current && !TARArchiveEditingFeature.available
                && !ArchiveCreationActivation.available && !ZIPMemberRenameFeature.available,
                "promise-readiness-without-write-admission")
            try require(try await promiseInputs(selection) == inputs, "promise-preflight-sources-unchanged")
        }
        var steps: [PromiseStep] = []
        for route in promiseRoutes {
            stage = route.id + "/open"
            try require(try await promiseInputs(selection) == inputs, "promise-before-open-sources-unchanged")
            let source = selection.fixtureRoot.appendingPathComponent("Promise." + route.format)
            let context = try await TARMemberActionDriver.open(source, browser: browser, folder: ["Archive"])
            try require(try await promiseInputs(selection) == inputs, "promise-opened-sources-unchanged")
            var handed: ArchivePromiseExport?, handoffs = 0
            context.model.memberDragHandoffForVerification = { export in
                handoffs += 1; handed = export
                promiseReport("gesture-admitted", ["route": route.id, "providers": export.rootCount,
                    "ordinaryArchiveRows": true])
                export.onNativeDragEndForVerification = { [weak export] operation in
                    guard let export else { return }
                    promiseReport("native-drag-ended", ["route": route.id, "operation": operation,
                        "delegateEntries": export.writeDelegateEntriesForVerification,
                        "acceptedCallbacks": export.callbacksForVerification])
                }
                var reported = false
                export.onSettledForVerification = { [weak export] in
                    guard !reported, let export else { return }; reported = true
                    if export.completedForVerification == 1, let id = export.outcomesForVerification.first?.recordID {
                        promiseReport("write-completed", ["route": route.id, "recordID": id.uuidString,
                            "parentChoices": export.parentChoicesForVerification, "nativeCallback": true])
                    } else {
                        let codes = export.outcomesForVerification.flatMap { outcome in
                            outcome.result.items.compactMap { item -> String? in
                                if case .failed(let failure) = item.status { return failure.rawValue }
                                return nil
                            }
                        }
                        var fields: [String: Any] = ["route": route.id, "stage": "promise-request",
                            "completed": export.completedForVerification, "callbacks": export.callbacksForVerification,
                            "delegateEntries": export.writeDelegateEntriesForVerification,
                            "endEvents": export.nativeDragEndEventsForVerification,
                            "checkpoint": export.checkpointForVerification, "codes": codes]
                        if let failure = export.failureForVerification { fields["issue"] = failure }
                        if let operation = export.nativeDragEndOperationForVerification { fields["endOperation"] = operation }
                        promiseReport("failed", fields)
                    }
                }
            }
            try TARMemberActionDriver.choose([route.leaf], model: context.model, table: context.table, browser: browser)
            try await wait("promise-real-table-ready") { context.model.externalExportReady && context.table.numberOfSelectedRows == 1 }
            guard let window = browser.view.window else { throw Refusal.check("promise-browser-window") }
            let screen = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .init(x: 0, y: 0, width: 1440, height: 900)
            window.setFrame(.init(x: screen.minX + 24, y: screen.midY - 300, width: min(760, screen.width * 0.56),
                                  height: min(600, screen.height - 80)), display: true)
            window.title = "Signed TAR drag · " + selection.caseID.prefix(8) + " · " + route.id
            window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
            stage = route.id + "/waiting-for-drag"
            promiseReport("ready", ["route": route.id, "kind": route.kind, "ordinaryArchiveRows": true])
            let control = await Task.detached(priority: .utility) { try? FileHandle.standardInput.read(upToCount: 7) }.value
            try require(control == Data("finish\n".utf8), "promise-control-cancelled")
            stage = route.id + "/verify-delivery"
            guard handoffs == 1, let export = handed else { throw Refusal.check("promise-one-real-handoff") }
            await export.drain()
            if let inspection = browser.recoveryInspectionTask { await inspection.value }
            try await wait("promise-history-owner-idle") { browser.operationCoordinator.inspectionCount == 0 }
            try require(export.drainedForVerification && export.completedForVerification == 1
                && export.callbacksForVerification == 1 && export.outcomesForVerification.count == 1
                && export.parentChoicesForVerification == 0 && export.writeDelegateEntriesForVerification == 1
                && export.nativeDragEndEventsForVerification == 1
                && export.nativeDragEndOperationForVerification == NSDragOperation.copy.rawValue,
                "promise-exact-callback-and-native-drag-drain")
            guard let outcome = export.outcomesForVerification.first, outcome.result.disposition == .succeeded,
                  let id = outcome.recordID else { throw Refusal.check("promise-completed-record") }
            let history = try await engine.inspectExistingHistory()
            try require(history.records.count == steps.count + 1 && history.records.contains {
                $0.id == id && $0.operation == "Extract TAR" && $0.state == "committed" && $0.canUndo && !$0.canRecover
            }, "promise-complete-forward-history")
            let catalog = try await engine.inspectGeneratedPublicCatalog(recordID: id)
            try require(catalog.version == (route.kind == "file" ? 17 : 16) && catalog.requiresPublicQuarantine,
                "promise-public-catalog-version")
            steps.append(PromiseStep(recordID: id, route: route.id, nodes: try await promiseNodes(route, selection: selection)))
            try require(try await promiseInputs(selection) == inputs, "promise-sources-unchanged")
            context.model.memberDragHandoffForVerification = nil
            await ApplicationArchiveExports.shared.closeAndDrain()
            try await write(PromiseReceipt(phase: "warm-prefix", pid: getpid(), inputs: inputs, steps: steps),
                name: "promise-prefix-" + String(steps.count) + ".json", root: selection.caseRoot)
        }
        try require(steps.count == 6 && Set(steps.map(\.recordID)).count == 6, "promise-exact-six-deliveries")
        try await write(PromiseReceipt(phase: "warm-completed", pid: getpid(), inputs: inputs, steps: steps),
            name: "promise-warm.json", root: selection.caseRoot)
    }
    private static func promiseCold(_ selection: GeneratedArchiveDriveReview.Selection,
        browser: BrowserViewController, engine: RecoverableFileOperations, stage: inout String) async throws {
        let receipt = try await Task.detached {
            guard let data = OperationAccessFixtureIO.readRegular(selection.caseRoot.appendingPathComponent("evidence/promise-warm.json"),
                maximum: 1 << 20) else { throw Refusal.check("promise-warm-receipt") }
            return try JSONDecoder().decode(PromiseReceipt.self, from: data)
        }.value
        try require(receipt.phase == "warm-completed" && receipt.pid != getpid()
            && receipt.steps.map(\.route) == promiseRoutes.map(\.id)
            && Set(receipt.steps.map(\.recordID)).count == 6, "promise-true-cold-process-and-sequence")
        let warm = try await Task.detached {
            guard let data = OperationAccessFixtureIO.readRegular(selection.caseRoot.appendingPathComponent("evidence/archive-warm-result.json"),
                maximum: 4096) else { throw Refusal.check("promise-warm-terminal-receipt") }
            return try JSONDecoder().decode(Outcome.self, from: data)
        }.value
        try require(warm.passed && warm.phase == "archive-warm" && warm.stage == "completed"
            && warm.pid == receipt.pid, "promise-warm-owner-drain-confirmed")
        let history = try await engine.inspectExistingHistory()
        try require(history.records.count == 6 && Set(history.records.map(\.id)) == Set(receipt.steps.map(\.recordID))
            && history.records.allSatisfy { $0.state == "committed" && $0.canUndo && !$0.canRecover }, "promise-exact-cold-history")
        try require(try await promiseInputs(selection) == receipt.inputs, "promise-cold-sources-unchanged")
        try await write(PromiseReceipt(phase: "cold-attempt", pid: getpid(), inputs: receipt.inputs, steps: []),
            name: "promise-cold-attempt.json", root: selection.caseRoot)
        for index in receipt.steps.indices.reversed() {
            let step = receipt.steps[index], route = promiseRoutes[index]
            stage = route.id + "/cold-undo"
            try require(try await promiseNodes(route, selection: selection) == step.nodes, "promise-cold-exact-output")
            let catalog = try await engine.inspectGeneratedPublicCatalog(recordID: step.recordID)
            try require(catalog.version == (route.kind == "file" ? 17 : 16) && catalog.requiresPublicQuarantine,
                "promise-cold-catalog-contract")
            let current = try await engine.inspectExistingHistory()
            guard let record = current.records.first(where: { $0.id == step.recordID && $0.canUndo }) else {
                throw Refusal.check("promise-cold-record")
            }
            var result: RecoverableOperationResult?
            browser.startRecoveryOperation(record, rollback: false, presentsResult: false) { result = $0 }
            try await wait("promise-native-cold-undo") { result != nil || browser.view.window?.attachedSheet != nil }
            try require(browser.view.window?.attachedSheet == nil && result?.result.disposition == .succeeded,
                "promise-cold-undo-without-chooser")
            await browser.operationTask?.value
            let absent = await Task.detached {
                var facts = stat()
                let file = selection.fixtureRoot.appendingPathComponent(route.destination).appendingPathComponent(route.leaf)
                return lstat(file.path, &facts) < 0 && errno == ENOENT
            }.value
            try require(absent, "promise-cold-delivery-absent")
            let after = try await engine.inspectExistingHistory()
            try require(after.records.contains { $0.id == step.recordID && $0.state == "undone" && !$0.canUndo && !$0.canRecover },
                "promise-terminal-undo-record")
            try await write(PromiseReceipt(phase: "cold-prefix", pid: getpid(), inputs: receipt.inputs, steps: [step]),
                name: "promise-cold-" + String(6 - index) + ".json", root: selection.caseRoot)
        }
        try require(try await promiseInputs(selection) == receipt.inputs, "promise-final-sources-unchanged")
        try await write(PromiseReceipt(phase: "cold-completed", pid: getpid(), inputs: receipt.inputs, steps: receipt.steps),
            name: "promise-cold.json", root: selection.caseRoot)
    }
    private static func warm(_ selection: GeneratedArchiveDriveReview.Selection,
        browser: BrowserViewController, engine: RecoverableFileOperations, stage: inout String) async throws {
        let initial = try await inputs(selection.fixtureRoot)
        try await write(Receipt(phase: "warm-attempt", pid: getpid(), inputs: initial, steps: []),
            name: "authored-warm-attempt.json", root: selection.caseRoot)
        // Only the exact two generated inputs are marked, using the same public
        // resource API as the ordinary authored-archive check. No raw flags are
        // interpreted and no personal source is discovered or modified.
        try await markGeneratedInputs(selection.fixtureRoot)
        let before = try await inputs(selection.fixtureRoot)
        try require(before.values.allSatisfy(\.publiclyMarked), "marked-generated-inputs")
        try require((try await engine.inspectExistingHistory()).records.isEmpty, "fresh-authored-history")
        var steps: [Step] = []
        for format in formats(for: selection.suite) {
            stage = format.rawValue + "/create-review"
            browser.navigate(to: .directory(selection.fixtureRoot))
            try await wait(stage) { !browser.isLoading && browser.orderingTask == nil }
            let source = selection.fixtureRoot.appendingPathComponent("Source")
            browser.reloadFileRows(preserving: [source])
            try require(browser.canCreateZIP, "native-create-selection")
            ApplicationArchiveCreation.shared.show(sources: [source], from: browser)
            guard let panel = ApplicationArchiveCreation.shared.controller else { throw Refusal.check("creation-controller") }
            panel.model.chooseOutputFormat(format)
            panel.model.name = "Occupied." + format.rawValue
            try await wait("create-collision-preview") {
                !panel.model.isPreparing && panel.model.notice == FileOperationFailure.conflict.userMessage
            }
            try require(!panel.model.canCreate && panel.model.outcome == nil, "collision-refused-before-create")
            panel.window?.performClose(nil)
            await ApplicationArchiveCreation.shared.closeAndDrain()
            try require((try await engine.inspectExistingHistory()).records.count == steps.count, "cancel-kept-history")
            ApplicationArchiveCreation.shared.show(sources: [source], from: browser)
            guard let created = ApplicationArchiveCreation.shared.controller else { throw Refusal.check("fresh-create-controller") }
            created.model.chooseOutputFormat(format)
            created.model.name = "Review." + format.rawValue
            try await wait("create-preview-ready") { created.model.canCreate }
            let expectedBytes = before.values.reduce(0) { $0 + $1.bytes }
            try require(created.model.plan?.files == 2 && created.model.plan?.folders == 3
                && created.model.plan?.logicalBytes == UInt64(expectedBytes), "exact-bounded-creation-preview")
            try await requireInputs(selection.fixtureRoot, unchanged: before)
            stage = format.rawValue + "/create"
            created.model.create()
            try await wait("create-terminal") { created.model.outcome != nil && !created.model.isRunning }
            guard let outcome = created.model.outcome else { throw Refusal.check("create-result") }
            if let item = outcome.result.items.first, case .failed(let failure) = item.status {
                throw Refusal.check("create-" + failure.rawValue)
            }
            guard outcome.result.disposition == .succeeded,
                  let createID = outcome.recordID else { throw Refusal.check("create-result") }
            let output = selection.fixtureRoot.appendingPathComponent("Review." + format.rawValue)
            stage = format.rawValue + "/verify-created-members"
            let createdMembers = selection.suite == .tarMembers ? try await members(of: output, format: format) : nil
            if let createdMembers {
                try require(createdMembers == initialMembers(notes: "before\n"), "exact-created-members")
            }
            let made = try await retainedStep(createID, kind: "create", format: format, file: output,
                before: nil, engine: engine, membersAfter: createdMembers)
            steps.append(made)
            await ApplicationArchiveCreation.shared.closeAndDrain()
            stage = format.rawValue + "/editor"
            try await openEditor(output, format: format, browser: browser)
            guard let editor = nativeEditor() else { throw Refusal.check("single-native-editor") }
            let edited = "before\nsigned edit " + format.rawValue + "\n"
            editor.surface.textView.insertText(edited,
                replacementRange: .init(location: 0, length: editor.surface.textView.string.utf16.count))
            try await wait("editor-edit-ready") { editor.window?.isDocumentEdited == true && editor.saveButton.isEnabled }
            stage = format.rawValue + "/save"
            editor.saveButton.performClick(nil)
            try await wait("editor-save-terminal") { !ApplicationLocalTextEditors.shared.hasFileWork }
            try require(editor.window?.isDocumentEdited == false && editor.saveButton.isEnabled,
                "editor-save-confirmed")
            guard let updateID = browser.lastRecoveryRecordID, updateID != createID else { throw Refusal.check("editor-update-record") }
            stage = format.rawValue + "/verify-saved-members"
            let editedMembers = selection.suite == .tarMembers ? try await members(of: output, format: format) : nil
            if let editedMembers {
                try require(editedMembers == initialMembers(notes: edited), "exact-edited-members")
            }
            steps.append(try await retainedStep(updateID, kind: "update", format: format, file: output,
                before: made.after, engine: engine, membersBefore: createdMembers, membersAfter: editedMembers))
            if selection.suite == .authored {
                let copied = edited + "saved copy\n"
                editor.surface.textView.insertText(copied,
                    replacementRange: .init(location: 0, length: editor.surface.textView.string.utf16.count))
                try await wait("copy-edit-ready") { editor.window?.isDocumentEdited == true && editor.saveAsButton.isEnabled }
                stage = format.rawValue + "/copy-cancel"
                try await copyChoice(editor, name: nil, cancel: true)
                try await wait("copy-cancel-idle") { !ApplicationLocalTextEditors.shared.hasFileWork }
                let afterCancel = try await engine.inspectExistingHistory()
                try require(editor.window?.isDocumentEdited == true && afterCancel.records.count == steps.count,
                    "copy-cancel-retained-draft")
                stage = format.rawValue + "/save-copy"
                let copy = selection.fixtureRoot.appendingPathComponent("Edited Copy." + format.rawValue)
                try await copyChoice(editor, name: copy.lastPathComponent, cancel: false)
                try await wait("editor-copy-terminal") { !ApplicationLocalTextEditors.shared.hasFileWork }
                try require(editor.window?.isDocumentEdited == false && editor.saveButton.isEnabled,
                    "editor-copy-confirmed")
                guard let copyID = browser.lastRecoveryRecordID, copyID != updateID else { throw Refusal.check("editor-copy-record") }
                steps.append(try await retainedStep(copyID, kind: "copy", format: format, file: copy,
                    before: nil, engine: engine))
                let unchanged = try await observeFile(output)
                try require(unchanged == steps[steps.count - 2].after, "save-copy-kept-original")
            }
            editor.window?.performClose(nil)
            try await wait("editor-native-close-drain") {
                ApplicationLocalTextEditors.shared.documentReservationCount == 0
                    && !ApplicationLocalTextEditors.shared.hasFileWork
            }
            try await requireInputs(selection.fixtureRoot, unchanged: before)
            try await write(Receipt(phase: format.rawValue + "-committed", pid: getpid(), inputs: before, steps: steps),
                name: "authored-prefix-" + String(steps.count) + ".json", root: selection.caseRoot)
        }
        if selection.suite == .tarMembers {
            try await memberSuffix(selection, browser: browser, engine: engine, inputs: before, steps: &steps, stage: &stage)
        }
        try require(steps.count == selection.suite.jobsMaximum
            && Set(steps.map(\.recordID)).count == selection.suite.jobsMaximum, "exact-forward-job-count")
        if selection.suite == .tarMembers {
            let history = try await engine.inspectExistingHistory()
            try require(history.records.count == steps.count
                && Set(history.records.map(\.id)) == Set(steps.map(\.recordID))
                && history.records.allSatisfy { $0.state == "committed" && $0.canUndo && !$0.canRecover },
                "complete-member-forward-history")
        }
        try await write(Receipt(phase: "warm-completed", pid: getpid(), inputs: before, steps: steps),
            name: "authored-warm.json", root: selection.caseRoot)
    }
    private static func cold(_ selection: GeneratedArchiveDriveReview.Selection,
        browser: BrowserViewController, engine: RecoverableFileOperations, stage: inout String) async throws {
        let receipt = try await Task.detached {
            guard let data = OperationAccessFixtureIO.readRegular(selection.caseRoot.appendingPathComponent("evidence/authored-warm.json"),
                maximum: 1 << 20) else { throw Refusal.check("warm-receipt") }
            return try JSONDecoder().decode(Receipt.self, from: data)
        }.value
        try require(receipt.phase == "warm-completed" && receipt.pid != getpid()
            && receipt.steps.count == selection.suite.jobsMaximum
            && Set(receipt.steps.map(\.recordID)).count == selection.suite.jobsMaximum, "true-cold-process-and-jobs")
        let warm = try await Task.detached {
            guard let data = OperationAccessFixtureIO.readRegular(selection.caseRoot.appendingPathComponent("evidence/archive-warm-result.json"),
                maximum: 4096) else { throw Refusal.check("warm-terminal-receipt") }
            return try JSONDecoder().decode(Outcome.self, from: data)
        }.value
        try require(warm.passed && warm.phase == "archive-warm" && warm.stage == "completed"
            && warm.pid == receipt.pid, "warm-owner-drain-confirmed")
        let kinds = selection.suite == .authored ? ["create", "update", "copy"] : ["create", "update"]
        var sequence = formats(for: selection.suite).flatMap { format in kinds.map { (format, $0) } }
        if selection.suite == .tarMembers {
            sequence += formats(for: selection.suite).flatMap { format in memberActions.map { (format, "member-" + $0) } }
        }
        try require(sequence.count == receipt.steps.count, "fixed-authored-sequence-count")
        for (index, step) in receipt.steps.enumerated() {
            let (format, kind) = sequence[index]
            try require(step.format == format.rawValue && step.kind == kind
                && step.output == (kind == "copy" ? "Edited Copy." : "Review.") + format.rawValue,
                "fixed-authored-job-sequence")
            if kind == "update" || kind.hasPrefix("member-") {
                let previous = receipt.steps[..<index].last { $0.output == step.output }
                try require(previous != nil && step.before == previous?.after, "exact-update-before-image")
                if selection.suite == .tarMembers {
                    try require(step.membersBefore != nil && step.membersAfter != nil
                        && step.membersBefore == previous?.membersAfter, "member-namespace-receipt")
                }
            } else { try require(step.before == nil, "new-copy-has-no-replacement") }
            if selection.suite == .tarMembers && kind == "create" {
                try require(step.membersBefore == nil && step.membersAfter == initialMembers(notes: "before\n"),
                    "member-setup-create-namespace")
            }
        }
        try await requireInputs(selection.fixtureRoot, unchanged: receipt.inputs)
        if selection.suite == .tarMembers {
            let history = try await engine.inspectExistingHistory()
            try require(history.records.count == receipt.steps.count
                && Set(history.records.map(\.id)) == Set(receipt.steps.map(\.recordID))
                && history.records.allSatisfy { $0.state == "committed" && $0.canUndo && !$0.canRecover },
                "complete-member-cold-admission-history")
        }
        try await write(Receipt(phase: "cold-attempt", pid: getpid(), inputs: receipt.inputs, steps: []),
            name: "authored-cold-attempt.json", root: selection.caseRoot)
        for (index, step) in receipt.steps.reversed().enumerated() {
            stage = step.format + "/undo-" + step.kind
            try require(ArchiveCreationFormat(rawValue: step.format) != nil && !step.output.contains("/")
                && step.output != "." && step.output != "..", "recorded-output-leaf")
            let file = selection.fixtureRoot.appendingPathComponent(step.output)
            let current = try await observeFile(file)
            try require(current == step.after && current.publiclyMarked, "cold-exact-output")
            if let expected = step.membersAfter, let format = ArchiveCreationFormat(rawValue: step.format) {
                try require(try await members(of: file, format: format) == expected, "cold-exact-member-namespace")
            }
            let history = try await engine.inspectExistingHistory()
            guard let record = history.records.first(where: { $0.id == step.recordID }),
                  record.state == "committed", record.canUndo
            else { throw Refusal.check("cold-record-and-parent") }
            let requirement = try await engine.undoAccessRequirement(recordID: step.recordID)
            if step.kind == "update" || step.kind.hasPrefix("member-") {
                // Original updates already bind their retained archive and
                // parent. The separate folder-grant requirement is for newly
                // produced outputs, not these native replacement records.
                try require(requirement == nil && !record.canRestoreOriginalArchive,
                    "committed-update-uses-ordinary-undo")
            } else {
                try require(requirement?.directory.path.utf8.elementsEqual(selection.fixtureRoot.path.utf8) == true,
                    "created-output-parent-requirement")
            }
            var result: RecoverableOperationResult?
            browser.startRecoveryOperation(record, rollback: false, presentsResult: false) { result = $0 }
            try await wait("native-cold-undo") { result != nil || browser.view.window?.attachedSheet != nil }
            try require(browser.view.window?.attachedSheet == nil && result?.result.disposition == .succeeded,
                "native-cold-undo-without-grant-or-overwrite")
            await browser.operationTask?.value
            if let expected = step.before {
                let restored = try await observeFile(file)
                try require(restored == expected && restored.publiclyMarked, "exact-earlier-archive-restored")
                if let expectedMembers = step.membersBefore, let format = ArchiveCreationFormat(rawValue: step.format) {
                    try require(try await members(of: file, format: format) == expectedMembers, "exact-earlier-member-namespace")
                }
            } else {
                let absent = await Task.detached {
                    var facts = stat(); return lstat(file.path, &facts) < 0 && errno == ENOENT
                }.value
                try require(absent, "exact-created-output-undone")
            }
            let final = try await engine.inspectExistingHistory()
            try require(final.records.contains { $0.id == step.recordID && $0.state == "undone" && !$0.canUndo },
                "cold-terminal-history")
            try await write(Receipt(phase: "cold-prefix-" + String(index + 1), pid: getpid(),
                inputs: receipt.inputs, steps: [step]), name: "authored-cold-" + String(index + 1) + ".json",
                root: selection.caseRoot)
        }
        try await requireInputs(selection.fixtureRoot, unchanged: receipt.inputs)
        if selection.suite == .tarMembers {
            let history = try await engine.inspectExistingHistory()
            try require(history.records.count == receipt.steps.count
                && Set(history.records.map(\.id)) == Set(receipt.steps.map(\.recordID))
                && history.records.allSatisfy { $0.state == "undone" && !$0.canUndo && !$0.canRecover },
                "complete-member-inverse-history")
        }
        try await write(Receipt(phase: "cold-completed", pid: getpid(), inputs: receipt.inputs, steps: receipt.steps),
            name: "authored-cold.json", root: selection.caseRoot)
    }
    static func runAuthoredArchives(selection: GeneratedArchiveDriveReview.Selection) async {
        var owner: BrowserWindowController?, stage = "admission"
        do {
            try require(GeneratedArchiveDriveReview.archiveAdmitted && !TraverseAccessPolicy.requiresFolderSelection,
                "exact-archive-review-admission")
            if selection.phase == .archiveCold {
                try require(!ArchiveCreationActivation.available && !TARArchiveEditingFeature.available
                    && !ZIPMemberRenameFeature.available, "cold-forward-controls-held")
            }
            let settings = BrowserSettings(persist: false)
            settings.autoRefreshFolders = false; settings.folderSummariesEnabled = false
            settings.reviewsRecoveryAtStartup = false; settings.restoresSession = false
            settings.opensArchivesInTraverse = true; settings.motion.mode = .reduced
            InterfacePresentation.shared.bind(settings)
            let controller = BrowserWindowController(settings: settings); owner = controller
            let browser = controller.browser
            browser.privateNames.configure(browser)
            let namesDirectory = selection.journalDirectory.deletingLastPathComponent()
                .appendingPathComponent("private-names", isDirectory: true)
            try require(browser.privateNames.directory?.path == namesDirectory.path,
                "generated-saved-name-owner")
            browser.recoverableFileOperations = browser.operationCoordinator.engine(at: selection.journalDirectory)
            controller.beginBrowsing()
            await controller.workspace.startupTask?.value
            guard let engine = browser.recoverableFileOperations, let window = controller.window else { throw Refusal.check("browser-engine") }
            window.title = "Signed archive review · generated files"
            window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
            browser.navigate(to: .directory(selection.fixtureRoot))
            try await wait("review-folder") { !browser.isLoading && browser.orderingTask == nil }
            switch selection.phase {
            case .archiveWarm:
                if selection.suite == .tarPromises { try await promiseWarm(selection, browser: browser, engine: engine, stage: &stage) }
                else { try await warm(selection, browser: browser, engine: engine, stage: &stage) }
            case .archiveCold:
                if selection.suite == .tarPromises { try await promiseCold(selection, browser: browser, engine: engine, stage: &stage) }
                else { try await cold(selection, browser: browser, engine: engine, stage: &stage) }
            case .driveReadOnly: throw Refusal.check("archive-phase")
            }
            try require(await ApplicationLocalTextEditors.shared.prepareForTermination(), "editor-owner-drain")
            await ApplicationArchiveExports.shared.closeAndDrain()
            await ApplicationArchiveCreation.shared.closeAndDrain()
            await ArchiveTabCatalogPool.shared.closeAndDrain()
            try require(await ApplicationCompressedArchives.shared.closeAndDrain(), "compressed-owner-drain")
            try require(ApplicationFileActivity.gate.activeCount == 0 && browser.operationTask == nil
                && browser.operationPreparationTask == nil, "actual-archive-work-drain")
            stage = "completed"
            try await write(Outcome(passed: true, phase: selection.phase.rawValue, stage: stage, refusal: nil, pid: getpid()),
                name: selection.phase.rawValue + "-result.json", root: selection.caseRoot)
        } catch {
            let code: String
            if case Refusal.check(let detail) = error { code = detail }
            else if let failure = error as? TARMemberActionDriver.Failure {
                code = String(failure.stage.prefix(while: { $0 != ":" }))
            }
            else if let failure = error as? TARArchiveFailure { code = "archive-reader-" + failure.rawValue }
            else if let failure = error as? FileOperationFailure { code = failure.rawValue }
            else { code = "operation-refused" }
            let browser = owner?.browser
            if selection.suite == .tarPromises {
                promiseReport("failed", ["stage": stage, "refusal": code])
                await ApplicationArchiveExports.shared.closeAndDrain()
            }
            browser?.operationPreparationTask?.cancel(); browser?.operationTask?.cancel()
            await browser?.operationPreparationTask?.value; await browser?.operationTask?.value
            await ApplicationArchiveCreation.shared.closeAndDrain()
            if let editor = nativeEditor(), editor.stopButton.isEnabled { editor.stopButton.performClick(nil) }
            try? await wait("failed-editor-work-drain") { !ApplicationLocalTextEditors.shared.hasFileWork }
            try? await write(Outcome(passed: false, phase: selection.phase.rawValue, stage: stage,
                refusal: code, pid: getpid()),
                name: selection.phase.rawValue + "-result.json", root: selection.caseRoot)
            let failures = browser?.lastOperationResult?.items.compactMap { item -> String? in
                if case .failed(let failure) = item.status { return failure.rawValue }
                return nil
            } ?? []
            try? await write(["stage": stage, "codes": failures.joined(separator: ",")],
                name: "failed-operation-codes.json", root: selection.caseRoot)
            // Only a known generated draft may be retained and discarded here.
            // Unexpected typing remains in its window for an explicit decision.
            if let editor = nativeEditor(), let window = editor.window,
               !ApplicationLocalTextEditors.shared.hasFileWork {
                let draft = editor.surface.textView.string
                let generated = Set(["before\n"] + ArchiveCreationFormat.allCases.flatMap { format in
                    let edited = "before\nsigned edit " + format.rawValue + "\n"
                    return [edited, edited + "saved copy\n"]
                })
                if generated.contains(draft) {
                    do {
                        try await write(["draft": draft, "origin": "exact-generated-archive-text"],
                            name: "failed-generated-draft.json", root: selection.caseRoot)
                        window.performClose(nil)
                        try await wait("failed-draft-close-choice") { !window.isVisible || window.attachedSheet != nil }
                        if let sheet = window.attachedSheet, let content = sheet.contentView {
                            guard let discard = descendants(content).compactMap({ $0 as? NSButton })
                                .first(where: { $0.title == "Don’t Save" || $0.title == "Close and Discard Visible Text" }) else {
                                throw Refusal.check("failed-draft-discard-choice")
                            }
                            discard.performClick(nil)
                        }
                        try await wait("failed-draft-native-close") {
                            !window.isVisible && ApplicationLocalTextEditors.shared.documentReservationCount == 0
                        }
                    } catch { /* Keep the native draft/window if its normal close cannot finish. */ }
                }
            }
        }
        await owner?.browser.privateNames.close()
        owner?.suspendBrowsing(); await owner?.flushSession(); owner?.window?.close()
        NSApp.terminate(nil)
    }
    static func runPassiveDriveInspection(selection: GeneratedArchiveDriveReview.Selection) async {
        var stage = "passive-admission"
        do {
            try require(GeneratedArchiveDriveReview.driveAdmitted && !GeneratedArchiveDriveReview.archiveAdmitted
                && !AppFeatureAvailability.allows(.apfsVolumeCreation), "passive-drive-role")
            guard let state = AppStorageLocations.stateDirectory,
                  state.path.utf8.elementsEqual(selection.journalDirectory.deletingLastPathComponent().path.utf8),
                  let store = NativeDriveJobStore.applicationStore() else { throw Refusal.check("passive-drive-store") }
            let file = state.appendingPathComponent("drive-jobs/native-drive-job-v1.json")
            let before = try await observeFile(file)
            stage = "passive-job-load"
            let snapshot = try await store.load()
            guard let record = snapshot.record, record.validate(), record.isUnresolved,
                  record.phase == .compatibleReplacement else { throw Refusal.check("provisional-job-remains-unresolved") }
            let after = try await observeFile(file)
            try require(before.sha256 == after.sha256 && before.bytes == after.bytes
                && !AppFeatureAvailability.allows(.apfsVolumeCreation), "passive-job-unchanged-no-mutation")
            try await write(DriveReceipt(jobID: record.id, phase: record.phase.rawValue, unresolved: true,
                beforeSHA256: before.sha256, afterSHA256: after.sha256, nativeMutationHeld: true),
                name: "passive-drive-record.json", root: selection.caseRoot)
            stage = "completed"
            try await write(Outcome(passed: true, phase: selection.phase.rawValue, stage: stage, refusal: nil, pid: getpid()),
                name: "drive-read-only-result.json", root: selection.caseRoot)
        } catch {
            let code: String
            if case Refusal.check(let detail) = error { code = detail } else { code = "passive-job-refused" }
            try? await write(Outcome(passed: false, phase: selection.phase.rawValue, stage: stage, refusal: code, pid: getpid()),
                name: "drive-read-only-result.json", root: selection.caseRoot)
        }
        NSApp.terminate(nil)
    }
}
#endif
