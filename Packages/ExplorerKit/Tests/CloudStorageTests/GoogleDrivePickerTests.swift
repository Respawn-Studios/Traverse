import CryptoKit
@_spi(ApplicationOwnership) import ArchiveStorage
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
import CoreGraphics
import FileOperations
import Foundation
import Testing
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage

struct GoogleDrivePickerTests {
    private static let client = "001-generated.apps.googleusercontent.com"
    private static let body = Data("Generated Drive note\n".utf8)
    private static let secondBody = Data("A separate checked download.\n".utf8)
    private static let sharedDriveBody = Data("A checked team-drive download.\n".utf8)
    private static let sharedWorkspaceMarkdown = Data("# Generated team guide\n\n**Ready for review**\n".utf8)
    private static let sharedWorkspaceCSV = Data("Document,Status\nGenerated,Ready\n".utf8)
    private static let previewPNG = "iVBORw0KGgoAAAANSUhEUgAAAAQAAAADCAIAAAA7ljmRAAAAD0lEQVR4nGNgcGhAIJwcAKmnCQGuf4SDAAAAAElFTkSuQmCC"

    @Test func exactPickerReturnAndGrantedScope() throws {
        let picker = try Self.picker(state: "generated-state")
        let query = try #require(URLComponents(url: picker.authorizationURL, resolvingAgainstBaseURL: false)?.queryItems)
        let values = Dictionary(uniqueKeysWithValues: query.compactMap { item in item.value.map { (item.name, $0) } })
        #expect(values["scope"] == GoogleDriveDesktopPicker.scope)
        #expect(values["code_challenge_method"] == "S256")
        #expect(values["code_challenge"]?.count == 43)
        #expect(values["include_granted_scopes"] == "false")
        #expect(values["trigger_onepick"] == "true")
        let returned = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state))
        #expect(returned.fileID == "selected_1")
        #expect(!String(reflecting: returned).contains(returned.code))
        for altered in [
            Self.returnURL(picker.redirectURL, state: "different-state"),
            Self.returnURL(picker.redirectURL, state: picker.state, fileID: "selected_1,selected_2"),
            Self.returnURL(picker.redirectURL, state: picker.state, scope: GoogleDriveDesktopPicker.scope + " other"),
            Self.returnURL(picker.redirectURL, state: picker.state, extra: [.init(name: "code", value: "duplicate")]),
            Self.returnURL(picker.redirectURL, state: picker.state, extra: [.init(name: "access_token", value: "unexpected")]),
        ] {
            #expect(throws: GoogleDriveFailure.invalidCallback) { try picker.parseCallback(altered) }
        }
    }

    @Test func localPickerListenerAcceptsTheExpectedReturn() async throws {
        let (picker, response) = try await GoogleDriveDesktopPicker.choose(clientID: Self.client, selection: .file) { authorization in
            guard let fields = URLComponents(url: authorization, resolvingAgainstBaseURL: false)?.queryItems,
                  let state = fields.first(where: { $0.name == "state" })?.value,
                  let value = fields.first(where: { $0.name == "redirect_uri" })?.value,
                  let redirect = URL(string: value), redirect.host == "127.0.0.1", redirect.port != nil else { return false }
            _ = Task { _ = try await URLSession.shared.data(from: Self.returnURL(redirect, state: state)) }
            return true
        }
        #expect(picker.redirectURL.host == "127.0.0.1")
        #expect(response.fileID == "selected_1")
        #expect(response.attemptState == picker.state)
    }

    @Test func accountConsentUsesTheSameBoundedLoopbackWithoutAPickerID() async throws {
        let (consent, callback) = try await GoogleDriveAccountConsent.connect(clientID: Self.client) { authorization in
            guard let items = URLComponents(url: authorization, resolvingAgainstBaseURL: false)?.queryItems,
                  let state = items.first(where: { $0.name == "state" })?.value,
                  let rawRedirect = items.first(where: { $0.name == "redirect_uri" })?.value,
                  let redirect = URL(string: rawRedirect) else { return false }
            let values = Dictionary(uniqueKeysWithValues: items.compactMap { item in item.value.map { (item.name, $0) } })
            #expect(values["scope"] == GoogleDriveAccountConsent.scope && values["access_type"] == "offline")
            #expect(values["trigger_onepick"] == nil && values["code_challenge_method"] == "S256")
            let response = Self.returnURL(redirect, state: state, fileID: nil, scope: nil)
            _ = Task { _ = try await URLSession.shared.data(from: response) }
            return true
        }
        #expect(callback.state == consent.attempt.state && !String(reflecting: callback).contains(callback.code))
        #expect(throws: GoogleDriveFailure.invalidCallback) {
            try consent.parseCallback(Self.returnURL(consent.redirectURL, state: callback.state))
        }
        #expect(throws: GoogleDriveFailure.invalidCallback) {
            try consent.parseCallback(Self.returnURL(consent.redirectURL, state: callback.state, fileID: nil,
                scope: GoogleDriveDesktopPicker.scope))
        }
    }

    @Test func accountRootRequiresItsExactScopeAndKeepsOnlyTheCheckedMyDriveTree() async throws {
        let attempt = try GoogleDriveOAuthAttempt(clientID: Self.client, port: 49321, state: "account-root",
            verifier: String(repeating: "c", count: 43))
        let consent = GoogleDriveAccountConsent(attempt: attempt)
        let callback = try consent.parseCallback(Self.returnURL(consent.redirectURL, state: attempt.state, fileID: nil,
            scope: GoogleDriveAccountConsent.scope))
        let transport = AccountTransport()
        let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
        await #expect(throws: GoogleDriveFailure.authorizationRefused) {
            try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        }
        #expect(await transport.requests == ["token"])
        await transport.allowAccountScope()
        let myDrive = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        #expect(myDrive.showsAccountDrive && myDrive.items.map(\.id) == ["account_note"]
            && myDrive.accountDisplayName == "Generated Work" && myDrive.accountStorage?.usedBytes == 1_048_576
            && myDrive.accountStorage?.limitBytes == 1_073_741_824)
        let root = try await session.beginBrowser(from: myDrive)
        let page = try await session.browse(root)
        #expect(page.showsAccountDrive && page.browserPath == [root] && page.accountDisplayName == "Generated Work")
        let snapshot = try await session.readTextSnapshot(id: "account_note", in: page)
        #expect(snapshot.contents.encoded == Self.body)
        let picker = try Self.picker(state: "other-kind-of-grant")
        let picked = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state))
        await #expect(throws: GoogleDriveFailure.accountChanged) {
            try await session.addSelectedFile(picker, callback: picked)
        }
        #expect(await transport.requests.filter { $0 == "token" }.count == 2)
        await session.disconnect()
        await #expect(throws: GoogleDriveFailure.changed) { try await session.browse(root) }
    }

    @Test func installedGoogleClientChecksTheSystemCallbackAndExchangesWithoutASecret() async throws {
        let consent = try GoogleDriveAccountConsent.installedClient(clientID: Self.client, mode: .sessionOnly)
        let scheme = "com.googleusercontent.apps.001-generated"
        #expect(consent.installedCallbackScheme == scheme)
        #expect(consent.redirectURL.absoluteString == scheme + ":/oauth2callback")
        let authorization = try #require(URLComponents(url: consent.authorizationURL, resolvingAgainstBaseURL: false))
        let pairs = try #require(authorization.queryItems)
        let query = Dictionary(uniqueKeysWithValues: pairs.compactMap { item in item.value.map { (item.name, $0) } })
        #expect(authorization.host == "accounts.google.com" && query["client_id"] == Self.client
            && query["redirect_uri"] == consent.redirectURL.absoluteString && query["access_type"] == "online"
            && query["scope"] == GoogleDriveAccountConsent.scope && query["code_challenge_method"] == "S256"
            && query["code_challenge"] == NativeOAuthPKCE.challenge(for: consent.attempt.verifier))
        let state = try #require(query["state"])
        let returnURL = Self.returnURL(consent.redirectURL, state: state, fileID: nil, scope: GoogleDriveAccountConsent.scope)
        let callback = try consent.parseCallback(returnURL)
        for wrong in ["com.googleusercontent.apps.001-other:/oauth2callback", scheme + ":/unexpected",
                      scheme + "://other/oauth2callback", "http://127.0.0.1:49321/traverse/google-drive"] {
            let alternate = try #require(URL(string: wrong))
            #expect(throws: GoogleDriveFailure.invalidCallback) {
                try consent.parseCallback(Self.returnURL(alternate, state: state, fileID: nil, scope: nil))
            }
        }
        #expect(throws: GoogleDriveFailure.invalidCallback) {
            try consent.parseCallback(Self.returnURL(consent.redirectURL, state: "wrong-state", fileID: nil, scope: nil))
        }

        let transport = AccountTransport()
        await transport.allowAccountScope()
        let session = GoogleDriveSession(transport: .init { request, limit in
            if request.url?.host == "oauth2.googleapis.com" {
                let payload = try #require(request.httpBody)
                var form = URLComponents()
                form.percentEncodedQuery = String(decoding: payload, as: UTF8.self)
                let fields = try #require(form.queryItems)
                #expect(!fields.contains(where: { $0.name == "client_secret" }))
                #expect(fields.first(where: { $0.name == "redirect_uri" })?.value == consent.redirectURL.absoluteString)
                #expect(fields.first(where: { $0.name == "code_verifier" })?.value == consent.attempt.verifier)
            }
            return try await transport.send(request, limit: limit)
        })
        let secret = try #require(GoogleDriveDesktopPicker.ClientSecret("generated-not-for-a-public-client"))
        await #expect(throws: GoogleDriveFailure.invalidConfiguration) {
            try await session.connectAccount(consent, callback: callback, clientSecret: secret)
        }
        #expect(await transport.requests.isEmpty)
        let page = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        #expect(page.showsAccountDrive && page.accountDisplayName == "Generated Work")
        #expect(await transport.requests.filter { $0 == "token" }.count == 1)
    }

    @Test func accountStorageCheckRequiresTheDisplayedMyDrivePageAndMatchingAccount() async throws {
        let transport = AccountTransport()
        await transport.allowAccountScope()
        let (session, home, catalog, shared) = try await Self.openGeneratedSharedDrive(transport)
        #expect(home.canCheckAccountStorage && !catalog.canCheckAccountStorage && !shared.canCheckAccountStorage)
        #expect(home.accountStorage?.usedBytes == 1_048_576)

        await transport.setQuota(usage: "2097152", limit: "1073741824", drive: "1048576", trash: "524288")
        let measured = try #require(try await session.checkAccountStorage(in: home))
        #expect(measured.usedBytes == 2_097_152 && measured.limitBytes == 1_073_741_824)
        #expect(measured.driveBytes == 1_048_576 && measured.trashedBytes == 524_288)
        await transport.setQuota(usage: "0", limit: nil, drive: "-1", trash: "0")
        let unbounded = try #require(try await session.checkAccountStorage(in: home))
        #expect(unbounded.usedBytes == 0 && unbounded.limitBytes == nil)
        #expect(unbounded.driveBytes == nil && unbounded.trashedBytes == 0)
        await transport.setQuota(usage: "12", limit: "9223372036854775808")
        #expect(try await session.checkAccountStorage(in: home) == nil)
        await transport.changeReturnedAccount()
        await #expect(throws: GoogleDriveFailure.accountChanged) { try await session.checkAccountStorage(in: home) }
        await #expect(throws: GoogleDriveFailure.changed) { try await session.checkAccountStorage(in: shared) }
        let replacement = try await session.navigate(from: home, to: .currentPage)
        #expect(replacement.id != home.id && replacement.canCheckAccountStorage)
        await #expect(throws: GoogleDriveFailure.changed) { try await session.checkAccountStorage(in: home) }
        #expect(await transport.storageChecks == 4)
        #expect(await transport.bodyReads == 0)
    }

    @Test func folderShortcutOpensOnlyItsVerifiedMyDriveTarget() async throws {
        let transport = AccountTransport()
        await transport.allowAccountScope()
        await transport.setFolderShortcut()
        let (session, home, _, _) = try await Self.openGeneratedSharedDrive(transport)
        let shortcut = try #require(home.items.first { $0.id == "folder_shortcut" })
        #expect(shortcut.canFollowFolderShortcut && !shortcut.isFolder && !shortcut.canDownloadFile)
        #expect(home.browserPath.count == 1)
        let opened = try await session.openFolderShortcut(id: shortcut.id, from: home)
        #expect(opened.path == ["My Drive", "Projects", "Shortcut Target"])
        #expect(opened.browserPath.last?.browserID != home.browserPath.last?.browserID && opened.canGoUp)
        let parent = try await session.navigate(from: opened, to: .parent)
        #expect(parent.path == ["My Drive", "Projects"] && parent.items.map(\.id) == ["shortcut_target"])
        #expect(await transport.shortcutReads == 2)

        await transport.setFolderShortcut(targetParent: "shortcut_target")
        await #expect(throws: GoogleDriveFailure.shortcutTargetUnavailable) {
            try await session.openFolderShortcut(id: shortcut.id, from: home)
        }
        await transport.setFolderShortcut(targetParent: "outside_root")
        await #expect(throws: GoogleDriveFailure.shortcutTargetUnavailable) {
            try await session.openFolderShortcut(id: shortcut.id, from: home)
        }
        await transport.setFolderShortcut(changesAfterFirstRead: true)
        await #expect(throws: GoogleDriveFailure.changed) { try await session.openFolderShortcut(id: shortcut.id, from: home) }
        #expect(await transport.shortcutReads == 2)
        await transport.setFolderShortcut(movesTargetOnFinalRead: true)
        await #expect(throws: GoogleDriveFailure.changed) { try await session.openFolderShortcut(id: shortcut.id, from: home) }
        #expect(await transport.shortcutReads == 2)
        #expect(await transport.bodyReads == 0)
    }

    enum FileShortcutCase: CaseIterable, Sendable { case exact, changed, outside, missing }

    @Test(arguments: FileShortcutCase.allCases)
    func fileShortcutRevealsOnlyTheCheckedMyDriveTarget(_ mode: FileShortcutCase) async throws {
        let transport = AccountTransport()
        await transport.allowAccountScope()
        await transport.setFileShortcut(mode)
        let (session, home, _, _) = try await Self.openGeneratedSharedDrive(transport)
        let shortcut = try #require(home.items.first { $0.id == "file_shortcut" })
        #expect(shortcut.canShowFileShortcutTarget && !shortcut.canFollowFolderShortcut && !shortcut.canDownloadFile)
        func reveal() async throws -> (page: GoogleDriveFolderPage, itemID: String) {
            try await session.showFileShortcutTarget(id: shortcut.id, from: home)
        }
        switch mode {
        case .exact:
            let opened = try await reveal()
            #expect(opened.page.path == ["My Drive", "Projects"] && opened.page.namePrefix == "Target.txt"
                && opened.itemID == "shortcut_blob" && opened.page.items.count == 2
                && opened.page.browserPath.last?.browserID != home.browserPath.last?.browserID)
        case .changed:
            await #expect(throws: GoogleDriveFailure.changed) { try await reveal() }
        case .outside, .missing:
            await #expect(throws: GoogleDriveFailure.shortcutTargetUnavailable) { try await reveal() }
        }
        #expect(await transport.bodyReads == 0)
    }

    enum CollectionReveal: CaseIterable, Sendable { case starred, recent, outside, moved, missing, retired }

    @Test(arguments: CollectionReveal.allCases)
    func opensTheCheckedMyDriveFolderOfASelectedCollectionItem(_ sample: CollectionReveal) async throws {
        let transport = AccountTransport()
        await transport.allowAccountScope()
        await transport.configureCollectionReveal(sample)
        let (session, home, _, _) = try await Self.openGeneratedSharedDrive(transport)
        let root = sample == .recent ? try await session.beginRecentBrowser(from: home) : try await session.beginStarredBrowser(from: home)
        let page = try await session.browse(root)
        let item = try #require(page.items.first)
        #expect(page.allowsShowingInMyDrive(item) && !item.canDownloadFile && !item.canRename)
        if sample == .retired {
            _ = try await session.navigate(from: page, to: .nextPage)
        }
        switch sample {
        case .starred, .recent:
            let opened = try await session.openCollectionItemInMyDrive(id: item.id, from: page)
            #expect(opened.path == ["My Drive", "Projects"] && opened.items.map(\.id) == [item.id])
            #expect(!opened.isAccountCollection && opened.canGoUp && opened.browserPath.last?.browserID != root.browserID)
            let parent = try await session.navigate(from: opened, to: .parent)
            #expect(parent.path == ["My Drive"])
            #expect(await transport.collectionLocationReads == 2)
        case .outside, .missing:
            await #expect(throws: GoogleDriveFailure.collectionLocationUnavailable) {
                try await session.openCollectionItemInMyDrive(id: item.id, from: page)
            }
        case .moved, .retired:
            await #expect(throws: GoogleDriveFailure.changed) {
                try await session.openCollectionItemInMyDrive(id: item.id, from: page)
            }
        }
        #expect(await transport.collectionLocationReads == (sample == .retired ? 0 : sample == .outside ? 1 : 2))
        #expect(await transport.bodyReads == 0)
    }

    @Test func sharedWithMeUsesOnlyDirectCurrentSharesAndRevokesAnOldPage() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let attempt = try GoogleDriveOAuthAttempt(clientID: Self.client, port: 49321, state: "account-sharing",
            verifier: String(repeating: "c", count: 43))
        let consent = GoogleDriveAccountConsent(attempt: attempt)
        let callback = try consent.parseCallback(Self.returnURL(consent.redirectURL, state: attempt.state, fileID: nil,
            scope: GoogleDriveAccountConsent.scope))
        let transport = AccountTransport()
        await transport.allowAccountScope()
        let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
        let connected = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let myDrive = try await session.beginBrowser(from: connected)
        let myPage = try await session.browse(myDrive)
        let shared = try await session.beginSharedBrowser(from: myPage)
        let first = try await session.browse(shared)
        #expect(first.isSharedWithMe && first.path == ["Shared with Me"] && first.showsAccountDrive)
        #expect(first.items.map(\.id) == ["shared_note"] && first.hasNextPage && first.isIncomplete)
        #expect(!first.canAddChildren && !first.canOpenChild && first.items.first?.canDownloadFile == false)
        let sharedDate = try #require(first.items.first?.sharedWithMeAt)
        #expect(myPage.items.allSatisfy { $0.sharedWithMeAt == nil })
        #expect(await transport.bodyReads == 0)

        let properties = try await session.selectedItemProperties(id: "shared_note", in: first)
        #expect(properties.isSharedWithMe && properties.ownedByAccount == false && properties.containingFolder == first.path)
        #expect(properties.item.sharedWithMeAt == sharedDate)
        let link = try await session.selectedBrowserLink(id: "shared_note", in: first)
        #expect(link.absoluteString == "https://drive.google.com/file/d/shared_note/view")
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.createFolder(named: "Refused", in: first, history: .init(stateDirectory: root))
        }
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.setStarred(true, id: "shared_note", in: first)
        }
        #expect(await transport.bodyReads == 0)

        let next = try await session.navigate(from: first, to: .nextPage)
        #expect(next.number == 2 && next.items.map(\.id) == ["shared_folder"] && next.canGoToPreviousPage)
        await #expect(throws: GoogleDriveFailure.changed) { try await session.readTextSnapshot(id: "shared_note", in: first) }
        let fresh = try await session.navigate(from: next, to: .previousPage)
        let text = try await session.readTextSnapshot(id: "shared_note", in: fresh)
        #expect(text.contents.encoded == Self.body)
        #expect(await transport.bodyReads == 1)
        await transport.removeShareAfterReading()
        await #expect(throws: GoogleDriveFailure.changed) { try await session.readTextSnapshot(id: "shared_note", in: fresh) }
        #expect(await transport.bodyReads == 2)
        await #expect(throws: GoogleDriveFailure.changed) { try await session.selectedBrowserLink(id: "shared_note", in: fresh) }
        await session.closeBrowser(shared.browserID)
        await #expect(throws: GoogleDriveFailure.changed) { try await session.browse(shared) }
        #expect(try await session.navigate(from: myPage, to: .currentPage).items.map(\.id) == ["account_note"])
    }

    @Test func starredCollectionKeepsReadsBoundToTheListedAccountPage() async throws {
        let attempt = try GoogleDriveOAuthAttempt(clientID: Self.client, port: 49321, state: "account-starred",
            verifier: String(repeating: "c", count: 43))
        let consent = GoogleDriveAccountConsent(attempt: attempt)
        let callback = try consent.parseCallback(Self.returnURL(consent.redirectURL, state: attempt.state,
            fileID: nil, scope: GoogleDriveAccountConsent.scope))
        let transport = AccountTransport()
        await transport.allowAccountScope()
        let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
        let connected = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let root = try await session.beginBrowser(from: connected)
        let myDrive = try await session.browse(root)
        let starred = try await session.beginStarredBrowser(from: myDrive)
        let first = try await session.browse(starred)
        #expect(first.isStarredCollection && first.isReadOnlyCollection && first.path == ["Starred"])
        let row = try #require(first.items.first)
        #expect(first.items.map(\.id) == ["starred_note"] && row.starred == true && row.canViewText)
        #expect(first.isIncomplete && first.hasNextPage && !first.canAddChildren && !first.canOpenChild)
        #expect(!first.canCheckAccountStorage && !row.canEditLocalCopy && !row.canDownloadFile && !row.canRename)
        let properties = try await session.selectedItemProperties(id: row.id, in: first)
        #expect(properties.isAccountCollection && !properties.isSharedWithMe && properties.containingFolder == ["Starred"])
        let link = try await session.selectedBrowserLink(id: row.id, in: first)
        #expect(link.absoluteString == "https://drive.google.com/file/d/starred_note/view")
        await #expect(throws: GoogleDriveFailure.changed) { try await session.selectedBrowserLink(id: "foreign_star", in: first) }
        await #expect(throws: GoogleDriveFailure.changed) { try await session.setStarred(false, id: "foreign_star", in: first) }
        #expect(await transport.bodyReads == 0)

        let next = try await session.navigate(from: first, to: .nextPage)
        #expect(next.number == 2 && next.items.isEmpty && next.canGoToPreviousPage)
        await #expect(throws: GoogleDriveFailure.changed) { try await session.readTextSnapshot(id: row.id, in: first) }
        let returned = try await session.navigate(from: next, to: .previousPage)
        let snapshot = try await session.readTextSnapshot(id: row.id, in: returned)
        #expect(snapshot.contents.encoded == Self.body && !snapshot.item.canEditLocalCopy)
        await transport.removeStarAfterReading()
        await #expect(throws: GoogleDriveFailure.changed) { try await session.readTextSnapshot(id: row.id, in: returned) }
        #expect(await transport.bodyReads == 2)
        await #expect(throws: GoogleDriveFailure.changed) { try await session.selectedBrowserLink(id: row.id, in: returned) }
        await session.closeBrowser(starred.browserID)
        #expect(try await session.navigate(from: myDrive, to: .currentPage).items.map(\.id) == ["account_note"])
    }

    @Test(arguments: [true, false])
    func removesStarFromTheSelectedCollectionAndReconcilesAnUnconfirmedReply(applied: Bool) async throws {
        let attempt = try GoogleDriveOAuthAttempt(clientID: Self.client, port: 49321, state: "remove-star",
            verifier: String(repeating: "s", count: 43))
        let consent = GoogleDriveAccountConsent(attempt: attempt)
        let callback = try consent.parseCallback(Self.returnURL(consent.redirectURL, state: attempt.state,
            fileID: nil, scope: GoogleDriveAccountConsent.scope))
        let transport = AccountTransport()
        await transport.allowAccountScope()
        await transport.declareStarRemoval(appliesChange: applied)
        let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
        let account = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let root = try await session.beginBrowser(from: account)
        let myDrive = try await session.browse(root)
        let starred = try await session.beginStarredBrowser(from: myDrive)
        let first = try await session.browse(starred)
        let selected = try #require(first.items.first)
        #expect(first.allowsChangingStar(selected) && !selected.canRename && !selected.canDownloadFile)
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.setStarred(false, id: selected.id, in: first) { false }
        }
        #expect(await transport.starRemovalRequests == 0)
        let next = try await session.navigate(from: first, to: .nextPage)
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.setStarred(false, id: selected.id, in: first)
        }
        let returned = try await session.navigate(from: next, to: .previousPage)
        #expect(try await session.setStarred(false, id: selected.id, in: returned) == (applied ? .confirmed : .needsRefresh))
        let reads = await transport.bodyReads
        #expect(await transport.starRemovalRequests == 1 && reads == 0)
        let refreshed = try await session.navigate(from: returned, to: .currentPage)
        #expect(refreshed.items.contains { $0.id == selected.id } == !applied)
    }

    @Test func recentCollectionShowsOnlyCheckedViewedRowsAndRechecksTheSelection() async throws {
        let attempt = try GoogleDriveOAuthAttempt(clientID: Self.client, port: 49321, state: "account-recent",
            verifier: String(repeating: "c", count: 43))
        let consent = GoogleDriveAccountConsent(attempt: attempt)
        let callback = try consent.parseCallback(Self.returnURL(consent.redirectURL, state: attempt.state,
            fileID: nil, scope: GoogleDriveAccountConsent.scope))
        let transport = AccountTransport()
        await transport.allowAccountScope()
        let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
        let connected = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let myDrive = try await session.browse(session.beginBrowser(from: connected))
        let recent = try await session.beginRecentBrowser(from: myDrive)
        let first = try await session.browse(recent)
        #expect(first.isRecentCollection && first.isReadOnlyCollection && first.path == ["Recently Viewed"] && first.isIncomplete)
        #expect(first.items.map(\.id) == ["recent_note"] && first.hasNextPage && !first.canOpenChild && !first.canAddChildren)
        let row = try #require(first.items.first)
        #expect(row.lastViewedAt != nil && row.canViewText && !row.canEditLocalCopy && !row.canDownloadFile && !row.canRename)
        let properties = try await session.selectedItemProperties(id: row.id, in: first)
        #expect(properties.item.lastViewedAt == row.lastViewedAt && properties.isAccountCollection && properties.canAddChildren == nil)
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.selectedBrowserLink(id: "unproven_recent", in: first)
        }
        #expect(await transport.bodyReads == 0)
        let next = try await session.navigate(from: first, to: .nextPage)
        #expect(next.isRecentCollection && next.items.isEmpty && next.number == 2)
        await #expect(throws: GoogleDriveFailure.changed) { try await session.readTextSnapshot(id: row.id, in: first) }
        let returned = try await session.navigate(from: next, to: .previousPage)
        let snapshot = try await session.readTextSnapshot(id: row.id, in: returned)
        #expect(snapshot.contents.encoded == Self.body && !snapshot.item.canEditLocalCopy)
        await transport.removeViewedDateAfterReading()
        await #expect(throws: GoogleDriveFailure.changed) { try await session.readTextSnapshot(id: row.id, in: returned) }
        #expect(await transport.bodyReads == 2)
        await session.closeBrowser(recent.browserID)
        #expect(try await session.navigate(from: myDrive, to: .currentPage).items.map(\.id) == ["account_note"])
    }

    @Test func driveTrashShowsOnlyExplicitlyTrashedOwnedRows() async throws {
        let attempt = try GoogleDriveOAuthAttempt(clientID: Self.client, port: 49321, state: "account-trash",
            verifier: String(repeating: "c", count: 43))
        let consent = GoogleDriveAccountConsent(attempt: attempt)
        let callback = try consent.parseCallback(Self.returnURL(consent.redirectURL, state: attempt.state, fileID: nil,
            scope: GoogleDriveAccountConsent.scope))
        let transport = AccountTransport()
        await transport.allowAccountScope()
        let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
        let connected = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let myDrive = try await session.browse(session.beginBrowser(from: connected))
        let trash = try await session.beginTrashBrowser(from: myDrive)
        let first = try await session.browse(trash)
        #expect(first.isTrash && first.showsAccountDrive && first.path == ["Drive Trash"])
        #expect(!first.isSharedWithMe && !first.isSharedDriveBrowser && first.isIncomplete && first.hasNextPage)
        #expect(!first.canCreateFolder && !first.canCreateTextFile && !first.canOpenChild && !first.canGoUp)
        let item = try #require(first.items.first)
        #expect(first.items.map(\.id) == ["owned_trash"] && item.name == "Old notes.txt" && item.byteCount == 14)
        #expect(!item.canDownloadFile && !item.canViewText && !item.canEditLocalCopy && !item.canRename)
        #expect(await session.capturePublicationFolder(in: first) == nil)
        await #expect(throws: GoogleDriveFailure.changed) { try await session.readTextSnapshot(id: item.id, in: first) }
        await #expect(throws: GoogleDriveFailure.unsupportedItem) { try await session.navigate(from: first, to: .child(item.id)) }

        let second = try await session.navigate(from: first, to: .nextPage)
        #expect(second.number == 2 && second.items.map(\.id) == ["owned_trash_folder"] && second.canGoToPreviousPage)
        await #expect(throws: GoogleDriveFailure.changed) { try await session.navigate(from: first, to: .currentPage) }
        let again = try await session.navigate(from: second, to: .previousPage)
        #expect(again.items.map(\.id) == ["owned_trash"])
        #expect(await transport.bodyReads == 0)
        await session.closeBrowser(trash.browserID)
        await #expect(throws: GoogleDriveFailure.changed) { try await session.browse(trash) }
        #expect(try await session.navigate(from: myDrive, to: .currentPage).items.map(\.id) == ["account_note"])
    }

    @Test func driveRestoreRefusesAnOccupiedNameAndChangedPermissions() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDriveTrashHistory(stateDirectory: root)
        let fixture = TrashTransport()
        let (session, page) = try await Self.openDriveTrash(fixture)
        #expect(page.items.first?.canRestoreFromTrash == true)
        let selection = try await session.observeTrashChange(.restore, id: "owned_restore", in: page)
        #expect(selection.name == "Archived Note.txt" && selection.folderName == "My Drive")
        await fixture.occupyName()
        await #expect(throws: GoogleDriveFailure.restoreNameTaken) {
            try await session.applyTrashChange(selection, in: page, history: history)
        }
        #expect(try await session.accountTrashActivity(in: page, history: history).isEmpty)
        await fixture.clearName()
        let refreshed = try await session.observeTrashChange(.restore, id: "owned_restore", in: page)
        await fixture.withdrawRestoreCapability()
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.applyTrashChange(refreshed, in: page, history: history)
        }
        #expect(try await session.accountTrashActivity(in: page, history: history).isEmpty)
        #expect(await fixture.submissions == 0)
    }

    @Test func driveRestoreUncertainRequestVerifiesTheSameIDAfterReconnect() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDriveTrashHistory(stateDirectory: root), fixture = TrashTransport()
        let (session, page) = try await Self.openDriveTrash(fixture)
        let selection = try await session.observeTrashChange(.restore, id: "owned_restore", in: page)
        await fixture.deferAcknowledgementAndReadback()
        let result = try await session.applyTrashChange(selection, in: page, history: history)
        guard case .needsReview = result else { Issue.record("A missing readback must retain review"); return }
        let review = try #require(try await session.accountTrashActivity(in: page, history: history).first).review
        #expect(review.intent.item.id == "owned_restore" && review.intent.folderID == "account_root")
        await #expect(throws: GoogleDriveFailure.changed) { try await session.applyTrashChange(selection, in: page, history: history) }
        await session.disconnect()

        let (wrong, wrongPage) = try await Self.openDriveTrash(TrashTransport(wrongAccount: true))
        #expect(try await wrong.accountTrashActivity(in: wrongPage, history: history).isEmpty)
        await #expect(throws: GoogleDriveFailure.accountChanged) { try await wrong.verifyTrashChange(review, in: wrongPage, history: history) }
        let (cold, empty) = try await Self.openDriveTrash(fixture)
        #expect(empty.items.isEmpty)
        let stored = try #require(try await cold.accountTrashActivity(in: empty, history: history).first)
        guard stored.canVerify, case .requestedStateVisible(false) = try await cold.verifyTrashChange(stored.review, in: empty, history: history) else {
            Issue.record("Cold review must verify the same restored ID"); return
        }
        #expect(await fixture.submissions == 1)
        #expect(try await cold.accountTrashActivity(in: empty, history: history).isEmpty)
    }

    @Test func driveTrashChangeChecksLatePermissionAndRejectsStaleOffers() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDriveTrashHistory(stateDirectory: root), fixture = TrashTransport(trashed: false)
        let (session, page) = try await Self.openDriveAccount(fixture)
        #expect(page.items.first(where: { $0.id == "owned_restore" })?.canMoveToDriveTrash == true)
        let offer = try await session.observeTrashChange(.moveToTrash, id: "owned_restore", in: page)
        let current = try await session.navigate(from: page, to: .currentPage)
        await #expect(throws: GoogleDriveFailure.changed) { try await session.applyTrashChange(offer, in: page, history: history) }
        let latest = try await session.observeTrashChange(.moveToTrash, id: "owned_restore", in: current)
        await fixture.withdrawTrashCapability()
        await #expect(throws: GoogleDriveFailure.changed) { try await session.applyTrashChange(latest, in: current, history: history) }
        #expect(try await session.accountTrashActivity(in: current, history: history).isEmpty)
        #expect(await fixture.submissions == 0)
        let trash = try await session.browse(session.beginTrashBrowser(from: current))
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.observeTrashChange(.moveToTrash, id: "owned_restore", in: trash)
        }
    }

    @Test func driveTrashChangeColdReviewNeverResubmitsAndAllowsLaterRestore() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDriveTrashHistory(stateDirectory: root), fixture = TrashTransport(trashed: false)
        let (session, page) = try await Self.openDriveAccount(fixture)
        let offer = try await session.observeTrashChange(.moveToTrash, id: "owned_restore", in: page)
        await fixture.deferAcknowledgementAndReadback()
        guard case .needsReview = try await session.applyTrashChange(offer, in: page, history: history) else {
            Issue.record("A missing Trash readback must retain review"); return
        }
        await session.disconnect()
        let (cold, original) = try await Self.openDriveAccount(fixture)
        #expect(!original.items.contains(where: { $0.id == "owned_restore" }))
        let pending = try #require(try await cold.accountTrashActivity(in: original, history: history).first)
        #expect(pending.canVerify && pending.review.action == .moveToTrash)
        let trash = try await cold.browse(cold.beginTrashBrowser(from: original))
        let undo = try await cold.observeTrashChange(.restore, id: "owned_restore", in: trash)
        await #expect(throws: GoogleDriveFailure.trashChangeNeedsReview) { try await cold.applyTrashChange(undo, in: trash, history: history) }
        guard case .requestedStateVisible(false) = try await cold.verifyTrashChange(pending.review, in: original, history: history) else {
            Issue.record("Verify must observe the moved file without submission"); return
        }
        #expect(await fixture.submissions == 1)
        let restore = try await cold.observeTrashChange(.restore, id: "owned_restore", in: trash)
        guard case .requestedStateVisible(false) = try await cold.applyTrashChange(restore, in: trash, history: history) else {
            Issue.record("An independent checked Restore must still work"); return
        }
        #expect(await fixture.submissions == 2)
        #expect(try await cold.accountTrashActivity(in: original, history: history).isEmpty)
    }

    @Test func driveTrashChangeReadsAndForgetsLegacyRestoreRecords() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDriveTrashHistory(stateDirectory: root), fixture = TrashTransport()
        let (session, page) = try await Self.openDriveTrash(fixture)
        let selection = try await session.observeTrashChange(.restore, id: "owned_restore", in: page)
        let legacy = GoogleDriveTrashIntent(version: 1, id: UUID(), accountBinding: selection.accountBinding,
            folderID: selection.folder.id, item: selection.item, requestedAction: nil)
        _ = try await history.add(legacy)
        let shown = try #require(try await session.accountTrashActivity(in: page, history: history).first)
        #expect(shown.canVerify && shown.review.action == .restore && shown.review.id == legacy.id)
        guard case .earlierStateVisible = try await session.verifyTrashChange(shown.review, in: page, history: history) else {
            Issue.record("A legacy Restore record must keep its original direction"); return
        }
        try await session.forgetAccountTrashReview(shown.review, in: page, history: history)
        #expect(try await session.accountTrashActivity(in: page, history: history).isEmpty)
        #expect(await fixture.submissions == 0)
    }

    @Test func driveFolderTrashKeepsTheSameIDAndVerifiesBeforeIndependentRestore() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDriveTrashHistory(stateDirectory: root), transport = TrashTransport(trashed: false, folder: true)
        let (session, page) = try await Self.openDriveAccount(transport)
        let offer = try await session.observeTrashChange(.moveToTrash, id: "owned_restore", in: page)
        #expect(offer.isFolder && offer.name == "Archived Folder")
        await transport.deferAcknowledgementAndReadback()
        guard case .needsReview = try await session.applyTrashChange(offer, in: page, history: history) else {
            Issue.record("Ambiguous folder Trash should retain the private intent"); return
        }
        await session.disconnect()
        let (reconnected, current) = try await Self.openDriveAccount(transport)
        let stored = try #require(try await reconnected.accountTrashActivity(in: current, history: history).first)
        #expect(stored.canVerify && stored.review.intent.version == 3 && stored.review.intent.item.isFolder)
        let metadata = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(stored.review.intent)) as? [String: Any])
        #expect(metadata["folder"] != nil && metadata["file"] == nil)
        let unrelated = GoogleDriveTrashIntent(version: 2, id: UUID(), accountBinding: offer.accountBinding,
            folderID: "some_descendant", item: .file(.init(id: "other_file", name: "Other.txt",
                mimeType: "text/plain", headRevisionID: "other_head", version: 1)), requestedAction: .moveToTrash)
        await #expect(throws: GoogleDriveFailure.trashChangeNeedsReview) { try await history.add(unrelated) }
        guard case .requestedStateVisible(false) = try await reconnected.verifyTrashChange(stored.review, in: current, history: history) else {
            Issue.record("Cold review should verify the exact folder ID without replaying the move"); return
        }
        #expect(await transport.submissions == 1)
        let trash = try await reconnected.browse(reconnected.beginTrashBrowser(from: current))
        #expect(trash.items.first?.isFolder == true && trash.items.first?.canRestoreFromTrash == true)
        await transport.occupyName()
        await #expect(throws: GoogleDriveFailure.restoreNameTaken) {
            try await reconnected.observeTrashChange(.restore, id: "owned_restore", in: trash)
        }
        await transport.clearName()
        let restore = try await reconnected.observeTrashChange(.restore, id: "owned_restore", in: trash)
        guard case .requestedStateVisible(false) = try await reconnected.applyTrashChange(restore, in: trash, history: history) else {
            Issue.record("The original folder should be restored by its checked ID"); return
        }
        let restored = try await reconnected.navigate(from: current, to: .currentPage)
        #expect(restored.items.contains { $0.id == "owned_restore" && $0.isFolder })
        #expect(await transport.submissions == 2)
        #expect(try await reconnected.accountTrashActivity(in: restored, history: history).isEmpty)
    }

    @Test func driveFolderTrashRefusesSharedAndInheritedItems() async throws {
        let shared = TrashTransport(trashed: false, folder: true, shared: true)
        let (session, page) = try await Self.openDriveAccount(shared)
        #expect(page.items.first(where: { $0.id == "owned_restore" })?.canMoveToDriveTrash == false)
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.observeTrashChange(.moveToTrash, id: "owned_restore", in: page)
        }
        let inherited = TrashTransport(folder: true, inheritedTrash: true)
        let (cold, trash) = try await Self.openDriveTrash(inherited)
        #expect(trash.items.isEmpty)
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await cold.observeTrashChange(.restore, id: "owned_restore", in: trash)
        }
        #expect(await shared.submissions == 0)
        #expect(await inherited.submissions == 0)
    }

    private static func openDriveTrash(_ fixture: TrashTransport) async throws -> (GoogleDriveSession, GoogleDriveFolderPage) {
        let (session, base) = try await openDriveAccount(fixture)
        return (session, try await session.browse(session.beginTrashBrowser(from: base)))
    }

    private static func openDriveAccount(_ fixture: TrashTransport) async throws -> (GoogleDriveSession, GoogleDriveFolderPage) {
        let attempt = try GoogleDriveOAuthAttempt(clientID: client, port: 49321, state: UUID().uuidString,
            verifier: String(repeating: "c", count: 43))
        let consent = GoogleDriveAccountConsent(attempt: attempt)
        let callback = try consent.parseCallback(returnURL(consent.redirectURL, state: attempt.state, fileID: nil,
            scope: GoogleDriveAccountConsent.scope))
        await fixture.enableAccount()
        let session = GoogleDriveSession(transport: .init { request, limit in try await fixture.send(request, limit: limit) })
        let connected = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let base = try await session.browse(session.beginBrowser(from: connected))
        return (session, base)
    }

    private actor TrashTransport {
        private let account = AccountTransport()
        private let wrongAccount: Bool
        private let folder: Bool
        private let shared: Bool
        private let inheritedTrash: Bool
        private var canRestore = true, canTrash = true, occupied = false
        private var trashed: Bool
        private var loseResponse = false, failNextRead = false
        private(set) var submissions = 0

        init(wrongAccount: Bool = false, trashed: Bool = true, folder: Bool = false,
             shared: Bool = false, inheritedTrash: Bool = false) {
            self.wrongAccount = wrongAccount
            self.trashed = trashed
            self.folder = folder
            self.shared = shared
            self.inheritedTrash = inheritedTrash
        }
        func enableAccount() async {
            await account.allowAccountScope()
            if wrongAccount { await account.changeReturnedAccount() }
        }
        func occupyName() { occupied = true }
        func clearName() { occupied = false }
        func withdrawRestoreCapability() { canRestore = false }
        func withdrawTrashCapability() { canTrash = false }
        func deferAcknowledgementAndReadback() { loseResponse = true }

        func send(_ request: URLRequest, limit: Int) async throws -> Data {
            let url = try #require(request.url)
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if url.path == "/drive/v3/files", request.httpMethod == "GET" {
                let predicate = query.first { $0.name == "q" }?.value
                if predicate == "'me' in owners and trashed = true" {
                    return try JSONSerialization.data(withJSONObject: ["files": trashed ? [row] : []])
                }
                if predicate == "'account_root' in parents and trashed = false and name = '\(name)'" {
                    var competing = row
                    competing["id"] = "later_file"; competing["trashed"] = false
                    return try JSONSerialization.data(withJSONObject: ["files": occupied ? [competing] : []])
                }
                if predicate == "'account_root' in parents and trashed = false", !trashed {
                    let ordinary = try await account.send(request, limit: limit)
                    var listing = try #require(JSONSerialization.jsonObject(with: ordinary) as? [String: Any])
                    let files = try #require(listing["files"] as? [[String: Any]])
                    listing["files"] = files + [row]
                    return try JSONSerialization.data(withJSONObject: listing)
                }
            }
            if url.path == "/drive/v3/files/owned_restore" {
                try #require(url.host == "www.googleapis.com" && !query.contains { $0.name == "alt" })
                if request.httpMethod == "PATCH" {
                    let body = try #require(request.httpBody)
                    let update = try JSONDecoder().decode([String: Bool].self, from: body)
                    guard let requested = update["trashed"] else { throw GoogleDriveFailure.changed }
                    try #require(update.count == 1 && requested != trashed && (requested ? canTrash : !occupied && canRestore))
                    submissions += 1
                    trashed = requested
                    if loseResponse { loseResponse = false; failNextRead = true; throw GoogleDriveFailure.serviceUnavailable }
                    return try JSONSerialization.data(withJSONObject: ["id": "owned_restore", "trashed": trashed])
                }
                try #require(request.httpMethod == "GET" && query.first { $0.name == "fields" }?.value?.contains("canUntrash") == true)
                if failNextRead { failNextRead = false; throw GoogleDriveFailure.serviceUnavailable }
                return try JSONSerialization.data(withJSONObject: row)
            }
            return try await account.send(request, limit: limit)
        }

        private var name: String { folder ? "Archived Folder" : "Archived Note.txt" }
        private var row: [String: Any] {
            var row: [String: Any] = ["id": "owned_restore", "name": name, "ownedByMe": true, "shared": shared,
                "trashed": trashed, "explicitlyTrashed": trashed && !inheritedTrash, "parents": ["account_root"],
                "version": String(7 + submissions), "capabilities": ["canUntrash": canRestore, "canTrash": canTrash]]
            row["mimeType"] = folder ? "application/vnd.google-apps.folder" : "text/plain"
            if !folder {
                row["size"] = "20"
                row["headRevisionId"] = "restore_head"
            }
            return row
        }
    }

    @Test func workspacePDFAddressRequiresTheSelectedDocumentAndRevision() {
        let mime = "application/vnd.google-apps.document"
        func accepted(_ address: String) -> URL? {
            GoogleDriveWorkspacePDFExport.checkedAddress(address, fileID: "file_fixture", mimeType: mime, revisionID: "revision_2")
        }
        let direct = "https://docs.google.com/document/d/file_fixture/export?format=pdf&revision=revision_2"
        let legacy = "https://docs.google.com/feeds/download/documents/export/Export?id=file_fixture&revision=revision_2&exportFormat=pdf"
        #expect(accepted(direct)?.absoluteString == direct)
        #expect(accepted(legacy)?.absoluteString == legacy)
        for address in [
            direct.replacingOccurrences(of: "https", with: "http"),
            direct.replacingOccurrences(of: "docs.google.com", with: "docs.google.com.example.org"),
            direct.replacingOccurrences(of: "docs.google.com", with: "anonymous@docs.google.com"),
            direct.replacingOccurrences(of: "file_fixture", with: "different_file"),
            direct.replacingOccurrences(of: "revision_2", with: "different_revision"),
            direct.replacingOccurrences(of: "/export", with: "/edit"),
            direct.replacingOccurrences(of: "format=pdf", with: "format=docx"),
            direct + "&revision=revision_other", direct + "&redirect_uri=https://example.org",
            direct + "#other", legacy.replacingOccurrences(of: "id=file_fixture", with: "id=foreign_file"),
        ] {
            #expect(accepted(address) == nil)
        }
    }

    @Test func driveCommentsKeepsPlainTextAndMarksAnIncompleteList() throws {
        let input = Data(#"""
            {"kind":"drive#commentList","comments":[
                {"id":"open","author":{"displayName":"Generated Reader","emailAddress":"ignored@example.invalid"},
                 "content":"<b>Plain text</b>\r\nNext line","htmlContent":"<iframe>Ignored</iframe>","resolved":false,
                 "createdTime":"2026-04-01T09:00:00.456Z"},
                {"id":"done","content":"Resolved example","resolved":true},
                {"id":"deleted","content":"Ignore deleted","deleted":true},
                {"id":"open","content":"Ignore duplicate"},
                {"id":"unsafe","content":"Ignore \u202eemphasis"}
            ],"nextPageToken":"more"}
            """#.utf8)
        let report = try GoogleDriveCommentReport.decode(input)
        #expect(report.isPartial && report.entries.map(\.resolved) == [false, true])
        #expect(report.entries.first?.text == "<b>Plain text</b>\nNext line")
        #expect(report.entries.first?.author == "Generated Reader" && report.entries.first?.createdAt != nil)
        let empty = try GoogleDriveCommentReport.decode(Data(#"{"kind":"drive#commentList"}"#.utf8))
        #expect(empty.entries.isEmpty && !empty.isPartial)
        #expect(throws: GoogleDriveFailure.commentsUnavailable) {
            try GoogleDriveCommentReport.decode(Data(#"{"kind":"drive#replyList"}"#.utf8))
        }
    }

    @Test func driveAccessRequestsBindTheItemAndLimitDisplayedRoles() throws {
        let response = Data(#"""
            {"accessProposals":[
                {"fileId":"selected","proposalId":"first","requesterEmailAddress":"one@example.test",
                 "recipientEmailAddress":"another@example.test","createTime":"2026-12-01T18:00:20.123Z",
                 "rolesAndViews":[{"role":"reader","view":"published"},{"role":"writer"}]},
                {"fileId":"selected","proposalId":"second","rolesAndViews":[{"role":"future-role"}]}
            ],"nextPageToken":"next"}
            """#.utf8)
        let report = try GoogleDriveAccessRequests.decode(response, fileID: "selected")
        #expect(report.isPartial && report.entries.count == 1)
        #expect(report.entries.first?.requester == "one@example.test"
            && report.entries.first?.recipient == "another@example.test" && report.entries.first?.createdAt != nil)
        #expect(report.entries.first?.roles.map(\.kind) == [.reader, .writer])
        #expect(report.entries.first?.roles.map(\.isPublishedView) == [true, false])
        #expect(throws: GoogleDriveFailure.accessRequestsUnavailable) {
            try GoogleDriveAccessRequests.decode(response, fileID: "different")
        }
        let empty = try GoogleDriveAccessRequests.decode(Data("{}".utf8), fileID: "selected")
        #expect(empty.entries.isEmpty && !empty.isPartial)
        #expect(throws: GoogleDriveFailure.accessRequestsUnavailable) {
            try GoogleDriveAccessRequests.decode(Data(#"{"error":"denied"}"#.utf8), fileID: "selected")
        }
    }

    @Test func driveSharingKeepsReportedGrantsAndMarksAnIncompleteList() throws {
        let response = Data("""
            {"permissions":[
                {"id":"owner","type":"user","role":"owner","displayName":"Generated Owner","emailAddress":"owner@example.test"},
                {"id":"group","type":"group","role":"writer","displayName":"Generated Group","expirationTime":"2027-01-01T12:00:00.123Z",
                    "permissionDetails":[{"inherited":true},{"inherited":false}]},
                {"id":"link","type":"anyone","role":"reader","allowFileDiscovery":false,"view":"published"},
                {"id":"removed","type":"user","role":"reader","deleted":true},
                {"id":"future","type":"other","role":"reader"}
            ],"nextPageToken":"other-page"}
            """.utf8)
        let report = try GoogleDriveSharingReport.decode(response, inheritedPermissionsDisabled: true)
        #expect(report.isIncomplete && report.inheritedPermissionsDisabled == true)
        #expect(report.entries.map(\.role) == [.owner, .writer, .reader])
        #expect(report.entries[0].emailAddress == "owner@example.test" && report.entries[0].searchable == nil)
        #expect(report.entries[1].grant == .mixed && report.entries[1].expiresAt != nil)
        #expect(report.entries[2].searchable == false && report.entries[2].view == .published)
        let duplicate = Data(#"{"permissions":[{"id":"same","type":"user","role":"owner"},{"id":"same","type":"user","role":"writer"}]}"#.utf8)
        #expect(throws: GoogleDriveFailure.sharingDetailsUnavailable) {
            try GoogleDriveSharingReport.decode(duplicate, inheritedPermissionsDisabled: nil)
        }
        #expect(throws: GoogleDriveFailure.responseLimit) {
            try GoogleDriveSharingReport.decode(Data(count: GoogleDriveSharingReport.maximumBytes + 1), inheritedPermissionsDisabled: nil)
        }
    }

    @Test func sharedDrivesKeepPropertiesAndDownloadsInsideTheExactDrive() async throws {
        let local = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: local) }
        let attempt = try GoogleDriveOAuthAttempt(clientID: Self.client, port: 49321, state: "account-shared-drives",
            verifier: String(repeating: "c", count: 43))
        let consent = GoogleDriveAccountConsent(attempt: attempt)
        let callback = try consent.parseCallback(Self.returnURL(consent.redirectURL, state: attempt.state, fileID: nil,
            scope: GoogleDriveAccountConsent.scope))
        let transport = AccountTransport()
        await transport.allowAccountScope()
        let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
        let connected = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let myRoot = try await session.beginBrowser(from: connected)
        let myPage = try await session.browse(myRoot)
        let shared = try await session.beginSharedDrivesBrowser(from: myPage)
        let catalog = try await session.browse(shared)
        #expect(catalog.isSharedDriveBrowser && !catalog.isSharedWithMe && catalog.path == ["Shared Drives"])
        #expect(catalog.items.map(\.id) == ["team_drive"] && catalog.hasNextPage && !catalog.canAddChildren)
        await #expect(throws: GoogleDriveFailure.unsupportedItem) { try await session.navigate(from: catalog, to: .namePrefix("No")) }
        let pageTwo = try await session.navigate(from: catalog, to: .nextPage)
        let restricted = try #require(pageTwo.items.first)
        #expect(restricted.id == "restricted_drive" && !pageTwo.allowsOpeningFolder(restricted) && pageTwo.canGoToPreviousPage)
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.navigate(from: pageTwo, to: .child("restricted_drive"))
        }
        await #expect(throws: GoogleDriveFailure.changed) { try await session.navigate(from: catalog, to: .child("team_drive")) }
        let first = try await session.navigate(from: pageTwo, to: .previousPage)
        var team = try await session.navigate(from: first, to: .child("team_drive"))
        #expect(team.path == ["Shared Drives", "Team Drive"] && team.isIncomplete && team.canGoUp)
        #expect(team.items.map(\.id) == ["team_folder", "team_note", "team_image", "team_doc", "team_sheet"] && !team.canAddChildren)
        let separate = try await session.openChildInSeparateBrowser(id: "team_folder", from: team)
        let separateLocation = try #require(separate.browserPath.last)
        #expect(separate.path == team.path + ["Project"] && separateLocation.browserID != shared.browserID
            && separate.isSharedDriveBrowser && !separate.canAddChildren)
        let separateParent = try await session.navigate(from: separate, to: .parent)
        #expect(separateParent.path == team.path && separateParent.browserPath != team.browserPath
            && separateParent.items.map(\.id) == team.items.map(\.id) && !separateParent.canAddChildren)
        await session.closeBrowser(separateLocation.browserID)
        await #expect(throws: GoogleDriveFailure.changed) { try await session.browse(separateLocation) }
        await #expect(throws: GoogleDriveFailure.changed) { try await session.openChildInSeparateBrowser(id: "team_drive", from: first) }
        let filtered = try await session.navigate(from: team, to: .namePrefix("No"))
        #expect(filtered.namePrefix == "No" && filtered.items.map(\.id) == ["team_note"]
            && filtered.hasNextPage && filtered.isIncomplete && !filtered.canAddChildren)
        let filteredNext = try await session.navigate(from: filtered, to: .nextPage)
        #expect(filteredNext.namePrefix == "No" && filteredNext.number == 2 && filteredNext.items.isEmpty)
        let firstFiltered = try await session.navigate(from: filteredNext, to: .firstPage)
        #expect(firstFiltered.namePrefix == "No" && firstFiltered.number == 1 && firstFiltered.items.map(\.id) == ["team_note"])
        team = try await session.navigate(from: firstFiltered, to: .clearNameSearch)
        #expect(team.namePrefix == nil && team.items.count == 5)
        await #expect(throws: GoogleDriveFailure.changed) { try await session.selectedItemProperties(id: "team_note", in: filtered) }
        let file = try #require(team.items.first { $0.id == "team_note" })
        let picture = try #require(team.items.first { $0.id == "team_image" })
        let guide = try #require(team.items.first { $0.id == "team_doc" })
        let sheet = try #require(team.items.first { $0.id == "team_sheet" })
        #expect(file.canViewText && !file.canEditLocalCopy && file.canDownloadFile && !file.canPreviewImage && file.canBrowseVersions
            && !file.canDuplicateFile && file.starred == nil)
        #expect(picture.canPreviewImage && !picture.canViewText && !picture.canPreviewWorkspacePDF)
        #expect(guide.textRepresentation == .googleDocsMarkdown && guide.canPreviewWorkspacePDF && !guide.canDownloadFile && !guide.canEditLocalCopy)
        #expect(sheet.textRepresentation == .googleSheetsCSV && sheet.canPreviewWorkspacePDF && !sheet.canDownloadFile && !sheet.canEditLocalCopy)
        let properties = try await session.selectedItemProperties(id: file.id, in: team)
        let expectedChecksum = SHA256.hash(data: Self.sharedDriveBody).map { String(format: "%02x", $0) }.joined()
        #expect(properties.sharedDriveName == "Team Drive" && properties.containingFolder == team.path
            && properties.item.id == file.id && properties.item.byteCount == Self.sharedDriveBody.count && properties.createdAt != nil
            && properties.mediaType == "text/plain" && properties.canDownload == true
            && properties.ownedByAccount == nil && properties.canAddChildren == nil && !properties.item.canDownloadFile)
        #expect(properties.reportedSHA256 == expectedChecksum)
        let photo = try await session.selectedItemProperties(id: picture.id, in: team)
        #expect(photo.reportedSHA256 == nil && photo.media?.dimensions?.width == 1920 && photo.media?.dimensions?.height == 1080)
        #expect(photo.media?.clockwiseQuarterTurns == 1 && photo.media?.cameraMake == "Example" && photo.media?.cameraModel == nil)
        #expect(photo.media?.durationMilliseconds == nil)
        #expect(try await session.selectedItemProperties(id: guide.id, in: team).reportedSHA256 == nil)
        #expect(team.canReadSharing(of: file) && !filtered.canReadSharing(of: file))
        let sharing = try await session.selectedItemSharing(id: file.id, in: team)
        #expect(sharing.entries.count == 1 && sharing.entries.first?.grant == .inherited
            && sharing.entries.first?.role == .fileOrganizer && !sharing.isIncomplete)
        #expect(team.canReadComments(on: guide) && !team.canReadComments(on: file) && !filtered.canReadComments(on: guide))
        let comments = try await session.selectedItemComments(id: guide.id, in: team)
        #expect(comments.entries.map(\.text) == ["Generated Shared Drive comment."] && comments.entries.first?.resolved == true)
        #expect(await transport.bodyReads == 0)
        let fileLink = try await session.selectedBrowserLink(id: file.id, in: team)
        #expect(fileLink.absoluteString == "https://drive.google.com/file/d/team_note/view?resourcekey=shared-key")
        let folderLink = try await session.selectedBrowserLink(id: "team_folder", in: team)
        #expect(folderLink.absoluteString == "https://drive.google.com/drive/folders/team_folder")
        await #expect(throws: GoogleDriveFailure.browserLinkUnavailable) {
            try await session.selectedBrowserLink(id: picture.id, in: team)
        }
        let requests = await transport.requests.count
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.selectedItemProperties(id: "outside_drive_note", in: team)
        }
        await #expect(throws: GoogleDriveFailure.changed) { try await session.selectedItemProperties(id: "team_drive", in: catalog) }
        await #expect(throws: GoogleDriveFailure.unsupportedItem) { try await session.readTextSnapshot(id: "outside_drive_note", in: team) }
        await #expect(throws: GoogleDriveFailure.unsupportedItem) { try await session.readImageSnapshot(id: picture.id, in: team, asWorkspacePDF: true) }
        await #expect(throws: GoogleDriveFailure.unsupportedItem) { try await session.selectedBrowserLink(id: "outside_drive_note", in: team) }
        await #expect(throws: GoogleDriveFailure.changed) { try await session.selectedBrowserLink(id: "team_drive", in: catalog) }
        await #expect(throws: GoogleDriveFailure.changed) { try await session.setStarred(true, id: file.id, in: team) }
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.createFolder(named: "Refused", in: team, history: .init(stateDirectory: local))
        }
        let bodyReads = await transport.bodyReads
        #expect(await transport.requests.count == requests && bodyReads == 0)

        let journal = local.appendingPathComponent("history")
        let engine = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let occupied = local.appendingPathComponent("Occupied.txt"), fresh = local.appendingPathComponent("Download.txt")
        try Self.body.write(to: occupied, options: .withoutOverwriting)
        await #expect(throws: FileOperationFailure.conflict) {
            _ = try await session.prepareDownload(id: file.id, in: team, to: occupied, using: engine, chosenCloudRoots: [], retaining: true)
        }
        #expect(await transport.bodyReads == 0)
        #expect(try Data(contentsOf: occupied) == Self.body)
        let snapshot = try await session.readTextSnapshot(id: file.id, in: team)
        #expect(snapshot.sharedDriveName == "Team Drive" && snapshot.contents.encoded == Self.sharedDriveBody
            && snapshot.item.canViewText && !snapshot.item.canEditLocalCopy)
        let image = try await session.readImageSnapshot(id: picture.id, in: team)
        #expect(image.preview.width == 4 && image.preview.height == 3 && image.pdf == nil)
        let markdown = try await session.readTextSnapshot(id: guide.id, in: team)
        let csv = try await session.readTextSnapshot(id: sheet.id, in: team)
        let pdf = try await session.readImageSnapshot(id: guide.id, in: team, asWorkspacePDF: true)
        #expect(markdown.sharedDriveName == "Team Drive" && markdown.contents.encoded == Self.sharedWorkspaceMarkdown
            && markdown.item.textRepresentation == .googleDocsMarkdown && !markdown.item.canEditLocalCopy)
        #expect(csv.contents.encoded == Self.sharedWorkspaceCSV && csv.item.textRepresentation == .googleSheetsCSV)
        #expect(pdf.preview.pdfPageCount == 2 && pdf.pdf != nil && !pdf.item.canDownloadFile)
        #expect(await transport.exportReads == 3)
        let sharedPDF = local.appendingPathComponent("Team Guide.pdf")
        let pdfPlan = try await session.prepareWorkspacePDFExport(id: guide.id, in: team, to: sharedPDF, using: engine,
            chosenCloudRoots: [], retaining: true)
        #expect(!FileManager.default.fileExists(atPath: sharedPDF.path))
        let savedPDF = await engine.performReceivedFile(pdfPlan)
        #expect(savedPDF.result.disposition == .succeeded)
        let provider = try #require(CGDataProvider(url: sharedPDF as CFURL))
        let savedDocument = try #require(CGPDFDocument(provider))
        #expect(savedDocument.numberOfPages == 2)
        #expect(try sharedPDF.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
        let sharedOffice = local.appendingPathComponent("Team Guide.docx")
        let officePlan = try await session.prepareWorkspaceExport(.word, id: guide.id, in: team, to: sharedOffice,
            using: engine, chosenCloudRoots: [], retaining: true)
        let savedOffice = await engine.performReceivedFile(officePlan)
        #expect(savedOffice.result.disposition == .succeeded)
        #expect(try Data(contentsOf: sharedOffice) == Self.generatedOfficePackage(.word))
        #expect(try sharedOffice.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
        await transport.moveSharedDriveDocumentOnNextExport()
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.prepareWorkspacePDFExport(id: guide.id, in: team, to: local.appendingPathComponent("Changed.pdf"),
                using: engine, chosenCloudRoots: [], retaining: true)
        }
        #expect(await transport.exportReads == 6)
        #expect(!FileManager.default.fileExists(atPath: local.appendingPathComponent("Changed.pdf").path))
        let plan = try await session.prepareDownload(id: file.id, in: team, to: fresh, using: engine, chosenCloudRoots: [], retaining: true)
        let result = await engine.performReceivedFile(plan)
        #expect(result.result.disposition == .succeeded)
        #expect(try Data(contentsOf: fresh) == Self.sharedDriveBody)
        #expect(try fresh.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
        let cold = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let undone = await cold.undo(recordID: try #require(result.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: fresh.path))

        await transport.corruptSharedDriveNoteOnNextBodyRead()
        await #expect(throws: GoogleDriveFailure.changed) {
            _ = try await session.prepareDownload(id: file.id, in: team, to: fresh, using: engine, chosenCloudRoots: [], retaining: true)
        }
        #expect(!FileManager.default.fileExists(atPath: fresh.path))
        await transport.moveSharedDriveNoteOnNextBodyRead()
        await #expect(throws: GoogleDriveFailure.changed) {
            _ = try await session.prepareDownload(id: file.id, in: team, to: fresh, using: engine, chosenCloudRoots: [], retaining: true)
        }
        await #expect(throws: GoogleDriveFailure.changed) { try await session.selectedBrowserLink(id: file.id, in: team) }
        #expect(await transport.bodyReads == 5)
        #expect(!FileManager.default.fileExists(atPath: fresh.path))
        await #expect(throws: GoogleDriveFailure.changed) { try await session.selectedItemProperties(id: file.id, in: team) }

        let folder = try await session.navigate(from: team, to: .child("team_folder"))
        #expect(folder.path == ["Shared Drives", "Team Drive", "Project"] && folder.items.isEmpty && !folder.isIncomplete)
        let child = try #require(folder.browserPath.last)
        let back = try await session.navigate(from: folder, to: .parent)
        #expect(back.browserPath == team.browserPath)
        await transport.moveSharedDriveFolderAfterListing()
        await #expect(throws: GoogleDriveFailure.changed) { try await session.browse(child) }
        await #expect(throws: GoogleDriveFailure.changed) { try await session.openChildInSeparateBrowser(id: "team_folder", from: back) }
        #expect(try await session.navigate(from: myPage, to: .currentPage).items.map(\.id) == ["account_note"])
        await session.closeBrowser(shared.browserID)
        await #expect(throws: GoogleDriveFailure.changed) { try await session.browse(shared) }
    }

    @Test func rememberedAccountRestoresOnlyItsClientScopeAndProviderAccount() async throws {
        let backend = GeneratedLoginKeychain()
        let vault = try GoogleDriveAccountVault(clientID: Self.client, service: "generated-drive", backend: backend)
        let otherClient = "002-generated.apps.googleusercontent.com"
        let otherVault = try GoogleDriveAccountVault(clientID: otherClient, service: "generated-drive", backend: backend)
        let attempt = try GoogleDriveOAuthAttempt(clientID: Self.client, port: 49321, state: "remember-account",
            verifier: String(repeating: "c", count: 43))
        let consent = GoogleDriveAccountConsent(attempt: attempt)
        let callback = try consent.parseCallback(Self.returnURL(consent.redirectURL, state: attempt.state, fileID: nil, scope: nil))
        let box = AccountTransport()
        await box.allowAccountScope()
        func newSession() -> GoogleDriveSession {
            .init(transport: .init { request, limit in try await box.send(request, limit: limit) })
        }
        let first = newSession()
        #expect(try await first.resumeAccount(clientID: Self.client, clientSecret: nil, from: vault) == nil)
        let admitted = try await first.connectAccount(consent, callback: callback, clientSecret: nil)
        #expect(admitted.accountNickname == nil)
        let identity = try #require(admitted.reconnectIdentity)
        try await first.rememberAccount(in: vault)
        let readsBeforeShortcuts = backend.credentialReadCount
        let initialShortcut = try #require(try await vault.savedShortcut())
        #expect(initialShortcut.nickname == nil)
        #expect(try await otherVault.savedShortcut() == nil)
        #expect(backend.credentialReadCount == readsBeforeShortcuts)
        await first.disconnect()
        #expect(try await otherVault.rememberedAccount(for: otherClient) == nil)
        let restored = newSession()
        let resumed = try await restored.resumeAccount(clientID: Self.client, clientSecret: nil, from: vault,
            matching: identity, nickname: "  Studio Drive\n ", shortcut: initialShortcut)
        #expect(resumed?.showsAccountDrive == true && resumed?.reconnectIdentity == identity
            && resumed?.accountNickname == "Studio Drive")
        #expect(try await vault.rememberedAccount(for: Self.client)?.nickname == "Studio Drive")
        let renamedShortcut = try #require(try await vault.savedShortcut())
        #expect(renamedShortcut.nickname == "Studio Drive" && renamedShortcut != initialShortcut)
        #expect(try await restored.matchesSavedAccount(renamedShortcut, in: vault))
        let readsBeforeRetiredShortcut = backend.credentialReadCount
        await #expect(throws: GoogleDriveFailure.accountCredentialUnavailable) {
            try await newSession().resumeAccount(clientID: Self.client, clientSecret: nil, from: vault, shortcut: initialShortcut)
        }
        #expect(backend.credentialReadCount == readsBeforeRetiredShortcut)
        await restored.disconnect()
        let reopened = try await newSession().resumeAccount(clientID: Self.client, clientSecret: nil, from: vault, matching: identity)
        #expect(reopened?.accountNickname == "Studio Drive")
        let differentVault = try GoogleDriveAccountVault(clientID: Self.client, service: "generated-different-drive", backend: backend)
        let differentAccount = try GoogleDriveRememberedAccount(account: "different-generated-account", refreshToken: "generated-refresh", expires: nil)
        try await differentVault.remember(differentAccount, for: Self.client)
        await #expect(throws: GoogleDriveFailure.accountChanged) {
            try await newSession().resumeAccount(clientID: Self.client, clientSecret: nil, from: differentVault, matching: identity)
        }
        #expect(await box.requests.filter { $0 == "refresh" }.count == 2)
        #expect(await box.requests.filter { $0 == "token" }.count == 1)
        let roots = await box.requests.filter { $0 == "root" }.count
        await box.changeReturnedAccount()
        let changed = newSession()
        await #expect(throws: GoogleDriveFailure.accountChanged) {
            try await changed.connectAccount(consent, callback: callback, clientSecret: nil, matching: identity)
        }
        await #expect(throws: GoogleDriveFailure.accountChanged) {
            try await changed.resumeAccount(clientID: Self.client, clientSecret: nil, from: vault,
                matching: identity, nickname: "Wrong account name")
        }
        #expect(await box.requests.filter { $0 == "root" }.count == roots)
        #expect(try await vault.rememberedAccount(for: Self.client)?.nickname == "Studio Drive")
        try await vault.forgetAccount()
        #expect(try await vault.savedShortcut() == nil)
        #expect(try await changed.resumeAccount(clientID: Self.client, clientSecret: nil, from: vault) == nil)
    }

    @Test func savedGoogleAccountsCanBeOpenedRenamedAndForgottenIndependently() async throws {
        let backend = GeneratedLoginKeychain()
        let name = "generated-multiple-accounts"
        let writer = try GoogleDriveAccountVault(clientID: Self.client, service: name, backend: backend)
        let cold = try GoogleDriveAccountVault(clientID: Self.client, service: name, backend: backend)
        let work = try GoogleDriveRememberedAccount(account: "generated-account", refreshToken: "work-refresh",
            expires: nil, nickname: "Work")
        let personal = try GoogleDriveRememberedAccount(account: "different-generated-account", refreshToken: "personal-refresh",
            expires: nil, nickname: "Personal")
        let workShortcut = try await writer.remember(work, for: Self.client)
        let personalShortcut = try await writer.remember(personal, for: Self.client)
        let reads = backend.credentialReadCount
        #expect(try await cold.savedShortcuts() == [personalShortcut, workShortcut])
        #expect(backend.credentialReadCount == reads)
        #expect(workShortcut.id != personalShortcut.id)
        await #expect(throws: GoogleDriveFailure.accountCredentialUnavailable) { try await cold.rememberedAccount(for: Self.client) }
        #expect(backend.credentialReadCount == reads)
        #expect(try await cold.rememberedAccount(for: Self.client, matching: workShortcut) == work)
        #expect(try await cold.rememberedAccount(for: Self.client, matching: personalShortcut) == personal)

        await #expect(throws: GoogleDriveFailure.accountChanged) {
            try await writer.remember(personal, for: Self.client, updating: workShortcut)
        }
        let renamed = try await writer.rename(workShortcut, to: "Work Drive")
        #expect(renamed.id == workShortcut.id && renamed.nickname == "Work Drive")
        let beforeStaleRead = backend.credentialReadCount
        await #expect(throws: GoogleDriveFailure.accountCredentialUnavailable) {
            try await cold.rememberedAccount(for: Self.client, matching: workShortcut)
        }
        #expect(backend.credentialReadCount == beforeStaleRead)
        let renewedWork = try GoogleDriveRememberedAccount(account: work.account, refreshToken: "work-renewed",
            expires: nil, nickname: work.nickname)
        try await writer.replace(work, with: renewedWork, for: Self.client, id: workShortcut.id)
        let currentWork = try #require(try await cold.savedShortcut(id: workShortcut.id))
        #expect(currentWork.nickname == "Work Drive")
        #expect(try await cold.rememberedAccount(for: Self.client, matching: currentWork)?.refreshToken == "work-renewed")
        try await writer.forgetAccount(matching: currentWork)
        #expect(try await cold.savedShortcuts() == [personalShortcut])
        #expect(try await cold.rememberedAccount(for: Self.client, matching: personalShortcut) == personal)
    }

    @Test func anotherGoogleAccountDoesNotDuplicateTheLegacyShortcut() async throws {
        struct LegacyRecord: Encodable {
            let version = 1
            let clientScope: Data
            let account: GoogleDriveRememberedAccount
        }
        let backend = GeneratedLoginKeychain()
        let service = "generated-legacy-drive"
        let key = service + "\0" + Self.client + "\0" + GoogleDriveAccountConsent.scope
        let digest = Data(SHA256.hash(data: Data(key.utf8)))
        let bytes = Array(digest.prefix(16))
        let legacyID = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                                  bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
        let work = try GoogleDriveRememberedAccount(account: "generated-work", refreshToken: "legacy-refresh", expires: nil, nickname: "Work")
        let legacy = LoginKeychainItem(id: legacyID, bindingDigest: digest)
        try backend.writeVersioned(service: service, item: legacy, replacing: nil,
            bytes: JSONEncoder().encode(LegacyRecord(clientScope: digest, account: work)), label: "Traverse Google Drive — Work")
        let vault = try GoogleDriveAccountVault(clientID: Self.client, service: service, backend: backend)
        let original = try #require(try await vault.savedShortcut())
        #expect(original.id == legacyID && original.nickname == "Work")
        #expect(try await vault.remember(work, for: Self.client) == original)
        let differentGrant = try GoogleDriveRememberedAccount(account: work.account, refreshToken: "unselected-refresh", expires: nil, nickname: "Redundant")
        await #expect(throws: GoogleDriveFailure.accountCredentialUnavailable) {
            try await vault.remember(differentGrant, for: Self.client)
        }
        let personal = try GoogleDriveRememberedAccount(account: "generated-personal", refreshToken: "personal-refresh", expires: nil,
            nickname: "Personal")
        let second = try await vault.remember(personal, for: Self.client)
        #expect(try await vault.savedShortcuts() == [second, original])
        #expect(try await vault.rememberedAccount(for: Self.client, matching: original) == work)
        try await vault.forgetAccount(matching: original)
        #expect(try await vault.savedShortcuts() == [second])
    }

    @Test func sessionOnlyAccountOffersAChoiceAndDoesNotReplaceSavedSignIn() async throws {
        let backend = GeneratedLoginKeychain()
        let vault = try GoogleDriveAccountVault(clientID: Self.client, service: "generated-drive", backend: backend)
        let saved = try GoogleDriveRememberedAccount(account: "generated-account", refreshToken: "saved-session", expires: nil,
            nickname: "Saved account")
        try await vault.remember(saved, for: Self.client)
        let attempt = try GoogleDriveOAuthAttempt(clientID: Self.client, port: 49321, state: "choose-an-account",
            verifier: String(repeating: "c", count: 43))
        let consent = GoogleDriveAccountConsent(attempt: attempt, mode: .sessionOnly)
        let authorization = try #require(URLComponents(url: consent.authorizationURL, resolvingAgainstBaseURL: false))
        let fields = Dictionary(uniqueKeysWithValues: try #require(authorization.queryItems).map { ($0.name, $0.value) })
        #expect(authorization.host == "accounts.google.com" && fields["access_type"] == "online"
            && fields["prompt"] == "select_account consent" && fields["code_challenge_method"] == "S256"
            && fields["scope"] == GoogleDriveAccountConsent.scope && fields["login_hint"] == nil)
        let callback = try consent.parseCallback(Self.returnURL(consent.redirectURL, state: attempt.state, fileID: nil, scope: nil))
        let transport = AccountTransport()
        await transport.allowAccountScope()
        await transport.changeReturnedAccount()
        await transport.setDisplayName("Generated Second Account")
        let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
        let page = try await session.connectAccount(consent, callback: callback, clientSecret: nil, nickname: "Just this session")
        #expect(page.showsAccountDrive && page.accountDisplayName == "Generated Second Account"
            && page.accountNickname == "Just this session")
        await #expect(throws: GoogleDriveFailure.accountCredentialUnavailable) {
            try await session.rememberAccount(in: vault)
        }
        await session.disconnect()
        #expect(try await vault.rememberedAccount(for: Self.client) == saved)
        #expect(await transport.requests.filter { $0 == "refresh" }.isEmpty)
    }

    @Test func staleRememberedAccountCannotReplaceANewerCredentialOrRestoreAfterForget() async throws {
        let backend = GeneratedLoginKeychain()
        let first = try GoogleDriveAccountVault(clientID: Self.client, service: "generated-drive", backend: backend)
        let second = try GoogleDriveAccountVault(clientID: Self.client, service: "generated-drive", backend: backend)
        let original = try GoogleDriveRememberedAccount(account: "generated-account", refreshToken: "original", expires: nil)
        let newer = try GoogleDriveRememberedAccount(account: "generated-account", refreshToken: "newer", expires: nil)
        let stale = try GoogleDriveRememberedAccount(account: "generated-account", refreshToken: "stale", expires: nil)
        try await first.remember(original, for: Self.client)
        let captured = try #require(try await second.rememberedAccount(for: Self.client))
        try await first.replace(original, with: newer, for: Self.client)
        await #expect(throws: GoogleDriveFailure.accountCredentialUnavailable) {
            try await second.replace(captured, with: stale, for: Self.client)
        }
        await #expect(throws: GoogleDriveFailure.accountCredentialUnavailable) {
            try await second.remember(stale, for: Self.client)
        }
        #expect(try await first.rememberedAccount(for: Self.client) == newer)
        try await first.forgetAccount()
        await #expect(throws: GoogleDriveFailure.accountCredentialUnavailable) {
            try await second.replace(newer, with: stale, for: Self.client)
        }
        #expect(try await first.rememberedAccount(for: Self.client) == nil)
    }

    @Test func accountTabsRenewOnDemandAndShareTheCheckedGrant() async throws {
        let box = AccountTransport(initialExpiry: 10)
        await box.allowAccountScope()
        let session = GoogleDriveSession(transport: .init { request, limit in try await box.send(request, limit: limit) })
        let attempt = try GoogleDriveOAuthAttempt(clientID: Self.client, port: 49321, state: "renew-current-account",
            verifier: String(repeating: "y", count: 43))
        let consent = GoogleDriveAccountConsent(attempt: attempt)
        let callback = try consent.parseCallback(Self.returnURL(consent.redirectURL, state: attempt.state, fileID: nil, scope: nil))
        let initial = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let first = try await session.beginBrowser(from: initial)
        let second = try await session.beginBrowser(from: initial)
        #expect(await box.requests.filter { $0 == "refresh" }.isEmpty)
        await box.setDisplayName("  Updated Work  ")
        await box.setDisplayEmail("work@example.invalid")
        await box.setQuota(usage: "2097152", limit: nil)
        async let firstPage = session.browse(first)
        async let secondPage = session.browse(second)
        let pages = try await (firstPage, secondPage)
        #expect(pages.0.browserPath == [first] && pages.1.browserPath == [second])
        #expect(pages.0.accountDisplayName == "Updated Work" && pages.1.accountDisplayName == "Updated Work")
        #expect(pages.0.accountStorage?.usedBytes == 2_097_152 && pages.0.accountStorage?.limitBytes == nil
            && pages.1.accountStorage == pages.0.accountStorage)
        #expect(await box.requests.filter { $0 == "refresh" }.count == 1)
        #expect(await box.requests.filter { $0 == "token" }.count == 1)
        let text = try await session.readTextSnapshot(id: "account_note", in: pages.0)
        #expect(text.contents.encoded == Self.body)
        #expect(await box.requests.filter { $0 == "refresh" }.count == 1)

        await session.disconnect()
        await box.setDisplayName("Unusable\nlabel")
        await box.setQuota(usage: "-1", limit: "96226200211866370000")
        let reconnected = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        #expect(reconnected.accountDisplayName == "work@example.invalid" && reconnected.accountStorage == nil)
        await session.disconnect()
        await box.setDisplayEmail("work @example.invalid")
        let withoutLabel = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        #expect(withoutLabel.accountDisplayName == nil)
        let other = try await session.beginBrowser(from: withoutLabel)
        await box.changeReturnedAccount()
        let previouslyListed = await box.listings
        await #expect(throws: GoogleDriveFailure.accountChanged) { try await session.browse(other) }
        #expect(await box.listings == previouslyListed)
    }

    @Test func folderPaginationReachesLaterPagesAndKeepsABoundedWayBack() async throws {
        let box = AccountTransport(pages: 40)
        await box.allowAccountScope()
        let session = GoogleDriveSession(transport: .init { request, limit in try await box.send(request, limit: limit) })
        let attempt = try GoogleDriveOAuthAttempt(clientID: Self.client, port: 49321, state: "later-folder-pages",
            verifier: String(repeating: "h", count: 43))
        let consent = GoogleDriveAccountConsent(attempt: attempt)
        let callback = try consent.parseCallback(Self.returnURL(consent.redirectURL, state: attempt.state, fileID: nil, scope: nil))
        let original = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let root = try await session.beginBrowser(from: original)
        var page = try await session.browse(root)
        for number in 2...40 {
            try #require(page.hasNextPage && !page.isIncomplete)
            page = try await session.navigate(from: page, to: .nextPage)
            try #require(page.number == number && page.browserPath == [root])
        }
        #expect(!page.hasNextPage && !page.isIncomplete)
        for _ in 1..<32 { page = try await session.navigate(from: page, to: .previousPage) }
        #expect(page.number == 9 && !page.canGoToPreviousPage)
        let oldestCached = page
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.navigate(from: oldestCached, to: .previousPage)
        }
        page = try await session.navigate(from: page, to: .firstPage)
        #expect(page.number == 1 && page.hasNextPage && !page.canGoToPreviousPage)
    }

    @Test func nameSearchBindsTheProviderPredicateToTheCheckedFolderAndPages() async throws {
        let box = AccountTransport(pages: 2)
        await box.allowAccountScope()
        let session = GoogleDriveSession(transport: .init { request, limit in try await box.send(request, limit: limit) })
        let attempt = try GoogleDriveOAuthAttempt(clientID: Self.client, port: 49321, state: "folder-prefix-search",
            verifier: String(repeating: "k", count: 43))
        let consent = GoogleDriveAccountConsent(attempt: attempt)
        let callback = try consent.parseCallback(Self.returnURL(consent.redirectURL, state: attempt.state, fileID: nil, scope: nil))
        let admitted = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let root = try await session.beginBrowser(from: admitted)
        let ordinary = try await session.browse(root)
        let prefix = #"Team's \+"#
        let first = try await session.navigate(from: ordinary, to: .namePrefix(prefix))
        #expect(first.namePrefix == prefix && first.canAddChildren == false && first.browserPath == [root])
        #expect(first.items.map(\.id) == ["account_prefix"] && first.hasNextPage)
        let second = try await session.navigate(from: first, to: .nextPage)
        #expect(second.namePrefix == prefix && second.number == 2 && !second.hasNextPage)
        #expect(await box.searches == 2)
        #expect(await box.bodyReads == 0)
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.navigate(from: second, to: .namePrefix("invalid\nname"))
        }
        let resumed = try await session.navigate(from: second, to: .clearNameSearch)
        #expect(resumed.namePrefix == nil && resumed.number == 1 && resumed.canAddChildren)
        #expect(resumed.items.map(\.id) == ["account_note"])
    }

    @Test func selectedSnapshotUsesTheSameAccountAndRechecksVersion() async throws {
        let first = try Self.picker(state: "first-attempt")
        let second = try Self.picker(state: "second-attempt")
        let returned = try first.parseCallback(Self.returnURL(first.redirectURL, state: first.state))
        let other = try second.parseCallback(Self.returnURL(second.redirectURL, state: second.state))
        let transport = Transport()
        let session = GoogleDriveSession(transport: .init { request, limit in
            try await transport.send(request, limit: limit)
        })

        await #expect(throws: GoogleDriveFailure.invalidCallback) { try await session.addSelectedFile(second, callback: returned) }
        #expect(await transport.requests.isEmpty)
        let items = try await session.addSelectedFile(first, callback: returned)
        #expect(items.map(\.id) == ["selected_1"])
        #expect(items.first?.canViewText == true)
        await #expect(throws: GoogleDriveFailure.unsupportedItem) { try await session.readTextSnapshot(id: "unclicked") }
        let document = try await session.readTextSnapshot(id: "selected_1")
        #expect(document.contents.text == "Generated Drive note\n")

        await transport.changeDuringRead()
        await #expect(throws: GoogleDriveFailure.changed) { try await session.readTextSnapshot(id: "selected_1") }
        await transport.changeAccount()
        await #expect(throws: GoogleDriveFailure.accountChanged) { try await session.addSelectedFile(second, callback: other) }
        #expect(await transport.requests.filter { $0 == "metadata" }.count == 5)
        await session.disconnect()
        await #expect(throws: GoogleDriveFailure.unsupportedItem) { try await session.readTextSnapshot(id: "selected_1") }
    }

    @Test func driveQuotaResponsesDoNotLookLikeDeniedAccess() async throws {
        let drive = URLRequest(url: try #require(URL(string: "https://www.googleapis.com/drive/v3/files")))
        let other = URLRequest(url: try #require(URL(string: "https://www.googleapis.com/other")))
        let quota = Data(#"{"error":{"code":403,"errors":[{"reason":"userRateLimitExceeded"}]}}"#.utf8)
        let denied = Data(#"{"error":{"code":403,"errors":[{"reason":"insufficientFilePermissions"}]}}"#.utf8)
        let mixed = Data(#"{"error":{"code":403,"errors":[{"reason":"rateLimitExceeded"},{"reason":"forbidden"}]}}"#.utf8)
        let cases: [(URLRequest, Int, Data, GoogleDriveFailure)] = [
            (drive, 429, Data(), .rateLimited),
            (drive, 403, quota, .rateLimited),
            (drive, 403, denied, .authorizationRefused),
            (drive, 403, mixed, .authorizationRefused),
            (drive, 403, quota + Data(repeating: 32, count: 8_192), .authorizationRefused),
            (other, 403, quota, .authorizationRefused),
            (drive, 401, quota, .approvalExpired),
        ]
        for (request, status, body, expected) in cases {
            let transport = GoogleDriveHTTPTransport(responding: { _, _ in .init(status: status, body: body) })
            await #expect(throws: expected) { try await transport.send(request, limit: 32) }
        }
    }

    @Test func driveQuotaPauseBlocksNewRequestsAndDoesNotResubmit() async throws {
        final class Clock: @unchecked Sendable {
            private let start = ContinuousClock.now
            private let lock = NSLock()
            private var advance = Duration.zero
            var now: ContinuousClock.Instant { lock.withLock { start.advanced(by: advance) } }
            func move(by duration: Duration) { lock.withLock { advance += duration } }
        }
        actor Responses {
            private(set) var methods: [String] = []
            func next(_ request: URLRequest) throws -> GoogleDriveHTTPTransport.Response {
                if request.url?.host == "oauth2.googleapis.com" { return .init(status: 200, body: Data()) }
                methods.append(request.httpMethod ?? "")
                switch methods.count {
                case 1: return .init(status: 429, body: Data(), retryAfter: "37")
                case 2:
                    let quota = Data(#"{"error":{"code":403,"errors":[{"reason":"userRateLimitExceeded"}]}}"#.utf8)
                    return .init(status: 403, body: quota)
                default: return .init(status: 200, body: Data("Fresh listing".utf8))
                }
            }
        }
        let clock = Clock(), responses = Responses()
        let transport = GoogleDriveHTTPTransport(monotonicNow: { clock.now }, responding: { request, _ in try await responses.next(request) })
        let collection = try #require(URL(string: "https://www.googleapis.com/drive/v3/files"))
        let listing = URLRequest(url: collection)
        var write = URLRequest(url: collection.appendingPathComponent("synthetic_file"))
        write.httpMethod = "PATCH"
        let media = URLRequest(url: try #require(URL(string: "https://www.googleapis.com/drive/v3/files/synthetic_file?alt=media")))
        await #expect(throws: GoogleDriveFailure.rateLimitedFor(seconds: 37)) {
            try await transport.send(listing, limit: 32)
        }
        clock.move(by: .milliseconds(8_250))
        await #expect(throws: GoogleDriveFailure.rateLimitedFor(seconds: 29)) {
            try await transport.send(write, limit: 32)
        }
        await #expect(throws: GoogleDriveFailure.rateLimitedFor(seconds: 29)) {
            try await transport.receiveMedia(media, exactBytes: 1) { _, _ in Issue.record("A blocked read delivered bytes") }
        }
        let auth = URLRequest(url: try #require(URL(string: "https://oauth2.googleapis.com/token")))
        #expect(try await transport.send(auth, limit: 32).isEmpty)
        #expect(await responses.methods == ["GET"])

        clock.move(by: .milliseconds(28_750))
        await #expect(throws: GoogleDriveFailure.rateLimitedFor(seconds: 2)) {
            try await transport.send(listing, limit: 32)
        }
        clock.move(by: .seconds(2))
        #expect(try await transport.send(listing, limit: 32) == Data("Fresh listing".utf8))
        #expect(await responses.methods == ["GET", "GET", "GET"])
        #expect(GoogleDriveQuotaPause.retrySeconds("Thu, 01 Jan 1970 00:00:37 GMT", now: .init(timeIntervalSince1970: 10)) == 27)
        #expect(GoogleDriveQuotaPause.retrySeconds("-12", now: .now) == nil)
    }

    @Test func desktopCodeExchangeReportsOnlyRecognizedOAuthErrors() async throws {
        var request = URLRequest(url: try #require(URL(string: "https://oauth2.googleapis.com/token")))
        request.httpMethod = "POST"
        let cases: [(Int, String, GoogleDriveFailure)] = [
            (400, #"{"error":"invalid_request","error_description":"client_secret is missing."}"#, .desktopClientSecretRequired),
            (400, #"{"error":"invalid_grant","error_description":"Generated private description"}"#, .authorizationCodeRejected),
            (401, #"{"error":"invalid_client","error_description":"Generated private description"}"#, .desktopClientRefused),
            (400, #"{"error":"unrecognized","error_description":"Generated private description"}"#, .authorizationExchangeUnavailable),
            (503, #"{"error":"invalid_grant"}"#, .authorizationExchangeUnavailable),
        ]
        for (status, body, expected) in cases {
            let transport = GoogleDriveHTTPTransport(responding: { _, _ in .init(status: status, body: Data(body.utf8)) })
            await #expect(throws: expected) { try await transport.send(request, limit: 16 << 10) }
            #expect(!expected.userMessage.contains("Generated private description"))
        }
    }

    @Test func desktopClientSecretIsSentOnlyInTheTokenPOST() async throws {
        let value = "generated+test&value=%"
        let secret = try #require(GoogleDriveDesktopPicker.ClientSecret(value))
        let picker = try Self.picker(state: "desktop-credential")
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state))
        #expect(GoogleDriveDesktopPicker.ClientSecret("bad\nvalue") == nil)
        #expect(!String(reflecting: secret).contains(value) && Mirror(reflecting: secret).children.isEmpty)
        #expect(!picker.authorizationURL.absoluteString.contains("client_secret"))

        let transport = Transport()
        let session = GoogleDriveSession(transport: .init { request, limit in
            if request.url?.host == "oauth2.googleapis.com" {
                #expect(request.url?.absoluteString == "https://oauth2.googleapis.com/token")
                #expect(request.httpMethod == "POST")
                let body = try #require(request.httpBody)
                var form = URLComponents()
                form.percentEncodedQuery = String(decoding: body, as: UTF8.self)
                let fields = try #require(form.queryItems)
                #expect(fields.filter { $0.name == "client_secret" }.map(\.value) == [value])
                #expect(fields.first { $0.name == "code_verifier" }?.value == picker.verifier)
            } else {
                #expect(request.httpBody == nil)
                #expect(request.url?.query?.contains("client_secret") != true)
            }
            return try await transport.send(request, limit: limit)
        })
        let items = try await session.addSelectedFile(picker, callback: callback, clientSecret: secret)
        #expect(items.map(\.id) == ["selected_1"])
    }

    @Test func selectedGoogleDocUsesTheMarkdownExportAndChecksTheVersion() async throws {
        let transport = Transport(googleDoc: true)
        let session = GoogleDriveSession(transport: .init { request, limit in
            try await transport.send(request, limit: limit)
        })
        let picker = try Self.picker(state: "generated-docs")
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state))
        let files = try await session.addSelectedFile(picker, callback: callback)
        #expect(files.first?.textRepresentation == .googleDocsMarkdown && files.first?.byteCount == nil)
        let snapshot = try await session.readTextSnapshot(id: "selected_1")
        #expect(snapshot.contents.text == "# Generated Google document\n")
        #expect(await transport.requests.filter { $0 == "export" }.count == 1)
        #expect(await !transport.requests.contains("media"))
        await transport.changeDuringRead()
        await #expect(throws: GoogleDriveFailure.changed) { try await session.readTextSnapshot(id: "selected_1") }
    }

    @Test(arguments: [.googleSheetsCSV, .googleSlidesText] as [GoogleDriveSelectedItem.TextRepresentation])
    func selectedWorkspaceTextExportIsBoundedReadOnlyAndVersionChecked(representation: GoogleDriveSelectedItem.TextRepresentation) async throws {
        let sheets = representation == .googleSheetsCSV
        let contents = Data((sheets ? "Item,Value\r\nOne,=1+1\r\n" : "Generated presentation\nOne slide\n").utf8)
        let fixture = Transport.WorkspaceText(mimeType: "application/vnd.google-apps." + (sheets ? "spreadsheet" : "presentation"),
            export: sheets ? "text/csv" : "text/plain", contents: contents)
        let transport = Transport(workspaceText: fixture)
        let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
        let picker = try Self.picker(state: "generated-workspace-text")
        let returned = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state))
        let item = try #require(try await session.addSelectedFile(picker, callback: returned).first)
        #expect(item.textRepresentation == representation && item.canViewText && item.canPreviewWorkspacePDF)
        #expect(item.canEditLocalCopy == sheets && !item.canDownloadFile)
        #expect(await !transport.requests.contains("export"))
        #expect(try await session.readTextSnapshot(id: item.id).contents.encoded == contents)
        await transport.changeDuringRead()
        await #expect(throws: GoogleDriveFailure.changed) { try await session.readTextSnapshot(id: item.id) }
        #expect(await transport.requests.filter { $0 == "export" }.count == 2)
        #expect(await !transport.requests.contains("media"))
    }

    @Test func selectedImagePreviewRequiresMatchingBytesAndAnUnchangedDriveVersion() async throws {
        let png = try #require(Data(base64Encoded: Self.previewPNG))
        let transport = Transport(image: png)
        let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
        let picker = try Self.picker(state: "generated-image-preview")
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state))
        let selected = try #require(try await session.addSelectedFile(picker, callback: callback).first)
        #expect(selected.canPreviewImage && !selected.canViewText)
        #expect(await !transport.requests.contains("media"))
        let image = try await session.readImageSnapshot(id: selected.id).preview
        #expect(image.width == 4 && image.height == 3 && image.image.width == 4)
        await transport.setImageDigestAvailable(false)
        await #expect(throws: GoogleDriveFailure.imageChecksumUnavailable) { try await session.readImageSnapshot(id: selected.id) }
        #expect(await transport.requests.filter { $0 == "media" }.count == 1)

        await transport.setImageDigestAvailable(true)
        await transport.changeDuringRead()
        await #expect(throws: GoogleDriveFailure.changed) { try await session.readImageSnapshot(id: selected.id) }
        #expect(await transport.requests.filter { $0 == "media" }.count == 2)
    }

    private static func generatedWorkspacePDF() throws -> Data {
        let pdf = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: pdf as CFMutableData))
        var pageBounds = CGRect(x: 0, y: 0, width: 90, height: 120)
        let context = try #require(CGContext(consumer: consumer, mediaBox: &pageBounds, nil))
        for page in 0..<2 {
            context.beginPDFPage(nil)
            context.setFillColor(gray: page == 0 ? 0.4 : 0.7, alpha: 1)
            context.fill(CGRect(x: 10, y: 10, width: 40, height: 50))
            context.endPDFPage()
        }
        context.closePDF()
        return pdf as Data
    }

    @Test func selectedWorkspacePDFUsesAReadOnlyExportBoundToTheListedRevision() async throws {
        let transport = Transport(workspaceBinary: .init(mimeType: "application/vnd.google-apps.spreadsheet", contents: try Self.generatedWorkspacePDF()))
        let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
        let picker = try Self.picker(state: "generated-workspace-pdf")
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state))
        let selected = try #require(try await session.addSelectedFile(picker, callback: callback).first)
        #expect(selected.canPreviewWorkspacePDF && !selected.canPreviewImage && !selected.canDownloadFile)
        #expect(selected.textRepresentation == .googleSheetsCSV && selected.canEditLocalCopy)
        #expect(await !transport.requests.contains("pdf-export"))
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            _ = try await session.readImageSnapshot(id: "unclicked", asWorkspacePDF: true)
        }
        let result = try await session.readImageSnapshot(id: selected.id, asWorkspacePDF: true)
        #expect(result.preview.pdfPageCount == 2)
        let snapshot = try #require(result.pdf)
        let second = try await snapshot.renderPage(2)
        let firstPixels = try #require(result.preview.image.dataProvider?.data) as Data
        let secondPixels = try #require(second.image.dataProvider?.data) as Data
        #expect(firstPixels != secondPixels)
        await #expect(throws: ArchiveImagePreviewFailure.invalidImage) { try await snapshot.renderPage(3) }
        #expect(await transport.requests.filter { $0 == "pdf-export" }.count == 1)
        await transport.changeDuringRead()
        await #expect(throws: GoogleDriveFailure.changed) {
            _ = try await session.readImageSnapshot(id: selected.id, asWorkspacePDF: true)
        }
        #expect(await transport.requests.filter { $0 == "pdf-export" }.count == 2)
        #expect(await !transport.requests.contains("media"))
    }

    @Test func workspacePDFExportChecksLocalNameAndPreservesReceivedFileRecovery() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = root.appendingPathComponent("history")
        let engine = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let body = try Self.generatedWorkspacePDF()
        let transport = Transport(workspaceBinary: .init(mimeType: "application/vnd.google-apps.spreadsheet", contents: body))
        let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
        let picker = try Self.picker(state: "generated-workspace-pdf-copy")
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state))
        let selected = try #require(try await session.addSelectedFile(picker, callback: callback).first)
        let destination = root.appendingPathComponent("Export.pdf"), occupied = root.appendingPathComponent("Occupied.pdf")
        try Self.body.write(to: occupied, options: .withoutOverwriting)
        await #expect(throws: FileOperationFailure.conflict) {
            try await session.prepareWorkspacePDFExport(id: selected.id, in: nil, to: occupied, using: engine,
                chosenCloudRoots: [], retaining: true)
        }
        await #expect(throws: FileOperationFailure.invalidRequest) {
            try await session.prepareWorkspacePDFExport(id: selected.id, in: nil, to: root.appendingPathComponent("Wrong.txt"),
                using: engine, chosenCloudRoots: [], retaining: true)
        }
        #expect(await !transport.requests.contains("pdf-export"))
        let prepared = try await session.prepareWorkspacePDFExport(id: selected.id, in: nil, to: destination, using: engine,
            chosenCloudRoots: [], retaining: true)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        let result = await engine.performReceivedFile(prepared)
        #expect(result.result.disposition == .succeeded)
        #expect(try Data(contentsOf: destination) == body)
        #expect(try Data(contentsOf: occupied) == Self.body)
        #expect(try destination.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
        let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let undone = await cold.undo(recordID: try #require(result.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: destination.path))

        await transport.changeDuringRead()
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.prepareWorkspacePDFExport(id: selected.id, in: nil, to: destination, using: engine,
                chosenCloudRoots: [], retaining: true)
        }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(await transport.requests.filter { $0 == "pdf-export" }.count == 2)
        #expect(await !transport.requests.contains("media"))
    }

    @Test(arguments: [GoogleDriveWorkspaceExport.word, .excel, .powerPoint])
    func workspaceOfficeExportChecksKindLocalDestinationAndReturnedPackage(_ format: GoogleDriveWorkspaceExport) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = root.appendingPathComponent("history")
        let engine = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let (native, export) = switch format {
        case .word: ("document", "wordprocessingml.document")
        case .excel: ("spreadsheet", "spreadsheetml.sheet")
        case .powerPoint: ("presentation", "presentationml.presentation")
        case .pdf: throw GoogleDriveFailure.unsupportedItem
        }
        let body = Self.generatedOfficePackage(format)
        let transport = Transport(workspaceBinary: .init(mimeType: "application/vnd.google-apps." + native,
            contents: body, export: "application/vnd.openxmlformats-officedocument." + export))
        let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
        let picker = try Self.picker(state: "generated-workspace-office-copy")
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state))
        let selected = try #require(try await session.addSelectedFile(picker, callback: callback).first)
        #expect(selected.officeExport == format && !selected.canDownloadFile)
        let output = root.appendingPathComponent("Export." + format.filenameExtension)
        let occupied = root.appendingPathComponent("Occupied." + format.filenameExtension)
        try Self.body.write(to: occupied, options: .withoutOverwriting)
        func prepare(_ url: URL, as target: GoogleDriveWorkspaceExport) async throws -> ReceivedFilePlan {
            try await session.prepareWorkspaceExport(target, id: selected.id, in: nil, to: url, using: engine,
                chosenCloudRoots: [], retaining: true)
        }
        await #expect(throws: FileOperationFailure.conflict) {
            try await prepare(occupied, as: format)
        }
        let wrongFormat: GoogleDriveWorkspaceExport = format == .excel ? .word : .excel
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await prepare(root.appendingPathComponent("Wrong." + wrongFormat.filenameExtension), as: wrongFormat)
        }
        #expect(await !transport.requests.contains("office-export"))
        let plan = try await prepare(output, as: format)
        #expect(!FileManager.default.fileExists(atPath: output.path))
        let published = await engine.performReceivedFile(plan)
        #expect(published.result.disposition == .succeeded)
        #expect(try Data(contentsOf: output) == body && Data(contentsOf: occupied) == Self.body)
        #expect(try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
        let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let undone = await cold.undo(recordID: try #require(published.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output.path))
        await transport.corruptNextMedia()
        await #expect(throws: GoogleDriveFailure.workspaceExportUnavailable) { try await prepare(output, as: format) }
        await transport.changeDuringRead()
        await #expect(throws: GoogleDriveFailure.changed) { try await prepare(output, as: format) }
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(await transport.requests.filter { $0 == "office-export" }.count == 3)
    }

    private static func generatedOfficePackage(_ format: GoogleDriveWorkspaceExport) -> Data {
        let content = switch format {
        case .word: "word/document.xml"
        case .excel: "xl/workbook.xml"
        case .powerPoint: "ppt/presentation.xml"
        case .pdf: "unused"
        }
        return GeneratedZIP.bytes([.init("[Content_Types].xml"), .init("_rels/.rels"), .init(content)])
    }

    @Test func selectedDriveDownloadChecksLocalDestinationAndUsesMarkedColdUndo() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = root.appendingPathComponent("history")
        let engine = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let transport = Transport()
        let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
        let picker = try Self.picker(state: "generated-download")
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state))
        let selected = try #require(try await session.addSelectedFile(picker, callback: callback).first)
        #expect(selected.canDownloadFile)
        let destination = root.appendingPathComponent("Received.txt")
        let occupant = Data("Existing generated file".utf8)
        try occupant.write(to: destination, options: .withoutOverwriting)
        await #expect(throws: FileOperationFailure.conflict) {
            _ = try await session.prepareDownload(id: selected.id, to: destination, using: engine,
                chosenCloudRoots: [], retaining: true)
        }
        #expect(try Data(contentsOf: destination) == occupant)
        let fresh = root.appendingPathComponent("New received.txt")
        await #expect(throws: FileOperationFailure.cloudTextDestinationUnsupported) {
            _ = try await session.prepareDownload(id: selected.id, to: fresh, using: engine,
                chosenCloudRoots: [root], retaining: true)
        }
        let peer = root.appendingPathComponent("Destination pane", isDirectory: true)
        try FileManager.default.createDirectory(at: peer, withIntermediateDirectories: false)
        let observed = try await engine.observeLocalTextCopyDestination(peer)
        try FileManager.default.moveItem(at: peer, to: root.appendingPathComponent("Original pane", isDirectory: true))
        try FileManager.default.createDirectory(at: peer, withIntermediateDirectories: false)
        await #expect(throws: FileOperationFailure.destinationChanged) {
            _ = try await session.prepareDownload(id: selected.id, to: peer.appendingPathComponent("Received.txt"), using: engine,
                chosenCloudRoots: [], retaining: true, observing: observed)
        }
        #expect(await !transport.requests.contains("media"))

        let unchanged = try await engine.observeLocalTextCopyDestination(root)
        let plan = try await session.prepareDownload(id: selected.id, to: fresh, using: engine,
            chosenCloudRoots: [], retaining: true, observing: unchanged)
        let result = await engine.performReceivedFile(plan)
        #expect(result.result.disposition == .succeeded)
        #expect(try Data(contentsOf: fresh) == Self.body)
        #expect(try fresh.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
        let cold = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let undone = await cold.undo(recordID: try #require(result.recordID))
        #expect(undone.result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: fresh.path))

        await transport.changeDuringRead()
        await #expect(throws: GoogleDriveFailure.changed) {
            _ = try await session.prepareDownload(id: selected.id, to: fresh, using: engine,
                chosenCloudRoots: [], retaining: true)
        }
        #expect(await transport.requests.filter { $0 == "media" }.count == 2)
        #expect(!FileManager.default.fileExists(atPath: fresh.path))
    }

    @Test func largeDriveDownloadStagesAnonymouslyAndRefusesChangedBytes() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("private-state", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let journal = root.appendingPathComponent("history")
        let engine = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let body = Data(repeating: 0x65, count: (64 << 20) + 73)
        let transport = Transport(image: body)
        let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
        let picker = try Self.picker(state: "generated-large-download")
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state))
        let selected = try #require(try await session.addSelectedFile(picker, callback: callback).first)
        #expect(selected.canDownloadFile && selected.byteCount == body.count)
        let output = root.appendingPathComponent("Generated large.bin")
        await #expect(throws: GoogleDriveFailure.downloadStorageUnavailable) {
            _ = try await session.prepareDownload(id: selected.id, to: output, using: engine, chosenCloudRoots: [], retaining: true)
        }
        #expect(await !transport.requests.contains("media"))

        await transport.corruptNextMedia()
        await #expect(throws: GoogleDriveFailure.changed) {
            _ = try await session.prepareDownload(id: selected.id, to: output, using: engine,
                chosenCloudRoots: [], retaining: true, stagingIn: state)
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))

        let staging = state.appendingPathComponent("google-drive-download-staging", isDirectory: true)
        let unlinkedNames = [".record-lock", ".traverse-drive-download-v1"]
        #expect(try FileManager.default.contentsOfDirectory(atPath: staging.path).sorted() == unlinkedNames)
        let cancelled = Task {
            try await session.prepareDownload(id: selected.id, to: output, using: engine,
                chosenCloudRoots: [], retaining: true, stagingIn: state, receivedBytes: { _, _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                })
        }
        await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: staging.path).sorted() == unlinkedNames)

        let plan = try await session.prepareDownload(id: selected.id, to: output, using: engine,
            chosenCloudRoots: [], retaining: true, stagingIn: state)
        #expect(plan.logicalBytes == UInt64(body.count) && !FileManager.default.fileExists(atPath: output.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: staging.path).sorted() == unlinkedNames)
        let result = await engine.performReceivedFile(plan)
        #expect(result.result.disposition == .succeeded)
        #expect(try Data(contentsOf: output) == body)
        #expect(try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
        let cold = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let undone = await cold.undo(recordID: try #require(result.recordID))
        #expect(undone.result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: output.path))

        let unused = try await session.prepareDownload(id: selected.id, to: output, using: engine,
            chosenCloudRoots: [], retaining: true, stagingIn: state)
        await cold.discardUnusedReceivedFile(unused)
        await engine.discardUnusedReceivedFile(unused)
        await engine.discardUnusedReceivedFile(unused)
        let afterDiscard = await engine.performReceivedFile(unused)
        #expect(afterDiscard.result.items.first?.status == .failed(.invalidRequest) && afterDiscard.recordID == nil)
        #expect(!FileManager.default.fileExists(atPath: output.path))

        await transport.changeDuringRead()
        await #expect(throws: GoogleDriveFailure.changed) {
            _ = try await session.prepareDownload(id: selected.id, to: output, using: engine,
                chosenCloudRoots: [], retaining: true, stagingIn: state)
        }
        #expect(await transport.requests.filter { $0 == "media" }.count == 5)
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }

    @Test func driveDownloadGroupChecksAllNamesAndBodiesBeforeLocalPublication() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = root.appendingPathComponent("history")
        let engine = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let transport = Transport(downloadGroupFixtures: true)
        let session = GoogleDriveSession(transport: .init { try await transport.send($0, limit: $1) })
        let picker = try Self.picker(state: "generated-download-group", selection: .folder)
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state, fileID: "browse_root"))
        let selected = try await session.selectFolder(picker, callback: callback)
        let location = try await session.beginBrowser(from: selected)
        let page = try await session.browse(location)
        let ids = ["browse_text", "browse_group_second"]
        let items = try ids.map { id in try #require(page.items.first { $0.id == id }) }
        #expect(GoogleDriveSession.downloadGroupBytes(items) == Self.body.count + Self.secondBody.count)
        let output = items.map { root.appendingPathComponent($0.name) }

        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            _ = try await session.prepareDownloads(ids: [ids[0], ids[0]], in: page, to: root, using: engine,
                chosenCloudRoots: [], retaining: true)
        }
        try Data("Existing generated file".utf8).write(to: output[1], options: .withoutOverwriting)
        await #expect(throws: FileOperationFailure.conflict) {
            _ = try await session.prepareDownloads(ids: ids, in: page, to: root, using: engine,
                chosenCloudRoots: [], retaining: true)
        }
        #expect(await !transport.requests.contains("folder-media"))
        #expect(await !transport.requests.contains("second-media"))
        try FileManager.default.removeItem(at: output[1])

        await transport.moveSecondDownloadDuringRead(true)
        await #expect(throws: GoogleDriveFailure.changed) {
            _ = try await session.prepareDownloads(ids: ids, in: page, to: root, using: engine,
                chosenCloudRoots: [], retaining: true)
        }
        #expect(output.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        await transport.moveSecondDownloadDuringRead(false)
        await transport.moveFirstDownloadDuringSecondRead(true)
        await #expect(throws: GoogleDriveFailure.changed) {
            _ = try await session.prepareDownloads(ids: ids, in: page, to: root, using: engine,
                chosenCloudRoots: [], retaining: true)
        }
        #expect(output.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        await transport.moveFirstDownloadDuringSecondRead(false)
        let plans = try await session.prepareDownloads(ids: ids, in: page, to: root, using: engine,
            chosenCloudRoots: [], retaining: true)
        #expect(plans.map(\.destination) == output && output.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        let first = await engine.performReceivedFile(plans[0])
        let second = await engine.performReceivedFile(plans[1])
        #expect(first.result.disposition == .succeeded && second.result.disposition == .succeeded)
        #expect(try Data(contentsOf: output[0]) == Self.body && Data(contentsOf: output[1]) == Self.secondBody)
        for url in output { #expect(try url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil) }
        let cold = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let undone = await cold.undo(recordID: try #require(first.recordID))
        #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: output[0].path))
        #expect(try Data(contentsOf: output[1]) == Self.secondBody)
    }

    @Test func browserHandoffUsesOnlyTheCheckedGoogleViewerForTheSelectedID() async throws {
        let transport = Transport()
        let session = GoogleDriveSession(transport: .init { request, limit in
            try await transport.send(request, limit: limit)
        })
        let picker = try Self.picker(state: "generated-viewer")
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state))
        _ = try await session.addSelectedFile(picker, callback: callback)
        await #expect(throws: GoogleDriveFailure.unsupportedItem) { try await session.selectedBrowserLink(id: "unclicked") }

        await transport.setBrowserLink("https://docs.google.com/document/d/selected_1/edit?usp=drivesdk&resourcekey=generated-key")
        let document = try await session.selectedBrowserLink(id: "selected_1")
        #expect(document.absoluteString == "https://docs.google.com/document/d/selected_1/edit?resourcekey=generated-key")
        await transport.setBrowserLink("https://drive.google.com/open?id=selected_1&usp=sharing")
        let drive = try await session.selectedBrowserLink(id: "selected_1")
        #expect(drive.absoluteString == "https://drive.google.com/open?id=selected_1")

        for link in ["https://example.invalid/file/d/selected_1/view", "https://docs.google.com/document/d/another_id/edit",
                     "https://drive.google.com/open?id=selected_1&id=another_id",
                     "https://drive.google.com/file/d/selected_1/view?resourcekey=a&resourcekey=b"] {
            await transport.setBrowserLink(link)
            await #expect(throws: GoogleDriveFailure.browserLinkUnavailable) { try await session.selectedBrowserLink(id: "selected_1") }
        }
        #expect(await transport.requests.filter { $0 == "web-view" }.count == 6)
        #expect(await !transport.requests.contains("media"))
        #expect(await !transport.requests.contains("export"))
    }

    @Test func nativeDocsEditChecksGraphemeBoundariesAndEquivalentStyledRuns() throws {
        let before = try Self.docRevision(["A🧭e\u{0301}B\n"])
        let edit = try before.inserting(" reviewed ", atUTF16: 3)
        #expect(edit.tabID == "t.0" && edit.index == 4 && edit.endIndex == 14)
        #expect(edit.expectedText == "A🧭 reviewed e\u{0301}B")
        #expect(edit.beforeDigest == before.digest && edit.expectedDigest != before.digest)
        let readback = try Self.docRevision(["A🧭 reviewed ", "e\u{0301}B\n"], revision: "next")
        #expect(readback.digest == edit.expectedDigest && readback.revisionID == "next")
        let request = try before.batchRequest(for: edit)
        #expect(request.url?.absoluteString == "https://docs.googleapis.com/v1/documents/selected_1:batchUpdate" && request.httpMethod == "POST")
        let encoded = try #require(request.httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(body["writeControl"] as? [String: String] == ["requiredRevisionId": "previous", "writeMode": "EDIT"])
        let requests = try #require(body["requests"] as? [[String: [String: Any]]])
        try #require(requests.count == 2)
        #expect(requests[0]["insertText"]?["text"] as? String == " reviewed ")
        #expect(requests[0]["insertText"]?["location"] as? NSDictionary == ["tabId": "t.0", "index": 4] as NSDictionary)
        #expect(requests[1]["updateTextStyle"]?["fields"] as? String == "bold")
        #expect(requests[1]["updateTextStyle"]?["range"] as? NSDictionary == ["tabId": "t.0", "startIndex": 4, "endIndex": 14] as NSDictionary)
        #expect(throws: GoogleDriveFailure.changed) { try readback.batchRequest(for: edit) }
        let acknowledged = Data(#"{"documentId":"selected_1","replies":[{},{}],"writeControl":{"requiredRevisionId":"next"}}"#.utf8)
        #expect(before.acknowledgedRevision(acknowledged) == "next")
        #expect(readback.acknowledgedRevision(acknowledged) == nil)
        let suggestionChange = Data(#"{"documentId":"selected_1","replies":[{},{}],"writeControl":{"requiredRevisionId":"next"},"suggestionResponses":[{},{"createdSuggestionIds":["unexpected"]}]}"#.utf8)
        #expect(before.acknowledgedRevision(suggestionChange) == nil)
        let commentChange = Data(#"{"documentId":"selected_1","replies":[{},{}],"writeControl":{"requiredRevisionId":"next"},"commentUpdateState":"ALL_SAVED"}"#.utf8)
        #expect(before.acknowledgedRevision(commentChange) == nil)
        let changedStyle = try Self.docRevision(["A🧭 reviewed e\u{0301}B\n"], revision: "next", namedStyles: ["changed": true])
        #expect(changedStyle.digest != edit.expectedDigest)
        let append = try before.inserting(" end", atUTF16: before.text.utf16.count)
        #expect(append.expectedText == "A🧭e\u{0301}B end" && append.index == before.text.utf16.count + 1)
        for offset in [0, 2, 4, before.text.utf16.count + 1] {
            #expect(throws: GoogleDriveFailure.unsupportedItem) { try before.inserting("x", atUTF16: offset) }
        }
        #expect(throws: GoogleDriveFailure.unsupportedItem) { try before.inserting("\n", atUTF16: 3) }
        #expect(throws: GoogleDriveFailure.unsupportedItem) { try before.inserting(String(repeating: "x", count: 129), atUTF16: 3) }
        #expect(throws: GoogleDriveFailure.unsupportedItem) { try Self.docRevision(["Plain text\n"], bold: false) }
        #expect(throws: GoogleDriveFailure.unsupportedItem) { try Self.docRevision(["\n"]) }
        #expect(throws: GoogleDriveFailure.unsupportedItem) { try Self.docRevision(["Text with comments\n"], comments: ["generated"]) }
    }

    @Test func nativeDocsMiddleParagraphReplacementPreservesTheSurroundingSnapshot() throws {
        let surrounds = ("Unchanged 🧭 heading\n", "A separate final paragraph.\n")
        let before = try GoogleDocsTextRevision.decode(
            Self.docData(["Read 🧪 this\n"], revision: "previous", bold: nil, surrounding: surrounds), expecting: "selected_1")
        #expect(before.paragraphTexts == ["Unchanged 🧭 heading", "Read 🧪 this", "A separate final paragraph."])
        #expect(!before.canInsertText && before.canReplaceParagraph(at: 1) && before.canClearParagraph(at: 1))
        #expect(!before.canReplaceParagraph(at: 3))
        #expect(throws: GoogleDriveFailure.unsupportedItem) { try before.inserting("x", atUTF16: 3) }
        let replacement = "Rewrite e\u{0301} this."
        let edit = try before.replacingParagraph(with: replacement, at: 1)
        let offset = 1 + surrounds.0.utf16.count
        #expect(edit.index == offset && edit.removedLength == "Read 🧪 this".utf16.count && edit.historyVersion == 4)
        let request = try before.batchRequest(for: edit)
        let encoded = try #require(request.httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(body["writeControl"] as? [String: String] == ["requiredRevisionId": "previous", "writeMode": "EDIT"])
        let requests = try #require(body["requests"] as? [[String: [String: Any]]])
        try #require(requests.count == 3)
        #expect(requests[0]["deleteContentRange"]?["range"] as? NSDictionary ==
            ["tabId": "t.0", "startIndex": offset, "endIndex": offset + "Read 🧪 this".utf16.count] as NSDictionary)
        #expect(requests[1]["insertText"]?["location"] as? NSDictionary == ["tabId": "t.0", "index": offset] as NSDictionary)
        let unchangedSiblings = try GoogleDocsTextRevision.decode(
            Self.docData(["Rewrite ", "e\u{0301} this.\n"], revision: "next", bold: nil, surrounding: surrounds), expecting: "selected_1")
        let changedSibling = try GoogleDocsTextRevision.decode(
            Self.docData([replacement + "\n"], revision: "next", bold: nil, surrounding: (surrounds.0, "Different final paragraph.\n")),
            expecting: "selected_1")
        #expect(unchangedSiblings.digest == edit.expectedDigest && changedSibling.digest != edit.expectedDigest)
        #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try GoogleDocsTextRevision.decode(Self.docData(["Styled\n"], revision: "next", surrounding: surrounds), expecting: "selected_1")
        }
    }

    @Test(arguments: [false, true])
    func nativeDocsItalicReplacementBindsExactUTF16StyleAndRevision(alsoBold: Bool) throws {
        let style = Self.docItalicRun(alsoBold: alsoBold)
        let named = Self.docNormalTextStyle()
        let before = try Self.docRevision(["A🧭", "e\u{0301}B\n"], namedStyles: named, runStyles: [style, style])
        let replacement = "e\u{0301} 👩🏽‍💻 朝"
        let edit = try before.replacingParagraph(with: replacement)
        let request = try before.batchRequest(for: edit)
        let encoded = try #require(request.httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(body["writeControl"] as? [String: String] == ["requiredRevisionId": "previous", "writeMode": "EDIT"])
        let requests = try #require(body["requests"] as? [[String: [String: Any]]])
        try #require(requests.count == 3)
        #expect(requests[0]["deleteContentRange"]?["range"] as? NSDictionary == ["tabId": "t.0", "startIndex": 1, "endIndex": 7] as NSDictionary)
        #expect((requests[1]["insertText"]?["text"] as? String)?.utf8.elementsEqual(replacement.utf8) == true)
        #expect(requests[1]["insertText"]?["location"] as? NSDictionary == ["tabId": "t.0", "index": 1] as NSDictionary)
        #expect(requests[2]["updateTextStyle"]?["fields"] as? String == (alsoBold ? "bold,italic" : "italic"))
        #expect(requests[2]["updateTextStyle"]?["range"] as? NSDictionary == ["tabId": "t.0", "startIndex": 1, "endIndex": 13] as NSDictionary)
        #expect(requests[2]["updateTextStyle"]?["textStyle"] as? [String: Bool] == style)

        let next = try Self.docRevision([replacement + "\n"], revision: "next", namedStyles: named, runStyles: [style])
        #expect(next.digest == edit.expectedDigest)
        #expect(throws: GoogleDriveFailure.changed) { try next.batchRequest(for: edit) }
        let withoutItalic = try Self.docRevision([replacement + "\n"], revision: "next",
                                                  bold: alsoBold ? true : nil, namedStyles: named)
        #expect(withoutItalic.digest != next.digest)
        #expect(throws: GoogleDriveFailure.unsupportedItem) { try before.replacingParagraph(with: "") }
    }

    @Test func nativeDocsItalicRejectsAmbiguousInheritanceAndKeepsLegacyDigests() throws {
        let positive: [String: Any] = ["italic": true]
        let named = Self.docNormalTextStyle()
        let parentFalse: [String: Any] = ["namedStyleType": "NORMAL_TEXT", "textStyle": ["italic": false]]
        let malformed: [String: Any] = ["namedStyleType": "NORMAL_TEXT", "textStyle": ["italic": 0]]
        let parents: [[String: Any]] = [[:], Self.docNormalTextStyle(italic: true),
            ["styles": [malformed]], ["styles": [parentFalse, parentFalse]]]
        for parent in parents {
            #expect(throws: GoogleDriveFailure.unsupportedItem) {
                try Self.docRevision(["Text\n"], namedStyles: parent, runStyles: [positive])
            }
        }
        let refusedRuns: [[String: Any]] = [["italic": false], ["italic": 1], ["italic": true, "underline": true], ["italic": true, "bold": false]]
        for extra in refusedRuns {
            #expect(throws: GoogleDriveFailure.unsupportedItem) {
                try Self.docRevision(["Text\n"], namedStyles: named, runStyles: [extra])
            }
        }
        #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try Self.docRevision(["Text", "\n"], namedStyles: named, runStyles: [positive, [:]])
        }
        #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try Self.docRevision(["Text\n"], namedStyles: Self.docNormalTextStyle(bold: true),
                                 runStyles: [Self.docItalicRun(alsoBold: true)])
        }

        let inherited = try Self.docRevision(["Plain text\n"], bold: nil)
        let bold = try Self.docRevision(["Plain text\n"])
        #expect(inherited.digest.map { String(format: "%02x", $0) }.joined() == "a573cf8f6f5b764c8e49936c7fe9867fca74f039451d53fe3ce7c012cb3aa7bd")
        #expect(bold.digest.map { String(format: "%02x", $0) }.joined() == "f83d907d461c249f01da2a1012ec87e8c4afc01a4672d6c5dcac012fe7838a30")
    }

    @Test func chosenFolderListsAuthorizedChildrenAndRechecksTheirParentForRead() async throws {
        let transport = Transport()
        let session = GoogleDriveSession(transport: .init { request, limit in
            try await transport.send(request, limit: limit)
        })
        let picked = try Self.picker(state: "separate-chosen-file")
        let callback = try picked.parseCallback(Self.returnURL(picked.redirectURL, state: picked.state))
        _ = try await session.addSelectedFile(picked, callback: callback)
        let folder = try Self.picker(state: "chosen-folder-listing", selection: .folder)
        let selected = try folder.parseCallback(Self.returnURL(folder.redirectURL, state: folder.state, fileID: "browse_root"))
        let first = try await session.selectFolder(folder, callback: selected)
        #expect(first.path == ["Generated root"] && first.number == 1 && !first.canGoUp && first.hasNextPage)
        #expect(first.items.map(\.id) == ["browse_child", "browse_text", "browse_doc"])
        #expect(await !transport.requests.contains("folder-media"))
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.readTextSnapshot(id: "unapproved", in: first)
        }
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.observeGoogleDocForEditing(id: "browse_doc")
        }
        let observed = try await session.readTextSnapshot(id: "browse_text", in: first)
        #expect(observed.contents.encoded == Self.body)
        let web = try await session.selectedBrowserLink(id: "browse_child", in: first)
        #expect(web.absoluteString == "https://drive.google.com/drive/folders/browse_child")
        await transport.moveFolderTextOnNextRead()
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.readTextSnapshot(id: "browse_text", in: first)
        }
        let second = try await session.navigate(from: first, to: .nextPage)
        #expect(second.number == 2 && second.hasNextPage && second.items.isEmpty && second.isIncomplete)
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.readTextSnapshot(id: "browse_text", in: first)
        }
        let third = try await session.navigate(from: second, to: .nextPage)
        #expect(third.number == 3 && third.items.map(\.id) == ["browse_last"] && !third.hasNextPage)
        let earlier = try await session.navigate(from: third, to: .previousPage)
        #expect(earlier.number == 2)
        let updated = try await session.navigate(from: earlier, to: .firstPage)
        let child = try await session.navigate(from: updated, to: .child("browse_child"))
        #expect(child.path == ["Generated root", "Generated child"] && child.canGoUp)
        #expect(child.items.map(\.id) == ["browse_nested"])
        let parent = try await session.navigate(from: child, to: .parent)
        #expect(parent.id != updated.id && parent.path == first.path)
        #expect(try await session.returnToChosenFiles(from: parent).map(\.id) == ["selected_1"])
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.readTextSnapshot(id: "browse_text")
        }
        #expect(await transport.requests.filter { $0 == "folder-media" }.count == 2)
    }

    @Test func nativeBrowserKeepsIndependentRoutesAndRechecksTheWholeFolderTrail() async throws {
        let transport = Transport(browserFixtures: true)
        let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
        let picker = try Self.picker(state: "native-drive-browser", selection: .folder)
        let selected = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state, fileID: "browse_root"))
        let picked = try await session.selectFolder(picker, callback: selected)
        let left = try await session.beginBrowser(from: picked)
        let right = try await session.beginBrowser(from: picked)
        #expect(left != right && left.name == right.name)

        let leftRoot = try await session.browse(left)
        let rightRoot = try await session.browse(right)
        #expect(leftRoot.browserPath == [left] && rightRoot.browserPath == [right])
        #expect(!leftRoot.canAddChildren && !rightRoot.canAddChildren)
        await #expect(throws: GoogleDriveFailure.changed) { try await session.beginSharedDrivesBrowser(from: leftRoot) }
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.navigate(from: leftRoot, to: .child("unapproved"))
        }
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.readTextSnapshot(id: "unapproved", in: leftRoot)
        }
        let separate = try await session.openChildInSeparateBrowser(id: "browse_child", from: leftRoot)
        let separateRoot = try #require(separate.browserPath.first)
        let separateChild = try #require(separate.browserPath.last)
        #expect(separate.canGoUp && separate.path.count == 2 && separate.path.first == leftRoot.path.last)
        #expect(separateRoot.browserID == separateChild.browserID && separateRoot.browserID != left.browserID)
        #expect(try await session.navigate(from: separate, to: .parent).browserPath == [separateRoot])
        await session.closeBrowser(separateRoot.browserID)
        await #expect(throws: GoogleDriveFailure.changed) { try await session.browse(separateChild) }
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.openChildInSeparateBrowser(id: "unapproved", from: leftRoot)
        }
        let child = try await session.navigate(from: leftRoot, to: .child("browse_child"))
        let peer = try await session.navigate(from: rightRoot, to: .child("browse_peer"))
        #expect(child.path == peer.path && child.browserPath.last != peer.browserPath.last)
        #expect(peer.items.isEmpty && child.items.contains { $0.id == "browse_nested_folder" })
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.navigate(from: leftRoot, to: .nextPage)
        }
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.openChildInSeparateBrowser(id: "browse_child", from: leftRoot)
        }
        let nested = try await session.navigate(from: child, to: .child("browse_nested_folder"))
        let deep = try #require(nested.browserPath.last)
        let back = try await session.browse(left)
        #expect(back.browserPath == [left] && back.id != leftRoot.id)
        let forward = try await session.browse(deep)
        #expect(forward.browserPath == nested.browserPath && forward.id != nested.id)
        let currentRoot = try await session.browse(left)
        await transport.moveBrowserAncestorOutsideRoot()
        await #expect(throws: GoogleDriveFailure.changed) { try await session.browse(deep) }
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.openChildInSeparateBrowser(id: "browse_child", from: currentRoot)
        }
        #expect(try await session.navigate(from: peer, to: .parent).browserPath == [right])
        await session.closeBrowser(left.browserID)
        await #expect(throws: GoogleDriveFailure.changed) { try await session.browse(left) }
        #expect(try await session.navigate(from: picked, to: .nextPage).number == 2)
        await session.disconnect()
        await #expect(throws: GoogleDriveFailure.changed) { try await session.browse(right) }
        #expect(await !transport.requests.contains("folder-media"))
    }

    @Test func nativeBrowserReadsOnlyFromTheCurrentPageInsideTheSharedFolder() async throws {
        let transport = Transport(browserFixtures: true)
        let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
        let picker = try Self.picker(state: "native-drive-read", selection: .folder)
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state, fileID: "browse_root"))
        let selected = try await session.selectFolder(picker, callback: callback)
        let root = try await session.beginBrowser(from: selected)
        let page = try await session.browse(root)
        let properties = try await session.selectedItemProperties(id: "browse_text", in: page)
        let expectedChecksum = SHA256.hash(data: Self.body).map { String(format: "%02x", $0) }.joined()
        #expect(properties.item.id == "browse_text" && properties.item.byteCount == Self.body.count
            && properties.containingFolder == ["Generated root"] && properties.mediaType == "text/plain"
            && properties.canDownload == true && properties.createdAt != nil)
        #expect(properties.reportedSHA256 == expectedChecksum && !properties.item.canDownloadFile && !properties.item.canEditLocalCopy)
        #expect(properties.item.driveQuotaBytes == 4_097 && properties.item.hasReadOnlyContent)
        #expect(page.items.first(where: { $0.id == "browse_text" })?.driveQuotaBytes == 4_097)
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.selectedItemProperties(id: "unapproved", in: page)
        }
        #expect(await transport.requests.filter { $0 == "item-properties" }.count == 1)
        #expect(await !transport.requests.contains("folder-media"))
        let text = try await session.readTextSnapshot(id: "browse_text", in: page)
        #expect(text.item.id == "browse_text" && text.contents.encoded == Self.body)
        #expect(try await session.selectedBrowserLink(id: "browse_child", in: page).lastPathComponent == "browse_child")
        let child = try await session.navigate(from: page, to: .child("browse_child"))
        let nestedProperties = try await session.selectedItemProperties(id: "browse_nested", in: child)
        #expect(nestedProperties.item.driveQuotaBytes == nil && !nestedProperties.item.hasReadOnlyContent)
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.readTextSnapshot(id: "browse_text", in: page)
        }
        #expect(await transport.requests.filter { $0 == "folder-media" }.count == 1)
        await transport.moveBrowserAncestorOnMedia()
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.readTextSnapshot(id: "browse_nested", in: child)
        }
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.readTextSnapshot(id: "browse_nested", in: child)
        }
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.selectedItemProperties(id: "browse_nested", in: child)
        }
        #expect(await transport.requests.filter { $0 == "item-properties" }.count == 2)
        #expect(await transport.requests.filter { $0 == "folder-media" }.count == 2)
    }

    @Test(arguments: [true, false])
    func nativeDriveStarReconcilesOneWriteAfterALostResponse(applied: Bool) async throws {
        let transport = Transport(browserFixtures: true)
        await transport.configureStar(false, appliesChange: applied)
        let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
        let picker = try Self.picker(state: "native-drive-star", selection: .folder)
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state, fileID: "browse_root"))
        let selected = try await session.selectFolder(picker, callback: callback)
        let root = try await session.beginBrowser(from: selected)
        let page = try await session.browse(root)
        #expect(page.items.first(where: { $0.id == "browse_text" })?.starred == false)
        #expect(try await session.setStarred(true, id: "browse_text", in: page) == (applied ? .confirmed : .needsRefresh))
        #expect(await transport.requests.filter { $0 == "star-patch" }.count == 1)
        #expect(await !transport.requests.contains("folder-media"))
        let refreshed = try await session.navigate(from: page, to: .currentPage)
        #expect(refreshed.number == page.number && refreshed.browserPath == page.browserPath)
        #expect(refreshed.items.first(where: { $0.id == "browse_text" })?.starred == applied)
        if applied {
            #expect(try await session.setStarred(false, id: "browse_text", in: refreshed) == .confirmed)
            #expect(await transport.requests.filter { $0 == "star-patch" }.count == 2)
        }
    }

    @Test func nativeDriveStarChecksTheListedStateAndParent() async throws {
        let transport = Transport(browserFixtures: true)
        let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
        let picker = try Self.picker(state: "native-drive-star-refusal", selection: .folder)
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state, fileID: "browse_root"))
        let selected = try await session.selectFolder(picker, callback: callback)
        let root = try await session.beginBrowser(from: selected)
        let withoutState = try await session.browse(root)
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.setStarred(true, id: "browse_text", in: withoutState)
        }
        await transport.configureStar(false, appliesChange: true)
        let ready = try await session.browse(root)
        await transport.configureStar(true, appliesChange: true)
        #expect(try await session.setStarred(true, id: "browse_text", in: ready) == .confirmed)
        await transport.moveBrowserFileOutsideRoot()
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.setStarred(true, id: "browse_text", in: ready)
        }
        #expect(await !transport.requests.contains("star-patch"))
    }

    @Test func nativeDriveStarredFolderFilterPreservesPagingAndNameSearch() async throws {
        let transport = Transport(browserFixtures: true)
        await transport.configureStar(true, appliesChange: false)
        let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
        let picker = try Self.picker(state: "native-drive-starred-view", selection: .folder)
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state, fileID: "browse_root"))
        let selected = try await session.selectFolder(picker, callback: callback)
        let root = try await session.beginBrowser(from: selected)
        let all = try await session.browse(root)
        let only = try await session.navigate(from: all, to: .starredOnly(true))
        #expect(only.starredOnly && only.items.map(\.id) == ["browse_text"] && only.browserPath == [root])
        let next = try await session.navigate(from: only, to: .nextPage)
        #expect(next.starredOnly && next.number == 2 && next.items.isEmpty)
        let prior = try await session.navigate(from: next, to: .previousPage)
        #expect(prior.starredOnly && prior.number == 1 && prior.items.map(\.id) == ["browse_text"])
        let searched = try await session.navigate(from: prior, to: .namePrefix("Gener"))
        #expect(searched.starredOnly && searched.namePrefix == "Gener" && searched.items.map(\.id) == ["browse_text"])
        let reset = try await session.navigate(from: searched, to: .clearNameSearch)
        #expect(reset.starredOnly && reset.namePrefix == nil)
        let cleared = try await session.navigate(from: reset, to: .starredOnly(false))
        #expect(!cleared.starredOnly && cleared.items.count > 1 && cleared.browserPath == [root])
        #expect(await !transport.requests.contains("star-patch"))
    }

    @Test(arguments: [false, true])
    func driveRenameUpdatesOnlyTheSelectedName(directory: Bool) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDriveRenameHistory(stateDirectory: root)
        let transport = RenameTransport(directory: directory)
        let (session, page) = try await Self.openRenameBrowser(transport)
        let row = try #require(page.items.first)
        #expect(row.canRename)
        let selection = try await session.observeRename(id: row.id, in: page)
        #expect(selection.isFolder == directory && row.isFolder == directory)
        await #expect(throws: GoogleDriveFailure.invalidRenameName) {
            _ = try await session.rename(selection, to: row.name, in: page, history: history)
        }
        await #expect(throws: GoogleDriveFailure.copyNameTaken) {
            _ = try await session.rename(selection, to: "Occupied.txt", in: page, history: history)
        }
        await #expect(throws: GoogleDriveFailure.changed) {
            _ = try await session.rename(selection, to: "Unreported.txt", in: page, history: history)
        }
        await transport.losePermissionAtNextBaseline()
        await #expect(throws: GoogleDriveFailure.changed) {
            _ = try await session.rename(selection, to: "Permission Changed.txt", in: page, history: history)
        }
        #expect(await transport.patches == [])
        #expect(try await session.accountRenameActivity(in: page, history: history).isEmpty)

        let result = try await session.rename(selection, to: "Team's Notes.txt", in: page, history: history)
        guard case .requestedNameVisible(false) = result else { Issue.record("The requested name was not checked"); return }
        #expect(await transport.patches == ["Team's Notes.txt"])
        #expect(try await session.accountRenameActivity(in: page, history: history).isEmpty)
        let latest = try await session.navigate(from: page, to: .currentPage)
        #expect(latest.items.first?.name == "Team's Notes.txt" && latest.items.first?.id == row.id)
        await #expect(throws: GoogleDriveFailure.changed) {
            _ = try await session.rename(selection, to: "Stale Page.txt", in: page, history: history)
        }
        #expect(await transport.patches.count == 1)
    }

    @Test(arguments: [false, true])
    func driveRenameColdReviewChecksSameAccountAndNeverResubmits(directory: Bool) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDriveRenameHistory(stateDirectory: root)
        let transport = RenameTransport(directory: directory)
        let (session, page) = try await Self.openRenameBrowser(transport)
        let selection = try await session.observeRename(id: "rename_file", in: page)
        await transport.deferReadbackAfterNextPatch()
        let result = try await session.rename(selection, to: "Lost Reply.txt", in: page, history: history)
        guard case .needsReview = result else { Issue.record("The missing readback was reported as settled"); return }
        let activity = try #require(try await session.accountRenameActivity(in: page, history: history).first)
        #expect(activity.isInCurrentFolder && activity.review.originalName == "Notes.txt" && activity.review.requestedName == "Lost Reply.txt")
        #expect(activity.review.intent.version == (directory ? 3 : 1))

        await transport.reportAccount("other-generated-account")
        let (other, otherPage) = try await Self.openRenameBrowser(transport)
        #expect(try await other.accountRenameActivity(in: otherPage, history: history).isEmpty)
        await #expect(throws: GoogleDriveFailure.accountChanged) {
            try await other.forgetAccountRenameReview(activity.review, in: otherPage, history: history)
        }
        await #expect(throws: GoogleDriveFailure.accountChanged) {
            _ = try await other.verifyRename(activity.review, in: otherPage, history: history)
        }

        await transport.reportAccount("rename-account")
        let (cold, current) = try await Self.openRenameBrowser(transport)
        let record = try #require(try await cold.accountRenameActivity(in: current, history: history).first?.review)
        #expect(record.id == activity.review.id)
        await transport.showEarlierName()
        guard case .originalNameVisible = try await cold.verifyRename(record, in: current, history: history) else {
            Issue.record("The earlier name must leave the record open"); return
        }
        await transport.showDifferentStoredRevision()
        guard case .needsReview = try await cold.verifyRename(record, in: current, history: history) else {
            Issue.record("A different stored revision or provider type cannot settle the record"); return
        }
        await transport.restoreReadback()
        guard case .requestedNameVisible(false) = try await cold.verifyRename(record, in: current, history: history) else {
            Issue.record("A cold read of the recorded file did not settle its name"); return
        }
        #expect(await transport.patches == ["Lost Reply.txt"])
        #expect(try await cold.accountRenameActivity(in: current, history: history).isEmpty)
    }

    @Test(arguments: [1, 2])
    func driveRenameDecodesPriorStoredFileReceipts(version: Int) throws {
        let identifier = UUID()
        var legacy: [String: Any] = ["version": version, "id": identifier.uuidString,
            "accountBinding": Data(repeating: 1, count: 32).base64EncodedString(), "folderID": "parent_id",
            "file": ["id": "stored_id", "name": "Prior.txt", "mimeType": "text/plain", "headRevisionID": "head_id", "version": 7],
            "name": "Requested.txt"]
        if version == 2 { legacy["sharedDriveID"] = "drive_id" }
        let record = try JSONDecoder().decode(GoogleDriveRenameIntent.self, from: JSONSerialization.data(withJSONObject: legacy))
        try record.validate()
        #expect(record.id == identifier && record.item.id == "stored_id" && record.item.headRevisionID == "head_id")
        #expect(!record.item.isFolder && record.sharedDriveID == (version == 2 ? "drive_id" : nil))
    }

    private static func openRenameBrowser(_ transport: RenameTransport) async throws -> (GoogleDriveSession, GoogleDriveFolderPage) {
        let attempt = try GoogleDriveOAuthAttempt(clientID: client, port: 49321, state: "native-rename",
            verifier: String(repeating: "r", count: 43))
        let consent = GoogleDriveAccountConsent(attempt: attempt)
        let callback = try consent.parseCallback(returnURL(consent.redirectURL, state: attempt.state, fileID: nil,
            scope: GoogleDriveAccountConsent.scope))
        let session = GoogleDriveSession(transport: .init { request, _ in try await transport.send(request) })
        let account = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        return (session, try await session.browse(session.beginBrowser(from: account)))
    }

    private actor RenameTransport {
        private let directory: Bool
        private var account = "rename-account", name = "Notes.txt", version = 7
        private var withdrawPermission = false, deferReadback = false
        private enum Readback { case current, unavailable, earlierName, differentRevision }
        private var readback: Readback = .current
        private(set) var patches: [String] = []

        init(directory: Bool) { self.directory = directory }

        func losePermissionAtNextBaseline() { withdrawPermission = true }
        func deferReadbackAfterNextPatch() { deferReadback = true }
        func reportAccount(_ value: String) { account = value }
        func showEarlierName() { readback = .earlierName }
        func showDifferentStoredRevision() { readback = .differentRevision }
        func restoreReadback() { readback = .current }

        func send(_ request: URLRequest) throws -> Data {
            let url = try #require(request.url)
            if url.host == "oauth2.googleapis.com", url.path == "/token", request.httpMethod == "POST" {
                return try JSONSerialization.data(withJSONObject: ["access_token": "rename-token", "token_type": "Bearer",
                    "expires_in": 3_600, "scope": GoogleDriveAccountConsent.scope])
            }
            try #require(url.host == "www.googleapis.com" && request.value(forHTTPHeaderField: "Authorization") == "Bearer rename-token")
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            try #require(query.allSatisfy { !["alt", "uploadType", "addParents", "removeParents", "supportsAllDrives"].contains($0.name) })
            if request.httpMethod == "PATCH" {
                try #require(url.path == "/drive/v3/files/rename_file")
                let body = try JSONDecoder().decode([String: String].self, from: #require(request.httpBody))
                try #require(body.count == 1 && body["name"] != nil)
                name = try #require(body["name"])
                patches.append(name)
                version += 1
                if deferReadback { readback = .unavailable; throw GoogleDriveFailure.serviceUnavailable }
                return try JSONSerialization.data(withJSONObject: row())
            }
            try #require((request.httpMethod ?? "GET") == "GET")
            switch url.path {
            case "/drive/v3/about":
                return try JSONSerialization.data(withJSONObject: ["user": ["permissionId": account]])
            case "/drive/v3/files/root", "/drive/v3/files/rename_root":
                return Data(#"{"id":"rename_root","name":"My Drive","mimeType":"application/vnd.google-apps.folder","version":"4","ownedByMe":true,"trashed":false,"capabilities":{"canAddChildren":true}}"#.utf8)
            case "/drive/v3/files":
                let predicate = try #require(query.first { $0.name == "q" }?.value)
                let scope = "'rename_root' in parents and trashed = false"
                switch predicate {
                case scope: return try JSONSerialization.data(withJSONObject: ["files": [row()]])
                case scope + " and name = 'Occupied.txt'":
                    var occupied = row(); occupied["id"] = "occupied_file"; occupied["name"] = "Occupied.txt"
                    return try JSONSerialization.data(withJSONObject: ["files": [occupied]])
                case scope + " and name = 'Unreported.txt'": return Data("{}".utf8)
                case scope + #" and name = 'Team\'s Notes.txt'"#, scope + " and name = 'Permission Changed.txt'", scope + " and name = 'Lost Reply.txt'":
                    return Data(#"{"files":[]}"#.utf8)
                default: throw GoogleDriveFailure.changed
                }
            case "/drive/v3/files/rename_file":
                if readback == .unavailable { throw GoogleDriveFailure.serviceUnavailable }
                var file = row()
                if readback == .earlierName { file["name"] = "Notes.txt"; file["version"] = "7" }
                if readback == .differentRevision {
                    file["mimeType"] = "text/plain"
                    file["headRevisionId"] = "content_changed"
                }
                if withdrawPermission { file["capabilities"] = ["canRename": false]; withdrawPermission = false }
                return try JSONSerialization.data(withJSONObject: file)
            default: throw GoogleDriveFailure.serviceUnavailable
            }
        }

        private func row() -> [String: Any] {
            var item: [String: Any] = ["id": "rename_file", "name": name, "version": String(version), "parents": ["rename_root"],
                "ownedByMe": true, "trashed": false, "mimeType": directory ? "application/vnd.google-apps.folder" : "text/plain",
                "capabilities": ["canRename": true]]
            if !directory { item["headRevisionId"] = "content_head" }
            return item
        }
    }

    @Test(arguments: [true, false])
    func nativeDriveTreeSearchRevealsOnlyTheCheckedContainingFolder(movesAncestor: Bool) async throws {
        let transport = Transport(browserFixtures: true)
        let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
        let picker = try Self.picker(state: "native-drive-tree-search", selection: .folder)
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state, fileID: "browse_root"))
        let selected = try await session.selectFolder(picker, callback: callback)
        let root = try await session.beginBrowser(from: selected)
        let origin = try await session.browse(root)
        let report = try await session.findNamesInFolderTree(startingWith: "Generated", in: origin)
        let match = try #require(report.matches.first { $0.id == "browse_deep_text" })
        #expect(match.name == "Generated file" && !match.isFolder
            && match.containingFolder == ["Generated child", "Generated nested folder"])
        #expect(report.matches.filter { $0.name == match.name }.count > 1)
        #expect(report.foldersChecked == 4 && report.isIncomplete)
        #expect(!report.matches.contains { ["different_parent", "another_drive", "unapproved"].contains($0.id) })
        let other = try await session.beginBrowser(from: selected)
        let otherPage = try await session.browse(other)
        await #expect(throws: GoogleDriveFailure.changed) { try await session.revealContainingFolder(of: match, in: otherPage) }
        if movesAncestor {
            await transport.moveBrowserAncestorOutsideRoot()
            await #expect(throws: GoogleDriveFailure.changed) { try await session.revealContainingFolder(of: match, in: origin) }
        } else {
            let revealed = try await session.revealContainingFolder(of: match, in: origin)
            #expect(revealed.items.map(\.id) == [match.id] && revealed.namePrefix == match.name && !revealed.canAddChildren)
            #expect(revealed.browserPath.first == root && revealed.browserPath.count == 3)
            let intermediate = try #require(revealed.browserPath.dropLast().last)
            let back = try await session.browse(intermediate)
            #expect(back.browserPath == [root, intermediate] && back.namePrefix == nil)
            await #expect(throws: GoogleDriveFailure.changed) { try await session.revealContainingFolder(of: match, in: origin) }
        }
        #expect(await transport.requests.filter { $0 == "tree-list" }.count == 6)
        #expect(await !transport.requests.contains("folder-media"))
    }

    private static func docRevision(_ texts: [String], revision: String = "previous", bold: Bool? = true,
                                    namedStyles: [String: Any] = [:], comments: [String] = [],
                                    runStyles: [[String: Any]]? = nil) throws -> GoogleDocsTextRevision {
        try GoogleDocsTextRevision.decode(docData(texts, revision: revision, bold: bold, namedStyles: namedStyles,
                                                  comments: comments, runStyles: runStyles), expecting: "selected_1")
    }

    private static func docNormalTextStyle(italic: Bool = false, bold: Bool = false) -> [String: Any] {
        let normal: [String: Any] = ["namedStyleType": "NORMAL_TEXT", "textStyle": ["italic": italic, "bold": bold]]
        return ["styles": [normal]]
    }

    private static func docItalicRun(alsoBold: Bool) -> [String: Bool] {
        alsoBold ? ["bold": true, "italic": true] : ["italic": true]
    }

    private static func docData(_ texts: [String], revision: String, bold: Bool? = true,
                                namedStyles: [String: Any] = [:], comments: [String] = [],
                                documentID: String = "selected_1", runStyles: [[String: Any]]? = nil,
                                surrounding: (String, String)? = nil) throws -> Data {
        var index = 1
        func paragraph(_ lines: [String], settings: Bool) -> [String: Any] {
            let first = index
            let runs: [[String: Any]] = lines.enumerated().map { offset, text in
                let start = index
                index += text.utf16.count
                var run: [String: Any] = ["content": text]
                if settings {
                    if let runStyles, runStyles.indices.contains(offset) { run["textStyle"] = runStyles[offset] }
                    else if let bold { run["textStyle"] = ["bold": bold] }
                    else if start == 1 { run["textStyle"] = [String: Bool]() }
                }
                return ["startIndex": start, "endIndex": index, "textRun": run]
            }
            return ["startIndex": first, "endIndex": index,
                "paragraph": ["paragraphStyle": ["namedStyleType": "NORMAL_TEXT"], "elements": runs]]
        }
        var content: [[String: Any]] = [["endIndex": 1, "sectionBreak": ["sectionStyle": ["sectionType": "CONTINUOUS"]]]]
        if let surrounding { content.append(paragraph([surrounding.0], settings: false)) }
        content.append(paragraph(texts, settings: true))
        if let surrounding { content.append(paragraph([surrounding.1], settings: false)) }
        let tab: [String: Any] = ["tabProperties": ["tabId": "t.0", "title": "Tab 1"],
            "documentTab": ["body": ["content": content], "namedStyles": namedStyles, "comments": comments]]
        let body: [String: Any] = ["title": "Generated Doc", "documentId": documentID, "revisionId": revision,
            "suggestionsViewMode": "SUGGESTIONS_INLINE", "commentsViewMode": "COMMENTS_VIEW_MODE_INCLUDED", "tabs": [tab]]
        return try JSONSerialization.data(withJSONObject: body)
    }

    @Test(arguments: [false, true])
    func originalDocsEditNeedsAcknowledgementAndIdenticalReadback(inheritsStyle: Bool) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let storage = GoogleDocsEditHistory(stateDirectory: root)
        let mock = NativeDocTransport(.accepted, inheritsStyle: inheritsStyle)
        let session = try await Self.selectedDoc(mock)
        let capture = try await session.observeGoogleDocForEditing(id: "selected_1")
        let plan = try await session.prepareGoogleDocInsertion(in: capture, text: " reviewed ", atUTF16: 3)
        let result = try await session.applyGoogleDocInsertion(plan, history: storage)
        #expect(result == .verified(privateReviewPending: false))
        #expect(await mock.submissions == 1)
        #expect(await mock.text == "A🧭 reviewed e\u{0301}B\n")
        #expect(try await session.reviewGoogleDocInsertion(id: "selected_1", history: storage) == .noRecordedEdit)
        await #expect(throws: GoogleDriveFailure.changed) { try await session.applyGoogleDocInsertion(plan, history: storage) }
        #expect(await mock.submissions == 1)
    }

    @Test func originalDocsEditRejectsTheLateRevisionAndKeepsTheOtherEdit() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let storage = GoogleDocsEditHistory(stateDirectory: root)
        let mock = NativeDocTransport(.lateRevision)
        let session = try await Self.selectedDoc(mock)
        let capture = try await session.observeGoogleDocForEditing(id: "selected_1")
        let plan = try await session.prepareGoogleDocInsertion(in: capture, text: " reviewed ", atUTF16: 3)
        #expect(try await session.applyGoogleDocInsertion(plan, history: storage) == .rejected(privateReviewPending: false))
        #expect(await mock.text == "Collaborator text\n")
        #expect(await mock.submissions == 1)
        #expect(try await session.reviewGoogleDocInsertion(id: "selected_1", history: storage) == .noRecordedEdit)
    }

    @Test(arguments: [false, true])
    func originalDocsEditChecksTheNativePageAndLateParentBeforeSubmission(changesAncestor: Bool) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDocsEditHistory(stateDirectory: root)
        let mock = NativeDocTransport(.accepted, documentID: "browse_doc")
        let session = GoogleDriveSession(transport: .init(responding: { request, limit in
            try await mock.respond(request, limit: limit)
        }))
        let picker = try Self.picker(state: "native-doc-folder", selection: .folder)
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state, fileID: "browse_root"))
        let chosen = try await session.selectFolder(picker, callback: callback)
        let location = try await session.beginBrowser(from: chosen)
        let rootPage = try await session.browse(location)
        let page = try await session.navigate(from: rootPage, to: .child("browse_child"))
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            _ = try await session.observeGoogleDocForEditing(id: "browse_doc")
        }
        let first = try await session.observeGoogleDocForEditing(id: "browse_doc", in: page)
        let stale = try await session.prepareGoogleDocInsertion(in: first, text: " reviewed ", atUTF16: 3)
        let current = try await session.navigate(from: page, to: .firstPage)
        await #expect(throws: GoogleDriveFailure.changed) { try await session.applyGoogleDocInsertion(stale, history: history) }
        #expect(await mock.observations == 1)
        #expect(await mock.submissions == 0)

        let capture = try await session.observeGoogleDocForEditing(id: "browse_doc", in: current)
        let planned = try await session.prepareGoogleDocInsertion(in: capture, text: " reviewed ", atUTF16: 3)
        await mock.changeRouteOnThirdEditMetadataRead(ancestor: changesAncestor)
        await #expect(throws: GoogleDriveFailure.changed) { try await session.applyGoogleDocInsertion(planned, history: history) }
        #expect(await mock.submissions == 0)
        #expect(try await session.reviewGoogleDocInsertion(id: "browse_doc", in: current, history: history) == .noRecordedEdit)

        await mock.restoreFolder()
        let fresh = try await session.observeGoogleDocForEditing(id: "browse_doc", in: current)
        let accepted = try await session.prepareGoogleDocInsertion(in: fresh, text: " end", atUTF16: fresh.text.utf16.count)
        #expect(try await session.applyGoogleDocInsertion(accepted, history: history) == .verified(privateReviewPending: false))
        #expect(await mock.submissions == 1)
        #expect(await mock.text == "A🧭e\u{0301}B end\n")
    }

    @Test(arguments: [false, true])
    func originalDocsAcknowledgementSurvivesUnavailableReadback(inheritsStyle: Bool) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let mock = NativeDocTransport(.acceptedWithoutReadback, inheritsStyle: inheritsStyle)
        let session = try await Self.selectedDoc(mock)
        let history = GoogleDocsEditHistory(stateDirectory: root)
        let capture = try await session.observeGoogleDocForEditing(id: "selected_1")
        let plan = try await session.prepareGoogleDocInsertion(in: capture, text: " reviewed ", atUTF16: 3)
        #expect(try await session.applyGoogleDocInsertion(plan, history: history) == .acceptedNeedsReview)
        await session.disconnect()

        let reopened = try await Self.selectedDoc(mock)
        let cold = GoogleDocsEditHistory(stateDirectory: root)
        #expect(try await reopened.reviewGoogleDocInsertion(id: "selected_1", history: cold) == .verified(privateReviewPending: false))
        #expect(await mock.submissions == 1)
    }

    @Test(arguments: [false, true])
    func originalDocsReplacementKeepsNewlineAndReadsBackTheAcknowledgedRevision(inheritsStyle: Bool) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDocsEditHistory(stateDirectory: root)
        let prior = inheritsStyle ? "नमस्ते 👋🏽 e\u{0301}\n" : "Draft for review\n"
        let replacement = inheritsStyle ? "Café 👩🏽‍💻 朝" : "Checked and ready"
        let mock = NativeDocTransport(.acceptedWithoutReadback, inheritsStyle: inheritsStyle, replacesParagraph: true, priorText: prior)
        let session = try await Self.selectedDoc(mock)
        let capture = try await session.observeGoogleDocForEditing(id: "selected_1")
        #expect(capture.canReplaceParagraph)
        for invalid in [capture.text, "line\nbreak", "line\u{2028}break", "private\u{E000}", "hidden\u{202E}text",
                        String(repeating: "a", count: 129), String(repeating: "🧭", count: 65)] {
            await #expect(throws: GoogleDriveFailure.unsupportedItem) {
                try await session.prepareGoogleDocReplacement(in: capture, text: invalid)
            }
        }
        if !inheritsStyle {
            #expect(!capture.canClearParagraph)
            await #expect(throws: GoogleDriveFailure.unsupportedItem) {
                try await session.prepareGoogleDocReplacement(in: capture, text: "")
            }
        }
        let plan = try await session.prepareGoogleDocReplacement(in: capture, text: replacement)
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.applyGoogleDocInsertion(plan, history: history)
        }
        #expect(await mock.submissions == 0)
        #expect(try await session.applyGoogleDocReplacement(plan, history: history) == .acceptedNeedsReview)
        #expect(await mock.text.utf8.elementsEqual((replacement + "\n").utf8))
        await session.disconnect()

        let reopened = try await Self.selectedDoc(mock)
        let reopenedHistory = GoogleDocsEditHistory(stateDirectory: root)
        #expect(try await reopened.reviewGoogleDocInsertion(id: "selected_1", history: reopenedHistory)
            == .verified(privateReviewPending: false))
        #expect(try await reopened.reviewGoogleDocInsertion(id: "selected_1", history: reopenedHistory) == .noRecordedEdit)
        #expect(await mock.submissions == 1)
    }

    @Test(arguments: [false, true], [false, true])
    func originalDocsItalicReviewRequiresIndependentNativeStyleReadback(alsoBold: Bool, keepsItalic: Bool) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDocsEditHistory(stateDirectory: root)
        let mock = NativeDocTransport(keepsItalic ? .acceptedWithoutReadback : .accepted, inheritsStyle: !alsoBold,
            replacesParagraph: true, priorText: "朝 A🧭\n", italic: keepsItalic ? .preserved : .omittedOnReadback)
        let session = try await Self.selectedDoc(mock)
        let before = try await session.observeGoogleDocForEditing(id: "selected_1")
        let stale = try await session.prepareGoogleDocReplacement(in: before, text: "Stale text")
        await mock.changeObservedRevision("fresh")
        await #expect(throws: GoogleDriveFailure.changed) { try await session.applyGoogleDocReplacement(stale, history: history) }
        #expect(await mock.submissions == 0)
        let fresh = try await session.observeGoogleDocForEditing(id: "selected_1")
        let replacement = "Café e\u{0301} 👋🏽"
        let edit = try await session.prepareGoogleDocReplacement(in: fresh, text: replacement)
        #expect(try await session.applyGoogleDocReplacement(edit, history: history) == .acceptedNeedsReview)
        #expect(await mock.text.utf8.elementsEqual((replacement + "\n").utf8))
        await session.disconnect()

        let reopened = try await Self.selectedDoc(mock)
        let cold = GoogleDocsEditHistory(stateDirectory: root)
        let review = try await reopened.reviewGoogleDocInsertion(id: "selected_1", history: cold)
        if keepsItalic {
            #expect(review == .verified(privateReviewPending: false))
            #expect(try await reopened.reviewGoogleDocInsertion(id: "selected_1", history: cold) == .noRecordedEdit)
        } else if case .dismissalAvailable = review {
            // Matching text with a different explicit style is not verified.
        } else {
            Issue.record("The changed native style should leave a review record.")
        }
        #expect(await mock.submissions == 1)
    }

    @Test(arguments: [true, false])
    func originalDocsShortParagraphEditsKeepTheTerminalNewlineAndVerifyAfterReconnect(filling: Bool) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let before = filling ? "\n" : "x\n"
        let replacement = filling ? "字" : ""
        let mock = NativeDocTransport(.acceptedWithoutReadback, inheritsStyle: true, replacesParagraph: true,
            clearsParagraph: !filling, priorText: before)
        let session = try await Self.selectedDoc(mock)
        let capture = try await session.observeGoogleDocForEditing(id: "selected_1")
        #expect(capture.text == String(before.dropLast()) && capture.canReplaceParagraph)
        #expect(capture.canClearParagraph == !filling)
        let plan = try await session.prepareGoogleDocReplacement(in: capture, text: replacement)
        #expect(plan.edit.historyVersion == 3 && plan.edit.requestCount == (filling ? 2 : 1))
        let history = GoogleDocsEditHistory(stateDirectory: root)
        #expect(try await session.applyGoogleDocReplacement(plan, history: history) == .acceptedNeedsReview)
        #expect(await mock.text == replacement + "\n")
        await session.disconnect()

        let reopened = try await Self.selectedDoc(mock)
        let cold = GoogleDocsEditHistory(stateDirectory: root)
        #expect(try await reopened.reviewGoogleDocInsertion(id: "selected_1", history: cold) == .verified(privateReviewPending: false))
        #expect(try await reopened.reviewGoogleDocInsertion(id: "selected_1", history: cold) == .noRecordedEdit)
        #expect(await mock.submissions == 1)
    }

    @Test func originalDocsCanAppendToAnEmptyPlainParagraph() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let mock = NativeDocTransport(.accepted, inheritsStyle: true, priorText: "\n")
        let session = try await Self.selectedDoc(mock)
        let capture = try await session.observeGoogleDocForEditing(id: "selected_1")
        #expect(capture.text.isEmpty)
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.prepareGoogleDocReplacement(in: capture, text: "")
        }
        let plan = try await session.prepareGoogleDocInsertion(in: capture, text: "A", atUTF16: 0)
        #expect(plan.edit.historyVersion == 3 && plan.edit.requestCount == 2)
        let history = GoogleDocsEditHistory(stateDirectory: root)
        #expect(try await session.applyGoogleDocInsertion(plan, history: history) == .verified(privateReviewPending: false))
        #expect(await mock.text == "A\n")
        #expect(await mock.submissions == 1)
    }

    @Test func originalDocsReplacementDoesNotOverwriteALateCollaboratorOrReplayAnUnknownResponse() async throws {
        for isCollaboratorChange in [true, false] {
            let root = try LocalStorageTestFixtures.directory()
            defer { try? FileManager().removeItem(at: root) }
            let history = GoogleDocsEditHistory(stateDirectory: root)
            let mock = NativeDocTransport(isCollaboratorChange ? .lateRevision : .lostAccepted, replacesParagraph: true)
            let session = try await Self.selectedDoc(mock)
            let capture = try await session.observeGoogleDocForEditing(id: "selected_1")
            let plan = try await session.prepareGoogleDocReplacement(in: capture, text: "Checked and ready")
            let outcome = try await session.applyGoogleDocReplacement(plan, history: history)
            #expect(outcome == (isCollaboratorChange ? .rejected(privateReviewPending: false) : .unconfirmed))
            #expect(await mock.text == (isCollaboratorChange ? "Collaborator text\n" : "Checked and ready\n"))
            await session.disconnect()

            let reopened = try await Self.selectedDoc(mock)
            let reopenedHistory = GoogleDocsEditHistory(stateDirectory: root)
            let review = try await reopened.reviewGoogleDocInsertion(id: "selected_1", history: reopenedHistory)
            if isCollaboratorChange {
                #expect(review == .noRecordedEdit)
            } else {
                guard case .dismissalAvailable = review else {
                    Issue.record("The changed document should offer dismissal without replay")
                    return
                }
                let current = try await reopened.observeGoogleDocForEditing(id: "selected_1")
                let another = try await reopened.prepareGoogleDocReplacement(in: current, text: "A second change")
                await #expect(throws: GoogleDriveFailure.documentEditNeedsReview) {
                    try await reopened.applyGoogleDocReplacement(another, history: reopenedHistory)
                }
            }
            #expect(await mock.submissions == 1)
        }
    }

    @Test(arguments: [true, false])
    func originalDocsUnknownSendNeverReplaysWhenReopened(applied: Bool) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let firstHistory = GoogleDocsEditHistory(stateDirectory: root)
        let mock = NativeDocTransport(applied ? .lostAccepted : .lostUnapplied)
        let before = try await Self.selectedDoc(mock)
        let capture = try await before.observeGoogleDocForEditing(id: "selected_1")
        let plan = try await before.prepareGoogleDocInsertion(in: capture, text: " reviewed ", atUTF16: 3)
        #expect(try await before.applyGoogleDocInsertion(plan, history: firstHistory) == .unconfirmed)
        await before.disconnect()

        let reopened = try await Self.selectedDoc(mock)
        let cold = GoogleDocsEditHistory(stateDirectory: root)
        let result = try await reopened.reviewGoogleDocInsertion(id: "selected_1", history: cold)
        if applied {
            guard case .dismissalAvailable = result else {
                Issue.record("The changed document should offer dismissal without replay")
                return
            }
        } else { #expect(result == .priorRevisionStillVisible) }
        let current = try await reopened.observeGoogleDocForEditing(id: "selected_1")
        let duplicate = try await reopened.prepareGoogleDocInsertion(in: current, text: " duplicate ", atUTF16: 3)
        await #expect(throws: GoogleDriveFailure.documentEditNeedsReview) {
            try await reopened.applyGoogleDocInsertion(duplicate, history: cold)
        }
        #expect(await mock.submissions == 1)
    }

    @Test(arguments: [false, true])
    func originalDocsDismissalRechecksTheCurrentRevisionAndNeverReplays(replacedRevision: Bool) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDocsEditHistory(stateDirectory: root)
        let mock = NativeDocTransport(.lostAccepted)
        let author = try await Self.selectedDoc(mock)
        let capture = try await author.observeGoogleDocForEditing(id: "selected_1")
        let plan = try await author.prepareGoogleDocInsertion(in: capture, text: " generated ", atUTF16: 3)
        #expect(try await author.applyGoogleDocInsertion(plan, history: history) == .unconfirmed)
        await author.disconnect()

        let reviewer = try await Self.selectedDoc(mock)
        let result = try await reviewer.reviewGoogleDocInsertion(id: "selected_1", history: history)
        guard case .dismissalAvailable(let offer) = result else {
            Issue.record("The exact document has a different checked revision and content")
            return
        }
        let checked = await mock.observations
        if replacedRevision {
            await mock.changeObservedRevision("new-collaborator-revision", text: "Another author's change\n")
            await #expect(throws: GoogleDriveFailure.changed) {
                try await reviewer.dismissGoogleDocEdit(offer, history: history)
            }
            #expect(await mock.observations == checked + 1)
            let rechecked = try await reviewer.reviewGoogleDocInsertion(id: "selected_1", history: history)
            guard case .dismissalAvailable(let newerOffer) = rechecked else {
                Issue.record("A stale dismissal should preserve the pending receipt")
                return
            }
            #expect(newerOffer != offer)
        } else {
            let otherTransport = NativeDocTransport(.accepted)
            await otherTransport.changeAccount()
            let other = try await Self.selectedDoc(otherTransport)
            await #expect(throws: GoogleDriveFailure.accountChanged) {
                try await other.dismissGoogleDocEdit(offer, history: history)
            }
            #expect(await otherTransport.observations == 0)
            #expect(await otherTransport.submissions == 0)
            try await reviewer.dismissGoogleDocEdit(offer, history: history)
            #expect(try await reviewer.reviewGoogleDocInsertion(id: "selected_1", history: history) == .noRecordedEdit)
            await #expect(throws: GoogleDriveFailure.changed) {
                try await reviewer.dismissGoogleDocEdit(offer, history: history)
            }
            #expect(await mock.observations == checked + 1)
            #expect(await mock.text == "A🧭 generated e\u{0301}B\n")
        }
        #expect(await mock.submissions == 1)
    }

    @Test func originalDocsRevisionIDRotationAloneKeepsThePendingEdit() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDocsEditHistory(stateDirectory: root)
        let mock = NativeDocTransport(.lostUnapplied)
        let author = try await Self.selectedDoc(mock)
        let capture = try await author.observeGoogleDocForEditing(id: "selected_1")
        let plan = try await author.prepareGoogleDocInsertion(in: capture, text: " reviewed ", atUTF16: 3)
        #expect(try await author.applyGoogleDocInsertion(plan, history: history) == .unconfirmed)
        await author.disconnect()
        await mock.changeObservedRevision("id-rotation")

        let reviewer = try await Self.selectedDoc(mock)
        #expect(try await reviewer.reviewGoogleDocInsertion(id: "selected_1", history: history) == .needsReview)
        let current = try await reviewer.observeGoogleDocForEditing(id: "selected_1")
        let next = try await reviewer.prepareGoogleDocInsertion(in: current, text: " different ", atUTF16: 3)
        await #expect(throws: GoogleDriveFailure.documentEditNeedsReview) {
            try await reviewer.applyGoogleDocInsertion(next, history: history)
        }
        #expect(await mock.submissions == 1)
    }

    @Test(arguments: [false, true])
    func originalDocsLiveEditKeepsItsReceiptReservedAcrossSessions(readback: Bool) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let (started, announce) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (resume, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let history = GoogleDocsEditHistory(stateDirectory: root)
        let hold = NativeDocTransport.Hold(readback: readback, announce: announce, resume: resume)
        let mock = NativeDocTransport(.accepted, hold: hold)
        let author = try await Self.selectedDoc(mock)
        let capture = try await author.observeGoogleDocForEditing(id: "selected_1")
        let plan = try await author.prepareGoogleDocInsertion(in: capture, text: " reviewed ", atUTF16: 3)
        let writer = Task {
            defer { announce.finish() }
            return try await author.applyGoogleDocInsertion(plan, history: history)
        }
        var events = started.makeAsyncIterator()
        guard await events.next() != nil else {
            _ = try await writer.value
            Issue.record("The generated writer did not reach the expected held request")
            return
        }
        let observed = await mock.observations
        let reviewer = try await Self.selectedDoc(mock)
        let independentHistory = GoogleDocsEditHistory(stateDirectory: root)
        #expect(try await reviewer.reviewGoogleDocInsertion(id: "selected_1", history: independentHistory) == .editInProgress)
        #expect(await mock.observations == observed)
        release.finish()
        #expect(try await writer.value == .verified(privateReviewPending: false))
        #expect(try await reviewer.reviewGoogleDocInsertion(id: "selected_1", history: independentHistory) == .noRecordedEdit)
        #expect(await mock.submissions == 1)
    }

    enum MiddleParagraphReply: CaseIterable, Sendable { case accepted, stale, cold }

    @Test(arguments: MiddleParagraphReply.allCases)
    func checkedDocsMiddleParagraphUsesOneRevisionGatedBatchAndColdReadback(_ result: MiddleParagraphReply) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = GoogleDocsEditHistory(stateDirectory: root)
        let mode: NativeDocTransport.Mode = switch result {
        case .accepted: .accepted
        case .stale: .lateRevision
        case .cold: .acceptedWithoutReadback
        }
        let wire = NativeDocTransport(mode, inheritsStyle: true, replacesParagraph: true,
            surrounding: ("Before the selected paragraph 🧭.\n", "Still here after.\n"))
        let session = try await Self.selectedDoc(wire)
        let checked = try await session.observeGoogleDocForEditing(id: "selected_1")
        #expect(checked.paragraphTexts == ["Before the selected paragraph 🧭.", "Draft for review", "Still here after."])
        #expect(checked.canReplaceParagraph(at: 1) && !checked.canInsertText)
        let plan = try await session.prepareGoogleDocReplacement(in: checked, text: "Checked text e\u{0301}.", paragraph: 1)
        let applied = try await session.applyGoogleDocReplacement(plan, history: history)
        switch result {
        case .accepted: #expect(applied == .verified(privateReviewPending: false))
        case .stale: #expect(applied == .rejected(privateReviewPending: false))
        case .cold:
            #expect(applied == .acceptedNeedsReview)
            await session.disconnect()
            let reopened = try await Self.selectedDoc(wire)
            #expect(try await reopened.reviewGoogleDocInsertion(id: "selected_1", history: history) == .verified(privateReviewPending: false))
        }
        #expect(await wire.text == (result == .stale ? "Collaborator text\n" : "Checked text e\u{0301}.\n"))
        #expect(await wire.submissions == 1)
    }

    private static func selectedDoc(_ transport: NativeDocTransport) async throws -> GoogleDriveSession {
        let session = GoogleDriveSession(transport: .init(responding: { request, limit in
            try await transport.respond(request, limit: limit)
        }))
        let picker = try Self.picker(state: UUID().uuidString)
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state))
        _ = try await session.addSelectedFile(picker, callback: callback)
        return session
    }

    private actor NativeDocTransport {
        enum Mode { case accepted, lateRevision, acceptedWithoutReadback, lostAccepted, lostUnapplied }
        enum Italic: Equatable, Sendable { case preserved, omittedOnReadback }
        struct Hold: Sendable {
            let readback: Bool
            let announce: AsyncStream<Void>.Continuation
            let resume: AsyncStream<Void>
        }
        private let mode: Mode
        private let documentID: String
        private let inheritsStyle: Bool
        private let replacesParagraph: Bool
        private let clearsParagraph: Bool
        private let italic: Italic?
        private let surrounding: (String, String)?
        private var hold: Hold?
        private let drive = Transport(googleDoc: true, browserFixtures: true, folderDocParent: "browse_child")
        private var revision = "previous"
        private var failsNextRead = false
        private var pendingMove: (remaining: Int, ancestor: Bool)?
        private var movedAncestor: Bool?
        private(set) var text: String
        private(set) var observations = 0
        private(set) var submissions = 0

        init(_ mode: Mode, documentID: String = "selected_1", inheritsStyle: Bool = false, replacesParagraph: Bool = false,
             clearsParagraph: Bool = false, priorText: String? = nil, hold: Hold? = nil, italic: Italic? = nil,
             surrounding: (String, String)? = nil) {
            self.mode = mode
            self.documentID = documentID
            self.inheritsStyle = inheritsStyle
            self.replacesParagraph = replacesParagraph
            self.clearsParagraph = clearsParagraph
            self.hold = hold
            self.italic = italic
            self.surrounding = surrounding
            self.text = priorText ?? (replacesParagraph ? "Draft for review\n" : "A🧭e\u{0301}B\n")
        }

        func changeRouteOnThirdEditMetadataRead(ancestor: Bool) { pendingMove = (3, ancestor) }
        func restoreFolder() { movedAncestor = nil }
        func changeAccount() async { await drive.changeAccount() }
        func changeObservedRevision(_ revision: String, text: String? = nil) {
            self.revision = revision
            if let text { self.text = text }
        }

        private func pauseIfNeeded(readback: Bool) async {
            guard let hold, hold.readback == readback else { return }
            self.hold = nil
            hold.announce.yield(())
            var events = hold.resume.makeAsyncIterator()
            _ = await events.next()
        }

        func respond(_ request: URLRequest, limit: Int) async throws -> GoogleDriveHTTPTransport.Response {
            guard let url = request.url else { throw GoogleDriveFailure.serviceUnavailable }
            if url.host != "docs.googleapis.com" {
                let body = try await drive.send(request, limit: limit)
                if url.path == "/drive/v3/files/browse_doc", url.query?.contains("canModifyContent") == true,
                   let move = pendingMove {
                    pendingMove = move.remaining > 1 ? (move.remaining - 1, move.ancestor) : nil
                    if move.remaining == 1 { movedAncestor = move.ancestor }
                }
                if let movedAncestor, url.path == (movedAncestor ? "/drive/v3/files/browse_child" : "/drive/v3/files/browse_doc"),
                   var row = try JSONSerialization.jsonObject(with: body) as? [String: Any] {
                    row["parents"] = ["outside_folder"]
                    return .init(status: 200, body: try JSONSerialization.data(withJSONObject: row))
                }
                return .init(status: 200, body: body)
            }
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer generated-token")
            if url.path == "/v1/documents/\(documentID)" && request.httpMethod == "GET" {
                observations += 1
                if submissions > 0 { await pauseIfNeeded(readback: true) }
                if failsNextRead {
                    failsNextRead = false
                    throw GoogleDriveFailure.serviceUnavailable
                }
                let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                #expect(limit == GoogleDocsTextRevision.maximumResponseBytes)
                #expect(fields.contains(.init(name: "includeTabsContent", value: "true")))
                #expect(fields.contains(.init(name: "commentsViewMode", value: "COMMENTS_VIEW_MODE_INCLUDED")))
                let runs = inheritsStyle && text.count > 1 ? [String(text.prefix(1)), String(text.dropFirst())] : [text]
                let showsItalic = italic != nil && !(italic == .omittedOnReadback && revision == "next")
                let observed: [String: Any] = GoogleDrivePickerTests.docItalicRun(alsoBold: !inheritsStyle)
                return .init(status: 200, body: try GoogleDrivePickerTests.docData(runs, revision: revision,
                    bold: inheritsStyle ? nil : true, namedStyles: italic == nil ? [:] : GoogleDrivePickerTests.docNormalTextStyle(),
                    documentID: documentID, runStyles: showsItalic ? Array(repeating: observed, count: runs.count) : nil,
                    surrounding: surrounding))
            }
            guard url.path == "/v1/documents/\(documentID):batchUpdate", request.httpMethod == "POST" else {
                throw GoogleDriveFailure.unsupportedItem
            }
            submissions += 1
            let encoded = try #require(request.httpBody)
            let body = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            #expect(limit == GoogleDocsTextRevision.maximumMutationResponse)
            #expect(body["writeControl"] as? [String: String] == ["requiredRevisionId": revision, "writeMode": "EDIT"])
            let requests = try #require(body["requests"] as? [[String: Any]])
            let deletesText = replacesParagraph && text.utf16.count > 1
            let startOfParagraph = 1 + (surrounding?.0.utf16.count ?? 0)
            try #require(requests.count == (deletesText ? 1 : 0) + (clearsParagraph ? 0 : 2))
            if deletesText {
                let deletion = try #require(requests[0]["deleteContentRange"] as? [String: Any])
                let range = try #require(deletion["range"] as? [String: Any])
                let tab = range["tabId"] as? String
                let start = range["startIndex"] as? Int
                let end = range["endIndex"] as? Int
                let newlineIndex = startOfParagraph + text.utf16.count - 1
                try #require(tab == "t.0" && start == startOfParagraph && end == newlineIndex)
            }
            var index = startOfParagraph
            var added = ""
            if clearsParagraph {
                try #require(deletesText && inheritsStyle)
            } else {
                let insertion = try #require(requests[requests.count - 2]["insertText"] as? [String: Any])
                let location = try #require(insertion["location"] as? [String: Any])
                index = try #require(location["index"] as? Int)
                added = try #require(insertion["text"] as? String)
                let fields = italic == nil ? "bold" : (inheritsStyle ? "italic" : "bold,italic")
                let values = italic == nil ? (inheritsStyle ? [:] : ["bold": true])
                    : GoogleDrivePickerTests.docItalicRun(alsoBold: !inheritsStyle)
                guard let style = requests.last?["updateTextStyle"] as? [String: Any], style["fields"] as? String == fields,
                      style["textStyle"] as? [String: Bool] == values,
                      let range = style["range"] as? [String: Any], range["tabId"] as? String == "t.0",
                      range["startIndex"] as? Int == index, range["endIndex"] as? Int == index + added.utf16.count else {
                    throw GoogleDriveFailure.unsupportedItem
                }
                try #require(location["tabId"] as? String == "t.0" && index >= 1 && !added.isEmpty)
            }
            await pauseIfNeeded(readback: false)
            if mode == .lateRevision {
                revision = "collaborator"
                text = "Collaborator text\n"
                return .init(status: 400, body: Data())
            }
            if mode == .lostUnapplied { throw GoogleDriveFailure.serviceUnavailable }
            revision = "next"
            if replacesParagraph {
                try #require(index == startOfParagraph)
                text.replaceSubrange(text.startIndex..<text.index(before: text.endIndex), with: added)
            } else {
                let utf16 = try #require(text.utf16.index(text.utf16.startIndex, offsetBy: index - 1, limitedBy: text.utf16.endIndex))
                let at = try #require(String.Index(utf16, within: text))
                text.insert(contentsOf: added, at: at)
            }
            if mode == .lostAccepted { throw GoogleDriveFailure.serviceUnavailable }
            failsNextRead = mode == .acceptedWithoutReadback
            var acknowledgement: [String: Any] = [
                "documentId": documentID, "replies": Array(repeating: [String: String](), count: requests.count),
                "writeControl": ["requiredRevisionId": "next"],
            ]
            if inheritsStyle {
                acknowledgement["suggestionResponses"] = Array(repeating: [String: String](), count: requests.count)
                acknowledgement["commentUpdateState"] = "NO_UPDATES_REQUESTED"
            }
            return .init(status: 200, body: try JSONSerialization.data(withJSONObject: acknowledgement))
        }
    }

    @Test func aChangedEditorBufferMakesNoGoogleDriveCopyRequest() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = GoogleDriveCopyHistory(stateDirectory: root)
        let box = UploadTransport(mode: .loseUploadResponse)
        let session = Self.uploadSession(box)
        let destination = try await Self.connectFolder(session)
        let draft = try TextDocumentValue.original(Self.body)

        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.publishNewTextCopy(draft, named: "Generated.txt", in: destination, history: history,
                confirming: { false })
        }
        #expect(await box.uploads == 0)
        #expect(try await history.pendingCopies().isEmpty)

        let result = try await session.publishNewTextCopy(draft, named: "Generated.txt", in: destination, history: history,
            confirming: { true })
        guard case .created("reserved_id", "Generated.txt", false) = result else {
            Issue.record("Expected only the newly confirmed buffer to publish")
            return
        }
        #expect(await box.uploads == 1)
    }

    @Test func newCopyReconcilesTheReservedIDAfterALostResponse() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = GoogleDriveCopyHistory(stateDirectory: root)
        let box = UploadTransport(mode: .loseUploadResponse)
        let session = Self.uploadSession(box)
        let destination = try await Self.connectFolder(session)
        let draft = try TextDocumentValue.original(Self.body)
        let result = try await session.publishNewTextCopy(draft, named: "Generated.txt", in: destination, history: history)
        guard case .created("reserved_id", "Generated.txt", false) = result else {
            Issue.record("The independent readback should verify the reserved ID")
            return
        }
        #expect(await box.uploads == 1)
        #expect(try await history.pendingCopies().isEmpty)
    }

    @Test func uncertainCopySurvivesDisconnectAndUsesOnlyAReadbackWhenReopened() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = GoogleDriveCopyHistory(stateDirectory: root)
        let box = UploadTransport(mode: .wrongMedia)
        let session = Self.uploadSession(box)
        let destination = try await Self.connectFolder(session)
        let draft = try TextDocumentValue.original(Self.body)
        let result = try await session.publishNewTextCopy(draft, named: "Generated.txt", in: destination, history: history)
        guard case .needsReview(let review) = result else { Issue.record("Expected a retained output receipt"); return }

        let freshHistory = GoogleDriveCopyHistory(stateDirectory: root)
        let cold = try await freshHistory.pendingCopies()
        #expect(cold.map(\.id) == [review.id])
        await #expect(throws: GoogleDriveFailure.copyNeedsReview) {
            _ = try await session.publishNewTextCopy(draft, named: "Generated.txt", in: destination, history: freshHistory)
        }
        #expect(await box.uploads == 1)
        await session.disconnect()
        await box.useVerifiedMedia()
        let reconnected = Self.uploadSession(box)
        let renewed = try await Self.connectFolder(reconnected)
        let verified = try await reconnected.verifyCopy(try #require(cold.first), in: renewed, history: freshHistory)
        guard case .created("reserved_id", "Generated.txt", false) = verified else { Issue.record("Cold copy verification failed"); return }
        #expect(await box.uploads == 1)
        #expect(try await freshHistory.pendingCopies().isEmpty)
    }

    private static func uploadSession(_ box: UploadTransport) -> GoogleDriveSession {
        GoogleDriveSession(transport: .init { request, limit in try await box.send(request, limit: limit) })
    }

    @Test func newFolderCanBeVerifiedAfterAnUncertainSendAndPermissionChange() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDriveCopyHistory(stateDirectory: root)
        let transport = UploadTransport(mode: .wrongFolderKind)
        let session = Self.uploadSession(transport)
        let picker = try Self.picker(state: "generated-new-folder", selection: .folder)
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state, fileID: "chosen_folder"))
        let page = try await session.selectFolder(picker, callback: callback)
        #expect(page.canAddChildren)
        await #expect(throws: GoogleDriveFailure.invalidCopyName) {
            try await session.createFolder(named: "bad/name", in: page, history: history)
        }
        let outcome = try await session.createFolder(named: "Generated Meeting Notes", in: page, history: history)
        guard case .needsReview(let review) = outcome else { Issue.record("The changed kind should hold the result"); return }
        #expect(review.isFolder && review.name == "Generated Meeting Notes")
        let nativeRoot = try await session.beginBrowser(from: page)
        let nativePage = try await session.browse(nativeRoot)
        #expect(try await session.copyReviews(in: nativePage, history: history).map(\.id) == [review.id])
        let unrelated = UUID()
        try await history.add(.init(version: 1, id: unrelated, accountBinding: Data(repeating: 0, count: 32),
            folderID: "chosen_folder", fileID: "unrelated", name: "Generated other account.txt", byteCount: 0,
            digest: Data(SHA256.hash(data: Data()))))
        let pickerScope = GoogleDrivePickerCopyScope.currentPage(nativePage)
        #expect(try await session.pickerCopyReviews(in: pickerScope, history: history).map(\.id) == [review.id])
        if let other = try await history.pendingCopies().first(where: { $0.id == unrelated }) {
            await #expect(throws: GoogleDriveFailure.accountChanged) {
                try await session.forgetPickerCopyReview(other, in: pickerScope, history: history)
            }
            try await history.retire(history.reserveReview(other))
        }
        await session.closeBrowser(nativeRoot.browserID)
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.copyReviews(in: nativePage, history: history)
        }
        await #expect(throws: GoogleDriveFailure.copyNeedsReview) {
            try await session.createFolder(named: review.name, in: page, history: history)
        }
        #expect(await transport.uploads == 1)
        #expect(await transport.mediaReads == 0)

        await session.disconnect()
        let coldHistory = GoogleDriveCopyHistory(stateDirectory: root)
        let record = try #require(try await coldHistory.pendingCopies().first)
        #expect(record.id == review.id && record.isFolder)
        await transport.useVerifiedMedia()
        await transport.makeParentReadOnly()
        let reopened = Self.uploadSession(transport)
        let current = try await reopened.selectFolder(picker, callback: callback)
        #expect(!current.canAddChildren)
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await reopened.createFolder(named: "Another folder", in: current, history: coldHistory)
        }
        let verification = try await Self.connectFolder(reopened, verificationOnly: true)
        #expect(try await reopened.pickerCopyReviews(in: .selectedFolder(verification), history: coldHistory).map(\.id) == [review.id])
        let text = try TextDocumentValue.original(Self.body)
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await reopened.publishNewTextCopy(text, named: "Read permission only.txt", in: verification, history: coldHistory)
        }
        guard case .created("reserved_id", "Generated Meeting Notes", false) =
                try await reopened.verifyCopy(record, in: verification, history: coldHistory) else {
            Issue.record("The exact reserved folder did not reconcile")
            return
        }
        #expect(try await coldHistory.pendingCopies().isEmpty)
        #expect(await transport.uploads == 1)
        #expect(await transport.mediaReads == 0)
    }

    @Test func nativeDriveUploadUsesTheExistingLocalDragObservation() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let file = root.appendingPathComponent("Selected.txt")
        try Self.body.write(to: file, options: .withoutOverwriting)
        let engine = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("history"))
        let source = try await engine.observeSelection([file])
        let worker = LocalFileSystem()
        let admitted = try await worker.observeGoogleDriveUpload(file, excluding: [], retaining: true, matching: source)
        #expect(try await worker.readGoogleDriveUpload(admitted, retaining: true) == Self.body)
        let retained = root.appendingPathComponent("Retained Original.txt")
        try FileManager().moveItem(at: file, to: retained)
        try Self.body.write(to: file, options: .withoutOverwriting)
        await #expect(throws: GoogleDriveFailure.localUploadChanged) {
            _ = try await worker.observeGoogleDriveUpload(file, excluding: [], retaining: true, matching: source)
        }
        let chosen = try await worker.observeGoogleDriveUpload(file, excluding: [], retaining: true)
        #expect(try await worker.readGoogleDriveUpload(chosen, retaining: true) == Self.body)
        #expect(try Data(contentsOf: retained) == Self.body)
    }

    @Test func localUploadChecksTheSelectedSourceAndReconcilesExactBinaryBytes() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let file = root.appendingPathComponent("Generated Data.bin")
        let body = Data([0, 0xFF, 0x80, 0x0D, 0x0A, 1])
        try body.write(to: file)
        let local = LocalFileSystem()
        await #expect(throws: GoogleDriveFailure.localUploadUnavailable) {
            try await local.observeGoogleDriveUpload(file, excluding: [root], retaining: nil)
        }
        let picker = try Self.picker(state: "generated-local-upload", selection: .folder)
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state, fileID: "chosen_folder"))
        let selection = try await local.observeGoogleDriveUpload(file, excluding: [], retaining: nil)
        let history = GoogleDriveCopyHistory(stateDirectory: root)
        let changed = UploadTransport(mode: .verifiedMedia, expectedBytes: body, onAllocate: {
            try body.write(to: file, options: .atomic)
        })
        let old = Self.uploadSession(changed)
        let outdatedPage = try await old.selectFolder(picker, callback: callback)
        await #expect(throws: GoogleDriveFailure.localUploadChanged) {
            try await old.uploadLocalFile(selection, named: selection.name, in: outdatedPage, history: history,
                                          using: local, retaining: nil)
        }
        #expect(await changed.uploads == 0)
        #expect(try await history.pendingCopies().isEmpty)

        let current = try await local.observeGoogleDriveUpload(file, excluding: [], retaining: nil)
        let transport = UploadTransport(mode: .convertedToWorkspace, expectedBytes: body,
                                        expectedMediaType: "application/octet-stream", reportedMediaType: "text/plain")
        let session = Self.uploadSession(transport)
        let page = try await session.selectFolder(picker, callback: callback)
        let result = try await session.uploadLocalFile(current, named: current.name, in: page, history: history,
                                                       using: local, retaining: nil)
        guard case .needsReview(let pending) = result else { Issue.record("A Workspace conversion verified as an upload"); return }
        #expect(pending.isUploadedFile && !pending.isFolder)
        #expect(await transport.mediaReads == 0)
        await transport.useWrongMedia()
        let fresh = try await session.navigate(from: page, to: .firstPage)
        #expect(try await session.verifyCopy(pending, in: page, history: history) == nil)
        await #expect(throws: GoogleDriveFailure.copyNeedsReview) {
            try await session.verifyCopy(pending, in: fresh, history: history)
        }
        #expect(await transport.mediaReads == 1)
        #expect(try Data(contentsOf: file) == body)
        await session.disconnect()
        await transport.useVerifiedMedia()
        let cold = Self.uploadSession(transport)
        let reopened = GoogleDriveCopyHistory(stateDirectory: root)
        let same = try #require(try await reopened.pendingCopies().first)
        let destination = try await Self.connectFolder(cold, verificationOnly: true)
        guard case .created("reserved_id", "Generated Data.bin", false) =
                try await cold.verifyCopy(same, in: destination, history: reopened) else {
            Issue.record("The exact binary Drive copy could not be confirmed")
            return
        }
        #expect(await transport.uploads == 1)
        #expect(await transport.mediaReads == 2)
        #expect(try await reopened.pendingCopies().isEmpty)
    }

    private enum LargeUploadCase: String, CaseIterable, Sendable {
        case complete, wrongRange, foreignLocation, stopped, lateLocalReplacement, coldReadback
    }

    @Test(arguments: LargeUploadCase.allCases)
    private func largeDriveUploadBindsItsSessionAndVerifiesOneReservedOutput(mode: LargeUploadCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let file = root.appendingPathComponent("Generated Large.bin")
        var fixture = Data(repeating: 0x6B, count: GoogleDriveLocalUpload.maximumBytes + 73)
        fixture[GoogleDriveResumableUpload.maximumChunkBytes] = 0xF0
        fixture[fixture.count - 1] = 0xB1
        let bytes = fixture
        try bytes.write(to: file, options: .withoutOverwriting)
        let local = LocalFileSystem()
        await #expect(throws: GoogleDriveFailure.responseLimit) {
            _ = try await local.observeGoogleDriveUpload(file, excluding: [], retaining: nil)
        }
        let selected = try await local.observeGoogleDriveUpload(file, excluding: [], retaining: nil, allowingLargeFile: true)
        #expect(selected.byteCount == bytes.count)
        let history = GoogleDriveCopyHistory(stateDirectory: root)
        let transport = LargeUploadTransport(mode: mode, bytes: bytes, thenReplace: {
            try bytes.write(to: file, options: .atomic)
        })
        let worker = GoogleDriveHTTPTransport(responding: { try await transport.send($0, limit: $1) })
        let session = GoogleDriveSession(transport: worker)
        let picker = try Self.picker(state: "large-upload-generated", selection: .folder)
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state, fileID: "chosen_folder"))
        let chosen = try await session.selectFolder(picker, callback: callback)
        let browser = try await session.beginBrowser(from: chosen)
        let page = try await session.browse(browser)
        let progress = UploadProgress()
        let operation = Task {
            try await session.uploadLocalFile(selected, named: selected.name, in: page, history: history,
                using: local, retaining: nil, uploadedBytes: { acknowledged, total in
                    await progress.append(acknowledged, total: total)
                    if mode == .stopped { withUnsafeCurrentTask { $0?.cancel() } }
                })
        }
        let result = try await operation.value
        let chunk = GoogleDriveResumableUpload.maximumChunkBytes
        let wholeUpload = mode == .complete || mode == .coldReadback
        let attempts = wholeUpload ? 3 : (mode == .wrongRange || mode == .stopped ? 1 : 0)
        #expect(await transport.starts == 1)
        #expect(await transport.uploadAttempts == attempts)
        #expect(await progress.offsets == (wholeUpload ? [chunk, chunk * 2, bytes.count] : (mode == .stopped ? [chunk] : [])))
        if mode == .complete {
            guard case .created("reserved_id", "Generated Large.bin", false) = result else {
                Issue.record("Complete upload did not verify the reserved ID")
                return
            }
            #expect(try await history.pendingCopies().isEmpty)
            #expect(await transport.mediaReads == 1)
        } else {
            guard case .needsReview(let review) = result else {
                Issue.record("An interrupted upload did not keep its private record")
                return
            }
            let records = try await history.pendingCopies()
            #expect(records.count == 1 && records.first?.id == review.id)
            #expect(review.isUploadedFile && review.intent.kind == .largeFile
                && review.intent.fileID == "reserved_id" && review.intent.byteCount == bytes.count
                && review.intent.digest == Data(SHA256.hash(data: bytes)))
            if mode == .coldReadback {
                await session.disconnect()
                let cold = GoogleDriveSession(transport: worker)
                let reopened = GoogleDriveCopyHistory(stateDirectory: root)
                let destination = try await Self.connectFolder(cold, verificationOnly: true)
                guard case .created("reserved_id", "Generated Large.bin", false) =
                        try await cold.verifyCopy(review, in: destination, history: reopened) else {
                    Issue.record("The exact completed upload did not verify after reconnect")
                    return
                }
                #expect(await transport.mediaReads == 2)
                #expect(await transport.starts == 1)
                #expect(await transport.uploadAttempts == attempts)
                #expect(try await reopened.pendingCopies().isEmpty)
            } else { #expect(await transport.mediaReads == 0) }
        }
        #expect(try Data(contentsOf: file) == bytes)
        let stage = root.appendingPathComponent("google-drive-download-staging", isDirectory: true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: stage.path).sorted()
            == [".record-lock", ".traverse-drive-download-v1"])
    }

    @Test func resumableDriveAddressAndAcknowledgementAreStrictlyBound() throws {
        let origin = "https://www.googleapis.com/upload/drive/v3/files"
        for address in [
            "https://uploads.invalid/upload/drive/v3/files?upload_id=generated",
            origin + "?upload_id=generated&upload_id=another",
            origin + "?upload_id=generated&redirect=https%3A%2F%2Fexample.invalid",
            origin + "?upload_id=generated#fragment",
            "https://user@www.googleapis.com/upload/drive/v3/files?upload_id=generated",
            "https://www.googleapis.com:443/upload/drive/v3/files?upload_id=generated",
            "https://www.googleapis.com/upload/drive/v3/files/other?upload_id=generated",
        ] {
            #expect(throws: GoogleDriveFailure.copyNeedsReview) {
                _ = try GoogleDriveResumableUpload(started: .init(status: 200, body: Data(), location: address))
            }
        }
        let upload = try GoogleDriveResumableUpload(started: .init(status: 200, body: Data(),
            location: origin + "?uploadType=resumable&upload_id=generated_session"))
        try upload.requireAcknowledgement(.init(status: 308, body: Data(), range: "bytes=0-41"), through: 42,
            total: 140, reservedID: "generated")
        #expect(throws: GoogleDriveFailure.copyNeedsReview) {
            try upload.requireAcknowledgement(.init(status: 308, body: Data(), location: origin, range: "bytes=0-41"),
                through: 42, total: 140, reservedID: "generated")
        }
        #expect(throws: GoogleDriveFailure.copyNeedsReview) {
            try upload.requireAcknowledgement(.init(status: 200, body: Data(#"{"id":"different"}"#.utf8)),
                through: 140, total: 140, reservedID: "generated")
        }
    }

    private enum FolderUploadCase: String, CaseIterable, Sendable {
        case complete, movedOutputFolder, replacedLocalFile, stopped, unconfirmedSecondFile
    }

    @Test(arguments: FolderUploadCase.allCases)
    private func folderUploadChecksAllLocalChildrenAndUsesOnlyTheNewDriveParent(mode: FolderUploadCase) async throws {
        let base = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: base) }
        let source = base.appendingPathComponent("Generated Source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        let payloads = ["A.txt": Self.body, "B.txt": Self.secondBody, "C.bin": Data([0, 0xff, 3, 5])]
        for (name, data) in payloads { try data.write(to: source.appendingPathComponent(name), options: .withoutOverwriting) }
        let local = LocalFileSystem()
        let selection: GoogleDriveLocalFolderUpload
        if mode == .complete {
            guard case .folder(let dropped) = try await local.observeGoogleDriveDrop(source, excluding: [], retaining: nil,
                allowingLargeFile: true, matching: nil) else {
                Issue.record("The flat folder drop did not produce a checked folder")
                return
            }
            selection = dropped
        } else {
            selection = try await local.observeGoogleDriveFolderUpload(source, excluding: [], retaining: nil)
        }
        #expect(selection.fileNames == ["A.txt", "B.txt", "C.bin"])
        let history = GoogleDriveCopyHistory(stateDirectory: base)
        let fixture = FolderUploadTransport(mode: mode)
        let session = GoogleDriveSession(transport: .init { try await fixture.send($0, limit: $1) })
        let picker = try Self.picker(state: "native-folder-upload", selection: .folder)
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state, fileID: "chosen_folder"))
        let chosen = try await session.selectFolder(picker, callback: callback)
        let browser = try await session.beginBrowser(from: chosen)
        let page = try await session.browse(browser)
        let operation = Task {
            try await session.uploadLocalFolder(selection, named: "Uploaded Sources", in: page, history: history,
                using: local, retaining: nil, filesVerified: { completed, _ in
                    guard completed == 1 else { return }
                    if mode == .stopped { withUnsafeCurrentTask { $0?.cancel() } }
                    if mode == .replacedLocalFile {
                        do { try Self.secondBody.write(to: source.appendingPathComponent("B.txt"), options: .atomic) }
                        catch { Issue.record("Could not replace the owned local test fixture") }
                    }
                })
        }
        let result = try await operation.value
        guard case .created("folder_upload", "Uploaded Sources", false) = result.folder else {
            Issue.record("The new folder did not verify before its file group")
            return
        }
        let expected: (verified: Int, sent: [String], reason: GoogleDriveFolderUploadOutcome.Interruption?) = switch mode {
        case .complete: (3, ["A.txt", "B.txt", "C.bin"], nil)
        case .movedOutputFolder: (0, [], .sourceOrFolderChanged)
        case .replacedLocalFile: (1, ["A.txt"], .sourceOrFolderChanged)
        case .stopped: (1, ["A.txt"], .stopped)
        case .unconfirmedSecondFile: (1, ["A.txt", "B.txt"], .checkChildActivity)
        }
        #expect(result.totalFiles == payloads.count && result.filesVerified == expected.verified && result.interruption == expected.reason)
        #expect(await fixture.folderWrites == 1)
        let sent = await fixture.files
        #expect(sent.map(\.name) == expected.sent)
        #expect(sent.allSatisfy { $0.data == payloads[$0.name] })
        for (name, data) in payloads { #expect(try Data(contentsOf: source.appendingPathComponent(name)) == data) }
        let pending = try await history.pendingCopies()
        if mode == .unconfirmedSecondFile {
            #expect(pending.count == 1 && pending.first?.name == "B.txt"
                && pending.first?.intent.folderID == "folder_upload" && pending.first?.intent.fileID == "folder_child_2")
        } else { #expect(pending.isEmpty) }
    }

    private enum MyDriveFolderDuplicateCase: CaseIterable, Sendable {
        case complete, empty, occupied, copyDenied, changedBeforeCopy, changedBetweenFiles, unconfirmedFile, otherPane
    }

    private enum SeparateDriveFolderCase: CaseIterable, Sendable {
        case complete, sameAccount, retiredDestination, occupied, sourceChanged, uncertainChild
    }

    @Test(arguments: SeparateDriveFolderCase.allCases)
    private func copiesCheckedMyDriveFoldersBetweenSeparateAccounts(_ sample: SeparateDriveFolderCase) async throws {
        let storage = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: storage) }
        let history = GoogleDriveCopyHistory(stateDirectory: storage)
        let sourceWire = FolderUploadTransport(mode: .complete, fullAccount: true, duplicateFolder: .complete, account: "generated-work")
        let targetWire = FolderUploadTransport(mode: sample == .uncertainChild ? .unconfirmedSecondFile : .complete,
            fullAccount: true, duplicateFolder: sample == .occupied ? .occupied : nil,
            account: sample == .sameAccount ? "generated-work" : "generated-personal")
        func open(_ wire: FolderUploadTransport) async throws -> (GoogleDriveSession, GoogleDriveFolderPage) {
            let session = GoogleDriveSession(transport: .init { try await wire.send($0, limit: $1) })
            let attempt = try GoogleDriveOAuthAttempt(clientID: Self.client, port: 49321, state: "generated-separate-accounts",
                verifier: String(repeating: "p", count: 43))
            let consent = GoogleDriveAccountConsent(attempt: attempt)
            let callback = try consent.parseCallback(Self.returnURL(consent.redirectURL, state: attempt.state,
                fileID: nil, scope: GoogleDriveAccountConsent.scope))
            let home = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
            let browser = try await session.beginBrowser(from: home)
            return (session, try await session.browse(browser))
        }
        let (source, from) = try await open(sourceWire)
        let (target, to) = try await open(targetWire)
        let item = try #require(from.items.first { $0.id == "duplicate_source" })
        #expect(to.allowsReceivingFolderCopyAcrossAccounts(item, from: from) == (sample != .sameAccount))
        if sample == .sameAccount {
            await #expect(throws: GoogleDriveFailure.folderDuplicateUnavailable) {
                try await source.inspectFolderCopyToOtherAccount(id: item.id, from: from, to: to, using: target)
            }
            #expect(await (sourceWire.folderWrites, targetWire.folderWrites) == (0, 0))
            return
        }
        let offer = try await source.inspectFolderCopyToOtherAccount(id: item.id, from: from, to: to, using: target)
        #expect(offer.name == "Original" && offer.fileCount == 2 && !offer.requiresDifferentName)
        #expect(await sourceWire.sourceReads.isEmpty)
        if sample == .retiredDestination { _ = try await target.navigate(from: to, to: .currentPage) }
        if sample == .occupied || sample == .retiredDestination {
            let failure: GoogleDriveFailure = sample == .occupied ? .copyNameTaken : .changed
            await #expect(throws: failure) {
                try await source.copyFolderToOtherAccount(offer, named: "Uploaded Sources", from: from,
                    to: to, using: target, history: history, confirming: { true })
            }
            #expect(await (sourceWire.folderWrites, targetWire.folderWrites) == (0, 0))
            #expect(await sourceWire.sourceReads.isEmpty)
            #expect(try await history.pendingCopies().isEmpty)
            return
        }
        let outcome = try await source.copyFolderToOtherAccount(offer, named: "Uploaded Sources", from: from,
            to: to, using: target, history: history, confirming: { true }, filesVerified: { completed, _ in
                if completed == 1 && sample == .sourceChanged { await sourceWire.changeDuplicateSource() }
            })
        guard case .created("folder_upload", "Uploaded Sources", false) = outcome.folder else {
            Issue.record("The receiving account did not verify the new folder")
            return
        }
        let expectedNames = sample == .sourceChanged ? ["A.txt"] : ["A.txt", "B.txt"]
        let copies = await targetWire.files
        #expect(await (sourceWire.folderWrites, targetWire.folderWrites) == (0, 1))
        let (sourceWrites, destinationReads) = await (sourceWire.files, targetWire.sourceReads)
        #expect(sourceWrites.isEmpty && destinationReads.isEmpty)
        #expect(await sourceWire.sourceReads == expectedNames)
        #expect(copies.map(\.name) == expectedNames && copies.allSatisfy { $0.parent == "folder_upload" })
        #expect(copies.map(\.data) == expectedNames.map { $0 == "A.txt" ? Self.body : Self.secondBody })
        let sourceActivity = try await source.accountCopyActivity(in: from, history: history)
        let targetActivity = try await target.accountCopyActivity(in: to, history: history)
        #expect(sourceActivity.isEmpty)
        if sample == .uncertainChild {
            #expect(outcome.filesVerified == 1 && outcome.interruption == .checkChildActivity)
            #expect(targetActivity.map(\.review.name) == ["B.txt"])
        } else {
            #expect(outcome.filesVerified == expectedNames.count)
            #expect(outcome.interruption == (sample == .sourceChanged ? .sourceOrFolderChanged : nil))
            #expect(targetActivity.isEmpty)
        }
    }

    @Test(arguments: MyDriveFolderDuplicateCase.allCases)
    private func duplicatesACheckedMyDriveFolderWithoutReplayingAnyItem(_ sample: MyDriveFolderDuplicateCase) async throws {
        let storage = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: storage) }
        let fixture = FolderUploadTransport(mode: sample == .unconfirmedFile ? .unconfirmedSecondFile : .complete,
            fullAccount: true, duplicateFolder: sample)
        let session = GoogleDriveSession(transport: .init { try await fixture.send($0, limit: $1) })
        func connect(_ target: GoogleDriveSession) async throws -> GoogleDriveFolderPage {
            let attempt = try GoogleDriveOAuthAttempt(clientID: Self.client, port: 49321, state: "generated-folder-copy",
                verifier: String(repeating: "p", count: 43))
            let consent = GoogleDriveAccountConsent(attempt: attempt)
            let callback = try consent.parseCallback(Self.returnURL(consent.redirectURL, state: attempt.state, fileID: nil,
                scope: GoogleDriveAccountConsent.scope))
            let account = try await target.connectAccount(consent, callback: callback, clientSecret: nil)
            return try await target.browse(target.beginBrowser(from: account))
        }
        let page = try await connect(session)
        let item = try #require(page.items.first { $0.id == "duplicate_source" })
        #expect(page.allowsFolderDuplicate(item))
        if sample == .otherPane {
            let before = try await session.openCurrentFolderInNewTab(from: page)
            let old = try await session.inspectFolderCopyToOtherBrowser(id: item.id, from: page, to: before)
            let receiving = try await session.navigate(from: before, to: .currentPage)
            let history = GoogleDriveCopyHistory(stateDirectory: storage)
            await #expect(throws: GoogleDriveFailure.changed) {
                try await session.copyFolderToOtherBrowser(old, named: "Uploaded Sources", from: page, to: receiving,
                    history: history, confirming: { true })
            }
            #expect(await fixture.sourceReads.isEmpty)
            #expect(await fixture.folderWrites == 0)
            let review = try await session.inspectFolderCopyToOtherBrowser(id: item.id, from: page, to: receiving)
            #expect(review.requiresDifferentName && review.fileCount == 2)
            await #expect(throws: GoogleDriveFailure.invalidCopyName) {
                try await session.copyFolderToOtherBrowser(review, named: item.name, from: page, to: receiving,
                    history: history, confirming: { true })
            }
            let result = try await session.copyFolderToOtherBrowser(review, named: "Uploaded Sources", from: page, to: receiving,
                history: history, confirming: { true })
            #expect(result.filesVerified == 2 && result.interruption == nil)
            #expect(await fixture.files.map(\.name) == ["A.txt", "B.txt"])
            #expect(await fixture.folderWrites == 1)
            #expect(try await history.pendingCopies().isEmpty)
            return
        }
        if sample == .copyDenied {
            await #expect(throws: GoogleDriveFailure.folderDuplicateUnavailable) {
                try await session.inspectFolderDuplicate(id: item.id, in: page)
            }
            #expect(await fixture.sourceReads.isEmpty)
            #expect(await fixture.folderWrites == 0)
            return
        }
        let offer = try await session.inspectFolderDuplicate(id: item.id, in: page)
        #expect(offer.name == "Original" && offer.fileCount == (sample == .empty ? 0 : 2))
        #expect(await fixture.sourceReads.isEmpty)
        #expect(await fixture.folderWrites == 0)
        let history = GoogleDriveCopyHistory(stateDirectory: storage)
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.duplicateFolder(offer, named: "Uploaded Sources", in: page, history: history, confirming: { false })
        }
        #expect(await fixture.sourceReads.isEmpty)
        #expect(await fixture.folderWrites == 0)
        if sample == .changedBeforeCopy { await fixture.changeDuplicateSource() }
        if sample == .occupied || sample == .changedBeforeCopy {
            let expected: GoogleDriveFailure = sample == .occupied ? .copyNameTaken : .changed
            await #expect(throws: expected) {
                try await session.duplicateFolder(offer, named: "Uploaded Sources", in: page, history: history, confirming: { true })
            }
            #expect(await fixture.sourceReads.isEmpty)
            #expect(await fixture.folderWrites == 0)
            #expect(try await history.pendingCopies().isEmpty)
            return
        }
        let outcome = try await session.duplicateFolder(offer, named: "Uploaded Sources", in: page, history: history, confirming: { true },
            filesVerified: { completed, _ in
                if completed == 1 && sample == .changedBetweenFiles { await fixture.changeDuplicateSource() }
            })
        guard case .created("folder_upload", "Uploaded Sources", false) = outcome.folder else {
            Issue.record("The exact copy folder was not verified")
            return
        }
        let expectedNames = sample == .empty ? [] : sample == .changedBetweenFiles ? ["A.txt"] : ["A.txt", "B.txt"]
        let files = await fixture.files
        #expect(await fixture.folderWrites == 1)
        #expect(await fixture.sourceReads == expectedNames)
        #expect(files.map(\.name) == expectedNames && files.allSatisfy { $0.parent == "folder_upload" })
        #expect(files.map(\.data) == expectedNames.map { $0 == "A.txt" ? Self.body : Self.secondBody })
        let pending = try await history.pendingCopies()
        if sample == .unconfirmedFile {
            #expect(outcome.filesVerified == 1 && outcome.interruption == .checkChildActivity && pending.count == 1)
            let record = try #require(pending.first)
            #expect(record.name == "B.txt" && record.intent.folderID == "folder_upload" && record.intent.fileID == "folder_child_2")
            await fixture.allowDuplicateReadback()
            let cold = GoogleDriveSession(transport: .init { try await fixture.send($0, limit: $1) })
            let home = try await connect(cold)
            let destination = try await cold.navigate(from: home, to: .child("folder_upload"))
            let visible = try #require(try await cold.copyReviews(in: destination, history: history).first)
            guard case .created("folder_child_2", "B.txt", false) = try await cold.verifyCopy(visible, in: destination, history: history) else {
                Issue.record("Cold review did not verify the reserved file")
                return
            }
            #expect(try await history.pendingCopies().isEmpty)
            #expect(await fixture.folders.count == 1)
            #expect(await fixture.files.count == 2)
        } else {
            #expect(pending.isEmpty && outcome.filesVerified == expectedNames.count)
            #expect(outcome.interruption == (sample == .changedBetweenFiles ? .sourceOrFolderChanged : nil))
        }
    }

    @Test(arguments: [false, true])
    func myDriveFolderUploadChecksNestedParentsAndRetainsEmptyFolders(moveCreatedRoot: Bool) async throws {
        let base = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: base) }
        let source = base.appendingPathComponent("Project", isDirectory: true)
        let branch = source.appendingPathComponent("Branch", isDirectory: true)
        let empty = branch.appendingPathComponent("Empty", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        let first = source.appendingPathComponent("A.txt"), second = branch.appendingPathComponent("B.txt")
        try Self.body.write(to: first, options: .withoutOverwriting)
        try Self.secondBody.write(to: second, options: .withoutOverwriting)
        let local = LocalFileSystem()
        guard case .folder(let selection) = try await local.observeGoogleDriveDrop(source, excluding: [], retaining: nil,
            allowingLargeFile: true, matching: nil, allowingSubfolders: true) else {
            Issue.record("Nested folder did not produce a checked upload")
            return
        }
        #expect(selection.fileNames == ["A.txt", "Branch/B.txt"])
        #expect(selection.subfolderNames == ["Branch", "Branch/Empty"])

        let fixture = FolderUploadTransport(mode: moveCreatedRoot ? .movedOutputFolder : .complete, fullAccount: true)
        let session = GoogleDriveSession(transport: .init { try await fixture.send($0, limit: $1) })
        let attempt = try GoogleDriveOAuthAttempt(clientID: Self.client, port: 49321, state: "nested-account-upload",
            verifier: String(repeating: "c", count: 43))
        let consent = GoogleDriveAccountConsent(attempt: attempt)
        let callback = try consent.parseCallback(Self.returnURL(consent.redirectURL, state: attempt.state, fileID: nil,
            scope: GoogleDriveAccountConsent.scope))
        let connected = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let browser = try await session.beginBrowser(from: connected)
        let page = try await session.browse(browser)
        #expect(page.showsAccountDrive)
        let history = GoogleDriveCopyHistory(stateDirectory: base)
        let result = try await session.uploadLocalFolder(selection, named: "Uploaded Sources", in: page,
            history: history, using: local, retaining: nil)
        guard case .created("folder_upload", "Uploaded Sources", false) = result.folder else {
            Issue.record("Output folder did not verify before the nested upload")
            return
        }
        let folders = await fixture.folders
        let files = await fixture.files
        #expect(result.totalFiles == 2 && result.totalSubfolders == 2)
        if moveCreatedRoot {
            #expect(result.interruption == .sourceOrFolderChanged)
            #expect(result.filesVerified == 0 && result.subfoldersVerified == 0)
            #expect(folders.count == 1 && files.isEmpty)
        } else {
            #expect(result.interruption == nil)
            #expect(result.filesVerified == 2 && result.subfoldersVerified == 2)
            #expect(folders.map(\.name) == ["Uploaded Sources", "Branch", "Empty"])
            let branchID = try #require(folders.first { $0.name == "Branch" }?.id)
            #expect(folders.map(\.parent) == ["chosen_folder", "folder_upload", branchID])
            #expect(files.map(\.name) == ["A.txt", "B.txt"])
            #expect(files.map(\.parent) == ["folder_upload", branchID])
            #expect(files.map(\.data) == [Self.body, Self.secondBody])
        }
        #expect(try await history.pendingCopies().isEmpty)
        #expect(try Data(contentsOf: first) == Self.body && Data(contentsOf: second) == Self.secondBody)
    }

    @Test func folderUploadInventoryRefusesAnIncompleteOrUnobservedTree() async throws {
        let base = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: base) }
        let folder = base.appendingPathComponent("Generated Scope", isDirectory: true)
        let nested = folder.appendingPathComponent("Nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let local = LocalFileSystem()
        await #expect(throws: GoogleDriveFailure.localFolderUploadUnavailable) {
            _ = try await local.observeGoogleDriveFolderUpload(folder, excluding: [], retaining: nil)
        }
        let tooDeep = nested.appendingPathComponent("One/Two", isDirectory: true)
        try FileManager.default.createDirectory(at: tooDeep, withIntermediateDirectories: true)
        await #expect(throws: GoogleDriveFailure.localFolderUploadUnavailable) {
            _ = try await local.observeGoogleDriveFolderUpload(folder, excluding: [], retaining: nil, allowingSubfolders: true)
        }
        try FileManager.default.removeItem(at: nested)
        for number in 0...GoogleDriveLocalFolderUpload.maximumFiles {
            try Data([1]).write(to: folder.appendingPathComponent("Generated-\(number).txt"), options: .withoutOverwriting)
        }
        await #expect(throws: GoogleDriveFailure.localFolderUploadUnavailable) {
            _ = try await local.observeGoogleDriveFolderUpload(folder, excluding: [], retaining: nil)
        }
        await #expect(throws: GoogleDriveFailure.localFolderUploadUnavailable) {
            _ = try await local.observeGoogleDriveFolderUpload(folder, excluding: [base], retaining: nil)
        }
    }

    @Test func driveDropUsesTheObservedObjectInsteadOfTheURLDirectoryHint() async throws {
        let base = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: base) }
        let folder = base.appendingPathComponent("Generated Drop", isDirectory: false)
        let engine = RecoverableFileOperations(journalDirectory: base.appendingPathComponent("Journal"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let file = folder.appendingPathComponent("Note.txt")
        try Self.body.write(to: file)
        let local = LocalFileSystem()
        let observed = try await engine.observeSelection([folder], preventingMaterialization: true)
        #expect(!folder.hasDirectoryPath)
        guard case .folder(let admitted) = try await local.observeGoogleDriveDrop(folder, excluding: [], retaining: nil,
            allowingLargeFile: true, matching: observed) else { Issue.record("Lost a directory without a slash"); return }
        #expect(admitted.fileNames == ["Note.txt"])
        guard case .file(let admittedFile) = try await local.observeGoogleDriveDrop(file, excluding: [], retaining: nil,
            allowingLargeFile: true, matching: nil) else { Issue.record("Lost an ordinary file drop"); return }
        #expect(admittedFile.byteCount == Self.body.count)

        let old = base.appendingPathComponent("Retained First Drop", isDirectory: true)
        try FileManager.default.moveItem(at: folder, to: old)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Self.body.write(to: file)
        await #expect(throws: GoogleDriveFailure.localUploadChanged) {
            _ = try await local.observeGoogleDriveDrop(folder, excluding: [], retaining: nil,
                allowingLargeFile: true, matching: observed)
        }
        await #expect(throws: GoogleDriveFailure.localUploadUnavailable) {
            _ = try await local.observeGoogleDriveDrop(folder, excluding: [base], retaining: nil,
                allowingLargeFile: true, matching: nil)
        }
    }

    @Test(arguments: [true, false])
    func nativeBrowserNewFileBindsTheCurrentWritablePageAndReservedID(emptyFile: Bool) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDriveCopyHistory(stateDirectory: root)
        let bytes = emptyFile ? Data() : Self.body
        let transport = UploadTransport(mode: .loseUploadResponse, expectedBytes: bytes)
        let session = Self.uploadSession(transport)
        let picker = try Self.picker(state: "browser-new-file", selection: .folder)
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state, fileID: "chosen_folder"))
        let chosen = try await session.selectFolder(picker, callback: callback)
        let location = try await session.beginBrowser(from: chosen)
        let old = try await session.browse(location)
        let page = try await session.browse(location)
        #expect(page.canAddChildren)
        await #expect(throws: GoogleDriveFailure.unsupportedItem) { try await session.beginSharedBrowser(from: page) }
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.createTextFile(named: "Stale.txt", in: old, history: history)
        }
        #expect(await transport.uploads == 0)
        let name = emptyFile ? "New Text.txt" : "Draft Copy.txt"
        let saved = if emptyFile {
            try await session.createTextFile(named: name, in: page, history: history)
        } else {
            try await session.publishNewTextCopy(TextDocumentValue.original(bytes), named: name, in: page, history: history)
        }
        guard case .created("reserved_id", let checked, false) = saved, checked == name else {
            Issue.record("The exact new file could not be verified")
            return
        }
        #expect(await transport.uploads == 1)
        #expect(await transport.mediaReads == 1)
        #expect(try await history.pendingCopies().isEmpty)
    }

    @Test(arguments: [false, true])
    func nativeDraftCopyKeepsItsFolderFromAnotherViewAndRechecksPermission(losesPermission: Bool) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDriveCopyHistory(stateDirectory: root)
        let transport = UploadTransport(mode: .verifiedMedia, parentReadOnlyAfterAllocation: losesPermission)
        let session = Self.uploadSession(transport)
        let picker = try Self.picker(state: "native-drive-draft-folder", selection: .folder)
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state, fileID: "chosen_folder"))
        let chosen = try await session.selectFolder(picker, callback: callback)
        let location = try await session.beginBrowser(from: chosen)
        let page = try await session.browse(location)
        let originalFolder = try #require(await session.capturePublicationFolder(in: page))
        let filtered = try await session.navigate(from: page, to: .starredOnly(true))
        #expect(filtered.starredOnly && !filtered.canAddChildren)
        #expect(await session.capturePublicationFolder(in: filtered) == nil)

        let destination = try await session.observePublicationDestination(originalFolder)
        #expect(destination.folderPath == ["Selected Folder"])
        let draft = try TextDocumentValue.original(Self.body)
        if losesPermission {
            await #expect(throws: GoogleDriveFailure.changed) {
                try await session.publishNewTextCopy(draft, named: "Draft Copy.txt", in: destination, history: history)
            }
            #expect(await transport.uploads == 0)
            #expect(await transport.mediaReads == 0)
        } else {
            let result = try await session.publishNewTextCopy(draft, named: "Draft Copy.txt", in: destination, history: history)
            guard case .created("reserved_id", "Draft Copy.txt", false) = result else {
                Issue.record("The copy could not be verified in the original folder")
                return
            }
            #expect(await transport.uploads == 1)
            #expect(await transport.mediaReads == 1)
        }
        #expect(try await history.pendingCopies().isEmpty)
        #expect(try await session.navigate(from: filtered, to: .currentPage).starredOnly)
        await session.closeBrowser(location.browserID)
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.observePublicationDestination(originalFolder)
        }
    }

    @Test func editorDraftReviewsItsOwnDriveFolderAfterNavigationAndWithoutWritePermission() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDriveCopyHistory(stateDirectory: root)
        let transport = UploadTransport(mode: .wrongMedia, exposesOtherCopyFolder: true)
        let session = Self.uploadSession(transport)
        let picker = try Self.picker(state: "native-drive-draft-review", selection: .folder)
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state, fileID: "chosen_folder"))
        let chosen = try await session.selectFolder(picker, callback: callback)
        let location = try await session.beginBrowser(from: chosen)
        let parent = try await session.browse(location)
        let child = try await session.navigate(from: parent, to: .child("copy_target"))
        let folder = try #require(await session.capturePublicationFolder(in: child))
        let destination = try await session.observePublicationDestination(folder)
        let result = try await session.publishNewTextCopy(TextDocumentValue.original(Self.body), named: "Edited draft.txt",
            in: destination, history: history)
        guard case .needsReview(let created) = result else { Issue.record("A mismatching initial body did not retain review"); return }
        let returned = try await session.navigate(from: child, to: .parent)
        #expect(returned.browserPath == [location])
        #expect(try await session.copyReviews(in: returned, history: history).isEmpty)
        try await history.add(.init(version: 1, id: UUID(), accountBinding: Data(repeating: 5, count: 32),
            folderID: "copy_target", fileID: "another_account", name: "Someone else's draft.txt", byteCount: 0,
            digest: Data(SHA256.hash(data: Data()))))
        let scoped = try await session.copyReviews(in: folder, history: history)
        #expect(scoped.map(\.id) == [created.id])

        await transport.makeParentReadOnly()
        await transport.useVerifiedMedia()
        await #expect(throws: GoogleDriveFailure.changed) { try await session.observePublicationDestination(folder) }
        let checked = try await session.verifyCopy(created, in: folder, history: history)
        guard case .created("reserved_id", "Edited draft.txt", false) = checked else {
            Issue.record("Could not verify the original folder's exact file while viewing its parent"); return
        }
        #expect(await transport.uploads == 1)
        #expect(await transport.mediaReads == 2)
        #expect(try await history.pendingCopies().map(\.name) == ["Someone else's draft.txt"])
        await session.closeBrowser(location.browserID)
        await #expect(throws: GoogleDriveFailure.changed) { try await session.copyReviews(in: folder, history: history) }
    }

    @Test(arguments: [false, true])
    func nativeUploadGroupReobservesTheSameFolderVersion(losesPermission: Bool) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDriveCopyHistory(stateDirectory: root)
        let local = LocalFileSystem()
        let transport = UploadTransport(mode: .verifiedMedia, expectedMediaType: "application/octet-stream",
                                        advancesFolderVersion: true)
        let session = Self.uploadSession(transport)
        let picker = try Self.picker(state: "native-drive-upload-group", selection: .folder)
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state, fileID: "chosen_folder"))
        let selectedFolder = try await session.selectFolder(picker, callback: callback)
        let location = try await session.beginBrowser(from: selectedFolder)
        let page = try await session.browse(location)
        let folder = try #require(await session.capturePublicationFolder(in: page))
        var files: [GoogleDriveLocalUpload] = []
        for name in ["First.txt", "Second.txt"] {
            let file = root.appendingPathComponent(name)
            try Self.body.write(to: file, options: .withoutOverwriting)
            let selection = try await local.observeGoogleDriveUpload(file, excluding: [], retaining: nil)
            files.append(selection)
        }
        let firstFile = files[0], secondFile = files[1]
        let firstDestination = try await session.observePublicationDestination(folder)
        let first = try await session.uploadLocalFile(firstFile, named: firstFile.name, in: firstDestination,
            on: page, history: history, using: local, retaining: nil)
        guard case .created("reserved_id", "First.txt", false) = first else {
            Issue.record("The first reviewed upload did not verify")
            return
        }
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.uploadLocalFile(secondFile, named: secondFile.name, in: firstDestination,
                on: page, history: history, using: local, retaining: nil)
        }
        if losesPermission {
            await transport.makeParentReadOnly()
            await #expect(throws: GoogleDriveFailure.changed) { try await session.observePublicationDestination(folder) }
        } else {
            let secondDestination = try await session.observePublicationDestination(folder)
            let second = try await session.uploadLocalFile(secondFile, named: secondFile.name, in: secondDestination,
                on: page, history: history, using: local, retaining: nil)
            guard case .created("reserved_id_2", "Second.txt", false) = second else {
                Issue.record("The second reviewed upload did not verify against the refreshed folder")
                return
            }
        }
        #expect(await transport.uploads == (losesPermission ? 1 : 2))
        #expect(await transport.mediaReads == (losesPermission ? 1 : 2))
        #expect(try await history.pendingCopies().isEmpty)
        for file in files { #expect(try Data(contentsOf: root.appendingPathComponent(file.name)) == Self.body) }
    }

    @Test func nativeBrowserRefusesAWriteWhenTheFolderLosesPermissionAfterReservation() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDriveCopyHistory(stateDirectory: root)
        let transport = UploadTransport(mode: .verifiedMedia, parentReadOnlyAfterAllocation: true)
        let session = Self.uploadSession(transport)
        let picker = try Self.picker(state: "browser-late-permission", selection: .folder)
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state, fileID: "chosen_folder"))
        let chosen = try await session.selectFolder(picker, callback: callback)
        let location = try await session.beginBrowser(from: chosen)
        let page = try await session.browse(location)
        #expect(page.canAddChildren)
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.createFolder(named: "Not added", in: page, history: history)
        }
        #expect(await transport.uploads == 0)
        #expect(await transport.mediaReads == 0)
        #expect(try await history.pendingCopies().isEmpty)
        #expect(try await !session.browse(location).canAddChildren)
    }

    @Test(arguments: [false, true])
    func nativeDriveDuplicateCopiesExactBytesAndRechecksCopyPermission(losesPermission: Bool) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDriveCopyHistory(stateDirectory: root)
        let transport = UploadTransport(mode: .loseUploadResponse, expectedMediaType: "application/octet-stream",
            exposesCopySource: true, sourceReadOnlyAfterAllocation: losesPermission)
        let session = Self.uploadSession(transport)
        let picker = try Self.picker(state: "native-drive-duplicate", selection: .folder)
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state, fileID: "chosen_folder"))
        let chosen = try await session.selectFolder(picker, callback: callback)
        let location = try await session.beginBrowser(from: chosen)
        let page = try await session.browse(location)
        let source = try #require(page.items.first)
        #expect(source.canDuplicateFile && page.canAddChildren)
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.duplicateFile(id: source.id, named: source.name, in: page, history: history)
        }
        #expect(await transport.sourceReads == 0)
        if losesPermission {
            await #expect(throws: GoogleDriveFailure.changed) {
                try await session.duplicateFile(id: source.id, named: "Checked copy.txt", in: page, history: history)
            }
        } else {
            let result = try await session.duplicateFile(id: source.id, named: "Checked copy.txt", in: page, history: history)
            guard case .created("reserved_id", "Checked copy.txt", false) = result else {
                Issue.record("The exact duplicate was not independently verified"); return
            }
        }
        #expect(await transport.sourceReads == 1)
        #expect(await transport.uploads == (losesPermission ? 0 : 1))
        #expect(await transport.mediaReads == (losesPermission ? 0 : 1))
        #expect(try await history.pendingCopies().isEmpty)
    }

    private enum OtherPaneCopyCase: CaseIterable, Sendable { case succeeds, paneChanged, permissionChanged }

    private actor OtherPaneCopyCheck {
        let shouldRetire: Bool
        private(set) var checks = 0
        init(shouldRetire: Bool) { self.shouldRetire = shouldRetire }
        func check() throws {
            checks += 1
            if shouldRetire, checks > 1 { throw GoogleDriveFailure.changed }
        }
    }

    @Test(arguments: OtherPaneCopyCase.allCases)
    private func driveCopyBetweenPanesRechecksBothVisitsAndWritesOnlyInTheChosenFolder(mode: OtherPaneCopyCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDriveCopyHistory(stateDirectory: root)
        let transport = UploadTransport(mode: .loseUploadResponse, expectedMediaType: "application/octet-stream",
            parentReadOnlyAfterAllocation: mode == .permissionChanged, exposesCopySource: true, exposesOtherCopyFolder: true)
        let session = Self.uploadSession(transport)
        let picker = try Self.picker(state: "native-drive-pane-copy", selection: .folder)
        let callback = try picker.parseCallback(Self.returnURL(picker.redirectURL, state: picker.state, fileID: "chosen_folder"))
        let chosen = try await session.selectFolder(picker, callback: callback)
        let left = try await session.beginBrowser(from: chosen)
        let page = try await session.browse(left)
        let source = try #require(page.items.first(where: { $0.id == "copy_source" }))
        let receiving = try await session.openChildInSeparateBrowser(id: "copy_target", from: page)
        #expect(receiving.canAddChildren && receiving.items.isEmpty)
        let check = OtherPaneCopyCheck(shouldRetire: mode == .paneChanged)
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.copyFileToOtherBrowser(id: source.id, named: source.name, from: page, to: page, history: history,
                requireCurrentPanes: { try await check.check() })
        }
        if mode == .succeeds {
            let result = try await session.copyFileToOtherBrowser(id: source.id, named: source.name, from: page, to: receiving,
                history: history, requireCurrentPanes: { try await check.check() })
            guard case .created("reserved_id", "Original.txt", false) = result else {
                Issue.record("The other pane’s reserved output was not verified"); return
            }
        } else {
            await #expect(throws: GoogleDriveFailure.changed) {
                try await session.copyFileToOtherBrowser(id: source.id, named: source.name, from: page, to: receiving,
                    history: history, requireCurrentPanes: { try await check.check() })
            }
        }
        #expect(await check.checks >= 1)
        #expect(await transport.sourceReads == 1)
        #expect(await transport.uploads == (mode == .succeeds ? 1 : 0))
        #expect(await transport.mediaReads == (mode == .succeeds ? 1 : 0))
        #expect(try await history.pendingCopies().isEmpty)
    }

    @Test(arguments: OneDriveTests.DropboxTargetFixture.Reply.allCases)
    func copiesCheckedDriveFileToTheSelectedDropboxFolder(_ reply: OneDriveTests.DropboxTargetFixture.Reply) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let history = DropboxPublicationHistory(stateDirectory: state)
        let name = "Drive Copy.txt"
        let destinationWire = try OneDriveTests.DropboxTargetFixture(reply, name: name, bytes: Self.body, checksPublishedName: true)
        let destination = DropboxSession(generatedRequest: { request, limit in
            try await destinationWire.send(request, limit: limit)
        })
        let dropbox = try DropboxConsent.generated(allowingNewItems: true)
        let receiving = try await destination.connect(dropbox.consent, callback: dropbox.callback)
        let wire = AccountTransport()
        await wire.allowAccountScope()
        await wire.exposePrivateCopyFile(changingBeforeCommit: reply == .changedSource)
        let drive = GoogleDriveSession(transport: .init { request, limit in try await wire.send(request, limit: limit) })
        let attempt = try GoogleDriveOAuthAttempt(clientID: Self.client, port: 21283,
            state: "google-drive-to-dropbox", verifier: String(repeating: "v", count: 43))
        let auth = GoogleDriveAccountConsent(attempt: attempt)
        let callback = try auth.parseCallback(Self.returnURL(auth.redirectURL, state: attempt.state, fileID: nil,
            scope: GoogleDriveAccountConsent.scope))
        let connected = try await drive.connectAccount(auth, callback: callback, clientSecret: nil)
        let root = try await drive.beginBrowser(from: connected)
        let page = try await drive.browse(root)
        let file = try #require(page.items.first)
        #expect(page.allowsCopyToDropbox(file))
        let source = try await drive.dropboxFileCopySource(id: file.id, in: page, to: receiving, confirming: { true })
        #expect(await wire.bodyReads == 0)
        switch reply {
        case .occupied, .lateOccupied:
            await #expect(throws: DropboxFailure.nameInUse) {
                try await destination.copyFromGoogleDrive(source, named: name, in: receiving, history: history) { true }
            }
        case .changedSource:
            await #expect(throws: GoogleDriveFailure.changed) {
                try await destination.copyFromGoogleDrive(source, named: name, in: receiving, history: history) { true }
            }
        case .confirmed, .lostResponse:
            let expected: DropboxPublicationOutcome = reply == .confirmed ? .created : .needsReview
            #expect(try await destination.copyFromGoogleDrive(source, named: name, in: receiving, history: history) { true } == expected)
        }
        #expect(await wire.bodyReads == (reply == .occupied ? 0 : 1))
        #expect(await destinationWire.writes == (reply == .confirmed || reply == .lostResponse ? 1 : 0))
        #expect(try await destination.pendingPublications(in: receiving, history: history).count == (reply == .lostResponse ? 1 : 0))
        let reopened = try await destination.list(receiving.folder)
        await #expect(throws: DropboxFailure.changed) {
            try await destination.copyFromGoogleDrive(source, named: name, in: reopened, history: history) { true }
        }
    }

    enum OfficePaneCase: Sendable {
        case word, excel, slides, changed, corrupt, unowned, occupied
        var format: GoogleDriveWorkspaceExport {
            switch self {
            case .excel: .excel
            case .slides: .powerPoint
            default: .word
            }
        }
    }

    @Test(arguments: [OfficePaneCase.word, .excel, .slides, .changed, .corrupt, .unowned, .occupied])
    func exportsCheckedOfficeCopyToDropbox(_ sample: OfficePaneCase) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let name = "Workspace Draft." + sample.format.filenameExtension
        let history = DropboxPublicationHistory(stateDirectory: state)
        let receivingWire = try OneDriveTests.DropboxTargetFixture(sample == .occupied ? .occupied : .confirmed,
            name: name, bytes: Self.generatedOfficePackage(sample.format), checksPublishedName: true)
        let receiver = DropboxSession(generatedRequest: { request, limit in
            try await receivingWire.send(request, limit: limit)
        })
        let dropbox = try DropboxConsent.generated(allowingNewItems: true)
        let destination = try await receiver.connect(dropbox.consent, callback: dropbox.callback)

        let wire = AccountTransport()
        await wire.allowAccountScope()
        await wire.exposeWorkspaceOffice(sample)
        let session = GoogleDriveSession(transport: .init { request, limit in try await wire.send(request, limit: limit) })
        let attempt = try GoogleDriveOAuthAttempt(clientID: Self.client, port: 21283,
            state: "google-office-to-dropbox", verifier: String(repeating: "v", count: 43))
        let auth = GoogleDriveAccountConsent(attempt: attempt)
        let callback = try auth.parseCallback(Self.returnURL(auth.redirectURL, state: attempt.state, fileID: nil,
            scope: GoogleDriveAccountConsent.scope))
        let connected = try await session.connectAccount(auth, callback: callback, clientSecret: nil)
        let root = try await session.beginBrowser(from: connected)
        let page = try await session.browse(root)
        let item = try #require(page.items.first)
        #expect(item.officeExport == sample.format && !page.allowsCopyToDropbox(item))
        if sample == .unowned {
            #expect(!page.allowsWorkspaceOfficePaneCopy(item))
            await #expect(throws: GoogleDriveFailure.unsupportedItem) {
                try await session.dropboxWorkspaceOfficeCopySource(id: item.id, in: page, to: destination) { true }
            }
            #expect(await wire.exportReads == 0)
            #expect(await receivingWire.writes == 0)
            return
        }
        #expect(page.allowsWorkspaceOfficePaneCopy(item))
        let source = try await session.dropboxWorkspaceOfficeCopySource(id: item.id, in: page, to: destination) { true }
        #expect(source.name == name)
        #expect(await wire.exportReads == 0)
        await #expect(throws: DropboxFailure.changed) {
            try await receiver.copyFromGoogleDrive(source, named: "Incorrect.txt", in: destination, history: history) { true }
        }
        #expect(await wire.exportReads == 0)
        switch sample {
        case .word, .excel, .slides:
            #expect(try await receiver.copyFromGoogleDrive(source, named: name, in: destination, history: history) { true } == .created)
            #expect(await receivingWire.writes == 1)
        case .changed:
            await #expect(throws: GoogleDriveFailure.changed) {
                try await receiver.copyFromGoogleDrive(source, named: name, in: destination, history: history) { true }
            }
        case .corrupt:
            await #expect(throws: GoogleDriveFailure.workspaceExportUnavailable) {
                try await receiver.copyFromGoogleDrive(source, named: name, in: destination, history: history) { true }
            }
        case .occupied:
            await #expect(throws: DropboxFailure.nameInUse) {
                try await receiver.copyFromGoogleDrive(source, named: name, in: destination, history: history) { true }
            }
        case .unowned:
            Issue.record("The unowned Office source must be refused before choosing a destination name.")
        }
        #expect(await wire.exportReads == (sample == .occupied ? 0 : 1))
        #expect(await receivingWire.writes == ([.word, .excel, .slides].contains(sample) ? 1 : 0))
        #expect(try await receiver.pendingPublications(in: destination, history: history).isEmpty)
    }

    @MainActor @Test func driveCopyBetweenAccountsUsesOnlyTheDestinationGrantForPublication() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDriveCopyHistory(stateDirectory: root)
        let sourceWire = UploadTransport(mode: .verifiedMedia, exposesCopySource: true, account: "generated-work")
        let targetWire = UploadTransport(mode: .verifiedMedia, expectedMediaType: "application/octet-stream", account: "generated-personal")
        let duplicateAccountWire = UploadTransport(mode: .verifiedMedia, account: "generated-work")
        func open(_ wire: UploadTransport) async throws -> (GoogleDriveSession, GoogleDriveFolderPage) {
            let session = Self.uploadSession(wire)
            let attempt = try GoogleDriveOAuthAttempt(clientID: Self.client, port: 49321, state: "generated-drive-cross-account",
                verifier: String(repeating: "w", count: 43))
            let consent = GoogleDriveAccountConsent(attempt: attempt)
            let reply = try consent.parseCallback(Self.returnURL(consent.redirectURL, state: attempt.state, fileID: nil, scope: nil))
            let home = try await session.connectAccount(consent, callback: reply, clientSecret: nil)
            let browser = try await session.beginBrowser(from: home)
            return (session, try await session.browse(browser))
        }
        let (origin, from) = try await open(sourceWire)
        let (receiving, to) = try await open(targetWire)
        let (sameAccount, samePage) = try await open(duplicateAccountWire)
        let file = try #require(from.items.first)
        #expect(file.canDuplicateFile && to.canReceiveConnectedCopy)
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await origin.copyFileToOtherAccount(id: file.id, named: "Script.py", from: from,
                to: samePage, using: sameAccount, history: history) { true }
        }
        await #expect(throws: GoogleDriveFailure.accountChanged) {
            try await origin.copyFileToOtherAccount(id: file.id, named: "Script.py", from: from,
                to: to, using: sameAccount, history: history) { true }
        }
        await #expect(throws: GoogleDriveFailure.changed) {
            try await origin.copyFileToOtherAccount(id: file.id, named: "Script.py", from: from,
                to: to, using: receiving, history: history) { false }
        }
        #expect(await (sourceWire.sourceReads, sourceWire.uploads, targetWire.uploads, duplicateAccountWire.uploads) == (0, 0, 0, 0))
        guard case .created("reserved_id", "Script.py", false) =
            try await origin.copyFileToOtherAccount(id: file.id, named: "Script.py", from: from,
                to: to, using: receiving, history: history, confirming: { true })
        else { Issue.record("The checked copy did not settle in the selected account"); return }
        #expect(await (sourceWire.sourceReads, sourceWire.uploads, targetWire.uploads, targetWire.mediaReads) == (1, 0, 1, 1))
        #expect(try await history.pendingCopies().isEmpty)
    }

    private enum PaneMoveChange: CaseIterable, Sendable {
        case sourcePermission, destinationACL, paginatedACL, ancestor, fileVersion, occupied, retiredPane

        var failure: GoogleDriveFailure {
            switch self {
            case .sourcePermission: .authorizationRefused
            case .destinationACL, .paginatedACL: .moveSharingUnconfirmed
            case .occupied: .moveNameTaken
            default: .changed
            }
        }
    }

    @Test(arguments: PaneMoveChange.allCases)
    private func driveMoveRefusesLatePermissionRevisionNameAndPaneChanges(change: PaneMoveChange) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: state) }
        let history = GoogleDriveMoveHistory(stateDirectory: state), fixture = PaneMoveTransport()
        let (session, source, target) = try await Self.openPaneMoveBrowsers(fixture)
        #expect(source.items.first?.canMoveInMyDrive == true)
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.observeMove(id: "move_file", from: source, to: source)
        }
        let offer = try await session.observeMove(id: "move_file", from: source, to: target)
        await fixture.changed(change)
        let panes = OtherPaneCopyCheck(shouldRetire: change == .retiredPane)
        await #expect(throws: change.failure) {
            try await session.moveItemToOtherBrowser(offer, from: source, to: target, history: history,
                requireCurrentPanes: { try await panes.check() })
        }
        #expect(await fixture.submissions == 0)
        #expect(try await session.accountMoveActivity(in: source, history: history).isEmpty)
    }

    @Test(arguments: [false, true]) func driveMoveUsesOneParentUpdateAndCanVerifyAfterReconnect(loseReadback: Bool) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: state) }
        let history = GoogleDriveMoveHistory(stateDirectory: state), fixture = PaneMoveTransport(loseReadback: loseReadback)
        let (session, origin, target) = try await Self.openPaneMoveBrowsers(fixture)
        let offer = try await session.observeMove(id: "move_file", from: origin, to: target)
        let copyHistory = GoogleDriveCopyHistory(stateDirectory: state), retained = UUID()
        _ = try await copyHistory.add(.init(version: 1, id: retained, accountBinding: offer.intent.accountBinding,
            folderID: "move_source", fileID: "unrelated_file", name: "Unrelated.txt", byteCount: 0,
            digest: Data(SHA256.hash(data: Data()))))
        let outcome = try await session.moveItemToOtherBrowser(offer, from: origin, to: target, history: history, requireCurrentPanes: {})
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.moveItemToOtherBrowser(offer, from: origin, to: target, history: history, requireCurrentPanes: {})
        }
        if loseReadback {
            guard case .needsReview = outcome else { Issue.record("A lost result must retain its exact move intent"); return }
            await session.disconnect()
            let (cold, empty, receiving) = try await Self.openPaneMoveBrowsers(fixture)
            #expect(empty.items.isEmpty && receiving.items.map(\.id) == ["move_file"])
            let available = try #require(try await cold.accountMoveActivity(in: receiving, history: history).first)
            #expect(available.canVerify && available.review.id == offer.intent.id)
            await fixture.changed(.destinationACL)
            await #expect(throws: GoogleDriveFailure.moveSharingUnconfirmed) {
                try await cold.verifyMove(available.review, in: receiving, history: history)
            }
            await fixture.changed(nil)
            guard case .destinationVisible(false) = try await cold.verifyMove(available.review, in: receiving, history: history) else {
                Issue.record("Cold review must observe the existing ID in the recorded folder"); return
            }
            #expect(try await cold.accountMoveActivity(in: empty, history: history).isEmpty)
        } else {
            guard case .destinationVisible(false) = outcome else { Issue.record("A checked move must confirm its new parent"); return }
            #expect(try await session.accountMoveActivity(in: origin, history: history).isEmpty)
        }
        #expect(await fixture.submissions == 1)
        #expect(try await copyHistory.pendingCopies().map(\.id) == [retained])
    }

    private static func openPaneMoveBrowsers(_ fixture: PaneMoveTransport) async throws
        -> (GoogleDriveSession, GoogleDriveFolderPage, GoogleDriveFolderPage) {
        let attempt = try GoogleDriveOAuthAttempt(clientID: client, port: 49321, state: UUID().uuidString,
            verifier: String(repeating: "c", count: 43))
        let consent = GoogleDriveAccountConsent(attempt: attempt)
        let callback = try consent.parseCallback(returnURL(consent.redirectURL, state: attempt.state, fileID: nil,
            scope: GoogleDriveAccountConsent.scope))
        await fixture.enableAccount()
        let session = GoogleDriveSession(transport: .init { request, limit in try await fixture.send(request, limit: limit) })
        let connected = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let home = try await session.browse(session.beginBrowser(from: connected))
        let source = try await session.openChildInSeparateBrowser(id: "move_source", from: home)
        let target = try await session.openChildInSeparateBrowser(id: "move_target", from: home)
        return (session, source, target)
    }

    private enum EmptyDriveFolderMove: CaseIterable, Sendable {
        case empty, occupiedAtReview, incomplete, occupiedBeforeSubmit, occupiedAfterSubmit
    }

    @Test(arguments: EmptyDriveFolderMove.allCases)
    private func drivePaneMoveBoundsEmptyFolderChecksAndColdReview(_ sample: EmptyDriveFolderMove) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: state) }
        let fixture = PaneMoveTransport(movesFolder: true, addsChildAfterMove: sample == .occupiedAfterSubmit)
        let history = GoogleDriveMoveHistory(stateDirectory: state)
        let (session, source, target) = try await Self.openPaneMoveBrowsers(fixture)
        #expect(source.items.first?.canMoveInMyDrive == true && source.items.first?.isFolder == true)
        if sample == .occupiedAtReview || sample == .incomplete {
            await fixture.setChildren(present: sample == .occupiedAtReview, incomplete: sample == .incomplete)
            await #expect(throws: GoogleDriveFailure.moveFolderNotEmpty) {
                try await session.observeMove(id: "move_file", from: source, to: target)
            }
            #expect(await fixture.submissions == 0)
            return
        }
        let review = try await session.observeMove(id: "move_file", from: source, to: target)
        #expect(review.isFolder && review.intent.version == 2)
        if sample == .occupiedBeforeSubmit {
            await fixture.setChildren(present: true)
            await #expect(throws: GoogleDriveFailure.moveFolderNotEmpty) {
                try await session.moveItemToOtherBrowser(review, from: source, to: target, history: history, requireCurrentPanes: {})
            }
            #expect(await fixture.submissions == 0)
            #expect(try await session.accountMoveActivity(in: source, history: history).isEmpty)
            return
        }
        let outcome = try await session.moveItemToOtherBrowser(review, from: source, to: target, history: history, requireCurrentPanes: {})
        #expect(await fixture.submissions == 1)
        #expect(await fixture.inventories == 3)
        if sample == .empty {
            guard case .destinationVisible(false) = outcome else { Issue.record("A verified empty folder move stays pending"); return }
            #expect(try await session.accountMoveActivity(in: source, history: history).isEmpty)
            return
        }
        guard case .needsReview = outcome else { Issue.record("A post-submit folder change needs review"); return }
        await session.disconnect()
        let (cold, old, current) = try await Self.openPaneMoveBrowsers(fixture)
        #expect(old.items.isEmpty && current.items.map(\.id) == ["move_file"])
        let pending = try #require(try await cold.accountMoveActivity(in: current, history: history).first)
        #expect(pending.review.isFolder && pending.review.id == review.intent.id)
        guard case .destinationVisible(false) = try await cold.verifyMove(pending.review, in: current, history: history) else {
            Issue.record("Read-only review did not verify the existing folder ID")
            return
        }
        #expect(await fixture.inventories == 3)
        #expect(await fixture.submissions == 1)
    }

    private enum FlatDriveFolderMove: CaseIterable, Sendable {
        case checked, shared, subfolder, paged, changedBeforeSubmit, metadataAfterSubmit, changedAfterSubmit, lostResponse
    }

    @Test(arguments: FlatDriveFolderMove.allCases)
    private func drivePaneMoveChecksFlatFolderBeforeSubmissionAndDuringColdReview(_ sample: FlatDriveFolderMove) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: state) }
        let fixture = PaneMoveTransport(loseReadback: sample == .lostResponse, movesFolder: true, containsFiles: true,
            memberChangeAfterMove: [.metadataAfterSubmit, .changedAfterSubmit].contains(sample) ? sample : nil)
        let history = GoogleDriveMoveHistory(stateDirectory: state)
        let (session, source, target) = try await Self.openPaneMoveBrowsers(fixture)
        if [.shared, .subfolder, .paged].contains(sample) {
            await fixture.changeMembers(sample)
            let expected: GoogleDriveFailure = sample == .shared ? .moveSharingUnconfirmed : .moveFolderNotEmpty
            await #expect(throws: expected) {
                try await session.observeMove(id: "move_file", from: source, to: target)
            }
            #expect(await fixture.submissions == 0)
            return
        }
        let offer = try await session.observeMove(id: "move_file", from: source, to: target)
        #expect(offer.isFolder && offer.filesInFolder == 2 && offer.intent.version == 3)
        if sample == .changedBeforeSubmit {
            await fixture.changeMembers(sample)
            await #expect(throws: GoogleDriveFailure.changed) {
                try await session.moveItemToOtherBrowser(offer, from: source, to: target, history: history, requireCurrentPanes: {})
            }
            #expect(await fixture.submissions == 0)
            #expect(try await session.accountMoveActivity(in: source, history: history).isEmpty)
            return
        }
        let result = try await session.moveItemToOtherBrowser(offer, from: source, to: target, history: history, requireCurrentPanes: {})
        if sample == .checked || sample == .metadataAfterSubmit {
            guard case .destinationVisible(false) = result else { Issue.record("The moved folder and both files must verify"); return }
            #expect(try await session.accountMoveActivity(in: target, history: history).isEmpty)
        } else {
            guard case .needsReview = result else { Issue.record("A changed or unobserved member must leave a record"); return }
            await session.disconnect()
            let (cold, previous, receiving) = try await Self.openPaneMoveBrowsers(fixture)
            let pending = try #require(try await cold.accountMoveActivity(in: receiving, history: history).first)
            #expect(previous.items.isEmpty && pending.canVerify && pending.review.id == offer.intent.id)
            if sample == .changedAfterSubmit {
                guard case .needsReview = try await cold.verifyMove(pending.review, in: receiving, history: history) else {
                    Issue.record("Cold review must not retire a mismatched member observation"); return
                }
                await fixture.changeMembers(nil)
            }
            guard case .destinationVisible(false) = try await cold.verifyMove(pending.review, in: receiving, history: history) else {
                Issue.record("Cold review must bind the original folder and membership"); return
            }
            #expect(try await cold.accountMoveActivity(in: receiving, history: history).isEmpty)
        }
        #expect(await fixture.submissions == 1)
    }

    private actor PaneMoveTransport {
        private let account = AccountTransport()
        private let loseReadback: Bool
        private let movesFolder: Bool
        private let addsChildAfterMove: Bool
        private let containsFiles: Bool
        private let memberChangeAfterMove: FlatDriveFolderMove?
        private var change: PaneMoveChange?, fileParent = "move_source", failRead = false
        private var memberChange: FlatDriveFolderMove?
        private var hasChild = false, incompleteInventory = false
        private(set) var submissions = 0
        private(set) var inventories = 0

        init(loseReadback: Bool = false, movesFolder: Bool = false, addsChildAfterMove: Bool = false,
             containsFiles: Bool = false, memberChangeAfterMove: FlatDriveFolderMove? = nil) {
            self.loseReadback = loseReadback
            self.movesFolder = movesFolder
            self.addsChildAfterMove = addsChildAfterMove
            self.containsFiles = containsFiles
            self.memberChangeAfterMove = memberChangeAfterMove
        }
        func enableAccount() async { await account.allowAccountScope() }
        func changed(_ change: PaneMoveChange?) { self.change = change }
        func changeMembers(_ change: FlatDriveFolderMove?) { memberChange = change }
        func setChildren(present: Bool, incomplete: Bool = false) {
            hasChild = present
            incompleteInventory = incomplete
        }

        func send(_ request: URLRequest, limit: Int) async throws -> Data {
            let url = try #require(request.url)
            guard url.host == "www.googleapis.com", url.path.hasPrefix("/drive/v3/files") else {
                return try await account.send(request, limit: limit)
            }
            try #require(request.value(forHTTPHeaderField: "Authorization") == "Bearer generated-account-token")
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if request.httpMethod == "PATCH" {
                try #require(url.path == "/drive/v3/files/move_file" && request.httpBody == nil && fileParent == "move_source")
                try #require(Set(query) == Set([.init(name: "addParents", value: "move_target"),
                    .init(name: "removeParents", value: "move_source"), .init(name: "fields", value: "id,parents,version")]))
                submissions += 1
                fileParent = "move_target"
                if addsChildAfterMove { hasChild = true }
                if let memberChangeAfterMove { memberChange = memberChangeAfterMove }
                if loseReadback { failRead = true; throw GoogleDriveFailure.serviceUnavailable }
                return Data(#"{"id":"move_file","parents":["move_target"],"version":"8"}"#.utf8)
            }
            try #require(request.httpMethod == "GET" && !query.contains { $0.name == "alt" })
            if url.lastPathComponent == "permissions" {
                try #require(query.contains(.init(name: "pageSize", value: "2"))
                    && query.contains(.init(name: "includePermissionsForView", value: "published")))
                let id = url.deletingLastPathComponent().lastPathComponent
                try #require(["account_root", "move_source", "move_target", "move_file", "child_one", "child_two"].contains(id))
                let owner = ["id": "generated-account", "type": "user", "role": "owner"]
                var result: [String: Any] = ["permissions": [owner]]
                if id == "move_target", change == .paginatedACL { result["nextPageToken"] = "later" }
                if id == "move_target", change == .destinationACL {
                    result["permissions"] = [owner, ["id": "second-user", "type": "user", "role": "reader"]]
                }
                return try JSONSerialization.data(withJSONObject: result)
            }
            switch url.lastPathComponent {
            case "root", "account_root": return try JSONSerialization.data(withJSONObject: folder("account_root"))
            case "move_source", "move_target": return try JSONSerialization.data(withJSONObject: folder(url.lastPathComponent))
            case "move_file":
                if failRead { failRead = false; throw GoogleDriveFailure.serviceUnavailable }
                return try JSONSerialization.data(withJSONObject: file)
            case "retained_trashed_child":
                return Data(#"{"id":"retained_trashed_child","name":"Trashed.txt","mimeType":"text/plain","trashed":true}"#.utf8)
            case "child_one", "child_two":
                let isFirst = url.lastPathComponent == "child_one"
                let mime = isFirst && memberChange == .subfolder ? "application/vnd.google-apps.folder" : "text/plain"
                let changed = isFirst && [.changedBeforeSubmit, .metadataAfterSubmit, .changedAfterSubmit].contains(memberChange)
                let head = isFirst && memberChange == .changedAfterSubmit ? "changed_member_head" : "member_head"
                return try JSONSerialization.data(withJSONObject: ["id": url.lastPathComponent, "name": isFirst ? "One.txt" : "Two.txt",
                    "mimeType": mime, "parents": ["move_file"], "trashed": false, "ownedByMe": true,
                    "shared": isFirst && memberChange == .shared, "headRevisionId": head, "version": changed ? "9" : "3"])
            case "files":
                let predicate = query.first { $0.name == "q" }?.value
                if movesFolder, predicate == "'move_file' in parents" {
                    try #require(Set(query) == Set([.init(name: "q", value: "'move_file' in parents"),
                        .init(name: "spaces", value: "drive"), .init(name: "pageSize", value: "9"),
                        .init(name: "fields", value: "nextPageToken,incompleteSearch,files(id)")]))
                    inventories += 1
                    let ids = containsFiles ? ["child_two", "child_one"] : hasChild ? ["retained_trashed_child"] : []
                    var response: [String: Any] = ["files": ids.map { ["id": $0] }, "incompleteSearch": incompleteInventory]
                    if memberChange == .paged { response["nextPageToken"] = "another-page" }
                    return try JSONSerialization.data(withJSONObject: response)
                }
                let rows: [[String: Any]] = switch predicate {
                case "'account_root' in parents and trashed = false": [folder("move_source"), folder("move_target")]
                case "'move_source' in parents and trashed = false": fileParent == "move_source" ? [file] : []
                case "'move_target' in parents and trashed = false": fileParent == "move_target" ? [file] : []
                case "'move_target' in parents and trashed = false and name = 'Move Me.txt'": change == .occupied
                    ? [["id": "occupied_file", "name": "Move Me.txt", "mimeType": "text/plain", "parents": ["move_target"], "trashed": false]] : []
                case "'move_target' in parents and trashed = false and name = 'Empty Folder'": []
                default: throw GoogleDriveFailure.changed
                }
                return try JSONSerialization.data(withJSONObject: ["files": rows])
            default: throw GoogleDriveFailure.changed
            }
        }

        private func folder(_ id: String) -> [String: Any] {
            var row: [String: Any] = ["id": id, "name": id == "account_root" ? "My Drive" : id,
                "mimeType": "application/vnd.google-apps.folder", "version": "3", "ownedByMe": true, "shared": false,
                "inheritedPermissionsDisabled": false, "trashed": false,
                "capabilities": ["canAddChildren": true, "canRemoveChildren": id != "move_source" || change != .sourcePermission]]
            if id != "account_root" { row["parents"] = [id == "move_target" && change == .ancestor ? "elsewhere" : "account_root"] }
            return row
        }

        private var file: [String: Any] {
            if movesFolder {
                return ["id": "move_file", "name": "Empty Folder", "mimeType": "application/vnd.google-apps.folder",
                    "parents": [fileParent], "version": String(7 + submissions), "ownedByMe": true, "shared": false,
                    "inheritedPermissionsDisabled": false, "trashed": false,
                    "capabilities": ["canMoveItemWithinDrive": true, "canListChildren": true]]
            }
            return ["id": "move_file", "name": "Move Me.txt", "mimeType": "text/plain", "parents": [fileParent],
             "version": String(change == .fileVersion ? 99 : 7 + submissions), "headRevisionId": "stable_head",
             "ownedByMe": true, "shared": false, "trashed": false, "capabilities": ["canMoveItemWithinDrive": true]]
        }
    }

    @Test func forgetRemovesOnlyTheSelectedPrivateReview() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDriveCopyHistory(stateDirectory: root)
        let otherHistory = GoogleDriveCopyHistory(stateDirectory: root)
        var ids: [UUID] = []
        for index in 1...2 {
            let id = UUID()
            try await history.add(.init(version: 1, id: id, accountBinding: Data(repeating: 1, count: 32),
                folderID: "generated_folder", fileID: "generated_\(index)", name: "Generated \(index).txt",
                byteCount: 0, digest: Data(SHA256.hash(data: Data()))))
            ids.append(id)
        }
        let review = try #require(try await history.pendingCopies().first(where: { $0.id == ids[0] }))
        do {
            let active = try await history.reserveReview(review)
            #expect(try await otherHistory.pendingCopies().map(\.id) == [ids[1]])
            await #expect(throws: GoogleDriveFailure.receiptUnavailable) { try await otherHistory.reserveReview(review) }
            withExtendedLifetime(active) {}
        }
        try await history.retire(history.reserveReview(review))
        let remaining = [ids[1]]
        try await withThrowingTaskGroup(of: [UUID].self) { readers in
            for _ in 0..<8 { readers.addTask { try await history.pendingCopies().map(\.id) } }
            for try await observed in readers { #expect(observed == remaining) }
        }
        await #expect(throws: GoogleDriveFailure.receiptUnavailable) { try await history.reserveReview(review) }
    }

    private static func connectFolder(_ session: GoogleDriveSession, verificationOnly: Bool = false) async throws -> GoogleDriveCopyDestination {
        let picker = try GoogleDriveDesktopPicker(clientID: client, port: 49321, selection: .folder,
            state: "generated-folder", verifier: String(repeating: "v", count: 43))
        let callback = try picker.parseCallback(returnURL(picker.redirectURL, state: picker.state, fileID: "chosen_folder"))
        return try await session.selectCopyDestination(picker, callback: callback, verificationOnly: verificationOnly)
    }

    private static func picker(state: String, selection: GoogleDriveDesktopPicker.Selection = .file) throws -> GoogleDriveDesktopPicker {
        try .init(clientID: client, port: 49321, selection: selection, state: state, verifier: String(repeating: "v", count: 43))
    }

    private static func returnURL(_ redirect: URL, state: String, fileID: String? = "selected_1",
                                  scope: String? = GoogleDriveDesktopPicker.scope, extra: [URLQueryItem] = []) -> URL {
        var parts = URLComponents(url: redirect, resolvingAgainstBaseURL: false)!
        var items: [URLQueryItem] = [.init(name: "state", value: state), .init(name: "code", value: "generated-code+1")]
        if let scope { items.append(.init(name: "scope", value: scope)) }
        if let fileID { items.append(.init(name: "picked_file_ids", value: fileID)) }
        parts.queryItems = items + extra
        return parts.url!
    }

    @Test func sharedDriveFolderCreationUsesReservedIDsAndColdScopedReadback() async throws {
        let local = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: local) }
        let history = GoogleDriveCopyHistory(stateDirectory: local)
        let transport = AccountTransport()
        await transport.allowAccountScope()
        await transport.allowSharedFolderCreation()
        func open() async throws -> (GoogleDriveSession, GoogleDriveFolderPage, GoogleDriveFolderPage, GoogleDriveFolderPage) {
            let attempt = try GoogleDriveOAuthAttempt(clientID: Self.client, port: 49321, state: "shared-folder-creation",
                verifier: String(repeating: "c", count: 43))
            let consent = GoogleDriveAccountConsent(attempt: attempt)
            let callback = try consent.parseCallback(Self.returnURL(consent.redirectURL, state: attempt.state, fileID: nil,
                scope: GoogleDriveAccountConsent.scope))
            let service = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
            let account = try await service.connectAccount(consent, callback: callback, clientSecret: nil)
            let myDrive = try await service.browse(service.beginBrowser(from: account))
            let catalog = try await service.browse(service.beginSharedDrivesBrowser(from: myDrive))
            let team = try await service.navigate(from: catalog, to: .child("team_drive"))
            let child = try await service.navigate(from: team, to: .child("team_folder"))
            return (service, myDrive, team, child)
        }
        let (session, _, root, project) = try await open()
        #expect(project.canCreateFolder && !project.canAddChildren)
        #expect(!root.canCreateFolder)
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.createTextFile(named: "No.txt", in: project, history: history)
        }
        await #expect(throws: GoogleDriveFailure.copyNameTaken) {
            try await session.createFolder(named: "Occupied", in: project, history: history)
        }
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.createFolder(named: "Unreported Vacancy", in: project, history: history)
        }
        #expect(await transport.sharedFolderCreates == 0)
        #expect(await transport.sharedFolderReservedIDs == 0)
        await transport.withdrawSharedFolderPermissionAfterReservation()
        await #expect(throws: GoogleDriveFailure.authorizationRefused) {
            try await session.createFolder(named: "Held", in: project, history: history)
        }
        #expect(await transport.sharedFolderCreates == 0)
        #expect(try await history.pendingCopies().isEmpty)

        await transport.allowSharedFolderCreation()
        let verified = try await session.createFolder(named: "Team's New Folder", in: project, history: history)
        guard case .created(let id, let name, false) = verified else { Issue.record("Expected checked shared folder"); return }
        #expect(id == "team_created_2" && name == "Team's New Folder")
        #expect(try await history.pendingCopies().isEmpty)

        await transport.loseSharedFolderAcknowledgementAndMisreportDrive()
        let uncertain = try await session.createFolder(named: "Recover", in: project, history: history)
        guard case .needsReview(let pending) = uncertain else { Issue.record("Expected a held shared folder review"); return }
        #expect(pending.intent.sharedDriveID == "team_drive" && pending.intent.folderID == "team_folder")
        #expect(await transport.sharedFolderCreates == 2)
        let (cold, myDrive, team, current) = try await open()
        let receipt = try #require(try await cold.copyReviews(in: current, history: history).first)
        #expect(receipt.id == pending.id && receipt.intent.version == 2)
        let beforeLocalReview = await transport.requests.count
        let currentActivity = try #require(try await cold.accountCopyActivity(in: current, history: history).first)
        let elsewhere = try #require(try await cold.accountCopyActivity(in: myDrive, history: history).first)
        #expect(currentActivity.review.id == receipt.id && currentActivity.isInCurrentFolder)
        #expect(elsewhere.review.id == receipt.id && !elsewhere.isInCurrentFolder)
        #expect(await transport.requests.count == beforeLocalReview)
        await #expect(throws: GoogleDriveFailure.copyNeedsReview) {
            try await cold.verifyCopy(receipt, in: current, history: history)
        }
        let parent = try await cold.navigate(from: current, to: .parent)
        #expect(parent.path == team.path)
        #expect(try await cold.copyReviews(in: parent, history: history).isEmpty)
        #expect(try await cold.verifyCopy(receipt, in: parent, history: history) == nil)
        await transport.restoreSharedFolderReadback()
        let selected = try await cold.navigate(from: parent, to: .child("team_folder"))
        let settled = try await cold.verifyCopy(receipt, in: selected, history: history)
        guard case .created(let finalID, _, false)? = settled else { Issue.record("Cold readback was not confirmed"); return }
        #expect(finalID == pending.intent.fileID && finalID == "team_created_3")
        #expect(await transport.sharedFolderCreates == 2)
        #expect(await transport.bodyReads == 0)
        #expect(try await history.pendingCopies().isEmpty)

        await transport.loseSharedFolderAcknowledgementAndMisreportDrive()
        let unresolved = try await cold.createFolder(named: "For Local Review", in: selected, history: history)
        guard case .needsReview(let outside) = unresolved else { Issue.record("Expected a local activity record"); return }
        let rootPage = try await cold.navigate(from: selected, to: .parent)
        let catalogPage = try await cold.navigate(from: rootPage, to: .parent)
        await transport.changeReturnedAccount()
        let (another, anotherRoot, _, _) = try await open()
        let beforeForget = await transport.requests.count
        let collection = try #require(try await cold.accountCopyActivity(in: catalogPage, history: history).first)
        #expect(collection.review.id == outside.id && !collection.isInCurrentFolder)
        #expect(try await another.accountCopyActivity(in: anotherRoot, history: history).isEmpty)
        await #expect(throws: GoogleDriveFailure.accountChanged) {
            try await another.forgetAccountCopyReview(outside, in: anotherRoot, history: history)
        }
        await #expect(throws: GoogleDriveFailure.changed) {
            try await cold.forgetAccountCopyReview(outside, in: rootPage, history: history)
        }
        try await cold.forgetAccountCopyReview(outside, in: catalogPage, history: history)
        #expect(try await history.pendingCopies().isEmpty)
        #expect(await transport.requests.count == beforeForget)
    }

    @Test func sharedDriveRootUploadVerifiesExactDataAndKeepsUncertainReservedID() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDriveCopyHistory(stateDirectory: root)
        let local = LocalFileSystem()
        let file = root.appendingPathComponent("Generated Data.bin")
        let data = AccountTransport.sharedRootUploadData
        try data.write(to: file)
        let selection = try await local.observeGoogleDriveUpload(file, excluding: [], retaining: nil)
        let transport = AccountTransport()
        await transport.allowAccountScope()
        await transport.allowSharedFolderCreation()
        func open() async throws -> (GoogleDriveSession, GoogleDriveFolderPage) {
            let attempt = try GoogleDriveOAuthAttempt(clientID: Self.client, port: 49321, state: "shared-root-upload",
                verifier: String(repeating: "u", count: 43))
            let consent = GoogleDriveAccountConsent(attempt: attempt)
            let callback = try consent.parseCallback(Self.returnURL(consent.redirectURL, state: attempt.state, fileID: nil,
                scope: GoogleDriveAccountConsent.scope))
            let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
            let account = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
            let myDrive = try await session.browse(session.beginBrowser(from: account))
            let catalog = try await session.browse(session.beginSharedDrivesBrowser(from: myDrive))
            return (session, try await session.navigate(from: catalog, to: .child("team_drive")))
        }

        let (session, team) = try await open()
        #expect(!team.canUploadFileToSharedDrive && !team.canCreateTextFile)
        let child = try await session.navigate(from: team, to: .child("team_folder"))
        #expect(child.canCreateFolder && !child.canUploadFileToSharedDrive && !child.canCreateTextFile)
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.uploadLocalFile(selection, named: selection.name, in: child, history: history, using: local, retaining: nil)
        }
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.createTextFile(named: "Nested.txt", in: child, history: history)
        }
        await transport.allowSharedRootUploads()
        let current = try await session.navigate(from: child, to: .parent)
        #expect(current.canUploadFileToSharedDrive && current.canCreateFolder && current.canCreateTextFile && !current.canAddChildren)
        await #expect(throws: GoogleDriveFailure.copyNameTaken) {
            try await session.uploadLocalFile(selection, named: "Occupied.bin", in: current, history: history, using: local, retaining: nil)
        }
        await #expect(throws: GoogleDriveFailure.copyNameTaken) {
            try await session.createTextFile(named: "Occupied.bin", in: current, history: history)
        }
        #expect(await transport.sharedFolderReservedIDs == 0)
        await transport.withdrawSharedFolderPermissionAfterReservation()
        await #expect(throws: GoogleDriveFailure.authorizationRefused) {
            try await session.uploadLocalFile(selection, named: selection.name, in: current, history: history, using: local, retaining: nil)
        }
        #expect(await transport.sharedRootUploads == 0)
        #expect(await transport.bodyReads == 0)
        #expect(try await history.pendingCopies().isEmpty)

        await transport.allowSharedRootUploads()
        let verified = try await session.uploadLocalFile(selection, named: selection.name, in: current, history: history,
            using: local, retaining: nil)
        guard case .created("team_created_2", "Generated Data.bin", false) = verified else {
            Issue.record("Expected a checked upload into the exact Shared Drive root"); return
        }
        await transport.corruptSharedRootReadback()
        let uncertain = try await session.uploadLocalFile(selection, named: "For Review.bin", in: current, history: history,
            using: local, retaining: nil)
        guard case .needsReview(let pending) = uncertain else { Issue.record("Expected uncertain media readback"); return }
        #expect(pending.intent.fileID == "team_created_3" && pending.intent.sharedDriveID == "team_drive"
                && pending.intent.folderID == "team_drive" && pending.isUploadedFile)
        await transport.restoreSharedRootReadback()
        let (cold, coldTeam) = try await open()
        let restored = try #require(try await cold.copyReviews(in: coldTeam, history: history).first)
        #expect(restored.id == pending.id)
        let settled = try await cold.verifyCopy(restored, in: coldTeam, history: history)
        guard case .created("team_created_3", "For Review.bin", false)? = settled else {
            Issue.record("Cold verification did not settle the original uploaded ID"); return
        }
        #expect(await transport.sharedRootUploads == 2)
        #expect(await transport.bodyReads == 3)
        #expect(try Data(contentsOf: file) == data)
        #expect(try await history.pendingCopies().isEmpty)

        await transport.corruptSharedRootReadback()
        let empty = try await cold.createTextFile(named: "New Team Text.txt", in: coldTeam, history: history)
        guard case .needsReview(let emptyReview) = empty else {
            Issue.record("An unexpected nonempty body should leave one text-file review"); return
        }
        #expect(emptyReview.intent.kind == .text && emptyReview.intent.byteCount == 0 && emptyReview.intent.fileID == "team_created_4"
            && emptyReview.intent.sharedDriveID == "team_drive")
        await transport.restoreSharedRootReadback()
        let (reopened, reopenedTeam) = try await open()
        let pendingText = try #require(try await reopened.copyReviews(in: reopenedTeam, history: history).first)
        guard case .created("team_created_4", "New Team Text.txt", false)? = try await reopened.verifyCopy(pendingText, in: reopenedTeam, history: history) else {
            Issue.record("Cold verification should settle the same empty text file"); return
        }
        #expect(await transport.sharedRootUploads == 3)
        #expect(await transport.bodyReads == 5)
        #expect(try await history.pendingCopies().isEmpty)
    }

    @Test func sharedDriveSubfolderUploadRequiresCurrentAccessAndVerifiesTheExactParent() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDriveCopyHistory(stateDirectory: root), local = LocalFileSystem()
        let file = root.appendingPathComponent("Nested Data.bin")
        let contents = AccountTransport.sharedRootUploadData
        try contents.write(to: file)
        let selection = try await local.observeGoogleDriveUpload(file, excluding: [], retaining: nil)
        let transport = AccountTransport()
        await transport.allowAccountScope()
        await transport.allowSharedRootUploads()
        let attempt = try GoogleDriveOAuthAttempt(clientID: Self.client, port: 49321, state: "shared-subfolder-upload",
            verifier: String(repeating: "u", count: 43))
        let consent = GoogleDriveAccountConsent(attempt: attempt)
        let callback = try consent.parseCallback(Self.returnURL(consent.redirectURL, state: attempt.state, fileID: nil,
            scope: GoogleDriveAccountConsent.scope))
        func openRoot() async throws -> (GoogleDriveSession, GoogleDriveFolderPage) {
            let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
            let account = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
            let myDrive = try await session.browse(session.beginBrowser(from: account))
            let catalog = try await session.browse(session.beginSharedDrivesBrowser(from: myDrive))
            return (session, try await session.navigate(from: catalog, to: .child("team_drive")))
        }

        let (session, team) = try await openRoot()
        let folder = try await session.navigate(from: team, to: .child("team_folder"))
        #expect(folder.canUploadFileToSharedDrive && folder.canCreateTextFile && !folder.canAddChildren)
        await transport.withdrawSharedFolderPermissionAfterReservation()
        await #expect(throws: GoogleDriveFailure.authorizationRefused) {
            try await session.uploadLocalFile(selection, named: selection.name, in: folder, history: history, using: local, retaining: nil)
        }
        #expect(await transport.sharedRootUploads == 0)
        #expect(try await history.pendingCopies().isEmpty)

        await transport.allowSharedRootUploads()
        await transport.corruptSharedRootReadback()
        let outcome = try await session.uploadLocalFile(selection, named: selection.name, in: folder, history: history,
            using: local, retaining: nil)
        guard case .needsReview(let pending) = outcome else { Issue.record("Mismatched data must keep the receipt"); return }
        #expect(pending.intent.folderID == "team_folder" && pending.intent.sharedDriveID == "team_drive")
        #expect(pending.intent.fileID == "team_created_2")

        await transport.restoreSharedRootReadback()
        let (cold, parent) = try await openRoot()
        let atParent = try await cold.verifyCopy(pending, in: parent, history: history)
        #expect(atParent == nil)
        #expect(await transport.bodyReads == 1)
        let destination = try await cold.navigate(from: parent, to: .child("team_folder"))
        let stored = try #require(try await cold.copyReviews(in: destination, history: history).first)
        guard case .created("team_created_2", "Nested Data.bin", false)? = try await cold.verifyCopy(stored, in: destination, history: history) else {
            Issue.record("Cold verification must use the exact same folder and file ID"); return
        }
        #expect(await transport.sharedRootUploads == 1)
        #expect(await transport.bodyReads == 2)
        #expect(try Data(contentsOf: file) == contents)
        #expect(try await history.pendingCopies().isEmpty)
    }

    @Test func sharedDriveVersionHistoryChecksMembershipAndTheRetainedTextBeforePublishing() async throws {
        let attempt = try GoogleDriveOAuthAttempt(clientID: Self.client, port: 49321, state: "shared-drive-versions",
            verifier: String(repeating: "c", count: 43))
        let consent = GoogleDriveAccountConsent(attempt: attempt)
        let callback = try consent.parseCallback(Self.returnURL(consent.redirectURL, state: attempt.state, fileID: nil,
            scope: GoogleDriveAccountConsent.scope))
        let transport = AccountTransport()
        await transport.allowAccountScope()
        let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
        let account = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let myDrive = try await session.browse(session.beginBrowser(from: account))
        let catalog = try await session.browse(session.beginSharedDrivesBrowser(from: myDrive))
        let team = try await session.navigate(from: catalog, to: .child("team_drive"))
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.versionHistory(id: "team_doc", in: team)
        }
        let history = try await session.versionHistory(id: "team_note", in: team)
        #expect(history.canCompareCurrentText && history.hasMoreResults)
        #expect(history.versions.first(where: \.isCurrent)?.id == "team_current")
        #expect(history.versions.filter(\.canViewText).map(\.id) == ["team_saved"])
        let historicalReads = await transport.revisionReads, currentReads = await transport.bodyReads
        #expect(historicalReads == 0 && currentReads == 0)
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.readTextVersion(id: "team_expiring", from: history, in: team)
        }
        let pair = try await session.compareTextVersion(id: "team_saved", from: history, in: team)
        #expect(pair.saved.contents.encoded == AccountTransport.savedTeamNote && pair.current.encoded == Self.sharedDriveBody)
        await transport.unretainSharedDriveNoteVersionOnNextRead()
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.readTextVersion(id: "team_saved", from: history, in: team)
        }
        #expect(await transport.revisionReads == 2)
        await transport.restoreSharedDriveNoteVersionRetention()
        #expect(history.versions.filter(\.canDownload).map(\.id) == ["team_saved"])
        let local = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: local) }
        let engine = RecoverableFileOperations(journalDirectory: local.appendingPathComponent("history"),
            receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let output = local.appendingPathComponent("Earlier.txt")
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            _ = try await session.prepareVersionDownload(id: "team_current", from: history, in: team, to: output,
                using: engine, chosenCloudRoots: [], retaining: true)
        }
        await #expect(throws: GoogleDriveFailure.changed) {
            _ = try await session.prepareVersionDownload(id: "team_saved", from: history, in: myDrive, to: output,
                using: engine, chosenCloudRoots: [], retaining: true)
        }
        #expect(await transport.revisionReads == 2)

        let plan = try await session.prepareVersionDownload(id: "team_saved", from: history, in: team, to: output,
            using: engine, chosenCloudRoots: [], retaining: true)
        #expect(plan.logicalBytes == UInt64(AccountTransport.savedTeamNote.count))
        let downloaded = await engine.performReceivedFile(plan)
        #expect(downloaded.result.disposition == .succeeded)
        #expect(try Data(contentsOf: output) == AccountTransport.savedTeamNote)
        #expect(try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
        await transport.moveSharedDriveNoteOnNextBodyRead()
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.compareTextVersion(id: "team_saved", from: history, in: team)
        }
        #expect(await transport.bodyReads == 2)
    }

    @Test func sharedDriveBatchDownloadRechecksAllRowsBeforeReturningAnyPlan() async throws {
        let local = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: local) }
        let attempt = try GoogleDriveOAuthAttempt(clientID: Self.client, port: 49321, state: "shared-drive-download-group",
            verifier: String(repeating: "c", count: 43))
        let consent = GoogleDriveAccountConsent(attempt: attempt)
        let callback = try consent.parseCallback(Self.returnURL(consent.redirectURL, state: attempt.state, fileID: nil,
            scope: GoogleDriveAccountConsent.scope))
        let transport = AccountTransport()
        await transport.allowAccountScope()
        let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
        let account = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let myDrive = try await session.browse(session.beginBrowser(from: account))
        let catalog = try await session.browse(session.beginSharedDrivesBrowser(from: myDrive))
        let team = try await session.navigate(from: catalog, to: .child("team_drive"))
        let journal = local.appendingPathComponent("journal")
        let operations = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let note = local.appendingPathComponent("Notes.txt"), picture = local.appendingPathComponent("Picture.png")
        let ids = ["team_note", "team_image"]
        func prepare(_ ids: [String]) async throws -> [ReceivedFilePlan] {
            try await session.prepareDownloads(ids: ids, in: team, to: local, using: operations, chosenCloudRoots: [], retaining: true)
        }
        await #expect(throws: GoogleDriveFailure.unsupportedItem) { try await prepare(["team_note", "team_doc"]) }
        await #expect(throws: GoogleDriveFailure.unsupportedItem) { try await prepare(["team_note", "team_note"]) }
        try Self.body.write(to: picture, options: .withoutOverwriting)
        await #expect(throws: FileOperationFailure.conflict) { try await prepare(ids) }
        #expect(await transport.bodyReads == 0)
        #expect(try Data(contentsOf: picture) == Self.body && !FileManager().fileExists(atPath: note.path))
        try FileManager().removeItem(at: picture)

        let plans = try await prepare(ids)
        #expect(plans.count == 2 && !FileManager().fileExists(atPath: note.path) && !FileManager().fileExists(atPath: picture.path))
        let noteResult = await operations.performReceivedFile(plans[0])
        let pictureResult = await operations.performReceivedFile(plans[1])
        let expectedPicture = try #require(Data(base64Encoded: Self.previewPNG))
        #expect(try Data(contentsOf: note) == Self.sharedDriveBody && Data(contentsOf: picture) == expectedPicture)
        let cold = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        for (result, output) in [(noteResult, note), (pictureResult, picture)] {
            #expect(result.result.disposition == .succeeded)
            #expect(try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
            let undone = await cold.undo(recordID: try #require(result.recordID))
            #expect(undone.result.disposition == .succeeded && !FileManager().fileExists(atPath: output.path))
        }
        await transport.moveEarlierSharedDriveNoteOnPictureRead()
        await #expect(throws: GoogleDriveFailure.changed) { try await prepare(ids) }
        #expect(await transport.bodyReads == 4)
        #expect(!FileManager().fileExists(atPath: note.path) && !FileManager().fileExists(atPath: picture.path))
    }

    @Test func drivePaneTextComparisonRemainsBoundToTheDisplayedRevision() async throws {
        let attempt = try GoogleDriveOAuthAttempt(clientID: Self.client, port: 49321, state: "drive-pane-comparison",
            verifier: String(repeating: "c", count: 43))
        let consent = GoogleDriveAccountConsent(attempt: attempt)
        let callback = try consent.parseCallback(Self.returnURL(consent.redirectURL, state: attempt.state, fileID: nil,
            scope: GoogleDriveAccountConsent.scope))
        let transport = AccountTransport()
        await transport.allowAccountScope()
        let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
        let account = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let personal = try await session.browse(session.beginBrowser(from: account))
        let catalog = try await session.browse(session.beginSharedDrivesBrowser(from: personal))
        let shared = try await session.navigate(from: catalog, to: .child("team_drive"))
        #expect(try await session.readStoredTextForComparison(id: "account_note", in: personal).encoded == Self.body)
        #expect(try await session.readStoredTextForComparison(id: "team_note", in: shared).encoded == Self.sharedDriveBody)
        try await session.validateStoredTextForComparison(id: "account_note", in: personal)
        try await session.validateStoredTextForComparison(id: "team_note", in: shared)
        #expect(await transport.bodyReads == 2)
        await transport.advanceAccountComparisonVersion()
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.validateStoredTextForComparison(id: "account_note", in: personal)
        }
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.readStoredTextForComparison(id: "account_note", in: personal)
        }
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.readStoredTextForComparison(id: "team_doc", in: shared)
        }
        await session.closeBrowser(try #require(shared.browserPath.last).browserID)
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.validateStoredTextForComparison(id: "team_note", in: shared)
        }
        #expect(await transport.bodyReads == 2)
    }

    @Test func sharedDriveTreeNameSearchRevealsOnlyTheCheckedFolderTrail() async throws {
        let attempt = try GoogleDriveOAuthAttempt(clientID: Self.client, port: 49321, state: "team-tree-search",
            verifier: String(repeating: "c", count: 43))
        let consent = GoogleDriveAccountConsent(attempt: attempt)
        let callback = try consent.parseCallback(Self.returnURL(consent.redirectURL, state: attempt.state, fileID: nil,
            scope: GoogleDriveAccountConsent.scope))
        let transport = AccountTransport()
        await transport.allowAccountScope()
        await transport.enableSharedDriveTree()
        let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
        let account = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let myDrive = try await session.browse(session.beginBrowser(from: account))
        let catalog = try await session.browse(session.beginSharedDrivesBrowser(from: myDrive))
        await #expect(throws: GoogleDriveFailure.unsupportedItem) { try await session.findNamesInFolderTree(startingWith: "No", in: catalog) }
        let team = try await session.navigate(from: catalog, to: .child("team_drive"))
        let report = try await session.findNamesInFolderTree(startingWith: "No", in: team)
        #expect(report.foldersChecked == 3 && report.isIncomplete)
        #expect(report.matches.map(\.id) == ["team_note", "team_deep_note"])
        let deep = try #require(report.matches.last)
        #expect(deep.containingFolder == ["Project", "Deep"])
        await transport.moveTeamSearchMatch()
        await #expect(throws: GoogleDriveFailure.changed) { try await session.revealContainingFolder(of: deep, in: team) }
        await transport.restoreTeamSearchMatch()
        let containing = try await session.revealContainingFolder(of: deep, in: team)
        #expect(containing.path == ["Shared Drives", "Team Drive", "Project", "Deep"]
            && containing.items.map(\.id) == [deep.id] && !containing.canAddChildren)
        let up = try await session.navigate(from: containing, to: .parent)
        #expect(up.path == ["Shared Drives", "Team Drive", "Project"] && up.items.map(\.id) == ["team_deep"])
        await #expect(throws: GoogleDriveFailure.changed) { try await session.revealContainingFolder(of: deep, in: team) }
        #expect(await transport.bodyReads == 0)
    }

    @Test(arguments: [false, true])
    func sharedDriveRenameChecksCapabilityAndColdDriveBinding(directory: Bool) async throws {
        let local = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: local) }
        let history = GoogleDriveRenameHistory(stateDirectory: local)
        let transport = AccountTransport()
        await transport.allowAccountScope()
        await transport.allowSharedDriveRenames(directory: directory)
        let selectedID = directory ? "team_folder" : "team_note"
        func open() async throws -> (GoogleDriveSession, GoogleDriveFolderPage, GoogleDriveFolderPage, GoogleDriveFolderPage) {
            try await Self.openGeneratedSharedDrive(transport)
        }
        let (session, _, _, page) = try await open()
        #expect(page.items.filter(\.canRename).map(\.id) == [selectedID])
        #expect(!page.canAddChildren && !page.canCreateFolder)
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.observeRename(id: "team_doc", in: page)
        }
        let filtered = try await session.navigate(from: page, to: .namePrefix("No"))
        #expect(filtered.items.allSatisfy { !$0.canRename })
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.observeRename(id: selectedID, in: filtered)
        }
        let latest = try await session.navigate(from: filtered, to: .clearNameSearch)
        let selection = try await session.observeRename(id: selectedID, in: latest)
        #expect(selection.isFolder == directory)
        await #expect(throws: GoogleDriveFailure.copyNameTaken) {
            try await session.rename(selection, to: "Picture.png", in: latest, history: history)
        }
        await transport.withdrawSharedRenamePermissionAtNextCheck()
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.rename(selection, to: "Held.txt", in: latest, history: history)
        }
        #expect(await transport.sharedRenameRequests.isEmpty)
        #expect(try await session.accountRenameActivity(in: latest, history: history).isEmpty)
        guard case .requestedNameVisible(false) = try await session.rename(selection, to: "Team's Notes.txt", in: latest, history: history) else {
            Issue.record("Expected an exact shared Drive name readback"); return
        }
        let renamed = try await session.navigate(from: latest, to: .currentPage)
        #expect(renamed.items.first { $0.id == selectedID }?.name == "Team's Notes.txt")
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.rename(selection, to: "Stale.txt", in: latest, history: history)
        }
        let next = try await session.observeRename(id: selectedID, in: renamed)
        await transport.loseSharedRenameResponse()
        guard case .needsReview = try await session.rename(next, to: "For Review.txt", in: renamed, history: history) else {
            Issue.record("Expected lost response and wrong-drive readback to retain the record"); return
        }
        let (cold, home, staleCatalog, team) = try await open()
        let returned = try #require(try await cold.accountRenameActivity(in: team, history: history).first)
        #expect(returned.isInCurrentFolder && returned.review.intent.sharedDriveID == "team_drive"
            && returned.review.intent.version == (directory ? 3 : 2) && returned.review.requestedName == "For Review.txt")
        let fromHome = try #require(try await cold.accountRenameActivity(in: home, history: history).first)
        #expect(!fromHome.isInCurrentFolder && fromHome.review.id == returned.review.id)
        await #expect(throws: GoogleDriveFailure.changed) {
            try await cold.accountRenameActivity(in: staleCatalog, history: history)
        }
        await #expect(throws: GoogleDriveFailure.changed) {
            try await cold.verifyRename(returned.review, in: home, history: history)
        }
        guard case .needsReview = try await cold.verifyRename(returned.review, in: team, history: history) else {
            Issue.record("A different drive should not settle the record"); return
        }
        let catalog = try await cold.navigate(from: team, to: .parent)
        let catalogRecord = try #require(try await cold.accountRenameActivity(in: catalog, history: history).first)
        #expect(!catalogRecord.isInCurrentFolder && catalogRecord.review.id == returned.review.id)
        let current = try await cold.navigate(from: catalog, to: .child("team_drive"))
        await transport.restoreSharedRenameReadback()
        guard case .requestedNameVisible(false) = try await cold.verifyRename(returned.review, in: current, history: history) else {
            Issue.record("The exact Drive page could not verify the recorded file"); return
        }
        #expect(try await cold.accountRenameActivity(in: current, history: history).isEmpty)
        #expect(await transport.sharedRenameRequests == ["Team's Notes.txt", "For Review.txt"])
        #expect(await transport.bodyReads == 0)
    }

    private enum FolderDownloadCase: Sendable {
        case personal, shared, versionChangesAfterMedia, nativeDocument, incomplete
        var isShared: Bool { self != .personal }
    }

    @Test(arguments: [FolderDownloadCase.personal, .shared, .versionChangesAfterMedia, .nativeDocument, .incomplete])
    private func googleDriveFolderDownloadChecksItsWholeTree(_ sample: FolderDownloadCase) async throws {
        let local = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: local) }
        let journal = local.appendingPathComponent("history")
        let engine = RecoverableFileOperations(journalDirectory: journal, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let transport = AccountTransport(folderDownload: sample)
        await transport.allowAccountScope()
        let (session, home, catalog, team) = try await Self.openGeneratedSharedDrive(transport)
        let page = sample.isShared ? team : home
        let row = try #require(page.items.first(where: { $0.id == "download_root" }))
        #expect(page.allowsFolderDownload(row))
        #expect(!catalog.items.contains(where: catalog.allowsFolderDownload))
        let destination = local.appendingPathComponent("Downloaded", isDirectory: true)
        if sample == .nativeDocument || sample == .incomplete {
            await #expect(throws: GoogleDriveFailure.folderDownloadUnavailable) {
                _ = try await session.inspectFolderDownload(id: row.id, in: page)
            }
            #expect(await transport.bodyReads == 0)
            return
        }
        let selection = try await session.inspectFolderDownload(id: row.id, in: page)
        #expect(selection.name == "Checked Folder" && selection.fileCount == 1 && selection.folderCount == 1
            && selection.logicalBytes == Self.body.count)
        #expect(await transport.bodyReads == 0)
        if sample != .versionChangesAfterMedia {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            await #expect(throws: FileOperationFailure.conflict) {
                _ = try await session.prepareFolderDownload(selection, in: page, to: destination, using: engine,
                    chosenCloudRoots: [], retaining: true)
            }
            #expect(await transport.bodyReads == 0)
            try FileManager.default.removeItem(at: destination)
        }
        if sample == .versionChangesAfterMedia {
            await #expect(throws: GoogleDriveFailure.changed) {
                _ = try await session.prepareFolderDownload(selection, in: page, to: destination, using: engine,
                    chosenCloudRoots: [], retaining: true)
            }
            #expect(await transport.bodyReads == 1)
            #expect(!FileManager.default.fileExists(atPath: destination.path))
            return
        }
        let plan = try await session.prepareFolderDownload(selection, in: page, to: destination, using: engine,
            chosenCloudRoots: [], retaining: true)
        let result = await engine.performReceivedDirectory(plan)
        #expect(result.result.disposition == .succeeded)
        #expect(await transport.bodyReads == 1)
        let folder = destination.appendingPathComponent("Nested", isDirectory: true)
        let file = folder.appendingPathComponent("Data.txt")
        #expect(try Data(contentsOf: file) == Self.body)
        for output in [destination, folder, file] {
            #expect(try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
        }
        let cold = RecoverableFileOperations(journalDirectory: journal, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let undo = await cold.undo(recordID: try #require(result.recordID))
        #expect(undo.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: destination.path))
    }

    private static func openGeneratedSharedDrive(_ transport: AccountTransport) async throws
        -> (GoogleDriveSession, GoogleDriveFolderPage, GoogleDriveFolderPage, GoogleDriveFolderPage) {
        let attempt = try GoogleDriveOAuthAttempt(clientID: client, port: 49321, state: "generated-team",
            verifier: String(repeating: "r", count: 43))
        let consent = GoogleDriveAccountConsent(attempt: attempt)
        let callback = try consent.parseCallback(returnURL(consent.redirectURL, state: attempt.state, fileID: nil,
            scope: GoogleDriveAccountConsent.scope))
        let session = GoogleDriveSession(transport: .init { request, limit in try await transport.send(request, limit: limit) })
        let account = try await session.connectAccount(consent, callback: callback, clientSecret: nil)
        let home = try await session.browse(session.beginBrowser(from: account))
        let catalog = try await session.browse(session.beginSharedDrivesBrowser(from: home))
        let team = try await session.navigate(from: catalog, to: .child("team_drive"))
        return (session, home, catalog, team)
    }

    @Test func sharedDriveStarFilterKeepsTheExactFolderAndChecksTheCurrentStar() async throws {
        let transport = AccountTransport()
        await transport.allowAccountScope()
        await transport.allowSharedRootUploads()
        let (session, home, _, team) = try await Self.openGeneratedSharedDrive(transport)
        let catalog = try await session.browse(session.beginSharedDrivesBrowser(from: home))
        #expect(team.canUploadFileToSharedDrive && team.canCreateFolder)
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.navigate(from: catalog, to: .starredOnly(true))
        }
        let only = try await session.navigate(from: team, to: .starredOnly(true))
        #expect(only.starredOnly && only.browserPath == team.browserPath && only.items.map(\.id) == ["team_note"])
        #expect(only.isIncomplete && only.hasNextPage && !only.canUploadFileToSharedDrive && !only.canCreateFolder)
        let row = try #require(only.items.first)
        #expect(!row.canRename && !row.canDuplicateWithinSharedDrive && !only.allowsChangingStar(row))
        #expect(try await session.selectedItemProperties(id: row.id, in: only).item.name == "Notes.txt")
        await #expect(throws: GoogleDriveFailure.unsupportedItem) { try await session.inspectSharedDriveTrash(in: only) }
        let next = try await session.navigate(from: only, to: .nextPage)
        #expect(next.starredOnly && next.number == 2 && next.items.isEmpty)
        let previous = try await session.navigate(from: next, to: .previousPage)
        let searched = try await session.navigate(from: previous, to: .namePrefix("No"))
        #expect(searched.starredOnly && searched.namePrefix == "No" && searched.items.map(\.id) == [row.id])
        let clearedName = try await session.navigate(from: searched, to: .clearNameSearch)
        #expect(clearedName.starredOnly && clearedName.namePrefix == nil)
        await transport.clearSharedNoteStar()
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.selectedItemProperties(id: row.id, in: clearedName)
        }
        let refreshed = try await session.navigate(from: clearedName, to: .firstPage)
        #expect(refreshed.starredOnly && refreshed.items.isEmpty)
        let all = try await session.navigate(from: refreshed, to: .starredOnly(false))
        #expect(!all.starredOnly && all.canUploadFileToSharedDrive && all.items.count > 1)
        #expect(await transport.bodyReads == 0)
        #expect(await transport.sharedRootUploads == 0)
    }

    enum SharedTrashCase: CaseIterable, Sendable { case current, foreignRows, bounded, duplicatePage, lostMembership }

    @Test(arguments: SharedTrashCase.allCases)
    func sharedDriveTrashUsesOnlyTheSelectedDriveAndHasNoFileAuthority(_ scenario: SharedTrashCase) async throws {
        let transport = AccountTransport()
        await transport.allowAccountScope()
        let (session, home, catalog, team) = try await Self.openGeneratedSharedDrive(transport)
        await #expect(throws: GoogleDriveFailure.changed) { try await session.inspectSharedDriveTrash(in: home) }
        await #expect(throws: GoogleDriveFailure.changed) { try await session.inspectSharedDriveTrash(in: catalog) }
        await transport.exposeSharedTrash(scenario)
        if scenario == .duplicatePage || scenario == .lostMembership {
            await #expect(throws: GoogleDriveFailure.changed) { try await session.inspectSharedDriveTrash(in: team) }
        } else {
            let report = try await session.inspectSharedDriveTrash(in: team)
            #expect(report.driveName == "Team Drive" && report.isIncomplete == (scenario != .current))
            if scenario == .bounded { #expect(report.items.map(\.name) == ["Item 1", "Item 2", "Item 3"]) }
            else {
                #expect(report.items.map(\.name) == ["Generated old.txt", "Old Folder"])
                #expect(report.items.map(\.isFolder) == [false, true])
                #expect(report.items.map(\.explicitlyTrashed) == [true, false])
                #expect(report.items.first?.trashedAt != nil && report.items.last?.trashedAt == nil)
            }
        }
        let count = await transport.sharedTrashReads
        let reads = await (transport.bodyReads, transport.exportReads, transport.sharedRootUploads)
        #expect(count == (scenario == .bounded ? 3 : scenario == .duplicatePage ? 2 : 1))
        #expect(reads == (0, 0, 0))
        if scenario != .lostMembership {
            let stillCurrent = try await session.selectedItemProperties(id: "team_note", in: team)
            #expect(stillCurrent.item.name == "Notes.txt")
            let child = try await session.navigate(from: team, to: .child("team_folder"))
            let childReport = try await session.inspectSharedDriveTrash(in: child)
            #expect(childReport.driveName == "Team Drive" && childReport.folderName == "Project" && childReport.items.isEmpty)
        }
    }

    enum SharedTrashRestoreCase: CaseIterable, Sendable { case verified, occupied, changedRow, permissionLost, uncertainThenCold }

    @Test(arguments: SharedTrashRestoreCase.allCases, [false, true])
    func restoresOnlyOneCheckedSharedDriveFile(_ scenario: SharedTrashRestoreCase, nested: Bool) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let history = GoogleDriveTrashHistory(stateDirectory: state)
        let transport = AccountTransport()
        await transport.allowAccountScope()
        await transport.allowSharedRootUploads()
        await transport.prepareSharedTrashRestore(scenario, nested: nested)
        let (session, home, _, drive) = try await Self.openGeneratedSharedDrive(transport)
        let page = nested ? try await session.navigate(from: drive, to: .child("team_folder")) : drive
        let report = try await session.inspectSharedDriveTrash(in: page)
        #expect(report.items.map(\.canRestore) == (nested ? [true, false] : [true, false, false]))
        #expect(report.folderName == (nested ? "Project" : nil) && report.isIncomplete == nested)
        let item = try #require(report.items.first)
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.observeSharedDriveTrashRestore(item, in: home)
        }
        if scenario == .occupied {
            await #expect(throws: GoogleDriveFailure.restoreNameTaken) {
                try await session.observeSharedDriveTrashRestore(item, in: page)
            }
        } else if scenario == .changedRow {
            await #expect(throws: GoogleDriveFailure.changed) {
                try await session.observeSharedDriveTrashRestore(item, in: page)
            }
        } else {
            let selection = try await session.observeSharedDriveTrashRestore(item, in: page)
            #expect(selection.action == .restore && selection.folderName == (nested ? "Project" : "Team Drive") && !selection.isFolder)
            if scenario == .permissionLost {
                await #expect(throws: GoogleDriveFailure.changed) {
                    try await session.applyTrashChange(selection, in: page, history: history)
                }
            } else {
                let outcome = try await session.applyTrashChange(selection, in: page, history: history)
                if scenario == .verified {
                    guard case .requestedStateVisible(false) = outcome else { Issue.record("The exact restored file was not verified"); return }
                } else {
                    guard case .needsReview = outcome else { Issue.record("Expected a retained exact-ID Restore"); return }
                    let (cold, coldHome, _, coldDrive) = try await Self.openGeneratedSharedDrive(transport)
                    let wrong = try #require(try await cold.accountTrashActivity(in: coldHome, history: history).first)
                    #expect(!wrong.canVerify)
                    await #expect(throws: GoogleDriveFailure.changed) {
                        try await cold.verifyTrashChange(wrong.review, in: coldHome, history: history)
                    }
                    if nested {
                        let unavailable = try #require(try await cold.accountTrashActivity(in: coldDrive, history: history).first)
                        #expect(!unavailable.canVerify && unavailable.review.intent.version == 5)
                        await #expect(throws: GoogleDriveFailure.changed) {
                            try await cold.verifyTrashChange(unavailable.review, in: coldDrive, history: history)
                        }
                    }
                    let coldPage = nested ? try await cold.navigate(from: coldDrive, to: .child("team_folder")) : coldDrive
                    let correct = try #require(try await cold.accountTrashActivity(in: coldPage, history: history).first)
                    #expect(correct.canVerify && correct.review.id == wrong.review.id)
                    await transport.allowSharedTrashRestoreReadback()
                    let verified = try await cold.verifyTrashChange(correct.review, in: coldPage, history: history)
                    guard case .requestedStateVisible(false) = verified else { Issue.record("The restored file did not verify after reconnect"); return }
                }
            }
            await #expect(throws: GoogleDriveFailure.changed) {
                try await session.applyTrashChange(selection, in: page, history: history)
            }
        }
        let submissions = await transport.sharedRestoreSubmissions
        #expect(submissions == (scenario == .verified || scenario == .uncertainThenCold ? 1 : 0))
        #expect(try await session.accountTrashActivity(in: page, history: history).isEmpty)
        #expect(await transport.bodyReads == 0)
    }

    @Test func sharedDriveRestoreRefusesASubfolderThatChangedAfterReview() async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let history = GoogleDriveTrashHistory(stateDirectory: state)
        let transport = AccountTransport()
        await transport.allowAccountScope()
        await transport.allowSharedRootUploads()
        await transport.prepareSharedTrashRestore(.verified, nested: true)
        let (session, _, _, drive) = try await Self.openGeneratedSharedDrive(transport)
        let folder = try await session.navigate(from: drive, to: .child("team_folder"))
        let report = try await session.inspectSharedDriveTrash(in: folder)
        let selected = try await session.observeSharedDriveTrashRestore(try #require(report.items.first), in: folder)
        await transport.changeSharedTrashRestoreFolderVersion()
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.applyTrashChange(selected, in: folder, history: history)
        }
        #expect(await transport.sharedRestoreSubmissions == 0)
        #expect(try await session.accountTrashActivity(in: folder, history: history).isEmpty)
    }

    @Test func sharedDrivePublishesAnExactNewDraftWithoutUpdatingOriginal() async throws {
        let local = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: local) }
        let history = GoogleDriveCopyHistory(stateDirectory: local)
        let transport = AccountTransport()
        await transport.allowAccountScope()
        await transport.allowSharedRootUploads()
        let (session, _, catalog, page) = try await Self.openGeneratedSharedDrive(transport)
        let draft = try TextDocumentValue.original(AccountTransport.sharedDraftBytes)
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.publishNewTextCopy(draft, named: "Revised Team Notes.txt", in: catalog, history: history)
        }
        let tooLarge = try TextDocumentValue.original(Data((String(repeating: "a", count: GoogleDriveSession.maximumTextBytes) + "\n").utf8))
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.publishNewTextCopy(tooLarge, named: "Revised Team Notes.txt", in: page, history: history)
        }
        #expect(await transport.sharedFolderReservedIDs == 0)
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.publishNewTextCopy(draft, named: "Revised Team Notes.txt", in: page, history: history,
                confirming: { false })
        }
        #expect(await transport.sharedRootUploads == 0)
        #expect(try await history.pendingCopies().isEmpty)
        await transport.corruptSharedRootReadback()
        let outcome = try await session.publishNewTextCopy(draft, named: "Revised Team Notes.txt", in: page, history: history)
        guard case .needsReview(let pending) = outcome else {
            Issue.record("The uncertain new text needs its own Drive Activity record"); return
        }
        #expect(pending.intent.kind == .text && pending.intent.digest == Data(SHA256.hash(data: draft.encoded))
            && pending.intent.byteCount == draft.encoded.count && pending.intent.fileID == "team_created_2")
        await transport.restoreSharedRootReadback()
        let (cold, home, _, reopened) = try await Self.openGeneratedSharedDrive(transport)
        #expect(try await cold.verifyCopy(pending, in: home, history: history) == nil)
        guard case .created("team_created_2", "Revised Team Notes.txt", false)? = try await cold.verifyCopy(pending, in: reopened, history: history)
        else { Issue.record("Cold verification should read only the reserved new draft ID"); return }
        #expect(await transport.sharedRootUploads == 1)
        #expect(await transport.bodyReads == 2)
        #expect(await transport.sharedRenameRequests.isEmpty)
        #expect(try await history.pendingCopies().isEmpty)
    }

    @Test(arguments: [false, true])
    func sharedDriveFolderUploadChecksTheCreatedParentAndRetainsAnUncertainChild(interruptReadback: Bool) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDriveCopyHistory(stateDirectory: root)
        let fileSystem = LocalFileSystem()
        let source = root.appendingPathComponent("Generated Folder", isDirectory: true)
        try FileManager().createDirectory(at: source, withIntermediateDirectories: false)
        for name in ["First.bin", "Second.bin"] {
            try AccountTransport.sharedRootUploadData.write(to: source.appendingPathComponent(name), options: .withoutOverwriting)
        }
        let selection = try await fileSystem.observeGoogleDriveFolderUpload(source, excluding: [], retaining: nil)
        let transport = AccountTransport()
        await transport.allowAccountScope()
        await transport.allowSharedFolderUpload()
        let (session, _, catalog, page) = try await Self.openGeneratedSharedDrive(transport)
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.uploadLocalFolder(selection, named: source.lastPathComponent, in: catalog, history: history,
                using: fileSystem, retaining: nil)
        }
        let result = try await session.uploadLocalFolder(selection, named: source.lastPathComponent, in: page, history: history,
            using: fileSystem, retaining: nil, filesVerified: { completed, _ in
                if completed == 1 && interruptReadback { await transport.corruptSharedRootReadback() }
            })
        guard case .created("team_created_1", "Generated Folder", false) = result.folder else {
            Issue.record("Expected one verified folder before publishing children"); return
        }
        #expect(result.totalFiles == 2)
        #expect(result.filesVerified == (interruptReadback ? 1 : 2))
        #expect(result.interruption == (interruptReadback ? .checkChildActivity : nil))
        #expect(await transport.sharedFolderCreates == 1)
        #expect(await transport.sharedRootUploads == 2)
        let records = try await history.pendingCopies()
        if interruptReadback {
            let pending = try #require(records.first)
            #expect(records.count == 1 && pending.intent.fileID == "team_created_3"
                && pending.intent.folderID == "team_created_1" && pending.intent.sharedDriveID == "team_drive")
            let (cold, _, _, sharedRoot) = try await Self.openGeneratedSharedDrive(transport)
            #expect(try await cold.verifyCopy(pending, in: sharedRoot, history: history) == nil)
            await transport.restoreSharedRootReadback()
            let destination = try await cold.navigate(from: sharedRoot, to: .child("team_created_1"))
            guard case .created("team_created_3", _, false)? = try await cold.verifyCopy(pending, in: destination, history: history)
            else { Issue.record("The checked child was not reconciled in its shared folder"); return }
            #expect(await transport.sharedRootUploads == 2)
        }
        #expect(try await history.pendingCopies().isEmpty)
    }

    @Test(arguments: [false, true])
    func sharedDriveFolderUploadStopsAfterAnExternalFolderChange(rename: Bool) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDriveCopyHistory(stateDirectory: root)
        let fileSystem = LocalFileSystem()
        let source = root.appendingPathComponent("Generated Folder", isDirectory: true)
        try FileManager().createDirectory(at: source, withIntermediateDirectories: false)
        try AccountTransport.sharedRootUploadData.write(to: source.appendingPathComponent("First.bin"))
        try AccountTransport.sharedRootUploadData.write(to: source.appendingPathComponent("Second.bin"))
        let selection = try await fileSystem.observeGoogleDriveFolderUpload(source, excluding: [], retaining: nil)
        let transport = AccountTransport()
        await transport.allowAccountScope()
        await transport.allowSharedFolderUpload()
        let (session, _, _, page) = try await Self.openGeneratedSharedDrive(transport)
        let lastVerified = rename ? 0 : 1
        let result = try await session.uploadLocalFolder(selection, named: source.lastPathComponent, in: page, history: history,
            using: fileSystem, retaining: nil, filesVerified: { completed, _ in
                if completed == lastVerified { await transport.changeGeneratedSharedFolder(rename: rename) }
            })
        guard case .created("team_created_1", _, false) = result.folder else {
            Issue.record("The folder was not created before the simulated change"); return
        }
        #expect(result.filesVerified == lastVerified && result.interruption == .sourceOrFolderChanged)
        #expect(await transport.sharedFolderReservedIDs == 1 + lastVerified)
        #expect(await transport.sharedRootUploads == lastVerified)
        #expect(try await history.pendingCopies().isEmpty)
    }

    enum SharedFilesInterruption: String, CaseIterable, Sendable { case none, folderChanged, readback, cancelled }

    @Test(arguments: SharedFilesInterruption.allCases)
    func sharedDriveFilesUploadChecksTheOriginalFolderBetweenItems(_ interruption: SharedFilesInterruption) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let history = GoogleDriveCopyHistory(stateDirectory: root)
        let fileSystem = LocalFileSystem()
        let transport = AccountTransport()
        await transport.allowAccountScope()
        await transport.allowSharedChildBatch()
        let (session, _, _, shared) = try await Self.openGeneratedSharedDrive(transport)
        let page = try await session.navigate(from: shared, to: .child("team_folder"))
        var sources: [GoogleDriveLocalUpload] = []
        for name in ["First.bin", "Second.bin", "Third.bin"] {
            let source = root.appendingPathComponent(name)
            try AccountTransport.sharedRootUploadData.write(to: source, options: .withoutOverwriting)
            sources.append(try await fileSystem.observeGoogleDriveUpload(source, excluding: [], retaining: nil))
        }
        await #expect(throws: GoogleDriveFailure.localUploadUnavailable) {
            try await session.uploadLocalFilesToSharedDrive([sources[0], sources[0]], in: page,
                history: history, using: fileSystem, retaining: nil)
        }
        #expect(await transport.sharedFolderReservedIDs == 0)
        let result = try await session.uploadLocalFilesToSharedDrive(sources, in: page, history: history,
            using: fileSystem, retaining: nil, beforeFile: { index in
                guard index == 1 else { return }
                switch interruption {
                case .none: break
                case .folderChanged: await transport.advanceSharedChildVersion()
                case .readback: await transport.corruptSharedRootReadback()
                case .cancelled: throw CancellationError()
                }
            })
        guard case .created("team_created_1", "First.bin", false)? = result.items.first else {
            Issue.record("The first checked file was not verified"); return
        }
        let records = try await history.pendingCopies()
        switch interruption {
        case .none:
            #expect(result.items.count == 3 && result.interruption == nil && records.isEmpty)
            #expect(await transport.sharedRootUploads == 3)
            #expect(await transport.sharedFolderReservedIDs == 3)
        case .folderChanged, .cancelled:
            #expect(result.items.count == 1 && records.isEmpty)
            if interruption == .folderChanged {
                #expect(result.interruption as? GoogleDriveFailure == .changed)
            } else {
                #expect(result.interruption is CancellationError)
            }
            #expect(await transport.sharedRootUploads == 1)
            #expect(await transport.sharedFolderReservedIDs == 1)
        case .readback:
            guard result.items.count == 2, case .needsReview(let review) = result.items.last,
                  records.map(\.id) == [review.id] else {
                Issue.record("Only the uncertain second file needs a receipt"); return
            }
            #expect(review.intent.fileID == "team_created_2" && review.intent.folderID == "team_folder")
            await transport.restoreSharedRootReadback()
            let (cold, home, _, coldDrive) = try await Self.openGeneratedSharedDrive(transport)
            #expect(try await cold.verifyCopy(review, in: home, history: history) == nil)
            let folder = try await cold.navigate(from: coldDrive, to: .child("team_folder"))
            guard case .created("team_created_2", "Second.bin", false)? =
                try await cold.verifyCopy(review, in: folder, history: history) else {
                Issue.record("The uncertain file could not be verified by its reserved ID"); return
            }
            #expect(await transport.sharedRootUploads == 2)
            #expect(await transport.sharedFolderReservedIDs == 2)
        }
    }

    @Test func sharedDriveNativeDuplicateUsesOneReservedIDAndChecksOutput() async throws {
        let local = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: local) }
        let history = GoogleDriveCopyHistory(stateDirectory: local)
        let transport = AccountTransport()
        await transport.allowAccountScope()
        await transport.allowSharedRootUploads()
        await transport.allowSharedDriveCopies()
        let (session, _, _, page) = try await Self.openGeneratedSharedDrive(transport)
        #expect(page.items.filter(\.canDuplicateWithinSharedDrive).map(\.id) == ["team_note"])
        #expect(!page.items.contains { $0.canDuplicateFile })
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.duplicateFile(id: "team_doc", named: "Unsupported.txt", in: page, history: history)
        }
        await #expect(throws: GoogleDriveFailure.copyNameTaken) {
            try await session.duplicateFile(id: "team_note", named: "Occupied.bin", in: page, history: history)
        }
        await transport.withdrawSharedCopyAfterNextBaseline()
        await #expect(throws: GoogleDriveFailure.changed) {
            try await session.duplicateFile(id: "team_note", named: "Native Held.txt", in: page, history: history)
        }
        #expect(await transport.sharedCopyRequests.isEmpty)
        #expect(try await history.pendingCopies().isEmpty)
        guard case .created("team_created_2", "Native Copy.txt", false) =
            try await session.duplicateFile(id: "team_note", named: "Native Copy.txt", in: page, history: history) else {
            Issue.record("Expected the independently verified reserved copy"); return
        }
        await transport.loseSharedCopyAcknowledgement()
        guard case .needsReview(let receipt) =
            try await session.duplicateFile(id: "team_note", named: "Native Pending.txt", in: page, history: history) else {
            Issue.record("Wrong-drive readback should leave the reserved copy for review"); return
        }
        #expect(receipt.intent.fileID == "team_created_3" && receipt.intent.sharedDriveID == "team_drive")
        let (cold, home, _, team) = try await Self.openGeneratedSharedDrive(transport)
        let pending = try #require(try await cold.accountCopyActivity(in: home, history: history).first)
        #expect(pending.review.id == receipt.id && !pending.isInCurrentFolder)
        await transport.restoreSharedFolderReadback()
        guard case .created("team_created_3", "Native Pending.txt", false)? = try await cold.verifyCopy(receipt, in: team, history: history) else {
            Issue.record("Cold shared copy verification did not settle the original reserved ID"); return
        }
        #expect(await transport.sharedCopyRequests == ["Native Copy.txt", "Native Pending.txt"])
        #expect(await transport.sharedRootUploads == 0)
        let verifiedOutputs = await transport.sharedCopyReadbacks
        let originalReads = await transport.bodyReads
        #expect(verifiedOutputs == 2 && originalReads == 0)
        #expect(try await history.pendingCopies().isEmpty)
    }

    enum SharedPaneCopyCase: CaseIterable { case verified, staleVisit, needsReview }

    @Test(arguments: SharedPaneCopyCase.allCases)
    func sharedDrivePaneCopyBindsBothFolders(_ sample: SharedPaneCopyCase) async throws {
        let local = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: local) }
        let history = GoogleDriveCopyHistory(stateDirectory: local)
        let transport = AccountTransport()
        await transport.allowAccountScope()
        await transport.allowSharedRootUploads()
        await transport.allowSharedDriveCopies(to: "team_folder")
        let (session, home, _, root) = try await Self.openGeneratedSharedDrive(transport)
        let item = try #require(root.items.first { $0.id == "team_note" })
        let receiving = try await session.openChildInSeparateBrowser(id: "team_folder", from: root)
        #expect(item.canCopyWithinSharedDrive && !item.canDuplicateWithinSharedDrive)
        #expect(receiving.allowsReceivingSharedDriveCopy(from: root) && !home.allowsReceivingSharedDriveCopy(from: root))
        await #expect(throws: GoogleDriveFailure.unsupportedItem) {
            try await session.copyFileToOtherBrowser(id: item.id, named: item.name, from: root, to: home, history: history) {}
        }
        #expect(await transport.sharedFolderReservedIDs == 0)
        if sample == .needsReview { await transport.loseSharedCopyAcknowledgement() }
        if sample == .staleVisit {
            await #expect(throws: GoogleDriveFailure.changed) {
                try await session.copyFileToOtherBrowser(id: item.id, named: item.name, from: root, to: receiving, history: history) {
                    if await transport.sharedFolderReservedIDs > 0 { throw GoogleDriveFailure.changed }
                }
            }
            #expect(try await history.pendingCopies().isEmpty)
            #expect(await transport.sharedCopyRequests.isEmpty)
            return
        }
        switch try await session.copyFileToOtherBrowser(id: item.id, named: item.name, from: root, to: receiving, history: history, requireCurrentPanes: {}) {
        case .created("team_created_1", "Notes.txt", false):
            #expect(sample == .verified)
        case .needsReview(let review):
            #expect(sample == .needsReview && review.intent.folderID == "team_folder" && review.intent.sharedDriveID == "team_drive")
            #expect(try await history.pendingCopies().map(\.id) == [review.id])
            await transport.restoreSharedFolderReadback()
            let (cold, _, _, coldRoot) = try await Self.openGeneratedSharedDrive(transport)
            #expect(try await cold.verifyCopy(review, in: coldRoot, history: history) == nil)
            let child = try await cold.navigate(from: coldRoot, to: .child("team_folder"))
            guard case .created("team_created_1", "Notes.txt", false)? = try await cold.verifyCopy(review, in: child, history: history) else {
                Issue.record("The receiving Drive folder should settle the same reserved ID")
                return
            }
        default:
            Issue.record("Unexpected publication outcome")
        }
        #expect(try await history.pendingCopies().isEmpty)
        #expect(await transport.sharedCopyRequests == ["Notes.txt"])
        #expect(await transport.sharedCopyReadbacks == 1)
        #expect(await transport.bodyReads == 0)
    }

    private actor AccountTransport {
        private let initialExpiry: Int
        private let pages: Int
        private var scope = GoogleDriveDesktopPicker.scope
        private var reportedAccount = "generated-account"
        private var displayName = "Generated Work"
        private var emailAddress: String?
        private var accountNoteVersion = "7"
        private var privateCopyFile = false
        private var privateWorkspaceOffice: OfficePaneCase?
        private var changePrivateCopyBeforeCommit = false
        private var privateCopyChecksAfterBody = 0
        private let folderDownload: FolderDownloadCase?
        private var quota: [String: String] = ["usage": "1048576", "limit": "1073741824"]
        private var withdrawShare = false
        private var stillShared = true
        private var withdrawStar = false
        private var stillStarred = true
        private var starRemovalApplies: Bool?
        private(set) var starRemovalRequests = 0
        private var withdrawViewedDate = false
        private var showsViewedDate = true
        private var moveAfterSharedDriveList = false
        private var sharedTrash: SharedTrashCase?
        private(set) var sharedTrashReads = 0
        private var sharedRestore: SharedTrashRestoreCase?
        private var sharedRestoreParent = "team_drive"
        private var sharedRestored = false
        private var blockSharedRestoreReadback = false
        private var sharedRestoreReads = 0
        private(set) var sharedRestoreSubmissions = 0
        private var sharedDriveFolderParent = "team_drive"
        private var sharedDriveNoteParent = "team_drive"
        private var sharedNoteIsStarred = true
        private var sharedDriveDocumentParent = "team_drive"
        private var moveSharedDriveNoteAfterBody = false
        private var moveSharedDriveDocumentAfterExport = false
        private var corruptNextSharedDriveNote = false
        private var moveNoteAfterPicture = false
        private var exposesSharedTree = false
        private var teamSearchMatchParent = "team_deep"
        private var retainedSharedDriveVersion = true
        private var unretainOnRevisionRead = false
        private var sharedFolderWritesEnabled = false
        private var sharedFolderCreationAllowed = false
        private var withdrawSharedPermissionAfterReservation = false
        private var loseSharedFolderAcknowledgement = false
        private var wrongSharedFolderDrive = false
        private var createdSharedFolders: [String: [String: Any]] = [:]
        private var sharedRootFileWritesEnabled = false
        private var sharedFolderUploadEnabled = false
        private var sharedChildBatch = false
        private var sharedChildVersion = 1
        private var corruptSharedRootMedia = false
        private var sharedRenameEnabled = false
        private var sharedRenameDirectory = false
        private var withdrawSharedRenamePermission = false
        private var loseSharedRenameAcknowledgement = false
        private var misreportSharedRenameDrive = false
        private var sharedRenameName = "Notes.txt", sharedRenameVersion = 2
        private(set) var sharedRenameRequests: [String] = []
        private var sharedCopyEnabled = false, loseSharedCopyReply = false
        private var sharedCopyParent = "team_drive"
        private var sharedCopyBaselinesBeforeRefusal: Int?
        private var sharedCopiedFiles: Set<String> = []
        private(set) var sharedCopyRequests: [String] = []
        private(set) var sharedCopyReadbacks = 0
        private(set) var sharedRootUploads = 0
        static let sharedRootUploadData = Data([0, 0xFF, 0x80, 0x0D, 0x0A, 1])
        static let sharedDraftBytes = Data([0xEF, 0xBB, 0xBF]) + Data("Team café\r\nRevised.\r\n".utf8)
        private(set) var sharedFolderReservedIDs = 0
        private(set) var sharedFolderCreates = 0
        static let savedTeamNote = Data("An older team draft.\n".utf8)
        private(set) var revisionReads = 0
        private(set) var requests: [String] = []
        private(set) var listings = 0
        private(set) var searches = 0
        private(set) var bodyReads = 0
        private(set) var exportReads = 0
        private(set) var storageChecks = 0
        private var folderShortcutParent: String?
        private var fileShortcutMode: FileShortcutCase?
        private var fileShortcutTargetReads = 0
        private var changeShortcutAfterFirstRead = false
        private var moveShortcutTargetOnFinalRead = false
        private(set) var shortcutReads = 0
        private var collectionReveal: CollectionReveal?
        private(set) var collectionLocationReads = 0

        init(initialExpiry: Int = 120, pages: Int = 1, folderDownload: FolderDownloadCase? = nil) {
            self.folderDownload = folderDownload
            self.initialExpiry = initialExpiry
            self.pages = pages
        }

        func allowAccountScope() { scope = GoogleDriveAccountConsent.scope }
        func changeReturnedAccount() { reportedAccount = "different-generated-account" }
        func setDisplayName(_ name: String) { displayName = name }
        func setDisplayEmail(_ email: String) { emailAddress = email }
        func advanceAccountComparisonVersion() { accountNoteVersion = "8" }
        func exposeWorkspaceOffice(_ sample: OfficePaneCase) {
            privateWorkspaceOffice = sample
        }

        func exposePrivateCopyFile(changingBeforeCommit: Bool) {
            privateCopyFile = true
            changePrivateCopyBeforeCommit = changingBeforeCommit
        }
        func setQuota(usage: String, limit: String?, drive: String? = nil, trash: String? = nil) {
            quota = ["usage": usage]
            quota["limit"] = limit
            quota["usageInDrive"] = drive
            quota["usageInDriveTrash"] = trash
        }
        func setFolderShortcut(targetParent: String = "shortcut_parent", changesAfterFirstRead: Bool = false,
                               movesTargetOnFinalRead: Bool = false) {
            folderShortcutParent = targetParent
            changeShortcutAfterFirstRead = changesAfterFirstRead
            moveShortcutTargetOnFinalRead = movesTargetOnFinalRead
            shortcutReads = 0
        }
        func setFileShortcut(_ mode: FileShortcutCase) { fileShortcutMode = mode }
        func removeShareAfterReading() { withdrawShare = true }
        func configureCollectionReveal(_ sample: CollectionReveal) { collectionReveal = sample }
        func removeStarAfterReading() { withdrawStar = true }
        func removeViewedDateAfterReading() { withdrawViewedDate = true }
        func moveSharedDriveFolderAfterListing() { moveAfterSharedDriveList = true }
        func exposeSharedTrash(_ mode: SharedTrashCase) { sharedTrash = mode }
        func prepareSharedTrashRestore(_ mode: SharedTrashRestoreCase, nested: Bool) {
            sharedRestore = mode
            sharedRestoreParent = nested ? "team_folder" : "team_drive"
            blockSharedRestoreReadback = mode == .uncertainThenCold
        }
        func allowSharedTrashRestoreReadback() { blockSharedRestoreReadback = false }
        func changeSharedTrashRestoreFolderVersion() { sharedChildVersion += 1 }
        func moveSharedDriveNoteOnNextBodyRead() { moveSharedDriveNoteAfterBody = true }
        func clearSharedNoteStar() { sharedNoteIsStarred = false }
        func moveSharedDriveDocumentOnNextExport() { moveSharedDriveDocumentAfterExport = true }
        func corruptSharedDriveNoteOnNextBodyRead() { corruptNextSharedDriveNote = true }
        func unretainSharedDriveNoteVersionOnNextRead() { unretainOnRevisionRead = true }
        func restoreSharedDriveNoteVersionRetention() { retainedSharedDriveVersion = true }
        func moveEarlierSharedDriveNoteOnPictureRead() { moveNoteAfterPicture = true }
        func enableSharedDriveTree() { exposesSharedTree = true }
        func moveTeamSearchMatch() { teamSearchMatchParent = "elsewhere" }
        func restoreTeamSearchMatch() { teamSearchMatchParent = "team_deep" }
        func allowSharedFolderCreation() { sharedFolderWritesEnabled = true; sharedFolderCreationAllowed = true }
        func withdrawSharedFolderPermissionAfterReservation() { withdrawSharedPermissionAfterReservation = true }
        func loseSharedFolderAcknowledgementAndMisreportDrive() {
            loseSharedFolderAcknowledgement = true
            wrongSharedFolderDrive = true
        }
        func restoreSharedFolderReadback() { wrongSharedFolderDrive = false }
        func allowSharedRootUploads() { allowSharedFolderCreation(); sharedRootFileWritesEnabled = true }
        func allowSharedFolderUpload() { allowSharedRootUploads(); sharedFolderUploadEnabled = true }
        func allowSharedChildBatch() { allowSharedRootUploads(); sharedChildBatch = true }
        func advanceSharedChildVersion() { sharedChildVersion += 1 }
        func changeGeneratedSharedFolder(rename: Bool) {
            guard var folder = createdSharedFolders["team_created_1"], let version = (folder["version"] as? String).flatMap(Int.init)
            else { return }
            if rename { folder["name"] = "Renamed Externally" }
            folder["version"] = String(version + 1)
            createdSharedFolders["team_created_1"] = folder
        }
        func corruptSharedRootReadback() { corruptSharedRootMedia = true }
        func restoreSharedRootReadback() { corruptSharedRootMedia = false }
        func allowSharedDriveRenames(directory: Bool = false) {
            sharedRenameEnabled = true
            sharedRenameDirectory = directory
            if directory { sharedRenameName = "Project"; sharedRenameVersion = 1 }
        }
        func withdrawSharedRenamePermissionAtNextCheck() { withdrawSharedRenamePermission = true }
        func loseSharedRenameResponse() { loseSharedRenameAcknowledgement = true }
        func restoreSharedRenameReadback() { misreportSharedRenameDrive = false }
        func allowSharedDriveCopies(to parent: String = "team_drive") {
            sharedCopyEnabled = true
            sharedCopyParent = parent
        }
        func withdrawSharedCopyAfterNextBaseline() { sharedCopyBaselinesBeforeRefusal = 1 }
        func loseSharedCopyAcknowledgement() { loseSharedCopyReply = true }

        func declareStarRemoval(appliesChange: Bool) { starRemovalApplies = appliesChange }

        func send(_ request: URLRequest, limit: Int) throws -> Data {
            let url = try #require(request.url)
            if url.host == "oauth2.googleapis.com", url.path == "/token" {
                #expect(request.httpMethod == "POST")
                let form = try #require(request.httpBody.flatMap { String(data: $0, encoding: .utf8) })
                let renewal = form.contains("grant_type=refresh_token")
                if renewal {
                    try #require(form.contains("refresh_token=generated-refresh") && !form.contains("code_verifier="))
                }
                requests.append(renewal ? "refresh" : "token")
                let token = renewal ? "generated-renewed-account-token" : "generated-account-token"
                var payload: [String: Any] = ["access_token": token, "token_type": "Bearer",
                    "scope": scope, "expires_in": renewal ? 120 : initialExpiry]
                if !renewal { payload["refresh_token"] = "generated-refresh" }
                return try JSONSerialization.data(withJSONObject: payload)
            }
            let authorization = request.value(forHTTPHeaderField: "Authorization") ?? ""
            guard url.host == "www.googleapis.com",
                  ["Bearer generated-account-token", "Bearer generated-renewed-account-token"].contains(authorization)
            else { throw GoogleDriveFailure.authorizationRefused }
            if let mode = sharedRestore {
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                func field(_ name: String) -> String? { query.first { $0.name == name }?.value }
                func trashedItem(id: String = "team_old_blob", parent: String? = nil,
                                 explicitly: Bool = true) -> [String: Any] {
                    ["id": id, "name": "Earlier.txt", "mimeType": "text/plain", "size": "20",
                     "parents": [parent ?? sharedRestoreParent], "driveId": "team_drive", "version": sharedRestored ? "8" : "7",
                     "headRevisionId": "blob-original-revision", "trashed": !sharedRestored,
                     "explicitlyTrashed": !sharedRestored && explicitly, "capabilities": ["canUntrash": !sharedRestored]]
                }
                if url.path == "/drive/v3/files/team_old_blob" {
                    try #require(field("supportsAllDrives") == "true" && field("alt") == nil)
                    if request.httpMethod == "PATCH" {
                        try #require(field("fields") == "id,trashed" && limit == 4_096)
                        let requestBody = try #require(request.httpBody)
                        #expect(try JSONDecoder().decode([String: Bool].self, from: requestBody) == ["trashed": false])
                        sharedRestoreSubmissions += 1
                        sharedRestored = true
                        if mode == .uncertainThenCold { throw URLError(.timedOut) }
                        return Data(#"{"id":"team_old_blob","trashed":false}"#.utf8)
                    }
                    try #require(request.httpMethod == "GET" && request.httpBody == nil
                        && field("fields")?.contains("canUntrash") == true && limit == 32 << 10)
                    sharedRestoreReads += 1
                    var result = trashedItem()
                    if mode == .permissionLost, sharedRestoreReads > 1 { result["capabilities"] = ["canUntrash": false] }
                    if mode == .changedRow { result["name"] = "Different.txt" }
                    if sharedRestored && blockSharedRestoreReadback { result["driveId"] = "different_team" }
                    return try JSONSerialization.data(withJSONObject: result)
                }
                let trashFilter = sharedRestoreParent == "team_drive" ? "trashed = true" : "'team_folder' in parents and trashed = true"
                if url.path == "/drive/v3/files", let filter = field("q"), filter == trashFilter || filter.contains("name = 'Earlier.txt'") {
                    try #require(request.httpMethod == "GET" && request.httpBody == nil && field("driveId") == "team_drive"
                        && field("corpora") == "drive" && field("supportsAllDrives") == "true"
                        && field("includeItemsFromAllDrives") == "true" && field("alt") == nil)
                    if filter == trashFilter {
                        try #require(field("fields")?.contains("canUntrash") == true)
                        let entries = sharedRestored ? [] : [trashedItem(),
                            trashedItem(id: "inherited_old_blob", explicitly: false),
                            trashedItem(id: "outside_old_blob", parent: sharedRestoreParent == "team_drive" ? "team_folder" : "team_drive")]
                        return try JSONSerialization.data(withJSONObject: ["files": entries])
                    }
                    try #require(filter.contains("'\(sharedRestoreParent)' in parents") && filter.contains("trashed = false"))
                    var occupant = trashedItem(id: "name_occupant", explicitly: false)
                    occupant["trashed"] = false
                    return try JSONSerialization.data(withJSONObject: ["files": mode == .occupied ? [occupant] : []])
                }
            }
            if let applies = starRemovalApplies, request.httpMethod == "PATCH", url.path == "/drive/v3/files/starred_note" {
                let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                let body = try JSONDecoder().decode([String: Bool].self, from: try #require(request.httpBody))
                try #require(fields == [.init(name: "fields", value: "id,starred")]
                    && body == ["starred": false] && limit == 4_096)
                starRemovalRequests += 1
                if applies { stillStarred = false }
                throw GoogleDriveFailure.serviceUnavailable
            }
            let renamePath = sharedRenameDirectory ? "/drive/v3/files/team_folder" : "/drive/v3/files/team_note"
            if sharedRenameEnabled, request.httpMethod == "PATCH", url.path == renamePath {
                let query = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
                try #require(Set(query) == Set([.init(name: "supportsAllDrives", value: "true"),
                    .init(name: "fields", value: "id,name,version")]))
                let body = try JSONDecoder().decode([String: String].self, from: try #require(request.httpBody))
                let name = try #require(body["name"])
                try #require(body.count == 1)
                sharedRenameRequests.append(name)
                sharedRenameName = name
                sharedRenameVersion += 1
                if loseSharedRenameAcknowledgement {
                    loseSharedRenameAcknowledgement = false
                    misreportSharedRenameDrive = true
                    throw GoogleDriveFailure.authorizationRefused
                }
                return Data()
            }
            if sharedFolderWritesEnabled, let reply = try sharedFolderPublication(request, url: url) { return reply }
            guard (request.httpMethod ?? "GET") == "GET" else { throw GoogleDriveFailure.authorizationRefused }
            requests.append(url.path == "/drive/v3/files/root" ? "root" : "drive")
            if let folderDownload, let tree = try folderDownloadResponse(url, limit: limit, sample: folderDownload) { return tree }
            if let sharedDrive = try sharedDriveResponse(url, limit: limit) { return sharedDrive }
            let body = GoogleDrivePickerTests.body
            var item: [String: Any] = ["id": "account_note", "name": "Existing Note.txt", "mimeType": "text/plain", "version": "7",
                "isAppAuthorized": false, "trashed": false, "parents": ["account_root"], "size": String(body.count),
                "sha256Checksum": SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined(),
                "capabilities": ["canDownload": true]]
            if privateCopyFile {
                item["ownedByMe"] = true
                item["shared"] = false
            }
            if let workspace = privateWorkspaceOffice {
                item["name"] = "Workspace Draft"
                item["mimeType"] = switch workspace.format {
                case .word: "application/vnd.google-apps.document"
                case .excel: "application/vnd.google-apps.spreadsheet"
                case .powerPoint: "application/vnd.google-apps.presentation"
                case .pdf: "application/vnd.google-apps.drawing"
                }
                item["size"] = nil
                item["sha256Checksum"] = nil
                item["ownedByMe"] = workspace != .unowned
                item["shared"] = false
            }
            switch url.path {
            case "/drive/v3/about":
                let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first
                if fields == .init(name: "fields", value: "user(permissionId),storageQuota(usage,limit,usageInDrive,usageInDriveTrash)") {
                    storageChecks += 1
                    #expect(limit == 16 << 10 && request.httpBody == nil)
                    return try JSONSerialization.data(withJSONObject: ["user": ["permissionId": reportedAccount], "storageQuota": quota])
                }
                #expect(fields == .init(name: "fields", value: "user(permissionId,displayName,emailAddress),storageQuota(usage,limit)"))
                var user = ["permissionId": reportedAccount, "displayName": displayName]
                user["emailAddress"] = emailAddress
                return try JSONSerialization.data(withJSONObject: ["user": user, "storageQuota": quota])
            case "/drive/v3/files/root", "/drive/v3/files/account_root":
                return Data(#"{"id":"account_root","name":"My Drive","mimeType":"application/vnd.google-apps.folder","version":"4","ownedByMe":true,"trashed":false,"capabilities":{"canAddChildren":true}}"#.utf8)
            case "/drive/v3/files/folder_shortcut" where folderShortcutParent != nil:
                let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value ?? ""
                try #require(fields.contains("shortcutDetails(targetId,targetMimeType)") && fields.contains("parents,driveId"))
                try #require(request.value(forHTTPHeaderField: "X-Goog-Drive-Resource-Keys") == nil)
                shortcutReads += 1
                var row = folderShortcutRow
                if changeShortcutAfterFirstRead, shortcutReads > 1 { row["version"] = "3" }
                if moveShortcutTargetOnFinalRead, shortcutReads > 1 { folderShortcutParent = "outside_root" }
                return try JSONSerialization.data(withJSONObject: row)
            case "/drive/v3/files/file_shortcut" where fileShortcutMode != nil:
                let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "fields" })?.value
                try #require(fields?.contains("shortcutDetails(targetId,targetMimeType)") == true
                    && request.value(forHTTPHeaderField: "X-Goog-Drive-Resource-Keys") == nil)
                return try JSONSerialization.data(withJSONObject: fileShortcutRow)
            case "/drive/v3/files/shortcut_blob" where fileShortcutMode != nil:
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                try #require(query.first(where: { $0.name == "fields" })?.value?.contains("parents,driveId,ownedByMe") == true
                    && !query.contains(where: { $0.name == "alt" }) && request.value(forHTTPHeaderField: "X-Goog-Drive-Resource-Keys") == nil)
                fileShortcutTargetReads += 1
                return try JSONSerialization.data(withJSONObject: fileShortcutTarget)
            case "/drive/v3/files/shortcut_target", "/drive/v3/files/shortcut_parent", "/drive/v3/files/outside_root":
                return try JSONSerialization.data(withJSONObject: shortcutFolder(url.lastPathComponent))
            case "/drive/v3/files":
                listings += 1
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let scope = "'account_root' in parents and trashed = false"
                let predicate = query.first(where: { $0.name == "q" })?.value
                let token = query.first(where: { $0.name == "pageToken" })?.value
                if folderShortcutParent != nil, predicate == "'shortcut_target' in parents and trashed = false" {
                    return Data(#"{"files":[]}"#.utf8)
                }
                if folderShortcutParent != nil, predicate == "'shortcut_parent' in parents and trashed = false" {
                    return try JSONSerialization.data(withJSONObject: ["files": [shortcutFolder("shortcut_target")]])
                }
                if let mode = fileShortcutMode, predicate == "'shortcut_parent' in parents and trashed = false and name contains 'Target.txt'" {
                    var other = fileShortcutTarget
                    other["id"] = "same_name_other_id"
                    return try JSONSerialization.data(withJSONObject: ["files": mode == .missing ? [other] : [other, fileShortcutTarget]])
                }
                if let collectionReveal, predicate == "'shortcut_parent' in parents and trashed = false and name contains 'Existing Note.txt'" {
                    var found = item
                    found["id"] = collectionReveal == .recent ? "recent_note" : "starred_note"
                    found["parents"] = ["shortcut_parent"]
                    return try JSONSerialization.data(withJSONObject: ["files": collectionReveal == .missing ? [] : [found]])
                }
                if predicate == "'me' in owners and trashed = true" {
                    try #require(query.contains(.init(name: "corpora", value: "user")) &&
                        query.first { $0.name == "fields" }?.value?.contains("explicitlyTrashed") == true)
                    var owned: [String: Any] = ["id": "owned_trash", "name": "Old notes.txt", "mimeType": "text/plain",
                        "size": "14", "ownedByMe": true, "trashed": true, "explicitlyTrashed": true]
                    if token == "trash-page-2" {
                        owned["id"] = "owned_trash_folder"; owned["mimeType"] = "application/vnd.google-apps.folder"
                        return try JSONSerialization.data(withJSONObject: ["files": [owned]])
                    }
                    try #require(token == nil)
                    var indirect = owned, shared = owned, otherDrive = owned
                    indirect["id"] = "indirect_trash"; indirect["explicitlyTrashed"] = false
                    shared["id"] = "shared_trash"; shared["ownedByMe"] = false
                    otherDrive["id"] = "other_drive_trash"; otherDrive["driveId"] = "foreign_drive"
                    return try JSONSerialization.data(withJSONObject: ["files": [owned, indirect, shared, otherDrive],
                        "nextPageToken": "trash-page-2"])
                }
                if predicate == "sharedWithMe = true and trashed = false" {
                    try #require(query.contains(.init(name: "orderBy", value: "sharedWithMeTime desc,name_natural")))
                    var shared = sharedNote
                    var unrelated = shared
                    unrelated["id"] = "unproven_share"
                    unrelated["sharedWithMeTime"] = nil
                    if token == "shared-page-2" {
                        shared["id"] = "shared_folder"
                        shared["mimeType"] = "application/vnd.google-apps.folder"
                        return try JSONSerialization.data(withJSONObject: ["files": [shared]])
                    }
                    try #require(token == nil)
                    return try JSONSerialization.data(withJSONObject: ["files": [shared, unrelated], "nextPageToken": "shared-page-2"])
                }
                if predicate == "starred = true and trashed = false" {
                    try #require(query.contains(.init(name: "corpora", value: "user")) &&
                        query.first { $0.name == "fields" }?.value?.contains("driveId,starred") == true)
                    if token == "starred-page-2" { return Data(#"{"files":[]}"#.utf8) }
                    try #require(token == nil)
                    var wanted = item
                    wanted["id"] = "starred_note"; wanted["starred"] = true
                    var foreign = wanted, unstarred = wanted, trashed = wanted
                    foreign["id"] = "foreign_star"; foreign["driveId"] = "team_drive"
                    unstarred["id"] = "unstarred_note"; unstarred["starred"] = false
                    trashed["id"] = "starred_trash"; trashed["trashed"] = true
                    let entries = (stillStarred ? [wanted] : []) + [foreign, unstarred, trashed]
                    return try JSONSerialization.data(withJSONObject: ["files": entries,
                        "nextPageToken": "starred-page-2"])
                }
                if predicate == "trashed = false and mimeType != 'application/vnd.google-apps.folder' and viewedByMeTime > '1970-01-01T00:00:00Z'" {
                    try #require(query.contains(.init(name: "corpora", value: "user"))
                        && query.contains(.init(name: "orderBy", value: "viewedByMeTime desc,name_natural"))
                        && query.first { $0.name == "fields" }?.value?.contains("driveId,viewedByMeTime") == true)
                    if token == "recent-page-2" { return Data(#"{"files":[]}"#.utf8) }
                    try #require(token == nil)
                    let recent = recentNote(from: item)
                    var unviewed = recent, foreign = recent, folder = recent
                    unviewed["id"] = "unproven_recent"; unviewed["viewedByMeTime"] = nil
                    foreign["id"] = "foreign_recent"; foreign["driveId"] = "team_drive"
                    folder["id"] = "viewed_folder"; folder["mimeType"] = "application/vnd.google-apps.folder"
                    return try JSONSerialization.data(withJSONObject: ["files": [recent, unviewed, foreign, folder],
                        "nextPageToken": "recent-page-2"])
                }
                let searching = predicate == scope + #" and name contains 'Team\'s \\+'"#
                try #require(searching || predicate == scope)
                let number = token.flatMap { $0.hasPrefix("page-") ? Int($0.dropFirst(5)) : nil } ?? 1
                try #require((1...pages).contains(number))
                var outside = item
                outside["id"] = "outside_note"
                outside["parents"] = ["different_folder"]
                var rows = [item, outside]
                if folderShortcutParent != nil, predicate == scope {
                    try #require(query.first { $0.name == "fields" }?.value?.contains("shortcutDetails(targetId,targetMimeType)") == true)
                    rows.append(folderShortcutRow)
                }
                if fileShortcutMode != nil, predicate == scope { rows.append(fileShortcutRow) }
                if searching {
                    searches += 1
                    var match = item
                    match["id"] = "account_prefix"
                    match["name"] = #"Team's \+ Notes.txt"#
                    outside["name"] = match["name"]
                    rows = [match, item, outside]
                }
                var response: [String: Any] = ["files": rows]
                if number < pages { response["nextPageToken"] = "page-\(number + 1)" }
                return try JSONSerialization.data(withJSONObject: response)
            case "/drive/v3/files/account_note/export":
                let workspace = try #require(privateWorkspaceOffice)
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                try #require(query == [.init(name: "mimeType", value: workspace.format.mediaType)]
                    && limit == DropboxUploadSelection.maximumBytes)
                exportReads += 1
                if workspace == .changed { accountNoteVersion = "10" }
                var exported = GoogleDrivePickerTests.generatedOfficePackage(workspace.format)
                if workspace == .corrupt { exported[30 + "[Content_Types].xml".utf8.count] ^= 1 }
                return exported
            case "/drive/v3/files/account_note":
                if url.query == "alt=media" {
                    bodyReads += 1
                    try #require(limit == body.count)
                    return body
                }
                var live = item
                if changePrivateCopyBeforeCommit && bodyReads > 0 {
                    privateCopyChecksAfterBody += 1
                    if privateCopyChecksAfterBody == 3 { accountNoteVersion = "8" }
                }
                live["version"] = accountNoteVersion
                return try JSONSerialization.data(withJSONObject: live)
            case "/drive/v3/files/starred_note":
                if url.query == "alt=media" {
                    bodyReads += 1
                    if withdrawStar { stillStarred = false }
                    try #require(limit == body.count)
                    return body
                }
                let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value ?? ""
                try #require(fields.contains("starred") && fields.contains("driveId"))
                var live = item
                live["id"] = "starred_note"; live["starred"] = stillStarred
                live["webViewLink"] = "https://drive.google.com/file/d/starred_note/view"
                if fields.contains("parents,ownedByMe"), let collectionReveal {
                    collectionLocationReads += 1
                    live["ownedByMe"] = true
                    let outside = collectionReveal == .outside || collectionReveal == .moved && collectionLocationReads > 1
                    live["parents"] = [outside ? "outside_root" : "shortcut_parent"]
                }
                return try JSONSerialization.data(withJSONObject: live)
            case "/drive/v3/files/recent_note":
                if url.query == "alt=media" {
                    bodyReads += 1
                    if withdrawViewedDate { showsViewedDate = false }
                    try #require(limit == body.count)
                    return body
                }
                let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value ?? ""
                try #require(fields.contains("driveId,viewedByMeTime"))
                var live = recentNote(from: item)
                if fields.contains("parents,ownedByMe"), collectionReveal == .recent {
                    collectionLocationReads += 1
                    live["ownedByMe"] = true
                    live["parents"] = ["shortcut_parent"]
                }
                return try JSONSerialization.data(withJSONObject: live)
            case "/drive/v3/files/shared_note":
                if url.query == "alt=media" {
                    bodyReads += 1
                    try #require(limit == body.count)
                    if withdrawShare { stillShared = false }
                    return body
                }
                let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first
                try #require(fields?.value?.contains("sharedWithMeTime") == true)
                return try JSONSerialization.data(withJSONObject: sharedNote)
            default: throw GoogleDriveFailure.serviceUnavailable
            }
        }

        private func recentNote(from row: [String: Any]) -> [String: Any] {
            var result = row
            result["id"] = "recent_note"
            result["viewedByMeTime"] = showsViewedDate ? "2026-11-24T12:00:00Z" : nil
            return result
        }

        private var folderShortcutRow: [String: Any] {
            ["id": "folder_shortcut", "name": "Project shortcut", "mimeType": "application/vnd.google-apps.shortcut",
             "version": "2", "trashed": false, "parents": ["account_root"],
             "shortcutDetails": ["targetId": "shortcut_target", "targetMimeType": "application/vnd.google-apps.folder"]]
        }

        private var fileShortcutRow: [String: Any] {
            ["id": "file_shortcut", "name": "Generated Shortcut", "mimeType": "application/vnd.google-apps.shortcut",
             "version": "2", "trashed": false, "parents": ["account_root"],
             "shortcutDetails": ["targetId": "shortcut_blob", "targetMimeType": "text/plain"]]
        }

        private var fileShortcutTarget: [String: Any] {
            ["id": "shortcut_blob", "name": "Target.txt", "mimeType": "text/plain", "size": "12",
             "version": fileShortcutMode == .changed && fileShortcutTargetReads > 1 ? "4" : "3",
             "trashed": false, "ownedByMe": true,
             "parents": [fileShortcutMode == .outside ? "outside_root" : "shortcut_parent"]]
        }

        private func shortcutFolder(_ id: String) -> [String: Any] {
            var value: [String: Any] = ["id": id, "name": id == "shortcut_target" ? "Shortcut Target" : id == "shortcut_parent" ? "Projects" : "Other Root",
                "mimeType": "application/vnd.google-apps.folder", "version": "1", "trashed": false]
            if id == "shortcut_target" { value["parents"] = folderShortcutParent.map { [$0] } }
            if id == "shortcut_parent" { value["parents"] = ["account_root"] }
            return value
        }

        private func sharedFolderPublication(_ request: URLRequest, url: URL) throws -> Data? {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func value(_ key: String) -> String? { query.first { $0.name == key }?.value }
            if url.path == "/drive/v3/files/generateIds" {
                try #require(request.httpMethod == "GET" && value("count") == "1" && value("space") == "drive")
                sharedFolderReservedIDs += 1
                if withdrawSharedPermissionAfterReservation {
                    withdrawSharedPermissionAfterReservation = false
                    sharedFolderCreationAllowed = false
                }
                return try JSONSerialization.data(withJSONObject: ["ids": ["team_created_\(sharedFolderReservedIDs)"], "space": "drive"])
            }
            if sharedCopyEnabled, url.path == "/drive/v3/files/team_note/copy", request.httpMethod == "POST" {
                try #require(query.count == 4 && value("supportsAllDrives") == "true" && value("copyComments") == "false"
                    && value("ignoreDefaultVisibility") == "true" && value("fields") == "id")
                let body = try #require(request.httpBody)
                var item = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
                let id = try #require(item["id"] as? String), name = try #require(item["name"] as? String)
                let marker = (item["appProperties"] as? [String: String])?["traverseDraftCopy"]
                try #require(item.count == 4 && id == "team_created_\(sharedFolderReservedIDs)" && createdSharedFolders[id] == nil)
                try #require(item["parents"] as? [String] == [sharedCopyParent] && marker.flatMap(UUID.init(uuidString:)) != nil)
                item["name"] = name
                item["mimeType"] = "text/plain"
                item["driveId"] = "team_drive"
                item["trashed"] = false
                item["version"] = "1"
                item["size"] = String(GoogleDrivePickerTests.sharedDriveBody.count)
                item["capabilities"] = ["canDownload": true]
                createdSharedFolders[id] = item
                sharedCopiedFiles.insert(id)
                sharedCopyRequests.append(name)
                if loseSharedCopyReply {
                    loseSharedCopyReply = false
                    wrongSharedFolderDrive = true
                    throw GoogleDriveFailure.serviceUnavailable
                }
                return try JSONSerialization.data(withJSONObject: ["id": id])
            }
            if url.path == "/drive/v3/files", request.httpMethod == "POST" {
                try #require(sharedFolderCreationAllowed && value("supportsAllDrives") == "true")
                let body = try #require(request.httpBody)
                var item = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
                let id = try #require(item["id"] as? String)
                let marker = (item["appProperties"] as? [String: String])?["traverseDraftCopy"]
                try #require(id == "team_created_\(sharedFolderReservedIDs)" && createdSharedFolders[id] == nil)
                let parent = sharedFolderUploadEnabled ? "team_drive" : "team_folder"
                try #require(item["parents"] as? [String] == [parent] && item["mimeType"] as? String == "application/vnd.google-apps.folder")
                try #require(marker.flatMap(UUID.init(uuidString:)) != nil)
                item["driveId"] = "team_drive"; item["trashed"] = false; item["version"] = "1"
                item["capabilities"] = ["canListChildren": true, "canAddChildren": true]
                createdSharedFolders[id] = item
                sharedFolderCreates += 1
                if loseSharedFolderAcknowledgement {
                    loseSharedFolderAcknowledgement = false
                    throw GoogleDriveFailure.serviceUnavailable
                }
                return try JSONSerialization.data(withJSONObject: ["id": id])
            }
            if url.path == "/upload/drive/v3/files", request.httpMethod == "POST" {
                try #require(sharedRootFileWritesEnabled && sharedFolderCreationAllowed && value("supportsAllDrives") == "true"
                    && value("useContentAsIndexableText") == "false")
                let text = request.httpBody?.range(of: Data("\r\nContent-Type: text/plain; charset=UTF-8\r\n".utf8)) != nil
                let namedDraft = request.httpBody?.range(of: Data("Revised Team Notes.txt".utf8)) != nil
                let contents = text ? (namedDraft ? Self.sharedDraftBytes : Data()) : Self.sharedRootUploadData
                var item = try GoogleDrivePickerTests.multipartMetadata(request, expecting: contents)
                let id = try #require(item["id"] as? String)
                let marker = (item["appProperties"] as? [String: String])?["traverseDraftCopy"]
                try #require(id == "team_created_\(sharedFolderReservedIDs)" && createdSharedFolders[id] == nil)
                let parent = if sharedFolderUploadEnabled { "team_created_1" }
                    else { sharedChildBatch || item["name"] as? String == "Nested Data.bin" ? "team_folder" : "team_drive" }
                try #require(item["parents"] as? [String] == [parent] && item["mimeType"] as? String == (text ? "text/plain" : "application/octet-stream")
                    && marker.flatMap(UUID.init(uuidString:)) != nil)
                item["driveId"] = "team_drive"; item["trashed"] = false; item["version"] = "1"
                item["size"] = String(contents.count)
                item["capabilities"] = ["canDownload": true]
                createdSharedFolders[id] = item
                sharedRootUploads += 1
                if sharedFolderUploadEnabled { changeGeneratedSharedFolder(rename: false) }
                if sharedChildBatch { advanceSharedChildVersion() }
                return try JSONSerialization.data(withJSONObject: ["id": id])
            }
            if url.path.hasPrefix("/drive/v3/files/team_created_"), var item = createdSharedFolders[url.lastPathComponent] {
                try #require(request.httpMethod == "GET" && value("supportsAllDrives") == "true")
                if value("alt") == "media" {
                    if sharedCopiedFiles.contains(url.lastPathComponent) {
                        sharedCopyReadbacks += 1
                        return GoogleDrivePickerTests.sharedDriveBody
                    }
                    bodyReads += 1
                    if item["mimeType"] as? String == "text/plain" {
                        let body = item["name"] as? String == "Revised Team Notes.txt" ? Self.sharedDraftBytes : Data()
                        return corruptSharedRootMedia ? Data(repeating: 1, count: max(body.count, 1)) : body
                    }
                    try #require(item["mimeType"] as? String == "application/octet-stream")
                    return corruptSharedRootMedia ? Data(repeating: 0xC7, count: Self.sharedRootUploadData.count) : Self.sharedRootUploadData
                }
                try #require(value("alt") == nil)
                if wrongSharedFolderDrive { item["driveId"] = "foreign_drive" }
                return try JSONSerialization.data(withJSONObject: item)
            }
            return nil
        }

        private func folderDownloadResponse(_ url: URL, limit: Int, sample: FolderDownloadCase) throws -> Data? {
            let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func value(_ name: String) -> String? { fields.first { $0.name == name }?.value }
            let root = sample.isShared ? "team_drive" : "account_root"
            let body = GoogleDrivePickerTests.body
            func row(_ id: String, _ name: String, parent: String, folder: Bool) -> [String: Any] {
                var row: [String: Any] = ["id": id, "name": name,
                    "mimeType": folder ? "application/vnd.google-apps.folder" : "text/plain",
                    "parents": [parent], "trashed": false, "version": "1",
                    "capabilities": folder ? ["canListChildren": true] : ["canDownload": true]]
                if sample.isShared { row["driveId"] = root }
                if !folder {
                    row["size"] = String(body.count)
                    row["sha256Checksum"] = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
                    if sample == .nativeDocument { row["mimeType"] = "application/vnd.google-apps.document" }
                    if sample == .versionChangesAfterMedia && bodyReads > 0 { row["version"] = "2" }
                }
                return row
            }
            let selected = row("download_root", "Checked Folder", parent: root, folder: true)
            let nested = row("download_child", "Nested", parent: "download_root", folder: true)
            let file = row("download_value", "Data.txt", parent: "download_child", folder: false)
            if url.path == "/drive/v3/files/download_value", value("alt") == "media" {
                try #require(limit == body.count && value("supportsAllDrives") == (sample.isShared ? "true" : nil))
                bodyReads += 1
                return body
            }
            switch url.path {
            case "/drive/v3/files/download_root": return try JSONSerialization.data(withJSONObject: selected)
            case "/drive/v3/files/download_child": return try JSONSerialization.data(withJSONObject: nested)
            case "/drive/v3/files/download_value": return try JSONSerialization.data(withJSONObject: file)
            case "/drive/v3/files":
                let q = value("q")
                if q == "'\(root)' in parents and trashed = false" {
                    return try JSONSerialization.data(withJSONObject: ["files": [selected]])
                }
                if q == "'download_root' in parents and trashed = false" {
                    return try JSONSerialization.data(withJSONObject: ["files": [nested]])
                }
                if q == "'download_child' in parents and trashed = false" {
                    return try JSONSerialization.data(withJSONObject: ["files": [file], "incompleteSearch": sample == .incomplete])
                }
                return nil
            default: return nil
            }
        }

        private func sharedDriveResponse(_ url: URL, limit: Int) throws -> Data? {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func value(_ key: String) -> String? { query.first { $0.name == key }?.value }
            let drive: [String: Any] = ["id": "team_drive", "name": "Team Drive", "hidden": false,
                "capabilities": ["canListChildren": true,
                    "canAddChildren": sharedRootFileWritesEnabled && sharedFolderCreationAllowed && sharedCopyParent == "team_drive",
                    "canDownload": sharedRootFileWritesEnabled]]
            var folder: [String: Any] = ["id": "team_folder", "name": "Project", "mimeType": "application/vnd.google-apps.folder",
                "driveId": "team_drive", "parents": [sharedDriveFolderParent], "trashed": false, "version": String(sharedChildVersion),
                "webViewLink": "https://drive.google.com/drive/folders/team_folder?authuser=1",
                "capabilities": ["canListChildren": true, "canAddChildren": sharedFolderCreationAllowed]]
            if sharedRenameDirectory {
                folder["name"] = sharedRenameName
                folder["version"] = String(sharedRenameVersion)
                folder["capabilities"] = ["canListChildren": true, "canAddChildren": sharedFolderCreationAllowed, "canRename": true]
            }
            let deepFolder: [String: Any] = ["id": "team_deep", "name": "Deep", "mimeType": "application/vnd.google-apps.folder",
                "driveId": "team_drive", "parents": ["team_folder"], "trashed": false, "version": "3",
                "capabilities": ["canListChildren": true]]
            let deepFile: [String: Any] = ["id": "team_deep_note", "name": "Notes Deep.txt", "mimeType": "text/plain",
                "driveId": "team_drive", "parents": [teamSearchMatchParent], "trashed": false, "version": "1", "size": "0"]
            let content = GoogleDrivePickerTests.sharedDriveBody
            let digest = SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
            var note: [String: Any] = ["id": "team_note", "name": sharedRenameDirectory ? "Notes.txt" : sharedRenameName, "mimeType": "text/plain",
                "driveId": "team_drive", "parents": ["team_drive"], "trashed": false, "size": String(content.count),
                "version": sharedRenameDirectory ? "2" : String(sharedRenameVersion),
                "headRevisionId": "team_current",
                "webViewLink": "https://drive.google.com/file/d/team_note/view?authuser=1&resourcekey=shared-key#discard",
                "starred": sharedNoteIsStarred, "sha256Checksum": digest, "capabilities": ["canDownload": true, "canCopy": true, "canReadRevisions": true]]
            if sharedRenameEnabled && !sharedRenameDirectory {
                var capabilities = note["capabilities"] as? [String: Bool] ?? [:]
                capabilities["canRename"] = true
                note["capabilities"] = capabilities
            }
            let png = try #require(Data(base64Encoded: GoogleDrivePickerTests.previewPNG))
            let picture: [String: Any] = ["id": "team_image", "name": "Picture.png", "mimeType": "image/png", "driveId": "team_drive",
                "parents": ["team_drive"], "trashed": false, "size": String(png.count), "version": "3",
                "sha256Checksum": SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined(), "capabilities": ["canDownload": true]]
            let document: [String: Any] = ["id": "team_doc", "name": "Team Guide", "mimeType": "application/vnd.google-apps.document",
                "driveId": "team_drive", "parents": [sharedDriveDocumentParent], "trashed": false, "version": "4", "capabilities": ["canDownload": true]]
            let sheet: [String: Any] = ["id": "team_sheet", "name": "Team Sheet", "mimeType": "application/vnd.google-apps.spreadsheet",
                "driveId": "team_drive", "parents": ["team_drive"], "trashed": false, "version": "5", "capabilities": ["canDownload": true]]
            switch url.path {
            case "/drive/v3/files/team_doc/comments":
                try #require(value("includeDeleted") == "false" && value("pageSize") == "24" && value("alt") == nil
                    && value("supportsAllDrives") == nil && value("fields") == GoogleDriveCommentReport.fields && limit == 64 << 10)
                return Data(#"{"kind":"drive#commentList","comments":[{"id":"one","content":"Generated Shared Drive comment.","resolved":true}]}"#.utf8)
            case "/drive/v3/files/team_note/permissions":
                try #require(value("supportsAllDrives") == "true" && value("useDomainAdminAccess") == nil
                    && value("includePermissionsForView") == "published" && value("pageSize") == "24"
                    && value("fields")?.contains("permissionDetails(inherited)") == true && limit == 32 << 10)
                return Data(#"{"permissions":[{"id":"one_grant","type":"group","role":"fileOrganizer","displayName":"Generated Editors","permissionDetails":[{"inherited":true}]}]}"#.utf8)
            case "/drive/v3/drives":
                try #require(value("q") == "hidden = false" && value("useDomainAdminAccess") == "false")
                try #require(value("fields")?.contains("canListChildren") == true)
                if value("pageToken") == "team-page-2" {
                    return try JSONSerialization.data(withJSONObject: ["drives": [["id": "restricted_drive", "name": "Restricted",
                        "hidden": false, "capabilities": ["canListChildren": false]]]])
                }
                try #require(value("pageToken") == nil)
                return try JSONSerialization.data(withJSONObject: ["drives": [drive], "nextPageToken": "team-page-2"])
            case "/drive/v3/drives/team_drive":
                try #require(value("useDomainAdminAccess") == "false")
                if sharedTrash == .lostMembership, sharedTrashReads != 0 {
                    var denied = drive
                    denied["capabilities"] = ["canListChildren": false]
                    return try JSONSerialization.data(withJSONObject: denied)
                }
                return try JSONSerialization.data(withJSONObject: drive)
            case "/drive/v3/files" where value("q") == "'team_folder' in parents and trashed = true":
                try #require(value("driveId") == "team_drive" && value("corpora") == "drive" && value("pageToken") == nil)
                return Data(#"{"files":[]}"#.utf8)
            case "/drive/v3/files" where value("q") == "trashed = true":
                let mode = try #require(sharedTrash)
                try #require(value("driveId") == "team_drive" && value("corpora") == "drive"
                    && value("supportsAllDrives") == "true" && value("includeItemsFromAllDrives") == "true"
                    && value("spaces") == "drive" && value("pageSize") == "24" && value("alt") == nil
                    && value("fields") == "nextPageToken,incompleteSearch,files(id,name,mimeType,size,driveId,trashed,explicitlyTrashed,trashedTime,parents,version,headRevisionId,capabilities(canUntrash))")
                sharedTrashReads += 1
                let number = sharedTrashReads
                try #require(value("pageToken") == (number == 1 ? nil : "page-\(number - 1)"))
                let response: [String: Any]
                if mode == .bounded || mode == .duplicatePage {
                    response = ["files": [["id": "trashed_\(mode == .duplicatePage ? 1 : number)", "name": "Item \(number)",
                        "mimeType": "text/plain", "trashed": true, "driveId": "team_drive"]], "nextPageToken": "page-\(number)"]
                } else {
                    let valid: [[String: Any]] = [
                        ["id": "old_text", "name": "Generated old.txt", "mimeType": "text/plain", "size": "10", "trashed": true,
                         "driveId": "team_drive", "explicitlyTrashed": true, "trashedTime": "2026-11-26T09:00:00Z"],
                        ["id": "old_folder", "name": "Old Folder", "mimeType": "application/vnd.google-apps.folder",
                         "trashed": true, "driveId": "team_drive", "explicitlyTrashed": false],
                    ]
                    let extra: [[String: Any]] = mode == .foreignRows ? [
                        ["id": "foreign", "name": "Foreign item", "mimeType": "text/plain", "trashed": true, "driveId": "other_drive"],
                        ["id": "live_row", "name": "Live item", "mimeType": "text/plain", "trashed": false, "driveId": "team_drive"],
                    ] : []
                    response = ["files": valid + extra]
                }
                return try JSONSerialization.data(withJSONObject: response)
            case "/drive/v3/files/team_folder":
                try #require(value("supportsAllDrives") == "true" && value("fields")?.contains("version") == true)
                if sharedRenameDirectory {
                    if withdrawSharedRenamePermission, value("fields")?.contains("canRename") == true {
                        withdrawSharedRenamePermission = false
                        folder["capabilities"] = ["canListChildren": true, "canRename": false]
                    }
                    if misreportSharedRenameDrive { folder["driveId"] = "other_drive" }
                }
                return try JSONSerialization.data(withJSONObject: folder)
            case "/drive/v3/files/team_deep", "/drive/v3/files/team_deep_note":
                try #require(value("supportsAllDrives") == "true" && value("alt") == nil)
                return try JSONSerialization.data(withJSONObject: url.lastPathComponent == "team_deep" ? deepFolder : deepFile)
            case "/drive/v3/files/team_doc", "/drive/v3/files/team_sheet":
                try #require(value("supportsAllDrives") == "true" && value("fields")?.contains("version") == true && value("alt") == nil)
                var checked = url.lastPathComponent == "team_doc" ? document : sheet
                if value("fields")?.contains("createdTime") == true {
                    checked["sha256Checksum"] = String(repeating: "a", count: 64)
                }
                return try JSONSerialization.data(withJSONObject: checked)
            case "/drive/v3/files/team_doc/export", "/drive/v3/files/team_sheet/export":
                try #require(query.count == 1)
                let isDocument = url.deletingLastPathComponent().lastPathComponent == "team_doc"
                exportReads += 1
                if isDocument, moveSharedDriveDocumentAfterExport { sharedDriveDocumentParent = "team_folder" }
                switch (isDocument, value("mimeType")) {
                case (true, "text/markdown"), (false, "text/csv"):
                    try #require(limit == GoogleDriveSession.maximumTextBytes)
                    return isDocument ? GoogleDrivePickerTests.sharedWorkspaceMarkdown : GoogleDrivePickerTests.sharedWorkspaceCSV
                case (true, "application/pdf"):
                    try #require(limit == GoogleDriveSession.maximumWorkspaceExportBytes)
                    return try GoogleDrivePickerTests.generatedWorkspacePDF()
                case (true, "application/vnd.openxmlformats-officedocument.wordprocessingml.document"):
                    try #require(limit == GoogleDriveSession.maximumWorkspaceExportBytes)
                    return GoogleDrivePickerTests.generatedOfficePackage(.word)
                default: throw GoogleDriveFailure.unsupportedItem
                }
            case "/drive/v3/files/team_image":
                try #require(value("supportsAllDrives") == "true")
                if value("alt") == "media" {
                    try #require(value("fields") == nil && limit == png.count)
                    bodyReads += 1
                    if moveNoteAfterPicture { sharedDriveNoteParent = "team_folder" }
                    return png
                }
                let fields = value("fields") ?? ""
                try #require(value("alt") == nil && (fields.contains("sha256Checksum") || fields.contains("webViewLink")))
                var checked = picture
                checked["webViewLink"] = "https://drive.google.com/file/d/other_ID/view"
                if fields.contains("createdTime") { checked["sha256Checksum"] = String(repeating: "g", count: 64) }
                if fields.contains("imageMediaMetadata") {
                    try #require(fields.contains("imageMediaMetadata(width,height,rotation,cameraMake,cameraModel)")
                        && !fields.contains("latitude") && !fields.contains("longitude"))
                    checked["imageMediaMetadata"] = ["width": 1920, "height": 1080, "rotation": 1,
                                                       "cameraMake": "Example", "cameraModel": "Bad\u{202E}model"]
                }
                return try JSONSerialization.data(withJSONObject: checked)
            case "/drive/v3/files/team_note/revisions", "/drive/v3/files/team_note/revisions/team_saved":
                try #require(value("supportsAllDrives") == nil)
                let saved = Self.savedTeamNote
                let checksum = Insecure.MD5.hash(data: saved).map { String(format: "%02x", $0) }.joined()
                let metadata: [String: Any] = ["id": "team_saved", "mimeType": "text/plain",
                    "keepForever": retainedSharedDriveVersion, "size": String(saved.count), "md5Checksum": checksum]
                if url.lastPathComponent == "revisions" {
                    try #require(value("pageSize") == "24" && value("fields")?.contains("md5Checksum") == true)
                    return try JSONSerialization.data(withJSONObject: ["revisions": [
                        ["id": "team_expiring"], metadata, ["id": "team_current"],
                    ], "nextPageToken": "team-revisions-next"])
                }
                if value("alt") == "media" {
                    try #require(query.count == 1 && limit == saved.count && retainedSharedDriveVersion)
                    revisionReads += 1
                    if unretainOnRevisionRead { retainedSharedDriveVersion = false; unretainOnRevisionRead = false }
                    return saved
                }
                try #require(value("fields")?.contains("keepForever") == true)
                return try JSONSerialization.data(withJSONObject: metadata)
            case "/drive/v3/files/team_note":
                try #require(value("supportsAllDrives") == "true")
                if value("alt") == "media" {
                    try #require(value("fields") == nil && limit == content.count)
                    bodyReads += 1
                    if moveSharedDriveNoteAfterBody { sharedDriveNoteParent = "team_folder" }
                    if corruptNextSharedDriveNote {
                        corruptNextSharedDriveNote = false
                        return Data(repeating: 0xA3, count: content.count)
                    }
                    return content
                }
                try #require(value("alt") == nil && value("fields")?.contains("version") == true)
                var checked = note
                checked["parents"] = [sharedDriveNoteParent]
                checked["createdTime"] = "2026-11-23T19:00:00Z"
                if sharedRenameEnabled && !sharedRenameDirectory, withdrawSharedRenamePermission, value("fields")?.contains("canRename") == true {
                    withdrawSharedRenamePermission = false
                    checked["capabilities"] = ["canRename": false]
                }
                if let baselines = sharedCopyBaselinesBeforeRefusal, value("fields")?.contains("canCopy") == true {
                    if baselines == 0 {
                        sharedCopyBaselinesBeforeRefusal = nil
                        checked["capabilities"] = ["canDownload": true, "canCopy": false]
                    } else { sharedCopyBaselinesBeforeRefusal = baselines - 1 }
                }
                if misreportSharedRenameDrive && !sharedRenameDirectory { checked["driveId"] = "other_drive" }
                return try JSONSerialization.data(withJSONObject: checked)
            case "/drive/v3/files" where value("corpora") == "drive":
                try #require(value("driveId") == "team_drive" && value("includeItemsFromAllDrives") == "true"
                    && value("supportsAllDrives") == "true" && value("alt") == nil)
                let predicate = value("q")
                let starred = " and starred = true"
                let rootPredicate = "'team_drive' in parents and trashed = false"
                if predicate == rootPredicate + starred || predicate == rootPredicate + " and name contains 'No'" + starred {
                    try #require(value("fields")?.contains(",starred") == true)
                    if value("pageToken") == "team-stars-next" || !sharedNoteIsStarred { return Data(#"{"files":[]}"#.utf8) }
                    try #require(value("pageToken") == nil)
                    var wrongDrive = note
                    wrongDrive["id"] = "other_drive_star"; wrongDrive["driveId"] = "other_drive"
                    return try JSONSerialization.data(withJSONObject: ["files": [note, picture, wrongDrive],
                                                                        "nextPageToken": "team-stars-next"])
                }
                if sharedFolderUploadEnabled, let predicate {
                    let root = "'team_drive' in parents and trashed = false"
                    let created = "'team_created_1' in parents and trashed = false"
                    if predicate == root + " and name = 'Generated Folder'" {
                        return Data(#"{"files":[]}"#.utf8)
                    }
                    if predicate.hasPrefix(created) {
                        let files = createdSharedFolders.values.filter { $0["parents"] as? [String] == ["team_created_1"] }
                        let matches = if predicate == created { files } else {
                            files.filter { file in
                                (file["name"] as? String).map { predicate == created + " and name = '\($0)'" } == true
                            }
                        }
                        return try JSONSerialization.data(withJSONObject: ["files": matches])
                    }
                    if predicate == root, let folder = createdSharedFolders["team_created_1"] {
                        return try JSONSerialization.data(withJSONObject: ["files": [folder]])
                    }
                }
                if sharedRenameEnabled,
                   predicate?.hasPrefix("'team_drive' in parents and trashed = false and name = ") == true {
                    let occupied = predicate?.hasSuffix("'Picture.png'") == true
                    return try JSONSerialization.data(withJSONObject: ["files": occupied ? [picture] : []])
                }
                if sharedRootFileWritesEnabled,
                   predicate?.hasPrefix("'team_drive' in parents and trashed = false and name = ") == true {
                    if predicate?.hasSuffix("'Occupied.bin'") == true {
                        var occupied = note
                        occupied["name"] = "Occupied.bin"
                        return try JSONSerialization.data(withJSONObject: ["files": [occupied]])
                    }
                    let generated = ["Generated Data.bin", "For Review.bin", "New Team Text.txt", "Revised Team Notes.txt",
                                     "Native Held.txt", "Native Copy.txt", "Native Pending.txt"]
                    try #require(generated.contains { predicate?.hasSuffix("'\($0)'") == true })
                    return Data(#"{"files":[]}"#.utf8)
                }
                if sharedFolderWritesEnabled,
                   predicate?.hasPrefix("'team_folder' in parents and trashed = false and name = ") == true {
                    if sharedCopyEnabled && sharedCopyParent == "team_folder" && predicate?.hasSuffix("'Notes.txt'") == true {
                        return Data(#"{"files":[]}"#.utf8)
                    }
                    if sharedChildBatch, let predicate {
                        let names = ["First.bin", "Second.bin", "Third.bin"]
                        try #require(names.contains { predicate.hasSuffix("'\($0)'") })
                        let files = createdSharedFolders.values.filter { file in
                            (file["name"] as? String).map { predicate.hasSuffix("'\($0)'") } == true
                        }
                        return try JSONSerialization.data(withJSONObject: ["files": Array(files)])
                    }
                    if predicate?.hasSuffix("'Unreported Vacancy'") == true { return Data(#"{}"#.utf8) }
                    if predicate?.hasSuffix("'Occupied'") == true {
                        return try JSONSerialization.data(withJSONObject: ["files": [["id": "team_occupied", "driveId": "team_drive",
                            "name": "Occupied", "mimeType": "application/vnd.google-apps.folder", "parents": ["team_folder"],
                            "trashed": false, "version": "1"]]])
                    }
                    try #require(predicate == "'team_folder' in parents and trashed = false and name = 'Team\\'s New Folder'"
                                 || predicate?.hasSuffix("'Held'") == true || predicate?.hasSuffix("'Recover'") == true
                                 || predicate?.hasSuffix("'For Local Review'") == true
                                 || predicate?.hasSuffix("'Nested Data.bin'") == true)
                    return Data(#"{"files":[]}"#.utf8)
                }
                let term = " and (mimeType = 'application/vnd.google-apps.folder' or (name contains 'No'))"
                if predicate == "'team_drive' in parents and trashed = false" + term {
                    var outside = note
                    outside["driveId"] = "other_drive"; outside["id"] = "other_drive_note"
                    return try JSONSerialization.data(withJSONObject: ["files": [note, folder, outside]])
                }
                if predicate == "'team_folder' in parents and trashed = false" + term {
                    return try JSONSerialization.data(withJSONObject: ["files": [deepFolder]])
                }
                if predicate == "'team_deep' in parents and trashed = false" + term
                    || predicate == "'team_deep' in parents and trashed = false and name contains 'Notes Deep.txt'" {
                    return try JSONSerialization.data(withJSONObject: ["files": [deepFile]])
                }
                if predicate == "'team_folder' in parents and trashed = false" {
                    if moveAfterSharedDriveList { sharedDriveFolderParent = "other_folder" }
                    return try JSONSerialization.data(withJSONObject: ["files": exposesSharedTree ? [deepFolder] : []])
                }
                var otherDrive = note, descendant = note
                otherDrive["id"] = "outside_drive_note"; otherDrive["driveId"] = "other_drive"
                descendant["id"] = "wrong_parent_note"; descendant["parents"] = ["team_folder"]
                if value("q") == "'team_drive' in parents and trashed = false and name contains 'No'" {
                    if value("pageToken") == "team-name-next" { return Data(#"{"files":[]}"#.utf8) }
                    try #require(value("pageToken") == nil)
                    return try JSONSerialization.data(withJSONObject: ["files": [note, picture, otherDrive, descendant],
                                                                        "nextPageToken": "team-name-next"])
                }
                try #require(value("q") == "'team_drive' in parents and trashed = false" && value("pageToken") == nil)
                return try JSONSerialization.data(withJSONObject: ["files": [folder, note, picture, document, sheet, otherDrive, descendant]])
            default: return nil
            }
        }

        private var sharedNote: [String: Any] {
            var row: [String: Any] = ["id": "shared_note", "name": "Shared Note.txt", "mimeType": "text/plain",
                "version": "2", "ownedByMe": false, "trashed": false, "size": String(GoogleDrivePickerTests.body.count),
                "webViewLink": "https://drive.google.com/file/d/shared_note/view", "capabilities": ["canDownload": true]]
            if stillShared { row["sharedWithMeTime"] = "2026-11-23T19:00:00.000Z" }
            return row
        }
    }

    private actor Transport {
        struct WorkspaceBinary: Sendable {
            let mimeType: String
            let contents: Data
            var export = "application/pdf"
        }
        struct WorkspaceText: Sendable {
            let mimeType: String
            let export: String
            let contents: Data
        }
        private let googleDoc: Bool
        private let image: Data?
        private let workspaceBinary: WorkspaceBinary?
        private let workspaceText: WorkspaceText?
        private let browserFixtures: Bool
        private let downloadGroupFixtures: Bool
        private let folderDocParent: String
        private var imageDigestAvailable = true
        private(set) var requests: [String] = []
        private var account = "generated-account"
        private var version = 3
        private var changeVersionAtMedia = false
        private var corruptMedia = false
        private var browserLink: String?
        private var listedTextParent = "browse_root"
        private var movesListedText = false
        private var browserChildParent = "browse_root"
        private var movesBrowserAncestorOnMedia = false
        private var movesSecondDownloadOnMedia = false, secondDownloadParent = "browse_root"
        private var movesFirstDownloadOnSecondMedia = false
        private var starred: Bool?
        private var appliesStarChange = false

        init(googleDoc: Bool = false, image: Data? = nil, workspaceBinary: WorkspaceBinary? = nil,
             workspaceText: WorkspaceText? = nil, browserFixtures: Bool = false,
             folderDocParent: String = "browse_root", downloadGroupFixtures: Bool = false) {
            self.googleDoc = googleDoc
            self.image = image
            self.workspaceBinary = workspaceBinary
            self.workspaceText = workspaceText
            self.browserFixtures = browserFixtures
            self.folderDocParent = folderDocParent
            self.downloadGroupFixtures = downloadGroupFixtures
        }

        func changeDuringRead() { changeVersionAtMedia = true }
        func corruptNextMedia() { corruptMedia = true }
        func changeAccount() { account = "another-account" }
        func setBrowserLink(_ value: String) { browserLink = value }
        func moveFolderTextOnNextRead() { movesListedText = true }
        func moveFirstDownloadDuringSecondRead(_ enabled: Bool) {
            movesFirstDownloadOnSecondMedia = enabled
            if !enabled { listedTextParent = "browse_root" }
        }
        func moveBrowserAncestorOnMedia() { movesBrowserAncestorOnMedia = true }
        func moveBrowserAncestorOutsideRoot() { browserChildParent = "unrelated" }
        func moveBrowserFileOutsideRoot() { listedTextParent = "unrelated" }
        func moveSecondDownloadDuringRead(_ enabled: Bool) {
            movesSecondDownloadOnMedia = enabled
            secondDownloadParent = "browse_root"
        }
        func setImageDigestAvailable(_ available: Bool) { imageDigestAvailable = available }
        func configureStar(_ value: Bool, appliesChange: Bool) {
            starred = value
            appliesStarChange = appliesChange
        }

        func send(_ request: URLRequest, limit: Int) throws -> Data {
            guard let url = request.url, url.scheme == "https", limit > 0 else { throw GoogleDriveFailure.serviceUnavailable }
            if url.host == "oauth2.googleapis.com", url.path == "/token", request.httpMethod == "POST" {
                requests.append("token")
                #expect(request.httpBody.map { String(decoding: $0, as: UTF8.self).contains("generated-code%2B1") } == true)
                return try JSONSerialization.data(withJSONObject: ["access_token": "generated-token", "token_type": "Bearer",
                    "scope": GoogleDriveDesktopPicker.scope, "expires_in": 120])
            }
            guard url.host == "www.googleapis.com", request.value(forHTTPHeaderField: "Authorization") == "Bearer generated-token" else {
                throw GoogleDriveFailure.authorizationRefused
            }
            switch url.path {
            case "/drive/v3/about":
                requests.append("account")
                return try JSONSerialization.data(withJSONObject: ["user": ["permissionId": account]])
            case "/drive/v3/files/selected_1":
                if url.query == "alt=media" {
                    #expect(!googleDoc)
                    requests.append("media")
                    var body = image ?? GoogleDrivePickerTests.body
                    #expect(limit == body.count)
                    if body.count > GoogleDriveSession.maximumBufferedDownloadBytes {
                        #expect(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity"
                            && request.value(forHTTPHeaderField: "Range") == nil)
                    }
                    if changeVersionAtMedia { version += 1 }
                    if corruptMedia, !body.isEmpty {
                        corruptMedia = false
                        body[0] ^= 0x01
                    }
                    return body
                }
                if url.query?.contains("webViewLink") == true {
                    requests.append("web-view")
                    var response: [String: Any] = ["id": "selected_1", "name": "Selected document", "mimeType": "text/plain",
                                                  "version": String(version), "isAppAuthorized": true, "trashed": false]
                    response["webViewLink"] = browserLink
                    return try JSONSerialization.data(withJSONObject: response)
                }
                requests.append("metadata")
                if googleDoc || workspaceBinary != nil || workspaceText != nil {
                    let mimeType = workspaceBinary?.mimeType ?? workspaceText?.mimeType ?? "application/vnd.google-apps.document"
                    return try JSONSerialization.data(withJSONObject: ["id": "selected_1", "name": "Generated doc",
                        "mimeType": mimeType, "version": String(version),
                        "isAppAuthorized": true, "trashed": false,
                        "capabilities": ["canDownload": true, "canEdit": true, "canModifyContent": true]])
                }
                let body = image ?? GoogleDrivePickerTests.body
                let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
                var result: [String: Any] = ["id": "selected_1", "name": image == nil ? "Note.txt" : "Generated.png",
                    "mimeType": image == nil ? "text/plain" : "image/png", "size": String(body.count), "version": String(version),
                    "isAppAuthorized": true, "trashed": false, "capabilities": ["canDownload": true]]
                if image == nil || imageDigestAvailable { result["sha256Checksum"] = digest }
                return try JSONSerialization.data(withJSONObject: result)
            case "/drive/v3/files/selected_1/export":
                let mime = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first
                if let workspaceBinary {
                    #expect((request.httpMethod ?? "GET") == "GET" && request.httpBody == nil)
                    #expect(limit == GoogleDriveSession.maximumWorkspaceExportBytes)
                    #expect(mime == .init(name: "mimeType", value: workspaceBinary.export))
                    requests.append(workspaceBinary.export == "application/pdf" ? "pdf-export" : "office-export")
                    if changeVersionAtMedia { version += 1 }
                    if corruptMedia {
                        corruptMedia = false
                        return GeneratedZIP.bytes([.init("[Content_Types].xml"), .init("_rels/.rels"), .init("WrongFormat.xml")])
                    }
                    return workspaceBinary.contents
                }
                #expect((googleDoc || workspaceText != nil) && limit == GoogleDriveSession.maximumTextBytes
                    && mime == .init(name: "mimeType", value: workspaceText?.export ?? "text/markdown"))
                requests.append("export")
                if changeVersionAtMedia { version += 1 }
                return workspaceText?.contents ?? Data("# Generated Google document\n".utf8)
            case "/drive/v3/files":
                try #require((request.httpMethod ?? "GET") == "GET")
                #expect(limit == 128 << 10)
                let query = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
                let predicate = query.first(where: { $0.name == "q" })?.value
                let treeQuery = " and (mimeType = 'application/vnd.google-apps.folder' or (name contains 'Generated'))"
                let isTree = predicate?.hasSuffix(treeQuery) == true
                let scope = isTree ? predicate.map { String($0.dropLast(treeQuery.count)) } : predicate
                if isTree { requests.append("tree-list") }
                let page = query.first(where: { $0.name == "pageToken" })?.value
                #expect(query.first(where: { $0.name == "corpora" })?.value == "user")
                #expect(query.first(where: { $0.name == "pageSize" })?.value == "24")
                if scope == "'browse_child' in parents and trashed = false" {
                    #expect(page == nil)
                    var children = [makeRow("browse_nested", parent: "browse_child")]
                    if browserFixtures { children.append(makeRow("browse_nested_folder", parent: "browse_child")) }
                    if folderDocParent == "browse_child" { children.append(makeRow("browse_doc", parent: folderDocParent)) }
                    return try JSONSerialization.data(withJSONObject: ["files": children])
                }
                if browserFixtures, scope == "'browse_peer' in parents and trashed = false"
                    || scope == "'browse_nested_folder' in parents and trashed = false" {
                    if isTree, scope == "'browse_nested_folder' in parents and trashed = false" {
                        return try JSONSerialization.data(withJSONObject: ["files": [makeRow("browse_deep_text", parent: "browse_nested_folder")]])
                    }
                    return Data(#"{"files":[]}"#.utf8)
                }
                if scope == "'browse_nested_folder' in parents and trashed = false and name contains 'Generated file'" {
                    return try JSONSerialization.data(withJSONObject: ["files": [makeRow("browse_deep_text", parent: "browse_nested_folder")]])
                }
                let root = "'browse_root' in parents and trashed = false"
                try #require([root, root + " and starred = true", root + " and name contains 'Gener' and starred = true"].contains(scope ?? ""))
                if page == "second+page" {
                    #expect(url.absoluteString.contains("pageToken=second%2Bpage"))
                    return try JSONSerialization.data(withJSONObject: ["files": [], "nextPageToken": "third-page", "incompleteSearch": true])
                }
                if page == "third-page" {
                    return try JSONSerialization.data(withJSONObject: ["files": [makeRow("browse_last")]])
                }
                try #require(page == nil)
                var unapproved = makeRow("unapproved")
                unapproved["isAppAuthorized"] = false
                var otherDrive = makeRow("another_drive")
                otherDrive["driveId"] = "separate_drive"
                var files = [makeRow("browse_child", parent: browserChildParent), makeRow("browse_text", parent: listedTextParent)]
                if folderDocParent == "browse_root" { files.append(makeRow("browse_doc")) }
                if downloadGroupFixtures { files.append(makeRow("browse_group_second", parent: secondDownloadParent)) }
                files += [makeRow("different_parent", parent: "unrelated"), unapproved, otherDrive]
                if browserFixtures { files.insert(makeRow("browse_peer"), at: 1) }
                return try JSONSerialization.data(withJSONObject: ["files": files, "nextPageToken": "second+page"])
            case "/drive/v3/files/browse_group_second" where downloadGroupFixtures:
                if url.query == "alt=media" {
                    requests.append("second-media")
                    #expect(limit == GoogleDrivePickerTests.secondBody.count)
                    if movesSecondDownloadOnMedia { secondDownloadParent = "another_folder" }
                    if movesFirstDownloadOnSecondMedia { listedTextParent = "another_folder" }
                    return GoogleDrivePickerTests.secondBody
                }
                return try JSONSerialization.data(withJSONObject: makeRow("browse_group_second", parent: secondDownloadParent))
            case "/drive/v3/files/browse_root", "/drive/v3/files/browse_child", "/drive/v3/files/browse_text", "/drive/v3/files/browse_nested",
                "/drive/v3/files/browse_peer", "/drive/v3/files/browse_nested_folder", "/drive/v3/files/browse_doc",
                "/drive/v3/files/browse_deep_text":
                let id = url.lastPathComponent
                if id == "browse_text", request.httpMethod == "PATCH" {
                    let body = try JSONDecoder().decode([String: Bool].self, from: #require(request.httpBody))
                    let value = try #require(body["starred"] as Bool?)
                    #expect(body.count == 1 && limit == 4_096)
                    requests.append("star-patch")
                    if appliesStarChange { starred = value }
                    throw GoogleDriveFailure.serviceUnavailable
                }
                if (id == "browse_text" || id == "browse_nested"), url.query == "alt=media" {
                    requests.append("folder-media")
                    if movesListedText { listedTextParent = "different_folder" }
                    if movesBrowserAncestorOnMedia { browserChildParent = "different_folder" }
                    return GoogleDrivePickerTests.body
                }
                let parent = switch id {
                case "browse_text": listedTextParent
                case "browse_child": browserChildParent
                case "browse_doc": folderDocParent
                case "browse_nested_folder", "browse_nested": "browse_child"
                case "browse_deep_text": "browse_nested_folder"
                default: "browse_root"
                }
                var row = makeRow(id, parent: parent)
                if id == "browse_child" { row["webViewLink"] = "https://drive.google.com/drive/folders/browse_child?usp=generated" }
                if url.query?.contains("createdTime") == true {
                    #expect(request.httpMethod == "GET" && limit == 32 << 10 && url.query?.contains("sha256Checksum") == true)
                    requests.append("item-properties")
                    row["createdTime"] = "2026-11-23T11:00:00.250Z"
                    if id == "browse_text" {
                        row["sha256Checksum"] = SHA256.hash(data: GoogleDrivePickerTests.body).map { String(format: "%02X", $0) }.joined()
                    }
                }
                return try JSONSerialization.data(withJSONObject: row)
            default: throw GoogleDriveFailure.unsupportedItem
            }
        }

        private func makeRow(_ id: String, parent: String = "browse_root") -> [String: Any] {
            var value: [String: Any] = [
                "id": id, "name": "Generated file", "mimeType": "text/plain", "version": "1", "isAppAuthorized": true,
                "trashed": false, "parents": [parent], "size": String(GoogleDrivePickerTests.body.count),
                "capabilities": ["canDownload": true],
            ]
            switch id {
            case "browse_root", "browse_child", "browse_peer", "browse_nested_folder":
                value["mimeType"] = "application/vnd.google-apps.folder"
                value["name"] = switch id {
                case "browse_root": "Generated root"
                case "browse_nested_folder": "Generated nested folder"
                default: "Generated child"
                }
                value["size"] = nil
            case "browse_doc":
                value["mimeType"] = "application/vnd.google-apps.document"
                value["capabilities"] = ["canDownload": true, "canEdit": true, "canModifyContent": true]
            case "browse_text":
                value["starred"] = starred
                value["quotaBytesUsed"] = "4097"
                value["contentRestrictions"] = [["readOnly": true]]
                if downloadGroupFixtures {
                    value["sha256Checksum"] = SHA256.hash(data: GoogleDrivePickerTests.body).map { String(format: "%02x", $0) }.joined()
                }
            case "browse_nested":
                value["quotaBytesUsed"] = "-1"
                value["contentRestrictions"] = [["readOnly": false]]
            case "browse_group_second":
                let body = GoogleDrivePickerTests.secondBody
                value["name"] = "Second generated.txt"
                value["size"] = String(body.count)
                value["sha256Checksum"] = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
            default: break
            }
            return value
        }
    }

    private actor UploadProgress {
        private(set) var offsets: [Int] = []
        func append(_ offset: Int, total: Int) {
            #expect(offset > (offsets.last ?? 0) && offset <= total)
            offsets.append(offset)
        }
    }

    private actor FolderUploadTransport {
        struct SentFile: Sendable {
            let id: String
            let name: String
            let parent: String
            let marker: String
            let data: Data
        }
        struct SentFolder: Sendable {
            let id: String
            let name: String
            let parent: String
            let marker: String
        }

        private let mode: FolderUploadCase
        private let fullAccount: Bool
        private let duplicateFolder: MyDriveFolderDuplicateCase?
        private let base: UploadTransport
        private let account: String?
        private var observedFolder = 0
        private var allocations = 0
        private var reservedID: String?
        private(set) var folders: [SentFolder] = []
        var folderWrites: Int { folders.count }
        private(set) var files: [SentFile] = []
        private(set) var sourceReads: [String] = []
        private var sourceChanged = false
        private var duplicateReadbackAllowed = false

        init(mode: FolderUploadCase, fullAccount: Bool = false, duplicateFolder: MyDriveFolderDuplicateCase? = nil,
             account: String? = nil) {
            self.mode = mode
            self.fullAccount = fullAccount
            self.duplicateFolder = duplicateFolder
            self.account = account
            base = UploadTransport(mode: .verifiedMedia, account: account)
        }

        func changeDuplicateSource() { sourceChanged = true }
        func allowDuplicateReadback() { duplicateReadbackAllowed = true }

        func send(_ request: URLRequest, limit: Int) async throws -> Data {
            let url = try #require(request.url)
            let token = account.map { "generated-token-" + $0 } ?? "generated-token"
            if fullAccount, url.host == "oauth2.googleapis.com", url.path == "/token", request.httpMethod == "POST" {
                return try JSONSerialization.data(withJSONObject: ["access_token": token, "token_type": "Bearer",
                    "scope": GoogleDriveAccountConsent.scope, "expires_in": 120])
            }
            guard url.host == "www.googleapis.com" else { return try await base.send(request, limit: limit) }
            try #require(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token)
            if fullAccount, request.httpMethod == "GET", url.path == "/drive/v3/files/root" {
                return Data(#"{"id":"chosen_folder","name":"My Drive","mimeType":"application/vnd.google-apps.folder","version":"1","trashed":false,"ownedByMe":true,"capabilities":{"canAddChildren":true}}"#.utf8)
            }
            if let duplicateFolder, request.httpMethod == "GET",
               let response = try duplicateSourceResponse(url, limit: limit, scenario: duplicateFolder) { return response }
            if request.httpMethod == "GET", url.path == "/drive/v3/files/generateIds" {
                let id = allocations == 0 ? "folder_upload" : "folder_child_\(allocations)"
                allocations += 1
                reservedID = id
                return try JSONSerialization.data(withJSONObject: ["ids": [id], "space": "drive"])
            }
            if request.httpMethod == "POST", url.path == "/drive/v3/files" {
                let data = try #require(request.httpBody)
                let fields = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
                let id = try #require(fields["id"] as? String), name = try #require(fields["name"] as? String)
                let parents = try #require(fields["parents"] as? [String]), parent = try #require(parents.first)
                let marker = try #require((fields["appProperties"] as? [String: String])?["traverseDraftCopy"])
                try #require(id == reservedID && !folders.contains { $0.id == id } && parents.count == 1
                    && fields["mimeType"] as? String == "application/vnd.google-apps.folder")
                if folders.isEmpty { try #require(id == "folder_upload" && name == "Uploaded Sources" && parent == "chosen_folder") }
                else { try #require(fullAccount && folders.contains { $0.id == parent }) }
                folders.append(.init(id: id, name: name, parent: parent, marker: marker))
                return Data("{\"id\":\"\(id)\"}".utf8)
            }
            if request.httpMethod == "GET", let folder = folders.first(where: { url.path == "/drive/v3/files/" + $0.id }) {
                if folder.id == "folder_upload" { observedFolder += 1 }
                let moved = folder.id == "folder_upload" && mode == .movedOutputFolder && observedFolder > 2
                return try JSONSerialization.data(withJSONObject: ["id": folder.id, "name": folder.name,
                    "mimeType": "application/vnd.google-apps.folder", "version": String(files.count + 1),
                    "parents": [moved ? "another_parent" : folder.parent], "appProperties": ["traverseDraftCopy": folder.marker],
                    "ownedByMe": true, "isAppAuthorized": true, "trashed": false, "capabilities": ["canAddChildren": true]])
            }
            if request.httpMethod == "POST", url.path == "/upload/drive/v3/files" {
                let header = try #require(request.value(forHTTPHeaderField: "Content-Type"))
                let boundary = try #require(header.components(separatedBy: "boundary=").last)
                let body = try #require(request.httpBody)
                let headers = Data("\r\n\r\n".utf8)
                let metadataStart = try #require(body.range(of: headers)).upperBound
                let mediaPart = try #require(body.range(of: Data("\r\n--\(boundary)\r\n".utf8), in: metadataStart..<body.endIndex))
                let metadata = try #require(try JSONSerialization.jsonObject(with: body[metadataStart..<mediaPart.lowerBound]) as? [String: Any])
                let mediaStart = try #require(body.range(of: headers, in: mediaPart.upperBound..<body.endIndex)).upperBound
                let mediaEnd = try #require(body.range(of: Data("\r\n--\(boundary)--\r\n".utf8), in: mediaStart..<body.endIndex)).lowerBound
                let id = try #require(metadata["id"] as? String)
                let parents = try #require(metadata["parents"] as? [String]), parent = try #require(parents.first)
                try #require(id == reservedID && parents.count == 1 && folders.contains { $0.id == parent }
                    && (fullAccount || parent == "folder_upload"))
                let name = try #require(metadata["name"] as? String)
                let marker = try #require((metadata["appProperties"] as? [String: String])?["traverseDraftCopy"])
                files.append(.init(id: id, name: name, parent: parent, marker: marker, data: Data(body[mediaStart..<mediaEnd])))
                return Data("{\"id\":\"\(id)\"}".utf8)
            }
            if url.path.hasPrefix("/drive/v3/files/folder_child_") {
                let file = try #require(files.first(where: { $0.id == url.lastPathComponent }))
                if url.query == "alt=media" {
                    #expect(limit == file.data.count)
                    if mode == .unconfirmedSecondFile && file.name == "B.txt" && !duplicateReadbackAllowed {
                        return Data(repeating: 0xEE, count: limit)
                    }
                    return file.data
                }
                return try JSONSerialization.data(withJSONObject: ["id": file.id, "name": file.name, "version": "1",
                    "mimeType": "application/octet-stream", "size": String(file.data.count), "parents": [file.parent],
                    "appProperties": ["traverseDraftCopy": file.marker], "ownedByMe": true,
                    "isAppAuthorized": true, "trashed": false, "capabilities": ["canDownload": true]])
            }
            return try await base.send(request, limit: limit)
        }

        private func duplicateSourceResponse(_ url: URL, limit: Int, scenario: MyDriveFolderDuplicateCase) throws -> Data? {
            let originalID = "duplicate_source"
            let folder: [String: Any] = ["id": originalID, "name": "Original", "mimeType": "application/vnd.google-apps.folder",
                "parents": ["chosen_folder"], "version": "1", "ownedByMe": true, "shared": false,
                "isAppAuthorized": true, "trashed": false, "capabilities": ["canListChildren": true]]
            let originals = zip(["duplicate_a", "duplicate_b"], ["A.txt", "B.txt"]).map { id, name -> ([String: Any], Data) in
                let data = name == "A.txt" ? GoogleDrivePickerTests.body : GoogleDrivePickerTests.secondBody
                let revision = id == "duplicate_b" && sourceChanged ? "2" : "1"
                let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                return (["id": id, "name": name, "version": revision, "parents": [originalID],
                    "mimeType": "application/octet-stream", "size": String(data.count), "sha256Checksum": sha,
                    "ownedByMe": true, "shared": false, "isAppAuthorized": true, "trashed": false,
                    "capabilities": ["canDownload": true, "canCopy": scenario != .copyDenied]], data)
            }
            if url.path == "/drive/v3/files/" + originalID { return try JSONSerialization.data(withJSONObject: folder) }
            if let (item, content) = originals.first(where: { $0.0["id"] as? String == url.lastPathComponent }) {
                if url.query == "alt=media" {
                    let name = try #require(item["name"] as? String)
                    #expect(limit == content.count)
                    sourceReads.append(name)
                    return content
                }
                return try JSONSerialization.data(withJSONObject: item)
            }
            guard url.path == "/drive/v3/files", let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "q" })?.value else { return nil }
            var rows: [[String: Any]] = []
            if query.contains("'duplicate_source' in parents"), scenario != .empty {
                rows = originals.map { $0.0 }
            } else if query.contains("'chosen_folder' in parents") {
                if query.contains("name = 'Uploaded Sources'") {
                    if scenario == .occupied {
                        var occupant = folder
                        occupant["id"] = "occupied_name"
                        occupant["name"] = "Uploaded Sources"
                        rows = [occupant]
                    }
                } else {
                    rows = [folder] + folders.filter { $0.parent == "chosen_folder" }.map { created in
                        ["id": created.id, "name": created.name, "parents": [created.parent], "version": String(files.count + 1),
                         "mimeType": "application/vnd.google-apps.folder", "trashed": false, "ownedByMe": true,
                         "isAppAuthorized": true, "capabilities": ["canListChildren": true, "canAddChildren": true]]
                    }
                }
            }
            return try JSONSerialization.data(withJSONObject: ["files": rows])
        }
    }

    private actor LargeUploadTransport {
        private let mode: LargeUploadCase
        private let bytes: Data
        private let thenReplace: @Sendable () throws -> Void
        private let base: UploadTransport
        private var marker: String?
        private var filename: String?
        private var accepted = 0
        private(set) var starts = 0
        private(set) var uploadAttempts = 0
        private(set) var mediaReads = 0

        init(mode: LargeUploadCase, bytes: Data, thenReplace: @escaping @Sendable () throws -> Void) {
            self.mode = mode
            self.bytes = bytes
            self.thenReplace = thenReplace
            base = UploadTransport(mode: .verifiedMedia)
        }

        func send(_ request: URLRequest, limit: Int) async throws -> GoogleDriveHTTPTransport.Response {
            let url = try #require(request.url)
            if url.path == GoogleDriveResumableUpload.path {
                try #require(url.host == "www.googleapis.com" && url.scheme == "https"
                    && request.value(forHTTPHeaderField: "Authorization") == "Bearer generated-token"
                    && limit == GoogleDriveResumableUpload.responseBytes)
                if request.httpMethod == "POST" {
                    starts += 1
                    let contents = try #require(request.httpBody)
                    let fields = try #require(try JSONSerialization.jsonObject(with: contents) as? [String: Any])
                    #expect(url.query?.contains("uploadType=resumable") == true)
                    #expect(fields["id"] as? String == "reserved_id" && fields["parents"] as? [String] == ["chosen_folder"]
                        && fields["mimeType"] as? String == "application/octet-stream")
                    #expect(request.value(forHTTPHeaderField: "X-Upload-Content-Length") == String(bytes.count))
                    marker = try #require((fields["appProperties"] as? [String: String])?["traverseDraftCopy"])
                    filename = try #require(fields["name"] as? String)
                    if mode == .lateLocalReplacement { try thenReplace() }
                    let host = mode == .foreignLocation ? "redirect.invalid" : "www.googleapis.com"
                    return .init(status: 200, body: Data(), location: "https://\(host)\(GoogleDriveResumableUpload.path)?upload_id=generated_session")
                }
                try #require(request.httpMethod == "PUT" && url.query == "upload_id=generated_session")
                uploadAttempts += 1
                let part = try #require(request.httpBody)
                let end = min(accepted + GoogleDriveResumableUpload.maximumChunkBytes, bytes.count)
                #expect(request.value(forHTTPHeaderField: "Content-Range") == "bytes \(accepted)-\(end - 1)/\(bytes.count)")
                #expect(request.value(forHTTPHeaderField: "Content-Length") == String(end - accepted))
                #expect(part == bytes[accepted..<end])
                if mode == .wrongRange { return .init(status: 308, body: Data(), range: "bytes=0-12") }
                accepted = end
                return end == bytes.count ? .init(status: 201, body: Data(#"{"id":"reserved_id"}"#.utf8))
                    : .init(status: 308, body: Data(), range: "bytes=0-\(end - 1)")
            }
            if url.path == "/drive/v3/files/reserved_id" {
                guard accepted == bytes.count else { throw GoogleDriveFailure.serviceUnavailable }
                try #require(url.host == "www.googleapis.com")
                if url.query == "alt=media" {
                    mediaReads += 1
                    #expect(limit == bytes.count && request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
                    let media = mode == .coldReadback && mediaReads == 1 ? Data(repeating: 0xAA, count: bytes.count) : bytes
                    return .init(status: 200, body: media)
                }
                let output: [String: Any] = ["id": "reserved_id", "name": try #require(filename), "version": "2",
                    "mimeType": "application/octet-stream", "size": String(bytes.count), "parents": ["chosen_folder"],
                    "appProperties": ["traverseDraftCopy": try #require(marker)], "isAppAuthorized": true,
                    "ownedByMe": true, "trashed": false, "capabilities": ["canDownload": true]]
                return .init(status: 200, body: try JSONSerialization.data(withJSONObject: output))
            }
            return .init(status: 200, body: try await base.send(request, limit: limit))
        }
    }

    private actor UploadTransport {
        enum Mode { case loseUploadResponse, wrongMedia, verifiedMedia, wrongFolderKind, convertedToWorkspace }
        private var mode: Mode
        private var created: [String: (name: String, marker: String, mimeType: String)] = [:]
        private var reservedID = "reserved_id"
        private let expectedBytes: Data
        private let expectedMediaType: String
        private let reportedMediaType: String?
        private let onAllocate: (@Sendable () throws -> Void)?
        private let parentReadOnlyAfterAllocation: Bool
        private let advancesFolderVersion: Bool
        private let exposesCopySource: Bool
        private let exposesOtherCopyFolder: Bool
        private let sourceReadOnlyAfterAllocation: Bool
        private let account: String?
        private var canAddChildren = true
        private var canCopySource = true
        private(set) var uploads = 0
        private(set) var mediaReads = 0
        private(set) var sourceReads = 0
        init(mode: Mode, expectedBytes: Data = GoogleDrivePickerTests.body, expectedMediaType: String = "text/plain",
             reportedMediaType: String? = nil,
             parentReadOnlyAfterAllocation: Bool = false, advancesFolderVersion: Bool = false,
             exposesCopySource: Bool = false, sourceReadOnlyAfterAllocation: Bool = false,
             exposesOtherCopyFolder: Bool = false, account: String? = nil,
             onAllocate: (@Sendable () throws -> Void)? = nil) {
            self.mode = mode
            self.expectedBytes = expectedBytes
            self.expectedMediaType = expectedMediaType
            self.reportedMediaType = reportedMediaType
            self.parentReadOnlyAfterAllocation = parentReadOnlyAfterAllocation
            self.advancesFolderVersion = advancesFolderVersion
            self.exposesCopySource = exposesCopySource
            self.exposesOtherCopyFolder = exposesOtherCopyFolder
            self.sourceReadOnlyAfterAllocation = sourceReadOnlyAfterAllocation
            self.account = account
            self.onAllocate = onAllocate
        }
        func useVerifiedMedia() { mode = .verifiedMedia }
        func useWrongMedia() { mode = .wrongMedia }
        func makeParentReadOnly() { canAddChildren = false }

        func send(_ request: URLRequest, limit: Int) throws -> Data {
            let url = try #require(request.url)
            let token = account.map { "generated-token-" + $0 } ?? "generated-token"
            if url.host == "oauth2.googleapis.com", url.path == "/token" {
                let scope = account == nil ? GoogleDriveDesktopPicker.scope : GoogleDriveAccountConsent.scope
                return try JSONSerialization.data(withJSONObject: ["access_token": token, "token_type": "Bearer",
                    "scope": scope, "expires_in": 120])
            }
            guard url.host == "www.googleapis.com", request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token else {
                throw GoogleDriveFailure.authorizationRefused
            }
            switch url.path {
            case "/drive/v3/about":
                return try JSONSerialization.data(withJSONObject: ["user": ["permissionId": account ?? "generated-account"]])
            case "/drive/v3/files/root" where account != nil, "/drive/v3/files/chosen_folder":
                return try JSONSerialization.data(withJSONObject: ["id": "chosen_folder", "name": "Selected Folder",
                    "mimeType": "application/vnd.google-apps.folder", "version": advancesFolderVersion ? String(uploads + 1) : "1", "ownedByMe": true,
                    "isAppAuthorized": true, "trashed": false, "capabilities": ["canAddChildren": canAddChildren]])
            case "/drive/v3/files/copy_target" where exposesOtherCopyFolder:
                return try JSONSerialization.data(withJSONObject: otherCopyFolder)
            case "/drive/v3/files":
                if request.httpMethod == "POST" {
                    let body = try #require(request.httpBody)
                    let declared = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
                    try #require(declared["mimeType"] as? String == "application/vnd.google-apps.folder")
                    #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json; charset=utf-8")
                    try recordCreatedFields(declared)
                    throw GoogleDriveFailure.serviceUnavailable
                }
                var rows = exposesCopySource ? [copySource] : []
                if account != nil,
                   URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "q" })?.value?
                    .contains(" and name = ") == true { rows = [] }
                if exposesOtherCopyFolder {
                    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value
                    rows = query?.hasPrefix("'copy_target' in parents") == true ? [] : rows + [otherCopyFolder]
                }
                return try JSONSerialization.data(withJSONObject: ["files": rows])
            case "/drive/v3/files/copy_source" where exposesCopySource:
                if url.query == "alt=media" {
                    sourceReads += 1
                    #expect(limit == expectedBytes.count)
                    return expectedBytes
                }
                return try JSONSerialization.data(withJSONObject: copySource)
            case "/drive/v3/files/generateIds":
                #expect(url.query?.contains("count=1") == true)
                try onAllocate?()
                if parentReadOnlyAfterAllocation { canAddChildren = false }
                if sourceReadOnlyAfterAllocation { canCopySource = false }
                if advancesFolderVersion, uploads > 0 { reservedID = "reserved_id_\(uploads + 1)" }
                return try JSONSerialization.data(withJSONObject: ["ids": [reservedID], "space": "drive"])
            case "/upload/drive/v3/files":
                try recordUploadedRequest(request)
                if mode == .loseUploadResponse { throw GoogleDriveFailure.serviceUnavailable }
                return Data("{\"id\":\"\(reservedID)\"}".utf8)
            case let path where path.hasPrefix("/drive/v3/files/reserved_id"):
                let id = url.lastPathComponent
                let copy = try #require(created[id])
                let isFolder = copy.mimeType == "application/vnd.google-apps.folder" && mode != .wrongFolderKind
                if url.query == "alt=media" {
                    mediaReads += 1
                    #expect(!isFolder && limit == expectedBytes.count)
                    return mode == .wrongMedia ? Data(repeating: 0x62, count: limit) : expectedBytes
                }
                let reportedType = switch mode {
                case .wrongFolderKind: "text/plain"
                case .convertedToWorkspace: "application/vnd.google-apps.document"
                default: reportedMediaType ?? copy.mimeType
                }
                var result: [String: Any] = ["id": id, "name": copy.name, "mimeType": reportedType,
                    "version": "1", "ownedByMe": true, "parents": [createdParent],
                    "appProperties": ["traverseDraftCopy": copy.marker], "isAppAuthorized": true, "trashed": false,
                    "capabilities": ["canDownload": !isFolder]]
                if !isFolder { result["size"] = String(expectedBytes.count) }
                return try JSONSerialization.data(withJSONObject: result)
            default: throw GoogleDriveFailure.serviceUnavailable
            }
        }

        private var copySource: [String: Any] {
            ["id": "copy_source", "name": "Original.txt", "mimeType": "text/plain", "version": "2",
             "isAppAuthorized": true, "trashed": false, "parents": ["chosen_folder"], "size": String(expectedBytes.count),
             "sha256Checksum": SHA256.hash(data: expectedBytes).map { String(format: "%02x", $0) }.joined(),
             "capabilities": ["canCopy": canCopySource, "canDownload": true]]
        }

        private var createdParent: String { exposesOtherCopyFolder ? "copy_target" : "chosen_folder" }

        private var otherCopyFolder: [String: Any] {
            ["id": "copy_target", "name": "Receiving Folder", "mimeType": "application/vnd.google-apps.folder", "version": "1",
             "parents": ["chosen_folder"], "ownedByMe": true, "isAppAuthorized": true, "trashed": false,
             "capabilities": ["canAddChildren": canAddChildren]]
        }

        private func recordUploadedRequest(_ request: URLRequest) throws {
            let declared = try GoogleDrivePickerTests.multipartMetadata(request, expecting: expectedBytes)
            let mime = declared["mimeType"] as? String
            #expect(mime == expectedMediaType)
            try recordCreatedFields(declared)
        }

        private func recordCreatedFields(_ declared: [String: Any]) throws {
            let identifier = declared["id"] as? String
            let parents = declared["parents"] as? [String]
            #expect(identifier == reservedID && parents == [createdParent])
            let values = try #require(declared["appProperties"] as? [String: String])
            let marker = try #require(values["traverseDraftCopy"])
            try #require(UUID(uuidString: marker) != nil)
            created[reservedID] = (try #require(declared["name"] as? String), marker, try #require(declared["mimeType"] as? String))
            uploads += 1
        }
    }

    private static func multipartMetadata(_ request: URLRequest, expecting bytes: Data) throws -> [String: Any] {
        try #require(request.httpMethod == "POST" && request.url?.query?.contains("uploadType=multipart") == true)
        let header = try #require(request.value(forHTTPHeaderField: "Content-Type"))
        let boundary = try #require(header.components(separatedBy: "boundary=").last)
        let body = try #require(request.httpBody)
        let headerEnd = try #require(body.range(of: Data("\r\n\r\n".utf8)))
        let middle = try #require(body.range(of: Data("\r\n--\(boundary)\r\n".utf8), in: headerEnd.upperBound..<body.endIndex))
        let declared = try #require(try JSONSerialization.jsonObject(with: body[headerEnd.upperBound..<middle.lowerBound]) as? [String: Any])
        let mime = try #require(declared["mimeType"] as? String)
        var payload = Data("Content-Type: \(mime == "text/plain" ? "text/plain; charset=UTF-8" : mime)\r\n\r\n".utf8)
        payload.append(bytes)
        payload.append(Data("\r\n--\(boundary)--\r\n".utf8))
        try #require(body[middle.upperBound...] == payload)
        return declared
    }
}
