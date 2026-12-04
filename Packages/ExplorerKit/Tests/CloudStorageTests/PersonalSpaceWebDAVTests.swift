import ExplorerCore
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
import FileOperations
import Foundation
import Testing
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage

@Suite struct PersonalSpaceWebDAVTests {
    private static let origin = "https://owncloud.example.test"
    private static let installation = origin + "/office"
    private static let account = "1584716d-8409-4dd8-9abf-d9b27e73f546"
    private static let driveID = "storage-users-1$1584716d-8409-4dd8-9abf-d9b27e73f546"
    private static let canonicalDAV = "/office/dav/spaces/" + driveID.replacingOccurrences(of: "$", with: "%24") + "/"
    private static let fileName = "Hello+Team.txt"
    private static let filePath = canonicalDAV + "Hello%2BTeam.txt"
    private static let fileNode = "c687e476-676b-4c07-8656-0abd7e00769a"
    private static let versionKey = fileNode + ".REV.2024-08-30T10%3A00%3A00.1234Z"
    private static let versionRoot = "/office/dav/meta/" + driveID.replacingOccurrences(of: "$", with: "%24") + "%21" + fileNode
    private static let versionPath = versionRoot + "/v/" + versionKey
    private static let note = Data("A generated ownCloud note.\n".utf8)
    private static let priorNote = Data("A prior OpenCloud note.\n".utf8)
    private static let appToken = "generated app token"
    private static let projectNode = "82159ab4-9b1c-4bbb-a6e1-6905bdb8a9df"
    private static let projectID = "storage-users-2$" + projectNode
    private static let projectDAV = "/office/dav/spaces/" + projectID.replacingOccurrences(of: "$", with: "%24") + "/"
    private static let projectFile = projectDAV + "Generated.txt"
    private static let projectFolder = projectDAV + "Reports/"
    private static let projectLargeFile = projectFolder + "Results.bin"
    private static let projectLargeBytes = (17 << 20) + 7
    private static let shareOwner = "9201e2e1-7a61-4121-9c45-c72d47f215a2"
    private static let shareResource = "storage-users-1$" + shareOwner + "!" + fileNode
    private static let shareMount = "/office/dav/spaces/" + shareResource.replacingOccurrences(of: "$", with: "%24")
        .replacingOccurrences(of: "!", with: "%21")

    // These scripted requests use the injected Debug transport.
    #if DEBUG
    @Test(arguments: [WebDAVProvider.openCloud, .ownCloudInfiniteScale])
    func checksExactSpaceInstallationWithoutSigningIn(_ provider: WebDAVProvider) async throws {
        let server = try WebDAVServer(address: Self.installation)
        let product = provider == .openCloud ? "OpenCloud" : "Infinite Scale"
        let other = provider == .openCloud ? "Infinite Scale" : "OpenCloud"
        let version = provider == .openCloud ? "9.2.0" : "8.2.2+6fe4b32"
        let fixtures: [(product: String, name: String, version: String?, accepted: Bool)] = [
            (product, product, version, true), (other, other, version, false),
            (product, other, version, false), (product, product, nil, false),
            (product, product, "9.2.0\nfake feedback", false),
        ]
        for fixture in fixtures {
            var wire: [String: Any] = ["installed": true, "maintenance": false, "needsDbUpgrade": false, "versionstring": "0.1.0",
                                       "product": fixture.product, "productname": fixture.name]
            wire["productversion"] = fixture.version
            let body = try JSONSerialization.data(withJSONObject: wire)
            let session = WebDAVSession(generatedRequest: { request, statuses, limit in
                #expect(request.url?.absoluteString == Self.installation + "/status.php" && request.httpMethod == "GET")
                #expect(request.httpBody == nil && request.value(forHTTPHeaderField: "Authorization") == nil)
                #expect(request.value(forHTTPHeaderField: "Cookie") == nil && statuses == [200] && limit == 16 << 10)
                return (200, body, nil, nil)
            })
            if fixture.accepted {
                let status = try await session.checkInstallation(at: server, provider: provider)
                #expect(status == WebDAVInstallationStatus(version: version, state: .ready))
                await #expect(throws: WebDAVFailure.unexpectedReply) {
                    _ = try await session.checkInstallation(at: server, provider: .ownCloudServer)
                }
            } else {
                await #expect(throws: WebDAVFailure.unexpectedReply) {
                    _ = try await session.checkInstallation(at: server, provider: provider)
                }
            }
        }
    }
    #endif

    @Test func importsACopiedSpacesWebDAVLinkAsTheInstallationOnly() throws {
        for (address, expected) in [
            (Self.origin + Self.canonicalDAV, Self.installation),
            (Self.origin + Self.projectFile, Self.installation),
            ("https://CLOUD.EXAMPLE.TEST:443/remote.php/dav/spaces/\(Self.account)/", "https://cloud.example.test/"),
            ("https://[::1]:9600/Team%20Cloud/remote.php/dav/spaces/\(Self.driveID)/One%20File.txt", "https://[::1]:9600/Team%20Cloud"),
        ] {
            let imported = try WebDAVServer.personalSpaceInstallationAddress(fromLink: address)
            #expect(imported == expected)
            let server = try WebDAVServer(address: #require(imported))
            let route = try server.endpoint(["graph", "v1.0", "me"])
            #expect(route.absoluteString == expected.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/graph/v1.0/me")
        }
        for invalid in [Self.origin + "/dav/spaces/", Self.origin + "/dav/spaces/not-an-id",
                        Self.origin + Self.canonicalDAV + "?token=generated", Self.origin + Self.canonicalDAV + "dav/spaces/\(Self.account)",
                        Self.origin + "/dav/spaces/$\(Self.account)"] {
            #expect(throws: WebDAVFailure.invalidAddress) { try WebDAVServer.personalSpaceInstallationAddress(fromLink: invalid) }
        }
        for unrelated in [Self.installation, Self.origin + "/s/share", "http://owncloud.example.test" + Self.canonicalDAV,
                          "https://user:pass@owncloud.example.test" + Self.canonicalDAV,
                          Self.origin + Self.canonicalDAV + "file#example", Self.origin + Self.canonicalDAV + "%2e%2e"] {
            let imported = try WebDAVServer.personalSpaceInstallationAddress(fromLink: unrelated)
            #expect(imported == nil)
        }
    }

    @Test(arguments: [WebDAVProvider.ownCloudInfiniteScale, .openCloud])
    func readsOnlyTheAuthenticatedPersonalSpaceAndChecksTheSelectedFile(provider: WebDAVProvider) async throws {
        let server = try WebDAVServer(address: Self.installation)
        let wire = Fixture(.personal)
        let session = WebDAVSession(http: wire)
        let page = try await session.connectPersonalSpace(on: server, provider: provider, username: "generated-user",
            appToken: Self.appToken)
        #expect(page.folder.provider == provider && page.folder.isRoot && !page.canCreateFolder)
        let selected = try #require(page.items.first)
        #expect(selected.name == Self.fileName && selected.canDownload)
        #expect(try await session.readText(selected, in: page).encoded == Self.note)
        let location = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: location) }
        let history = WebDAVFolderHistory(stateDirectory: location)
        await #expect(throws: WebDAVFailure.folderCreationUnavailable) {
            try await session.createFolder(named: "No Writer", in: page, history: history)
        }
        await #expect(throws: WebDAVFailure.changed) { try await session.setFavorite(true, on: selected, in: page) }
        await #expect(throws: WebDAVFailure.changed) { try await session.showFavorites(from: page) }
        #expect(page.canBrowseTrash)
        await #expect(throws: WebDAVFailure.changed) { try await session.nextcloudBrowserAddress(for: selected, in: page) }
        #expect(await wire.sent == ["me", "drive", "list", "inspect", "body", "inspect"])
    }

    @Test(arguments: [WebDAVProvider.openCloud, .ownCloudInfiniteScale], Fixture.BrowserLink.allCases)
    func privateBrowserLinkRequiresTheSelectedPersonalSpaceIdentity(_ provider: WebDAVProvider, _ mode: Fixture.BrowserLink) async throws {
        let wire = Fixture(.personal, browserLink: mode)
        let session = WebDAVSession(http: wire)
        let server = try WebDAVServer(address: Self.installation)
        let page = try await session.connectPersonalSpace(on: server, provider: provider,
            username: "generated-user", appToken: Self.appToken)
        let selected = try #require(page.items.first)
        #expect(page.canOpenPersonalSpaceLink(for: selected) && page.canOpenPersonalSpaceLink(for: nil))
        if mode == .current {
            let file = try await session.personalSpaceBrowserAddress(for: selected, in: page)
            let folder = try await session.personalSpaceBrowserAddress(for: nil, in: page)
            #expect(file.absoluteString == Self.installation + "/f/" + Self.driveID.replacingOccurrences(of: "$", with: "%24") + "%21" + Self.fileNode)
            #expect(folder.path == "/office/f/" + Self.driveID + "!" + Self.account)
            #expect(await wire.sent == ["me", "drive", "list", "linkParent", "fileLink", "linkParent", "folderLink"])
            _ = try await session.list(page.folder)
            await #expect(throws: WebDAVFailure.changed) {
                try await session.personalSpaceBrowserAddress(for: selected, in: page)
            }
            #expect(await wire.sent.last == "list")
        } else {
            await #expect(throws: WebDAVFailure.self) { try await session.personalSpaceBrowserAddress(for: selected, in: page) }
            let requests = await wire.sent
            #expect(requests.filter { $0 == "fileLink" }.count == 1 && !requests.contains("body"))
            #expect(requests.filter { $0 == "linkParent" }.count == (mode == .changedParent ? 2 : 1))
        }
        await session.disconnect()
    }

    @MainActor @Test(arguments: Fixture.IncomingShares.allCases)
    func openCloudIncomingPrivateLinksRequireTheExactGrantAndMount(_ mode: Fixture.IncomingShares) async throws {
        let wire = Fixture(.personal, incomingShares: mode)
        let session = WebDAVSession(http: wire)
        let server = try WebDAVServer(address: Self.installation)
        let page = try await session.connectPersonalSpace(on: server, provider: .openCloud,
            username: "generated-user", appToken: Self.appToken)
        #expect(page.canBrowseOpenCloudIncomingShares)
        let report = try await session.incomingOpenCloudShares(in: page)
        let prefix = ["me", "drive", "list", "me", "incoming"]
        if mode == .hidden || mode == .differentRecipient {
            #expect(report.items.isEmpty && report.isIncomplete)
            #expect(await wire.sent == prefix)
            return
        }
        let item = try #require(report.items.first)
        #expect(item.name == "Shared Report" && item.isFolder == (mode == .folder))
        if mode == .file || mode == .folder {
            let address = try await session.openCloudShareBrowserAddress(item.id, in: report, from: page)
            #expect(address.absoluteString == Self.installation + Self.shareMount.replacingOccurrences(of: "/office/dav/spaces/", with: "/f/"))
            #expect(await wire.sent == prefix + ["me", "incoming", "incomingMount", "me", "incoming"])
        } else if mode == .foreignLink {
            await #expect(throws: WebDAVFailure.differentServer) {
                try await session.openCloudShareBrowserAddress(item.id, in: report, from: page)
            }
            #expect(await wire.sent == prefix + ["me", "incoming", "incomingMount"])
        } else {
            await #expect(throws: WebDAVFailure.changed) {
                try await session.openCloudShareBrowserAddress(item.id, in: report, from: page) { mode != .cancelled }
            }
            let checks = switch mode {
            case .cancelled: [String]()
            case .replacedMount: ["me", "incoming", "incomingMount"]
            default: ["me", "incoming", "incomingMount", "me", "incoming"]
            }
            #expect(await wire.sent == prefix + checks)
        }
        await session.disconnect()
    }

    @Test(arguments: [WebDAVProvider.openCloud, .ownCloudInfiniteScale], Fixture.PersonalSearch.allCases)
    func personalSpaceNameSearchReturnsOnlyMetadataAndResolvesFreshLocation(_ provider: WebDAVProvider, _ mode: Fixture.PersonalSearch) async throws {
        let wire = Fixture(.personal, personalSearch: mode)
        let session = WebDAVSession(http: wire)
        let server = try WebDAVServer(address: Self.installation)
        let page = try await session.connectPersonalSpace(on: server, provider: provider, username: "generated-user", appToken: Self.appToken)
        #expect(page.canSearchSpaceNames)
        for invalid in ["*", "?", "\\", "\" OR content:\"x", " \n "] {
            #expect(!WebDAVSession.acceptsSpaceFilenameQuery(invalid))
            await #expect(throws: WebDAVFailure.searchUnavailable) { try await session.searchSpaceNames(invalid, from: page) }
        }
        #expect(await wire.sent == ["me", "drive", "list"])
        if [.foreignID, .foreignPath, .invalidName, .rootChanged].contains(mode) {
            await #expect(throws: WebDAVFailure.self) { try await session.searchSpaceNames("Hello", from: page) }
        } else {
            let found = try await session.searchSpaceNames("Hello", from: page)
            #expect(found.folder.isSpaceNameSearch && !found.canSearchSpaceNames && !found.canCreateFolder
                && found.isIncomplete == (mode == .partial))
            #expect(found.items.map(\.name) == (mode == .empty ? [] : [Self.fileName]))
            if let item = found.items.first {
                #expect(!item.canReadText && !item.canDownload && !item.canSetFavorite && !found.canOpenPersonalSpaceLink(for: item))
                await #expect(throws: WebDAVFailure.changed) { try await session.readText(item, in: found) }
                if mode == .staleItem {
                    await #expect(throws: WebDAVFailure.changed) { try await session.openSpaceSearchLocation(for: item, in: found) }
                } else {
                    let next = try await session.openSpaceSearchLocation(for: item, in: found)
                    #expect(next.page.folder == page.folder && next.file == next.page.items.first?.id && next.page.items.first?.canReadText == true)
                }
            }
        }
        let sent = await wire.sent
        #expect(sent.filter { $0 == "nameReport" }.count == 1 && !sent.contains("body"))
        await session.disconnect()
    }

    @Test(arguments: Fixture.Drive.refusals)
    func refusesForeignOrDifferentSpaceBeforeSendingDAVCredentials(drive: Fixture.Drive) async throws {
        let wire = Fixture(drive)
        let session = WebDAVSession(http: wire)
        await #expect(throws: WebDAVFailure.self) {
            try await session.connectPersonalSpace(on: WebDAVServer(address: Self.installation), provider: .ownCloudInfiniteScale,
                username: "generated-user", appToken: Self.appToken)
        }
        #expect(await wire.sent == ["me", "drive"])
    }

    @Test(arguments: [WebDAVProvider.openCloud, .ownCloudInfiniteScale], Fixture.Trash.allCases)
    func readsOnlyTheCurrentDAVSpaceTrash(_ provider: WebDAVProvider, _ mode: Fixture.Trash) async throws {
        let wire = Fixture(.personal, trash: mode, projects: mode == .project ? .exact : nil)
        let session = WebDAVSession(http: wire)
        let personal = try await session.connectPersonalSpace(on: WebDAVServer(address: Self.installation), provider: provider,
            username: "generated-user", appToken: Self.appToken)
        let owner: WebDAVSession, page: WebDAVFolderPage
        if mode == .project {
            let catalog = try await session.projectSpaces(from: personal)
            let branch = try await session.openProjectSpace(#require(catalog.projects.first).id, from: catalog, in: personal)
            (owner, page) = (branch.session, branch.page)
        } else { (owner, page) = (session, personal) }
        if mode == .project && provider == .ownCloudInfiniteScale {
            #expect(!page.canBrowseTrash)
            await #expect(throws: WebDAVFailure.trashUnavailable) { try await owner.showTrash(from: page) }
            #expect(await !wire.sent.contains("trash"))
            await owner.disconnect()
            await session.disconnect()
            return
        }
        #expect(page.canBrowseTrash)
        switch mode {
        case .foreignRow:
            await #expect(throws: WebDAVFailure.unexpectedReply) { try await owner.showTrash(from: page) }
        case .laterRoot:
            await #expect(throws: WebDAVFailure.changed) { try await owner.showTrash(from: page) }
        case .unavailable:
            await #expect(throws: WebDAVFailure.trashUnavailable) { try await owner.showTrash(from: page) }
        case .open, .partial, .project, .empty:
            let result = try await owner.showTrash(from: page)
            #expect(result.folder.isTrash && !result.canBrowseTrash && result.isProjectSpace == (mode == .project)
                && result.isIncomplete == (mode == .partial) && !result.canCreateFolder && !result.canCreateFileCopy)
            #expect(result.items.map(\.name) == (mode == .empty ? [] : ["Deleted Note.txt"]))
            if let item = result.items.first {
                #expect(!item.canDownload && !item.canDownloadTrashCopy && !item.canReadText && item.folder == nil)
                #expect(item.deletedAt != nil && item.originalLocation == "Reports/Deleted Note.txt" && item.byteCount == 12)
                #expect(result.canOpenTrashFormerFolder(item) == (mode == .open))
            }
            await #expect(throws: WebDAVFailure.trashUnavailable) { try await owner.showTrash(from: result) }
        }
        let expected = ["trashRoot", "trash"] + (mode == .foreignRow || mode == .unavailable ? [] : ["trashRoot"])
        #expect(Array(await wire.sent.suffix(expected.count)) == expected)
        await owner.disconnect()
        if mode == .project { await session.disconnect() }
    }

    @Test(arguments: [WebDAVProvider.openCloud, .ownCloudInfiniteScale], Fixture.FormerFolder.allCases)
    func opensOnlyTheCheckedPersonalTrashFormerFolder(_ provider: WebDAVProvider, _ mode: Fixture.FormerFolder) async throws {
        let wire = Fixture(.personal, trash: .open, formerFolder: mode)
        let session = WebDAVSession(http: wire, serverChanges: .qualifiedWrites)
        let home = try await session.connectPersonalSpace(on: WebDAVServer(address: Self.installation), provider: provider,
            username: "generated-user", appToken: Self.appToken)
        let trash = try await session.showTrash(from: home)
        let item = try #require(trash.items.first)
        #expect(trash.canOpenTrashFormerFolder(item) && trash.canOpenFolderInNewTab(item))
        if mode == .unchanged {
            let opened = try await session.openFolderInNewTab(item, in: trash)
            #expect(opened.page.folder.name == "Reports" && opened.page.serverChanges == .readOnly && opened.selectedID == nil)
            #expect(!opened.page.canCreateFolder && trash.permitsFolderTab(opened.page, for: item, selecting: nil))
            #expect(await wire.sent.filter { $0 == "trash" }.count == 3)
            await opened.session.disconnect()
        } else {
            await #expect(throws: WebDAVFailure.changed) { try await session.openFolderInNewTab(item, in: trash) }
        }
        let observed = await wire.sent
        #expect(observed.contains("formerParentList") && !observed.contains("body"))
        #expect(try await session.list(trash.folder).folder.isTrash)
        await session.disconnect()
    }

    @Test(arguments: [WebDAVProvider.openCloud, .ownCloudInfiniteScale], Fixture.FolderCreation.allCases)
    func personalSpaceAcknowledgesOneRootFolderWithoutMintingAnUnboundCreation(_ provider: WebDAVProvider,
        _ mode: Fixture.FolderCreation) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let history = WebDAVFolderHistory(stateDirectory: state)
        let wire = Fixture(.personal, folderCreation: mode)
        let session = WebDAVSession(http: wire, serverChanges: mode == .readOnly ? .readOnly : .previewCheckedChanges)
        let server = try WebDAVServer(address: Self.installation)
        let page = try await session.connectPersonalSpace(on: server, provider: provider,
            username: "generated-user", appToken: Self.appToken)
        #expect(page.canCreateFolder == (mode != .readOnly) && !page.canCreateFileCopy && !page.hasFavoriteActions)
        let create = { try await session.createFolder(named: "New Folder", in: page, history: history) }
        switch mode {
        case .readOnly: await #expect(throws: WebDAVFailure.folderCreationUnavailable) { try await create() }
        case .changedParent: await #expect(throws: WebDAVFailure.changed) { try await create() }
        case .accepted: #expect(try await create() == .acceptedByServer(localRecordRetained: false))
        case .occupied: #expect(try await create() == .nameInUse)
        case .lost, .wrongReturnedID, .otherSpace, .nonempty: #expect(try await create() == .needsReview)
        }
        let requests = await wire.sent
        #expect(requests.filter { $0 == "mkcol" }.count == (mode == .readOnly || mode == .changedParent ? 0 : 1))
        await session.disconnect()
        guard mode == .lost || mode == .wrongReturnedID || mode == .otherSpace || mode == .nonempty else { return }
        let reopened = WebDAVSession(http: wire, serverChanges: .previewCheckedChanges)
        let fresh = try await reopened.connectPersonalSpace(on: server, provider: provider,
            username: "generated-user", appToken: Self.appToken)
        let reviews = try await reopened.pendingFolderReviews(in: fresh, history: history)
        let record = try #require(reviews.first)
        #expect(reviews.count == 1 && record.displayName == "New Folder")
        #expect(try await reopened.verifyFolderReview(record, in: fresh, history: history) == .folderVisible)
        let subsequent = await wire.sent
        #expect(subsequent.filter { $0 == "mkcol" }.count == 1)
        await reopened.disconnect()
    }

    @Test(arguments: Fixture.NestedCreation.allCases)
    func personalSpaceCreatesOneCheckedEmptyFolderInPersonalDescendant(_ mode: Fixture.NestedCreation) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let history = WebDAVFolderHistory(stateDirectory: state)
        let wire = Fixture(.personal, nestedCreation: mode)
        let provider: WebDAVProvider = [.openCloudHeld, .openCloudAccepted, .openCloudLost].contains(mode) ? .openCloud : .ownCloudInfiniteScale
        let changes: WebDAVServerChanges = [.openCloudAccepted, .openCloudLost].contains(mode) ? .qualifiedWrites : .previewCheckedChanges
        let server = try WebDAVServer(address: Self.installation)
        let session = WebDAVSession(http: wire, serverChanges: changes)
        let initial = try await session.connectPersonalSpace(on: server, provider: provider,
            username: "generated-user", appToken: Self.appToken)
        let location = try #require(initial.items.first?.folder)
        let page = try await session.list(location)
        let allowed = mode != .openCloudHeld && mode != .noPermission
        #expect(page.canCreateFolder == allowed && !page.canCreateFileCopy && !page.isProjectSpace)
        let create = {
            try await session.createFolder(named: "New Folder", in: page, history: history) { mode != .cancel }
        }
        switch mode {
        case .accepted, .openCloudAccepted: #expect(try await create() == .acceptedByServer(localRecordRetained: false))
        case .lateOccupant: #expect(try await create() == .nameInUse)
        case .lost, .openCloudLost, .changedAfterSubmit: #expect(try await create() == .needsReview)
        case .cancel, .changedRoot, .changedDrive: await #expect(throws: WebDAVFailure.changed) { try await create() }
        case .openCloudHeld, .noPermission: await #expect(throws: WebDAVFailure.folderCreationUnavailable) { try await create() }
        }
        let submitted = [.accepted, .openCloudAccepted, .lateOccupant, .lost, .openCloudLost, .changedAfterSubmit].contains(mode)
        #expect(await wire.sent.filter { $0 == "nestedMKCOL" }.count == (submitted ? 1 : 0))
        await session.disconnect()
        let cold = WebDAVSession(http: wire, serverChanges: changes)
        let root = try await cold.connectPersonalSpace(on: server, provider: provider,
            username: "generated-user", appToken: Self.appToken)
        let reviews = try await cold.pendingFolderReviews(in: root, history: history)
        #expect(reviews.count == ([.lost, .openCloudLost, .changedAfterSubmit].contains(mode) ? 1 : 0))
        if mode == .lost || mode == .openCloudLost {
            let record = try #require(reviews.first)
            #expect(record.displayName == "Reports / New Folder")
            #expect(try await cold.verifyFolderReview(record, in: root, history: history) == .folderVisible)
            #expect(try await cold.pendingFolderReviews(in: root, history: history).map(\.id) == [record.id])
            let reopened = try await cold.list(#require(root.items.first?.folder))
            #expect(try await cold.verifyFolderReview(record, in: reopened, history: history) == .folderVisible)
            #expect(await wire.sent.filter { $0 == "nestedMKCOL" }.count == 1)
        }
        await cold.disconnect()
    }

    @Test(arguments: [WebDAVProvider.openCloud, .ownCloudInfiniteScale], Fixture.NestedReview.allCases)
    func personalRootFolderActivityChecksOnlyTheBoundDescendant(_ provider: WebDAVProvider,
                                                                  _ mode: Fixture.NestedReview) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let history = WebDAVFolderHistory(stateDirectory: state)
        let wire = Fixture(.personal, nestedCreation: provider == .openCloud ? .openCloudLost : .lost)
        let changes: WebDAVServerChanges = provider == .openCloud ? .qualifiedWrites : .previewCheckedChanges
        let server = try WebDAVServer(address: Self.installation)
        let session = WebDAVSession(http: wire, serverChanges: changes)
        let initial = try await session.connectPersonalSpace(on: server, provider: provider,
            username: "generated-user", appToken: Self.appToken)
        let parent = try await session.list(#require(initial.items.first?.folder))
        #expect(try await session.createFolder(named: "New Folder", in: parent, history: history) == .needsReview)
        await session.disconnect()

        let cold = WebDAVSession(http: wire, serverChanges: changes)
        let root = try await cold.connectPersonalSpace(on: server, provider: provider,
            username: "generated-user", appToken: Self.appToken)
        let records = try await cold.pendingFolderReviews(in: root, history: history)
        let record = try #require(records.first)
        let requestCount = await wire.sent.count
        await wire.beginNestedReview(mode)
        switch mode {
        case .fileVisible: #expect(try await cold.verifyFolderReview(record, in: root, history: history) == .fileVisible)
        case .nameVacant: #expect(try await cold.verifyFolderReview(record, in: root, history: history) == .nameVacant)
        case .changedDrive, .changedRoot, .replacedParent, .replacedParentAfterRead, .ancestorAsChild:
            await #expect(throws: WebDAVFailure.changed) { try await cold.verifyFolderReview(record, in: root, history: history) }
        }
        let requests = await wire.sent
        let checked = Array(requests.dropFirst(requestCount))
        let expectedChildReads = [.fileVisible, .nameVacant, .replacedParentAfterRead, .ancestorAsChild].contains(mode) ? 1 : 0
        #expect(checked.filter { $0 == "nestedReadback" }.count == expectedChildReads)
        #expect(checked.allSatisfy { ["me", "drive", "nestedInspectRoot", "nestedInspectParent", "nestedReadback"].contains($0) })
        #expect(requests.filter { $0 == "nestedMKCOL" }.count == 1)
        #expect(try await cold.pendingFolderReviews(in: root, history: history).map(\.id) == [record.id])
        await cold.disconnect()
    }

    @Test(arguments: [WebDAVProvider.openCloud, .ownCloudInfiniteScale], Fixture.FolderTab.allCases)
    func personalFolderTabRequiresTheCurrentRootAndChild(_ provider: WebDAVProvider, _ mode: Fixture.FolderTab) async throws {
        let wire = Fixture(.personal, folderTab: mode)
        let session = WebDAVSession(http: wire, serverChanges: .previewCheckedChanges)
        let page = try await session.connectPersonalSpace(on: WebDAVServer(address: Self.installation), provider: provider,
            username: "generated-user", appToken: Self.appToken)
        let child = try #require(page.items.first { $0.name == "Reports" })
        #expect(page.canCreateFolder && page.canOpenFolderInNewTab(child) == (mode != .foreignSelected))
        await #expect(throws: WebDAVFailure.changed) { try await session.openFolderInNewTab(child, in: page) { false } }
        #expect(await wire.sent == ["me", "drive", "tabSource"])
        if mode == .current {
            let opened = try await session.openFolderInNewTab(child, in: page)
            #expect(page.permitsFolderTab(opened.page, for: child, selecting: opened.selectedID))
            #expect(opened.page.folder.connectionID != page.folder.connectionID && opened.page.reconnectIdentity == page.reconnectIdentity)
            #expect(opened.page.serverChanges == .readOnly && opened.page.path.map(\.name) == [provider.name, "Reports"])
            #expect(opened.page.items.map(\.name) == [Self.fileName])
            await session.disconnect()
            let refreshed = try await opened.session.list(opened.page.folder)
            #expect(refreshed.items.map(\.name) == [Self.fileName])
            let inspected = await wire.sent
            #expect(Array(inspected.suffix(5)) == ["tabRoot", "tabChild", "tabRoot", "tabInspect", "tabChild"])
            let returned = try await opened.session.list(#require(opened.page.path.first))
            #expect(returned.folder.isRoot && returned.serverChanges == .readOnly && !returned.canCreateFolder)
            await opened.session.disconnect()
        } else {
            await #expect(throws: WebDAVFailure.changed) { try await session.openFolderInNewTab(child, in: page) }
            let suffix: [String] = switch mode {
            case .current: []
            case .foreignSelected: ["tabSource"]
            case .changedRoot: ["tabRoot", "tabChild", "tabRoot"]
            case .changedChild: ["tabRoot", "tabChild", "tabRoot", "tabInspect"]
            }
            #expect(Array(await wire.sent.suffix(suffix.count)) == suffix)
            await session.disconnect()
        }
    }

    @Test func acceptsTheAdvertisedOpenCloudRemoteDAVPrefixOnlyForOpenCloud() async throws {
        let server = try WebDAVServer(address: Self.installation)
        let wire = Fixture(.remoteDAV)
        let session = WebDAVSession(http: wire)
        let page = try await session.connectPersonalSpace(on: server, provider: .openCloud,
            username: "generated-user", appToken: Self.appToken)
        #expect(page.items.first?.name == Self.fileName)
        #expect(await wire.sent == ["me", "drive", "list"])

        let wrong = Fixture(.remoteDAV)
        let different = WebDAVSession(http: wrong)
        await #expect(throws: WebDAVFailure.personalSpaceUnavailable) {
            try await different.connectPersonalSpace(on: server, provider: .ownCloudInfiniteScale,
                username: "generated-user", appToken: Self.appToken)
        }
        #expect(await wrong.sent == ["me", "drive"])
    }

    @Test func savedTokenRetainsTheSameAccountSpaceAndKeychainEntryThroughListing() async throws {
        let server = try WebDAVServer(address: Self.installation)
        let backend = GeneratedLoginKeychain()
        let vault = WebDAVSavedConnections(backend: backend)
        let original = WebDAVSession(http: Fixture(.personal))
        _ = try await original.connectPersonalSpace(on: server, provider: .openCloud,
            username: "generated-user", appToken: Self.appToken)
        try await original.rememberConnection(in: vault)
        await original.disconnect()
        #expect(try await vault.hasSavedConnection(for: .openCloud))
        #expect(try await !vault.hasSavedConnection(for: .ownCloudInfiniteScale))

        let coldVault = WebDAVSavedConnections(backend: backend)
        let cold = WebDAVSession(http: Fixture(.personal))
        let reopened = try await cold.connectSaved(.openCloud, from: coldVault)
        #expect(reopened.folder.isRoot && reopened.items.first?.name == Self.fileName && !reopened.canCreateFolder)
        await cold.disconnect()

        let retargeted = Fixture(.differentOwnedSpace)
        await #expect(throws: WebDAVFailure.savedAccountChanged) {
            try await WebDAVSession(http: retargeted).connectSaved(.openCloud, from: coldVault)
        }
        #expect(await retargeted.sent == ["me", "drive"])

        let retired = Fixture(.personal) { try await vault.forget(.openCloud) }
        await #expect(throws: WebDAVFailure.savedConnectionMissing) {
            try await WebDAVSession(http: retired).connectSaved(.openCloud, from: coldVault)
        }
        #expect(await retired.sent == ["me", "drive", "list"])
        #expect(try await !coldVault.hasSavedConnection(for: .openCloud))
    }

    @Test(arguments: [WebDAVProvider.openCloud, .ownCloudInfiniteScale], Fixture.Versions.allCases)
    func spaceHistoryBindsTheFileAndReadback(_ provider: WebDAVProvider, _ mode: Fixture.Versions) async throws {
        let wire = Fixture(.personal, versions: mode)
        let session = WebDAVSession(http: wire)
        let page = try await session.connectPersonalSpace(on: WebDAVServer(address: Self.installation), provider: provider,
            username: "generated-user", appToken: Self.appToken)
        let item = try #require(page.items.first)
        if mode == .foreignFile {
            await #expect(throws: WebDAVFailure.versionHistoryUnavailable) { try await session.versionHistory(for: item, in: page) }
            #expect(await wire.sent == ["me", "drive", "list"])
            return
        }

        let history = try await session.versionHistory(for: item, in: page)
        if mode == .foreignRevision {
            #expect(history.versions.isEmpty && history.isIncomplete)
            #expect(await wire.sent.filter { $0 != "versionRoot" } == ["me", "drive", "list", "inspect", "versions", "inspect"])
            return
        }
        let version = try #require(history.versions.first)
        #expect(version.id == Self.versionKey && version.canReadText && history.canCompare && !history.isIncomplete)
        if mode == .changeDuringRead {
            await #expect(throws: WebDAVFailure.changed) { try await session.readTextVersion(id: version.id, from: history, in: page) }
        } else {
            #expect(try await session.readTextVersion(id: version.id, from: history, in: page).encoded == Self.priorNote)
        }
        #expect(await wire.sent.filter { $0 == "versionBody" }.count == 1)
        #expect(await wire.sent.filter { $0 == "versions" }.count == 3)
    }

    @Test func infiniteScaleHistoryRefusesAChangedPersonalRootBeforeCatalogRead() async throws {
        let wire = Fixture(.personal, changedVersionRoot: true)
        let session = WebDAVSession(http: wire)
        let page = try await session.connectPersonalSpace(on: WebDAVServer(address: Self.installation), provider: .ownCloudInfiniteScale,
            username: "generated-user", appToken: Self.appToken)
        let item = try #require(page.items.first)
        await #expect(throws: WebDAVFailure.changed) { try await session.versionHistory(for: item, in: page) }
        #expect(await wire.sent == ["me", "drive", "list", "inspect", "versionRoot"])
    }

    @Test(arguments: [WebDAVProvider.openCloud, .ownCloudInfiniteScale], Fixture.FolderMembership.allCases)
    func spaceFolderDownloadRequiresReportedPersonalSpaceMembership(_ provider: WebDAVProvider, _ membership: Fixture.FolderMembership) async throws {
        let wire = Fixture(.personal, folderMembership: membership)
        let session = WebDAVSession(http: wire)
        let page = try await session.connectPersonalSpace(on: WebDAVServer(address: Self.installation), provider: provider,
            username: "generated-user", appToken: Self.appToken)
        let selected = page.items.first { $0.isFolder }
        let item = try #require(selected)
        #expect(page.canDownloadFolder(item))
        if membership == .personal {
            let result = try await session.inspectFolderDownload(item, in: page)
            #expect(result.name == "Reports" && result.fileCount == 1 && result.logicalBytes == Int64(Self.note.count))
        } else {
            await #expect(throws: WebDAVFailure.folderDownloadUnavailable) {
                try await session.inspectFolderDownload(item, in: page)
            }
        }
        #expect(await wire.sent == ["me", "drive", "list", "downloadRoot", "downloadFolder"])
    }

    @Test(arguments: [WebDAVProvider.openCloud, .ownCloudInfiniteScale], Fixture.Projects.allCases)
    func projectSpacesBindTheAccountCatalogAndDAVRoot(_ provider: WebDAVProvider, _ projects: Fixture.Projects) async throws {
        let wire = Fixture(.personal, projects: projects)
        let session = WebDAVSession(http: wire)
        let page = try await session.connectPersonalSpace(on: WebDAVServer(address: Self.installation), provider: provider,
            username: "generated-user", appToken: Self.appToken)
        let catalog = try await session.projectSpaces(from: page)
        #expect(catalog.projects.map(\.name) == ["Generated Project"] && catalog.isIncomplete)
        let selection = try #require(catalog.projects.first)
        await #expect(throws: WebDAVFailure.changed) {
            try await session.openProjectSpace(UUID(), from: catalog, in: page)
        }
        #expect(await wire.sent == ["me", "drive", "list", "me", "projects"])
        if projects != .exact && projects != .awaitingProvider {
            await #expect(throws: WebDAVFailure.changed) {
                try await session.openProjectSpace(selection.id, from: catalog, in: page)
            }
            #expect(await wire.sent.contains("projectList") == (projects != .withdrawn))
            #expect(await !wire.sent.contains("projectBody"))
            return
        }
        let opened = try await session.openProjectSpace(selection.id, from: catalog, in: page)
        let displayed = opened.page
        #expect(displayed.isProjectSpace && displayed.folder.name == "Generated Project" && displayed.folder.connectionID != page.folder.connectionID)
        #expect(displayed.folder.provider == provider)
        #expect(displayed.serverChanges == .readOnly && !displayed.canBrowseProjectSpaces && !displayed.reconnectIdentity.canReopenSameAccount)
        let file = try #require(displayed.items.first)
        if provider == .ownCloudInfiniteScale {
            #expect(!displayed.canBrowseVersions(of: file) && !displayed.canBrowseTrash)
            await #expect(throws: WebDAVFailure.versionHistoryUnavailable) { try await opened.session.versionHistory(for: file, in: displayed) }
        }
        if projects == .awaitingProvider {
            await #expect(throws: WebDAVFailure.requestTooEarly) { try await opened.session.readText(file, in: displayed) }
            #expect(await wire.sent.filter { $0 == "projectBody" }.count == 1)
        } else {
            #expect(try await opened.session.readText(file, in: displayed).encoded == Self.note)
        }
        await #expect(throws: WebDAVFailure.projectSpacesUnavailable) { try await opened.session.projectSpaces(from: displayed) }
        await #expect(throws: WebDAVFailure.sessionNotSavable) {
            try await opened.session.rememberConnection(in: .init(backend: GeneratedLoginKeychain()))
        }
        #expect(try await session.readText(try #require(page.items.first), in: page).encoded == Self.note)
        await opened.session.disconnect()
        await session.disconnect()
    }

    @Test(arguments: [WebDAVProvider.openCloud, .ownCloudInfiniteScale], Fixture.ProjectFolderTab.allCases)
    func projectFolderTabKeepsItsOwnReadOnlyMembership(_ provider: WebDAVProvider, _ scenario: Fixture.ProjectFolderTab) async throws {
        let wire = Fixture(.personal, projects: .exact, projectDownload: .folder, projectFolderTab: scenario)
        let owner = WebDAVSession(http: wire, serverChanges: .qualifiedWrites)
        let personal = try await owner.connectPersonalSpace(on: WebDAVServer(address: Self.installation), provider: provider,
            username: "generated-user", appToken: Self.appToken)
        let catalog = try await owner.projectSpaces(from: personal)
        let project = try #require(catalog.projects.first)
        let (session, page) = try await owner.openProjectSpace(project.id, from: catalog, in: personal)
        let row = try #require(page.items.first { $0.isFolder })
        #expect(page.canOpenFolderInNewTab(row))
        let beforeCancel = await wire.sent
        await #expect(throws: WebDAVFailure.changed) { try await session.openFolderInNewTab(row, in: page) { false } }
        #expect(await wire.sent == beforeCancel)
        if scenario == .current {
            let opened = try await session.openFolderInNewTab(row, in: page)
            #expect(page.permitsFolderTab(opened.page, for: row, selecting: opened.selectedID))
            #expect(opened.page.reconnectIdentity == page.reconnectIdentity
                && opened.page.folder.connectionID != page.folder.connectionID && opened.page.isProjectSpace)
            #expect(opened.page.path.map(\.name) == ["Generated Project", "Reports"] && opened.page.items.map(\.name) == ["Results.bin"])
            #expect(opened.page.serverChanges == .readOnly && !opened.page.canCreateFolder
                && !opened.page.canBrowseProjectSpaces && !opened.page.reconnectIdentity.canReopenSameAccount)
            await session.disconnect()
            await owner.disconnect()
            let refreshed = try await opened.session.list(opened.page.folder)
            #expect(refreshed.items.map(\.name) == ["Results.bin"])
            await wire.withdrawProject()
            let before = await wire.sent.count
            await #expect(throws: WebDAVFailure.changed) { try await opened.session.list(refreshed.folder) }
            #expect(await Array(wire.sent.dropFirst(before)) == ["me", "projects"])
            await opened.session.disconnect()
        } else {
            await #expect(throws: WebDAVFailure.changed) { try await session.openFolderInNewTab(row, in: page) }
            if scenario == .withdrawnAfterChildListing {
                #expect(await Array(wire.sent.suffix(2)) == ["me", "projects"])
            }
            await session.disconnect()
            await owner.disconnect()
        }
        #expect(await !wire.sent.contains("projectLargeBody"))
    }

    @Test(arguments: [WebDAVProvider.openCloud, .ownCloudInfiniteScale], Fixture.ProjectLink.allCases)
    func projectPrivateLinksRecheckMembershipAndExactIdentity(_ provider: WebDAVProvider, _ scenario: Fixture.ProjectLink) async throws {
        let wire = Fixture(.personal, projects: .exact, projectLink: scenario)
        let owner = WebDAVSession(http: wire, serverChanges: .qualifiedWrites)
        let personal = try await owner.connectPersonalSpace(on: WebDAVServer(address: Self.installation), provider: provider,
            username: "generated-user", appToken: Self.appToken)
        let catalog = try await owner.projectSpaces(from: personal)
        let project = try #require(catalog.projects.first)
        let (session, page) = try await owner.openProjectSpace(project.id, from: catalog, in: personal)
        let item = try #require(page.items.first)
        #expect(page.isProjectSpace && page.canOpenPersonalSpaceLink(for: item) && page.canOpenPersonalSpaceLink(for: nil))
        let before = await wire.sent.count
        if scenario == .current {
            let file = try await session.personalSpaceBrowserAddress(for: item, in: page)
            let folder = try await session.personalSpaceBrowserAddress(for: nil, in: page)
            #expect(file.path == "/office/f/" + Self.projectID + "!" + Self.fileNode && file.query == nil)
            #expect(folder.path == "/office/f/" + Self.projectID + "!" + Self.projectNode && folder.query == nil)
            #expect(await Array(wire.sent.dropFirst(before)) == ["me", "projects", "projectRoot", "projectFileLink", "me", "projects", "projectRoot",
                "me", "projects", "projectRoot", "projectFolderLink", "me", "projects", "projectRoot"])
        } else {
            await #expect(throws: WebDAVFailure.changed) { try await session.personalSpaceBrowserAddress(for: item, in: page) }
            let after = await Array(wire.sent.dropFirst(before))
            #expect(after.filter { $0 == "projectFileLink" }.count == 1)
            if scenario == .withdrawnAfterLink { #expect(Array(after.suffix(2)) == ["me", "projects"]) }
            if scenario == .replacedRootAfterLink { #expect(after.last == "projectRoot") }
        }
        #expect(await !wire.sent.contains("projectBody"))
        await session.disconnect()
        await owner.disconnect()
    }

    @Test(arguments: Fixture.ProjectNameSearch.allCases)
    func searchesOnlyTheReviewedOpenCloudProject(_ example: Fixture.ProjectNameSearch) async throws {
        let wire = Fixture(.personal, projects: .exact, projectNameSearch: example)
        let owner = WebDAVSession(http: wire)
        let personal = try await owner.connectPersonalSpace(on: WebDAVServer(address: Self.installation), provider: .openCloud,
            username: "generated-user", appToken: Self.appToken)
        let catalog = try await owner.projectSpaces(from: personal)
        let space = try #require(catalog.projects.first)
        let (session, page) = try await owner.openProjectSpace(space.id, from: catalog, in: personal)
        #expect(page.isProjectSpace && page.canSearchSpaceNames)
        if [.withdrawnAfterReport, .rootReplacedAfterReport].contains(example) {
            await #expect(throws: WebDAVFailure.changed) { try await session.searchSpaceNames("Generated", from: page) }
        } else {
            let found = try await session.searchSpaceNames("Generated", from: page)
            let item = try #require(found.items.first)
            #expect(found.folder.isSpaceNameSearch && found.isProjectSpace && found.items.map(\.name) == ["Generated.txt"]
                && !item.canReadText && !item.canDownload && !found.canOpenPersonalSpaceLink(for: item))
            if example == .withdrawnBeforeOpen {
                await wire.withdrawProject()
                await #expect(throws: WebDAVFailure.changed) { try await session.openSpaceSearchLocation(for: item, in: found) }
            } else {
                let opened = try await session.openSpaceSearchLocation(for: item, in: found)
                #expect(opened.page.folder == page.folder && opened.file == opened.page.items.first?.id)
                #expect(opened.page.items.first?.canReadText == true && opened.page.isProjectSpace)
            }
        }
        let calls = await wire.sent
        #expect(calls.filter { $0 == "projectNameReport" }.count == 1 && !calls.contains("projectBody"))
        await session.disconnect()
        await owner.disconnect()
    }

    @Test func infiniteScaleProjectDoesNotSubmitAPersonalSearch() async throws {
        let wire = Fixture(.personal, projects: .exact)
        let owner = WebDAVSession(http: wire)
        let personal = try await owner.connectPersonalSpace(on: WebDAVServer(address: Self.installation),
            provider: .ownCloudInfiniteScale, username: "generated-user", appToken: Self.appToken)
        let catalog = try await owner.projectSpaces(from: personal)
        let entry = try #require(catalog.projects.first)
        let (session, page) = try await owner.openProjectSpace(entry.id, from: catalog, in: personal)
        let before = await wire.sent
        #expect(page.isProjectSpace && !page.canSearchSpaceNames)
        await #expect(throws: WebDAVFailure.searchUnavailable) { try await session.searchSpaceNames("Generated", from: page) }
        #expect(await wire.sent == before)
        await session.disconnect()
        await owner.disconnect()
    }

    @Test(arguments: [WebDAVProvider.openCloud, .ownCloudInfiniteScale], Fixture.ProjectDownload.allCases)
    func projectDownloadsProveCurrentMembershipThroughLocalPublication(_ provider: WebDAVProvider,
         _ scenario: Fixture.ProjectDownload) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = root.appendingPathComponent("History"), profile = root.appendingPathComponent("Profile")
        let receiver = root.appendingPathComponent("Receiver", isDirectory: true)
        try FileManager.default.createDirectory(at: receiver, withIntermediateDirectories: false)
        try await PrivateStateDirectory(directory: profile).prepare()
        let operations = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification,
            receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let wire = Fixture(.personal, projects: .exact, projectDownload: scenario)
        let owner = WebDAVSession(http: wire, serverChanges: .qualifiedWrites)
        let personal = try await owner.connectPersonalSpace(on: WebDAVServer(address: Self.installation), provider: provider,
            username: "generated-user", appToken: Self.appToken)
        let catalog = try await owner.projectSpaces(from: personal)
        let selected = try #require(catalog.projects.first)
        let (session, page) = try await owner.openProjectSpace(selected.id, from: catalog, in: personal)
        let folder = try #require(page.items.first { $0.isFolder })
        #expect(page.isProjectSpace && page.serverChanges == .readOnly && !page.canCreateFolder
            && page.canOpenFolderInNewTab(folder) == (scenario != .missingPermission))
        if scenario == .missingPermission {
            #expect(!page.canDownloadFolder(folder))
            await #expect(throws: WebDAVFailure.folderDownloadUnavailable) {
                try await session.inspectFolderDownload(folder, in: page, allowingStaging: true)
            }
        } else if scenario == .foreignMember {
            #expect(page.canDownloadFolder(folder))
            await #expect(throws: WebDAVFailure.folderDownloadUnavailable) {
                try await session.inspectFolderDownload(folder, in: page, allowingStaging: true)
            }
        } else if scenario == .single {
            let child = try await session.list(#require(folder.folder))
            let item = try #require(child.items.first)
            #expect(item.requiresDownloadStaging && item.canDownload)
            let output = receiver.appendingPathComponent("Checked.bin")
            let plan = try await session.prepareDownload(item, in: child, to: output, using: operations,
                chosenCloudRoots: [], retaining: true, stagingIn: profile)
            let result = await operations.performReceivedFile(plan)
            try #require(result.result.disposition == .succeeded)
            #expect(try Data(contentsOf: output) == Data(repeating: 0x74, count: Self.projectLargeBytes))
            let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
            let inverse = await cold.undo(recordID: try #require(result.recordID))
            #expect(inverse.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path))
        } else {
            let offer = try await session.inspectFolderDownload(folder, in: page, allowingStaging: true)
            #expect(offer.requiresStaging && offer.fileCount == 1 && offer.logicalBytes == Int64(Self.projectLargeBytes))
            let output = receiver.appendingPathComponent("Checked Folder", isDirectory: true)
            await wire.finishProjectReview()
            func prepare() async throws -> ReceivedDirectoryPlan {
                try await session.prepareFolderDownload(offer, in: page, to: output, using: operations, chosenCloudRoots: [],
                    retaining: true, stagingIn: profile, confirming: { true })
            }
            if scenario == .folder {
                let result = await operations.performReceivedDirectory(try await prepare())
                try #require(result.result.disposition == .succeeded)
                #expect(try Data(contentsOf: output.appendingPathComponent("Results.bin")) == Data(repeating: 0x74, count: Self.projectLargeBytes))
                let cold = RecoverableFileOperations(journalDirectory: history, receivedFolderPublicQuarantinePolicy: .sourceQualification)
                let inverse = await cold.undo(recordID: try #require(result.recordID))
                #expect(inverse.result.disposition == .succeeded)
            } else {
                await #expect(throws: WebDAVFailure.changed) { try await prepare() }
            }
            #expect(!FileManager.default.fileExists(atPath: output.path))
        }
        let received = await wire.sent.filter { $0 == "projectLargeBody" }.count
        #expect(received == (scenario == .single || scenario == .folder || scenario == .withdrawnAfterBody ? 1 : 0))
        let staging = profile.appendingPathComponent("webdav-download-staging", isDirectory: true)
        if FileManager.default.fileExists(atPath: staging.path) {
            #expect(try FileManager.default.contentsOfDirectory(atPath: staging.path).sorted() == [".record-lock", ".traverse-webdav-download-v1"])
        }
        await session.disconnect()
        await owner.disconnect()
    }

    @Test(arguments: Fixture.OpenCloudSharing.allCases)
    func reportsOpenCloudSharingOnlyForTheCheckedPath(_ scenario: Fixture.OpenCloudSharing) async throws {
        let wire = Fixture(.personal, folderTab: .current, openCloudSharing: scenario)
        let session = WebDAVSession(http: wire)
        let root = try await session.connectPersonalSpace(on: WebDAVServer(address: Self.installation), provider: .openCloud,
             username: "generated-user", appToken: Self.appToken)
        let folder = try #require(root.items.first?.folder)
        let page = try await session.list(folder)
        let item = try #require(page.items.first)
        #expect(page.canInspectOpenCloudSharing(of: item))
        let before = await wire.sent.count
        if scenario == .changedFile {
            await #expect(throws: WebDAVFailure.changed) { try await session.openCloudSharingDetails(for: item, in: page) }
        } else {
            let report = try await session.openCloudSharingDetails(for: item, in: page)
            #expect(report.locations.map(\.name) == ["Personal space", "Reports", Self.fileName])
            #expect(report.locations.map(\.reportedGrants) == [0, 1, scenario == .partial ? nil : 0])
            let parent = try #require(report.locations.first { $0.name == "Reports" })
            #expect(parent.grants?.links == 1 && parent.grants?.other == 0)
        }
        #expect(await Array(wire.sent.dropFirst(before)) == [
            "tabRoot", "tabInspect", "sharingFile", "sharingRoot", "sharingParent", "sharingLeaf",
            "tabRoot", "tabInspect", "sharingFile",
        ])
        _ = try await session.list(folder)
        let after = await wire.sent
        await #expect(throws: WebDAVFailure.changed) { try await session.openCloudSharingDetails(for: item, in: page) }
        #expect(await wire.sent == after)
        await session.disconnect()
    }

    @MainActor @Test(arguments: Fixture.NestedOriginalSave.allCases)
    func savesOnlyTheCheckedOpenCloudOriginalInOnePersonalChild(_ scenario: Fixture.NestedOriginalSave) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let history = WebDAVOriginalSaveHistory.openCloud(stateDirectory: state)
        let wire = Fixture(.personal, folderTab: .current, nestedOriginalSave: scenario)
        let session = WebDAVSession(http: wire, serverChanges: .qualifiedWrites, originalSaveProvider: .openCloud)
        let root = try await session.connectPersonalSpace(on: WebDAVServer(address: Self.installation), provider: .openCloud,
            username: "generated-user", appToken: Self.appToken)
        let folder = try #require(root.items.first?.folder)
        let page = try await session.list(folder)
        let file = try #require(page.items.first)
        let snapshot = try await session.readTextForEditing(file, in: page)
        let draft = try #require(snapshot.draft)
        #expect(snapshot.contents.encoded == Self.note && draft.canReviewOriginalSave(in: page))
        await wire.beginNestedOriginalSave()
        let edited = try TextDocumentValue.original(Self.priorNote)
        func save() async throws -> WebDAVOriginalSaveResult {
            try await session.saveOriginalDraft(edited, of: draft, in: page, history: history) { true }
        }
        var visible = page
        switch scenario {
        case .saved:
            let result = try await save()
            visible = try await session.list(folder)
            #expect(result.outcome == .saved && result.continuingDraft?.canReviewOriginalSave(in: visible) == true)
        case .staleParent:
            await #expect(throws: WebDAVFailure.changed) { try await save() }
        case .sharedUnderLock:
            await #expect(throws: WebDAVFailure.originalSaveUnavailable) { try await save() }
        case .conflict:
            await #expect(throws: WebDAVFailure.changed) { try await save() }
        case .incorrectReadback, .lostResponse:
            let result = try await save()
            #expect(result.outcome == .needsReview && result.continuingDraft == nil)
            let cold = WebDAVOriginalSaveHistory.openCloud(stateDirectory: state)
            let records = try await session.pendingOriginalSaves(in: page, history: cold)
            let record = try #require(records.first)
            #expect(records.count == 1 && record.displayName == "Reports / " + Self.fileName)
            if scenario == .lostResponse {
                #expect(try await session.checkOriginalSave(record, in: page, history: cold) == .locked)
                await wire.expireNestedOriginalLock()
            }
            #expect(try await session.checkOriginalSave(record, in: page, history: cold)
                == (scenario == .lostResponse ? .matchesDraft : .changed))
            try await session.clearOriginalSave(record, in: page, history: cold)
        }
        let expectedWrites: [String] = switch scenario {
        case .saved, .conflict, .incorrectReadback: ["originalLock", "originalPut", "originalUnlock"]
        case .lostResponse: ["originalLock", "originalPut"]
        case .sharedUnderLock: ["originalLock", "originalUnlock"]
        case .staleParent: []
        }
        let requests = await wire.sent
        #expect(requests.filter { ["originalLock", "originalPut", "originalUnlock"].contains($0) } == expectedWrites)
        #expect(requests.filter { $0 == "sharingParent" }.count == requests.filter { $0 == "sharingLeaf" }.count)
        #expect(try await session.pendingOriginalSaves(in: visible, history: history).isEmpty)
    }

    @Test func openCloudPermissionCountsRequireCompleteReadableResults() throws {
        let action = #""@libre.graph.permissions.actions.allowedValues":["libre.graph/driveItem/permissions/read"]"#
        let controls: [(String, Int?)] = [
            ("{\(action),\"@odata.count\":0}", 0),
            ("{\(action),\"@odata.count\":1,\"value\":[{\"id\":\"one\"}]}", 1),
            ("{\(action),\"@odata.count\":2,\"value\":[{\"id\":\"one\"},{\"id\":\"one\"}]}", nil),
            ("{\(action),\"@odata.count\":0,\"@odata.nextLink\":\"https://example.test/next\"}", nil),
            ("{\(action),\"@odata.count\":1,\"value\":[]}", nil),
            ("{\(action),\"@odata.count\":257}", nil),
            (#"{"@odata.count":0}"#, nil),
        ]
        for (body, expected) in controls {
            let report = try JSONDecoder().decode(OpenCloudPermissionCount.self, from: Data(body.utf8))
            #expect(report.reportedCount == expected)
        }
    }

    @Test func openCloudPermissionsClassifyOnlyTheReportedGrantShapes() throws {
        let body = #"""
            {"@libre.graph.permissions.actions.allowedValues":["libre.graph/driveItem/permissions/read"],"@odata.count":6,"value":[
                {"id":"one","link":{"type":"view","webUrl":"https://example.test/private"},"grantedToV2":null},
                {"id":"two","grantedToV2":[{"group":{"id":"generated-group","displayName":"Generated Name"}}]},
                {"id":"three","link":null,"grantedToV2":{"user":{"id":"generated-user"}}},
                {"id":"four","link":{"webUrl":"https://example.test/untyped"}},
                {"id":"five","grantedToV2":[{"unknown":{"id":"unclassified"}}]},
                {"id":"six","link":{"type":"edit"},"grantedToV2":[{"user":{"id":"mixed"}}]}
            ]}
            """#
        let result = try #require(JSONDecoder().decode(OpenCloudPermissionCount.self, from: Data(body.utf8)).categorised)
        #expect(result.total == 6 && result.links == 1 && result.usersAndGroups == 2 && result.other == 3)
    }

    actor Fixture: WebDAVHTTP {
        enum Drive: Sendable {
            case personal, remoteDAV, differentOwnedSpace, differentOwner, project, foreignHost, outsideInstallation, otherSpace, deleted
            static let refusals: [Self] = [.differentOwner, .project, .foreignHost, .outsideInstallation, .otherSpace, .deleted]
        }
        enum Versions: Sendable, CaseIterable { case current, foreignFile, foreignRevision, changeDuringRead }
        enum FolderMembership: Sendable, CaseIterable { case personal, foreignSpace, restricted, inconsistentID }
        enum Projects: Sendable, CaseIterable { case exact, withdrawn, replacedRoot, withdrawnAfterListing, awaitingProvider }
        enum ProjectDownload: Sendable, CaseIterable {
            case folder, single, missingPermission, foreignMember, replacedRootAfterReview, withdrawnAfterBody
        }
        enum ProjectFolderTab: Sendable, CaseIterable { case current, replacedChild, withdrawnAfterChildListing }
        enum ProjectLink: Sendable, CaseIterable { case current, permissionWithdrawn, withdrawnAfterLink, replacedRootAfterLink }
        enum ProjectNameSearch: Sendable, CaseIterable { case current, withdrawnAfterReport, rootReplacedAfterReport, withdrawnBeforeOpen }
        enum Trash: Sendable, CaseIterable { case open, partial, foreignRow, laterRoot, unavailable, project, empty }
        enum FormerFolder: Sendable, CaseIterable { case unchanged, changedTrash, changedParent, sharedParent }
        enum FolderCreation: Sendable, CaseIterable {
            case accepted, occupied, changedParent, lost, wrongReturnedID, otherSpace, nonempty, readOnly
        }
        enum FolderTab: Sendable, CaseIterable { case current, foreignSelected, changedRoot, changedChild }
        enum BrowserLink: Sendable, CaseIterable { case current, missing, foreignOrigin, wrongIdentity, query, changedParent, changedFile }
        enum OpenCloudSharing: Sendable, CaseIterable { case reported, partial, changedFile }
        enum NestedOriginalSave: Sendable, CaseIterable {
            case saved, staleParent, sharedUnderLock, conflict, incorrectReadback, lostResponse
        }
        enum IncomingShares: Sendable, CaseIterable {
            case file, folder, hidden, withdrawn, replacedMount, foreignLink, differentRecipient, cancelled
        }
        enum PersonalSearch: Sendable, CaseIterable { case current, foreignID, foreignPath, invalidName, empty, partial, rootChanged, staleItem }
        enum NestedCreation: Sendable, CaseIterable {
            case accepted, lateOccupant, lost, cancel, changedRoot, changedDrive, changedAfterSubmit
            case openCloudHeld, openCloudAccepted, openCloudLost, noPermission
        }
        enum NestedReview: Sendable, CaseIterable {
            case fileVisible, nameVacant, changedDrive, changedRoot, replacedParent, replacedParentAfterRead, ancestorAsChild
        }

        private let drive: Drive
        private let versions: Versions
        private let changedVersionRoot: Bool
        private let folderMembership: FolderMembership?
        private let trash: Trash?
        private let formerFolder: FormerFolder?
        private let folderCreation: FolderCreation?
        private let folderTab: FolderTab?
        private let nestedCreation: NestedCreation?
        private let browserLink: BrowserLink?
        private let openCloudSharing: OpenCloudSharing?
        private let nestedOriginalSave: NestedOriginalSave?
        private var nestedOriginalSaveStarted = false
        private var nestedOriginalRevision = 1
        private var nestedOriginalBytes = note
        private var nestedOriginalLocked = false
        private let nestedOriginalToken = "urn:uuid:024ee4fa-40bc-4558-8047-d4d968ac879f"
        private var nestedOriginalTag: String { "\"original-\(nestedOriginalRevision)\"" }
        private let incomingShares: IncomingShares?
        private let personalSearch: PersonalSearch?
        private var searchRootReads = 0
        private var reportedNames = false
        private var linkParentReads = 0
        private var nestedRootReads = 0
        private var personalDriveReads = 0
        private var nestedReview: NestedReview?
        private var reviewedNestedChild = false
        private let projects: Projects?
        private let projectDownload: ProjectDownload?
        private let projectFolderTab: ProjectFolderTab?
        private let projectLink: ProjectLink?
        private let projectNameSearch: ProjectNameSearch?
        private var projectWithdrawn = false
        private var listedProjectChild = false
        private var finishedProjectReview = false
        private var sentProjectLargeBody = false
        private var catalogReads = 0
        private var versionReports = 0
        private var trashRootReads = 0
        private var trashReads = 0
        private var formerParentReads = 0
        private var createRootReads = 0
        private var tabRootReads = 0
        private var submittedFolder = false
        private let onListing: (@Sendable () async throws -> Void)?
        private(set) var sent: [String] = []
        init(_ drive: Drive, versions: Versions = .current, changedVersionRoot: Bool = false,
             folderMembership: FolderMembership? = nil, trash: Trash? = nil, formerFolder: FormerFolder? = nil,
             folderCreation: FolderCreation? = nil, folderTab: FolderTab? = nil, nestedCreation: NestedCreation? = nil, projects: Projects? = nil,
             projectDownload: ProjectDownload? = nil, projectFolderTab: ProjectFolderTab? = nil, browserLink: BrowserLink? = nil,
             projectLink: ProjectLink? = nil, personalSearch: PersonalSearch? = nil, projectNameSearch: ProjectNameSearch? = nil,
             incomingShares: IncomingShares? = nil, openCloudSharing: OpenCloudSharing? = nil,
             nestedOriginalSave: NestedOriginalSave? = nil, onListing: (@Sendable () async throws -> Void)? = nil) {
            self.drive = drive
            self.versions = versions
            self.changedVersionRoot = changedVersionRoot
            self.folderMembership = folderMembership
            self.trash = trash
            self.formerFolder = formerFolder
            self.folderCreation = folderCreation
            self.folderTab = folderTab
            self.nestedCreation = nestedCreation
            self.projects = projects
            self.projectDownload = projectDownload
            self.projectFolderTab = projectFolderTab
            self.projectLink = projectLink
            self.projectNameSearch = projectNameSearch
            self.browserLink = browserLink
            self.openCloudSharing = openCloudSharing
            self.nestedOriginalSave = nestedOriginalSave
            self.incomingShares = incomingShares
            self.personalSearch = personalSearch
            self.onListing = onListing
        }

        func finishProjectReview() { finishedProjectReview = true }
        func withdrawProject() { projectWithdrawn = true }
        func beginNestedReview(_ mode: NestedReview) { nestedReview = mode }
        func beginNestedOriginalSave() { nestedOriginalSaveStarted = true }
        func expireNestedOriginalLock() { nestedOriginalLocked = false }

        func send(_ request: URLRequest, reading statuses: Set<Int>, limit: Int) async throws -> WebDAVHTTPResponse {
            let authorization = "Basic " + Data("generated-user:\(appToken)".utf8).base64EncodedString()
            guard request.value(forHTTPHeaderField: "Authorization") == authorization,
                  let url = request.url, url.host == "owncloud.example.test",
                  let address = URLComponents(url: url, resolvingAgainstBaseURL: false)
            else { throw WebDAVFailure.unexpectedReply }
            let path = address.percentEncodedPath
            if openCloudSharing != nil || nestedOriginalSave != nil, request.httpMethod == "GET", let query = address.queryItems {
                let graph = "/office/graph/v1beta1/drives/" + driveID.replacingOccurrences(of: "$", with: "%24")
                let itemBase = graph + "/items/" + driveID.replacingOccurrences(of: "$", with: "%24") + "%21"
                let routes = [
                    graph + "/root/permissions": "sharingRoot",
                    itemBase + projectNode + "/permissions": "sharingParent",
                    itemBase + fileNode + "/permissions": "sharingLeaf",
                ]
                guard query == [URLQueryItem(name: "$count", value: "true")], let route = routes[path],
                      statuses == [200], limit == 128 << 10, request.httpBody == nil,
                      request.value(forHTTPHeaderField: "Cache-Control") == "no-cache, no-store"
                else { throw WebDAVFailure.unexpectedReply }
                sent.append(route)
                if route == "sharingLeaf", openCloudSharing == .partial { return .init(status: 403) }
                let shared = nestedOriginalSave == nil || nestedOriginalSave == .sharedUnderLock && nestedOriginalLocked
                let count = route == "sharingParent" && shared ? 1 : 0
                let value = count == 0 ? "" : #","value":[{"id":"generated-grant","link":{"type":"view","webUrl":"https://example.test/private"}}]"#
                let body = #"{"@libre.graph.permissions.actions.allowedValues":["libre.graph/driveItem/permissions/read"],"@odata.count":\#(count)\#(value)}"#
                return .init(status: 200, body: Data(body.utf8))
            }
            guard url.query == nil else { throw WebDAVFailure.unexpectedReply }
            let depth = request.value(forHTTPHeaderField: "Depth")
            let extended = canonicalDAV.replacingOccurrences(of: "/office/dav/", with: "/office/remote.php/dav/")
            let selectedFolderPath = canonicalDAV + "Reports/"
            let space = trash == .project ? projectDAV : canonicalDAV
            let trashPath = space.replacingOccurrences(of: "/dav/spaces/", with: "/dav/spaces/trash-bin/")
            let newFolder = canonicalDAV + "New%20Folder"
            let nestedFolder = selectedFolderPath + "New%20Folder"
            let childID = driveID + "!75cb0ca5-f0cc-47b1-a8ba-b428b4da03a4"
            let reportsID = driveID + "!82159ab4-9b1c-4bbb-a6e1-6905bdb8a9df"
            let selectedFilePath = selectedFolderPath + fileName.replacingOccurrences(of: "+", with: "%2B")
            let addressedFilePath = String(canonicalDAV.dropLast()) + "%21" + fileNode + "/"
            switch (request.httpMethod, path, depth) {
            case ("PROPFIND", selectedFilePath, "0") where nestedOriginalSave != nil:
                return .init(status: 207, body: envelope(nestedOriginalRow(path)))
            case ("PROPFIND", addressedFilePath, "0") where nestedOriginalSave != nil:
                return .init(status: 207, body: envelope(nestedOriginalRow(path, addressed: true)))
            case ("GET", addressedFilePath, nil) where nestedOriginalSave != nil:
                guard request.value(forHTTPHeaderField: "If-Match") == nestedOriginalTag,
                      request.value(forHTTPHeaderField: "Accept-Encoding") == "identity", statuses == [200], limit == nestedOriginalBytes.count
                else { throw WebDAVFailure.unexpectedReply }
                sent.append("originalRead")
                return .init(status: 200, body: nestedOriginalBytes, etag: nestedOriginalTag)
            case ("LOCK", addressedFilePath, "0") where nestedOriginalSave != nil:
                guard !nestedOriginalLocked, request.value(forHTTPHeaderField: "If-Match") == nestedOriginalTag,
                      request.value(forHTTPHeaderField: "Timeout") == "Second-30" else { throw WebDAVFailure.unexpectedReply }
                nestedOriginalLocked = true
                sent.append("originalLock")
                let body = "<d:prop xmlns:d=\"DAV:\">\(nestedLockDiscovery(includingDepth: true))</d:prop>"
                return .init(status: 200, body: Data(body.utf8), lockToken: "<\(nestedOriginalToken)>")
            case ("PUT", addressedFilePath, nil) where nestedOriginalSave != nil:
                guard nestedOriginalLocked, request.value(forHTTPHeaderField: "If-Match") == nestedOriginalTag,
                      request.value(forHTTPHeaderField: "If") == "(<\(nestedOriginalToken)>)", request.httpBody == priorNote,
                      statuses.isEmpty, limit == 0 else { throw WebDAVFailure.unexpectedReply }
                sent.append("originalPut")
                if nestedOriginalSave == .conflict { return .init(status: 412) }
                nestedOriginalRevision += 1
                nestedOriginalBytes = nestedOriginalSave == .incorrectReadback ? Data("Intervening bytes.\n".utf8) : priorNote
                if nestedOriginalSave == .lostResponse { throw WebDAVFailure.unavailable }
                return .init(status: 204, etag: nestedOriginalTag, createdFileID: driveID + "!" + fileNode)
            case ("UNLOCK", addressedFilePath, nil) where nestedOriginalSave != nil:
                guard nestedOriginalLocked, request.value(forHTTPHeaderField: "Lock-Token") == "<\(nestedOriginalToken)>"
                else { throw WebDAVFailure.unexpectedReply }
                nestedOriginalLocked = false
                sent.append("originalUnlock")
                return .init(status: 204)
            case ("GET", "/office/graph/v1.0/me", nil):
                sent.append("me")
                return .init(status: 200, body: Data(#"{"id":"\#(PersonalSpaceWebDAVTests.account)"}"#.utf8))
            case ("GET", "/office/graph/v1.0/me/drive", nil):
                sent.append("drive")
                personalDriveReads += 1
                let changedDrive = nestedReview == .changedDrive || nestedCreation == .changedDrive && personalDriveReads == 2
                let reply = changedDrive
                    ? driveReply.replacingOccurrences(of: driveID, with: "storage-users-2$" + account) : driveReply
                return .init(status: 200, body: Data(reply.utf8))
            case ("GET", "/office/graph/v1beta1/me/drive/sharedWithMe", nil) where incomingShares != nil:
                guard statuses == [200], limit == 512 << 10, request.httpBody == nil,
                      request.value(forHTTPHeaderField: "Cache-Control") == "no-cache, no-store"
                else { throw WebDAVFailure.unexpectedReply }
                sent.append("incoming")
                if incomingShares == .withdrawn && sent.contains("incomingMount") {
                    return .init(status: 200, body: Data(#"{"value":[]}"#.utf8))
                }
                let kind = incomingShares == .folder ? "folder" : "file"
                let recipient = incomingShares == .differentRecipient ? fileNode : account
                let identity = #"{"user":{"id":"\#(shareOwner)","@libre.graph.userType":"Member"}}"#
                let body = """
                    {"value":[{"id":"generated-grant-item","name":"Shared Report","@UI.Hidden":\(incomingShares == .hidden),
                      "eTag":"\\"shared\\"","\(kind)":{},"createdBy":\(identity),"remoteItem":{"id":"\(shareResource)",
                      "name":"Shared Report","eTag":"\\"shared\\"","\(kind)":{},"size":12,
                      "parentReference":{"driveId":"storage-users-1$\(shareOwner)","driveType":"personal"},
                      "permissions":[{"id":"generated-permission","roles":["b1e2218d-eef8-4d4c-b82d-0f1a1b48f3b5"],
                      "grantedToV2":{"user":{"id":"\(recipient)"}},"invitation":{"invitedBy":\(identity)}}]}}]}
                    """
                return .init(status: 200, body: Data(body.utf8))
            case ("PROPFIND", let target, "0") where incomingShares != nil && [shareMount, shareMount + "/"].contains(target):
                guard statuses == [207], limit == 16 << 10,
                      request.httpBody.flatMap({ String(data: $0, encoding: .utf8) })?.contains("<oc:privatelink/>") == true
                else { throw WebDAVFailure.unexpectedReply }
                sent.append("incomingMount")
                let identity = incomingShares == .replacedMount ? driveID + "!" + fileNode : shareResource
                let service = incomingShares == .foreignLink ? "https://foreign.example/office" : installation
                let type = incomingShares == .folder ? "<d:resourcetype><d:collection/></d:resourcetype>" : "<d:resourcetype/>"
                return .init(status: 207, body: envelope(row(target, properties: """
                    \(type)<o:fileid>\(identity)</o:fileid><o:id>\(identity)</o:id><o:permissions>S</o:permissions>
                    <d:getetag>"shared"</d:getetag><d:getcontentlength>12</d:getcontentlength>
                    <o:privatelink>\(service)/f/\(shareResource)</o:privatelink>
                    """)))
            case ("GET", "/office/graph/v1.0/me/drives", nil) where projects != nil:
                sent.append("projects")
                catalogReads += 1
                let present = !(projects == .withdrawn && catalogReads > 1 || projects == .withdrawnAfterListing && catalogReads > 2
                    || projectDownload == .withdrawnAfterBody && sentProjectLargeBody || projectWithdrawn
                    || projectFolderTab == .withdrawnAfterChildListing && listedProjectChild
                    || projectLink == .withdrawnAfterLink && sent.contains("projectFileLink")
                    || projectNameSearch == .withdrawnAfterReport && sent.contains("projectNameReport"))
                let witness = """
                    ,{"id":"\(projectID)","name":"Generated Project","driveType":"project",
                      "root":{"id":"\(projectID)","webDavUrl":"\(origin)\(projectDAV)"}}
                    """
                let other = "storage-users-3$" + account
                let reply = """
                    {"value":[\(driveReply)\(present ? witness : ""),{"id":"\(other)","name":"Foreign Project","driveType":"project",
                     "root":{"id":"\(other)","webDavUrl":"https://other.example/office/dav/spaces/\(other)"}}]}
                    """
                return .init(status: 200, body: Data(reply.utf8))
            case ("PROPFIND", projectDAV, "1") where projects != nil:
                sent.append("projectList")
                let rootID = projects == .replacedRoot ? driveID + "!" + account : projectID + "!" + projectNode
                let child = projectDownload == nil ? projectRow() : projectDownloadFolder()
                return .init(status: 207, body: envelope(downloadFolder(projectDAV, id: rootID) + child))
            case ("REPORT", projectDAV, "infinity") where projectNameSearch != nil:
                let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
                guard body?.contains("<oc:pattern>name:&quot;*Generated*&quot;</oc:pattern>") == true,
                      statuses == [207], limit == 1 << 20 else { throw WebDAVFailure.unexpectedReply }
                sent.append("projectNameReport")
                return .init(status: 207, body: envelope(row(projectFile, properties: """
                    <d:resourcetype/><d:getcontentlength>\(note.count)</d:getcontentlength>
                    <o:fileid>\(projectID)!\(fileNode)</o:fileid><o:name>Generated.txt</o:name>
                    """)), contentRange: "rows 0-0/1")
            case ("PROPFIND", let subject, "0") where projectNameSearch != nil
                && [projectDAV, String(projectDAV.dropLast())].contains(subject):
                let replaced = projectNameSearch == .rootReplacedAfterReport && sent.contains("projectNameReport")
                return .init(status: 207, body: envelope(downloadFolder(projectDAV, id: replaced ? driveID + "!" + account : projectID + "!" + projectNode)))
            case ("PROPFIND", let subject, "0") where projectLink != nil
                && [projectDAV, String(projectDAV.dropLast()), projectFile].contains(subject):
                let file = subject == projectFile
                let requestLink = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }?.contains("<oc:privatelink/>") == true
                let replaced = projectLink == .replacedRootAfterLink && sent.contains("projectFileLink")
                let binding = replaced ? driveID + "!" + account : projectID + "!" + (file ? fileNode : projectNode)
                var row = file ? projectRow() : downloadFolder(projectDAV, id: binding)
                if requestLink {
                    sent.append(file ? "projectFileLink" : "projectFolderLink")
                    guard statuses == [207], limit == 16 << 10 else { throw WebDAVFailure.unexpectedReply }
                    row = row.replacingOccurrences(of: "</d:prop>", with: "<o:privatelink>\(installation)/f/\(binding)</o:privatelink></d:prop>")
                    if file, projectLink == .permissionWithdrawn {
                        row = row.replacingOccurrences(of: "<o:permissions>R</o:permissions>", with: "<o:permissions>X</o:permissions>")
                    }
                } else { sent.append("projectRoot") }
                return .init(status: 207, body: envelope(row))
            case ("PROPFIND", let root, "0") where projectDownload != nil && [projectDAV, String(projectDAV.dropLast())].contains(root):
                sent.append("projectRoot")
                let replaced = finishedProjectReview && projectDownload == .replacedRootAfterReview
                let binding = replaced ? driveID + "!" + account : projectID + "!" + projectNode
                return .init(status: 207, body: envelope(downloadFolder(projectDAV, id: binding)))
            case ("PROPFIND", let folder, let depth) where projectDownload != nil && depth != nil
              && [projectFolder, String(projectFolder.dropLast())].contains(folder):
                sent.append("projectDownloadFolder")
                if depth == "1" { listedProjectChild = true }
                let replaced = projectFolderTab == .replacedChild && listedProjectChild && depth == "0"
                let subject = replaced ? downloadFolder(projectFolder, id: projectID + "!\(fileNode)") : projectDownloadFolder()
                return .init(status: 207, body: envelope(subject + (depth == "1" ? projectDownloadFile() : "")))
            case ("PROPFIND", projectLargeFile, "0") where projectDownload != nil:
                sent.append("projectLargeMetadata")
                return .init(status: 207, body: envelope(projectDownloadFile()))
            case ("GET", projectLargeFile, nil) where projectDownload != nil:
                sent.append("projectLargeBody")
                sentProjectLargeBody = true
                guard request.value(forHTTPHeaderField: "If-Match") == "\"project-copy\"", statuses == [200],
                      limit == projectLargeBytes else { throw WebDAVFailure.changed }
                return .init(status: 200, body: Data(repeating: 0x74, count: projectLargeBytes), etag: "\"project-copy\"")
            case ("PROPFIND", projectFile, "0") where projects != nil:
                sent.append("projectInspect")
                return .init(status: 207, body: envelope(projectRow()))
            case ("GET", projectFile, nil) where projects != nil:
                sent.append("projectBody")
                guard request.value(forHTTPHeaderField: "If-Match") == "\"checked\"", statuses == [200], limit == note.count
                else { throw WebDAVFailure.changed }
                if projects == .awaitingProvider { return .init(status: 425) }
                return .init(status: 200, body: note, etag: "\"checked\"")
            case ("PROPFIND", space, "0") where trash != nil:
                sent.append("trashRoot")
                trashRootReads += 1
                var id = trash == .project ? projectID + "!" + projectNode : driveID + "!" + account
                if trash == .laterRoot && trashRootReads == 2 { id = projectID + "!" + projectNode }
                return .init(status: 207, body: envelope(downloadFolder(space, id: id)))
            case ("PROPFIND", trashPath, "1") where trash != nil:
                sent.append("trash")
                trashReads += 1
                guard request.httpBody.flatMap({ String(data: $0, encoding: .utf8) })?.contains("<oc:trashbin-delete-datetime/>") == true,
                      statuses == [207], limit <= 4 << 20 else { throw WebDAVFailure.unexpectedReply }
                if trash == .unavailable { return .init(status: 403) }
                let leaf = "75cb0ca5-f0cc-47b1-a8ba-b428b4da03a4"
                let root = row(trashPath, properties: "<d:resourcetype><d:collection/></d:resourcetype>")
                let otherTrash = canonicalDAV.replacingOccurrences(of: "/dav/spaces/", with: "/dav/spaces/trash-bin/")
                    .replacingOccurrences(of: account, with: projectNode)
                let former = formerFolder == .changedTrash && trashReads == 3 ? "Changed" : "Reports"
                let properties = """
                    <d:resourcetype/><d:getcontentlength>12</d:getcontentlength>
                    <o:trashbin-original-filename>Deleted Note.txt</o:trashbin-original-filename>
                    <o:trashbin-original-location>\(former)/Deleted Note.txt</o:trashbin-original-location>
                    <o:trashbin-delete-datetime>Fri, 27 Nov 2026 01:42:10 +0000</o:trashbin-delete-datetime>
                    """
                let child = row((trash == .foreignRow ? otherTrash : trashPath) + leaf, properties: properties)
                let unknown = row(trashPath + "unrecognized", properties: properties)
                return .init(status: 207, body: envelope(root + (trash == .empty ? "" : child) + (trash == .partial ? unknown : "")))
            case ("PROPFIND", selectedFolderPath, let depth) where formerFolder != nil && (depth == "0" || depth == "1"):
                sent.append(depth == "0" ? "formerParentCheck" : "formerParentList")
                if depth == "0" { formerParentReads += 1 }
                let id = formerFolder == .changedParent && formerParentReads == 2 ? driveID + "!" + fileNode : reportsID
                let subject = downloadFolder(selectedFolderPath, id: id)
                let verified = formerFolder == .sharedParent ? subject.replacingOccurrences(of: "RDNVCKZP", with: "RDNVCKZPS") : subject
                return .init(status: 207, body: envelope(verified))
            case ("PROPFIND", canonicalDAV, "1") where nestedCreation != nil:
                sent.append("nestedListRoot")
                return .init(status: 207, body: envelope(downloadFolder(canonicalDAV, id: driveID + "!" + account)
                    + downloadFolder(selectedFolderPath, id: reportsID)))
            case ("PROPFIND", canonicalDAV, "0") where nestedCreation != nil:
                sent.append("nestedInspectRoot")
                nestedRootReads += 1
                let changedRoot = nestedReview == .changedRoot || nestedCreation == .changedRoot && nestedRootReads == 2
                let id = changedRoot ? childID : driveID + "!" + account
                return .init(status: 207, body: envelope(downloadFolder(canonicalDAV, id: id)))
            case ("PROPFIND", selectedFolderPath, let depth) where nestedCreation != nil && (depth == "0" || depth == "1"):
                sent.append("nestedInspectParent")
                let replaced = nestedReview == .replacedParent || nestedReview == .replacedParentAfterRead && reviewedNestedChild
                    || nestedCreation == .changedAfterSubmit && submittedFolder
                let id = replaced ? driveID + "!" + fileNode : reportsID
                let subject = downloadFolder(selectedFolderPath, id: id)
                let checked = nestedCreation == .noPermission ? subject.replacingOccurrences(of: "RDNVCKZP", with: "RDNVCZP") : subject
                return .init(status: 207, body: envelope(checked))
            case ("MKCOL", nestedFolder, nil) where nestedCreation != nil:
                guard !submittedFolder, request.httpBody == nil, request.value(forHTTPHeaderField: "If-None-Match") == "*",
                      statuses.isEmpty, limit == 0 else { throw WebDAVFailure.unexpectedReply }
                sent.append("nestedMKCOL")
                submittedFolder = true
                return .init(status: nestedCreation == .lost || nestedCreation == .openCloudLost ? 503
                    : nestedCreation == .lateOccupant ? 405 : 201)
            case ("PROPFIND", let path, let depth) where nestedCreation != nil
                && (path == nestedFolder || path == nestedFolder + "/") && (depth == "0" || depth == "1"):
                sent.append("nestedReadback")
                guard submittedFolder, nestedReview != .nameVacant else { return .init(status: 404) }
                if nestedReview != nil { reviewedNestedChild = true }
                if nestedReview == .fileVisible {
                    return .init(status: 207, body: envelope(row(nestedFolder, properties: """
                        <d:resourcetype/><d:getetag>"checked"</d:getetag><d:getcontentlength>1</d:getcontentlength>
                        <o:fileid>\(childID)</o:fileid><o:id>\(childID)</o:id><o:permissions>R</o:permissions>
                        """)))
                }
                let id = nestedReview == .ancestorAsChild ? reportsID : childID
                return .init(status: 207, body: envelope(downloadFolder(nestedFolder + "/", id: id)))
            case ("PROPFIND", canonicalDAV, "1") where folderCreation != nil:
                sent.append("createList")
                return .init(status: 207, body: envelope(downloadFolder(canonicalDAV, id: driveID + "!" + account)))
            case ("PROPFIND", canonicalDAV, "0") where folderCreation != nil:
                sent.append("createRoot")
                createRootReads += 1
                let id = folderCreation == .changedParent && createRootReads == 2 ? childID : driveID + "!" + account
                return .init(status: 207, body: envelope(downloadFolder(canonicalDAV, id: id)))
            case ("PROPFIND", newFolder, "0") where folderCreation != nil:
                sent.append("createSlot")
                guard submittedFolder else { return .init(status: 404) }
                return .init(status: 207, body: envelope(downloadFolder(newFolder, id: childID)))
            case ("MKCOL", newFolder, nil) where folderCreation != nil:
                guard !submittedFolder, request.httpBody == nil, request.value(forHTTPHeaderField: "If-None-Match") == "*",
                      statuses.isEmpty, limit == 0 else { throw WebDAVFailure.unexpectedReply }
                sent.append("mkcol")
                submittedFolder = true
                if folderCreation == .lost { return .init(status: 503) }
                if folderCreation == .occupied { return .init(status: 405) }
                let returned = folderCreation == .wrongReturnedID ? driveID + "!" + account : nil
                return .init(status: 201, createdFileID: returned)
            case ("PROPFIND", newFolder + "/", "1") where folderCreation != nil:
                guard submittedFolder else { throw WebDAVFailure.unexpectedReply }
                sent.append("createResult")
                let id = folderCreation == .otherSpace ? "other-space!" + projectNode : childID
                let child = downloadFolder(newFolder + "/", id: id)
                let extra = folderCreation == .nonempty ? downloadFolder(newFolder + "/Other/", id: driveID + "!" + projectNode) : ""
                return .init(status: 207, body: envelope(child + extra))
            case ("PROPFIND", canonicalDAV, "1") where folderTab != nil:
                sent.append("tabSource")
                return .init(status: 207, body: envelope(downloadFolder(canonicalDAV, id: driveID + "!" + account)
                    + downloadFolder(selectedFolderPath, id: folderTab == .foreignSelected ? projectID + "!" + projectNode : reportsID)))
            case ("PROPFIND", canonicalDAV, "0") where folderTab != nil:
                sent.append("tabRoot")
                tabRootReads += 1
                let id = folderTab == .changedRoot && tabRootReads == 2 ? childID : driveID + "!" + account
                return .init(status: 207, body: envelope(downloadFolder(canonicalDAV, id: id)))
            case ("PROPFIND", selectedFolderPath, "1") where folderTab != nil:
                sent.append("tabChild")
                let id = driveID + "!" + fileNode
                let member = row(selectedFolderPath + fileName, properties: """
                    <d:resourcetype/><d:getetag>"checked"</d:getetag><d:getcontentlength>\(note.count)</d:getcontentlength>
                    <o:permissions>R</o:permissions><o:fileid>\(id)</o:fileid><o:id>\(id)</o:id>
                    """)
                return .init(status: 207, body: envelope(downloadFolder(selectedFolderPath, id: reportsID)
                    + (nestedOriginalSave == nil ? member : nestedOriginalRow(selectedFilePath))))
            case ("PROPFIND", selectedFolderPath, "0") where folderTab != nil:
                sent.append("tabInspect")
                let changed = folderTab == .changedChild || nestedOriginalSave == .staleParent && nestedOriginalSaveStarted
                return .init(status: 207, body: envelope(downloadFolder(selectedFolderPath, id: changed ? childID : reportsID)))
            case ("PROPFIND", selectedFolderPath + fileName.replacingOccurrences(of: "+", with: "%2B"), "0") where openCloudSharing != nil:
                sent.append("sharingFile")
                let id = driveID + "!" + fileNode
                let tag = openCloudSharing == .changedFile && sent.contains("sharingLeaf") ? "replaced" : "checked"
                return .init(status: 207, body: envelope(row(path, properties: """
                    <d:resourcetype/><d:getetag>"\(tag)"</d:getetag><d:getcontentlength>\(note.count)</d:getcontentlength>
                    <o:permissions>R</o:permissions><o:fileid>\(id)</o:fileid><o:id>\(id)</o:id>
                    """)))
            case ("PROPFIND", canonicalDAV, "1"):
                sent.append("list")
                try await onListing?()
                if folderMembership != nil {
                    return .init(status: 207, body: envelope(downloadFolder(canonicalDAV, id: driveID + "!" + account)
                        + downloadFolder(selectedFolderPath, id: driveID + "!82159ab4-9b1c-4bbb-a6e1-6905bdb8a9df")))
                }
                return .init(status: 207, body: listing(includeParent: true))
            case ("PROPFIND", canonicalDAV, "0") where folderMembership != nil:
                sent.append("downloadRoot")
                return .init(status: 207, body: envelope(downloadFolder(canonicalDAV, id: driveID + "!" + account)))
            case ("PROPFIND", canonicalDAV, "0") where personalSearch != nil:
                sent.append("searchRoot")
                searchRootReads += 1
                let rootID = personalSearch == .rootChanged && searchRootReads == 2 ? reportsID : driveID + "!" + account
                return .init(status: 207, body: envelope(downloadFolder(canonicalDAV, id: rootID)))
            case ("REPORT", canonicalDAV, "infinity") where personalSearch != nil:
                let text = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
                guard text?.contains("<oc:pattern>name:&quot;*Hello*&quot;</oc:pattern>") == true,
                      text?.contains("content:") == false, statuses == [207], limit == 1 << 20 else { throw WebDAVFailure.unexpectedReply }
                sent.append("nameReport")
                reportedNames = true
                if personalSearch == .empty { return .init(status: 207, body: envelope("")) }
                let address = personalSearch == .foreignPath ? projectFile : filePath
                let id = (personalSearch == .foreignID ? projectID : driveID) + "!" + fileNode
                let name = personalSearch == .invalidName ? "Wrong.txt" : fileName
                let total = personalSearch == .partial ? 15 : 1
                return .init(status: 207, body: envelope(row(address, properties: """
                    <d:resourcetype/><d:getcontentlength>\(note.count)</d:getcontentlength><d:getetag/>
                    <o:name>\(name)</o:name><o:fileid>\(id)</o:fileid>
                    """)), contentRange: "rows 0-0/\(total)")
            case ("PROPFIND", let subject, "0") where browserLink != nil && [canonicalDAV, filePath].contains(subject):
                let folder = subject == canonicalDAV
                let id = driveID + "!" + (folder ? account : fileNode)
                let type = folder ? "<d:resourcetype><d:collection/></d:resourcetype>" : "<d:resourcetype/>"
                let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
                if folder, body?.contains("<oc:privatelink/>") != true {
                    sent.append("linkParent")
                    linkParentReads += 1
                    let bound = browserLink == .changedParent && linkParentReads == 2 ? childID : id
                    return .init(status: 207, body: envelope(downloadFolder(subject, id: bound)))
                }
                guard body?.contains("<oc:privatelink/>") == true, limit == 16 << 10, statuses == [207],
                      request.value(forHTTPHeaderField: "Cache-Control") == "no-cache, no-store" else {
                    throw WebDAVFailure.unexpectedReply
                }
                sent.append(folder ? "folderLink" : "fileLink")
                let routeID = browserLink == .wrongIdentity ? reportsID : id
                let linkOrigin = browserLink == .foreignOrigin ? "https://other.example/office" : installation
                let query = browserLink == .query ? "?token=generated" : ""
                let link = browserLink == .missing ? "" : "<o:privatelink>\(linkOrigin)/f/\(routeID)\(query)</o:privatelink>"
                let tag = browserLink == .changedFile ? "replaced" : "checked"
                return .init(status: 207, body: envelope(row(subject, properties: """
                    \(type)<o:fileid>\(id)</o:fileid><o:id>\(id)</o:id>\(link)
                    <d:getetag>"\(tag)"</d:getetag><d:getcontentlength>\(note.count)</d:getcontentlength>
                    """)))
            case ("PROPFIND", canonicalDAV, "0"):
                sent.append("versionRoot")
                let id = changedVersionRoot ? projectID + "!" + projectNode : driveID + "!" + account
                return .init(status: 207, body: envelope(downloadFolder(canonicalDAV, id: id)))
            case ("PROPFIND", selectedFolderPath, "1") where folderMembership != nil:
                sent.append("downloadFolder")
                let fileID = (folderMembership == .foreignSpace ? "other-space" : driveID) + "!" + fileNode
                let instance = folderMembership == .inconsistentID ? "other-space!" + fileNode : fileID
                let permissions = folderMembership == .restricted ? "RX" : "R"
                let member = row(selectedFolderPath + "Report.txt", properties: """
                    <d:resourcetype/><d:getetag>"checked"</d:getetag><d:getcontentlength>\(note.count)</d:getcontentlength>
                    <o:permissions>\(permissions)</o:permissions><o:fileid>\(fileID)</o:fileid><o:id>\(instance)</o:id>
                    """)
                return .init(status: 207, body: envelope(downloadFolder(selectedFolderPath, id: driveID
                    + "!82159ab4-9b1c-4bbb-a6e1-6905bdb8a9df") + member))
            case ("PROPFIND", extended, "1") where drive == .remoteDAV:
                sent.append("list")
                return .init(status: 207, body: listing(includeParent: true, remoteDAV: true))
            case ("PROPFIND", filePath, "0"):
                sent.append("inspect")
                return .init(status: 207, body: listing(includeParent: false))
            case ("PROPFIND", versionRoot + "/v/", "1"):
                sent.append("versions")
                versionReports += 1
                guard request.httpBody.flatMap({ String(data: $0, encoding: .utf8) })?.contains("<d:getlastmodified/>") == true else {
                    throw WebDAVFailure.unexpectedReply
                }
                let selectedPath = versions == .foreignRevision ? versionRoot + "/v/"
                    + versionKey.replacingOccurrences(of: fileNode, with: account) : versionPath
                let tag = versions == .changeDuringRead && versionReports == 3 ? "replaced" : "prior"
                let collection = row(versionRoot, properties: "<d:resourcetype><d:collection/></d:resourcetype>")
                let prior = row(selectedPath, properties: """
                    <d:resourcetype/><d:getetag>"\(tag)"</d:getetag><d:getcontentlength>\(priorNote.count)</d:getcontentlength>
                    <d:getlastmodified>Fri, 30 Aug 2024 10:00:00 GMT</d:getlastmodified>
                    """)
                return .init(status: 207, body: envelope(collection + prior))
            case ("GET", versionPath, nil):
                sent.append("versionBody")
                guard request.value(forHTTPHeaderField: "If-Match") == "\"prior\"", statuses == [200],
                      limit == priorNote.count else { throw WebDAVFailure.changed }
                return .init(status: 200, body: priorNote, etag: "\"prior\"")
            case ("GET", filePath, nil):
                sent.append("body")
                guard request.value(forHTTPHeaderField: "If-Match") == "\"checked\"", statuses == [200],
                      limit == note.count else { throw WebDAVFailure.changed }
                return .init(status: 200, body: note, etag: "\"checked\"")
            default:
                Issue.record("An unexpected ownCloud request was made.")
                throw WebDAVFailure.unexpectedReply
            }
        }

        private var driveReply: String {
            let type = drive == .project ? "project" : "personal"
            let owner = drive == .differentOwner ? "other-account" : account
            let advertisedID = drive == .differentOwnedSpace ? "storage-users-2$" + account : driveID
            let address = switch drive {
            case .foreignHost: "https://foreign.example" + canonicalDAV
            case .outsideInstallation: origin + "/elsewhere/dav/spaces/" + driveID
            case .otherSpace: installation + "/dav/spaces/wrong"
            case .remoteDAV: installation + "/remote.php/dav/spaces/" + driveID
            default: installation + "/dav/spaces/" + advertisedID
            }
            let deleted = drive == .deleted ? #","deleted":{"state":"trashed"}"# : ""
            return """
                {"id":"\(advertisedID)","driveType":"\(type)","owner":{"user":{"id":"\(owner)"}},
                 "root":{"id":"\(advertisedID)","webDavUrl":"\(address)"\(deleted)}}
                """
        }

        private func nestedOriginalRow(_ path: String, addressed: Bool = false) -> String {
            let id = driveID + "!" + fileNode
            let lock = addressed ? "<d:lockdiscovery>\(nestedOriginalLocked ? nestedActiveLock(includingDepth: false) : "")</d:lockdiscovery>" : ""
            return row(path, properties: """
                <d:resourcetype/><d:getetag>\(nestedOriginalTag)</d:getetag><d:getcontentlength>\(nestedOriginalBytes.count)</d:getcontentlength>
                <o:permissions>RW</o:permissions><o:fileid>\(id)</o:fileid><o:id>\(id)</o:id>\(lock)
                """)
        }

        private func nestedLockDiscovery(includingDepth: Bool) -> String {
            "<d:lockdiscovery>\(nestedActiveLock(includingDepth: includingDepth))</d:lockdiscovery>"
        }

        private func nestedActiveLock(includingDepth: Bool) -> String {
            """
            <d:activelock><d:lockscope><d:exclusive/></d:lockscope><d:locktype><d:write/></d:locktype>
            \(includingDepth ? "<d:depth>0</d:depth>" : "")<d:timeout>Second-30</d:timeout>
            <d:locktoken><d:href>\(nestedOriginalToken)</d:href></d:locktoken></d:activelock>
            """
        }

        private func row(_ path: String, properties: String) -> String {
            """
                <d:response><d:href>\(path)</d:href><d:propstat><d:prop>\(properties)</d:prop>
                <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
                """
        }

        private func envelope(_ rows: String) -> Data {
            Data((#"<d:multistatus xmlns:d="DAV:" xmlns:o="http://owncloud.org/ns">"# + rows + "</d:multistatus>").utf8)
        }

        private func downloadFolder(_ path: String, id: String) -> String {
            row(path, properties: """
                <d:resourcetype><d:collection/></d:resourcetype><o:permissions>RDNVCKZP</o:permissions>
                <o:fileid>\(id)</o:fileid><o:id>\(id)</o:id>
                """)
        }

        private func projectRow() -> String {
            let id = projectID + "!" + fileNode
            return row(projectFile, properties: """
                <d:resourcetype/><d:getetag>"checked"</d:getetag><d:getcontentlength>\(note.count)</d:getcontentlength>
                <o:fileid>\(id)</o:fileid><o:id>\(id)</o:id><o:permissions>R</o:permissions>
                """)
        }

        private func projectDownloadFolder() -> String {
            let id = projectID + "!75cb0ca5-f0cc-47b1-a8ba-b428b4da03a4"
            let folder = downloadFolder(projectFolder, id: id)
            return projectDownload == .missingPermission ? folder.replacingOccurrences(of: "RDNVCKZP", with: "DNVCKZP") : folder
        }

        private func projectDownloadFile() -> String {
            let id = (projectDownload == .foreignMember ? driveID : projectID) + "!" + fileNode
            return row(projectLargeFile, properties: """
                <d:resourcetype/><d:getetag>"project-copy"</d:getetag><d:getcontentlength>\(projectLargeBytes)</d:getcontentlength>
                <o:fileid>\(id)</o:fileid><o:id>\(id)</o:id><o:permissions>R</o:permissions>
                """)
        }

        private func listing(includeParent: Bool, remoteDAV: Bool = false) -> Data {
            let rootID = browserLink == nil && personalSearch == nil ? driveID : driveID + "!" + account
            let parent = row(canonicalDAV, properties: """
                <d:resourcetype><d:collection/></d:resourcetype><o:permissions>RDNVCKZP</o:permissions>
                <o:fileid>\(rootID)</o:fileid><o:id>\(rootID)</o:id>
                """)
            let shownNode = personalSearch == .staleItem && reportedNames ? projectNode : fileNode
            let fileID = (versions == .foreignFile ? "other-space" : driveID) + "!" + shownNode
            let file = row(filePath, properties: """
                <d:resourcetype/><d:getetag>"checked"</d:getetag><d:getcontentlength>\(note.count)</d:getcontentlength>
                <o:fileid>\(fileID)</o:fileid><o:id>\(fileID)</o:id><o:favorite>0</o:favorite><o:permissions>R</o:permissions>
                """)
            let rows = (includeParent ? parent : "") + file
            return envelope(remoteDAV ? rows.replacingOccurrences(of: "/office/dav/", with: "/office/remote.php/dav/") : rows)
        }
    }
}
