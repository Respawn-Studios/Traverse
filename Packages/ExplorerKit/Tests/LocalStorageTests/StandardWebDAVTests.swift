import CoreGraphics
import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
import Foundation
@_spi(ApplicationOwnership) @testable import LocalStorage
import Testing

struct StandardWebDAVTests {
    enum Readback: CaseIterable, Sendable { case exact, weakTag, changed, redirect }
    enum StagedRead: CaseIterable, Sendable {
        case exact, cells, aboveGroupLimit, aboveSingleLimit, weak, stale, changedAfterBody, changedPrincipal, occupied, stopped

        var length: Int {
            switch self {
            case .aboveGroupLimit: (64 << 20) + 43
            case .aboveSingleLimit: (256 << 20) + 1
            default: (17 << 20) + 43
            }
        }
    }
    enum FolderRead: CaseIterable, Sendable {
        case buffered, staged, weak, lateMember, changedPrincipal, occupied, stopped, nameCollision, replacedParent
    }
    enum FolderTab: CaseIterable, Sendable { case exact, tagChangedAfterListing, changedPrincipal, selectionStopped }
    enum Quota: CaseIterable, Sendable { case exact, unavailable, wrongCollection }

    @Test(arguments: [WebDAVProvider.standard, .synology])
    func connectionTestChecksOnlyTheCollectionAndLeavesTheSessionUnused(_ provider: WebDAVProvider) async throws {
        let address = provider == .synology ? "https://nas.example.test:5006/fixture/" : "https://storage.example.test/fixture/"
        let endpoint = try WebDAVServer(address: address)
        let wire = ConnectionTestFixture(address: address)
        let session = WebDAVSession(http: wire)
        await #expect(throws: WebDAVFailure.signInRequired) {
            try await session.testConnection(to: endpoint, provider: provider, username: "test-user", secret: "rejected")
        }
        try await session.testConnection(to: endpoint, provider: provider, username: "test-user", secret: "generated-key")
        let page = try await session.connectStandard(to: endpoint, username: "test-user", appCredential: "generated-key", provider: provider)
        #expect(page.items.isEmpty && page.serverChanges == .readOnly && page.folder.provider == provider)
        await #expect(throws: WebDAVFailure.changed) {
            try await session.testConnection(to: endpoint, provider: provider, username: "test-user", secret: "generated-key")
        }
        #expect(await wire.depths == ["0", "0", "1"])
        await session.disconnect()
    }

    @Test(arguments: Quota.allCases)
    func standardDAVReportsOnlyTheCurrentCollectionsQuota(_ mode: Quota) async throws {
        let wire = QuotaFixture(mode)
        let session = WebDAVSession(http: wire)
        let root = try WebDAVServer(address: "https://storage.example.test/fixture/")
        let page = try await session.connectStandard(to: root, username: "test-user", appCredential: "generated-key")
        #expect(page.canCheckStorage && page.serverChanges == .readOnly)
        switch mode {
        case .exact:
            let report = try await session.checkStorage(in: page)
            #expect(report.available == .bytes(1_048_576) && report.usedBytes == 393_216)
        case .unavailable:
            let report = try await session.checkStorage(in: page)
            #expect(report.available == .unknown && report.usedBytes == nil)
        case .wrongCollection:
            await #expect(throws: WebDAVFailure.self) { try await session.checkStorage(in: page) }
        }
        _ = try await session.list(page.folder)
        await #expect(throws: WebDAVFailure.changed) { try await session.checkStorage(in: page) }
        #expect(await wire.queries == 1)
        await session.disconnect()
    }

    @Test(arguments: StagedRead.allCases)
    func largeStandardDAVDownloadKeepsTheCheckedRepresentationAndLocalUndo(_ mode: StagedRead) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = root.appendingPathComponent("History"), staging = root.appendingPathComponent("Profile")
        try await PrivateStateDirectory(directory: staging).prepare()
        let target = root.appendingPathComponent("New Data.bin")
        let engine = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let wire = StagedFixture(mode)
        let session = WebDAVSession(http: wire)
        let path = mode == .cells ? "/fixture/dav/" : "/fixture/"
        let server = try WebDAVServer(address: "https://webdav.example.test" + path)
        let provider: WebDAVProvider = mode == .cells ? .pydioCells : .standard
        let page = try await session.connectStandard(to: server, username: "generated", appCredential: "generated-key",
            observingAccount: mode == .changedPrincipal, provider: provider)
        let item = try #require(page.items.first)
        let admitted = mode != .weak && mode != .aboveSingleLimit
        #expect(item.resource?.fileID == nil && item.canDownload == admitted && !page.canCreateFolder)
        #expect(page.reconnectIdentity.canReopenSameAccount == (mode == .changedPrincipal))
        let occupied = Data("Keep the existing local file".utf8)
        if mode == .occupied { try occupied.write(to: target, options: .withoutOverwriting) }
        func prepare() async throws -> ReceivedFilePlan {
            try await session.prepareDownload(item, in: page, to: target, using: engine, chosenCloudRoots: [], retaining: true,
                stagingIn: staging)
        }
        switch mode {
        case .exact, .cells, .aboveGroupLimit:
            let plan = try await prepare()
            let result = await engine.performReceivedFile(plan)
            #expect(result.result.disposition == .succeeded)
            #expect(try Data(contentsOf: target, options: .mappedIfSafe) == Data(repeating: 0x38, count: mode.length))
            #expect(try target.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
            let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
            let undone = await cold.undo(recordID: try #require(result.recordID))
            #expect(undone.result.disposition == .succeeded)
        case .weak, .aboveSingleLimit: await #expect(throws: WebDAVFailure.unsupportedFile) { try await prepare() }
        case .stale, .changedAfterBody: await #expect(throws: WebDAVFailure.changed) { try await prepare() }
        case .changedPrincipal: await #expect(throws: WebDAVFailure.reconnectAccountChanged) { try await prepare() }
        case .occupied: await #expect(throws: FileOperationFailure.self) { try await prepare() }
        case .stopped: await #expect(throws: CancellationError.self) { try await prepare() }
        }
        let sentBody = [.exact, .cells, .aboveGroupLimit, .changedAfterBody, .changedPrincipal, .stopped].contains(mode)
        #expect(await wire.receives == (sentBody ? 1 : 0))
        if mode == .occupied { #expect(try Data(contentsOf: target) == occupied) }
        else { #expect(!FileManager.default.fileExists(atPath: target.path)) }
        if sentBody || mode == .stale {
            let stage = staging.appendingPathComponent("webdav-download-staging")
            #expect(try FileManager.default.contentsOfDirectory(atPath: stage.path).sorted() == [".record-lock", ".traverse-webdav-download-v1"])
        }
        await session.disconnect()
    }

    @Test(arguments: FolderRead.allCases)
    func standardDAVDownloadsOnlyACompleteCheckedCollection(_ mode: FolderRead) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = root.appendingPathComponent("History"), staging = root.appendingPathComponent("Profile")
        try await PrivateStateDirectory(directory: staging).prepare()
        let receiver = root.appendingPathComponent("Receiver", isDirectory: true)
        try FileManager.default.createDirectory(at: receiver, withIntermediateDirectories: false)
        let output = receiver.appendingPathComponent("Checked Reports", isDirectory: true)
        let engine = RecoverableFileOperations(journalDirectory: history, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let wire = StandardFolderFixture(mode)
        let session = WebDAVSession(http: wire)
        let server = try WebDAVServer(address: "https://webdav.example.test/fixture/")
        let page = try await session.connectStandard(to: server, username: "generated", appCredential: "generated-key",
            observingAccount: mode == .changedPrincipal)
        let selection = try #require(page.items.first)
        #expect(selection.resource?.fileID == nil && page.canDownloadFolder(selection) && !page.canCreateFolder)
        if mode == .weak || mode == .nameCollision {
            await #expect(throws: WebDAVFailure.folderDownloadUnavailable) {
                try await session.inspectFolderDownload(selection, in: page, allowingStaging: true)
            }
            #expect(await wire.reads == 0)
            await session.disconnect()
            return
        }
        if mode == .staged {
            await #expect(throws: WebDAVFailure.downloadStagingUnavailable) {
                try await session.inspectFolderDownload(selection, in: page)
            }
        }
        let reviewed = try await session.inspectFolderDownload(selection, in: page, allowingStaging: true)
        #expect(reviewed.fileCount == 2 && reviewed.folderCount == 2 && reviewed.logicalBytes == Int64(wire.length))
        #expect(await wire.reads == 0)
        if mode == .changedPrincipal { await wire.replacePrincipal() }
        let occupied = output.appendingPathComponent("Keep.txt")
        if mode == .occupied {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
            try Data("Keep this folder".utf8).write(to: occupied, options: .withoutOverwriting)
        }
        let previousParent: FileOperationSelection?
        if mode == .replacedParent {
            previousParent = try await engine.observeLocalFolderDownload(parent: receiver, name: output.lastPathComponent, chosenCloudRoots: [])
            let old = root.appendingPathComponent("Held Receiver", isDirectory: true)
            try FileManager.default.moveItem(at: receiver, to: old)
            try FileManager.default.createDirectory(at: receiver, withIntermediateDirectories: false)
        } else { previousParent = nil }
        func prepare() async throws -> ReceivedDirectoryPlan {
            try await session.prepareFolderDownload(reviewed, in: page, to: output, using: engine,
                chosenCloudRoots: [], retaining: true, observing: previousParent, stagingIn: staging, confirming: { true })
        }
        switch mode {
        case .buffered, .staged:
            let result = await engine.performReceivedDirectory(try await prepare())
            #expect(result.result.disposition == .succeeded)
            let member = output.appendingPathComponent("Quarterly/Results.bin")
            let empty = output.appendingPathComponent("Empty", isDirectory: true)
            let zero = output.appendingPathComponent("Zero.txt")
            #expect(try Data(contentsOf: member) == Data(repeating: 0x6b, count: wire.length))
            #expect(try Data(contentsOf: zero).isEmpty && FileManager.default.contentsOfDirectory(atPath: empty.path).isEmpty)
            for url in [output, member, empty, zero] {
                #expect(try url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
            }
            let cold = RecoverableFileOperations(journalDirectory: history, receivedFolderPublicQuarantinePolicy: .sourceQualification)
            let undone = await cold.undo(recordID: try #require(result.recordID))
            #expect(undone.result.disposition == .succeeded)
        case .lateMember: await #expect(throws: WebDAVFailure.changed) { try await prepare() }
        case .changedPrincipal: await #expect(throws: WebDAVFailure.reconnectAccountChanged) { try await prepare() }
        case .occupied: await #expect(throws: FileOperationFailure.self) { try await prepare() }
        case .replacedParent: await #expect(throws: FileOperationFailure.destinationChanged) { try await prepare() }
        case .stopped: await #expect(throws: CancellationError.self) { try await prepare() }
        case .weak, .nameCollision: Issue.record("These cases should refuse inventory")
        }
        let expectedReads = switch mode {
        case .buffered, .staged, .lateMember: 2
        case .stopped: 1
        default: 0
        }
        #expect(await wire.reads == expectedReads)
        if mode == .occupied { #expect(try Data(contentsOf: occupied) == Data("Keep this folder".utf8)) }
        else { #expect(!FileManager.default.fileExists(atPath: output.path)) }
        if [.staged, .lateMember, .stopped].contains(mode) {
            let stage = staging.appendingPathComponent("webdav-download-staging")
            #expect(try FileManager.default.contentsOfDirectory(atPath: stage.path).sorted() == [".record-lock", ".traverse-webdav-download-v1"])
        }
        await session.disconnect()
    }

    @Test(arguments: FolderTab.allCases)
    func standardDAVFolderTabsRetainOnlyTheCheckedConnectionAndRoute(_ mode: FolderTab) async throws {
        let wire = StandardFolderFixture(.buffered)
        let session = WebDAVSession(http: wire, serverChanges: .qualifiedWrites)
        let server = try WebDAVServer(address: "https://webdav.example.test/fixture/")
        let page = try await session.connectStandard(to: server, username: "generated", appCredential: "generated-key",
            observingAccount: mode == .changedPrincipal)
        let row = try #require(page.items.first)
        #expect(page.canOpenFolderInNewTab(row))
        if mode == .tagChangedAfterListing { await wire.replaceCollectionAfterListing() }
        if mode == .changedPrincipal { await wire.replacePrincipal() }
        switch mode {
        case .exact:
            let opened = try await session.openFolderInNewTab(row, in: page)
            #expect(opened.selectedID == nil && page.permitsFolderTab(opened.page, for: row, selecting: nil))
            #expect(opened.page.folder.connectionID != page.folder.connectionID && opened.page.reconnectIdentity == page.reconnectIdentity)
            #expect(opened.page.folder.name == "Reports" && Set(opened.page.items.map(\.name)) == ["Empty", "Quarterly", "Zero.txt"])
            #expect(!opened.page.canCreateFolder && !opened.page.canCreateFileCopy)
            await session.disconnect()
            let refreshed = try await opened.session.list(opened.page.folder)
            #expect(refreshed.id != opened.page.id && refreshed.folder == opened.page.folder)
            await opened.session.disconnect()
        case .tagChangedAfterListing:
            await #expect(throws: WebDAVFailure.changed) { try await session.openFolderInNewTab(row, in: page) }
        case .changedPrincipal:
            await #expect(throws: WebDAVFailure.reconnectAccountChanged) { try await session.openFolderInNewTab(row, in: page) }
        case .selectionStopped:
            let before = await wire.metadataRequests
            await #expect(throws: WebDAVFailure.changed) {
                try await session.openFolderInNewTab(row, in: page, confirming: { false })
            }
            #expect(await wire.metadataRequests == before)
        }
        #expect(await wire.reads == 0)
        await session.disconnect()
    }

    @Test(arguments: [false, true])
    func cellsConnectionKeepsItsDAVRootAndTokenInTheSession(directWorkspace: Bool) async throws {
        let host = "cells.example.test"
        let installation = try WebDAVServer(address: "https://cells.example.test:8443/team/")
        let path = directWorkspace ? "/team/dav/personal-files/" : "/team/dav/"
        let address = directWorkspace ? try WebDAVServer(address: "https://cells.example.test:8443" + path) : installation
        let collection = try address.pydioCellsCollection()
        #expect(try collection.endpoint([], collection: true).absoluteString == "https://cells.example.test:8443" + path)
        #expect(try collection.pydioCellsCollection() == collection)
        let fixture = Fixture(.exact, contents: Self.textBytes, host: host, port: 8443, base: path, login: "generated")
        let session = WebDAVSession(http: fixture)
        await #expect(throws: WebDAVFailure.invalidAddress) {
            try await session.connectStandard(to: installation, username: "generated", appCredential: "generated-key", provider: .pydioCells)
        }
        let subfolder = try WebDAVServer(address: "https://cells.example.test:8443/team/dav/personal-files/check/")
        await #expect(throws: WebDAVFailure.invalidAddress) {
            try await session.connectStandard(to: subfolder, username: "generated", appCredential: "generated-key", provider: .pydioCells)
        }
        await #expect(throws: WebDAVFailure.standardPrincipalUnavailable) {
            try await session.connectStandard(to: collection, username: "generated", appCredential: "generated-key",
                                              observingAccount: true, provider: .pydioCells)
        }
        #expect(await fixture.requests == 0)
        let page = try await session.connectStandard(to: collection, username: "generated", appCredential: "generated-key", provider: .pydioCells)
        #expect(page.folder.provider == .pydioCells && !page.reconnectIdentity.canReopenSameAccount && !page.canCreateFolder)
        let item = try #require(page.items.first)
        #expect(try await session.readText(item, in: page).encoded == Self.textBytes)
        let vault = WebDAVSavedConnections(backend: GeneratedLoginKeychain())
        await #expect(throws: WebDAVFailure.standardPrincipalUnavailable) { try await session.rememberConnection(in: vault) }
        await #expect(throws: WebDAVFailure.standardPrincipalUnavailable) { try await session.connectSaved(.pydioCells, from: vault) }
        #expect(await fixture.requests == 4)
        await session.disconnect()
    }

    @Test(arguments: [WebDAVProvider.koofr, .hetznerStorageBox, .pCloud, .kDrive, .fastmail])
    func namedCollectionPinsVendorRootAndDoesNotOfferPersistence(_ provider: WebDAVProvider) async throws {
        let isKoofr = provider == .koofr
        let isPCloud = provider == .pCloud
        let isKDrive = provider == .kDrive
        let login = provider == .hetznerStorageBox ? "u12345-sub7" : "test-user@example.test"
        let host = switch provider {
        case .koofr: "app.koofr.net"
        case .pCloud: "ewebdav.pcloud.com"
        case .kDrive: "123456.connect.kdrive.infomaniak.com"
        case .fastmail: "myfiles.fastmail.com"
        default: "u12345-sub7.your-storagebox.de"
        }
        let path = isKoofr ? "/dav/Koofr/" : "/"
        let fixture = Fixture(.exact, contents: Self.textBytes, host: host, port: nil, base: path, login: login)
        let session = WebDAVSession(http: fixture)
        let server = try WebDAVSession.namedWebDAVServer(for: provider, username: login, pCloudRegion: isPCloud ? .europe : nil,
            kDriveID: isKDrive ? "123456" : nil)
        #expect(try server.endpoint([], collection: true).absoluteString == "https://\(host)\(path)")
        let other = try WebDAVServer(address: "https://elsewhere.example.test")
        await #expect(throws: WebDAVFailure.differentServer) {
            try await session.connectStandard(to: other, username: login, appCredential: "generated-key", provider: provider)
        }
        await #expect(throws: WebDAVFailure.standardPrincipalUnavailable) {
            try await session.connectStandard(to: server, username: login, appCredential: "generated-key",
                observingAccount: true, provider: provider)
        }
        await #expect(throws: WebDAVFailure.signInRequired) {
            try await session.connectStandard(to: server, username: "invalid-account/path", appCredential: "generated-key", provider: provider)
        }
        if isPCloud {
            #expect(throws: WebDAVFailure.invalidAddress) { try WebDAVSession.namedWebDAVServer(for: provider, username: login) }
            let us = try WebDAVSession.namedWebDAVServer(for: provider, username: login, pCloudRegion: .unitedStates)
            #expect(try us.endpoint([], collection: true).absoluteString == "https://webdav.pcloud.com/")
            for address in ["https://ewebdav.pcloud.com:8443", "https://ewebdav.pcloud.com/other"] {
                let collection = try WebDAVServer(address: address)
                await #expect(throws: WebDAVFailure.differentServer) {
                    try await session.connectStandard(to: collection, username: login, appCredential: "generated-key", provider: provider)
                }
            }
        }
        if isKDrive {
            for input in ["", "0", "１２３４", "123456@elsewhere.example.test", "123456.7", "123456/", "123456:8443"] {
                #expect(throws: WebDAVFailure.invalidAddress) { try WebDAVSession.kDriveServer(id: input) }
            }
            for address in ["https://\(host):8443", "https://\(host)/other", "https://other.\(host)", "https://\(host).example.test"] {
                let collection = try WebDAVServer(address: address)
                await #expect(throws: WebDAVFailure.differentServer) {
                    try await session.connectStandard(to: collection, username: login, appCredential: "generated-key", provider: provider)
                }
            }
        }
        if provider == .fastmail {
            for address in ["https://\(host):8443", "https://\(host)/other", "https://webdav.fastmail.com/"] {
                let collection = try WebDAVServer(address: address)
                await #expect(throws: WebDAVFailure.differentServer) {
                    try await session.connectStandard(to: collection, username: login, appCredential: "generated-key", provider: provider)
                }
            }
        }
        #expect(await fixture.requests == 0)
        let page = try await session.connectStandard(to: server, username: login, appCredential: "generated-key", provider: provider)
        #expect(page.folder.provider == provider && !page.reconnectIdentity.canReopenSameAccount)
        #expect(!page.canCreateFolder && page.canCheckStorage && !page.canSearchNames)
        let selected = try #require(page.items.first)
        #expect(selected.canDownload && !selected.canBrowseVersions(on: provider))
        let text = try await session.readText(selected, in: page)
        #expect(text.encoded == Self.textBytes)
        let vault = WebDAVSavedConnections(backend: GeneratedLoginKeychain())
        await #expect(throws: WebDAVFailure.standardPrincipalUnavailable) { try await session.rememberConnection(in: vault) }
        await #expect(throws: WebDAVFailure.standardPrincipalUnavailable) { try await session.connectSaved(provider, from: vault) }
        #expect(await fixture.requests == 4)
        await session.disconnect()
    }

    @Test(arguments: Readback.allCases)
    func standardCollectionChecksWitnessesAndKeepsProviderWritesUnavailable(_ readback: Readback) async throws {
        let fixture = Fixture(readback, contents: Self.textBytes)
        let session = WebDAVSession(http: fixture)
        let server = try WebDAVServer(address: "https://storage.example.test:8443/dav/collection/")
        let page = try await session.connectStandard(to: server, username: "test-user", appCredential: "generated-key")
        #expect(page.folder.isRoot && page.folder.provider == .standard)
        #expect(!page.reconnectIdentity.canReopenSameAccount && page.canCheckStorage && !page.canCreateFolder)
        let selected = try #require(page.items.first)
        #expect(selected.name == "A & B.txt" && selected.resource?.fileID == nil)
        #expect(selected.canDownload == (readback != .weakTag))
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = WebDAVFolderHistory(stateDirectory: directory)
        await #expect(throws: WebDAVFailure.folderCreationUnavailable) {
            try await session.createFolder(named: "Refused", in: page, history: history)
        }
        await #expect(throws: WebDAVFailure.changed) {
            try await session.showFavorites(from: page)
        }
        let vault = WebDAVSavedConnections(backend: GeneratedLoginKeychain())
        await #expect(throws: WebDAVFailure.standardPrincipalUnavailable) {
            try await session.rememberConnection(in: vault)
        }
        #expect(await fixture.requests == 1)
        switch readback {
        case .exact:
            let text = try await session.readText(selected, in: page)
            #expect(text.encoded == Self.textBytes)
            #expect(await fixture.requests == 4)
        case .weakTag:
            await #expect(throws: WebDAVFailure.unsupportedFile) { try await session.readText(selected, in: page) }
            #expect(await fixture.requests == 1)
        case .changed:
            await #expect(throws: WebDAVFailure.changed) { try await session.readText(selected, in: page) }
            #expect(await fixture.requests == 2)
        case .redirect:
            await #expect(throws: WebDAVFailure.differentServer) { try await session.readText(selected, in: page) }
            #expect(await fixture.requests == 3)
        }
        await session.disconnect()
    }

    @Test(arguments: [WebDAVProvider.standard, .synology])
    func remembersAndReopensOnlyTheCheckedPrincipalOnTheExactCollection(_ provider: WebDAVProvider) async throws {
        let collection = try WebDAVServer(address: "https://storage.example.test:8443")
        let principal = "<d:href>/principals/account-a/</d:href>"
        let matchingLayout = "<d:href>https://storage.example.test:8443/principals/account-a/</d:href>"
        let vault = WebDAVSavedConnections(backend: GeneratedLoginKeychain())
        let first = PrincipalFixture([.principal(principal), .list, .principal(matchingLayout)])
        let initial = WebDAVSession(http: first)
        let original = try await initial.connectStandard(to: collection, username: "test-user", appCredential: "generated-key",
            observingAccount: true, provider: provider)
        #expect(original.reconnectIdentity.canReopenSameAccount && !original.canCreateFolder)
        try await initial.rememberConnection(in: vault)
        #expect(try await vault.hasSavedConnection(for: provider))
        await initial.disconnect()
        #expect(await first.remaining == 0)

        let second = PrincipalFixture([.principal(matchingLayout), .list, .principal(principal)])
        let reopened = try await WebDAVSession(http: second).connectSaved(provider, from: vault, matching: original.reconnectIdentity)
        #expect(reopened.reconnectIdentity == original.reconnectIdentity && reopened.folder.connectionID != original.folder.connectionID)
        #expect(await second.remaining == 0)

        let changed = "<d:href>/principals/account-b/</d:href>"
        let wrong = PrincipalFixture([.principal(changed)])
        await #expect(throws: WebDAVFailure.savedAccountChanged) {
            try await WebDAVSession(http: wrong).connectSaved(provider, from: vault, matching: original.reconnectIdentity)
        }
        #expect(await wrong.remaining == 0)

        let wrongSlot = PrincipalFixture([])
        let other = WebDAVReconnectIdentity(server: collection, provider: provider, account: String(repeating: "0", count: 64), personalSpace: nil)
        await #expect(throws: WebDAVFailure.reconnectAccountChanged) {
            try await WebDAVSession(http: wrongSlot).connectSaved(provider, from: vault, matching: other)
        }

        let changedDuringListing = PrincipalFixture([.principal(principal), .list, .principal(changed)])
        await #expect(throws: WebDAVFailure.reconnectAccountChanged) {
            try await WebDAVSession(http: changedDuringListing).connectStandard(to: collection, username: "test-user",
                appCredential: "generated-key", matching: original.reconnectIdentity, provider: provider)
        }
        #expect(await changedDuringListing.remaining == 0)
        try await vault.forget(provider)
        #expect(try await !vault.hasSavedConnection(for: provider))
    }

    @Test(arguments: ["", "<d:unauthenticated/>", "<d:href>https://elsewhere.test/principals/account-a/</d:href>",
                      "<d:href>/principals/%2e%2e/account-a/</d:href>", "<d:href>/principals/account-a/?token=generated</d:href>"])
    func anAbsentOrUnsafePrincipalKeepsOrdinaryBrowsingAvailable(_ principal: String) async throws {
        let collection = try WebDAVServer(address: "https://storage.example.test:8443")
        let http = PrincipalFixture([.principal(principal), .list])
        let session = WebDAVSession(http: http)
        let page = try await session.connectStandard(to: collection, username: "test-user", appCredential: "generated-key", observingAccount: true)
        #expect(page.folder.isRoot && !page.reconnectIdentity.canReopenSameAccount)
        let vault = WebDAVSavedConnections(backend: GeneratedLoginKeychain())
        await #expect(throws: WebDAVFailure.standardPrincipalUnavailable) { try await session.rememberConnection(in: vault) }
        #expect(try await !vault.hasSavedConnection(for: .standard))
        #expect(await http.remaining == 0)
    }

    @Test func aPrincipalWithMultipleHrefsRefusesBeforeListing() async throws {
        let collection = try WebDAVServer(address: "https://storage.example.test:8443")
        let http = PrincipalFixture([.principal("<d:href>/principals/a</d:href><d:href>/principals/b</d:href>")])
        await #expect(throws: WebDAVFailure.unexpectedReply) {
            try await WebDAVSession(http: http).connectStandard(to: collection, username: "test-user",
                appCredential: "generated-key", observingAccount: true)
        }
        #expect(await http.remaining == 0)
    }

    @Test(arguments: Readback.allCases)
    func rasterPreviewUsesTheSameCheckedFileRead(_ readback: Readback) async throws {
        let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAQAAAADCAIAAAA7ljmRAAAAD0lEQVR4nGNgcGhAIJwcAKmnCQGuf4SDAAAAAElFTkSuQmCC"))
        let fixture = Fixture(readback, contents: png, extension: "png")
        let session = WebDAVSession(http: fixture)
        let page = try await session.connectStandard(to: WebDAVServer(address: "https://storage.example.test:8443/dav/collection/"),
            username: "test-user", appCredential: "generated-key")
        let selected = try #require(page.items.first)
        #expect(selected.canPreviewImage == (readback != .weakTag))
        switch readback {
        case .exact:
            let result = try await session.readImage(selected, in: page)
            #expect(result.raster.width == 4 && result.raster.height == 3 && result.pdf == nil)
            #expect(await fixture.requests == 4)
        case .weakTag:
            await #expect(throws: ArchiveImagePreviewFailure.self) { try await session.readImage(selected, in: page) }
            #expect(await fixture.requests == 1)
        case .changed:
            await #expect(throws: WebDAVFailure.changed) { try await session.readImage(selected, in: page) }
            #expect(await fixture.requests == 2)
        case .redirect:
            await #expect(throws: WebDAVFailure.differentServer) { try await session.readImage(selected, in: page) }
            #expect(await fixture.requests == 3)
        }
        await session.disconnect()
    }

    @Test func multiplePDFPagesUseOneCheckedDownload() async throws {
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data))
        var bounds = CGRect(x: 0, y: 0, width: 80, height: 60)
        let context = try #require(CGContext(consumer: consumer, mediaBox: &bounds, nil))
        for value in [0.2, 0.6] {
            context.beginPDFPage(nil)
            context.setFillColor(gray: value, alpha: 1)
            context.fill(bounds)
            context.endPDFPage()
        }
        context.closePDF()
        let fixture = Fixture(.exact, contents: data as Data, extension: "pdf")
        let session = WebDAVSession(http: fixture)
        let page = try await session.connectStandard(to: WebDAVServer(address: "https://storage.example.test:8443/dav/collection/"),
            username: "test-user", appCredential: "generated-key")
        let snapshot = try await session.readImage(try #require(page.items.first), in: page)
        let pdf = try #require(snapshot.pdf)
        #expect(pdf.pageCount == 2)
        await session.disconnect()
        let second = try await pdf.renderPage(2)
        #expect(second.pdfPageCount == 2 && second.image.width > second.image.height)
        #expect(await fixture.requests == 4)
    }

    private static let textBytes = Data("Generated WebDAV text.\n".utf8)

    private actor ConnectionTestFixture: WebDAVHTTP {
        let address: String
        private(set) var depths: [String] = []

        init(address: String) { self.address = address }

        func send(_ request: URLRequest, reading statuses: Set<Int>, limit: Int) throws -> WebDAVHTTPResponse {
            #expect(request.url?.absoluteString == address && request.httpMethod == "PROPFIND")
            #expect(statuses == [207])
            depths.append(try #require(request.value(forHTTPHeaderField: "Depth")))
            let allowed = "Basic " + Data("test-user:generated-key".utf8).base64EncodedString()
            guard request.value(forHTTPHeaderField: "Authorization") == allowed else { return .init(status: 401, body: Data()) }
            let xml = """
                <d:multistatus xmlns:d="DAV:"><d:response><d:href>/fixture/</d:href>
                <d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop>
                <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
                """
            return .init(status: 207, body: Data(xml.utf8))
        }
    }

    private actor QuotaFixture: WebDAVHTTP {
        let mode: Quota
        private(set) var queries = 0

        init(_ mode: Quota) { self.mode = mode }

        func send(_ request: URLRequest, reading statuses: Set<Int>, limit: Int) throws -> WebDAVHTTPResponse {
            #expect(request.url?.absoluteString == "https://storage.example.test/fixture/" && request.httpMethod == "PROPFIND")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Basic " + Data("test-user:generated-key".utf8).base64EncodedString())
            #expect(statuses == [207])
            let body = try #require(request.httpBody.flatMap { String(data: $0, encoding: .utf8) })
            #expect(!body.contains("owncloud") && body.contains("<d:resourcetype/>"))
            let isQuota = body.contains("<d:quota-available-bytes/>") && body.contains("<d:quota-used-bytes/>")
            #expect(request.value(forHTTPHeaderField: "Depth") == (isQuota ? "0" : "1"))
            let values: String
            if isQuota {
                queries += 1
                values = mode == .unavailable ? "" : "<d:quota-available-bytes>1048576</d:quota-available-bytes>"
                    + "<d:quota-used-bytes>393216</d:quota-used-bytes>"
            } else { values = "" }
            let path = isQuota && mode == .wrongCollection ? "/fixture/Other/" : "/fixture/"
            let xml = """
                <d:multistatus xmlns:d="DAV:"><d:response><d:href>\(path)</d:href>
                <d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype>\(values)</d:prop>
                <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
                """
            return .init(status: 207, body: Data(xml.utf8))
        }
    }

    private actor StandardFolderFixture: WebDAVHTTP {
        let mode: FolderRead
        let length: Int
        private(set) var reads = 0
        private(set) var metadataRequests = 0
        private var replacedPrincipal = false
        private var changesCollectionAfterListing = false, replacedCollection = false
        private let base = "/fixture/", reports = "/fixture/Reports/"
        private let quarter = "/fixture/Reports/Quarterly/", empty = "/fixture/Reports/Empty/"
        private let file = "/fixture/Reports/Quarterly/Results.bin", zero = "/fixture/Reports/Zero.txt"
        private let tag = "\"content-tag\""

        init(_ mode: FolderRead) {
            self.mode = mode
            length = [.staged, .lateMember, .stopped].contains(mode) ? (17 << 20) + 7 : 55
        }

        func replacePrincipal() { replacedPrincipal = true }
        func replaceCollectionAfterListing() { changesCollectionAfterListing = true }

        func send(_ request: URLRequest, reading statuses: Set<Int>, limit: Int) throws -> WebDAVHTTPResponse {
            #expect(request.url?.host == "webdav.example.test" && request.url?.scheme == "https")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Basic " + Data("generated:generated-key".utf8).base64EncodedString())
            let path = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.percentEncodedPath })
            if request.httpMethod == "GET" {
                try checkMedia(request, path: path, limit: limit)
                #expect(statuses == [200])
                reads += 1
                return .init(status: 200, body: Data(repeating: 0x6b, count: limit), etag: tag)
            }
            #expect(request.httpMethod == "PROPFIND" && statuses == [207])
            metadataRequests += 1
            let body = try #require(request.httpBody.flatMap { String(data: $0, encoding: .utf8) })
            let depth = request.value(forHTTPHeaderField: "Depth")
            var rows: String
            if body.contains("current-user-principal") {
                #expect(depth == "0" && path == base)
                let principal = replacedPrincipal ? "other" : "bound"
                rows = row(base, "<d:current-user-principal><d:href>/principals/\(principal)/</d:href></d:current-user-principal>")
            } else {
                #expect(body.contains("<d:getetag/>") && !body.contains("owncloud"))
                let resourceTag = mode == .weak ? "W/" + tag : tag
                switch (path, depth) {
                case (base, "0"): rows = folder(base)
                case (base, "1"): rows = folder(base) + folder(reports)
                case (reports, "0"): rows = folder(reports)
                case (reports, "1"):
                    rows = folder(reports) + folder(quarter) + folder(empty) + leaf(zero, size: 0, tag: tag)
                    if mode == .lateMember && reads >= 2 { rows += leaf(reports + "New.txt", size: 0, tag: tag) }
                    if changesCollectionAfterListing { replacedCollection = true }
                case (quarter, "0"): rows = folder(quarter)
                case (quarter, "1"):
                    rows = folder(quarter) + leaf(file, size: length, tag: resourceTag)
                    if mode == .nameCollision { rows += leaf(quarter + "results.bin", size: length, tag: tag) }
                case (empty, "1"): rows = folder(empty)
                case (file, "0"): rows = leaf(file, size: length, tag: resourceTag)
                case (zero, "0"): rows = leaf(zero, size: 0, tag: tag)
                default: throw WebDAVFailure.unexpectedReply
                }
            }
            return .init(status: 207, body: Data(("<d:multistatus xmlns:d=\"DAV:\">" + rows + "</d:multistatus>").utf8))
        }

        func receiveFile(_ request: URLRequest, length: Int, etag: String?,
                         consume: @Sendable (Data, Int) async throws -> Void) async throws {
            let path = try #require(request.url?.path)
            try checkMedia(request, path: path, limit: length)
            #expect(path == file && etag == tag && request.value(forHTTPHeaderField: "Cache-Control") == "no-cache, no-store")
            reads += 1
            for offset in stride(from: 0, to: length, by: 64 << 10) {
                try await consume(Data(repeating: 0x6b, count: min(64 << 10, length - offset)), offset)
                if mode == .stopped { throw CancellationError() }
            }
        }

        private func checkMedia(_ request: URLRequest, path: String, limit: Int) throws {
            guard request.httpMethod == "GET", request.url?.host == "webdav.example.test",
                  (path == file && limit == length) || (path == zero && limit == 0),
                  request.value(forHTTPHeaderField: "If-Match") == tag,
                  request.value(forHTTPHeaderField: "Accept-Encoding") == "identity" else { throw WebDAVFailure.changed }
        }

        private func folder(_ path: String) -> String {
            let collectionTag = path == reports ? "<d:getetag>\"folder-\(replacedCollection ? "next" : "before")\"</d:getetag>" : ""
            return row(path, "<d:resourcetype><d:collection/></d:resourcetype>" + collectionTag)
        }

        private func leaf(_ path: String, size: Int, tag: String) -> String {
            row(path, "<d:resourcetype/><d:getcontentlength>\(size)</d:getcontentlength><d:getetag>\(tag)</d:getetag>")
        }

        private func row(_ path: String, _ properties: String) -> String {
            "<d:response><d:href>\(path)</d:href><d:propstat><d:prop>\(properties)</d:prop>"
                + "<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
        }
    }

    private actor StagedFixture: WebDAVHTTP {
        let mode: StagedRead
        let base: String
        let file: String
        let expectedTag = "\"checked-body\""
        private var principals = 0
        private(set) var receives = 0

        init(_ mode: StagedRead) {
            self.mode = mode
            base = mode == .cells ? "/fixture/dav/" : "/fixture/"
            file = base + "Data.bin"
        }

        func send(_ request: URLRequest, reading statuses: Set<Int>, limit: Int) throws -> WebDAVHTTPResponse {
            #expect(request.url?.host == "webdav.example.test" && request.httpMethod == "PROPFIND" && statuses == [207])
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Basic " + Data("generated:generated-key".utf8).base64EncodedString())
            let path = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.percentEncodedPath })
            let body = try #require(request.httpBody.flatMap { String(data: $0, encoding: .utf8) })
            let depth = request.value(forHTTPHeaderField: "Depth")
            let collection = "<d:resourcetype><d:collection/></d:resourcetype>"
            var rows: String
            if body.contains("<d:current-user-principal/>") {
                #expect(mode == .changedPrincipal && depth == "0" && path == base)
                principals += 1
                let member = principals <= 3 ? "account" : "replaced"
                rows = row(base, "<d:current-user-principal><d:href>/principals/\(member)/</d:href></d:current-user-principal>")
            } else {
                #expect(!body.contains("owncloud") && body.contains("<d:getetag/>"))
                let tag = if mode == .weak { "W/" + expectedTag }
                    else if mode == .stale && depth == "0" || mode == .changedAfterBody && receives > 0 { "\"replaced\"" }
                    else { expectedTag }
                let item = row(file, "<d:resourcetype/><d:getcontentlength>\(mode.length)</d:getcontentlength><d:getetag>\(tag)</d:getetag>")
                switch (path, depth) {
                case (base, "1"): rows = row(base, collection) + item
                case (base, "0"): rows = row(base, collection)
                case (file, "0"): rows = item
                default: throw WebDAVFailure.unexpectedReply
                }
            }
            return .init(status: 207, body: Data(("<d:multistatus xmlns:d=\"DAV:\">" + rows + "</d:multistatus>").utf8))
        }

        func receiveFile(_ request: URLRequest, length: Int, etag: String?,
                         consume: @Sendable (Data, Int) async throws -> Void) async throws {
            #expect(request.url?.absoluteString == "https://webdav.example.test" + file && request.httpMethod == "GET")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Basic " + Data("generated:generated-key".utf8).base64EncodedString())
            #expect(length == mode.length && etag == expectedTag && request.value(forHTTPHeaderField: "If-Match") == etag)
            #expect(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity"
                    && request.value(forHTTPHeaderField: "Cache-Control") == "no-cache, no-store")
            receives += 1
            for offset in stride(from: 0, to: length, by: 64 << 10) {
                try await consume(Data(repeating: 0x38, count: min(64 << 10, length - offset)), offset)
                if mode == .stopped { throw CancellationError() }
            }
        }

        private func row(_ path: String, _ properties: String) -> String {
            "<d:response><d:href>\(path)</d:href><d:propstat><d:prop>\(properties)</d:prop>"
                + "<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
        }
    }

    private actor PrincipalFixture: WebDAVHTTP {
        enum Reply: Sendable { case principal(String), list }
        private var replies: [Reply]
        var remaining: Int { replies.count }

        init(_ replies: [Reply]) { self.replies = replies }

        func send(_ request: URLRequest, reading statuses: Set<Int>, limit: Int) throws -> WebDAVHTTPResponse {
            #expect(request.url?.absoluteString == "https://storage.example.test:8443/" && request.httpMethod == "PROPFIND")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Basic " + Data("test-user:generated-key".utf8).base64EncodedString())
            #expect(statuses == [207])
            let body = try #require(request.httpBody.flatMap { String(data: $0, encoding: .utf8) })
            let reply = try #require(replies.first)
            replies.removeFirst()
            let properties: String
            let propertyStatus: Int
            switch reply {
            case .principal(let contents):
                #expect(request.value(forHTTPHeaderField: "Depth") == "0" && limit == 16 << 10 && !body.contains("getetag"))
                #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-store" && body.contains("<d:current-user-principal/>"))
                properties = "<d:current-user-principal>\(contents)</d:current-user-principal>"
                propertyStatus = contents.isEmpty ? 404 : 200
            case .list:
                #expect(request.value(forHTTPHeaderField: "Depth") == "1" && body.contains("<d:resourcetype/>"))
                properties = "<d:resourcetype><d:collection/></d:resourcetype>"
                propertyStatus = 200
            }
            let xml = """
                <d:multistatus xmlns:d="DAV:"><d:response><d:href>/</d:href><d:propstat><d:prop>\(properties)</d:prop>
                <d:status>HTTP/1.1 \(propertyStatus) status</d:status></d:propstat></d:response></d:multistatus>
                """
            return .init(status: 207, body: Data(xml.utf8))
        }
    }

    private actor Fixture: WebDAVHTTP {
        private let contents: Data
        private let extensionName: String
        private let host: String
        private let port: Int?
        private let base: String
        private let login: String
        private let tag = "\"the-file-version\""
        private let readback: Readback
        private(set) var requests = 0

        init(_ readback: Readback, contents: Data, extension extensionName: String = "txt",
             host: String = "storage.example.test", port: Int? = 8443, base: String = "/dav/collection/", login: String = "test-user") {
            self.readback = readback
            self.contents = contents
            self.extensionName = extensionName
            self.host = host
            self.port = port
            self.base = base
            self.login = login
        }

        func send(_ request: URLRequest, reading statuses: Set<Int>, limit: Int) throws -> WebDAVHTTPResponse {
            requests += 1
            let encoded = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            #expect(encoded.host == host && encoded.port == port && encoded.scheme == "https")
            #expect(encoded.query == nil && encoded.user == nil && encoded.password == nil)
            let credentials = Data("\(login):generated-key".utf8).base64EncodedString()
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Basic " + credentials)
            let file = base + "A%20%26%20B." + extensionName
            if request.httpMethod == "GET" {
                #expect(requests == 3 && encoded.percentEncodedPath == file && request.httpBody == nil)
                #expect(request.value(forHTTPHeaderField: "If-Match") == tag)
                #expect(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity" && statuses == [200])
                #expect(limit == contents.count)
                if readback == .redirect { return .init(status: 302) }
                return .init(status: 200, body: contents, etag: tag)
            }
            #expect(request.httpMethod == "PROPFIND" && statuses == [207])
            #expect(request.value(forHTTPHeaderField: "Depth") == (requests == 1 ? "1" : "0"))
            #expect(encoded.percentEncodedPath == (requests == 1 ? base : file))
            let properties = try #require(request.httpBody.flatMap { String(data: $0, encoding: .utf8) })
            #expect(!properties.contains("owncloud") && properties.contains("<d:getetag/>"))
            let version = if readback == .weakTag { "W/" + tag }
                else if readback == .changed && requests > 1 { "\"replaced-version\"" }
                else { tag }
            let entry = row(base + "A%20&amp;%20B." + extensionName, properties: "<d:resourcetype/><d:getetag>\(version)</d:getetag>"
                + "<d:getcontentlength>\(contents.count)</d:getcontentlength>")
            let parent = requests == 1 ? row(base, properties: "<d:resourcetype><d:collection/></d:resourcetype>") : ""
            return .init(status: 207, body: Data(("<d:multistatus xmlns:d=\"DAV:\">" + parent + entry + "</d:multistatus>").utf8))
        }

        private func row(_ path: String, properties: String) -> String {
            "<d:response><d:href>\(path)</d:href><d:propstat><d:prop>\(properties)</d:prop>" +
                "<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
        }
    }
}
