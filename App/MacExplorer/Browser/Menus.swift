import AppKit
@_spi(ApplicationOwnership) import NetworkStorage
@_spi(ApplicationOwnership) import CloudStorage
import GitStorage
import ExplorerCore
import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

@MainActor
enum BrowserMenus {
    enum Kind: String { case file = "File", view = "View", go = "Go", settings = "Settings", help = "Help" }
    static let gitSectionIdentifier = NSUserInterfaceItemIdentifier("browser-git-section")

    static func item(_ title: String, _ action: Selector, key: String = "",
                     modifiers: NSEvent.ModifierFlags = .command, target: AnyObject?) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = target
        return item
    }

    static func addSection(_ title: String, to menu: NSMenu, identifier: NSUserInterfaceItemIdentifier? = nil,
                           build: (NSMenu) -> Void) {
        let section = NSMenu(title: title)
        build(section)
        guard !section.items.isEmpty else { return }
        let entry = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        entry.identifier = identifier
        entry.submenu = section
        menu.addItem(entry)
    }

    /// Finds the actual native item, including commands grouped into submenus.
    static func commandItem(_ action: Selector, in menu: NSMenu) -> NSMenuItem? {
        for entry in menu.items {
            if entry.action == action { return entry }
            if let child = entry.submenu, let found = commandItem(action, in: child) { return found }
        }
        return nil
    }

    static func newFolderItem(target: BrowserViewController, named: Bool = false, shortcut: Bool = false) -> NSMenuItem {
        let needsName = named || target.isRemoteLocation || target.isArchiveLocation || target.isS3BucketLocation
            || target.isKoofrAPILocation || target.isKDriveAPILocation
        let entry = item(needsName ? "New Folder…" : "New Folder", #selector(BrowserViewController.createFolder(_:)),
                         key: shortcut ? "n" : "", modifiers: [.command, .shift], target: target)
        if named { entry.representedObject = "named-local-folder" }
        return entry
    }

    static func gitReviewItems(target: BrowserViewController) -> [NSMenuItem] {
        [item("Browse Git Worktrees…", #selector(BrowserViewController.browseGitWorktrees(_:)), target: target),
         item("Compare Git Revisions…", #selector(BrowserViewController.compareGitRevisions(_:)), target: target),
         item("Compare Working Folder…", #selector(BrowserViewController.compareGitWorkingFolder(_:)), target: target),
         item("Review Staged Changes…", #selector(BrowserViewController.reviewStagedChanges(_:)), target: target),
         item("Git Folder History…", #selector(BrowserViewController.showGitFolderHistory(_:)), target: target),
         item("Compare File Across Revisions…", #selector(BrowserViewController.compareSelectedGitFileRevisions(_:)), target: target),
         item("Compare Working File with Revision…", #selector(BrowserViewController.compareSelectedGitWorkingFile(_:)), target: target),
         item("Git File History…", #selector(BrowserViewController.showGitFileHistory(_:)), target: target)]
            + gitIndexItems(target: target)
    }

    private static func gitIndexItems(target: BrowserViewController) -> [NSMenuItem] {
        [BrowserCommand.stageGitFile, .unstageGitFile].map {
            item($0.title + "…", $0.selector, target: target)
        }
    }

    static func locationsMenu(target: BrowserViewController) -> NSMenu {
        let menu = NSMenu(title: "Locations")
        let open = item("Open Cloud Folder…", #selector(BrowserViewController.openCloudFolder(_:)), target: target)
        open.isEnabled = target.canOpenCloudFolder
        menu.addItem(open)
        if target.showsCloudConnectionChooser {
            let connect = item("Connect to Cloud Storage…", #selector(BrowserViewController.openCloudConnectionChooser(_:)), target: target)
            connect.isEnabled = target.canOpenCloudConnectionChooser
            menu.addItem(connect)
        }
        return menu
    }

    private static func addConnections(to menu: NSMenu, target: BrowserViewController) {
        addSection("Connections", to: menu) { section in
            section.addItem(item("Add Network Connection…", #selector(BrowserViewController.addNetworkConnection(_:)), target: target))
            if SMBConnectionFeature.ordinaryEnabled {
                section.addItem(item("Connect to Server…", #selector(BrowserViewController.showSMBConnections(_:)), key: "k", target: target))
            }
            if target.showsCloudConnectionChooser {
                section.addItem(item("Connect to Cloud Storage…", #selector(BrowserViewController.openCloudConnectionChooser(_:)), target: target))
            }
            section.addItem(item("Open Cloud Folder…", #selector(BrowserViewController.openCloudFolder(_:)),
                key: "i", modifiers: [.command, .shift], target: target))
            if target.isRemoteLocation, SMBConnectionFeature.ordinaryEnabled {
                section.addItem(.separator())
                section.addItem(item("Current Connection Properties…", #selector(BrowserViewController.showCurrentConnectionProperties(_:)), target: target))
                section.addItem(item("Disconnect This Tab", #selector(BrowserViewController.disconnectCurrentConnection(_:)), target: target))
                section.addItem(item("Reconnect This Tab", #selector(BrowserViewController.reconnectFromConnectionStatus(_:)), target: target))
            }
            if SMBConnectionFeature.ordinaryEnabled {
                addSection("Connection Activity", to: section) { activity in
                    activity.addItem(item("SMB…", #selector(BrowserViewController.showSMBConnectionActivity(_:)), target: target))
                    if SFTPConnectionFeature.ordinaryEnabled {
                        activity.addItem(item("SFTP…", #selector(BrowserViewController.showSFTPConnectionActivity(_:)), target: target))
                    }
                }
            }
        }
    }

    private static func addDiskImageTools(to menu: NSMenu, target: BrowserViewController) {
        guard BlankDiskImageCreation.available, target.location.directoryURL != nil else { return }
        addSection("Disk Image", to: menu) { section in
            @MainActor func addCommands(_ title: String, _ commands: [(String, Selector)]) {
                addSection(title, to: section) { tools in
                    for (name, action) in commands {
                        tools.addItem(item(name, action, target: target))
                    }
                }
            }
            addCommands("Partitions", [
                ("Add Partition in New Image…",
                    #selector(BrowserViewController.addPartitionToImage(_:))),
                ("Copy Partition to New Image…",
                    #selector(BrowserViewController.copyPartitionToImage(_:))),
                ("Rename Partition in New Image…",
                    #selector(BrowserViewController.renamePartitionInNewImage(_:))),
                ("Move Partition in New Image…",
                    #selector(BrowserViewController.movePartitionInNewImage(_:))),
                ("Remove Partition in New Image…",
                    #selector(BrowserViewController.removePartitionInNewImage(_:)))
            ])
            addCommands("Format", [
                ("Format Volume in New Image…",
                    #selector(BrowserViewController.formatVolumeInNewImage(_:))),
                ("Format Partition in New Image…",
                    #selector(BrowserViewController.formatPartitionInNewImage(_:))),
                ("Rename Volume in New Image…",
                    #selector(BrowserViewController.renameVolumeInNewImage(_:)))
            ])
            addCommands("Resize", [
                ("Grow Disk Image to New File…",
                    #selector(BrowserViewController.growGUIDImageToNewFile(_:))),
                ("Shrink Disk Image to New File…",
                    #selector(BrowserViewController.shrinkGUIDImageToNewFile(_:))),
                ("Grow FAT Volume to New Image…",
                    #selector(BrowserViewController.growFATVolumeToNewFile(_:))),
                ("Shrink FAT Volume to New Image…",
                    #selector(BrowserViewController.shrinkFATVolumeToNewFile(_:))),
                ("Grow FAT Partition in New Image…",
                    #selector(BrowserViewController.growFATPartitionToNewFile(_:))),
                ("Shrink FAT Partition in New Image…",
                    #selector(BrowserViewController.shrinkFATPartitionToNewFile(_:))),
                ("Grow exFAT Volume in New Image…",
                    #selector(BrowserViewController.growExFATVolumeToNewFile(_:))),
                ("Shrink exFAT Volume to New Image…",
                    #selector(BrowserViewController.shrinkExFATVolumeToNewFile(_:))),
                ("Grow exFAT Partition in New Image…",
                    #selector(BrowserViewController.growExFATPartitionToNewFile(_:))),
                ("Shrink exFAT Partition in New Image…",
                    #selector(BrowserViewController.shrinkExFATPartitionToNewFile(_:))),
                ("Resize ext4 Volume in New Image…",
                    #selector(BrowserViewController.resizeExt4VolumeToNewFile(_:))),
                ("Grow ext4 Partition in New Image…",
                    #selector(BrowserViewController.growExt4PartitionToNewFile(_:))),
                ("Shrink ext4 Partition in New Image…",
                    #selector(BrowserViewController.shrinkExt4PartitionToNewFile(_:)))
            ])
            addCommands("Convert", [
                ("Convert Partition Map to GUID…",
                    #selector(BrowserViewController.convertMBRImageToGUID(_:))),
                ("Convert GUID Image to MBR…",
                    #selector(BrowserViewController.convertGUIDImageToMBR(_:))),
                ("Wrap Volume in GUID Image…",
                    #selector(BrowserViewController.wrapVolumeInGUIDImage(_:))),
                ("Change GUID Sector Size in New Image…",
                    #selector(BrowserViewController.changeGUIDImageSectorSize(_:))),
                ("Convert Disk Image to Raw or VHD…",
                    #selector(BrowserViewController.convertFixedVHDImage(_:))),
                ("Convert VHDX to Raw Image…",
                    #selector(BrowserViewController.convertVHDXToRawImage(_:))),
                ("Convert Raw Image to Fixed VHDX…",
                    #selector(BrowserViewController.convertRawImageToVHDX(_:))),
                ("Convert Raw Image or QCOW2…",
                    #selector(BrowserViewController.convertQCOW2Image(_:))),
                ("Convert Raw Image or Read-Only DMG…",
                    #selector(BrowserViewController.convertReadOnlyDMG(_:)))
            ])
            addCommands("Repair", [
                ("Rebuild GUID Partition Table in New Image…",
                    #selector(BrowserViewController.rebuildGUIDTableInNewImage(_:))),
                ("Rebuild FAT Allocation Table in New Image…",
                    #selector(BrowserViewController.rebuildFATMirrorInNewImage(_:))),
                ("Rebuild FAT32 Boot Sector in New Image…",
                    #selector(BrowserViewController.rebuildFAT32BootInNewImage(_:))),
                ("Rebuild FAT32 Free-Space Information in New Image…",
                    #selector(BrowserViewController.rebuildFAT32InformationInNewImage(_:))),
                ("Rebuild exFAT Boot Region in New Image…",
                    #selector(BrowserViewController.rebuildExFATBootInNewImage(_:))),
                ("Rebuild APFS Container Header in New Image…",
                    #selector(BrowserViewController.rebuildAPFSHeaderInNewImage(_:))),
                ("Rebuild HFS Volume Header in New Image…",
                    #selector(BrowserViewController.rebuildHFSHeaderInNewImage(_:))),
                ("Rebuild ext4 Superblock in New Image…",
                    #selector(BrowserViewController.rebuildExt4SuperblockInNewImage(_:)))
            ])
        }
    }

    private static func addCloudNavigation(to menu: NSMenu, target: BrowserViewController) {
        if let provider = target.currentWebDAVTab?.root.provider, provider.usesClassicFileAPIs {
            menu.addItem(item("Favorites", #selector(BrowserViewController.openWebDAVFavorites(_:)), target: target))
        }
        if target.currentWebDAVTab?.offersProjectSpaces == true {
            menu.addItem(item("Project Spaces…", #selector(BrowserViewController.browseWebDAVProjectSpaces(_:)), target: target))
        }
        if let provider = target.currentWebDAVTab?.root.provider, provider.usesClassicFileAPIs || provider.usesPersonalSpace {
            menu.addItem(item("\(provider.name) Trash", #selector(BrowserViewController.openWebDAVTrash(_:)), target: target))
        }
        if let owner = target.currentWebDAVTab, owner.canOpenCurrentPersonalSpaceLink {
            menu.addItem(item("Open This Folder in \(owner.root.provider.name)",
                #selector(BrowserViewController.openCurrentPersonalSpaceLink(_:)), target: target))
        }
        if let owner = target.currentWebDAVTab, owner.canSearchAccountNames {
            menu.addItem(item(owner.accountNameSearchTitle, #selector(BrowserViewController.findNamesInWebDAVAccount(_:)), target: target))
        }
        if target.currentWebDAVTab?.offersOpenCloudIncomingShares == true {
            menu.addItem(item("Shared with Me in OpenCloud…", #selector(BrowserViewController.browseOpenCloudIncomingShares(_:)), target: target))
        }
        if let owner = target.currentWebDAVTab, owner.offersClassicIncomingShares {
            menu.addItem(item(owner.incomingSharesTitle + "…", #selector(BrowserViewController.browseClassicIncomingShares(_:)), target: target))
        }
        if target.currentWebDAVTab?.root.provider == .nextcloud {
            menu.addItem(item("Find by Name in Nextcloud…", #selector(BrowserViewController.findNamesInNextcloud(_:)), target: target))
            menu.addItem(item("Recently Modified", #selector(BrowserViewController.showRecentlyModifiedInNextcloud(_:)), target: target))
            menu.addItem(item("Browse Nextcloud Tags…", #selector(BrowserViewController.browseNextcloudTags(_:)), target: target))
            if target.currentWebDAVTab?.canOpenNextcloudTrashInBrowser == true {
                menu.addItem(item("Open Trash in Nextcloud", #selector(BrowserViewController.openNextcloudTrashInBrowser(_:)), target: target))
            } else {
                menu.addItem(item("Open This Folder in Nextcloud", #selector(BrowserViewController.openNextcloudFolderInBrowser(_:)), target: target))
                menu.addItem(item("Copy This Folder’s Nextcloud Link", #selector(BrowserViewController.copyNextcloudFolderLink(_:)), target: target))
            }
        }
        if target.currentPCloudAPITab != nil {
            menu.addItem(item("pCloud Trash…", #selector(BrowserViewController.reviewPCloudTrash(_:)), target: target))
        }
        if target.currentDropboxTab != nil {
            menu.addItem(item("Find by Name in Dropbox…", #selector(BrowserViewController.findNamesInDropbox(_:)), target: target))
            menu.addItem(item("Deleted Entries in Dropbox…", #selector(BrowserViewController.showDropboxDeletedEntries(_:)), target: target))
        }
        if target.currentOneDriveTab != nil {
            menu.addItem(item("Find by Name in OneDrive…", #selector(BrowserViewController.findNamesInOneDrive(_:)), target: target))
            let folders = NSMenu(title: "OneDrive Folders")
            for folder in OneDriveSpecialFolder.allCases {
                let entry = item(folder.title, #selector(BrowserViewController.openSpecialFolderInOneDrive(_:)), target: target)
                entry.representedObject = folder.rawValue
                folders.addItem(entry)
            }
            let entry = NSMenuItem(title: folders.title, action: nil, keyEquivalent: "")
            entry.submenu = folders
            menu.addItem(entry)
        }
        if target.currentSeafileTab != nil {
            menu.addItem(item("Find by Name in Seafile…", #selector(BrowserViewController.findNamesInSeafile(_:)), target: target))
            menu.addItem(item("Starred in This Library…", #selector(BrowserViewController.browseSeafileStarredItems(_:)), target: target))
            menu.addItem(item("Library Trash…", #selector(BrowserViewController.showSeafileLibraryTrash(_:)), target: target))
            menu.addItem(item("Library History…", #selector(BrowserViewController.showSeafileLibraryHistory(_:)), target: target))
        }
        if target.currentS3BucketTab?.offersNameSearch == true {
            menu.addItem(item("Find by Name in Amazon S3…", #selector(BrowserViewController.findNamesInS3(_:)), target: target))
        }
        if target.currentS3BucketTab?.offersDeletedObjects == true {
            menu.addItem(item("Deleted Objects in Amazon S3…", #selector(BrowserViewController.showDeletedS3Objects(_:)), target: target))
        }
        if target.currentS3BucketTab?.offersBucketSettings == true {
            let settings = NSMenu(title: "Amazon S3 Bucket")
            settings.addItem(item("Check Versioning", #selector(BrowserViewController.checkS3BucketVersioning(_:)), target: target))
            settings.addItem(item("Block Public Access…", #selector(BrowserViewController.checkS3BucketPublicAccess(_:)), target: target))
            settings.addItem(item("Default Encryption…", #selector(BrowserViewController.checkS3BucketEncryption(_:)), target: target))
            settings.addItem(item("Lifecycle Rules…", #selector(BrowserViewController.checkS3BucketLifecycle(_:)), target: target))
            settings.addItem(item("Object Lock Defaults…", #selector(BrowserViewController.checkS3BucketObjectLock(_:)), target: target))
            let entry = NSMenuItem(title: settings.title, action: nil, keyEquivalent: "")
            entry.submenu = settings
            menu.addItem(entry)
        }
        if target.currentS3BucketTab?.offersScalewayVersioning == true {
            menu.addItem(item("Check Scaleway Bucket Versioning…",
                #selector(BrowserViewController.checkScalewayBucketVersioning(_:)), target: target))
        }
        if target.currentS3BucketTab?.offersWasabiCompliance == true {
            menu.addItem(item("Check Wasabi Compliance…", #selector(BrowserViewController.checkWasabiBucketCompliance(_:)), target: target))
        }
        if target.currentS3BucketTab?.offersBackblazeLifecycle == true {
            menu.addItem(item("Check Backblaze B2 Lifecycle Rules…", #selector(BrowserViewController.checkBackblazeBucketLifecycle(_:)), target: target))
        }
        if target.currentS3BucketTab != nil {
            menu.addItem(item("Copy S3 Folder Address", #selector(BrowserViewController.copyS3FolderAddress(_:)), target: target))
            menu.addItem(item("Copy S3 Object Address", #selector(BrowserViewController.copyS3ObjectAddress(_:)), target: target))
        }
        if target.currentGoogleDriveTab?.isConnected == true {
            menu.addItem(item("Google Drive Actions…", #selector(BrowserViewController.openGoogleDrive(_:)), target: target))
            if target.currentGoogleDriveTab?.hasAccountPage == true {
                menu.addItem(item("Recently Viewed in Google Drive", #selector(BrowserViewController.openGoogleRecent(_:)), target: target))
                menu.addItem(item("Starred in Google Drive", #selector(BrowserViewController.openGoogleStarred(_:)), target: target))
                menu.addItem(item("Shared with Me in Google Drive", #selector(BrowserViewController.openSharedDriveItems(_:)), target: target))
                menu.addItem(item("Shared Drives in Google Drive", #selector(BrowserViewController.openGoogleSharedDrives(_:)), target: target))
                menu.addItem(item("Trash in Google Drive", #selector(BrowserViewController.openGoogleDriveTrash(_:)), target: target))
            }
            if let tab = target.currentGoogleDriveTab, tab.offersSharedDriveTrash {
                menu.addItem(item(tab.sharedDriveTrashTitle, #selector(BrowserViewController.showGoogleSharedDriveTrash(_:)), target: target))
            }
        }
    }

    static func menu(_ kind: Kind, target: BrowserViewController) -> NSMenu {
        let menu = NSMenu(title: kind.rawValue)
        switch kind {
        case .file:
            menu.addItem(item("New Tab", #selector(BrowserViewController.newTab(_:)), key: "t", target: target))
            menu.addItem(item("Close Tab", #selector(BrowserViewController.closeTab(_:)), key: "w", target: target))
            addSection("Tabs", to: menu) { section in
                section.addItem(item("Duplicate Tab", #selector(BrowserViewController.duplicateCurrentTab(_:)), target: target))
                section.addItem(item("Reopen Closed Tab", #selector(BrowserViewController.reopenClosedTab(_:)), key: "t", modifiers: [.command, .shift], target: target))
                section.addItem(item("Launch Profiles…", #selector(BrowserViewController.showLaunchProfiles(_:)), target: target))
                section.addItem(item("Move Tab Left", #selector(BrowserViewController.moveCurrentTabLeft(_:)), target: target))
                section.addItem(item("Move Tab Right", #selector(BrowserViewController.moveCurrentTabRight(_:)), target: target))
            }
            menu.addItem(.separator())
            menu.addItem(item("Open Folder…", #selector(BrowserViewController.chooseFolder(_:)), key: "o", modifiers: [.command, .shift], target: target))
            menu.addItem(item("Open Selection", #selector(BrowserViewController.openSelection(_:)), key: String(UnicodeScalar(0xF701)!), target: target))
            menu.addItem(item("Open in Default App", #selector(BrowserViewController.openSelectedFileInDefaultApp(_:)), target: target))
            menu.addItem(openWithItem(target: target))
            addSection("Compare", to: menu) { section in
                section.addItem(item(target.textComparisonTitle, #selector(BrowserViewController.compareTextFiles(_:)), target: target))
                section.addItem(item(target.folderComparisonTitle, #selector(BrowserViewController.compareFolders(_:)), target: target))
                section.addItem(item("Compare Files", #selector(BrowserViewController.compareSelectedFiles(_:)), target: target))
            }
            addSection("Git", to: menu, identifier: gitSectionIdentifier) { section in
                gitReviewItems(target: target).forEach(section.addItem)
            }
            if LocalTextEditorFeature.ordinaryEnabled || RemoteTextEditorFeature.available {
                menu.addItem(item("Edit in Traverse", #selector(BrowserViewController.editTextInTraverse(_:)), target: target))
            }
            if RemoteTextViewFeature.available {
                menu.addItem(item("View in Traverse", #selector(BrowserViewController.viewTextInTraverse(_:)), target: target))
            }
            if RemoteTextEditorFeature.available {
                menu.addItem(item("Saved Versions…", #selector(ApplicationRemoteSavedVersions.showSavedVersions(_:)),
                    target: ApplicationRemoteSavedVersions.shared))
            }
            menu.addItem(item("Share…", #selector(BrowserViewController.shareSelection(_:)), target: target))
            menu.addItem(item("Send via AirDrop…", #selector(BrowserViewController.sendViaAirDrop(_:)), target: target))
            menu.addItem(item("Quick Look", #selector(BrowserViewController.showQuickLook(_:)), key: "y", target: target))
            if target.isWebDAVLocation {
                let provider = target.currentWebDAVTab?.root.provider.name ?? "Server"
                if target.currentWebDAVTab != nil {
                    let title = target.currentWebDAVTab?.openFolderTabTitle ?? "Open Folder in New Tab"
                    menu.addItem(item(title, #selector(BrowserViewController.openWebDAVFolderInNewTab(_:)), target: target))
                }
                if target.currentWebDAVTab?.isShowingTrash != true {
                    menu.addItem(item("Download from \(provider)…", #selector(BrowserViewController.downloadWebDAVSelection(_:)), target: target))
                } else if target.currentWebDAVTab?.root.provider == .nextcloud {
                    menu.addItem(item("Download a Copy from Trash…", #selector(BrowserViewController.downloadNextcloudTrashCopy(_:)), target: target))
                    if target.currentWebDAVTab?.canCopyFromTrashToFormerFolder == true {
                        menu.addItem(item("Copy to Former Folder…", #selector(BrowserViewController.copyFromTrashToFormerFolder(_:)), target: target))
                    }
                }
                if target.currentWebDAVTab?.canRestoreOwnCloudSelection == true {
                    menu.addItem(item("Restore to Original Location…", #selector(BrowserViewController.restoreOwnCloudSelection(_:)), target: target))
                }
                if target.currentWebDAVTab?.canRestoreOwnCloudSelectionWithDifferentName == true {
                    menu.addItem(item("Restore With a Different Name…",
                        #selector(BrowserViewController.restoreOwnCloudSelectionWithDifferentName(_:)), target: target))
                }
                if target.currentWebDAVTab?.canReviewOwnCloudRestores == true {
                    menu.addItem(item("ownCloud Restore Activity…", #selector(BrowserViewController.reviewOwnCloudRestores(_:)), target: target))
                }
                if target.currentWebDAVTab?.root.provider == .ownCloudServer, target.currentWebDAVTab?.canReviewRenames == true {
                    menu.addItem(item("ownCloud File Change Activity…", #selector(BrowserViewController.reviewNextcloudRenames(_:)), target: target))
                }
                if target.currentWebDAVTab?.root.provider == .ownCloudServer, target.currentWebDAVTab?.canReviewCopies == true {
                    menu.addItem(item("ownCloud Copy Activity…", #selector(BrowserViewController.reviewNextcloudCopies(_:)), target: target))
                }
                if target.currentWebDAVTab?.offersOwnCloudUploads == true {
                    menu.addItem(item("Upload File to ownCloud Server…", #selector(BrowserViewController.uploadWebDAVFileCopy(_:)), target: target))
                }
                if let owner = target.currentWebDAVTab, owner.root.provider == .standard {
                    if owner.canUploadLocalFile {
                        menu.addItem(item("Upload File to WebDAV…", #selector(BrowserViewController.uploadWebDAVFileCopy(_:)), target: target))
                    }
                    if owner.canReviewCopies {
                        menu.addItem(item("WebDAV Copy Activity…", #selector(BrowserViewController.reviewNextcloudCopies(_:)), target: target))
                    }
                }
                if let owner = target.currentWebDAVTab, owner.offersFileCopies || owner.offersOwnCloudUploads {
                    menu.addItem(item(owner.copyEarlierVersionTitle + "…", #selector(BrowserViewController.copyEarlierVersionOnServer(_:)), target: target))
                }
                if let owner = target.currentWebDAVTab, owner.root.provider.supportsCheckedFolderDownload,
                   !owner.isShowingTrash || owner.root.provider == .nextcloud {
                    menu.addItem(item(owner.downloadFolderTitle, #selector(BrowserViewController.downloadWebDAVFolderSelection(_:)), target: target))
                }
                if target.currentWebDAVTab?.root.provider.usesPersonalSpace != true {
                    menu.addItem(item(target.currentWebDAVTab?.favoriteActionTitle ?? "Add to Favorites",
                        #selector(BrowserViewController.changeWebDAVFavorite(_:)), target: target))
                }
                if target.currentWebDAVTab?.canOpenSelectedPersonalSpaceLink == true {
                    menu.addItem(item("Open in Browser", #selector(BrowserViewController.openSelectedPersonalSpaceLink(_:)), target: target))
                    menu.addItem(item("Copy Private Link", #selector(BrowserViewController.copySelectedPersonalSpaceLink(_:)), target: target))
                }
                if target.currentWebDAVTab?.canInspectOpenCloudSharing == true {
                    menu.addItem(item("OpenCloud Sharing Details…", #selector(BrowserViewController.showOpenCloudSharing(_:)), target: target))
                }
                if target.currentWebDAVTab?.root.provider.usesClassicFileAPIs == true {
                    menu.addItem(item("Copy Existing Public Link…", #selector(BrowserViewController.copyExistingPublicLink(_:)), target: target))
                }
                if target.currentWebDAVTab?.root.provider == .nextcloud {
                    menu.addItem(item("Open in Browser", #selector(BrowserViewController.openSelectionInNextcloud(_:)), target: target))
                    menu.addItem(item("Copy Nextcloud Link", #selector(BrowserViewController.copyNextcloudLink(_:)), target: target))
                    menu.addItem(item("Nextcloud Details…", #selector(BrowserViewController.showNextcloudSharing(_:)), target: target))
                    if target.currentWebDAVTab?.canReadNextcloudComments == true {
                        menu.addItem(item("Nextcloud Comments…", #selector(BrowserViewController.showNextcloudComments(_:)), target: target))
                    }
                    if target.currentWebDAVTab?.canReadNextcloudItemActivity == true {
                        menu.addItem(item("Nextcloud File Activity…", #selector(BrowserViewController.showNextcloudItemActivity(_:)), target: target))
                    }
                    if target.currentWebDAVTab?.canPostNextcloudComment == true {
                        menu.addItem(item("Add Nextcloud Comment…", #selector(BrowserViewController.postNextcloudComment(_:)), target: target))
                    }
                    menu.addItem(item("Edit Nextcloud Tags…", #selector(BrowserViewController.editSelectedNextcloudTags(_:)), target: target))
                    if target.currentWebDAVTab?.canRestoreEarlierNextcloudVersion == true {
                        menu.addItem(item("Restore Earlier Nextcloud Version…", #selector(BrowserViewController.restoreEarlierNextcloudVersion(_:)), target: target))
                    }
                    if target.currentWebDAVTab?.canLabelEarlierVersion == true {
                        menu.addItem(item("Label Earlier Version…", #selector(BrowserViewController.labelEarlierNextcloudVersion(_:)), target: target))
                    }
                    if target.currentWebDAVTab?.canReviewVersionLabels == true {
                        menu.addItem(item("Version Label Activity…", #selector(BrowserViewController.reviewNextcloudVersionLabels(_:)), target: target))
                    }
                    if target.currentWebDAVTab?.offersFileCopies == true {
                        menu.addItem(item("Upload Files to Nextcloud…", #selector(BrowserViewController.uploadWebDAVFileCopy(_:)), target: target))
                        menu.addItem(item("Nextcloud Copy Activity…", #selector(BrowserViewController.reviewNextcloudCopies(_:)), target: target))
                        menu.addItem(item("Nextcloud File Change Activity…", #selector(BrowserViewController.reviewNextcloudRenames(_:)), target: target))
                    }
                }
                if let owner = target.currentWebDAVTab, owner.offersFileCopies || owner.offersOwnCloudUploads {
                    menu.addItem(item(owner.uploadFolderTitle + "…", #selector(BrowserViewController.uploadWebDAVFolder(_:)), target: target))
                }
                if let connectedProvider = target.currentWebDAVTab?.root.provider,
                   connectedProvider.usesClassicFileAPIs || connectedProvider.usesPersonalSpace {
                    menu.addItem(item("Version History…", #selector(BrowserViewController.showWebDAVVersionHistory(_:)), target: target))
                }
            }
            if target.isPCloudAPILocation {
                if target.currentPCloudAPITab?.canDownloadFolder == true {
                    menu.addItem(item("Download Folder…", #selector(BrowserViewController.downloadPCloudFolder(_:)), target: target))
                } else {
                    menu.addItem(item("Download from pCloud…", #selector(BrowserViewController.downloadPCloudSelection(_:)), target: target))
                }
                if target.currentPCloudAPITab?.canCopyToPCloudPane == true {
                    menu.addItem(item("Copy to pCloud Pane…", #selector(BrowserViewController.copyPCloudToPCloudPane(_:)), target: target))
                }
                if target.currentPCloudAPITab?.canCopyToNextcloudPane == true {
                    menu.addItem(item("Copy to Nextcloud Pane…", #selector(BrowserViewController.copyPCloudToNextcloudPane(_:)), target: target))
                }
                menu.addItem(item("Upload Files to pCloud…", #selector(BrowserViewController.uploadPCloudFile(_:)), target: target))
                if target.currentPCloudAPITab?.canUploadLocalFolder == true {
                    menu.addItem(item("Upload Folder to pCloud…", #selector(BrowserViewController.uploadPCloudFolder(_:)), target: target))
                }
                menu.addItem(item("Version History…", #selector(BrowserViewController.showPCloudRevisionHistory(_:)), target: target))
            }
            if target.isKoofrAPILocation {
                menu.addItem(item("Download from Koofr…", #selector(BrowserViewController.downloadKoofrSelection(_:)), target: target))
                if target.currentKoofrAPITab?.canDownloadFolder == true {
                    menu.addItem(item("Download Folder from Koofr…", #selector(BrowserViewController.downloadKoofrFolderSelection(_:)), target: target))
                }
                if target.currentKoofrAPITab?.canCopyToKoofrPane == true {
                    menu.addItem(item("Copy to Koofr Pane…", #selector(BrowserViewController.copyKoofrToKoofrPane(_:)), target: target))
                }
                if target.currentKoofrAPITab?.canMoveToKoofrPane == true {
                    menu.addItem(item("Move to Koofr Pane…", #selector(BrowserViewController.moveKoofrToKoofrPane(_:)), target: target))
                }
                if let owner = target.currentKoofrAPITab, owner.page?.canOfferFileCopies == true {
                    menu.addItem(item(owner.uploadCommandTitle, #selector(BrowserViewController.uploadKoofrFile(_:)), target: target))
                }
                if target.currentKoofrAPITab?.page?.folderNames.isEmpty == true {
                    menu.addItem(item("Koofr Activity…", #selector(BrowserViewController.reviewKoofrFileCopies(_:)), target: target))
                }
            }
            if target.isKDriveAPILocation {
                if target.currentKDriveAPITab?.canOpenFolderInNewTab == true {
                    menu.addItem(item("Open Folder in New Tab", #selector(BrowserViewController.openKDriveFolderInNewTab(_:)), target: target))
                }
                if target.currentKDriveAPITab?.canDownloadFolder == true {
                    menu.addItem(item("Download Folder…", #selector(BrowserViewController.downloadKDriveFolder(_:)), target: target))
                }
                menu.addItem(item("Version History…", #selector(BrowserViewController.showKDriveVersionHistory(_:)), target: target))
                if target.currentKDriveAPITab?.canRestoreEarlierVersion == true {
                    menu.addItem(item("Restore Earlier Version…", #selector(BrowserViewController.restoreEarlierKDriveVersion(_:)), target: target))
                }
                if target.currentKDriveAPITab?.page?.canOfferNewFiles == true {
                    menu.addItem(item("Upload Files to kDrive…", #selector(BrowserViewController.uploadKDriveFile(_:)), target: target))
                }
                menu.addItem(item("kDrive Copy Activity…", #selector(BrowserViewController.reviewKDriveFileCopies(_:)), target: target))
                menu.addItem(item("kDrive Trash…", #selector(BrowserViewController.reviewKDriveTrash(_:)), target: target))
                if target.currentKDriveAPITab?.canReviewTrashActivity == true {
                    menu.addItem(item("kDrive Trash Activity…", #selector(BrowserViewController.reviewKDriveTrashActivity(_:)), target: target))
                }
                if target.currentKDriveAPITab?.canReviewRenames == true {
                    menu.addItem(item("kDrive Rename & Move Activity…", #selector(BrowserViewController.reviewKDriveRenames(_:)), target: target))
                }
            }
            if target.isDropboxLocation {
                menu.addItem(item("Open Folder in New Tab", #selector(BrowserViewController.openDropboxFolderInNewTab(_:)), target: target))
                menu.addItem(item("Download from Dropbox…", #selector(BrowserViewController.downloadDropboxSelection(_:)), target: target))
                menu.addItem(item("Download Folder…", #selector(BrowserViewController.downloadDropboxFolderSelection(_:)), target: target))
                menu.addItem(item("Version History…", #selector(BrowserViewController.showDropboxVersionHistory(_:)), target: target))
                if target.currentDropboxTab?.canCompareChecksum == true {
                    menu.addItem(item("Compare Dropbox Checksum…", #selector(BrowserViewController.compareDropboxChecksum(_:)), target: target))
                }
                if target.currentDropboxTab?.canCopyEarlierVersion == true {
                    menu.addItem(item("Copy Earlier Dropbox Version…", #selector(BrowserViewController.copyEarlierDropboxVersion(_:)), target: target))
                }
                if target.currentDropboxTab?.canRestoreEarlierVersion == true {
                    menu.addItem(item("Restore Earlier Dropbox Version…",
                        #selector(BrowserViewController.restoreEarlierDropboxVersion(_:)), target: target))
                }
                let upload = target.currentDropboxTab?.addsOnePersonalFile == true ? "Upload File to Dropbox…" : "Upload Files to Dropbox…"
                menu.addItem(item(upload, #selector(BrowserViewController.uploadDropboxFile(_:)), target: target))
                menu.addItem(item("Upload Folder to Dropbox…", #selector(BrowserViewController.uploadDropboxFolder(_:)), target: target))
            }
            if target.isOneDriveLocation {
                menu.addItem(item("Open Folder in New Tab", #selector(BrowserViewController.openOneDriveFolderInNewTab(_:)), target: target))
                menu.addItem(item("Open in OneDrive", #selector(BrowserViewController.openOneDriveInBrowser(_:)), target: target))
                menu.addItem(item("Download from OneDrive…", #selector(BrowserViewController.downloadOneDriveSelection(_:)), target: target))
                menu.addItem(item("Download Folder…", #selector(BrowserViewController.downloadOneDriveFolderSelection(_:)), target: target))
                menu.addItem(item("Version History…", #selector(BrowserViewController.showOneDriveVersionHistory(_:)), target: target))
                menu.addItem(item("Check Sharing…", #selector(BrowserViewController.showOneDriveSharing(_:)), target: target))
                if target.currentOneDriveTab?.canCompareChecksum == true {
                    menu.addItem(item("Compare OneDrive Checksum…", #selector(BrowserViewController.compareOneDriveChecksum(_:)), target: target))
                }
                if target.currentOneDriveTab?.canCopyEarlierVersion == true {
                    menu.addItem(item("Copy Earlier OneDrive Version…", #selector(BrowserViewController.copyEarlierOneDriveVersion(_:)), target: target))
                }
                if target.currentOneDriveTab?.canCopyEarlierVersionToOneDrivePane == true {
                    menu.addItem(item("Copy Earlier Version to OneDrive Pane…", #selector(BrowserViewController.copyEarlierOneDriveVersionToPane(_:)), target: target))
                }
                if target.currentOneDriveTab?.canRestoreEarlierVersion == true {
                    menu.addItem(item("Restore Earlier OneDrive Version…",
                        #selector(BrowserViewController.restoreEarlierOneDriveVersion(_:)), target: target))
                }
                menu.addItem(item("Upload Files to OneDrive…", #selector(BrowserViewController.uploadOneDriveFile(_:)), target: target))
                menu.addItem(item("Upload Folder to OneDrive…", #selector(BrowserViewController.uploadOneDriveFolder(_:)), target: target))
            }
            if target.isSeafileLocation {
                if target.currentSeafileTab?.canCreateLibrary == true {
                    menu.addItem(item("New Seafile Library…", #selector(BrowserViewController.createSeafileLibrary(_:)), target: target))
                }
                if target.currentSeafileTab?.canRenameLibrary == true {
                    menu.addItem(item("Rename Seafile Library…", #selector(BrowserViewController.renameSeafileLibrary(_:)), target: target))
                }
                menu.addItem(item("Open Folder in New Tab", #selector(BrowserViewController.openSeafileFolderInNewTab(_:)), target: target))
                menu.addItem(item("Open in Seafile", #selector(BrowserViewController.openSelectionInSeafile(_:)), target: target))
                menu.addItem(item("Copy Seafile Link", #selector(BrowserViewController.copySelectedSeafileLink(_:)), target: target))
                if target.currentSeafileTab?.canChangeSelectedStar == true {
                    menu.addItem(item("Change Seafile Star…", #selector(BrowserViewController.changeSelectedSeafileStar(_:)), target: target))
                }
                menu.addItem(item("Download from Seafile…", #selector(BrowserViewController.downloadSeafileSelection(_:)), target: target))
                menu.addItem(item("Download Folder…", #selector(BrowserViewController.downloadSeafileFolderSelection(_:)), target: target))
                menu.addItem(item("Version History…", #selector(BrowserViewController.showSeafileVersionHistory(_:)), target: target))
                if target.currentSeafileTab?.allowsServerChanges == true {
                    menu.addItem(item("Copy Earlier Seafile Version…", #selector(BrowserViewController.copyEarlierSeafileVersion(_:)), target: target))
                }
                if target.currentSeafileTab?.canCopyEarlierVersionToSeafilePane == true {
                    menu.addItem(item("Copy Earlier Version to Seafile Pane…", #selector(BrowserViewController.copyEarlierSeafileVersionToPane(_:)), target: target))
                }
                menu.addItem(item("Upload Files to Seafile…", #selector(BrowserViewController.uploadSeafileFile(_:)), target: target))
                menu.addItem(item("Upload Folder to Seafile…", #selector(BrowserViewController.uploadSeafileFolder(_:)), target: target))
                menu.addItem(item("Seafile Activity…", #selector(BrowserViewController.reviewSeafileUploads(_:)), target: target))
            }
            if target.isS3BucketLocation {
                let folderTitle = target.currentS3BucketTab?.openFolderTabTitle ?? "Open Folder in New Tab"
                menu.addItem(item(folderTitle, #selector(BrowserViewController.openS3FolderInNewTab(_:)), target: target))
                if target.currentS3BucketTab?.offersVersionHistory == true {
                    menu.addItem(item("Version History…", #selector(BrowserViewController.showS3VersionHistory(_:)), target: target))
                }
                if target.currentS3BucketTab?.offersAmazonVersionHistory == true {
                    menu.addItem(item("Object Tags…", #selector(BrowserViewController.showS3ObjectTags(_:)), target: target))
                    menu.addItem(item("Object Lock Status…", #selector(BrowserViewController.showS3ObjectLockStatus(_:)), target: target))
                }
                if let storage = target.currentS3BucketTab, storage.offersEarlierVersionCopy {
                    menu.addItem(item(storage.copyEarlierVersionTitle + "…", #selector(BrowserViewController.copyEarlierS3Version(_:)), target: target))
                }
                let title = target.currentS3BucketTab?.hasDownloadGroup == true ? "Download Selected Files from S3…" : "Download from S3…"
                menu.addItem(item(title, #selector(BrowserViewController.downloadS3Selection(_:)), target: target))
                menu.addItem(item("Download Folder…", #selector(BrowserViewController.downloadS3FolderSelection(_:)), target: target))
                if target.currentS3BucketTab?.canCheckArchiveAvailability == true {
                    menu.addItem(item("Check Archive Availability", #selector(BrowserViewController.checkS3ArchiveAvailability(_:)), target: target))
                }
                if target.currentS3BucketTab?.canRequestArchiveRestore == true {
                    menu.addItem(item("Request Restore…", #selector(BrowserViewController.requestS3ArchiveRestore(_:)), target: target))
                }
                if target.currentS3BucketTab?.canDownloadRestoredArchive == true {
                    menu.addItem(item("Download Restored Copy…", #selector(BrowserViewController.downloadS3RestoredArchive(_:)), target: target))
                }
                if target.currentS3BucketTab?.canReviewArchiveRestores == true {
                    menu.addItem(item("Archive Activity…", #selector(BrowserViewController.reviewS3ArchiveRestores(_:)), target: target))
                }
                if target.currentS3BucketTab?.canReviewEarlierVersionActivity == true {
                    menu.addItem(item("S3 Version Activity…", #selector(BrowserViewController.reviewS3EarlierVersionActivity(_:)), target: target))
                }
                if target.currentS3BucketTab?.canReviewAWSOriginalSaves == true {
                    menu.addItem(item("S3 Save Activity…", #selector(BrowserViewController.reviewAWSOriginalSaves(_:)), target: target))
                }
                if target.currentS3BucketTab?.canReviewR2OriginalSaves == true {
                    menu.addItem(item("R2 Original Save Activity…", #selector(BrowserViewController.reviewR2OriginalSaves(_:)), target: target))
                }
                if let storage = target.currentS3BucketTab {
                    if storage.offersFileUpload {
                        menu.addItem(item(storage.fileUploadTitle, #selector(BrowserViewController.uploadS3File(_:)), target: target))
                    }
                    if storage.offersLocalFolderUpload {
                        menu.addItem(item("Upload Folder to Amazon S3…", #selector(BrowserViewController.uploadS3Folder(_:)), target: target))
                    }
                    if storage.offersUploadActivity {
                        menu.addItem(item(storage.uploadActivityTitle + "…", #selector(BrowserViewController.reviewS3Uploads(_:)), target: target))
                    }
                }
            }
            if target.isGoogleDriveLocation {
                if let drive = target.currentGoogleDriveTab, drive.isTrash {
                    menu.addItem(item(drive.restoreSelectionMenuTitle,
                        #selector(BrowserViewController.restoreGoogleDriveSelection(_:)), target: target))
                }
                menu.addItem(item("Open Google Drive Folder in New Tab", #selector(BrowserViewController.openDriveFolderInNewTab(_:)), target: target))
                if target.currentGoogleDriveTab?.canShowFileShortcutTarget == true {
                    menu.addItem(item("Show Shortcut Target in My Drive", #selector(BrowserViewController.showDriveFileShortcutTarget(_:)), target: target))
                }
                menu.addItem(item("Copy to Other Drive Pane…", #selector(BrowserViewController.copyDriveItemToOtherPane(_:)), target: target))
                menu.addItem(item("Download from Google Drive…", #selector(BrowserViewController.downloadDriveSelection(_:)), target: target))
                menu.addItem(item("Download Google Drive Folder…", #selector(BrowserViewController.downloadDriveFolderSelection(_:)), target: target))
                let isSharedUpload = target.currentGoogleDriveTab?.offersSharedDriveFileUpload == true
                let upload = isSharedUpload ? "Upload Files to Shared Drive…" : "Upload Files to Google Drive…"
                menu.addItem(item(upload, #selector(BrowserViewController.uploadDriveFiles(_:)), target: target))
                let uploadFolder = isSharedUpload ? "Upload Folder to Shared Drive…" : "Upload Folder to Google Drive…"
                menu.addItem(item(uploadFolder, #selector(BrowserViewController.uploadDriveFolder(_:)), target: target))
                menu.addItem(item("Google Drive Version History…", #selector(BrowserViewController.showDriveVersions(_:)), target: target))
                if target.currentGoogleDriveTab?.canReadComments == true {
                    menu.addItem(item("Google Drive Comments…", #selector(BrowserViewController.showDriveComments(_:)), target: target))
                }
                if target.currentGoogleDriveTab?.canCopyEarlierVersion == true {
                    menu.addItem(item("Copy Earlier Google Drive Version…", #selector(BrowserViewController.copyEarlierDriveVersion(_:)), target: target))
                }
                menu.addItem(item("Review Drive Activity…", #selector(BrowserViewController.reviewDriveActivity(_:)), target: target))
            }
            menu.addItem(.separator())
            addSection("New", to: menu) { section in
                section.addItem(newFolderItem(target: target, shortcut: true))
                section.addItem(newFolderItem(target: target, named: true))
                if LocalTextEditorFeature.ordinaryEnabled {
                    section.addItem(item(FilenamePrompt.newFileTitle + "…", #selector(BrowserViewController.createTextFile(_:)), target: target))
                }
                if BlankDiskImageCreation.available, target.location.directoryURL != nil {
                    section.addItem(item("New Disk Image…", #selector(BrowserViewController.createBlankDiskImage(_:)), target: target))
                    section.addItem(item("Disk Image with Selected Files…",
                        #selector(BrowserViewController.createDiskImageWithSelectedFiles(_:)), target: target))
                }
                for upload in [BrowserCommand.copyLocalFilesToICloud, .copyLocalFolderToICloud] where upload.isPresentedInBuild {
                    section.addItem(item(upload.title + "…", upload.selector, target: target))
                }
                if SelectionGroupFeature.available {
                    section.addItem(item("New Folder with Selection", #selector(BrowserViewController.newFolderWithSelection(_:)), key: "n", modifiers: [.command, .control], target: target))
                }
            }
            addDiskImageTools(to: menu, target: target)
            let reviewsDuplicateName = target.isGoogleDriveLocation || target.isDropboxLocation || target.isOneDriveLocation
                || target.isS3BucketLocation || target.isPCloudAPILocation || target.isKoofrAPILocation || target.isKDriveAPILocation
                || target.currentWebDAVTab?.root.provider == .nextcloud || target.iCloudDuplicateSelection != nil
            menu.addItem(item(reviewsDuplicateName ? "Duplicate…" : "Duplicate",
                #selector(BrowserViewController.duplicateSelection(_:)), target: target))
            menu.addItem(item(target.copyToOtherPaneTitle,
                #selector(BrowserViewController.copyToOtherPane(_:)), target: target))
            menu.addItem(item(target.moveToOtherPaneTitle,
                #selector(BrowserViewController.moveToOtherPane(_:)), target: target))
            menu.addItem(item("Rename…", #selector(BrowserViewController.renameSelection(_:)), target: target))
            menu.addItem(item("Rename Items…", #selector(BrowserViewController.batchRenameSelection(_:)),
                key: "r", modifiers: [.command, .shift], target: target))
            menu.addItem(item(target.trashCommandTitle, #selector(BrowserViewController.trashSelection(_:)), target: target))
            if SFTPRemoteActionFeature.available || SMBRemoteActionFeature.available {
                menu.addItem(item("Delete Permanently…", #selector(BrowserViewController.deleteRemoteFilePermanently(_:)), target: target))
            }
            addSection("Archives", to: menu) { section in
                section.addItem(item("Browse Archive…", #selector(BrowserViewController.browseZIP(_:)), target: target))
                section.addItem(item("Extract to New Folder", #selector(BrowserViewController.extractArchiveDirect(_:)), target: target))
                section.addItem(item("Extract…", #selector(BrowserViewController.extractArchive(_:)), target: target))
                section.addItem(item(target.quickCompressionCommandTitle, #selector(BrowserViewController.compressSelection(_:)), target: target))
                section.addItem(item(ArchiveCreationActivation.commandTitle, #selector(BrowserViewController.createZIP(_:)), target: target))
            }
            addSection("Transfers", to: menu) { section in
                if SMBRemoteActionFeature.movesAvailable || SFTPRemoteActionFeature.movesAvailable {
                    section.addItem(item("Move To…", #selector(BrowserViewController.moveServerSelection(_:)), target: target))
                }
                if SMBRemoteActionFeature.copiesAvailable || SFTPRemoteActionFeature.copiesAvailable {
                    section.addItem(item("Copy To…", #selector(BrowserViewController.copyServerSelection(_:)), target: target))
                }
                section.addItem(item("Upload to SFTP Pane…", #selector(BrowserViewController.uploadToSFTPPane(_:)), target: target))
                if SMBUploadFeature.available {
                    section.addItem(item(SMBUploadFeature.commandTitle, #selector(BrowserViewController.uploadFileToSMB(_:)), target: target))
                    section.addItem(item("SMB Upload Outcomes…", #selector(BrowserViewController.showSMBUploadOutcomes(_:)), target: target))
                }
            }
            addSection("Copy Details", to: menu) { section in
                section.addItem(item(target.isGoogleDriveLocation ? "Copy Drive Link" : "Copy Path",
                    #selector(BrowserViewController.copyPath(_:)), key: "c", modifiers: [.command, .option], target: target))
                section.addItem(item("Copy Names", #selector(BrowserViewController.copyNames(_:)), target: target))
                section.addItem(item("Copy Relative Paths", #selector(BrowserViewController.copyRelativePaths(_:)), target: target))
            }
            addSection("Clipboard Options", to: menu) { section in
                section.addItem(item("Move Copied Items Here", #selector(BrowserViewController.moveCopiedFiles(_:)), key: "v", modifiers: [.command, .option], target: target))
                section.addItem(item("Paste with Options…", #selector(BrowserViewController.pasteWithOptions(_:)), target: target))
            }
            menu.addItem(.separator())
            menu.addItem(item(target.fileUndoCommandTitle, #selector(BrowserViewController.undoFileOperation(_:)), target: target))
            addSection("Operations", to: menu) { section in
                section.addItem(item("File Operation Details", #selector(BrowserViewController.showFileOperationDetails(_:)), target: target))
                section.addItem(item("Transfer Queue…", #selector(BrowserViewController.showTransferQueue(_:)), target: target))
                section.addItem(item("Last Operation Results…", #selector(BrowserViewController.showLastOperationResult(_:)), target: target))
                section.addItem(item("Continue Remaining", #selector(BrowserViewController.continueRemainingTransfer(_:)), target: target))
                section.addItem(item("Stop File Operation", #selector(BrowserViewController.cancelFileOperation(_:)), target: target))
                if ApplicationLocalTextEditors.iCloudFolderCommandsAvailable {
                    section.addItem(item("Review iCloud Copies…", #selector(BrowserViewController.reviewICloudFolderCopies(_:)), target: target))
                    section.addItem(item("Review iCloud Renames…", #selector(BrowserViewController.reviewICloudFolderRenames(_:)), target: target))
                }
                if ApplicationLocalTextEditors.iCloudCopiesAvailable {
                    section.addItem(item("Review iCloud Moves…", #selector(BrowserViewController.reviewICloudFolderMoves(_:)), target: target))
                }
            }
            menu.addItem(.separator())
            menu.addItem(item("Properties…", #selector(BrowserViewController.showProperties(_:)), key: "i", target: target))
            menu.addItem(item("Names & Labels…", #selector(BrowserViewController.editPrivateNames(_:)), target: target))
        case .view:
            menu.addItem(item("Refresh", #selector(BrowserViewController.refresh(_:)), key: "r", target: target))
            menu.addItem(item("Focus Filter or Search", #selector(BrowserViewController.focusFilter(_:)), key: "f", target: target))
            menu.addItem(item("Search Folders or This Mac…", #selector(BrowserViewController.showMetadataSearch(_:)), key: "f", modifiers: [.command, .shift], target: target))
            menu.addItem(item("Filter Loaded Items", #selector(BrowserViewController.chooseDirectFilter(_:)), target: target))
            menu.addItem(item(target.isGoogleDriveLocation ? "Find by Name in Drive…" : "Search Folder",
                #selector(BrowserViewController.chooseFolderSearch(_:)), target: target))
            menu.addItem(item("Search This Mac", #selector(BrowserViewController.chooseThisMacSearch(_:)), target: target))
            menu.addItem(item("Find in Folder Contents…", #selector(BrowserViewController.findInFolderContents(_:)), key: "f", modifiers: [.command, .option], target: target))
            menu.addItem(item("Smart Storage Cleanup & Duplicates…", #selector(BrowserViewController.openSmartStorageCleanup(_:)), target: target))
            menu.addItem(item("Preview Pane", #selector(BrowserViewController.toggleInlinePreview(_:)), key: "p", modifiers: [.command, .shift], target: target))
            menu.addItem(item("Hide Sidebar", #selector(BrowserViewController.toggleSidebar(_:)), target: target))
            menu.addItem(item("Customize Sidebar…", #selector(BrowserViewController.showSidebarCustomization(_:)), target: target))
            if target.showsComputerVolumes {
                menu.addItem(item("Show Empty Network Storage Section",
                    #selector(BrowserViewController.toggleEmptyNetworkStorage(_:)), target: target))
            }
            menu.addItem(.separator())
            menu.addItem(item("Split Pane Right", #selector(BrowserViewController.splitPaneRight(_:)), target: target))
            menu.addItem(item("Split Pane Below", #selector(BrowserViewController.splitPaneBelow(_:)), target: target))
            menu.addItem(item("Close Pane (Keep Tabs)", #selector(BrowserViewController.closePane(_:)), target: target))
            menu.addItem(item("Focus Next Pane", #selector(BrowserViewController.focusOtherPane(_:)), key: "\t", modifiers: [.command, .option], target: target))
            menu.addItem(item(WorkspaceDividerAction.swap.title, #selector(BrowserViewController.swapPaneSides(_:)), target: target))
            menu.addItem(item(WorkspaceDividerAction.balance.title, #selector(BrowserViewController.balancePaneSizes(_:)), target: target))
            for command in [BrowserCommand.enlargePane, .shrinkPane] {
                menu.addItem(item(command.title, command.selector, target: target))
            }
            menu.addItem(item(WorkspaceDividerAction.rotate.title, #selector(BrowserViewController.rotatePaneSplit(_:)), target: target))
            menu.addItem(item(WorkspaceDividerAction.link.title, #selector(BrowserViewController.toggleLinkedPaneNavigation(_:)), target: target))
            menu.addItem(item(WorkspaceDividerAction.selectMatch.title, #selector(BrowserViewController.selectMatchingPaneItem(_:)), target: target))
            menu.addItem(item(WorkspaceDividerAction.compareGit.title, #selector(BrowserViewController.comparePaneGitCheckouts(_:)), target: target))
            menu.addItem(.separator())
            menu.addItem(item("Show Hidden Files", #selector(BrowserViewController.toggleHidden(_:)), key: ".", modifiers: [.command, .shift], target: target))
            menu.addItem(item("Show Title Bar Menus", #selector(BrowserViewController.toggleCommandRow(_:)), target: target))
            menu.addItem(item("Show Path Bar", #selector(BrowserViewController.togglePathBar(_:)), key: "p", modifiers: [.command, .option], target: target))
            menu.addItem(.separator())
            for entry in viewModeMenu(target: target).items {
                entry.menu?.removeItem(entry)
                menu.addItem(entry)
            }
            menu.addItem(item("Compact Rows", #selector(BrowserViewController.toggleCompactRows(_:)), target: target))
            menu.addItem(item("Show Filename Extensions", #selector(BrowserViewController.toggleExtensions(_:)), target: target))
            menu.addItem(item("Folders First", #selector(BrowserViewController.toggleFoldersFirst(_:)), target: target))
            let columns = NSMenuItem(title: "Columns", action: nil, keyEquivalent: "")
            columns.submenu = columnMenu(target: target)
            menu.addItem(columns)
            let sortItem = NSMenuItem(title: "Sort By", action: nil, keyEquivalent: "")
            let sortMenu = NSMenu(title: "Sort By")
            for (tag, column) in BrowserColumn.allCases.enumerated() {
                let entry = item(column.title, #selector(BrowserViewController.changeSort(_:)), target: target)
                entry.tag = tag
                sortMenu.addItem(entry)
            }
            sortMenu.addItem(.separator())
            sortMenu.addItem(item("Ascending", #selector(BrowserViewController.toggleAscending(_:)), target: target))
            sortItem.submenu = sortMenu
            menu.addItem(sortItem)
            let folderView = NSMenuItem(title: "Folder View", action: nil, keyEquivalent: "")
            let folderMenu = NSMenu(title: "Folder View")
            folderMenu.addItem(item("Save View for This Folder", #selector(BrowserViewController.saveFolderView(_:)), target: target))
            folderMenu.addItem(item("Apply Saved Folder View", #selector(BrowserViewController.applySavedFolderView(_:)), target: target))
            folderMenu.addItem(item("Forget Saved Folder View", #selector(BrowserViewController.forgetFolderView(_:)), target: target))
            folderMenu.addItem(.separator())
            folderMenu.addItem(item("Manage Saved Folder Views…", #selector(BrowserViewController.showFolderViews(_:)), target: target))
            folderView.submenu = folderMenu; menu.addItem(folderView)
        case .go:
            menu.addItem(item("Switch Layout Profile…", #selector(BrowserViewController.switchLaunchProfile(_:)), target: target))
            menu.addItem(item("Remembered Items…", #selector(BrowserViewController.showPrivateNames(_:)), target: target))
            menu.addItem(item("Storage Analysis…", #selector(BrowserViewController.showStorageAnalysis(_:)), target: target))
            if DriveManagementFeature.ordinaryEnabled {
                menu.addItem(item("Drives…", #selector(BrowserViewController.showDriveManagement(_:)), target: target))
            }
            menu.addItem(.separator())
            menu.addItem(item("Back", #selector(BrowserViewController.goBack(_:)), key: "[", target: target))
            menu.addItem(item("Forward", #selector(BrowserViewController.goForward(_:)), key: "]", target: target))
            menu.addItem(item("Up", #selector(BrowserViewController.goUp(_:)), key: String(UnicodeScalar(0xF700)!), target: target))
            menu.addItem(.separator())
            menu.addItem(item("This Mac", #selector(BrowserViewController.goComputer(_:)), key: "c", modifiers: [.command, .shift], target: target))
            menu.addItem(item("Home", #selector(BrowserViewController.goHome(_:)), key: "h", modifiers: [.command, .shift], target: target))
            addConnections(to: menu, target: target)
            addCloudNavigation(to: menu, target: target)
            menu.addItem(item("Edit Location", #selector(BrowserViewController.focusLocation(_:)), key: "l", target: target))
            menu.addItem(item("Open Terminal Here", #selector(BrowserViewController.openTerminalHere(_:)), target: target))
            addSection("Keyboard Navigation", to: menu) { section in
                section.addItem(item("Next Browser Control", #selector(BrowserViewController.nextBrowserControl(_:)), target: target))
                section.addItem(item("Previous Browser Control", #selector(BrowserViewController.previousBrowserControl(_:)), target: target))
                section.addItem(item("Show Context Menu", #selector(BrowserViewController.showKeyboardContextMenu(_:)), target: target))
            }
            menu.addItem(.separator())
            menu.addItem(item("Pin Current Folder", #selector(BrowserViewController.pinCurrentFolder(_:)), target: target))
            menu.addItem(item("Rename Pin Label…", #selector(BrowserViewController.renameSelectedPin(_:)), target: target))
            menu.addItem(item("Remove Selected Pin", #selector(BrowserViewController.removeSelectedPin(_:)), target: target))
            menu.addItem(item("Move Pin Up", #selector(BrowserViewController.moveSelectedPinUp(_:)), target: target))
            menu.addItem(item("Move Pin Down", #selector(BrowserViewController.moveSelectedPinDown(_:)), target: target))
            menu.addItem(.separator())
            menu.addItem(item("Remember Folder Access…", #selector(BrowserViewController.rememberFolder(_:)), target: target))
            menu.addItem(item("Manage Folder Access…", #selector(BrowserViewController.manageFolderAccess(_:)), target: target))
            menu.addItem(item("Review Folder Privacy…", #selector(BrowserViewController.openPrivacySettings(_:)), target: target))
            menu.addItem(item("Operation Recovery…", #selector(BrowserViewController.showOperationRecovery(_:)), target: target))
            if OwnedTrashFeature.browseAvailable {
                menu.addItem(item("Traverse Trash…", #selector(BrowserViewController.showOwnedTrash(_:)), target: target))
            }
        case .settings:
            menu.addItem(item("Settings…", #selector(BrowserViewController.showSettings(_:)), key: ",", target: target))
            menu.addItem(.separator())
            menu.addItem(item("Show Title Bar Menus", #selector(BrowserViewController.toggleCommandRow(_:)), target: target))
        case .help:
            menu.addItem(item("What's New…", #selector(BrowserViewController.showWhatsNew(_:)), target: target))
            menu.addItem(item("Check for Updates…", #selector(BrowserViewController.showAppUpdates(_:)), target: target))
            menu.addItem(item("App Logs…", #selector(BrowserViewController.showDiagnosticHistory(_:)), target: target))
            menu.addItem(item("Crash Reports & Feedback…", #selector(BrowserViewController.showCrashReports(_:)), target: target))
            menu.addItem(item("About Traverse…", #selector(BrowserViewController.showTraverseAbout(_:)), target: target))
            menu.addItem(item("Diagnostic Details…", #selector(BrowserViewController.showSupportDetails(_:)), target: target))
            menu.addItem(item("Receive with AirDrop…", #selector(BrowserViewController.showAirDropReceivingHelp(_:)), target: target))
            menu.addItem(.separator())
            menu.addItem(item("Get Help ↗", #selector(BrowserViewController.openTraverseSupport(_:)), target: target))
            menu.addItem(item("Support Traverse…", #selector(BrowserViewController.showCommunitySupport(_:)), target: target))
            menu.addItem(item("Source Code on GitHub ↗", #selector(BrowserViewController.openTraverseSource(_:)), target: target))
            menu.addItem(item("Respawn Studios Discord ↗", #selector(BrowserViewController.openTraverseDiscord(_:)), target: target))
            menu.addItem(item("Report a Bug…", #selector(BrowserViewController.openTraverseBugReport(_:)), target: target))
            menu.addItem(item("Send Feedback ↗", #selector(BrowserViewController.openTraverseFeedback(_:)), target: target))
            menu.addItem(.separator())
            menu.addItem(item("Find a Command…", #selector(BrowserViewController.findCommand(_:)), target: target))
            menu.addItem(item("Show Me Around…", #selector(BrowserViewController.showTraverseTour(_:)), target: target))
        }
        BrowserShortcutMenus.bind(menu, to: target)
        return menu
    }

    static func viewModeMenu(target: BrowserViewController) -> NSMenu {
        let menu = NSMenu(title: "View")
        for (index, mode) in BrowserViewMode.allCases.enumerated() {
            let entry = item(mode.rawValue, #selector(BrowserViewController.changeViewMode(_:)), target: target)
            entry.tag = index
            entry.image = symbol(mode.symbolName, mode.rawValue)?.withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
            menu.addItem(entry)
        }
        BrowserShortcutMenus.bind(menu, to: target)
        return menu
    }

    static func openWithItem(target: BrowserViewController) -> NSMenuItem {
        // Let AppKit install submenuAction/its native target. A custom action
        // opens a second popup on click instead of the same native child menu.
        let entry = NSMenuItem(title: "Open With", action: nil, keyEquivalent: "")
        entry.submenu = target.openAndShare.makeOpenWithMenu()
        return entry
    }

    static func columnMenu(target: BrowserViewController) -> NSMenu {
        let menu = NSMenu(title: "Columns")
        for column in BrowserColumn.allCases {
            let entry = item(column.title, #selector(BrowserViewController.toggleColumn(_:)), target: target)
            entry.tag = column.toggleTag
            menu.addItem(entry)
        }
        BrowserShortcutMenus.bind(menu, to: target)
        return menu
    }

    static func fileContextMenu(target: BrowserViewController) -> NSMenu {
        let menu = NSMenu()
        func command(_ title: String, _ action: Selector) -> NSMenuItem {
            item(title, action, target: target)
        }
        func group(_ items: [NSMenuItem], keepClipboard: Bool = false) {
            let visible = items.filter { entry in
                entry.submenu != nil || target.commandEnabled(entry.action)
                    || keepClipboard && [#selector(BrowserViewController.cutFileURLs(_:)),
                        #selector(BrowserViewController.copyFileURLs(_:)), #selector(BrowserViewController.pasteFileURLs(_:))].contains(entry.action)
            }
            guard !visible.isEmpty else { return }
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            for entry in visible { menu.addItem(entry) }
        }
        guard !target.selectedURLs.isEmpty else {
            var creation = [newFolderItem(target: target)]
            if !target.isRemoteLocation && !target.isArchiveLocation { creation.append(newFolderItem(target: target, named: true)) }
            let upload = BrowserCommand.copyLocalFilesToICloud
            let uploadFolder = BrowserCommand.copyLocalFolderToICloud
            group(creation + [
                command(FilenamePrompt.newFileTitle + "…", #selector(BrowserViewController.createTextFile(_:))),
                command(upload.title + "…", upload.selector),
                command(uploadFolder.title + "…", uploadFolder.selector)])
            group([command("Paste", #selector(BrowserViewController.pasteFileURLs(_:))),
                command("Paste with Options…", #selector(BrowserViewController.pasteWithOptions(_:)))], keepClipboard: true)
            group([command("Select by Name…", #selector(BrowserViewController.selectByName(_:))),
                command("Compare with Other Pane…", #selector(BrowserViewController.compareFolders(_:))),
                command("Compare Git Revisions…", #selector(BrowserViewController.compareGitRevisions(_:))),
                command("Git Folder History…", #selector(BrowserViewController.showGitFolderHistory(_:))),
                command("Open Terminal Here", #selector(BrowserViewController.openTerminalHere(_:))),
                command(target.cloudAvailabilityMenuTitle, #selector(BrowserViewController.showDownloadOptions(_:))),
                command("Review iCloud Copies…", #selector(BrowserViewController.reviewICloudFolderCopies(_:))),
                command("Review iCloud Renames…", #selector(BrowserViewController.reviewICloudFolderRenames(_:))),
                command("Review iCloud Moves…", #selector(BrowserViewController.reviewICloudFolderMoves(_:))),
                command("Refresh", #selector(BrowserViewController.refresh(_:)))])
            return menu
        }
        group([command("Open", #selector(BrowserViewController.openSelection(_:))),
            command("Open in New Tab", #selector(BrowserViewController.openSelectionInNewTab(_:))),
            command(target.cloudAvailabilityMenuTitle,
                #selector(BrowserViewController.showDownloadOptions(_:))),
            command("Edit in Traverse", #selector(BrowserViewController.editTextInTraverse(_:))),
            command("Compare Files", #selector(BrowserViewController.compareSelectedFiles(_:))),
            command(target.textComparisonTitle, #selector(BrowserViewController.compareTextFiles(_:))),
            command("Compare File Across Revisions…", #selector(BrowserViewController.compareSelectedGitFileRevisions(_:))),
            command("Git File History…", #selector(BrowserViewController.showGitFileHistory(_:))),
            command(target.selectedItemCount == 2 ? "Compare Folders…" : "Compare with Other Pane…",
                #selector(BrowserViewController.compareFolders(_:))),
            command("Open in Terminal", #selector(BrowserViewController.openSelectedFolderInTerminal(_:)))])
        group(gitIndexItems(target: target))
        if target.selectedItemCount == 1 && target.commandEnabled(#selector(BrowserViewController.openSelectedFileInDefaultApp(_:))) {
            menu.addItem(openWithItem(target: target))
        }
        var creationEntries = [newFolderItem(target: target)]
        if !target.isRemoteLocation && !target.isArchiveLocation {
            creationEntries.append(newFolderItem(target: target, named: true))
        }
        creationEntries.append(command(FilenamePrompt.newFileTitle + "…", #selector(BrowserViewController.createTextFile(_:))))
        let enabledCreation = creationEntries.filter { target.commandEnabled($0.action) }
        if !enabledCreation.isEmpty {
            let newItem = NSMenuItem(title: "New", action: nil, keyEquivalent: "")
            let newSubmenu = NSMenu(title: "New")
            for entry in enabledCreation { newSubmenu.addItem(entry) }
            newItem.submenu = newSubmenu
            group([newItem])
        }
        group([command("Cut", #selector(BrowserViewController.cutFileURLs(_:))),
            command("Copy", #selector(BrowserViewController.copyFileURLs(_:))),
            command("Copy Path", #selector(BrowserViewController.copyPath(_:))),
            command(target.iCloudDuplicateSelection == nil ? "Duplicate" : "Duplicate…",
                #selector(BrowserViewController.duplicateSelection(_:))),
            command("New Folder with Selection", #selector(BrowserViewController.newFolderWithSelection(_:))),
            command("Select by Name…", #selector(BrowserViewController.selectByName(_:))),
            command(target.copyToOtherPaneTitle, #selector(BrowserViewController.copyToOtherPane(_:))),
            command(target.moveToOtherPaneTitle, #selector(BrowserViewController.moveToOtherPane(_:))),
            command("Paste Into Folder", #selector(BrowserViewController.pasteIntoSelection(_:)))], keepClipboard: true)
        let tools = [command("Share…", #selector(BrowserViewController.shareSelection(_:))),
            command("Send via AirDrop…", #selector(BrowserViewController.sendViaAirDrop(_:))),
            command("Quick Look", #selector(BrowserViewController.showQuickLook(_:))),
            command(ArchiveActionNames.extractionTitle(for: target.selectedArchiveURL), #selector(BrowserViewController.extractArchiveDirect(_:))),
            command("Extract…", #selector(BrowserViewController.extractArchive(_:))),
            command(target.quickCompressionCommandTitle, #selector(BrowserViewController.compressSelection(_:))),
            command(ArchiveCreationActivation.commandTitle, #selector(BrowserViewController.createZIP(_:))),
            command("Pin Folder", #selector(BrowserViewController.toggleSelectedFolderPin(_:)))]
        group(tools)
        let rename = target.orderedSelectedURLs.count > 1
            ? command("Rename Items…", #selector(BrowserViewController.batchRenameSelection(_:)))
            : command("Rename…", #selector(BrowserViewController.renameSelection(_:)))
        let permanentDelete = command("Delete Permanently…", #selector(BrowserViewController.deleteSelectionPermanently(_:)))
        permanentDelete.keyEquivalent = "\u{8}"
        permanentDelete.keyEquivalentModifierMask = [.command, .option]
        permanentDelete.isAlternate = true
        group([rename, command(target.trashCommandTitle, #selector(BrowserViewController.trashSelection(_:))), permanentDelete])
        let copy = NSMenuItem(title: "Copy Details", action: nil, keyEquivalent: "")
        let details = NSMenu()
        for entry in [command("Copy Names", #selector(BrowserViewController.copyNames(_:))),
            command("Copy Relative Paths", #selector(BrowserViewController.copyRelativePaths(_:)))] where target.commandEnabled(entry.action) {
            details.addItem(entry)
        }
        if !details.items.isEmpty { copy.submenu = details }
        var information = [command("Properties…", #selector(BrowserViewController.showProperties(_:))),
            command("Review Recovery Folder…", #selector(BrowserViewController.reviewSelectedRecoveryFolder(_:))),
            command("Names & Labels…", #selector(BrowserViewController.editPrivateNames(_:))),
            command("Open Containing Folder", #selector(BrowserViewController.openContainingFolder(_:)))]
        if !target.isRemoteLocation, !target.isArchiveLocation, !target.showsComputerVolumes,
           !target.orderedSelectedURLs.isEmpty, target.orderedSelectedURLs.allSatisfy(\.isFileURL) {
            let tagsItem = NSMenuItem()
            let urls = target.orderedSelectedURLs
            let selectedURLSet = Set(urls)
            let entriesByURL = Dictionary(
                target.displayedEntries.filter { selectedURLSet.contains($0.url) }.map { ($0.url, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            var initialCommon: Set<String>?
            for url in urls.prefix(32) {
                if let entry = entriesByURL[url] {
                    let tags = Set(entry.finderTags.map { $0.lowercased() })
                    initialCommon = initialCommon.map { $0.intersection(tags) } ?? tags
                    if initialCommon?.isEmpty == true { break }
                }
            }
            let bar = FinderTagMenuItemView(
                initialActiveTags: initialCommon ?? [],
                microAnimations: target.settings.motion.allows(.microAnimations),
                onSelectTag: { [weak target, weak tagsItem] colorName in
                    tagsItem?.menu?.cancelTracking()
                    target?.toggleFinderTagByName(colorName)
                },
                onOpenTagsPanel: { [weak target, weak tagsItem] in
                    tagsItem?.menu?.cancelTracking()
                    target?.showProperties(nil)
                }
            )
            tagsItem.view = bar
            information.insert(tagsItem, at: 0)
        }
        if copy.submenu != nil { information.insert(copy, at: 0) }
        group(information)
        return menu
    }

    static func applicationMenu(target: BrowserViewController) -> NSMenu {
        ApplicationRemoteSavedVersions.shared.bind(browser: target)
        let main = NSMenu()
        let app = NSMenu(title: "Traverse")
        app.addItem(item("About Traverse", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), target: NSApplication.shared))
        app.addItem(item("Third-Party Notices…", #selector(BrowserViewController.showBundledNotices(_:)), target: target))
        app.addItem(item("Diagnostic Details…", #selector(BrowserViewController.showSupportDetails(_:)), target: target))
        app.addItem(.separator())
        app.addItem(item("Settings…", #selector(BrowserViewController.showSettings(_:)), key: ",", target: target))
        app.addItem(.separator())
        app.addItem(item("Hide Traverse", #selector(NSApplication.hide(_:)), key: "h", target: NSApplication.shared))
        app.addItem(item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), key: "h", modifiers: [.command, .option], target: NSApplication.shared))
        app.addItem(item("Show All", #selector(NSApplication.unhideAllApplications(_:)), target: NSApplication.shared))
        app.addItem(.separator())
        app.addItem(item("Quit Traverse", #selector(NSApplication.terminate(_:)), key: "q", target: NSApplication.shared))
        add(app, to: main)
        add(menu(.file, target: target), to: main)
        let edit = NSMenu(title: "Edit")
        edit.addItem(item("Undo", #selector(FileTableView.undo(_:)), key: "z", target: nil))
        edit.addItem(item("Redo", Selector(("redo:")), key: "z", modifiers: [.command, .shift], target: nil))
        edit.addItem(.separator())
        edit.addItem(item("Cut", #selector(NSText.cut(_:)), key: "x", target: nil))
        edit.addItem(item("Copy", #selector(NSText.copy(_:)), key: "c", target: nil))
        edit.addItem(item("Paste", #selector(NSText.paste(_:)), key: "v", target: nil))
        edit.addItem(item("Paste with Options…", #selector(BrowserViewController.pasteWithOptions(_:)), target: target))
        edit.addItem(item("Select All", #selector(NSText.selectAll(_:)), key: "a", target: nil))
        edit.addItem(item("Select by Name…", #selector(BrowserViewController.selectByName(_:)), target: target))
        add(edit, to: main)
        add(menu(.view, target: target), to: main)
        add(menu(.go, target: target), to: main)
        let window = NativeWindowMenu.make()
        window.insertItem(item("Show Next Tab", #selector(BrowserViewController.nextBrowserTab(_:)),
            key: "\t", modifiers: .control, target: target), at: 2)
        window.insertItem(item("Show Previous Tab", #selector(BrowserViewController.previousBrowserTab(_:)),
            key: "\t", modifiers: [.control, .shift], target: target), at: 3)
        add(window, to: main)
        NativeWindowMenu.bind(window)
        let help = menu(.help, target: target)
        add(help, to: main)
        NSApplication.shared.helpMenu = help
        BrowserShortcutMenus.bind(main, to: target)
        return main
    }

    private static func add(_ menu: NSMenu, to parent: NSMenu) {
        let entry = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
        entry.submenu = menu
        parent.addItem(entry)
    }
}

/// Finder-style inline color tag dot bar embedded inside right-click context menus.
@MainActor
final class FinderTagMenuItemView: NSView {
    private let onSelectTag: (String) -> Void
    private let onOpenTagsPanel: () -> Void
    private let microAnimations: Bool
    private var activeTags: Set<String>
    private var hoveredIndex: Int?
    private let captionLabel = NSTextField(labelWithString: "Tags")
    private var tracking: NSTrackingArea?
    private let dotDiameter: CGFloat = 14
    private let dotSpacing: CGFloat = 8
    private let leadingInset: CGFloat = 14

    init(
        initialActiveTags: Set<String> = [],
        microAnimations: Bool = true,
        onSelectTag: @escaping (String) -> Void,
        onOpenTagsPanel: @escaping () -> Void
    ) {
        self.activeTags = Set(initialActiveTags.map { $0.lowercased() })
        self.microAnimations = microAnimations
        self.onSelectTag = onSelectTag
        self.onOpenTagsPanel = onOpenTagsPanel
        super.init(frame: NSRect(x: 0, y: 0, width: 224, height: 42))
        captionLabel.font = .systemFont(ofSize: 11, weight: .medium)
        captionLabel.textColor = .secondaryLabelColor
        captionLabel.frame = NSRect(x: leadingInset, y: 4, width: 150, height: 14)
        addSubview(captionLabel)

        let moreButton = NSButton(title: "Tags…", target: self, action: #selector(openTagsPanel(_:)))
        moreButton.isBordered = false
        moreButton.font = .systemFont(ofSize: 11, weight: .medium)
        moreButton.contentTintColor = .secondaryLabelColor
        moreButton.frame = NSRect(x: bounds.width - 54, y: 2, width: 42, height: 18)
        moreButton.setAccessibilityLabel("Manage custom tags")
        addSubview(moreButton)
    }

    required init?(coder: NSCoder) { nil }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func setActiveTags(_ tags: Set<String>) {
        activeTags = Set(tags.map { $0.lowercased() })
        updateCaption()
        needsDisplay = true
    }

    private func dotRect(at index: Int) -> NSRect {
        let x = leadingInset + CGFloat(index) * (dotDiameter + dotSpacing)
        return NSRect(x: x, y: 22, width: dotDiameter, height: dotDiameter)
    }

    private func hitDotIndex(at point: NSPoint) -> Int? {
        for index in FinderTagPalette.standardNames.indices {
            if dotRect(at: index).insetBy(dx: -3, dy: -3).contains(point) { return index }
        }
        return nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let next = hitDotIndex(at: point)
        if next != hoveredIndex {
            hoveredIndex = next
            updateCaption()
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredIndex != nil {
            hoveredIndex = nil
            updateCaption()
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let index = hitDotIndex(at: point) {
            onSelectTag(FinderTagPalette.standardNames[index])
            return
        }
        super.mouseDown(with: event)
    }

    @objc private func openTagsPanel(_ sender: Any?) {
        onOpenTagsPanel()
    }

    private func updateCaption() {
        guard let index = hoveredIndex else {
            captionLabel.stringValue = "Tags"
            return
        }
        let name = FinderTagPalette.standardNames[index]
        let isApplied = activeTags.contains(name.lowercased())
        captionLabel.stringValue = isApplied ? "Remove “\(name)”" : "Add “\(name)”"
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        for (index, name) in FinderTagPalette.standardNames.enumerated() {
            let baseRect = dotRect(at: index)
            let isApplied = activeTags.contains(name.lowercased())
            let isHovered = hoveredIndex == index
            let rect = (isHovered && microAnimations) ? baseRect.insetBy(dx: -1.1, dy: -1.1) : baseRect
            if isHovered || isApplied {
                let ringRect = rect.insetBy(dx: -2.2, dy: -2.2)
                (isHovered ? NSColor.labelColor.withAlphaComponent(0.55) : NSColor.secondaryLabelColor.withAlphaComponent(0.7)).setStroke()
                let ring = NSBezierPath(ovalIn: ringRect)
                ring.lineWidth = isHovered ? 1.5 : 1.1
                ring.stroke()
            }
            (FinderTagPalette.color(for: name) ?? .systemGray).setFill()
            NSBezierPath(ovalIn: rect).fill()
            if isApplied {
                NSColor.white.withAlphaComponent(0.92).setStroke()
                let check = NSBezierPath()
                check.lineWidth = 1.4
                check.lineCapStyle = .round
                check.move(to: NSPoint(x: rect.minX + 4, y: rect.midY))
                check.line(to: NSPoint(x: rect.midX - 0.5, y: rect.minY + 4.2))
                check.line(to: NSPoint(x: rect.maxX - 3.6, y: rect.maxY - 4.2))
                check.stroke()
            }
        }
    }
}
