#if DEBUG
import AppKit
@_spi(ApplicationOwnership) import NetworkStorage
@_spi(ApplicationOwnership) import CloudStorage
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) import LocalStorage
import Search

@MainActor enum NetworkConnectionWizardVerification {
    static func run(in browser: BrowserViewController, root: URL) async throws {
        guard browser.isControlledVerification, let window = browser.view.window else {
            throw UIVerification.Failure(message: "Network setup requires the generated browser")
        }
        browser.readVolumesForVerification = { [] }
        browser.navigate(to: .computer)
        let section = browser.volumeBrowser.connectedServers
        let controls = UIVerification.viewTree(from: section).compactMap { $0 as? NSButton }
        guard let disclosure = controls.first(where: { $0.title == "Network Storage" }),
              let add = controls.first(where: { $0.accessibilityIdentifier() == "network-storage-add" }),
              let hide = section.menu?.item(withTitle: "Hide Empty Network Storage Section"), let hideAction = hide.action else {
            throw UIVerification.Failure(message: "This Mac did not offer the empty Network Storage accordion")
        }
        try UIVerification.require(!section.isHidden && section.itemCount == 0 && add.isEnabled, "No Add control for empty Network Storage")
        disclosure.performClick(nil)
        try UIVerification.require(!browser.settings.expandsNetworkStorage && !add.isHidden, "Collapsing the section hid Add")
        disclosure.performClick(nil)
        try UIVerification.require(NSApp.sendAction(hideAction, to: hide.target, from: hide), "Empty section did not handle Hide")
        await Task.yield()
        try UIVerification.require(!browser.settings.showsEmptyNetworkStorage && section.isHidden, "Hide did not retire the empty section")
        let view = BrowserMenus.menu(.view, target: browser)
        guard let restore = view.item(withTitle: "Show Empty Network Storage Section"), let action = restore.action else {
            throw UIVerification.Failure(message: "View menu did not offer to restore Network Storage")
        }
        try UIVerification.require(browser.validateMenuItem(restore) && NSApp.sendAction(action, to: browser, from: restore),
            "View menu could not restore Network Storage")
        await Task.yield()
        try UIVerification.require(!section.isHidden, "The restored network section is still hidden")

        let routes = NetworkConnectionWizard.available(in: browser)
        try UIVerification.require(routes.contains(.smb) == SMBConnectionFeature.ordinaryEnabled
            && routes.contains(.sftp) == SFTPConnectionFeature.ordinaryEnabled
            && routes.contains(.bucket(.amazon)) == ApplicationS3Bucket.available, "Network catalog did not follow edition gates")
        let discovery = NetworkConnectionWizard.nearbyTransports(in: routes)
        try UIVerification.require(routes.contains(.nearby) == !discovery.isEmpty
            && NetworkConnectionWizard.nearbyTransports(in: [.sftp]) == [.sftp]
            && NetworkConnectionWizard.nearbyTransports(in: [.cloud(.webDAV(.standard))]).isEmpty,
            "Nearby setup was offered without an available matching form")
        let appFolder = NetworkConnectionWizard.Route.cloud(.dropbox(.appFolder))
        let personal = NetworkConnectionWizard.Route.cloud(.dropbox(.personalDropbox))
        try UIVerification.require(ApplicationDropbox.verifiesConfiguredModes() && appFolder.title == "Dropbox App Folder"
            && personal.title == "Personal Dropbox" && appFolder.icon?.isTemplate == false && personal.icon?.isTemplate == false
            && routes.contains(appFolder) == ApplicationDropbox.availableModes.contains(.appFolder)
            && routes.contains(personal) == ApplicationDropbox.availableModes.contains(.personalDropbox),
            "The catalog did not distinguish configured Dropbox scopes and their approved mark")
        let koofr = NetworkConnectionWizard.Route.cloud(.webDAV(.koofr))
        let koofrIcon = koofr.icon
        try UIVerification.require(koofrIcon?.isTemplate == false && koofrIcon?.size.width == koofrIcon?.size.height,
            "Koofr did not use its unchanged mark on a white tile")
        let objectStorage = ExplorerCore.S3ObjectStorageService.allCases.map { BrowserProviderMark.objectStorage($0) }
        try UIVerification.require(Set(objectStorage.map(\.symbolName)).count == objectStorage.count
            && objectStorage.allSatisfy { NSImage(systemSymbolName: $0.symbolName, accessibilityDescription: nil) != nil
                && $0.image(maximumSize: 18)?.isTemplate == false },
            "Object storage presets did not have distinct usable marks")
        for (provider, text) in [(WebDAVProvider.ownCloudServer, "Works with ownCloud"),
                                 (.ownCloudInfiniteScale, "Works with ownCloud"), (.synology, "Compatible with Synology NAS")] {
            guard let header = BrowserProviderMark.compatibilityHeader(for: provider) else {
                throw UIVerification.Failure(message: "Missing an official provider compatibility mark")
            }
            let contents = UIVerification.viewTree(from: header)
            try UIVerification.require(contents.contains { ($0 as? NSImageView)?.image?.isTemplate == false }
                && contents.contains { ($0 as? NSTextField)?.stringValue == text },
                "A provider compatibility header omitted the complete artwork or label")
        }
        try await NetworkConnectionWizard(routes: routes).verifyCatalog(routes: routes,
            capture: root.appendingPathComponent("network-catalog.png"), lightCapture: root.appendingPathComponent("network-catalog-light.png"))
        do {
            let previousSize = browser.settings.interfaceSize
            let previousBinding = InterfacePresentation.shared.settings
            defer {
                browser.settings.interfaceSize = previousSize
                if let previousBinding { InterfacePresentation.shared.bind(previousBinding) }
            }
            InterfacePresentation.shared.bind(browser.settings)
            browser.settings.interfaceSize = .init(150)
            guard let route = routes.max(by: { $0.detail.count < $1.detail.count }) else {
                throw UIVerification.Failure(message: "Missing providers at larger interface size")
            }
            try await NetworkConnectionWizard(routes: routes, selected: route).verifyEnlargedCatalog(selected: route,
                capture: root.appendingPathComponent("network-catalog-light-150.png"))
        }
        let iCloudRoute = NetworkConnectionWizard.Route.cloud(.syncedDrive(.iCloud))
        let option = NetworkConnectionWizard(routes: routes, selected: iCloudRoute, filter: "iCloud", section: "Synced Folders")
        try UIVerification.require(option.hasRestoredCatalog(for: "iCloud", section: "Synced Folders"),
            "Returning to a filtered catalog lost its category or selected provider")
        try UIVerification.require(MacSyncedCloudDrive.allCases.allSatisfy { routes.contains(.cloud(.syncedDrive($0))) },
            "The catalog omitted a named Mac sync-drive choice")
        if NetworkConnectionWizard.ServerAddress.isOffered(in: routes) {
            try await verifyAddressBack(in: browser, window: window)
        }

        let serverRoutes: [NetworkConnectionWizard.Route] = [.smb, .sftp]
        let use = NetworkConnectionWizard.ServerAddress.init
        guard let smb = use("smb://nas.example.test:1445/Design%20Share/Projects", serverRoutes),
              let hostOnly = use("smb://[fe80::1%257]:1445/", serverRoutes), hostOnly.route == .smb,
              let sftp = use("sftp://[fe80::1%257]:2222/Design%20Docs", serverRoutes), smb.route == .smb, sftp.route == .sftp else {
            throw UIVerification.Failure(message: "The address shortcut could not choose SMB or SFTP")
        }
        try UIVerification.require(use("smb://account:password@nas.example.test/Share", serverRoutes) == nil
            && use("sftp://nas.example.test/Folder#label", serverRoutes) == nil
            && use("smb://nas.example.test", serverRoutes)?.route == .smb
            && use("smb://nas.example.test//", serverRoutes) == nil
            && use("smb://nas.example.test:0", serverRoutes) == nil
            && use("smb://nas.example.test", [.sftp]) == nil
            && use("sftp://nas.example.test/Folder", [.smb]) == nil,
            "The address shortcut accepted credentials, a fragment, an incomplete or unavailable route")
        let serverSetup = NetworkConnectionSetup(route: .smb, browser: browser, parent: window, serverAddress: smb)
        let server = SMBConnectWindowController(settings: browser.settings, setup: serverSetup) { _, _ in
            throw UIVerification.Failure(message: "Generated setup unexpectedly attempted a connection")
        }
        serverSetup.serverAddress?.apply(to: server.model)
        try UIVerification.require(server.model.serverField == "nas.example.test" && server.model.portField == "1445"
            && server.model.shareField == "Design Share" && server.model.startingFolderField == "/Projects"
            && server.model.account.isEmpty && server.model.password.isEmpty && !server.model.busy,
            "SMB address did not fill only the checked fields")
        if let form = server.window {
            defer { form.close() }
            let navigation = form.titlebarAccessoryViewControllers.flatMap { UIVerification.viewTree(from: $0.view) }
            try UIVerification.require(form.title == "Add SMB Connection"
                && navigation.contains { $0.accessibilityIdentifier() == "network-connection-back" }, "Server setup lost its catalog Back control")
            try await UIVerification.snapshot(form, to: root.appendingPathComponent("network-smb-basic.png"))
        } else { throw UIVerification.Failure(message: "Missing server setup window") }

        hostOnly.apply(to: server.model)
        try UIVerification.require(server.model.serverField == "[fe80::1%257]" && server.model.portField == "1445"
            && server.model.shareField.isEmpty && server.model.startingFolderField.isEmpty && server.model.address.isEmpty
            && server.model.account.isEmpty && server.model.password.isEmpty && !server.model.busy,
            "The server-only link should fill the host and port while leaving the share unconnected")
        server.model.connectionProtocol = .sftp
        sftp.apply(to: server.model)
        try UIVerification.require(server.model.serverField == "[fe80::1%257]" && server.model.portField == "2222"
            && server.model.startingFolderField == "/Design Docs" && server.model.shareField.isEmpty
            && server.model.account.isEmpty && server.model.password.isEmpty && !server.model.busy,
            "SFTP address did not fill only the checked fields")

        guard let nearbySFTP = NearbyNetworkServices.Endpoint(host: "QA-Server.local.", port: 32022, transport: .sftp),
              let nearbySMB = NearbyNetworkServices.Endpoint(host: "QA-NAS.local", port: 3445, transport: .smb) else {
            throw UIVerification.Failure(message: "The generated Bonjour targets were refused")
        }
        let sftpAdvertisement = NetworkConnectionWizard.ServerAddress.nearby(nearbySFTP)
        let smbAdvertisement = NetworkConnectionWizard.ServerAddress.nearby(nearbySMB)
        smbAdvertisement.apply(to: server.model)
        try UIVerification.require(server.model.serverField == "[fe80::1%257]", "An SMB advertisement changed SFTP settings")
        sftpAdvertisement.apply(to: server.model)
        try UIVerification.require(sftpAdvertisement.route == .sftp && server.model.serverField == "qa-server.local"
            && server.model.portField == "32022" && server.model.shareField.isEmpty
            && server.model.startingFolderField.isEmpty && server.model.account.isEmpty && server.model.password.isEmpty
            && !server.model.rememberServer && !server.model.busy,
            "A nearby SSH transfer address filled fields beyond the host and port")
        server.model.connectionProtocol = .smb
        smbAdvertisement.apply(to: server.model)
        try UIVerification.require(smbAdvertisement.route == .smb && server.model.serverField == "qa-nas.local"
            && server.model.portField == "3445" && server.model.shareField.isEmpty && server.model.address.isEmpty
            && server.model.account.isEmpty && server.model.password.isEmpty && !server.model.rememberServer && !server.model.busy,
            "A nearby SMB address filled fields beyond the host and port")

        if ApplicationS3Bucket.available {
            let bucket = NetworkConnectionSetup(route: .bucket(.amazon), browser: browser, parent: window)
            try await ApplicationS3Bucket.shared.verifySetupPages(bucket, in: browser,
                capture: root.appendingPathComponent("network-s3-basic.png"))
        }
        if routes.contains(.cloud(.webDAV(.nextcloud))) {
            let webDAV = NetworkConnectionSetup(route: .cloud(.webDAV(.nextcloud)), browser: browser, parent: window)
            try await ApplicationWebDAV.shared.verifySetupPages(webDAV, settings: browser.settings,
                capture: root.appendingPathComponent("network-nextcloud-extra.png"))
            try await ApplicationWebDAV.shared.verifyInstallationCheck(webDAV, in: browser,
                capture: root.appendingPathComponent("network-nextcloud-server-check.png"))
        }
        for provider in [WebDAVProvider.ownCloudServer, .openCloud, .ownCloudInfiniteScale] {
            let route = NetworkConnectionWizard.Route.cloud(.webDAV(provider))
            guard routes.contains(route) else { continue }
            let setup = NetworkConnectionSetup(route: route, browser: browser, parent: window)
            try await ApplicationWebDAV.shared.verifyInstallationCheck(setup, provider: provider, in: browser,
                capture: root.appendingPathComponent("network-\(provider.rawValue)-server-check.png"))
        }
        if routes.contains(.cloud(.webDAV(.synology))) {
            let route = NetworkConnectionWizard.Route.cloud(.webDAV(.synology))
            try UIVerification.require(route.section == "Network Servers" && route.searchTerms.contains("DSM")
                && route.detail.hasPrefix("Read-only"), "Synology was not described as a read-only network server")
            let setup = NetworkConnectionSetup(route: route, browser: browser, parent: window)
            try await ApplicationWebDAV.shared.verifyConnectionTest(setup, provider: .synology, in: browser,
                capture: root.appendingPathComponent("network-synology-basic.png"))
        }
        if routes.contains(.cloud(.webDAV(.standard))) {
            let route = NetworkConnectionWizard.Route.cloud(.webDAV(.standard))
            guard let collection = use("https://storage.example.test/fixture/", [route]), collection.route == route else {
                throw UIVerification.Failure(message: "The address shortcut could not choose the checked WebDAV collection")
            }
            try UIVerification.require(use("http://storage.example.test/fixture/", [route]) == nil
                && use("https://name:key@storage.example.test/fixture/", [route]) == nil
                && use("https://storage.example.test/fixture/?key=abc", [route]) == nil
                && use("https://storage.example.test/fixture/#address", [route]) == nil
                && use("https://storage.example.test/fixture/", [.smb]) == nil, "WebDAV paste accepted an unchecked address")
            let webDAV = NetworkConnectionSetup(route: route, browser: browser, parent: window, serverAddress: collection)
            try await ApplicationWebDAV.shared.verifyConnectionTest(webDAV, in: browser,
                capture: root.appendingPathComponent("network-webdav-test-connection.png"))
        }
        if routes.contains(.cloud(.seafile)) {
            let seafile = NetworkConnectionSetup(route: .cloud(.seafile), browser: browser, parent: window)
            try await ApplicationSeafile.shared.verifySetupPages(seafile, settings: browser.settings,
                capture: root.appendingPathComponent("network-seafile-extra.png"))
            try await ApplicationSeafile.shared.verifyServerCheck(seafile, in: browser,
                capture: root.appendingPathComponent("network-seafile-server-check.png"))
        }

        let fixture = root.appendingPathComponent("source", isDirectory: true)
        let folder = NetworkConnectionSetup(route: iCloudRoute, browser: browser, parent: window,
            catalogFilter: "iCloud", catalogSection: "Synced Folders")
        let access = FolderAccessController(stateDirectory: root.appendingPathComponent("network-folder-bookmarks"))
        let (picker, remember) = access.folderPicker(initialDirectory: fixture, remember: false, purpose: .cloudBrowsing,
                                                      networkSetup: folder, syncedDrive: .iCloud)
        guard let accessory = picker.accessoryView else { throw UIVerification.Failure(message: "Missing folder setup options") }
        let options = UIVerification.viewTree(from: accessory)
        guard let name = options.compactMap({ $0 as? NSTextField }).first(where: {
            $0.accessibilityIdentifier() == "network-connection-nickname"
        }) else { throw UIVerification.Failure(message: "Missing synced-folder nickname") }
        try UIVerification.require(picker.title == "Open iCloud Drive" && picker.prompt == "Open Drive"
            && picker.canChooseDirectories && !picker.canChooseFiles
            && !picker.canDownloadUbiquitousContents && !picker.canResolveUbiquitousConflicts && !picker.resolvesAliases
            && remember?.state == .off && remember?.isEnabled == true && picker.isAccessoryViewDisclosed
            && options.contains { $0.accessibilityIdentifier() == "network-connection-folder-back" },
            "Synced-folder setup changed native folder admission or its opt-in settings")
        name.stringValue = "  Team Files  "
        try UIVerification.require(folder.enteredNickname == "Team Files", "The folder setup lost the entered nickname")
        browser.navigate(to: .directory(fixture), fromCloudChooser: true, cloudFolderNickname: folder.enteredNickname)
        try UIVerification.require(browser.tabs[browser.activeIndex].displayName == "Team Files" && browser.chosenICloudTextFolder == nil,
            "The tab nickname did not bind to the chosen folder visit")
        browser.navigate(to: .directory(fixture))
        try UIVerification.require(browser.tabs[browser.activeIndex].displayName == fixture.lastPathComponent
            && browser.cloudAvailabilityFolder == nil && access.locations.isEmpty,
            "An ordinary visit inherited a prior wizard nickname or access")
        try await verifyMacSyncedDrives(in: browser, fixture: fixture)
    }

    private static func verifyMacSyncedDrives(in browser: BrowserViewController, fixture: URL) async throws {
        let home = fixture.appendingPathComponent("Synced Drive Home", isDirectory: true)
        let cloud = MacSyncedCloudDrive.iCloud.pickerDirectory(in: home)
        let providerDirectory = MacSyncedCloudDrive.oneDrive.pickerDirectory(in: home)
        let google = providerDirectory.appendingPathComponent("GoogleDrive-Generated", isDirectory: true)
        let mirrored = home.appendingPathComponent("Mirrored My Drive", isDirectory: true)
        let microsoft = providerDirectory.appendingPathComponent("OneDrive-Generated", isDirectory: true)
        let dropbox = providerDirectory.appendingPathComponent("Dropbox – Generated", isDirectory: true)
        let box = providerDirectory.appendingPathComponent("Box-Box", isDirectory: true)
        let boxChild = box.appendingPathComponent("Workspace", isDirectory: true)
        let child = cloud.appendingPathComponent("Documents", isDirectory: true)
        let nested = child.appendingPathComponent("Projects", isDirectory: true)
        let note = cloud.appendingPathComponent("Drive Draft.txt")
        let pdf = cloud.appendingPathComponent("Drive Report.pdf")
        let boxNote = box.appendingPathComponent("Box Draft.txt")
        let mirrorNote = mirrored.appendingPathComponent("Mirror Draft.txt")
        let text = "Generated iCloud Drive draft.\n"
        let boxText = "Generated Box Drive draft.\n"
        let displaced = providerDirectory.appendingPathComponent("Displaced", isDirectory: true)
        try await Task.detached {
            for url in [nested, google, mirrored, microsoft, dropbox, boxChild] {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            }
            try Data(text.utf8).write(to: note, options: .withoutOverwriting)
            try Data(boxText.utf8).write(to: boxNote, options: .withoutOverwriting)
            try Data(text.utf8).write(to: mirrorNote, options: .withoutOverwriting)
            var page = CGRect(x: 0, y: 0, width: 240, height: 320)
            guard let consumer = CGDataConsumer(url: pdf as CFURL),
                  let writer = CGContext(consumer: consumer, mediaBox: &page, nil) else {
                throw UIVerification.Failure(message: "Could not create the generated PDF")
            }
            for size in [40.0, 120.0] {
                writer.beginPDFPage(nil)
                writer.fill(CGRect(x: 10, y: 10, width: size, height: size))
                writer.endPDFPage()
            }
            writer.closePDF()
        }.value
        var unavailable = 0
        let origin = browser.location
        try UIVerification.require(browser.openSystemICloudDrive(in: home.appendingPathComponent("Unavailable")) {
            unavailable += 1
        }, "The missing system iCloud location could not start its availability check")
        try await UIVerification.waitUntil("Offer the folder picker after the system location fails") {
            unavailable == 1 && browser.location == origin
        }
        try UIVerification.require(browser.openSystemICloudDrive(in: home) {
            unavailable += 1
        }, "Open iCloud Drive at the usual macOS location")
        try await UIVerification.waitUntil("Open the checked iCloud Drive without a folder chooser") {
            browser.location == .directory(cloud) && browser.rowsByURL[child] != nil
                && browser.currentSyncedDrive?.connection.usesSystemICloudLocation == true
        }
        try UIVerification.require(unavailable == 1 && browser.chosenICloudTextFolder == nil
            && !browser.folderAccess.hasSelectedAccess(to: cloud)
            && browser.currentSyncedDrive?.connection.workspaceReference == nil
            && browser.cloudStorageLocationRows.contains { $0.location == .directory(cloud) && $0.title == "iCloud Drive" },
            "The system shortcut created folder permission, a saved reference, or iCloud write authority")
        browser.navigate(to: .computer)
        let candidates: [(MacSyncedCloudDrive, URL)] = [
            (.iCloud, cloud), (.googleDrive, google), (.googleDriveMirror, mirrored), (.oneDrive, microsoft),
            (.dropboxDrive, dropbox), (.boxDrive, box)
        ]
        for (drive, url) in candidates {
            guard let choice = await browser.folderAccess.acceptChosenFolder(url) else {
                throw UIVerification.Failure(message: "The generated drive selection could not be retained")
            }
            let observation = try await browser.fileSystem.observeChosenCloudFolder(url, retaining: choice.lease)
            try UIVerification.require(browser.registerSyncedCloudDrive(drive, in: home,
                choice: choice, folder: observation, writableICloudFolder: nil), "A generated checked drive root was refused")
        }
        try UIVerification.require(!MacSyncedCloudDrive.iCloud.acceptsRoot(child, in: home)
            && !MacSyncedCloudDrive.googleDrive.acceptsRoot(microsoft, in: home)
            && !MacSyncedCloudDrive.googleDriveMirror.acceptsRoot(home, in: home)
            && !MacSyncedCloudDrive.googleDriveMirror.acceptsRoot(google, in: home)
            && !MacSyncedCloudDrive.googleDriveMirror.acceptsRoot(home.appendingPathComponent(".ssh", isDirectory: true), in: home)
            && !MacSyncedCloudDrive.boxDrive.acceptsRoot(dropbox, in: home)
            && !MacSyncedCloudDrive.boxDrive.acceptsRoot(boxChild, in: home)
            && !MacSyncedCloudDrive.dropboxDrive.acceptsRoot(box, in: home)
            && !MacSyncedCloudDrive.dropboxDrive.acceptsRoot(providerDirectory.appendingPathComponent("Dropbox Notes"), in: home)
            && !MacSyncedCloudDrive.oneDrive.acceptsRoot(providerDirectory.appendingPathComponent("OneDrive-to-local/../OneDrive-IsNotARoot/child"), in: home),
            "A nested or different provider folder passed the drive-root choice")
        try UIVerification.require(candidates.allSatisfy { drive, url in
            browser.cloudStorageLocationRows.contains { $0.location == .directory(url) && $0.title == drive.name }
        }, "Checked sync drives did not appear as named Locations")
        browser.navigate(to: .computer)
        try UIVerification.require(browser.focusCloudStorageLocation(.directory(box)), "Box Drive could not open in the browser")
        try await UIVerification.waitUntil("Open the named Box Drive root and list its child") {
            browser.location == .directory(box) && browser.rowsByURL[boxChild] != nil
                && browser.rowsByURL[boxNote] != nil && browser.currentSyncedDrive?.connection.drive == .boxDrive
        }
        guard let boxWorkspace = browser.workspace, let boxRow = browser.rowsByURL[boxNote] else {
            throw UIVerification.Failure(message: "The named Box drive omitted its generated text")
        }
        browser.table.selectRowIndexes(.init(integer: boxRow), byExtendingSelection: false)
        boxWorkspace.setPreviewEnabled(true)
        try await UIVerification.waitUntil("Render available text inside the checked Box folder") {
            boxWorkspace.preview.state == .previewing
        }
        let boxPreview = UIVerification.viewTree(from: boxWorkspace.preview.view).compactMap { $0 as? TextPreviewView }.first?.textView
        try UIVerification.require(boxPreview?.string == boxText && boxPreview?.isEditable == false
            && boxWorkspace.preview.renderedURL == nil, "The named Box drive did not use bounded read-only text Preview")
        boxWorkspace.setPreviewEnabled(false)
        browser.navigate(to: .computer)
        try UIVerification.require(browser.focusCloudStorageLocation(.directory(mirrored)), "The Google Drive mirror was not offered as a drive")
        try await UIVerification.waitUntil("Open the selected mirror outside the File Provider folder") {
            browser.location == .directory(mirrored) && browser.rowsByURL[mirrorNote] != nil
                && browser.currentSyncedDrive?.connection.drive == .googleDriveMirror
        }
        try UIVerification.require(browser.ordinaryOperationRequiresFinder([mirrorNote]) && browser.chosenICloudTextFolder == nil
            && browser.breadcrumbLocations == [.directory(mirrored)], "The mirrored root lost its checked browser context")
        browser.goUp(nil)
        try UIVerification.require(browser.location == .directory(mirrored), "Up escaped the chosen mirror")
        browser.navigate(to: .computer)
        var revealed: [URL]?
        browser.finderRevealForVerification = { revealed = $0 }
        defer { browser.finderRevealForVerification = nil }
        func revealOneDrive() throws {
            guard let item = browser.syncedCloudLocationMenu(microsoft)?.item(withTitle: "Show Drive in Finder"),
                  item.isEnabled, let selector = item.action, NSApp.sendAction(selector, to: item.target, from: item) else {
                throw UIVerification.Failure(message: "The named drive’s Finder menu action did not dispatch")
            }
        }
        let computerTab = browser.activeID, computerVisit = browser.sessionID
        try revealOneDrive()
        try await UIVerification.waitUntil("Reveal only the checked drive") { browser.cloudFolderNavigation == nil }
        try UIVerification.require(revealed == [microsoft] && browser.location == .computer
            && browser.activeID == computerTab && browser.sessionID == computerVisit, "Finder reveal changed the current visit")
        try UIVerification.require(browser.focusCloudStorageLocation(.directory(cloud)), "The iCloud Drive Location could not open")
        try await UIVerification.waitUntil("Open generated iCloud Drive") {
            browser.location == .directory(cloud) && browser.rowsByURL[child] != nil
                && browser.cloudAvailabilityFolder?.observation?.rootURL == cloud
        }
        try UIVerification.require(browser.isAtSyncedDriveRoot
            && browser.breadcrumbLocations == [.directory(cloud)]
            && browser.pathControl.toolTip == MacSyncedCloudDrive.iCloud.name
            && browser.statusContext.stringValue.contains(MacSyncedCloudDrive.iCloud.name + " · Synced folder"),
            "The checked connection did not anchor the visible path at its own root")
        guard let previewWorkspace = browser.workspace, let noteRow = browser.rowsByURL[note] else {
            throw UIVerification.Failure(message: "The named drive omitted the generated Preview file")
        }
        browser.table.selectRowIndexes(.init(integer: noteRow), byExtendingSelection: false)
        previewWorkspace.setPreviewEnabled(true)
        try await UIVerification.waitUntil("Render resident text in the named drive") { previewWorkspace.preview.state == .previewing }
        let preview = UIVerification.viewTree(from: previewWorkspace.preview.view).compactMap { $0 as? TextPreviewView }.first?.textView
        try UIVerification.require(preview?.string == text && preview?.isEditable == false
            && previewWorkspace.preview.renderedURL == nil, "Named-drive Preview lost its checked read-only text")
        guard let pdfRow = browser.rowsByURL[pdf] else {
            throw UIVerification.Failure(message: "The named drive omitted the generated PDF")
        }
        browser.table.selectRowIndexes(.init(integer: pdfRow), byExtendingSelection: false)
        try await UIVerification.waitUntil("Render the checked iCloud Drive PDF") {
            previewWorkspace.preview.contextNameForVerification == pdf.lastPathComponent
                && previewWorkspace.preview.state == .previewing
        }
        guard let pages = previewWorkspace.preview.followupButtonForVerification,
              pages.accessibilityIdentifier() == "preview-view-pdf-pages", let action = pages.action else {
            throw UIVerification.Failure(message: "The iCloud Drive PDF omitted its checked page action")
        }
        try UIVerification.require(previewWorkspace.preview.renderedURL == nil
            && NSApp.sendAction(action, to: pages.target, from: pages), "Open the retained PDF pages")
        try await UIVerification.waitUntil("Show the read-only iCloud Drive PDF snapshot") {
            previewWorkspace.preview.rasterSnapshotWindowForVerification != nil
        }
        previewWorkspace.setPreviewEnabled(false)
        try UIVerification.require(previewWorkspace.preview.rasterSnapshotWindowForVerification == nil,
            "Closing Preview retained the PDF snapshot window")
        browser.goUp(nil)
        try UIVerification.require(browser.location == .directory(cloud), "Up walked out of a named drive")
        guard let index = browser.rowsByURL[child], browser.displayedEntries.indices.contains(index) else {
            throw UIVerification.Failure(message: "The checked drive did not display its child")
        }
        browser.table.selectRowIndexes(.init(integer: index), byExtendingSelection: false)
        try UIVerification.require(browser.openChosenCloudNeighbor(child, fromSelectedRow: browser.displayedEntries[index]),
                                   "Opening the selected child lost the named drive context")
        try await UIVerification.waitUntil("Open folder inside generated iCloud Drive") {
            browser.location == .directory(child) && browser.rowsByURL[nested] != nil
        }
        guard let nestedIndex = browser.rowsByURL[nested] else {
            throw UIVerification.Failure(message: "The checked nested folder could not be listed")
        }
        browser.table.selectRowIndexes(.init(integer: nestedIndex), byExtendingSelection: false)
        try UIVerification.require(browser.openChosenCloudNeighbor(nested, fromSelectedRow: browser.displayedEntries[nestedIndex]),
                                   "Opening the nested folder lost the named drive")
        try await UIVerification.waitUntil("Display a path anchored in the chosen drive") {
            browser.location == .directory(nested) && browser.breadcrumbLocations == [.directory(cloud), .directory(child), .directory(nested)]
        }
        browser.pathControl.onNavigate?(.directory(cloud))
        try await UIVerification.waitUntil("Select an ancestor breadcrumb without leaving the drive") {
            browser.location == .directory(cloud) && browser.cloudAvailabilityFolder?.observation?.rootURL == cloud
        }
        browser.goBack(nil)
        try await UIVerification.waitUntil("Return to the nested location inside the same drive") {
            browser.location == .directory(nested) && browser.cloudAvailabilityFolder?.observation?.rootURL == cloud
        }
        browser.goUp(nil)
        try await UIVerification.waitUntil("Go up within the checked drive") { browser.location == .directory(child) }
        browser.goUp(nil)
        try await UIVerification.waitUntil("Return to the checked drive root") { browser.location == .directory(cloud) }
        let originalTab = browser.activeID
        guard let newTab = browser.syncedCloudLocationMenu(microsoft)?.item(withTitle: "Open Drive in New Tab"),
              let openAction = newTab.action, NSApp.sendAction(openAction, to: newTab.target, from: newTab) else {
            throw UIVerification.Failure(message: "A checked drive could not be opened in a new native tab")
        }
        try await UIVerification.waitUntil("Open checked OneDrive in its own tab") {
            browser.activeID != originalTab && browser.location == .directory(microsoft)
                && browser.cloudAvailabilityFolder?.observation?.rootURL == microsoft && !browser.isLoading
        }
        let firstOneDriveTab = browser.activeID
        let tabsBeforeMove = Set(browser.tabs.map(\.id))
        guard let workspace = browser.workspace,
              workspace.moveTab(firstOneDriveTab, from: browser, beside: browser, edge: .bottom) else {
            throw UIVerification.Failure(message: "The checked OneDrive tab could not prepare a pane move")
        }
        try await UIVerification.waitUntil("Move the checked OneDrive tab into its own pane") {
            workspace.activeBrowser !== browser && workspace.activeBrowser.activeID == firstOneDriveTab
                && workspace.activeBrowser.currentSyncedDrive?.connection.drive == .oneDrive && !workspace.activeBrowser.isLoading
        }
        let otherPane = workspace.activeBrowser
        try UIVerification.require(workspace.moveTab(firstOneDriveTab, from: otherPane, into: browser, before: nil),
                                   "The checked OneDrive tab could not return to its original pane")
        try await UIVerification.waitUntil("Return the checked tab and close the empty pane") {
            workspace.activeBrowser === browser && browser.activeID == firstOneDriveTab
                && workspace.browsers[otherPane.paneID] == nil && browser.currentSyncedDrive?.connection.drive == .oneDrive
        }
        if let fallback = browser.tabs.first(where: { !tabsBeforeMove.contains($0.id) }) {
            try UIVerification.require(fallback.location == .computer && browser.savedSyncedCloudVisits[fallback.id] == nil,
                                       "The emptied source visit used an unchecked drive as its fallback")
            browser.closeTab(id: fallback.id)
        }
        browser.selectTab(originalTab)
        try await UIVerification.waitUntil("Restore checked iCloud tab") {
            browser.activeID == originalTab && browser.location == .directory(cloud)
                && browser.cloudAvailabilityFolder?.observation?.rootURL == cloud
        }
        browser.selectTab(firstOneDriveTab)
        try await UIVerification.waitUntil("Restore checked OneDrive tab") { browser.activeID == firstOneDriveTab }
        browser.closeTab(id: firstOneDriveTab)
        try await UIVerification.waitUntil("Close into the checked adjacent iCloud tab") {
            !browser.tabs.contains { $0.id == firstOneDriveTab } && browser.activeID == originalTab
                && browser.location == .directory(cloud) && browser.cloudAvailabilityFolder?.observation?.rootURL == cloud
        }
        browser.focusBrowserContent()
        browser.reopenClosedTab()
        try await UIVerification.waitUntil("Reopen the checked OneDrive from closed-tab history") {
            browser.activeID != originalTab && browser.activeID != firstOneDriveTab && browser.location == .directory(microsoft)
                && browser.currentSyncedDrive?.connection.drive == .oneDrive
                && browser.tabs[browser.activeIndex].displayName == MacSyncedCloudDrive.oneDrive.name
        }
        let reopenedOneDrive = browser.activeID
        browser.closeTab(id: reopenedOneDrive)
        try await UIVerification.waitUntil("Return to checked iCloud after closing a reopened tab") { browser.activeID == originalTab }
        browser.focusBrowserContent()
        browser.duplicateTab(id: originalTab)
        try await UIVerification.waitUntil("Duplicate the named iCloud Drive tab") {
            browser.activeID != originalTab && browser.location == .directory(cloud)
                && browser.currentSyncedDrive?.connection.drive == .iCloud
        }
        let duplicated = browser.activeID
        let oldDestination = browser.settings.newTabDestination
        browser.settings.newTabDestination = .currentFolder
        browser.newTab(nil)
        browser.settings.newTabDestination = oldDestination
        try await UIVerification.waitUntil("Open the current named drive in a new tab") {
            browser.activeID != duplicated && browser.location == .directory(cloud)
                && browser.currentSyncedDrive?.connection.drive == .iCloud
        }
        let followingCurrent = browser.activeID
        browser.closeTab(id: followingCurrent)
        try await UIVerification.waitUntil("Return to the duplicate checked visit") { browser.activeID == duplicated }
        browser.closeTab(id: duplicated)
        try await UIVerification.waitUntil("Return to the original checked visit") { browser.activeID == originalTab }
        try UIVerification.require(NSApp.sendAction(openAction, to: newTab.target, from: newTab),
                                   "The checked OneDrive could not reopen in another tab")
        try await UIVerification.waitUntil("Reopen checked OneDrive in its own tab") {
            browser.activeID != originalTab && browser.location == .directory(microsoft)
                && browser.cloudAvailabilityFolder?.observation?.rootURL == microsoft
        }
        let oneDriveTab = browser.activeID
        browser.selectTab(originalTab)
        try await UIVerification.waitUntil("Return to the checked iCloud tab") {
            browser.activeID == originalTab && browser.cloudAvailabilityFolder?.observation?.rootURL == cloud
        }
        browser.navigate(to: .computer)
        try await Task.detached {
            try FileManager.default.moveItem(at: microsoft, to: displaced)
            try FileManager.default.createDirectory(at: microsoft, withIntermediateDirectories: false)
        }.value
        revealed = nil
        try revealOneDrive()
        try await UIVerification.waitUntil("Refuse Finder reveal for the replaced drive") {
            browser.cloudFolderNavigation == nil && browser.status.stringValue.contains("drive changed")
        }
        try UIVerification.require(revealed == nil && browser.location == .computer,
                                   "Finder reveal used the replacement drive")
        browser.selectTab(oneDriveTab)
        try await UIVerification.waitUntil("Refuse the replaced drive when switching tabs") {
            browser.cloudFolderNavigation == nil && browser.status.stringValue.contains("drive changed")
        }
        try UIVerification.require(browser.activeID == originalTab && browser.location == .computer,
            "Switching to a checked tab adopted a replacement directory")
        let paneCount = workspace.browsers.count
        try UIVerification.require(workspace.moveTab(oneDriveTab, from: browser, beside: browser, edge: .bottom),
                                   "A stale drive tab did not enter the pane-move identity check")
        try await UIVerification.waitUntil("Reject a stale drive before transferring its tab") { browser.cloudFolderNavigation == nil }
        try UIVerification.require(workspace.browsers.count == paneCount && browser.tabs.contains { $0.id == oneDriveTab }
            && browser.status.stringValue.contains("drive changed"), "Moving a stale drive changed the workspace")
        try UIVerification.require(browser.focusCloudStorageLocation(.directory(microsoft)), "The stale drive row did not start its check")
        try await UIVerification.waitUntil("Refuse the replaced drive") {
            browser.cloudFolderNavigation == nil && browser.status.stringValue.contains("drive changed")
        }
        try UIVerification.require(browser.location == .computer && browser.cloudAvailabilityFolder == nil,
                                   "A replaced drive root was adopted")
        browser.closeTab(id: originalTab)
        try await UIVerification.waitUntil("Close safely beside an unavailable drive") {
            !browser.tabs.contains { $0.id == originalTab } && browser.activeID != oneDriveTab
                && browser.location == .computer && browser.cloudAvailabilityFolder == nil
        }
        browser.closeTab(id: oneDriveTab)
        let beforeReopen = browser.activeID, beforeClosed = browser.closedTabs.count
        browser.focusBrowserContent()
        browser.reopenClosedTab()
        try await UIVerification.waitUntil("Finish rejecting a replaced closed drive tab") { browser.cloudFolderNavigation == nil }
        try UIVerification.require(browser.activeID == beforeReopen && browser.location == .computer
            && browser.closedTabs.count == beforeClosed && browser.status.stringValue.contains("drive changed"),
            "Reopening closed history adopted a replacement drive or discarded the original visit")
        guard let remove = browser.syncedCloudLocationMenu(microsoft)?.item(withTitle: "Remove from Locations"),
              let action = remove.action else { throw UIVerification.Failure(message: "A named drive cannot be removed from Locations") }
        try UIVerification.require(NSApp.sendAction(action, to: remove.target, from: remove)
            && !browser.isSyncedCloudLocation(microsoft), "Removing a Locations row left its named shortcut active")
        try await verifyRememberedDrive(in: browser, at: google, parent: fixture)
    }

    private static func verifyRememberedDrive(in browser: BrowserViewController, at url: URL, parent: URL) async throws {
        let state = parent.appendingPathComponent("saved-connections", isDirectory: true)
        let child = url.appendingPathComponent("Projects", isDirectory: true)
        let file = child.appendingPathComponent("Drive Search Result.txt")
        let peer = child.appendingPathComponent("Drive Search Result Peer.txt")
        let other = url.appendingPathComponent("Drive Search Result Other.txt")
        try await Task.detached {
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
            for entry in [file, peer, other] { try Data().write(to: entry, options: .withoutOverwriting) }
        }.value
        let originalAccess = browser.folderAccess
        defer { browser.folderAccess = originalAccess }
        let first = FolderAccessController(stateDirectory: state, policy: .localUser)
        guard let choice = await first.acceptChosenFolder(url, remember: true) else {
            throw UIVerification.Failure(message: "The generated folder bookmark could not be created")
        }
        let folder = try await browser.fileSystem.observeChosenCloudFolder(url, retaining: choice.lease)
        let reference = try await browser.fileSystem.rememberChosenCloudRoot(folder, retaining: choice.lease)
        try await first.rememberSyncedDrive(.init(drive: .googleDrive, name: "QA Team Drive", root: reference), choice: choice)
        let rememberedAgain = await first.acceptChosenFolder(url, remember: true)
        try UIVerification.require(rememberedAgain?.selection.id == choice.selection.id
            && first.locations.first?.title == "QA Team Drive", "Ordinary Remember replaced the chosen drive's name or access identity")
        let reopened = FolderAccessController(stateDirectory: state, policy: .localUser)
        browser.syncedCloudLocations.removeValue(forKey: url)
        browser.folderAccess = reopened
        await browser.refreshRememberedFolderReferences()
        try UIVerification.require(browser.cloudStorageLocationRows.contains { $0.location == .directory(url) && $0.title == "QA Team Drive" },
            "A remembered drive lost its provider or nickname when the access controller reopened")
        try UIVerification.require(browser.focusCloudStorageLocation(.directory(url)), "The saved drive cannot begin a checked visit")
        try await UIVerification.waitUntil("Reopen the exact remembered drive") {
            browser.location == .directory(url) && browser.cloudAvailabilityFolder?.observation?.rootURL == url
                && browser.statusContext.stringValue.contains("QA Team Drive · Synced folder")
        }
        let originalTab = browser.activeID
        guard let newTab = browser.syncedCloudLocationMenu(url)?.item(withTitle: "Open Drive in New Tab"),
              let openAction = newTab.action, NSApp.sendAction(openAction, to: newTab.target, from: newTab) else {
            throw UIVerification.Failure(message: "Open a second tab for the same remembered drive")
        }
        try await UIVerification.waitUntil("Open a second tab at the checked drive root") {
            browser.activeID != originalTab && browser.currentSyncedDrive?.folder.rootURL == url
        }
        let secondTab = browser.activeID
        browser.selectTab(originalTab)
        try await UIVerification.waitUntil("Return to the first drive tab") {
            browser.activeID == originalTab && browser.currentSyncedDrive?.folder.rootURL == url
        }
        let originalVisit = browser.locationVisitID
        let renamedDrive = "Team Workspace"
        func chooseShortcutName(_ outcome: String) async throws {
            guard let item = browser.syncedCloudLocationMenu(url)?.item(withTitle: "Rename Connection…"),
                  let action = item.action, let window = browser.viewIfLoaded?.window,
                  NSApp.sendAction(action, to: item.target, from: item) else {
                throw UIVerification.Failure(message: "The selected drive has no shortcut-name action")
            }
            try await UIVerification.waitUntil("Open the generated drive shortcut name sheet") { window.attachedSheet != nil }
            let views = window.attachedSheet?.contentView.map { UIVerification.viewTree(from: $0) } ?? []
            guard let field = views.compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityLabel() == "Drive shortcut name" }),
                  let button = views.compactMap({ $0 as? NSButton }).first(where: { $0.title == outcome }) else {
                throw UIVerification.Failure(message: "The generated shortcut name sheet lacks a control")
            }
            field.stringValue = "  " + renamedDrive + "  "
            button.performClick(nil)
            try await UIVerification.waitUntil("Close the generated drive shortcut name sheet") { window.attachedSheet == nil }
        }
        try await chooseShortcutName("Cancel")
        try UIVerification.require(browser.currentSyncedDrive?.connection.name == "QA Team Drive",
            "Cancel changed the saved drive nickname")
        try await chooseShortcutName("Rename")
        try await UIVerification.waitUntil("Rename the same visit and drive shortcut") {
            browser.currentSyncedDrive?.connection.name == renamedDrive
                && browser.cloudStorageLocationRows.contains { $0.location == .directory(url) && $0.title == renamedDrive }
                && browser.rememberedFolders.first { $0.id == choice.selection.id }?.syncedDrive?.displayName == renamedDrive
                && browser.tabs.first { $0.id == secondTab }?.displayName == renamedDrive
                && browser.tabs[browser.activeIndex].displayName == renamedDrive && browser.pathControl.toolTip == renamedDrive
        }
        let updatedReferences = await FolderAccessController(stateDirectory: state, policy: .localUser).resolveRememberedFolders()
        try UIVerification.require(browser.activeID == originalTab && browser.locationVisitID == originalVisit
            && browser.cloudAvailabilityFolder?.observation?.rootURL == url && updatedReferences.count == 1
            && updatedReferences[0].id == choice.selection.id && updatedReferences[0].syncedDrive?.root == reference
            && updatedReferences[0].syncedDrive?.displayName == renamedDrive,
            "Renaming a shortcut changed the drive binding, visit or reference")
        browser.closeTab(id: secondTab)
        let search = browser.metadataSearch
        func submitDriveSearch() {
            search.show(scopeIndex: 0, copyFilter: false)
            search.sources = .files
            search.queryField.stringValue = "Drive Search Result"
            search.submit()
        }
        submitDriveSearch()
        try await UIVerification.waitUntil("Search the checked named drive") {
            search.showsChosenCloudResults && !browser.isLoading && browser.rowsByURL[file] != nil
        }
        browser.setFileSelection([file]); browser.fileSelectionDidChange(); browser.focusBrowserContent()
        try UIVerification.require(browser.statusContextButton.title == "Show in Folder", "The search result lost its checked folder action")
        browser.openSelection(nil)
        try await UIVerification.waitUntil("Reveal the result inside the named drive") {
            browser.location == .directory(child) && browser.selectedURLs == [file]
                && browser.currentSyncedDrive?.folder.rootURL == url && !search.isShowingResults
        }
        browser.goBack(nil)
        try await UIVerification.waitUntil("Return to the named root") { browser.location == .directory(url) && !browser.isLoading }
        func selectResults(_ urls: Set<URL>) {
            browser.setFileSelection(urls); browser.fileSelectionDidChange(); browser.focusBrowserContent()
        }
        submitDriveSearch()
        try await UIVerification.waitUntil("Find the generated result group") {
            !browser.isLoading && [file, peer, other].allSatisfy { browser.rowsByURL[$0] != nil }
        }
        selectResults([file, other])
        try UIVerification.require(!browser.canOpenContainingFolder, "Mixed parents opened as one chosen folder")
        selectResults([file, peer])
        try UIVerification.require(browser.canOpenContainingFolder && browser.statusContextButton.title == "Show in Folder",
            "The same-folder search group has no checked reveal command")
        try await Task.detached {
            try FileManager.default.moveItem(at: peer, to: child.appendingPathComponent("Retained Peer.txt"))
            try Data().write(to: peer, options: .withoutOverwriting)
        }.value
        browser.openContainingFolder(nil)
        try await UIVerification.waitUntil("Finish refusing a replaced group member") { !search.isValidatingResultOpen }
        try UIVerification.require(browser.location == .directory(url) && search.isShowingResults,
            "A substituted member allowed the group to leave its checked search")
        submitDriveSearch()
        try await UIVerification.waitUntil("Search again for the new object") {
            !browser.isLoading && browser.rowsByURL[peer] != nil
        }
        selectResults([file, peer])
        browser.openContainingFolder(nil)
        try await UIVerification.waitUntil("Reveal both checked results together") {
            browser.location == .directory(child) && browser.selectedURLs == [file, peer]
                && browser.currentSyncedDrive?.folder.rootURL == url && !search.isShowingResults
        }
        let captured = try WorkspaceSession.capture(browser.tabs, activeID: browser.activeID)
        let saved = try JSONDecoder().decode(WorkspaceSession.self, from: JSONEncoder().encode(captured))
        try UIVerification.require(saved.tabs[saved.activeTab].location.kind == .computer
            && saved.tabs[saved.activeTab].savedSyncedDrive?.bookmarkID == choice.selection.id,
            "Last Session kept an ordinary path instead of the remembered drive reference")
        func restoreLastSession() throws {
            let restored = try saved.restoredTabs()
            browser.tabs = restored.tabs
            browser.activeID = restored.activeID
            browser.loadLocation()
        }
        try restoreLastSession()
        try await UIVerification.waitUntil("Restore Last Session at the checked drive root") {
            browser.location == .directory(url) && browser.currentSyncedDrive?.folder.url == url
                && browser.tabs[browser.activeIndex].displayName == renamedDrive && !browser.isLoading
        }
        try UIVerification.require(browser.chosenICloudTextFolder == nil, "Workspace restore acquired a new cloud write scope")
        browser.cancelDirectoryObservation()
        let held = url.deletingLastPathComponent().appendingPathComponent("Previous Google Drive", isDirectory: true)
        try await Task.detached {
            try FileManager.default.moveItem(at: url, to: held)
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
            try Data().write(to: file, options: .withoutOverwriting)
        }.value
        submitDriveSearch()
        try await UIVerification.waitUntil("Refuse Search in the replaced drive") {
            search.showsChosenCloudResults && search.coverage?.completion == .failed && !browser.isLoading
        }
        try UIVerification.require(browser.rawEntries.isEmpty && search.coverage?.boundaryCounts[.changedDuringSearch] == 1,
            "Search followed a different folder at the chosen drive's path")
        try restoreLastSession()
        try await UIVerification.waitUntil("Keep a replaced drive offline at startup") {
            browser.cloudFolderNavigation == nil && browser.statusContext.stringValue.contains("Saved drive unavailable")
        }
        try UIVerification.require(browser.location == .computer && browser.cloudAvailabilityFolder == nil,
            "Last Session adopted a replacement at the remembered drive's path")
        try UIVerification.require(browser.focusCloudStorageLocation(.directory(url)), "The stale bookmark did not reach its identity check")
        try await UIVerification.waitUntil("Refuse a replaced remembered drive") {
            browser.cloudFolderNavigation == nil && browser.status.stringValue.contains("drive changed")
        }
        try UIVerification.require(browser.location == .computer && browser.cloudAvailabilityFolder == nil,
            "The saved name followed a different directory")
        try UIVerification.require(!browser.statusContextButton.isHidden && browser.statusContextButton.title == "Try Again"
            && browser.statusContext.stringValue.contains(renamedDrive),
            "The offline named drive did not offer a retry for its saved reference")
        guard let reference = saved.tabs[saved.activeTab].savedSyncedDrive else {
            throw UIVerification.Failure(message: "The saved drive reference is missing")
        }
        let replacement = url.deletingLastPathComponent().appendingPathComponent("Replacement Google Drive", isDirectory: true)
        try await Task.detached {
            try FileManager.default.moveItem(at: url, to: replacement)
            try FileManager.default.moveItem(at: held, to: url)
        }.value
        browser.retryWorkspaceSyncedDrive(reference)
        try await UIVerification.waitUntil("Retry opens only the original saved drive") {
            browser.location == .directory(url) && browser.currentSyncedDrive?.connection.name == renamedDrive
                && browser.chosenICloudTextFolder == nil && !browser.isLoading
        }
        guard let remove = browser.syncedCloudLocationMenu(url)?.item(withTitle: "Remove from Locations"),
              let action = remove.action, NSApp.sendAction(action, to: remove.target, from: remove) else {
            throw UIVerification.Failure(message: "The saved drive cannot be removed from Locations")
        }
        try await UIVerification.waitUntil("Remove the saved drive link") { !browser.isSyncedCloudLocation(url) }
        let checked = await FolderAccessController(stateDirectory: state, policy: .localUser).resolveRememberedFolders()
        try UIVerification.require(checked.count == 1 && checked[0].id == choice.selection.id && checked[0].syncedDrive == nil,
            "Removing the drive link also forgot ordinary folder access")
    }

    private static func verifyAddressBack(in browser: BrowserViewController, window: NSWindow) async throws {
        func sheetViews() -> [NSView] {
            window.attachedSheet?.contentView.map { UIVerification.viewTree(from: $0) } ?? []
        }
        func button(_ title: String) -> NSButton? {
            sheetViews().compactMap { $0 as? NSButton }.first { $0.title == title }
        }
        let tab = browser.activeID, visit = browser.locationVisitID
        browser.chooseNetworkConnection(selected: .cloud(.syncedDrive(.iCloud)), filter: "iCloud", section: "Synced Folders")
        try await UIVerification.waitUntil("Open the filtered connection catalog") { button("Use Server Address…") != nil }
        button("Use Server Address…")?.performClick(nil)
        try await UIVerification.waitUntil("Open the server address entry") {
            sheetViews().contains { $0.accessibilityLabel() == "Server address" } && button("Back") != nil
        }
        try UIVerification.require(button("Continue")?.isEnabled == false, "An empty address could continue")
        button("Back")?.performClick(nil)
        try await UIVerification.waitUntil("Restore the exact filtered catalog") {
            let views = sheetViews()
            return views.compactMap { $0 as? NSSearchField }.first?.stringValue == "iCloud"
                && views.compactMap { $0 as? NSPopUpButton }.first?.titleOfSelectedItem == "Synced Folders"
                && views.compactMap { $0 as? NSTableView }.first?.selectedRow == 0
                && button("Open Drive")?.isEnabled == true
        }
        button("Cancel")?.performClick(nil)
        try await UIVerification.waitUntil("Close the connection catalog") { window.attachedSheet == nil }
        try UIVerification.require(browser.activeID == tab && browser.locationVisitID == visit
            && browser.location == .computer, "Address Back changed the browser visit")
    }
}
#endif
