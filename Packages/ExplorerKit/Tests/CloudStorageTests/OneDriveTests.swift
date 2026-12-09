import ExplorerCore
@_spi(ApplicationOwnership) import ArchiveStorage
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
import Foundation
import FileOperations
import Synchronization
import Testing
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage

@Suite struct OneDriveTests {
    private static let driveID = "A1100FF6690"
    private static let rootID = "A1100FF6690!100"
    private static let folderID = "A1100FF6690!101"
    private static let graphRoot = "/v1.0/drives/\(driveID)/root"
    private static let rootChildren = "/v1.0/drives/\(driveID)/items/\(rootID)/children"
    private static let child = "/v1.0/drives/\(driveID)/items/\(folderID)"
    private static let token = #"{"token_type":"Bearer","scope":"Files.Read","expires_in":900,"access_token":"generated-token"}"#
    private static let root = """
        {"id":"\(rootID)","name":"root","folder":{},"root":{}}
        """
    private static let folder = """
        {"id":"\(folderID)","name":"Reports","folder":{},"parentReference":{"id":"\(rootID)","driveId":"\(driveID)","driveType":"personal"}}
        """
    private static let file = """
        {"id":"A1100FF6690!102","name":"Budget.txt","file":{},"size":12,"parentReference":{"id":"\(rootID)","driveId":"\(driveID)"}}
        """
    // These scripted requests use the injected Debug transport.
    #if DEBUG
    private static var connection: [Script.Step] {
        connection(allowingChanges: false)
    }
    private static func connection(allowingChanges: Bool) -> [Script.Step] {
        let scope = allowingChanges ? "Files.ReadWrite" : "Files.Read"
        return [.init(OneDriveConsent.tokenEndpoint.path, token.replacingOccurrences(of: "Files.Read", with: scope),
                consentScope: allowingChanges ? OneDriveConsent.changesScope : OneDriveConsent.scope),
         .init("/v1.0/me/drives", #"{"value":[{"id":"\#(driveID)","driveType":"personal"}]}"#),
         .init(graphRoot, root), .init(graphRoot, root)]
    }

    enum MediaDetailsCase: CaseIterable, Sendable { case image, video, audio, unavailable, changed }

    enum ChecksumCase: CaseIterable, Sendable { case matches, differentSize, differentChecksum, changed, chosenCloud, missing }

    @Test(arguments: ChecksumCase.allCases)
    func comparesOnlyTheSelectedOneDriveChecksum(_ mode: ChecksumCase) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let local = fixture.appendingPathComponent("Selected Local.txt")
        let bytes = Data((mode == .differentSize ? "ab" : mode == .differentChecksum ? "abd" : "abc").utf8)
        try bytes.write(to: local)
        let path = "/v1.0/drives/\(Self.driveID)/items/\(Self.driveID)!102"
        let file = #"{"id":"\#(Self.driveID)!102","name":"Budget.txt","size":3,"eTag":"item","cTag":"contents","file":{"hashes":{"quickXorHash":"YRDDGAAAAAAAAAAAAwAAAAAAAAA=","sha1Hash":"a9993e364706816aba3e25717850c26c9cd0d89d"}},"parentReference":{"id":"\#(Self.rootID)","driveId":"\#(Self.driveID)"}}"#
        let row = mode == .missing ? Self.file : file
        var steps = Self.connection + [.init(Self.rootChildren, Self.list([row])), .init(Self.graphRoot, Self.root)]
        if mode != .missing && mode != .chosenCloud {
            let changed = file.replacingOccurrences(of: #""cTag":"contents""#, with: #""cTag":"changed""#)
            steps += [.init(Self.graphRoot, Self.root), .init(path, file),
                .init(Self.graphRoot, Self.root), .init(path, mode == .changed ? changed : file)]
        }
        let wire = Script(steps), session = Self.session(wire), auth = try OneDriveConsent.generated()
        let page = try await session.connect(auth.consent, callback: auth.callback)
        let item = try #require(page.items.first)
        #expect(page.canCompareChecksum(item) == (mode != .missing))
        func compare() async throws -> OneDriveChecksumComparison {
            try await session.compareChecksum(item, in: page, to: local, excluding: mode == .chosenCloud ? [fixture] : [], retaining: UUID())
        }
        switch mode {
        case .matches, .differentSize, .differentChecksum:
            let result = try await compare()
            let expected: OneDriveChecksumComparison.Outcome = if mode == .matches { .matches }
                else if mode == .differentSize { .differentSize } else { .differentChecksum }
            #expect(result.outcome == expected && result.algorithms == ["QuickXor", "SHA-1"])
        case .missing, .changed:
            await #expect(throws: OneDriveFailure.changed) { try await compare() }
        case .chosenCloud:
            await #expect(throws: OneDriveFailure.localChecksumUnavailable) { try await compare() }
        }
        #expect(await wire.remaining == 0)
        #expect(try Data(contentsOf: local) == bytes)
    }

    @Test(arguments: MediaDetailsCase.allCases)
    func readsOnlyTheSelectedOneDriveMediaFacet(_ mode: MediaDetailsCase) async throws {
        let kind = mode == .video ? "video" : mode == .audio ? "audio" : "image"
        let caption = kind == "image" ? "image,photo" : kind
        let row = Self.file.replacingOccurrences(of: #""file":{}"#, with: #""file":{"mimeType":"\#(kind)/test"}"#)
        let selected = String(row.dropLast()) + #","eTag":"stable"}"#
        let path = "/v1.0/drives/\(Self.driveID)/items/\(Self.driveID)!102"
        let fields = "id,name,folder,file,remoteItem,package,deleted,root,parentReference,size,lastModifiedDateTime,eTag,cTag,shared,pendingOperations"
        let facet = switch mode {
        case .image, .changed:
            #","image":{"width":640,"height":480},"photo":{"takenDateTime":"2026-11-23T19:30:25Z"},"location":{"latitude":40}}"#
        case .video:
            #","video":{"width":1920,"height":1080,"duration":2334,"frameRate":29.97}}"#
        case .audio:
            ##","audio":{"duration":422000,"artist":"\u202egenerated","album":"  Example Album  "}}"##
        case .unavailable:
            #","image":{"width":-1,"height":120},"photo":{},"video":{"duration":1000}}"#
        }
        let response = String(selected.dropLast()) + facet
        let after = mode == .changed ? selected.replacingOccurrences(of: "stable", with: "changed") : selected
        let steps = Self.connection + [.init(Self.rootChildren, Self.list([Self.folder, selected])), .init(Self.graphRoot, Self.root),
            .init(Self.graphRoot, Self.root), .init(path, response, exactURL: "https://graph.microsoft.com\(path)?$select=\(fields),\(caption)"),
            .init(Self.graphRoot, Self.root), .init(path, after, exactURL: "https://graph.microsoft.com\(path)?$select=\(fields)")]
        let wire = Script(steps), session = Self.session(wire)
        let auth = try OneDriveConsent.generated()
        let page = try await session.connect(auth.consent, callback: auth.callback)
        let item = try #require(page.items.first(where: { !$0.isFolder }))
        let folder = try #require(page.items.first(where: { $0.isFolder }))
        #expect(page.canCheckMediaDetails(item) && !page.canCheckMediaDetails(folder))
        await #expect(throws: OneDriveFailure.changed) { try await session.checkMediaDetails(folder, in: page) }
        if mode == .changed {
            await #expect(throws: OneDriveFailure.changed) { try await session.checkMediaDetails(item, in: page) }
        } else {
            let details = try await session.checkMediaDetails(item, in: page)
            switch mode {
            case .image:
                #expect(details.kind == .image && details.dimensions?.width == 640 && details.dimensions?.height == 480
                    && details.captureDate != nil && details.durationMilliseconds == nil)
            case .video:
                #expect(details.kind == .video && details.framesPerSecond == 29.97 && details.durationMilliseconds == 2_334
                    && details.dimensions?.height == 1080 && details.captureDate == nil)
            case .audio:
                #expect(details.kind == .audio && details.artist == nil && details.album == "Example Album"
                    && details.durationMilliseconds == 422_000)
            case .unavailable:
                #expect(details.kind == .image && details.dimensions == nil && details.durationMilliseconds == nil
                    && details.captureDate == nil)
            case .changed: Issue.record("A stale response was displayed")
            }
        }
        #expect(await wire.remaining == 0)
        #expect(await wire.folderWrites == 0)
    }

    enum SharingPageCase: CaseIterable, Sendable { case complete, wrongItem, noProjection, repeatedPage, repeatedEntry, pageLimit, changed }

    @Test(arguments: SharingPageCase.allCases)
    func checksOnlyBoundedSharingPagesForTheSelectedOneDriveItem(_ mode: SharingPageCase) async throws {
        let path = "/v1.0/drives/\(Self.driveID)/items/\(Self.driveID)!102"
        let file = String(Self.file.dropLast()) + #", "eTag":"selected-version"}"#
        let permissions = path + "/permissions"
        let fields = "$select=id,roles,inheritedFrom,expirationDateTime,hasPassword"
        let first = "https://graph.microsoft.com\(permissions)?\(fields)"
        func next(_ number: Int) -> String { first + "&$skiptoken=generated%2B\(number)" }
        func check(_ file: String) -> [Script.Step] { [.init(Self.graphRoot, Self.root), .init(path, file)] }
        let firstNext = switch mode {
        case .wrongItem: next(2).replacingOccurrences(of: "!102", with: "!105")
        case .noProjection: "https://graph.microsoft.com\(permissions)?$skiptoken=generated"
        default: next(2)
        }
        var script = Self.connection + [.init(Self.rootChildren, Self.list([file])), .init(Self.graphRoot, Self.root)] + check(file)
        let firstPermission = #"{"id":"first","roles":["write","read"],"expirationDateTime":"2027-01-02T12:00:00Z","hasPassword":true}"#
        script += [.init(permissions, Self.list([firstPermission], next: firstNext), exactURL: first)] + check(file)
        switch mode {
        case .wrongItem, .noProjection: break
        default:
            let id = mode == .repeatedEntry ? "first" : "second"
            let remaining: String? = switch mode {
            case .repeatedPage: next(2)
            case .pageLimit: next(3)
            default: nil
            }
            let permission = #"{"id":"\#(id)","roles":["read"],"inheritedFrom":{},"expirationDateTime":"2027-01-01T12:00:00Z","hasPassword":false}"#
            script.append(.init(permissions, Self.list([permission], next: remaining), exactURL: next(2)))
            if mode != .repeatedEntry {
                let current = switch mode {
                case .changed: file.replacingOccurrences(of: "selected-version", with: "changed")
                case .complete: String(file.dropLast()) + #", "publication":{"level":"checkout"}}"#
                default: file
                }
                script += check(current)
            }
            if mode == .pageLimit {
                for index in 3...4 {
                    let date = index == 3 ? "0001-01-01T00:00:00Z" : "invalid"
                    let row = #"{"id":"id-\#(index)","roles":["owner"],"expirationDateTime":"\#(date)","hasPassword":"unknown"}"#
                    script += [.init(permissions, Self.list([row], next: next(index + 1)),
                        exactURL: next(index))] + check(file)
                }
            }
        }
        let wire = Script(script), session = Self.session(wire)
        let auth = try OneDriveConsent.generated()
        let page = try await session.connect(auth.consent, callback: auth.callback)
        let item = try #require(page.items.first)
        switch mode {
        case .repeatedEntry:
            await #expect(throws: OneDriveFailure.unexpectedReply) { try await session.checkSharing(item, in: page) }
        case .changed:
            await #expect(throws: OneDriveFailure.changed) { try await session.checkSharing(item, in: page) }
        default:
            let report = try await session.checkSharing(item, in: page)
            #expect(report.publication == (mode == .complete ? .checkedOut : nil))
            let readCount = mode == .wrongItem || mode == .noProjection ? 0 : 1
            let otherCount = mode == .pageLimit ? 2 : 0
            #expect(report.count == 1 + readCount + otherCount && report.canEdit == 1 && report.canRead == readCount)
            #expect(report.reportedInherited == readCount && report.other == otherCount && report.hasMore == (mode != .complete))
            #expect(report.reportedExpirations == 1 + readCount && report.reportedPasswordProtection == 1)
            #expect(report.firstReportedExpiration?.formatted(.iso8601)
                == (readCount == 1 ? "2027-01-01T12:00:00Z" : "2027-01-02T12:00:00Z"))
        }
        #expect(await wire.remaining == 0)
        #expect(await wire.folderWrites == 0)
        #expect(await wire.uploadedBodies == 0)
    }

    enum FolderTabCase: CaseIterable, Sendable { case opened, cancelled, movedDuringList }

    @Test func reportsOnlyValidDirectFolderCounts() async throws {
        let values = ["7", "0", "-1", "2147483648", "\"two\"", "null"]
        let folders = values.enumerated().map { index, value in
            Self.folder.replacingOccurrences(of: Self.folderID, with: Self.driveID + "!\(300 + index)")
                .replacingOccurrences(of: "Reports", with: "Folder \(index)")
                .replacingOccurrences(of: #""folder":{}"#, with: #""folder":{"childCount":\#(value)}"#)
        }
        let pending = Self.folder.replacingOccurrences(of: "Reports", with: "Pending")
            .replacingOccurrences(of: #""folder":{}"#, with: #""folder":{"childCount":5},"pendingOperations":{}"#)
        let wire = Script(Self.connection + [
            .init(Self.rootChildren, Self.list(folders + [pending, Self.file])), .init(Self.graphRoot, Self.root),
        ])
        let session = Self.session(wire), auth = try OneDriveConsent.generated()
        let page = try await session.connect(auth.consent, callback: auth.callback)
        let items = page.items.filter { $0.name.hasPrefix("Folder ") }.sorted { $0.name < $1.name }
        #expect(items.map(\.reportedChildCount) == [7, 0, nil, nil, nil, nil])
        #expect(page.items.count == 8 && page.items.filter { !$0.name.hasPrefix("Folder ") }.allSatisfy { $0.reportedChildCount == nil })
        #expect(await wire.remaining == 0)
    }

    @Test(arguments: FolderTabCase.allCases)
    func checksOneDriveFolderIdentityAndKeepsTheNewTabIndependent(_ mode: FolderTabCase) async throws {
        let selected = Self.checkedChild()
        let listing = selected + [.init(Self.child + "/children", Self.list([]))] + selected
        var steps = Self.connection + [.init(Self.rootChildren, Self.list([Self.folder, Self.file])), .init(Self.graphRoot, Self.root)]
        switch mode {
        case .opened: steps += listing + listing
        case .cancelled: break
        case .movedDuringList:
            let changed = Self.folder.replacingOccurrences(of: "Reports", with: "Moved Reports")
            steps += selected + [.init(Self.child + "/children", Self.list([]))] + Self.checkedChild(changed)
        }
        let wire = Script(steps), session = Self.session(wire)
        let auth = try OneDriveConsent.generated()
        let origin = try await session.connect(auth.consent, callback: auth.callback)
        let folder = try #require(origin.items.first), file = try #require(origin.items.last)
        #expect(origin.canOpenFolderInNewTab(folder) && !origin.canOpenFolderInNewTab(file))
        await #expect(throws: OneDriveFailure.changed) { try await session.openFolderInNewTab(file, in: origin) }
        if mode == .opened {
            let branch = try await session.openFolderInNewTab(folder, in: origin)
            #expect(branch.matches(folder, from: origin) && !branch.matches(file, from: origin))
            #expect(!branch.page.canCreateFolder && branch.page.path.map(\.name) == ["OneDrive", "Reports"])
            await #expect(throws: OneDriveFailure.changed) { try await session.list(branch.page.folder) }
            await session.disconnect()
            let refreshed = try await branch.session.list(branch.page.folder)
            #expect(refreshed.folder == branch.page.folder && refreshed.id != branch.page.id && refreshed.items.isEmpty)
            await branch.session.disconnect()
        } else {
            await #expect(throws: OneDriveFailure.changed) {
                try await session.openFolderInNewTab(folder, in: origin) { mode != .cancelled }
            }
        }
        #expect(await wire.remaining == 0)
    }

    enum SpecialFolderCase: CaseIterable, Sendable { case nested, missing, otherDrive, changedAlias, movedAncestor, cancelled }

    @Test(arguments: SpecialFolderCase.allCases)
    func opensOnlyTheCheckedOneDriveAliasInTheExistingPersonalDrive(_ mode: SpecialFolderCase) async throws {
        let aliasAddress = "/v1.0/me/drive/special/documents"
        let id = Self.driveID + "!321"
        let folderAddress = "/v1.0/drives/\(Self.driveID)/items/\(id)"
        let special = #"{"id":"\#(id)","name":"Mes documents","folder":{},"specialFolder":{"name":"documents"},"parentReference":{"id":"\#(Self.folderID)","driveId":"\#(Self.driveID)"}}"#
        let trail = Self.checkedChild() + [.init(folderAddress, special)]
        var steps = Self.connection + [.init(Self.rootChildren, Self.list([Self.folder])), .init(Self.graphRoot, Self.root)]
        switch mode {
        case .cancelled: break
        case .missing: steps.append(.init(aliasAddress, "{}", status: 404))
        case .otherDrive:
            steps.append(.init(aliasAddress, special.replacingOccurrences(of: "\"driveId\":\"\(Self.driveID)\"", with: "\"driveId\":\"outside\"")))
        case .nested, .changedAlias, .movedAncestor:
            steps += [.init(aliasAddress, special), .init(Self.child, Self.folder)] + trail
            steps += [.init(folderAddress + "/children", Self.list([]))] + trail
            steps.append(.init(aliasAddress, mode == .changedAlias ? special.replacingOccurrences(of: id, with: Self.driveID + "!322") : special))
            if mode == .nested { steps += trail }
            if mode == .movedAncestor { steps += Self.checkedChild(Self.folder.replacingOccurrences(of: "Reports", with: "Moved")) }
        }
        let wire = Script(steps), session = Self.session(wire)
        let auth = try OneDriveConsent.generated()
        let root = try await session.connect(auth.consent, callback: auth.callback)
        switch mode {
        case .nested:
            let page = try await session.openSpecialFolder(.documents, in: root)
            #expect(page.path.map(\.name) == ["OneDrive", "Reports", "Mes documents"] && page.items.isEmpty)
            #expect(page.folder.connectionID == root.folder.connectionID && page.reconnectIdentity == root.reconnectIdentity && !page.canCreateFolder)
            await #expect(throws: OneDriveFailure.changed) { try await session.openSpecialFolder(.documents, in: root) }
        case .missing, .otherDrive:
            await #expect(throws: OneDriveFailure.specialFolderUnavailable) { try await session.openSpecialFolder(.documents, in: root) }
        case .changedAlias, .movedAncestor, .cancelled:
            await #expect(throws: OneDriveFailure.changed) { try await session.openSpecialFolder(.documents, in: root) { mode != .cancelled } }
        }
        #expect(await wire.remaining == 0)
        #expect(await wire.folderWrites == 0)
        #expect(await wire.uploadedBodies == 0)
    }
    #endif

    @Test func consumerCodeGrantIsExactAndHasNoOfflineScopeOrSecret() throws {
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        let consent = try OneDriveConsent(clientID: "722790c5-cebe-4bd4-9dda-bf35a69c01d1",
            state: "generated-state", verifier: verifier)
        let url = try #require(URLComponents(url: consent.authorizationURL, resolvingAgainstBaseURL: false))
        let query = Dictionary(uniqueKeysWithValues: try #require(url.queryItems).map { ($0.name, $0.value) })
        let redirect = "msauth.local.macexplorer.development://auth"
        #expect(url.host == "login.microsoftonline.com" && url.path == "/common/oauth2/v2.0/authorize")
        #expect(query["redirect_uri"] == redirect && query["scope"] == OneDriveConsent.scope)
        #expect(query["code_challenge"] == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        #expect(query["code_challenge_method"] == "S256" && query["prompt"] == "select_account")
        let valid = try #require(URL(string: redirect + "?code=a%2Bb&state=generated-state&session_state=opaque"))
        let request = try consent.tokenRequest(for: valid)
        let body = try #require(request.httpBody.flatMap { String(data: $0, encoding: .utf8) })
        #expect(request.url == OneDriveConsent.tokenEndpoint && request.httpMethod == "POST")
        #expect(body.contains("code=a%2Bb") && body.contains("code_verifier=" + verifier))
        #expect(!body.contains("client_secret") && !body.contains("offline_access"))
        let trailingSlash = try #require(URL(string: redirect + "/?code=ok&state=generated-state&session_state=opaque"))
        #expect((try? consent.tokenRequest(for: trailingSlash)) != nil)
        let emptyFragment = try #require(URL(string: redirect + "?code=ok&state=generated-state#"))
        #expect((try? consent.tokenRequest(for: emptyFragment)) != nil)
        for invalid in [
            redirect + "/extra?code=ok&state=generated-state",
            redirect + "?code=ok&state=generated-state#access_token=bad",
            redirect + "?code=ok&state=another-state",
            redirect + "?code=one&code=two&state=generated-state",
            redirect + "?code=ok&state=generated-state&access_token=unwanted",
            "msauth.local.macexplorer.preview://auth?code=ok&state=generated-state",
        ] {
            let callback = try #require(URL(string: invalid))
            #expect(throws: OneDriveFailure.invalidCallback) { try consent.tokenRequest(for: callback) }
        }
        let preview = try OneDriveConsent(clientID: consent.clientID, state: "generated-state", verifier: verifier,
            registration: .preview)
        let previewRedirect = "msauth.local.macexplorer.preview://auth"
        let previewURL = try #require(URLComponents(url: preview.authorizationURL, resolvingAgainstBaseURL: false))
        #expect(previewURL.queryItems?.first(where: { $0.name == "redirect_uri" })?.value == previewRedirect)
        let previewReturn = try #require(URL(string: previewRedirect + "?code=ok&state=generated-state"))
        let previewRequest = try preview.tokenRequest(for: previewReturn)
        #expect(previewRequest.httpBody.flatMap { String(data: $0, encoding: .utf8) }?.contains("msauth.local.macexplorer.preview") == true)
        #expect(throws: OneDriveFailure.invalidCallback) { try preview.tokenRequest(for: valid) }
        #expect(!OneDriveConsent.validClientID("00000000-0000-0000-0000-000000000000"))
    }

    #if DEBUG
    @Test func readsOnlyTheExistingPersonalDriveAndChecksTheExactChild() async throws {
        let remote = Self.file.replacingOccurrences(of: "\"file\":{}", with: "\"file\":{},\"remoteItem\":{}")
        let childFile = Self.file.replacingOccurrences(of: "\"id\":\"\(Self.rootID)\",\"driveId\"",
                                                        with: "\"id\":\"\(Self.folderID)\",\"driveId\"")
        let next = "https://graph.microsoft.com\(Self.rootChildren)?$skiptoken=generated%2Bpage"
        let script = Script(Self.connection + [
            .init(Self.rootChildren, Self.list([Self.folder, remote], next: next)),
            .init(Self.rootChildren, Self.list([Self.file]), exactURL: next),
            .init(Self.graphRoot, Self.root),
            .init(Self.graphRoot, Self.root), .init(Self.child, Self.folder),
            .init(Self.child + "/children", Self.list([childFile])),
            .init(Self.graphRoot, Self.root), .init(Self.child, Self.folder),
        ])
        let session = Self.session(script)
        let signIn = try OneDriveConsent.generated()
        let root = try await session.connect(signIn.consent, callback: signIn.callback)
        #expect(root.folder.isRoot && root.isIncomplete)
        #expect(root.items.map(\.name) == ["Reports", "Budget.txt"])
        let selected = try #require(root.items.first)
        let child = try await session.openFolder(selected, in: root)
        #expect(child.path.map(\.name) == ["OneDrive", "Reports"])
        #expect(child.items.first?.byteCount == 12 && !child.isIncomplete)
        await #expect(throws: OneDriveFailure.changed) { try await session.openFolder(selected, in: root) }
        await session.disconnect()
        await #expect(throws: OneDriveFailure.changed) { try await session.list(root.folder) }
        #expect(await script.remaining == 0)
    }

    @Test func refusesALargerGrantOrAnyNonPersonalDriveBeforeListing() async throws {
        let consent = try OneDriveConsent.generated()
        let broad = Script([.init(OneDriveConsent.tokenEndpoint.path,
            Self.token.replacingOccurrences(of: "Files.Read", with: "Files.Read Files.ReadWrite"))])
        await #expect(throws: OneDriveFailure.incompleteGrant) {
            try await Self.session(broad).connect(consent.consent, callback: consent.callback)
        }
        #expect(await broad.remaining == 0)
        let external = Script([.init(OneDriveConsent.tokenEndpoint.path, Self.token),
            .init("/v1.0/me/drives", #"{"value":[{"id":"external","driveType":"documentLibrary"}]}"#)])
        await #expect(throws: OneDriveFailure.personalDriveUnavailable) {
            try await Self.session(external).connect(consent.consent, callback: consent.callback)
        }
        #expect(await external.remaining == 0)
    }

    @Test func supportsBusinessWorkOrSchoolDriveWithEntraScopesAndSharePointURLs() async throws {
        let businessDriveID = "b!ContosoWorkDrive123"
        let businessRootID = "01WORKROOTID123456"
        let businessRoot = #"{"id":"\#(businessRootID)","name":"root","root":{},"folder":{"childCount":0},"parentReference":{"driveId":"\#(businessDriveID)","driveType":"business"}}"#
        let entraToken = #"{"token_type":"Bearer","scope":"User.Read https://graph.microsoft.com/Files.ReadWrite offline_access","expires_in":3600,"access_token":"generated-token","refresh_token":"work-refresh-token"}"#
        let drivesReply = #"{"value":[{"id":"\#(businessDriveID)","driveType":"business","owner":{"user":{"displayName":"Alex (Contoso)"}},"quota":{"used":512,"total":1024,"remaining":512,"state":"normal"}},{"id":"b!SharedTeamSite","driveType":"documentLibrary"}]}"#
        let script = Script([
            .init(OneDriveConsent.tokenEndpoint.path, entraToken,
                  consentScope: OneDriveConsent.requestedScope(allowsChanges: true, remembersSignIn: true)),
            .init("/v1.0/me/drives", drivesReply),
            .init("/v1.0/drives/\(businessDriveID)/root", businessRoot),
            .init("/v1.0/drives/\(businessDriveID)/root", businessRoot),
            .init("/v1.0/drives/\(businessDriveID)/items/\(businessRootID)/children", #"{"value":[]}"#),
            .init("/v1.0/drives/\(businessDriveID)/root", businessRoot),
            .init("/v1.0/drives/\(businessDriveID)", #"{"id":"\#(businessDriveID)","driveType":"business","quota":{"used":512,"total":1024,"remaining":512,"state":"normal"}}"#),
        ])
        let session = Self.session(script)
        let signIn = try OneDriveConsent.generated(allowingChanges: true, rememberingSignIn: true)
        let page = try await session.connect(signIn.consent, callback: signIn.callback)
        #expect(page.driveKind == .business)
        #expect(page.accountDisplayName == "Alex (Contoso)")
        let storage = try await session.checkStorage(in: page)
        #expect(storage.used == 512 && storage.total == 1024)
        #expect(OneDriveGraph.isUploadAddress(URL(string: "https://contoso-my.sharepoint.com/personal/alex_contoso_com/_api/v2.0/drives/b!1/items/01/uploadSession?guid=1")!))
        #expect(OneDriveGraph.isConsumerContentURL(URL(string: "https://contoso-my.sharepoint.com/personal/alex_contoso_com/_layouts/15/download.aspx?tempauth=1")!))
        #expect(OneDriveGraph.isConsumerContentURL(URL(string: "https://my.microsoftpersonalcontent.com/personal/1234/_layouts/15/download.aspx?tempauth=1")!))
        #expect(OneDriveGraph.browserAddress("https://contoso-my.sharepoint.com/personal/alex_contoso_com/Documents/Spec.docx", itemID: "01ITEM", driveKind: .business) != nil)
        #expect(OneDriveGraph.browserAddress("https://evil.example.com/Documents/Spec.docx", itemID: "01ITEM", driveKind: .business) == nil)
        #expect(!OneDriveGraph.isUploadAddress(URL(string: "https://evil.example.com/_api/v2.0/uploadSession")!))
        #expect(!OneDriveGraph.isConsumerContentURL(URL(string: "https://evil.example.com/download")!))
        #expect(await script.remaining == 0)
    }

    @Test func handlesEntraMultipleBusinessDrivesAndPersonalMSAHexCasingAndQuarantinedUploads() async throws {
        // 1. Multiple business drives in /v1.0/me/drives falls back to /v1.0/me/drive
        let primaryID = "b!PrimaryWorkDrive"
        let primaryRootID = "01PRIMARYROOT123"
        let primaryRoot = #"{"id":"\#(primaryRootID)","name":"root","root":{},"folder":{"childCount":0},"parentReference":{"driveId":"\#(primaryID)","driveType":"business"}}"#
        let multiReply = #"{"value":[{"id":"b!OtherWorkDrive","driveType":"business"},{"id":"\#(primaryID)","driveType":"business"}]}"#
        let primaryReply = #"{"id":"\#(primaryID)","driveType":"business","owner":{"user":{"displayName":"Primary Org User"}}}"#
        let entraToken = #"{"token_type":"Bearer","scope":"Files.ReadWrite https://graph.microsoft.com/Files.ReadWrite User.Read","expires_in":3600,"access_token":"generated-token","refresh_token":"work-refresh-token"}"#
        let multiScript = Script([
            .init(OneDriveConsent.tokenEndpoint.path, entraToken,
                  consentScope: OneDriveConsent.requestedScope(allowsChanges: true, remembersSignIn: true)),
            .init("/v1.0/me/drives", multiReply),
            .init("/v1.0/me/drive", primaryReply),
            .init("/v1.0/drives/\(primaryID)/root", primaryRoot),
            .init("/v1.0/drives/\(primaryID)/root", primaryRoot),
            .init("/v1.0/drives/\(primaryID)/items/\(primaryRootID)/children", #"{"value":[]}"#),
            .init("/v1.0/drives/\(primaryID)/root", primaryRoot),
        ])
        let signIn = try OneDriveConsent.generated(allowingChanges: true, rememberingSignIn: true)
        let page = try await Self.session(multiScript).connect(signIn.consent, callback: signIn.callback)
        #expect(page.driveKind == .business && page.accountDisplayName == "Primary Org User")
        #expect(await multiScript.remaining == 0)

        // 2. Personal hex CID casing tolerance (uppercase in /me/drives, lowercase in parentReference)
        #expect(OneDriveGraph.matchesDriveID("a1b2c3d4e5f6", "A1B2C3D4E5F6"))
        #expect(!OneDriveGraph.matchesDriveID("b!primaryworkdrive", "b!PrimaryWorkDrive"))

        // 3. Quarantined local file (e.g. ~/Downloads / AirDrop) can be observed, validated, and read for OneDrive upload
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let file = fixture.appendingPathComponent("AirDropped.txt")
        let body = Data("quarantined upload body\n".utf8)
        try body.write(to: file, options: .withoutOverwriting)
        let quarantine = "0081;6adfa9c1;sharingd;FB757FC2-E198-44DD-834F-F60F58E133FC"
        let setStatus = quarantine.withCString { setxattr(file.path, "com.apple.quarantine", $0, strlen($0), 0, 0) }
        #expect(setStatus == 0)
        let selected = try await OneDriveUploadSelection.observe(file, excluding: [], retaining: true)
        try await selected.validate(excluding: [])
        #expect(try await selected.read(excluding: []) == body)
        #expect(getxattr(file.path, "com.apple.quarantine", nil, 0, 0, 0) > 0)

        // 4. /v1.0/me/drives returning 400/403 on School/IT Entra tenant falls back cleanly to /v1.0/me/drive
        let schoolScript = Script([
            .init(OneDriveConsent.tokenEndpoint.path, entraToken,
                  consentScope: OneDriveConsent.requestedScope(allowsChanges: true, remembersSignIn: true)),
            .init("/v1.0/me/drives", #"{"error":{"code":"invalidRequest"}}"#, status: 400),
            .init("/v1.0/me/drive", primaryReply),
            .init("/v1.0/drives/\(primaryID)/root", primaryRoot),
            .init("/v1.0/drives/\(primaryID)/root", primaryRoot),
            .init("/v1.0/drives/\(primaryID)/items/\(primaryRootID)/children", #"{"value":[]}"#),
            .init("/v1.0/drives/\(primaryID)/root", primaryRoot),
        ])
        let schoolSignIn = try OneDriveConsent.generated(allowingChanges: true, rememberingSignIn: true)
        let schoolPage = try await Self.session(schoolScript).connect(schoolSignIn.consent, callback: schoolSignIn.callback)
        #expect(schoolPage.driveKind == .business && schoolPage.accountDisplayName == "Primary Org User")
        #expect(await schoolScript.remaining == 0)

        // 5. SharePoint OData function-syntax @odata.nextLink is accepted by continuation()
        let nextLink = "https://graph.microsoft.com/v1.0/drives('\(primaryID)')/items('\(primaryRootID)')/children?$top=100&$skipToken=abc123"
        let parsedNext = try OneDriveGraph.continuation(nextLink, for: "/v1.0/drives/\(primaryID)/items/\(primaryRootID)/children", pageSize: 100)
        #expect(parsedNext.absoluteString == nextLink)
    }

    @Test func filenameSearchStaysInTheCheckedTreeAndReopensOnlyTheSameID() async throws {
        let fileID = "\(Self.driveID)!220"
        let checked = #"{"id":"\#(fileID)","name":"Budgèt+%.txt","file":{"hashes":{"quickXorHash":"ZiX1M8koW8DWm5glGcET3FAGIsg="}},"eTag":"item-search-version","cTag":"data-search-version","size":24,"parentReference":{"id":"\#(Self.folderID)","driveId":"\#(Self.driveID)"}}"#
        let replaced = checked.replacingOccurrences(of: fileID, with: "\(Self.driveID)!221")
        let foreign = checked.replacingOccurrences(of: "\"file\":", with: "\"remoteItem\":{},\"file\":")
        let next = "https://graph.microsoft.com\(Self.rootChildren)?$skiptoken=generated-search"
        let root = Script.Step(Self.graphRoot, Self.root)
        let child = Script.Step(Self.child, Self.folder)
        func listing(_ file: String) -> [Script.Step] {
            [root, child, .init(Self.child + "/children", Self.list([file])), root, child]
        }
        let phases: [[Script.Step]] = [
            Self.connection, [.init(Self.rootChildren, Self.list([Self.folder])), root,
                root, .init(Self.rootChildren, Self.list([Self.folder], next: next)), root],
            listing(foreign), [root], [root, .init(Self.rootChildren, Self.list([Self.folder])), root],
            listing(checked), [root], listing(replaced), listing(checked),
        ]
        let script = Script(Array(phases.joined()))
        let session = Self.session(script)
        let consent = try OneDriveConsent.generated()
        let displayed = try await session.connect(consent.consent, callback: consent.callback)
        #expect(!OneDriveSession.acceptsNameSearch(" ../elsewhere "))
        let partial = try await session.findNames("BUDGET+%", in: displayed)
        #expect(partial.isIncomplete && partial.items.isEmpty && partial.folder.nameSearch == "BUDGET+%")
        let current = try await session.list(partial.folder)
        #expect(current.items.map(\.name) == ["Budgèt+%.txt"] && !current.isIncomplete && !current.canCreateFolder)
        let item = try #require(current.items.first)
        #expect(item.containingPath == "OneDrive › Reports" && !item.canDownload && !item.canReadText && !item.canRename)
        await #expect(throws: OneDriveFailure.unsupportedFile) { try await session.readText(item, in: current) }
        await #expect(throws: OneDriveFailure.changed) { try await session.openContainingFolder(item, in: current) }
        let opened = try await session.openContainingFolder(item, in: current)
        #expect(opened.page.folder.name == "Reports" && opened.page.items.first?.id == opened.selectedID)
        #expect(opened.page.items.first?.canDownload == true)
        #expect(await script.remaining == 0)
        #expect(await script.folderWrites == 0)
    }

    @Test func explicitSavedSignInPreservesItsGrantAndRotatesOnlyAfterTheSamePersonalRoot() async throws {
        let backend = GeneratedLoginKeychain()
        let clientID = "722790c5-cebe-4bd4-9dda-bf35a69c01d1"
        let vault = try OneDriveSavedSignIn(clientID: clientID, backend: backend)
        let consent = try OneDriveConsent.generated(allowingChanges: true, rememberingSignIn: true)
        let storageScope = OneDriveConsent.changesScope + " offline_access"
        let rootListing: [Script.Step] = [.init(Self.rootChildren, Self.list([])), .init(Self.graphRoot, Self.root)]
        let binding = URLComponents(url: consent.consent.authorizationURL, resolvingAgainstBaseURL: false)
        #expect(binding?.queryItems?.first(where: { $0.name == "scope" })?.value == storageScope)
        let activated = Script(Self.remembered(refresh: "first-generated", prior: nil) + rootListing)
        let session = Self.session(activated)
        #expect(try await vault.hasSavedSignIn() == false)
        let initial = try await session.connect(consent.consent, callback: consent.callback, nickname: "  Personal backup  ")
        #expect(initial.canCreateFolder && initial.connectionNickname == "Personal backup")
        #expect(initial.storageAtSignIn?.used == 1_000 && initial.storageAtSignIn?.total == 4_000)
        try await session.rememberSignIn(in: vault)
        #expect(try await vault.hasSavedSignIn())
        let shortcut = try #require(try await vault.savedShortcut())
        #expect(shortcut.nickname == "Personal backup" && backend.credentialReadCount == 0)
        #expect(try await session.matchesSavedAccount(shortcut, in: vault))
        await session.disconnect()
        #expect(await activated.remaining == 0)

        let old = try await vault.load()
        let reconnected = Script(Self.remembered(refresh: "rotated-generated", prior: "first-generated") + rootListing)
        let restored = try await Self.session(reconnected).connectSaved(from: vault, matching: initial.reconnectIdentity, shortcut: shortcut)
        #expect(restored.canCreateFolder && initial.folder.connectionID != restored.folder.connectionID
            && initial.reconnectIdentity == restored.reconnectIdentity && restored.connectionNickname == "Personal backup")
        let current = try await vault.load()
        #expect(current.grant.refreshToken == "rotated-generated" && current.grant.account == old.grant.account
            && current.grant.nickname == "Personal backup")
        #expect(current.item.bindingDigest != old.item.bindingDigest)
        #expect(await reconnected.remaining == 0)
        let countAfterRestore = backend.credentialReadCount
        await #expect(throws: OneDriveFailure.savedSignInUnavailable) {
            try await Self.session(Script([])).connectSaved(from: vault, shortcut: shortcut)
        }
        #expect(backend.credentialReadCount == countAfterRestore)

        let unrelated = try OneDriveSavedSignIn(clientID: "ec6be888-26a1-42e5-b84e-a66bd79e7c03", backend: backend)
        #expect(try await unrelated.hasSavedSignIn() == false)
        var differentRoot = Array(Self.remembered(refresh: "wrong-generated", prior: "rotated-generated").prefix(3))
        differentRoot[2] = .init(Self.graphRoot, Self.root.replacingOccurrences(of: Self.rootID, with: "other-root"))
        let wrong = Self.session(Script(differentRoot))
        await #expect(throws: OneDriveFailure.savedAccountChanged) {
            try await wrong.connectSaved(from: vault, nickname: "Different account")
        }
        let unchanged = try await vault.load().grant
        #expect(unchanged.refreshToken == "rotated-generated" && unchanged.nickname == "Personal backup")
        let replaced = Script(Self.remembered(refresh: "third-generated", prior: "rotated-generated") + rootListing)
        let renamed = try await Self.session(replaced).connectSaved(from: vault, matching: initial.reconnectIdentity, nickname: "  Archives ")
        #expect(renamed.connectionNickname == "Archives" && renamed.reconnectIdentity == initial.reconnectIdentity)
        #expect(try await vault.load().grant.nickname == "Archives")
        #expect(try await vault.savedShortcut()?.nickname == "Archives")
        let archives = try #require(try await vault.savedShortcut())
        try await vault.rename(archives, to: "  Personal drive  ")
        let managed = try #require(try await vault.savedShortcut())
        #expect(managed.nickname == "Personal drive")
        let managedGrant = try await vault.load(matching: managed).grant
        #expect(managedGrant.refreshToken == "third-generated" && managedGrant.allowsChanges
            && managedGrant.account == current.grant.account)
        await #expect(throws: OneDriveFailure.savedSignInUnavailable) { try await vault.forget(matching: archives) }
        try await vault.forget(matching: managed)
        await #expect(throws: OneDriveFailure.savedSignInUnavailable) { try await vault.rotate(current, to: "too-late-generated") }
        #expect(try await vault.hasSavedSignIn() == false)
    }

    @Test func reconnectChecksTheOriginalAccountBeforeListingOrExchangingAnotherSavedGrant() async throws {
        let setup = try OneDriveConsent.generated()
        let root: [Script.Step] = [.init(Self.rootChildren, Self.list([])), .init(Self.graphRoot, Self.root)]
        let first = Script(Self.connection + root)
        let initial = try await Self.session(first).connect(setup.consent, callback: setup.callback)
        let fresh = try OneDriveConsent.generated()
        let good = Script(Self.connection + root)
        let resumed = try await Self.session(good).connect(fresh.consent, callback: fresh.callback, matching: initial.reconnectIdentity)
        #expect(resumed.reconnectIdentity == initial.reconnectIdentity && resumed.folder.connectionID != initial.folder.connectionID)
        #expect(await good.remaining == 0)

        var differentRoot = Array(Self.connection.prefix(3))
        differentRoot[differentRoot.count - 1] = .init(Self.graphRoot, Self.root.replacingOccurrences(of: Self.rootID, with: "other-root"))
        let wrong = Script(differentRoot)
        let different = try OneDriveConsent.generated()
        await #expect(throws: OneDriveFailure.reconnectAccountChanged) {
            try await Self.session(wrong).connect(different.consent, callback: different.callback, matching: initial.reconnectIdentity)
        }
        #expect(await wrong.remaining == 0)

        let vault = try OneDriveSavedSignIn(clientID: setup.consent.clientID, backend: GeneratedLoginKeychain())
        try await vault.remember(.init(account: Data(repeating: 7, count: 32), refreshToken: "other-generated-token", allowsChanges: false))
        let saved = Script([])
        await #expect(throws: OneDriveFailure.reconnectAccountChanged) {
            try await Self.session(saved).connectSaved(from: vault, matching: initial.reconnectIdentity)
        }
        #expect(try await vault.load().grant.refreshToken == "other-generated-token")
    }

    @Test func unsolicitedRefreshAndBroaderGrantAreRefusedBeforeDriveDiscovery() async throws {
        let ordinary = try OneDriveConsent.generated()
        let remember = try OneDriveConsent.generated(rememberingSignIn: true)
        let offered = #"{"token_type":"Bearer","scope":"Files.Read","expires_in":900,"access_token":"generated-token","refresh_token":"unsolicited"}"#
        let broader = offered.replacingOccurrences(of: "Files.Read", with: "Files.Read Files.ReadWrite")
        let one = Script([.init(OneDriveConsent.tokenEndpoint.path, offered)])
        await #expect(throws: OneDriveFailure.incompleteGrant) {
            try await Self.session(one).connect(ordinary.consent, callback: ordinary.callback)
        }
        let two = Script([.init(OneDriveConsent.tokenEndpoint.path, broader)])
        await #expect(throws: OneDriveFailure.incompleteGrant) {
            try await Self.session(two).connect(remember.consent, callback: remember.callback)
        }
        #expect(await one.remaining == 0)
        #expect(await two.remaining == 0)
    }

    @Test func displaysUnifiedStorageOnlyForTheConnectedPersonalDrive() async throws {
        let drive = "/v1.0/drives/\(Self.driveID)"
        let quota = #"{"id":"\#(Self.driveID)","driveType":"personal","quota":{"used":1100,"total":1000,"remaining":0,"deleted":420,"state":"exceeded"}}"#
        let partial = #"{"id":"\#(Self.driveID)","driveType":"personal","quota":{"remaining":900,"state":"future"}}"#
        let script = Script(Self.connection + [
            .init(Self.rootChildren, Self.list([])), .init(Self.graphRoot, Self.root),
            .init(drive, quota), .init(drive, partial), .init(drive, quota.replacingOccurrences(of: "420", with: "-1")),
            .init(drive, quota.replacingOccurrences(of: Self.driveID, with: "different")),
        ])
        let session = Self.session(script)
        let consent = try OneDriveConsent.generated()
        let page = try await session.connect(consent.consent, callback: consent.callback)
        #expect(!page.canCreateFolder)
        #expect(try await session.checkStorage(in: page) == .init(used: 1100, remaining: 0, total: 1000,
            recycleBinBytes: 420, state: .exceeded))
        #expect(try await session.checkStorage(in: page) == .init(used: nil, remaining: 900, total: nil,
            recycleBinBytes: nil, state: nil))
        await #expect(throws: OneDriveFailure.unexpectedReply) { try await session.checkStorage(in: page) }
        await #expect(throws: OneDriveFailure.changed) { try await session.checkStorage(in: page) }
        #expect(await script.remaining == 0)
        #expect(await script.folderWrites == 0)
    }

    @Test func renameSendsOneConditionalNameOnlyPatchAndRechecksTheSameFile() async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = OneDrivePublicationHistory(stateDirectory: directory)
        let new = "Renamed.txt"
        let original = Self.renameRow()
        let renamed = Self.renameRow(name: new, tag: "item-two")
        let rootListing: [Script.Step] = [.init(Self.rootChildren, Self.list([original])), .init(Self.graphRoot, Self.root)]
        let checks = Self.renameChecks(target: new, current: original)
        let submission = Script.Step(Self.renamePath, renamed, renameName: new)
        let script = Script(Self.connection(allowingChanges: true) + rootListing + checks + checks
            + [submission] + Self.renameReadback(new: new, found: renamed))
        let consent = try OneDriveConsent.generated(allowingChanges: true)
        let session = Self.session(script)
        let initial = try await session.connect(consent.consent, callback: consent.callback)
        let selected = try #require(initial.items.first)
        #expect(selected.canRename)
        #expect(try await session.renameFile(selected, to: new, in: initial, history: history) == .renamed)
        #expect(try await session.pendingPublications(in: initial, history: history).isEmpty)
        #expect(await script.renameWrites == 1)
        #expect(await script.remaining == 0)
    }

    @Test func renameRefusesAChangedTagAndKeepsUnconfirmedReceiptAcrossReadOnlyReconnect() async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = OneDrivePublicationHistory(stateDirectory: directory)
        let new = "Renamed.txt"
        let original = Self.renameRow()
        let renamed = Self.renameRow(name: new, tag: "item-two")
        let rootListing: [Script.Step] = [.init(Self.rootChildren, Self.list([original])), .init(Self.graphRoot, Self.root)]
        let checks = Self.renameChecks(target: new, current: original)
        let baseline = Self.connection(allowingChanges: true) + rootListing + checks + checks
        for status in [412, 503] {
            let script = Script(baseline + [.init(Self.renamePath, "", status: status, renameName: new)])
            let writable = try OneDriveConsent.generated(allowingChanges: true)
            let session = Self.session(script)
            let page = try await session.connect(writable.consent, callback: writable.callback)
            let item = try #require(page.items.first)
            let outcome = try await session.renameFile(item, to: new, in: page, history: history)
            #expect(outcome == (status == 412 ? .changed : .needsReview))
            #expect(try await session.pendingPublications(in: page, history: history).count == (status == 412 ? 0 : 1))
            #expect(await script.renameWrites == 1)
            #expect(await script.remaining == 0)
        }
        let listed: [Script.Step] = [.init(Self.rootChildren, Self.list([renamed])), .init(Self.graphRoot, Self.root)]
        let coldScript = Script(Self.connection + listed + Self.renameReadback(new: new, found: renamed))
        let cold = Self.session(coldScript)
        let auth = try OneDriveConsent.generated()
        let page = try await cold.connect(auth.consent, callback: auth.callback)
        #expect(try await cold.hasLocalActivity(in: page, history: history))
        let pending = try await cold.pendingPublications(in: page, history: history)
        let record = try #require(pending.first)
        #expect(record.title.contains("Budget.txt") && record.title.contains(new))
        let item = try #require(page.items.first)
        await #expect(throws: OneDriveFailure.changesUnavailable) { try await cold.renameFile(item, to: "Again.txt", in: page, history: history) }
        #expect(try await cold.checkPublication(record, in: page, history: history) == .renamedFileVisible)
        try await cold.clearPublication(record, in: page, history: history)
        #expect(try await cold.pendingPublications(in: page, history: history).isEmpty)
        #expect(try await cold.hasLocalActivity(in: page, history: history) == false)
        #expect(await coldScript.renameWrites == 0)
        #expect(await coldScript.remaining == 0)
    }

    enum FolderRenameResult: Sendable, CaseIterable {
        case verified, missingContentTag, changedBefore, staleCondition, lateConflict, lostResponse, changedAfter, replacedReceipt
    }

    @Test(arguments: FolderRenameResult.allCases)
    func renameOneDriveFolderUsesConditionalNameOnlyPatchAndColdReview(_ result: FolderRenameResult) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let history = OneDrivePublicationHistory(stateDirectory: state)
        let new = "Planning"
        let oldSlot = Self.graphRoot + ":/Reports", newSlot = Self.graphRoot + ":/" + new
        let root = Script.Step(Self.graphRoot, Self.root)
        let source = Self.folder.replacingOccurrences(of: #""folder":{}"#, with: #""folder":{},"eTag":"\"item-one\"","cTag":"contents-one""#)
        let renamed = source.replacingOccurrences(of: "Reports", with: new).replacingOccurrences(of: "item-one", with: "item-two")
        let earlyChange = source.replacingOccurrences(of: "contents-one", with: "contents-two")
        let laterChange = renamed.replacingOccurrences(of: "contents-one", with: "contents-two")
        let unversioned = source.replacingOccurrences(of: #","cTag":"contents-one""#, with: "")
        let vacancy = Script.Step(newSlot, "", status: 404)
        let checks = [root, .init(oldSlot, source), vacancy, root, .init(Self.child, source)]
        let checksThenChange = [root, .init(oldSlot, source), vacancy, root, .init(Self.child, earlyChange)]
        let readback: (String) -> [Script.Step] = { row in
            [root, .init(oldSlot, "", status: 404), .init(newSlot, row), .init(Self.child, row), root]
        }
        let current = result == .missingContentTag ? unversioned : source
        var steps = Self.connection(allowingChanges: true) + [.init(Self.rootChildren, Self.list([current])), root]
        switch result {
        case .missingContentTag: break
        case .changedBefore: steps += checks + checksThenChange
        case .staleCondition: steps += checks + checks + [.init(Self.child, "", status: 412, renameName: new)]
        case .lateConflict:
            let neighbor = renamed.replacingOccurrences(of: Self.folderID, with: Self.driveID + "!112")
            let conflict = Script.Step(Self.child, #"{"error":{"code":"nameAlreadyExists"}}"#, status: 409, renameName: new)
            steps += checks + checks + [conflict, root, .init(oldSlot, source), .init(newSlot, neighbor), .init(Self.child, source), root]
        case .lostResponse, .replacedReceipt: steps += checks + checks + [.init(Self.child, "", status: 503, renameName: new)]
        case .changedAfter: steps += checks + checks + [.init(Self.child, renamed, renameName: new)] + readback(laterChange)
        case .verified: steps += checks + checks + [.init(Self.child, renamed, renameName: new)] + readback(renamed)
        }
        let wire = Script(steps)
        let auth = try OneDriveConsent.generated(allowingChanges: true)
        let session = OneDriveSession(generatedRequest: { request, limit in
            let reply = try await wire.send(request, limit: limit)
            if result == .replacedReceipt, request.httpMethod == "GET", await wire.remaining == 1 {
                try Self.replaceStoredPublication(in: state)
            }
            return reply
        })
        let page = try await session.connect(auth.consent, callback: auth.callback)
        let selected = try #require(page.items.first)
        #expect(selected.isFolder && selected.canRename == (result != .missingContentTag))
        await #expect(throws: OneDriveFailure.changed) { try await session.renameFile(selected, to: new, in: page, history: history) }
        let request = { try await session.renameFolder(selected, to: new, in: page, history: history) }
        switch result {
        case .missingContentTag, .changedBefore: await #expect(throws: OneDriveFailure.changed) { try await request() }
        case .staleCondition: #expect(try await request() == .changed)
        case .lateConflict: #expect(try await request() == .nameInUse)
        case .verified: #expect(try await request() == .renamed)
        case .lostResponse, .changedAfter: #expect(try await request() == .needsReview)
        case .replacedReceipt: #expect(try await request() == .stoppedWithLocalRecord)
        }
        let noWrite = [.missingContentTag, .changedBefore, .replacedReceipt].contains(result)
        #expect(await wire.renameWrites == (noWrite ? 0 : 1))
        #expect(await wire.remaining == (result == .replacedReceipt ? 1 : 0))
        #expect(await wire.trashWrites == 0)
        let requiresReview = result == .lostResponse || result == .changedAfter
        #expect(try await session.pendingPublications(in: page, history: history).count
            == (requiresReview || result == .replacedReceipt ? 1 : 0))
        await session.disconnect()
        guard requiresReview else { return }
        let observed = result == .changedAfter ? laterChange : renamed
        let coldWire = Script(Self.connection + [.init(Self.rootChildren, Self.list([observed])), root] + readback(observed))
        let cold = Self.session(coldWire)
        let readOnly = try OneDriveConsent.generated()
        let browsing = try await cold.connect(readOnly.consent, callback: readOnly.callback)
        let record = try #require(try await cold.pendingPublications(in: browsing, history: history).first)
        #expect(record.intent.version == 8 && record.title == "Rename Folder · Reports → Planning")
        #expect(try await cold.checkPublication(record, in: browsing, history: history)
            == (result == .changedAfter ? .renameUncertain : .renamedFolderVisible))
        #expect(await coldWire.renameWrites == 0)
        #expect(await coldWire.remaining == 0)
        await cold.disconnect()
    }

    enum NestedRenameResult: Sendable, CaseIterable { case verified, occupied, parentChanged, lostResponse }

    @Test(arguments: NestedRenameResult.allCases)
    func nestedRenameBindsTheOriginalFolderAndRetainsItsColdReview(_ result: NestedRenameResult) async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = OneDrivePublicationHistory(stateDirectory: directory)
        let name = "Renamed.txt"
        let oldRoute = Self.child + ":/Budget.txt", newRoute = Self.child + ":/" + name
        let original = Self.renameRow().replacingOccurrences(of: "\"id\":\"\(Self.rootID)\",\"driveId\"",
            with: "\"id\":\"\(Self.folderID)\",\"driveId\"")
        let renamed = original.replacingOccurrences(of: "Budget.txt", with: name)
            .replacingOccurrences(of: "item-one", with: "item-two")
        let route = Self.checkedChild()
        let opened = route + [.init(Self.child + "/children", Self.list([original]))] + route
        let checks = route + [.init(oldRoute, original), .init(newRoute, "", status: 404)] + route + [.init(Self.renamePath, original)]
        let readback = route + [.init(oldRoute, "", status: 404), .init(newRoute, renamed), .init(Self.renamePath, renamed)] + route
        var steps = Self.connection(allowingChanges: true) + Self.listingWithChild + opened
        switch result {
        case .verified:
            steps += checks + checks + [.init(Self.renamePath, renamed, renameName: name)] + readback
        case .parentChanged:
            let replaced = Self.folder.replacingOccurrences(of: "Reports", with: "Moved")
            steps += checks + Self.checkedChild(replaced)
        case .occupied:
            let occupant = renamed.replacingOccurrences(of: "!102", with: "!103")
            steps += route + [.init(oldRoute, original), .init(newRoute, occupant)]
        case .lostResponse:
            steps += checks + checks + [.init(Self.renamePath, "", status: 503, renameName: name)]
        }
        let script = Script(steps)
        let session = Self.session(script)
        let writable = try OneDriveConsent.generated(allowingChanges: true)
        let root = try await session.connect(writable.consent, callback: writable.callback)
        let page = try await session.openFolder(#require(root.items.first), in: root)
        let item = try #require(page.items.first)
        let rename = { try await session.renameFile(item, to: name, in: page, history: history) }
        switch result {
        case .verified: #expect(try await rename() == .renamed)
        case .occupied: await #expect(throws: OneDriveFailure.nameInUse) { try await rename() }
        case .parentChanged: await #expect(throws: OneDriveFailure.changed) { try await rename() }
        case .lostResponse: #expect(try await rename() == .needsReview)
        }
        #expect(await script.renameWrites == (result == .verified || result == .lostResponse ? 1 : 0))
        #expect(await script.remaining == 0)
        let pending = try await session.pendingPublications(in: page, history: history)
        #expect(pending.count == (result == .lostResponse ? 1 : 0))
        await session.disconnect()
        if result == .lostResponse {
            let coldScript = Script(Self.connection + Self.listingWithChild + readback)
            let cold = Self.session(coldScript)
            let readOnly = try OneDriveConsent.generated()
            let root = try await cold.connect(readOnly.consent, callback: readOnly.callback)
            let rows = try await cold.pendingPublications(in: root, history: history)
            let record = try #require(rows.first)
            #expect(record.title == "Rename · Reports / Budget.txt → Renamed.txt" && record.intent.version == 6)
            #expect(try await cold.checkPublication(record, in: root, history: history) == .renamedFileVisible)
            #expect(await coldScript.renameWrites == 0)
            #expect(await coldScript.remaining == 0)
            await cold.disconnect()
        }
    }

    enum PaneMoveResult: Sendable, CaseIterable {
        case verified, intoRoot, occupied, lateConflict, sharedLate, retiredVisit, staleTag, lostResponse, changedAfter, replacedReceipt
    }

    @Test(arguments: PaneMoveResult.allCases)
    func movesOneDriveFileBetweenCheckedPanesWithOneConditionalRequest(_ result: PaneMoveResult) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let history = OneDrivePublicationHistory(stateDirectory: state)
        let intoRoot = result == .intoRoot
        let sourceParent = intoRoot ? Self.folderID : Self.rootID
        let targetParent = intoRoot ? Self.rootID : Self.folderID
        let oldSlot = (intoRoot ? Self.child : Self.graphRoot) + ":/Budget.txt"
        let newSlot = (intoRoot ? Self.graphRoot : Self.child) + ":/Budget.txt"
        let source = Self.renameRow().replacingOccurrences(of: "\"id\":\"\(Self.rootID)\",\"driveId\"",
            with: "\"id\":\"\(sourceParent)\",\"driveId\"")
        let moved = Self.renameRow(tag: "item-two").replacingOccurrences(of: "\"id\":\"\(Self.rootID)\",\"driveId\"",
            with: "\"id\":\"\(targetParent)\",\"driveId\"")
        let root = Script.Step(Self.graphRoot, Self.root)
        let sourceRoute = intoRoot ? Self.checkedChild() : [root]
        let targetRoute = intoRoot ? [root] : Self.checkedChild()
        let originListing = intoRoot
            ? Self.listingWithChild + sourceRoute + [.init(Self.child + "/children", Self.list([source]))] + sourceRoute
            : [.init(Self.rootChildren, Self.list([source])), root]
        let receiverListing = intoRoot ? [.init(Self.rootChildren, Self.list([Self.folder])), root]
            : Self.listingWithChild + targetRoute + [.init(Self.child + "/children", Self.list([]))] + targetRoute
        let fixture = Self.connection(allowingChanges: true)
        let auth = try OneDriveConsent.generated(allowingChanges: true)
        let senderWire = Script(fixture + originListing)
        let sender = Self.session(senderWire)
        let senderRoot = try await sender.connect(auth.consent, callback: auth.callback)
        let origin = if intoRoot { try await sender.openFolder(#require(senderRoot.items.first), in: senderRoot) } else { senderRoot }
        let selected = try #require(origin.items.first)

        let filePermissions = Self.renamePath + "/permissions"
        let folderPermissions = "/v1.0/drives/\(Self.driveID)/items/\(targetParent)/permissions"
        let vacant = Script.Step(newSlot, "", status: 404)
        let routes = sourceRoute + targetRoute
        let sharing = [Script.Step(filePermissions, Self.list([])),
                       .init(folderPermissions, Self.list([#"{"id":"owner","roles":["owner"]}"#]))]
        let checksToSharing = routes + [.init(oldSlot, source), vacant]
        let checked = checksToSharing + sharing + routes + [.init(Self.renamePath, source)]
        let targetOccupied = moved.replacingOccurrences(of: "!102", with: "!105")
        let readback = routes + [Script.Step(oldSlot, "", status: 404), .init(newSlot, moved)]
        let verified = readback + sharing + routes + [.init(Self.renamePath, moved)]
        var traffic: [Script.Step]
        switch result {
        case .verified, .intoRoot:
            traffic = checked + checked + [.init(Self.renamePath, moved, moveParent: targetParent)] + verified
        case .occupied:
            traffic = routes + [.init(oldSlot, source), .init(newSlot, targetOccupied)]
        case .lateConflict:
            let conflict = Script.Step(Self.renamePath, #"{"error":{"code":"nameAlreadyExists"}}"#, status: 409, moveParent: targetParent)
            traffic = checked + checked + [conflict] + routes + [.init(oldSlot, source), .init(newSlot, targetOccupied),
                .init(Self.renamePath, source)] + routes
        case .sharedLate:
            traffic = checked + checksToSharing + [.init(filePermissions, Self.list([#"{"id":"grant","roles":["read"]}"#]))]
        case .retiredVisit: traffic = checked
        case .staleTag: traffic = checked + checked + [.init(Self.renamePath, "", status: 412, moveParent: targetParent)]
        case .lostResponse, .replacedReceipt:
            traffic = checked + checked + [.init(Self.renamePath, "", status: 503, moveParent: targetParent)]
        case .changedAfter:
            let changed = moved.replacingOccurrences(of: "content-one", with: "content-new")
            traffic = checked + checked + [.init(Self.renamePath, moved, moveParent: targetParent)] + routes
                + [.init(oldSlot, "", status: 404), .init(newSlot, changed)]
        }
        let destinationWire = Script(fixture + receiverListing + traffic)
        let receiver = OneDriveSession(generatedRequest: { request, limit in
            let reply = try await destinationWire.send(request, limit: limit)
            if result == .replacedReceipt, request.httpMethod == "GET", request.url?.path == Self.renamePath,
               await destinationWire.remaining == 1 {
                try Self.replaceStoredPublication(in: state)
            }
            return reply
        })
        let receiverRoot = try await receiver.connect(auth.consent, callback: auth.callback)
        let destination = if intoRoot { receiverRoot } else {
            try await receiver.openFolder(#require(receiverRoot.items.first), in: receiverRoot)
        }
        #expect(destination.canReceiveFileMove(selected, from: origin) && !origin.canReceiveFileMove(selected, from: origin))
        let move = {
            try await sender.moveFile(selected, in: origin, to: receiver, in: destination, history: history) { result != .retiredVisit }
        }
        switch result {
        case .verified, .intoRoot: #expect(try await move() == .moved)
        case .occupied: await #expect(throws: OneDriveFailure.nameInUse) { try await move() }
        case .lateConflict: #expect(try await move() == .nameInUse)
        case .sharedLate: await #expect(throws: OneDriveFailure.changesUnavailable) { try await move() }
        case .retiredVisit: await #expect(throws: OneDriveFailure.changed) { try await move() }
        case .staleTag: #expect(try await move() == .changed)
        case .lostResponse, .changedAfter: #expect(try await move() == .needsReview)
        case .replacedReceipt: #expect(try await move() == .stoppedWithLocalRecord)
        }
        #expect(await senderWire.remaining == 0)
        #expect(await destinationWire.remaining == (result == .replacedReceipt ? 1 : 0))
        #expect(await destinationWire.moveWrites == ([.occupied, .sharedLate, .retiredVisit, .replacedReceipt].contains(result) ? 0 : 1))
        #expect(await destinationWire.trashWrites == 0)
        #expect(await destinationWire.uploadedBodies == 0)
        let unconfirmed = result == .lostResponse || result == .changedAfter
        #expect(try await receiver.pendingPublications(in: destination, history: history).count == (unconfirmed || result == .replacedReceipt ? 1 : 0))
        guard unconfirmed else { return }

        await sender.disconnect()
        await receiver.disconnect()
        let coldWire = Script(Self.connection + Self.listingWithChild + verified)
        let cold = Self.session(coldWire), browsing = try OneDriveConsent.generated()
        let current = try await cold.connect(browsing.consent, callback: browsing.callback)
        let record = try #require(try await cold.pendingPublications(in: current, history: history).first)
        #expect(record.title == "Move · Budget.txt → OneDrive / Reports")
        let recordSource = try #require(record.intent.move?.source)
        let occupiedTarget = OneDrivePublicationIntent(account: record.intent.account, name: "budget.TXT", upload: nil,
            folder: destination.folder)
        let originalRename = OneDrivePublicationIntent(account: record.intent.account, name: "Different.txt", rename: recordSource,
            folder: origin.folder)
        #expect(record.intent.overlaps(occupiedTarget) && occupiedTarget.overlaps(record.intent)
            && record.intent.overlaps(originalRename))
        #expect(try await cold.checkPublication(record, in: current, history: history) == .movedFileVisible)
        #expect(await coldWire.moveWrites == 0)
        #expect(await coldWire.remaining == 0)
    }

    enum EmptyFolderMoveResult: Sendable, CaseIterable {
        case verified, missingCount, selfDestination, gainedChild, sharedParent, lostResponse, changedAfter
    }

    @Test(arguments: EmptyFolderMoveResult.allCases)
    func movesOnlyACheckedEmptyOneDriveFolderAndReviewsWithoutResubmitting(_ result: EmptyFolderMoveResult) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let history = OneDrivePublicationHistory(stateDirectory: state)
        let itemID = Self.driveID + "!103"
        let itemPath = "/v1.0/drives/\(Self.driveID)/items/\(itemID)"
        let oldSlot = Self.graphRoot + ":/Empty"
        let newSlot = Self.child + ":/Empty"
        func row(parent: String, tag: String, count: Int?) -> String {
            let children = count.map { "\"childCount\":\($0)" } ?? ""
            return """
                {"id":"\(itemID)","name":"Empty","folder":{\(children)},"eTag":"\\\"\(tag)\\\"","cTag":"contents-one",
                "parentReference":{"id":"\(parent)","driveId":"\(Self.driveID)","driveType":"personal"}}
                """
        }
        let original = row(parent: Self.rootID, tag: "item-one", count: result == .missingCount ? nil : 0)
        let moved = row(parent: Self.folderID, tag: "item-two", count: 0)
        let root = Script.Step(Self.graphRoot, Self.root)
        let routes = [root] + Self.checkedChild()
        let grant = Self.list([#"{"id":"owner","roles":["owner"]}"#])
        let itemPermission = Script.Step(itemPath + "/permissions", grant)
        let receiverPermission = Script.Step(Self.child + "/permissions", grant)
        let senderPermissionPath = "/v1.0/drives/\(Self.driveID)/items/\(Self.rootID)/permissions"
        let toPermissions = routes + [.init(oldSlot, original), .init(newSlot, "", status: 404), itemPermission, receiverPermission]
        let toEmptiness = toPermissions + [.init(senderPermissionPath, grant)] + routes
        let probe = itemPath + "/children"
        let emptiness = Script.Step(probe, Self.list([]), exactURL: "https://graph.microsoft.com\(probe)?$select=id&$top=1")
        let checked = toEmptiness + [emptiness, .init(itemPath, original)]
        let accepted = Script.Step(itemPath, moved, moveParent: Self.folderID)
        let readback = routes + [.init(oldSlot, "", status: 404), .init(newSlot, moved), itemPermission, receiverPermission]
            + routes + [emptiness, .init(itemPath, moved), .init(oldSlot, "", status: 404)]
        let defaultReceiverListing = Self.listingWithChild + Self.checkedChild()
            + [.init(Self.child + "/children", Self.list([]))] + Self.checkedChild()
        let receiverListing = result == .selfDestination
            ? [.init(Self.rootChildren, Self.list([original])), root, root, .init(itemPath, original),
                .init(probe, Self.list([])), root, .init(itemPath, original)]
            : defaultReceiverListing
        var traffic: [Script.Step]
        switch result {
        case .verified: traffic = checked + checked + [accepted] + readback
        case .missingCount, .selfDestination: traffic = []
        case .gainedChild:
            traffic = checked + toEmptiness + [.init(probe, Self.list([#"{"id":"new-child"}"#]))]
        case .sharedParent:
            traffic = checked + toPermissions + [.init(senderPermissionPath, Self.list([]))]
        case .lostResponse:
            traffic = checked + checked + [.init(itemPath, "", status: 503, moveParent: Self.folderID)]
        case .changedAfter:
            let changed = moved.replacingOccurrences(of: "contents-one", with: "contents-two")
            traffic = checked + checked + [accepted] + routes + [.init(oldSlot, "", status: 404), .init(newSlot, changed)]
        }
        let connected = Self.connection(allowingChanges: true)
        let senderWire = Script(connected + [.init(Self.rootChildren, Self.list([original])), root])
        let receiverWire = Script(connected + receiverListing + traffic)
        let sender = Self.session(senderWire), receiver = Self.session(receiverWire)
        let signIn = try OneDriveConsent.generated(allowingChanges: true)
        let origin = try await sender.connect(signIn.consent, callback: signIn.callback)
        let rootPage = try await receiver.connect(signIn.consent, callback: signIn.callback)
        let destination = try await receiver.openFolder(#require(rootPage.items.first), in: rootPage)
        let item = try #require(origin.items.first)
        let rejectedBeforeNetwork = result == .selfDestination || result == .missingCount
        #expect(!destination.canReceiveFileMove(item, from: origin))
        #expect(destination.canReceiveFolderMove(item, from: origin) == !rejectedBeforeNetwork)
        let move = { try await sender.moveEmptyFolder(item, in: origin, to: receiver, in: destination, history: history) { true } }
        switch result {
        case .verified: #expect(try await move() == .moved)
        case .missingCount, .selfDestination, .sharedParent:
            await #expect(throws: OneDriveFailure.changesUnavailable) { try await move() }
        case .gainedChild: await #expect(throws: OneDriveFailure.changed) { try await move() }
        case .lostResponse, .changedAfter: #expect(try await move() == .needsReview)
        }
        let unconfirmed = result == .lostResponse || result == .changedAfter
        #expect(await receiverWire.moveWrites == (result == .verified || unconfirmed ? 1 : 0))
        #expect(await receiverWire.trashWrites == 0)
        #expect(await receiverWire.uploadedBodies == 0)
        #expect(await senderWire.remaining == 0)
        #expect(await receiverWire.remaining == 0)
        #expect(try await receiver.pendingPublications(in: destination, history: history).count == (unconfirmed ? 1 : 0))
        await sender.disconnect()
        await receiver.disconnect()
        guard unconfirmed else { return }
        let coldWire = Script(Self.connection + Self.listingWithChild + readback)
        let cold = Self.session(coldWire), reading = try OneDriveConsent.generated()
        let current = try await cold.connect(reading.consent, callback: reading.callback)
        let record = try #require(try await cold.pendingPublications(in: current, history: history).first)
        #expect(record.title == "Move Empty Folder · Empty → OneDrive / Reports" && record.intent.version == 14)
        let movedFolderLocation = OneDriveFolderLocation(connectionID: current.folder.connectionID,
            segments: [.init(id: Self.folderID, name: "Reports"), .init(id: itemID, name: "Empty")])
        let nested = OneDrivePublicationIntent(account: record.intent.account, name: "New Folder", upload: nil, folder: movedFolderLocation)
        #expect(record.intent.overlaps(nested) && nested.overlaps(record.intent))
        #expect(try await cold.checkPublication(record, in: current, history: history) == .movedFolderVisible)
        #expect(await coldWire.moveWrites == 0)
        #expect(await coldWire.remaining == 0)
        await cold.disconnect()
    }

    enum NestedRecycleResult: Sendable, CaseIterable { case verified, stopped, parentChanged, staleTag, lostResponse, replacedReceipt }

    @Test(arguments: NestedRecycleResult.allCases)
    func nestedRecycleBinUsesTheExactFolderAndReviewsWithoutResubmitting(_ result: NestedRecycleResult) async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = OneDrivePublicationHistory(stateDirectory: directory)
        let original = Self.renameRow().replacingOccurrences(of: "\"id\":\"\(Self.rootID)\",\"driveId\"",
            with: "\"id\":\"\(Self.folderID)\",\"driveId\"")
        let oldRoute = Self.child + ":/Budget.txt"
        let route = Self.checkedChild()
        let opened = route + [.init(Self.child + "/children", Self.list([original]))] + route
        let checks = route + [.init(oldRoute, original)] + route + [.init(Self.renamePath, original)]
        let readback = route + [.init(Self.renamePath, "", status: 404), .init(oldRoute, "", status: 404)] + route
        var steps = Self.connection(allowingChanges: true) + Self.listingWithChild + opened + checks
        switch result {
        case .verified: steps += checks + [.init(Self.renamePath, "", status: 204, trashTag: "\"item-one\"")] + readback
        case .stopped: break
        case .parentChanged: steps += Self.checkedChild(Self.folder.replacingOccurrences(of: "Reports", with: "Moved"))
        case .staleTag: steps += checks + [.init(Self.renamePath, "", status: 412, trashTag: "\"item-one\"")]
        case .lostResponse, .replacedReceipt:
            steps += checks + [.init(Self.renamePath, "", status: 503, trashTag: "\"item-one\"")]
        }
        let script = Script(steps)
        let session = OneDriveSession(generatedRequest: { request, limit in
            let reply = try await script.send(request, limit: limit)
            if result == .replacedReceipt, request.httpMethod == "GET", request.url?.path == Self.renamePath,
               await script.remaining == 1 {
                try Self.replaceStoredPublication(in: directory)
            }
            return reply
        })
        let writable = try OneDriveConsent.generated(allowingChanges: true)
        let root = try await session.connect(writable.consent, callback: writable.callback)
        let page = try await session.openFolder(#require(root.items.first), in: root)
        let item = try #require(page.items.first)
        let recycle = { try await session.moveFileToRecycleBin(item, in: page, history: history) { result != .stopped } }
        switch result {
        case .verified: #expect(try await recycle() == .moved(localRecordRetained: false))
        case .stopped, .parentChanged: await #expect(throws: OneDriveFailure.changed) { try await recycle() }
        case .staleTag: #expect(try await recycle() == .changed)
        case .lostResponse: #expect(try await recycle() == .needsReview)
        case .replacedReceipt: #expect(try await recycle() == .stoppedWithLocalRecord)
        }
        #expect(await script.trashWrites == ([.stopped, .parentChanged, .replacedReceipt].contains(result) ? 0 : 1))
        #expect(await script.remaining == (result == .replacedReceipt ? 1 : 0))
        #expect(try await session.pendingPublications(in: page, history: history).count == ([.lostResponse, .replacedReceipt].contains(result) ? 1 : 0))
        await session.disconnect()
        if result == .lostResponse {
            let coldScript = Script(Self.connection + Self.listingWithChild + readback
                + [.init(Self.renamePath, "", status: 404, deletedItemLookup: true)])
            let cold = Self.session(coldScript)
            let readOnly = try OneDriveConsent.generated()
            let root = try await cold.connect(readOnly.consent, callback: readOnly.callback)
            let records = try await cold.pendingPublications(in: root, history: history)
            let record = try #require(records.first)
            #expect(record.title == "Move to Recycle Bin · Reports / Budget.txt" && record.intent.version == 7)
            #expect(try await cold.checkPublication(record, in: root, history: history) == .trashSourceAbsent)
            #expect(await coldScript.trashWrites == 0)
            #expect(await coldScript.remaining == 0)
            await cold.disconnect()
        }
    }

    @Test func moveToRecycleBinSendsOneConditionalDeleteAndColdReviewOnlyReads() async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = OneDrivePublicationHistory(stateDirectory: directory)
        let row = Self.renameRow()
        let writable = try OneDriveConsent.generated(allowingChanges: true)
        let listing: [Script.Step] = [.init(Self.rootChildren, Self.list([row])), .init(Self.graphRoot, Self.root)]
        let checks: [Script.Step] = [.init(Self.graphRoot, Self.root), .init(Self.graphRoot + ":/Budget.txt", row),
            .init(Self.graphRoot, Self.root), .init(Self.renamePath, row)]
        let missing: [Script.Step] = [.init(Self.graphRoot, Self.root), .init(Self.renamePath, "", status: 404),
            .init(Self.graphRoot + ":/Budget.txt", "", status: 404), .init(Self.graphRoot, Self.root)]
        let baseline = Self.connection(allowingChanges: true) + listing + checks

        let stopped = Script(baseline)
        let stopping = Self.session(stopped)
        let stoppedPage = try await stopping.connect(writable.consent, callback: writable.callback)
        let stoppedItem = try #require(stoppedPage.items.first)
        await #expect(throws: OneDriveFailure.changed) {
            try await stopping.moveFileToRecycleBin(stoppedItem, in: stoppedPage, history: history, confirming: { false })
        }
        #expect(await stopped.trashWrites == 0)
        #expect(await stopped.remaining == 0)
        #expect(try await stopping.pendingPublications(in: stoppedPage, history: history).isEmpty)

        for status in [204, 412, 503] {
            let deletion = Script.Step(Self.renamePath, "", status: status, trashTag: "\"item-one\"")
            let script = Script(baseline + checks + [deletion] + (status == 204 ? missing : []))
            let session = Self.session(script)
            let page = try await session.connect(writable.consent, callback: writable.callback)
            let item = try #require(page.items.first)
            let outcome = try await session.moveFileToRecycleBin(item, in: page, history: history, confirming: { true })
            let expected: CloudFileTrashOutcome = switch status {
            case 204: .moved(localRecordRetained: false)
            case 412: .changed
            default: .needsReview
            }
            #expect(outcome == expected)
            #expect(try await session.pendingPublications(in: page, history: history).count == (status == 503 ? 1 : 0))
            #expect(await script.trashWrites == 1)
            #expect(await script.remaining == 0)
        }

        let emptyListing: [Script.Step] = [.init(Self.rootChildren, Self.list([])), .init(Self.graphRoot, Self.root)]
        let tombstone = #"{"id":"A1100FF6690!102","deleted":{}}"#
        let deleted: Script.Step = .init(Self.renamePath, tombstone, deletedItemLookup: true)
        let cases: [([Script.Step], OneDrivePublicationState)] = [
            (missing + [deleted, .init(Self.graphRoot, Self.root)], .trashReportedDeleted),
            (missing + [.init(Self.renamePath, tombstone.replacingOccurrences(of: "!102", with: "!108"), deletedItemLookup: true)], .trashUnconfirmed),
            (missing + [.init(Self.renamePath, tombstone.replacingOccurrences(of: "{}", with: "null"), deletedItemLookup: true)], .trashUnconfirmed),
            (missing + [.init(Self.renamePath, "", status: 404, deletedItemLookup: true)], .trashSourceAbsent),
            ([.init(Self.graphRoot, Self.root), .init(Self.renamePath, row.replacingOccurrences(of: "!102", with: "!108"))], .trashUnconfirmed),
        ]
        for (response, expected) in cases {
            let readOnly = try OneDriveConsent.generated()
            let coldScript = Script(Self.connection + emptyListing + response)
            let cold = Self.session(coldScript)
            let page = try await cold.connect(readOnly.consent, callback: readOnly.callback)
            let records = try await cold.pendingPublications(in: page, history: history)
            let record = try #require(records.first)
            #expect(record.title == "Move to Recycle Bin · Budget.txt" && record.intent.version == 5)
            #expect(try await cold.checkPublication(record, in: page, history: history) == expected)
            #expect(await coldScript.trashWrites == 0)
            #expect(await coldScript.remaining == 0)
            await cold.disconnect()
        }
    }

    enum FolderRecycleCase: CaseIterable, Sendable { case verified, stopped, changedContents, staleTag, uncertain, shared }

    @Test(arguments: FolderRecycleCase.allCases)
    func recyclesTheSelectedOneDriveFolderAndKeepsColdReviewReadOnly(_ mode: FolderRecycleCase) async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: directory) }
        let history = OneDrivePublicationHistory(stateDirectory: directory)
        let row = Self.folder.replacingOccurrences(of: #""folder":{}"#,
            with: #""folder":{"childCount":2},"eTag":"\"folder-one\"","cTag":"contents-one""#)
        let listed = mode == .shared ? row.replacingOccurrences(of: #""folder":"#, with: #""shared":{},"folder":"#) : row
        let originalPath = Self.graphRoot + ":/Reports"
        let listing: [Script.Step] = [.init(Self.rootChildren, Self.list([listed, Self.file])), .init(Self.graphRoot, Self.root)]
        let checks: [Script.Step] = [.init(Self.graphRoot, Self.root), .init(originalPath, row),
            .init(Self.graphRoot, Self.root), .init(Self.child, row)]
        let absent: [Script.Step] = [.init(Self.graphRoot, Self.root), .init(Self.child, "", status: 404),
            .init(originalPath, "", status: 404), .init(Self.graphRoot, Self.root)]
        let baseline = Self.connection(allowingChanges: true) + listing
        let tag = "\"folder-one\""
        let responses: [Script.Step] = switch mode {
        case .verified: checks + checks + [.init(Self.child, "", status: 204, trashTag: tag)] + absent
        case .stopped: checks
        case .changedContents: checks + [.init(Self.graphRoot, Self.root),
            .init(originalPath, row.replacingOccurrences(of: "contents-one", with: "contents-two"))]
        case .staleTag: checks + checks + [.init(Self.child, "", status: 412, trashTag: tag)]
        case .uncertain: checks + checks + [.init(Self.child, "", status: 503, trashTag: tag)]
        case .shared: []
        }
        let script = Script(baseline + responses)
        let session = Self.session(script)
        let consent = try OneDriveConsent.generated(allowingChanges: true)
        let page = try await session.connect(consent.consent, callback: consent.callback)
        let item = try #require(page.items.first(where: { $0.name == "Reports" }))
        let recycle = { try await session.moveFolderToRecycleBin(item, in: page, history: history) { mode != .stopped } }
        switch mode {
        case .verified: #expect(try await recycle() == .moved(localRecordRetained: false))
        case .staleTag: #expect(try await recycle() == .changed)
        case .uncertain: #expect(try await recycle() == .needsReview)
        case .stopped, .changedContents: await #expect(throws: OneDriveFailure.changed) { try await recycle() }
        case .shared: await #expect(throws: OneDriveFailure.changesUnavailable) { try await recycle() }
        }
        #expect(await script.trashWrites == ([.verified, .staleTag, .uncertain].contains(mode) ? 1 : 0))
        #expect(await script.remaining == 0)
        let pending = try await session.pendingPublications(in: page, history: history)
        #expect(pending.count == (mode == .uncertain ? 1 : 0))
        await session.disconnect()
        if mode == .uncertain {
            let deleted = #"""
                {"id":"\#(Self.folderID)","name":"Reports","folder":{},"deleted":{}}
                """#
            let empty: [Script.Step] = [.init(Self.rootChildren, Self.list([Self.file])), .init(Self.graphRoot, Self.root)]
            let coldCases: [([Script.Step], OneDrivePublicationState)] = [
                (absent + [.init(Self.child, deleted, deletedItemLookup: true), .init(Self.graphRoot, Self.root)], .trashReportedDeleted),
                (absent + [.init(Self.child, deleted.replacingOccurrences(of: #""folder""#, with: #""file""#),
                    deletedItemLookup: true)], .trashUnconfirmed),
                ([.init(Self.graphRoot, Self.root), .init(Self.child, row), .init(originalPath, row),
                  .init(Self.graphRoot, Self.root)], .originalFolderVisible)
            ]
            for (observed, expected) in coldCases {
                let script = Script(Self.connection + empty + observed)
                let cold = Self.session(script)
                let readOnly = try OneDriveConsent.generated()
                let page = try await cold.connect(readOnly.consent, callback: readOnly.callback)
                let records = try await cold.pendingPublications(in: page, history: history)
                let receipt = try #require(records.first)
                #expect(receipt.intent.version == 12 && receipt.title == "Move Folder to Recycle Bin · Reports")
                #expect(try await cold.checkPublication(receipt, in: page, history: history) == expected)
                #expect(await script.remaining == 0)
                #expect(await script.trashWrites == 0)
                await cold.disconnect()
            }
        }
    }
    #endif

    @Test func aQueuedOneDriveFolderRecycleSharesCustodyWithDescendantOperations() async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: directory) }
        let history = OneDrivePublicationHistory(stateDirectory: directory)
        let otherProcess = OneDrivePublicationHistory(stateDirectory: directory)
        let account = Data(repeating: 7, count: 32)
        let root = OneDriveFolderLocation(connectionID: UUID(), segments: [])
        let reports = OneDriveFolderLocation(connectionID: root.connectionID, segments: [.init(id: Self.folderID, name: "Reports")])
        let revision = OneDriveItemRevision(itemID: Self.folderID, originalName: "Reports", itemTag: "\"folder-one\"",
            contentFingerprint: Data(repeating: 8, count: 32), kind: .folder)
        let recycle = OneDrivePublicationIntent(account: account, trash: revision, folder: root)
        let nested = OneDrivePublicationIntent(account: account, name: "Child", upload: nil, folder: reports)
        let liveRecycle = try await history.add(recycle)
        await #expect(throws: OneDriveFailure.publicationNeedsReview) { try await otherProcess.add(nested) }
        try await history.retire(liveRecycle)
        let liveNested = try await otherProcess.add(nested)
        await #expect(throws: OneDriveFailure.publicationNeedsReview) { try await history.add(recycle) }
        try await otherProcess.retire(liveNested)
    }

    #if DEBUG
    @Test func writableConsentCreatesOneVacantFolderAndVerifiesItsIDAndEmptyListing() async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = OneDrivePublicationHistory(stateDirectory: directory)
        let name = "Renée Reports"
        let created = Self.folder.replacingOccurrences(of: "Reports", with: name)
        var steps = Self.connection(allowingChanges: true) + [.init(Self.rootChildren, Self.list([])), .init(Self.graphRoot, Self.root)]
        steps += Self.vacantFolder(name) + Self.vacantFolder(name)
        steps += [.init(Self.rootChildren, created, status: 201, folderName: name), .init(Self.graphRoot + ":/" + name, created),
                  .init(Self.child + "/children", Self.list([])), .init(Self.child, created), .init(Self.graphRoot, Self.root)]
        let script = Script(steps)
        let session = Self.session(script)
        let consent = try OneDriveConsent.generated(allowingChanges: true)
        let page = try await session.connect(consent.consent, callback: consent.callback)
        #expect(page.canCreateFolder)
        for invalid in ["..", "nested/path", "desktop.ini", "CON.txt", "name.", "trailing "] {
            #expect(!OneDriveSession.acceptsName(invalid))
        }
        #expect(try await session.createFolder(named: name, in: page, history: history) == .created)
        #expect(try await session.pendingPublications(in: page, history: history).isEmpty)
        #expect(await script.folderWrites == 1)
        #expect(await script.remaining == 0)
    }

    enum EmptyTextResult: CaseIterable, Sendable { case verified, lateConflict, preconditionRefusal, unconfirmed, stopped }

    @Test(arguments: EmptyTextResult.allCases, [false, true])
    func oneDriveCreatesOnlyOneEmptyTextFileAtAVacantName(_ mode: EmptyTextResult, fromDraft: Bool) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let history = OneDrivePublicationHistory(stateDirectory: state)
        let name = mode == .verified ? "Réunion #1" : "Réunion #1.py"
        let namePath = Self.graphRoot + ":/" + name
        let putPath = "/v1.0/drives/\(Self.driveID)/items/\(Self.rootID):/\(name):/content"
        let bytes = Data(), id = "\(Self.driveID)!112"
        let filePath = "/v1.0/drives/\(Self.driveID)/items/\(id)"
        let quickXor = try OneDriveQuickXor.compute(bytes).base64EncodedString()
        let created = """
            {"id":"\(id)","name":"\(name)","file":{"hashes":{"quickXorHash":"\(quickXor)"}},
             "size":0,"eTag":"empty-item","cTag":"empty-content","parentReference":{"id":"\(Self.rootID)","driveId":"\(Self.driveID)"}}
            """
        let root = Script.Step(Self.graphRoot, Self.root)
        let listed: [Script.Step] = [.init(Self.rootChildren, Self.list([])), root]
        let observed = Script.Step(namePath, created)
        let readback = Self.contentRead(media: filePath, entry: created, bytes: bytes) + [observed, root]
        var steps = Self.connection(allowingChanges: true) + listed + Self.vacantFolder(name)
        if mode != .stopped { steps += Self.vacantFolder(name) }
        switch mode {
        case .verified:
            steps += [.init(putPath, created, status: 201, createsEmptyText: true), observed] + readback
        case .lateConflict, .preconditionRefusal:
            let occupancy = mode == .lateConflict ? 409 : 412
            steps += [.init(putPath, #"{"error":{"code":"nameAlreadyExists"}}"#, status: occupancy, createsEmptyText: true),
                root, .init(namePath, created), root]
        case .unconfirmed:
            steps += [.init(putPath, "", status: 503, createsEmptyText: true)] + Self.vacantFolder(name.lowercased())
        case .stopped: break
        }
        let script = Script(steps), session = Self.session(script)
        let auth = try OneDriveConsent.generated(allowingChanges: true)
        let page = try await session.connect(auth.consent, callback: auth.callback)
        for invalid in ["", ".", "../Bad.txt", "CON.txt", "Trailing.txt "] {
            #expect(!OneDriveSession.acceptsName(invalid))
        }
        #expect(OneDriveSession.acceptsName(name))
        func create(named name: String, confirm: Bool = true) async throws -> OneDrivePublicationOutcome {
            if fromDraft {
                return try await session.publishTextCopy(TextDocumentValue.original(bytes), named: name, in: page,
                    history: history) { confirm }
            }
            return try await session.createEmptyTextFile(named: name, in: page, history: history) { confirm }
        }
        if mode == .stopped {
            await #expect(throws: OneDriveFailure.changed) {
                try await create(named: name, confirm: false)
            }
        } else {
            let result = try await create(named: name)
            #expect(result == (mode == .verified ? .created : mode == .unconfirmed ? .needsReview : .nameInUse))
        }
        if mode == .unconfirmed {
            await #expect(throws: OneDriveFailure.publicationNeedsReview) {
                try await create(named: name.lowercased())
            }
            await session.disconnect()
            let coldScript = Script(Self.connection + listed + [root, observed, root] + readback)
            let cold = Self.session(coldScript)
            let readonly = try OneDriveConsent.generated()
            let current = try await cold.connect(readonly.consent, callback: readonly.callback)
            let records = try await cold.pendingPublications(in: current, history: history)
            let review = try #require(records.first)
            #expect(records.count == 1 && review.intent.isEmptyTextFile && review.title == "New File · \(name)")
            await #expect(throws: OneDriveFailure.changesUnavailable) {
                try await cold.createEmptyTextFile(named: "New.txt", in: current, history: history)
            }
            #expect(try await cold.checkPublication(review, in: current, history: history) == .matchingFileVisible)
            let coldCounts = await (remaining: coldScript.remaining, writes: coldScript.emptyTextWrites)
            #expect(coldCounts.remaining == 0 && coldCounts.writes == 0)
        } else {
            #expect(try await session.pendingPublications(in: page, history: history).isEmpty)
        }
        #expect(await script.emptyTextWrites == (mode == .stopped ? 0 : 1))
        #expect(await script.remaining == 0)
    }

    @Test func unconfirmedFolderSurvivesReadOnlyReconnectAndBlocksRepeatedCreation() async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = OneDrivePublicationHistory(stateDirectory: directory)
        var steps = Self.connection(allowingChanges: true) + [.init(Self.rootChildren, Self.list([])), .init(Self.graphRoot, Self.root)]
        steps += Self.vacantFolder("Reports") + Self.vacantFolder("Reports")
        steps.append(.init(Self.rootChildren, "", status: 503, folderName: "Reports"))
        steps += Self.vacantFolder("reports")
        let script = Script(steps)
        let session = Self.session(script)
        let consent = try OneDriveConsent.generated(allowingChanges: true)
        let page = try await session.connect(consent.consent, callback: consent.callback)
        #expect(try await session.createFolder(named: "Reports", in: page, history: history) == .needsReview)
        await #expect(throws: OneDriveFailure.publicationNeedsReview) {
            try await session.createFolder(named: "reports", in: page, history: history)
        }
        #expect(await script.folderWrites == 1)
        #expect(await script.remaining == 0)
        await session.disconnect()
        let coldScript = Script(Self.connection + [.init(Self.rootChildren, Self.list([Self.folder])), .init(Self.graphRoot, Self.root),
            .init(Self.graphRoot, Self.root), .init(Self.graphRoot + ":/Reports", Self.folder), .init(Self.graphRoot, Self.root)])
        let cold = Self.session(coldScript)
        let readonly = try OneDriveConsent.generated()
        let opened = try await cold.connect(readonly.consent, callback: readonly.callback)
        let records = try await cold.pendingPublications(in: opened, history: history)
        let record = try #require(records.first)
        #expect(records.count == 1 && record.name == "Reports")
        #expect(try await cold.checkPublication(record, in: opened, history: history) == .folderVisible)
        await #expect(throws: OneDriveFailure.changesUnavailable) {
            try await cold.createFolder(named: "Other", in: opened, history: history)
        }
        try await cold.clearPublication(record, in: opened, history: history)
        #expect(try await cold.pendingPublications(in: opened, history: history).isEmpty)
        #expect(await coldScript.folderWrites == 0)
        #expect(await coldScript.remaining == 0)
    }

    @Test func oneRangeUploadUsesNoBearerAtMediaHostAndConfirmsTheExactCopy() async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("Local.txt")
        let bytes = Data("Generated OneDrive note\n".utf8)
        try bytes.write(to: input, options: .withoutOverwriting)
        let source = try await OneDriveUploadSelection.observe(input, excluding: [], retaining: UUID())
        let history = OneDrivePublicationHistory(stateDirectory: directory)
        let name = "Copy.txt"
        let entry = Self.readableFile.replacingOccurrences(of: "Budget.txt", with: name)
        let media = "/v1.0/drives/\(Self.driveID)/items/A1100FF6690!102"
        var steps = Self.connection(allowingChanges: true) + [.init(Self.rootChildren, Self.list([])), .init(Self.graphRoot, Self.root)]
        steps += Self.vacantFolder(name) + Self.vacantFolder(name)
        steps.append(.init(Self.uploadSessionRoute(name), Self.uploadTicket(Self.uploadAddress), uploadSessionFor: name))
        steps += Self.vacantFolder(name)
        steps += [.init("/up/generated-file", entry, status: 201, payload: bytes), .init(Self.graphRoot + ":/" + name, entry)]
        steps += Self.contentRead(media: media, entry: entry, bytes: bytes)
        steps += [.init(Self.graphRoot + ":/" + name, entry), .init(Self.graphRoot, Self.root)]
        let script = Script(steps)
        let session = Self.session(script)
        let consent = try OneDriveConsent.generated(allowingChanges: true)
        let page = try await session.connect(consent.consent, callback: consent.callback)
        #expect(try await session.uploadNewFile(source, named: name, in: page, excluding: [], history: history) == .created)
        #expect(try Data(contentsOf: input) == bytes)
        #expect(try await session.pendingPublications(in: page, history: history).isEmpty)
        #expect(await script.uploadedBodies == 1)
        #expect(await script.remaining == 0)
    }

    @Test func anEditorDraftCanOnlyCreateANewCheckedCopyInItsCurrentPage() async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = OneDrivePublicationHistory(stateDirectory: directory)
        let original = Self.readableFile
        let name = "Editor Copy.txt"
        let bytes = Data("Generated OneDrive note\n".utf8)
        let draft = try TextDocumentValue.original(bytes)
        let createdID = "A1100FF6690!120"
        let created = original.replacingOccurrences(of: "Budget.txt", with: name)
            .replacingOccurrences(of: "A1100FF6690!102", with: createdID)
        let path = "/v1.0/drives/\(Self.driveID)/items/" + createdID
        let baseline = Self.connection(allowingChanges: true) + [.init(Self.rootChildren, Self.list([original])), .init(Self.graphRoot, Self.root)]
        let vacancy = Self.vacantFolder(name)
        let createdName = Script.Step(Self.graphRoot + ":/" + name, created)
        let phases: [[Script.Step]] = [
            baseline, vacancy, vacancy,
            [.init(Self.uploadSessionRoute(name), Self.uploadTicket(Self.uploadAddress), uploadSessionFor: name)],
            vacancy, [.init("/up/generated-file", created, status: 201, payload: bytes), createdName],
            Self.contentRead(media: path, entry: created, bytes: bytes), [createdName, .init(Self.graphRoot, Self.root)],
        ]
        let script = Script(Array(phases.joined()))
        let session = Self.session(script)
        let consent = try OneDriveConsent.generated(allowingChanges: true)
        let page = try await session.connect(consent.consent, callback: consent.callback)
        let line = "Generated line.\n"
        let oversized = try TextDocumentValue.original(Data(String(repeating: line,
            count: OneDriveSession.maximumTextBytes / line.utf8.count + 1).utf8))
        await #expect(throws: OneDriveFailure.invalidDraft) {
            try await session.publishTextCopy(oversized, named: name, in: page, history: history, confirming: { true })
        }
        await #expect(throws: OneDriveFailure.nameInUse) {
            try await session.publishTextCopy(draft, named: "Budget.txt", in: page, history: history, confirming: { true })
        }
        #expect(try await session.publishTextCopy(draft, named: name, in: page, history: history, confirming: { true }) == .created)
        #expect(try await session.pendingPublications(in: page, history: history).isEmpty)
        #expect(await script.uploadedBodies == 1)
        #expect(await script.remaining == 0)
    }

    enum NewItemReceiptCase: CaseIterable, Sendable { case folder, emptyFile, uploadSession, uploadBytes }

    @Test(arguments: NewItemReceiptCase.allCases)
    func newOneDriveItemRefusesAReplacedReceiptBeforeTheNextWrite(_ mode: NewItemReceiptCase) async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = OneDrivePublicationHistory(stateDirectory: directory)
        let name = "Generated.txt"
        let bytes = Data("Generated OneDrive data\n".utf8)
        var steps = Self.connection(allowingChanges: true) + [.init(Self.rootChildren, Self.list([])), .init(Self.graphRoot, Self.root)]
        steps += Self.vacantFolder(name) + Self.vacantFolder(name)
        switch mode {
        case .folder:
            steps.append(.init(Self.rootChildren, "", status: 503, folderName: name))
        case .emptyFile:
            let path = "/v1.0/drives/\(Self.driveID)/items/\(Self.rootID):/\(name):/content"
            steps.append(.init(path, "", status: 503, createsEmptyText: true))
        case .uploadSession:
            steps.append(.init(Self.uploadSessionRoute(name), "", status: 503, uploadSessionFor: name, uploadLength: bytes.count))
        case .uploadBytes:
            steps.append(.init(Self.uploadSessionRoute(name), Self.uploadTicket(Self.uploadAddress),
                               uploadSessionFor: name, uploadLength: bytes.count))
            steps += Self.vacantFolder(name)
            steps.append(.init("/up/generated-file", "", status: 503, payload: bytes))
        }
        let script = Script(steps)
        let session = OneDriveSession(generatedRequest: { request, limit in
            let reply = try await script.send(request, limit: limit)
            if request.httpMethod == "GET", await script.remaining == 1 {
                try Self.replaceStoredPublication(in: directory)
            }
            return reply
        })
        let consent = try OneDriveConsent.generated(allowingChanges: true)
        let page = try await session.connect(consent.consent, callback: consent.callback)
        let result: OneDrivePublicationOutcome
        switch mode {
        case .folder:
            result = try await session.createFolder(named: name, in: page, history: history)
        case .emptyFile:
            result = try await session.createEmptyTextFile(named: name, in: page, history: history)
        case .uploadSession, .uploadBytes:
            let input = directory.appendingPathComponent("Local.txt")
            try bytes.write(to: input, options: .withoutOverwriting)
            let source = try await OneDriveUploadSelection.observe(input, excluding: [], retaining: UUID())
            result = try await session.uploadNewFile(source, named: name, in: page, excluding: [], history: history)
            #expect(try Data(contentsOf: input) == bytes)
        }
        #expect(result == .stoppedWithLocalRecord)
        #expect(await script.remaining == 1)
        #expect(try await session.pendingPublications(in: page, history: history).count == 1)
    }

    enum StagedUploadCase: Sendable, CaseIterable {
        case confirmed, confirmedAfterFocusChange, stoppedAfterAcknowledgement
        case wrongOffset, lateConflict, lostReply, replacedBeforeFinalPart
    }

    @Test(arguments: StagedUploadCase.allCases)
    func stagedUploadSendsCheckedRangesAndCanReviewWithoutReplaying(_ outcome: StagedUploadCase) async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("Local.bin")
        let first = Data(repeating: 0x41, count: 5 << 20)
        let last = Data("Remainder".utf8)
        let bytes = first + last
        let length = bytes.count
        try bytes.write(to: input, options: .withoutOverwriting)
        await #expect(throws: OneDriveFailure.fileTooLarge) {
            try await OneDriveUploadSelection.observe(input, excluding: [], retaining: UUID())
        }
        let source = try await OneDriveUploadSelection.observe(input, excluding: [], retaining: UUID(), allowsStagedFile: true)
        let history = OneDrivePublicationHistory(stateDirectory: directory)
        let name = "Copy.bin", id = "A1100FF6690!102"
        let hash = try OneDriveQuickXor.compute(bytes).base64EncodedString()
        let nameRoute = Self.graphRoot + ":/" + name
        let entry = """
            {"id":"\(id)","name":"\(name)","file":{"hashes":{"quickXorHash":"\(hash)"}},"size":\(length),
             "eTag":"upload-item","cTag":"upload-content","parentReference":{"id":"\(Self.rootID)","driveId":"\(Self.driveID)"}}
            """
        let expiration = Date().addingTimeInterval(600).formatted(.iso8601)
        let offset = outcome == .wrongOffset ? first.count - 1 : first.count
        let continuation = #"{"expirationDateTime":"\#(expiration)","nextExpectedRanges":["\#(offset)-"],"uploadUrl":"https://other.invalid/never"}"#
        let created = #"{"id":"\#(id)","name":"\#(name)","size":\#(length),"file":{}}"#
        var steps = Self.connection(allowingChanges: true) + [.init(Self.rootChildren, Self.list([])), .init(Self.graphRoot, Self.root)]
        steps += Self.vacantFolder(name) + Self.vacantFolder(name)
        steps += [.init(Self.uploadSessionRoute(name), Self.uploadTicket(Self.uploadAddress), uploadSessionFor: name, uploadLength: length)]
        steps += Self.vacantFolder(name)
        steps += [.init("/up/generated-file", continuation, status: 202, payload: first, uploadRange: "bytes 0-\(first.count - 1)/\(length)")]
        let nameCheck: [Script.Step] = [.init(Self.graphRoot, Self.root), .init(nameRoute, entry), .init(Self.graphRoot, Self.root)]
        let media = "/v1.0/drives/\(Self.driveID)/items/" + id
        let verification: [Script.Step] = nameCheck + [.init(Self.graphRoot, Self.root)]
            + Self.contentRead(media: media, entry: entry, bytes: bytes) + [.init(nameRoute, entry), .init(Self.graphRoot, Self.root)]
        if outcome != .wrongOffset {
            steps += Self.vacantFolder(name)
            let range = "bytes \(first.count)-\(length - 1)/\(length)"
            switch outcome {
            case .confirmed, .confirmedAfterFocusChange, .stoppedAfterAcknowledgement:
                steps += [.init("/up/generated-file", created, status: 201, payload: last, uploadRange: range)]
                if outcome != .stoppedAfterAcknowledgement { steps += verification }
            case .lateConflict:
                steps += [.init("/up/generated-file", #"{"error":{"code":"nameAlreadyExists"}}"#,
                    status: 409, payload: last, uploadRange: range)] + nameCheck
            case .lostReply, .replacedBeforeFinalPart:
                steps += [.init("/up/generated-file", "", status: 503, payload: last, uploadRange: range)]
            case .wrongOffset: break
            }
        }
        let script = Script(steps)
        let isCurrent = LockedBox(true)
        let session = OneDriveSession(generatedRequest: { request, limit in
            let reply = try await script.send(request, limit: limit)
            if request.httpMethod == "PUT", reply.0 == 201 {
                if outcome == .confirmedAfterFocusChange { isCurrent.withLock { $0 = false } }
                if outcome == .stoppedAfterAcknowledgement { withUnsafeCurrentTask { $0?.cancel() } }
            }
            if outcome == .replacedBeforeFinalPart, request.httpMethod == "GET", await script.remaining == 1 {
                try Self.replaceStoredPublication(in: directory)
            }
            return reply
        })
        let consent = try OneDriveConsent.generated(allowingChanges: true)
        let page = try await session.connect(consent.consent, callback: consent.callback)
        let result = try await session.uploadNewFile(source, named: name, in: page, excluding: [], history: history,
                                                     confirming: { isCurrent.withLock { $0 } })
        let verified = [.confirmed, .confirmedAfterFocusChange].contains(outcome)
        #expect(result == (verified ? .created : outcome == .lateConflict ? .nameInUse : .needsReview))
        #expect(await script.remaining == (outcome == .replacedBeforeFinalPart ? 1 : 0))
        #expect(await script.uploadedBodies == ([.wrongOffset, .replacedBeforeFinalPart].contains(outcome) ? 1 : 2))
        #expect(try Data(contentsOf: input) == bytes)
        let records = try await session.pendingPublications(in: page, history: history)
        let needsReview: [StagedUploadCase] = [.wrongOffset, .lostReply, .replacedBeforeFinalPart, .stoppedAfterAcknowledgement]
        #expect(records.count == (needsReview.contains(outcome) ? 1 : 0))
        guard outcome == .lostReply else { return }
        await session.disconnect()
        let coldScript = Script(Self.connection + [.init(Self.rootChildren, Self.list([entry])), .init(Self.graphRoot, Self.root)] + verification)
        let cold = Self.session(coldScript)
        let readOnly = try OneDriveConsent.generated()
        let reopened = try await cold.connect(readOnly.consent, callback: readOnly.callback)
        let recovered = try await cold.pendingPublications(in: reopened, history: history)
        #expect(try await cold.checkPublication(try #require(recovered.first), in: reopened, history: history) == .matchingFileVisible)
        #expect(await coldScript.uploadedBodies == 0)
        #expect(await coldScript.remaining == 0)
    }

    @Test func unknownUploadAddressNeverReceivesLocalBytesAndLateConflictIsNotRetried() async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("Local.txt")
        let bytes = Data("Generated OneDrive note\n".utf8)
        try bytes.write(to: input, options: .withoutOverwriting)
        let source = try await OneDriveUploadSelection.observe(input, excluding: [], retaining: UUID())
        let history = OneDrivePublicationHistory(stateDirectory: directory)
        let name = "Copy.txt"
        let other = Self.folder.replacingOccurrences(of: "Reports", with: name)
        var steps = Self.connection(allowingChanges: true) + [.init(Self.rootChildren, Self.list([])), .init(Self.graphRoot, Self.root)]
        steps += Self.vacantFolder(name) + Self.vacantFolder(name)
        steps.append(.init(Self.uploadSessionRoute(name), Self.uploadTicket("https://unrelated.example.test/up/generated-file"), uploadSessionFor: name))
        steps += Self.vacantFolder(name) + Self.vacantFolder(name)
        steps.append(.init(Self.uploadSessionRoute(name), Self.uploadTicket(Self.uploadAddress), uploadSessionFor: name))
        steps += Self.vacantFolder(name)
        steps += [.init("/up/generated-file", #"{"error":{"code":"nameAlreadyExists"}}"#, status: 409, payload: bytes),
            .init(Self.graphRoot, Self.root), .init(Self.graphRoot + ":/" + name, other), .init(Self.graphRoot, Self.root)]
        let script = Script(steps)
        let session = Self.session(script)
        let consent = try OneDriveConsent.generated(allowingChanges: true)
        let page = try await session.connect(consent.consent, callback: consent.callback)
        await #expect(throws: OneDriveFailure.unverifiedUploadAddress) {
            try await session.uploadNewFile(source, named: name, in: page, excluding: [], history: history)
        }
        #expect(await script.uploadedBodies == 0)
        #expect(try await session.uploadNewFile(source, named: name, in: page, excluding: [], history: history) == .nameInUse)
        #expect(await script.uploadedBodies == 1)
        #expect(await script.remaining == 0)
        #expect(try await session.pendingPublications(in: page, history: history).isEmpty)
        #expect(try Data(contentsOf: input) == bytes)
    }

    @Test func coldUploadReviewChecksRecordedBytesWithoutAnotherWrite() async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("Local.txt")
        let bytes = Data("Generated OneDrive note\n".utf8)
        try bytes.write(to: input, options: .withoutOverwriting)
        let source = try await OneDriveUploadSelection.observe(input, excluding: [], retaining: UUID())
        let history = OneDrivePublicationHistory(stateDirectory: directory)
        let name = "Copy.txt"
        let entry = Self.readableFile.replacingOccurrences(of: "Budget.txt", with: name)
        let nameRoute = Self.graphRoot + ":/" + name
        let media = "/v1.0/drives/\(Self.driveID)/items/A1100FF6690!102"
        var steps = Self.connection(allowingChanges: true) + [.init(Self.rootChildren, Self.list([])), .init(Self.graphRoot, Self.root)]
        steps += Self.vacantFolder(name) + Self.vacantFolder(name)
        steps.append(.init(Self.uploadSessionRoute(name), Self.uploadTicket(Self.uploadAddress), uploadSessionFor: name))
        steps += Self.vacantFolder(name)
        steps.append(.init("/up/generated-file", "", status: 503, payload: bytes))
        let script = Script(steps)
        let session = Self.session(script)
        let consent = try OneDriveConsent.generated(allowingChanges: true)
        let page = try await session.connect(consent.consent, callback: consent.callback)
        #expect(try await session.uploadNewFile(source, named: name, in: page, excluding: [], history: history) == .needsReview)
        #expect(await script.uploadedBodies == 1)
        #expect(await script.remaining == 0)
        await session.disconnect()

        var coldSteps = Self.connection + [.init(Self.rootChildren, Self.list([entry])), .init(Self.graphRoot, Self.root)]
        coldSteps += [.init(Self.graphRoot, Self.root), .init(nameRoute, entry), .init(Self.graphRoot, Self.root)]
        coldSteps += Self.contentRead(media: media, entry: entry, bytes: bytes)
        coldSteps += [.init(nameRoute, entry), .init(Self.graphRoot, Self.root)]
        let coldScript = Script(coldSteps)
        let cold = Self.session(coldScript)
        let readOnly = try OneDriveConsent.generated()
        let root = try await cold.connect(readOnly.consent, callback: readOnly.callback)
        let records = try await cold.pendingPublications(in: root, history: history)
        let record = try #require(records.first)
        #expect(records.count == 1 && record.title == "Upload copy · Copy.txt")
        #expect(try await cold.checkPublication(record, in: root, history: history) == .matchingFileVisible)
        #expect(await coldScript.uploadedBodies == 0)
        #expect(await coldScript.remaining == 0)
    }

    @Test func nestedOneDriveUploadTargetsTheCheckedFolderAndColdReviewUsesTheRecordedTrail() async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("Local.txt")
        let bytes = Data("Generated OneDrive note\n".utf8)
        try bytes.write(to: input, options: .withoutOverwriting)
        let source = try await OneDriveUploadSelection.observe(input, excluding: [], retaining: UUID())
        let history = OneDrivePublicationHistory(stateDirectory: directory)
        let name = "Nested copy.txt"
        let entry = Self.readableFile.replacingOccurrences(of: "Budget.txt", with: name)
            .replacingOccurrences(of: "\"id\":\"\(Self.rootID)\",\"driveId\"", with: "\"id\":\"\(Self.folderID)\",\"driveId\"")
        let route = Self.child + ":/" + name
        let vacancy = Self.checkedChild() + [Script.Step(route, "", status: 404)] + Self.checkedChild()
        let initial = Self.connection(allowingChanges: true) + Self.listingWithChild
        let opened = Self.checkedChild() + [Script.Step(Self.child + "/children", Self.list([]))] + Self.checkedChild()
        let ticket = Script.Step(route + ":/createUploadSession", Self.uploadTicket(Self.uploadAddress), uploadSessionFor: name)
        let submit = Script.Step("/up/generated-file", "", status: 503, payload: bytes)
        let uploadPhases: [[Script.Step]] = [initial, opened, vacancy, vacancy, [ticket], vacancy, [submit]]
        let script = Script(Array(uploadPhases.joined()))
        let session = Self.session(script)
        let consent = try OneDriveConsent.generated(allowingChanges: true)
        let root = try await session.connect(consent.consent, callback: consent.callback)
        let page = try await session.openFolder(#require(root.items.first), in: root)
        #expect(page.canCreateFolder && !page.folder.isRoot)
        #expect(try await session.uploadNewFile(source, named: name, in: page, excluding: [], history: history) == .needsReview)
        #expect(await script.uploadedBodies == 1)
        #expect(await script.remaining == 0)
        await session.disconnect()

        let file = Self.renamePath
        let selected = Self.checkedChild() + [Script.Step(file, entry)]
        let media: [Script.Step] = [
            .init(file + "/content", "", status: 302, headers: ["Location": Self.consumerFixtureURL]),
            .init("/generated-content", String(decoding: bytes, as: UTF8.self), exactURL: Self.consumerFixtureURL),
        ]
        let named = [Script.Step(route, entry)]
        let coldPhases: [[Script.Step]] = [Self.connection, Self.listingWithChild, Self.checkedChild(), named, Self.checkedChild(),
            selected, media, selected, named, Self.checkedChild()]
        let coldScript = Script(Array(coldPhases.joined()))
        let cold = Self.session(coldScript)
        let readOnly = try OneDriveConsent.generated()
        let reconnected = try await cold.connect(readOnly.consent, callback: readOnly.callback)
        let records = try await cold.pendingPublications(in: reconnected, history: history)
        let review = try #require(records.first)
        #expect(records.count == 1 && review.title == "Upload copy · Reports / Nested copy.txt")
        #expect(try await cold.checkPublication(review, in: reconnected, history: history) == .matchingFileVisible)
        #expect(try Data(contentsOf: input) == bytes)
        #expect(await coldScript.uploadedBodies == 0)
        #expect(await coldScript.remaining == 0)
    }

    @Test func nestedOneDriveRefusesNewFileBytesWhenSharingAppearsAfterTicket() async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("Local.txt")
        try Data("Generated OneDrive note\n".utf8).write(to: input, options: .withoutOverwriting)
        let source = try await OneDriveUploadSelection.observe(input, excluding: [], retaining: UUID())
        let history = OneDrivePublicationHistory(stateDirectory: directory)
        let name = "Copy.txt"
        let route = Self.child + ":/" + name
        let vacancy = Self.checkedChild() + [Script.Step(route, "", status: 404)] + Self.checkedChild()
        let listing = Script.Step(Self.child + "/children", Self.list([]))
        let opened = Self.checkedChild() + [listing] + Self.checkedChild()
        let ticket = Script.Step(route + ":/createUploadSession", Self.uploadTicket(Self.uploadAddress), uploadSessionFor: name)
        let shared = Self.folder.replacingOccurrences(of: "\"folder\":{}", with: "\"folder\":{},\"shared\":{}")
        let changed = Self.checkedChild(shared)
        let phases: [[Script.Step]] = [Self.connection(allowingChanges: true), Self.listingWithChild, opened, vacancy, vacancy, [ticket],
            changed, changed, [listing], changed]
        let script = Script(Array(phases.joined()))
        let session = Self.session(script)
        let consent = try OneDriveConsent.generated(allowingChanges: true)
        let root = try await session.connect(consent.consent, callback: consent.callback)
        let page = try await session.openFolder(#require(root.items.first), in: root)
        await #expect(throws: OneDriveFailure.changesUnavailable) {
            try await session.uploadNewFile(source, named: name, in: page, excluding: [], history: history)
        }
        #expect(try await session.pendingPublications(in: page, history: history).isEmpty)
        let refreshed = try await session.list(page.folder)
        #expect(!refreshed.canCreateFolder)
        await #expect(throws: OneDriveFailure.changesUnavailable) {
            try await session.createFolder(named: "New", in: refreshed, history: history)
        }
        #expect(await script.uploadedBodies == 0)
        #expect(await script.remaining == 0)
    }

    @Test(arguments: [false, true])
    func dropboxCopyChecksTheSourceAgainBeforeSendingOneDriveBytes(changeSource: Bool) async throws {
        let bytes = Data("Generated OneDrive note\n".utf8)
        let dropbox = try DropboxCopyFixture(body: bytes, changeSource: changeSource)
        let sourceSession = DropboxSession(generatedRequest: { request, limit in
            try await dropbox.send(request, limit: limit)
        })
        let dropboxConsent = try DropboxConsent.generated()
        let sourcePage = try await sourceSession.connect(dropboxConsent.consent, callback: dropboxConsent.callback)
        let row = try #require(sourcePage.items.first)
        #expect(row.canCopyToOneDrive)
        let source = try await sourceSession.oneDriveCopySource(row, in: sourcePage)
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = OneDrivePublicationHistory(stateDirectory: directory)
        let name = "Dropbox copy.txt"
        let entry = Self.readableFile.replacingOccurrences(of: "Budget.txt", with: name)
        let route = Self.graphRoot + ":/" + name
        var steps = Self.connection(allowingChanges: true) + [.init(Self.rootChildren, Self.list([])), .init(Self.graphRoot, Self.root)]
        steps += Self.vacantFolder(name) + Self.vacantFolder(name)
        steps += [.init(Self.uploadSessionRoute(name), Self.uploadTicket(Self.uploadAddress), uploadSessionFor: name)]
        if !changeSource {
            steps += Self.vacantFolder(name)
            steps += [.init("/up/generated-file", entry, status: 201, payload: bytes), .init(route, entry)]
            steps += Self.contentRead(media: Self.renamePath, entry: entry, bytes: bytes)
            steps += [.init(route, entry), .init(Self.graphRoot, Self.root)]
        }
        let script = Script(steps)
        let receiver = Self.session(script)
        let consent = try OneDriveConsent.generated(allowingChanges: true)
        let target = try await receiver.connect(consent.consent, callback: consent.callback)
        if changeSource {
            await #expect(throws: DropboxFailure.changed) {
                try await receiver.copyFromConnectedFolder(.dropbox(source), named: name, in: target, history: history) { true }
            }
        } else {
            #expect(try await receiver.copyFromConnectedFolder(.dropbox(source), named: name, in: target, history: history) { true } == .created)
        }
        #expect(await dropbox.metadataReads == 3)
        #expect(await dropbox.downloads == 1)
        #expect(await script.uploadedBodies == (changeSource ? 0 : 1))
        #expect(await script.remaining == 0)
        #expect(try await receiver.pendingPublications(in: target, history: history).isEmpty)
    }

    enum PaneCopyCase: CaseIterable, Sendable { case verified, changedSource, differentAccount, sameFolder }

    @Test(arguments: PaneCopyCase.allCases)
    func oneDrivePaneCopyBindsBothFoldersAndChecksTheSourceAgain(_ mode: PaneCopyCase) async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = OneDrivePublicationHistory(stateDirectory: directory)
        let name = "Pane copy.txt"
        let bytes = Data("Generated OneDrive note\n".utf8)
        let source = Self.readableFile
        let changed = source.replacingOccurrences(of: "item-one", with: "changed-tag")
        let sameAccount = mode == .verified || mode == .changedSource
        let root: Script.Step = .init(Self.graphRoot, Self.root)
        var sourceSteps = Self.connection + [.init(Self.rootChildren, Self.list([source])), root]
        if sameAccount {
            sourceSteps += Self.contentRead(media: Self.renamePath, entry: source, bytes: bytes)
                + [root, .init(Self.renamePath, mode == .verified ? source : changed)]
        }
        let sourceWire = Script(sourceSteps), sender = Self.session(sourceWire), read = try OneDriveConsent.generated()
        let displayed = try await sender.connect(read.consent, callback: read.callback)
        let selected = try #require(displayed.items.first)
        let offer = try await sender.oneDrivePaneCopySource(selected, in: displayed)

        let childChildren = Self.child + "/children"
        let route = Self.child + ":/" + name
        let outputID = "A1100FF6690!103"
        let outputPath = "/v1.0/drives/\(Self.driveID)/items/\(outputID)"
        let output = source.replacingOccurrences(of: "A1100FF6690!102", with: outputID)
            .replacingOccurrences(of: "Budget.txt", with: name)
            .replacingOccurrences(of: "\"id\":\"\(Self.rootID)\",\"driveId\"", with: "\"id\":\"\(Self.folderID)\",\"driveId\"")
        let vacancy = Self.checkedChild() + [Script.Step(route, "", status: 404)] + Self.checkedChild()
        var destinationSteps = Self.connection(allowingChanges: true) + Self.listingWithChild
        if mode != .sameFolder {
            destinationSteps += Self.checkedChild() + [Script.Step(childChildren, Self.list([]))] + Self.checkedChild()
        }
        if sameAccount {
            destinationSteps += vacancy + vacancy
            destinationSteps.append(.init(route + ":/createUploadSession", Self.uploadTicket(Self.uploadAddress), uploadSessionFor: name))
        }
        if mode == .verified {
            let fileChecks = Self.checkedChild() + [Script.Step(outputPath, output)]
            destinationSteps += vacancy + [Script.Step("/up/generated-file", output, status: 201, payload: bytes), .init(route, output)]
            destinationSteps += fileChecks + [
                .init(outputPath + "/content", "", status: 302, headers: ["Location": Self.consumerFixtureURL]),
                .init("/generated-content", String(decoding: bytes, as: UTF8.self), exactURL: Self.consumerFixtureURL)]
            destinationSteps += fileChecks + [Script.Step(route, output)] + Self.checkedChild()
        } else if mode == .differentAccount {
            destinationSteps = destinationSteps.map { step in
                Script.Step(step.path.replacingOccurrences(of: Self.driveID, with: "B2200FF6690"),
                    step.json.replacingOccurrences(of: Self.driveID, with: "B2200FF6690"), consentScope: step.consentScope)
            }
        }
        let destinationWire = Script(destinationSteps), receiver = Self.session(destinationWire)
        let write = try OneDriveConsent.generated(allowingChanges: true)
        let linked = try await receiver.connect(write.consent, callback: write.callback)
        let target = mode == .sameFolder ? linked : try await receiver.openFolder(#require(linked.items.first), in: linked)
        #expect(target.canReceiveFileCopy(from: displayed) == sameAccount)
        if mode == .verified {
            #expect(try await receiver.copyFromConnectedFolder(.oneDrive(offer), named: name, in: target, history: history) { true } == .created)
        } else {
            await #expect(throws: OneDriveFailure.changed) {
                try await receiver.copyFromConnectedFolder(.oneDrive(offer), named: name, in: target, history: history) { true }
            }
        }
        #expect(await sourceWire.remaining == 0)
        #expect(await destinationWire.remaining == 0)
        #expect(await destinationWire.uploadedBodies == (mode == .verified ? 1 : 0))
        #expect(try await receiver.pendingPublications(in: target, history: history).isEmpty)
    }

    enum StagedPaneCopy: CaseIterable, Sendable { case verified, shared, changed, interrupted }

    @Test(arguments: StagedPaneCopy.allCases)
    func stagesLargerOneDrivePaneCopiesAndVerifiesEachPublication(_ mode: StagedPaneCopy) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let history = OneDrivePublicationHistory(stateDirectory: state)
        let partSize = 5 << 20
        let whole = mode == .verified ? (17 << 20) + 17 : partSize + 1
        let bytes = Data(repeating: 0x41, count: whole - 1) + Data([0x42])
        let hash = try OneDriveQuickXor.compute(bytes).base64EncodedString()
        let name = "Pane copy.bin", outputID = "A1100FF6690!103"
        let route = Self.child + ":/" + name
        let outputPath = "/v1.0/drives/\(Self.driveID)/items/\(outputID)"
        let original = """
            {"id":"A1100FF6690!102","name":"Asset.bin","file":{"hashes":{"quickXorHash":"\(hash)"}},"size":\(whole),
             "eTag":"item-one","cTag":"content-one","parentReference":{"id":"\(Self.rootID)","driveId":"\(Self.driveID)"}}
            """
        let output = original.replacingOccurrences(of: "A1100FF6690!102", with: outputID)
            .replacingOccurrences(of: "Asset.bin", with: name)
            .replacingOccurrences(of: "\"id\":\"\(Self.rootID)\",\"driveId\"", with: "\"id\":\"\(Self.folderID)\",\"driveId\"")
        let sharing = original.replacingOccurrences(of: #""name":"Asset.bin""#, with: #""name":"Asset.bin","shared":{}"#)
        let sourceCheck = [Script.Step(Self.graphRoot, Self.root), .init(Self.renamePath, original)]
        var senderSteps = Self.connection + [.init(Self.rootChildren, Self.list([original])), .init(Self.graphRoot, Self.root)]
        if mode == .shared {
            senderSteps += [sourceCheck[0], .init(Self.renamePath, sharing)]
        } else {
            senderSteps += Self.contentRead(media: Self.renamePath, entry: original, bytes: bytes) + sourceCheck
            let last = mode == .changed ? original.replacingOccurrences(of: "content-one", with: "content-later") : original
            senderSteps += [sourceCheck[0], .init(Self.renamePath, last)]
            if mode == .verified { senderSteps += sourceCheck }
        }
        let senderWire = Script(senderSteps)
        let sender = Self.session(senderWire), read = try OneDriveConsent.generated()
        let displayed = try await sender.connect(read.consent, callback: read.callback)
        let item = try #require(displayed.items.first)
        #expect(item.canCopyWithinOneDrive && !item.canDuplicate)
        let source = try await sender.oneDrivePaneCopySource(item, in: displayed)

        let openTarget = Self.listingWithChild + Self.checkedChild()
            + [Script.Step(Self.child + "/children", Self.list([]))] + Self.checkedChild()
        let vacancy = Self.checkedChild() + [Script.Step(route, "", status: 404)] + Self.checkedChild()
        let nameCheck = Self.checkedChild() + [Script.Step(route, output)] + Self.checkedChild()
        let outputCheck = Self.checkedChild() + [Script.Step(outputPath, output)]
        let media = Script.Step(outputPath + "/content", "", status: 302, headers: ["Location": Self.consumerFixtureURL])
        let content = Script.Step("/generated-content", String(decoding: bytes, as: UTF8.self), exactURL: Self.consumerFixtureURL)
        var verification = nameCheck
        verification.append(contentsOf: Self.checkedChild())
        verification.append(contentsOf: outputCheck)
        verification.append(contentsOf: [media, content])
        verification.append(contentsOf: outputCheck)
        verification.append(.init(route, output))
        verification.append(contentsOf: Self.checkedChild())
        var receiverSteps = Self.connection(allowingChanges: true) + openTarget + vacancy
        if mode != .shared {
            receiverSteps += vacancy
            receiverSteps += [.init(route + ":/createUploadSession", Self.uploadTicket(Self.uploadAddress),
                                uploadSessionFor: name, uploadLength: whole)]
            receiverSteps += vacancy
            let expiration = Date().addingTimeInterval(600).formatted(.iso8601)
            let accepted = #"{"id":"\#(outputID)","name":"\#(name)","size":\#(whole),"file":{}}"#
            for start in stride(from: 0, to: whole, by: partSize) {
                let end = min(start + partSize, whole)
                if end == whole {
                    receiverSteps += vacancy
                    if mode == .changed { break }
                }
                let reply = end != whole
                    ? #"{"expirationDateTime":"\#(expiration)","nextExpectedRanges":["\#(end)-"]}"#
                    : mode == .interrupted ? "" : accepted
                let status = end != whole ? 202 : mode == .interrupted ? 503 : 201
                receiverSteps.append(.init("/up/generated-file", reply, status: status, payload: bytes.subdata(in: start..<end),
                    uploadRange: "bytes \(start)-\(end - 1)/\(whole)"))
            }
            if mode == .verified { receiverSteps += verification }
        }
        let receiverWire = Script(receiverSteps), receiver = Self.session(receiverWire)
        let write = try OneDriveConsent.generated(allowingChanges: true)
        let root = try await receiver.connect(write.consent, callback: write.callback)
        let target = try await receiver.openFolder(#require(root.items.first), in: root)
        let copy = { try await receiver.copyFromConnectedFolder(.oneDrive(source), named: name, in: target, history: history) { true } }
        if mode == .shared {
            await #expect(throws: OneDriveFailure.changed) { _ = try await copy() }
        } else {
            #expect(try await copy() == (mode == .verified ? .created : .needsReview))
        }
        let submitted = mode == .verified ? 4 : mode == .shared ? 0 : mode == .changed ? 1 : 2
        let requests = await (senderWire.remaining, receiverWire.remaining, senderWire.uploadedBodies, receiverWire.uploadedBodies)
        #expect(requests == (0, 0, 0, submitted))
        let pending = try await receiver.pendingPublications(in: target, history: history)
        #expect(pending.count == (mode == .changed || mode == .interrupted ? 1 : 0))
        if mode == .interrupted {
            await receiver.disconnect()
            let coldWire = Script(Self.connection + Self.listingWithChild + verification)
            let cold = Self.session(coldWire)
            let reopened = try await cold.connect(read.consent, callback: read.callback)
            let record = try #require(try await cold.pendingPublications(in: reopened, history: history).first)
            #expect(try await cold.checkPublication(record, in: reopened, history: history) == .matchingFileVisible)
            let coldRequests = await (coldWire.remaining, coldWire.uploadedBodies)
            #expect(coldRequests == (0, 0))
        }
    }

    enum DuplicateResult: CaseIterable, Sendable { case verified, occupied, shared, changedBeforeCommit, unconfirmed }

    @Test(arguments: DuplicateResult.allCases)
    func duplicateChecksTheSelectedRevisionAndCreatesOnlyAnAbsentName(_ result: DuplicateResult) async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = OneDrivePublicationHistory(stateDirectory: directory)
        let bytes = Data("Generated OneDrive note\n".utf8)
        let name = "Budget Copy.txt"
        let source = Self.readableFile
        let sourcePath = Self.renamePath
        let copy = source.replacingOccurrences(of: "Budget.txt", with: name).replacingOccurrences(of: "!102", with: "!107")
        let copyPath = sourcePath.replacingOccurrences(of: "!102", with: "!107")
        let byName = Self.graphRoot + ":/" + name
        var steps = Self.connection(allowingChanges: true) + [.init(Self.rootChildren, Self.list([source])), .init(Self.graphRoot, Self.root)]
        switch result {
        case .occupied:
            steps += [.init(Self.graphRoot, Self.root), .init(byName, copy)]
        case .shared:
            let shared = source.replacingOccurrences(of: #""size":24"#, with: #""size":24,"shared":{}"#)
            steps += Self.vacantFolder(name) + [.init(Self.graphRoot, Self.root), .init(sourcePath, shared)]
        case .verified, .changedBeforeCommit, .unconfirmed:
            steps += Self.vacantFolder(name) + Self.contentRead(media: sourcePath, entry: source, bytes: bytes)
            steps += Self.vacantFolder(name) + [.init(Self.uploadSessionRoute(name), Self.uploadTicket(Self.uploadAddress), uploadSessionFor: name)]
            let current = result == .changedBeforeCommit ? source.replacingOccurrences(of: "item-one", with: "new-revision") : source
            steps += Self.vacantFolder(name) + [.init(Self.graphRoot, Self.root), .init(sourcePath, current)]
            if result == .verified {
                steps += [.init("/up/generated-file", copy, status: 201, payload: bytes), .init(byName, copy)]
                steps += Self.contentRead(media: copyPath, entry: copy, bytes: bytes)
                steps += [.init(byName, copy), .init(Self.graphRoot, Self.root), .init(Self.graphRoot, Self.root), .init(sourcePath, source)]
            }
            if result == .unconfirmed { steps.append(.init("/up/generated-file", "", status: 503, payload: bytes)) }
        }
        let script = Script(steps)
        let session = Self.session(script)
        let consent = try OneDriveConsent.generated(allowingChanges: true)
        let page = try await session.connect(consent.consent, callback: consent.callback)
        let item = try #require(page.items.first)
        #expect(item.canDuplicate)
        let duplicate = { try await session.duplicateFile(item, named: name, in: page, history: history) { true } }
        switch result {
        case .verified: #expect(try await duplicate() == .created)
        case .unconfirmed: #expect(try await duplicate() == .needsReview)
        case .occupied: await #expect(throws: OneDriveFailure.nameInUse) { try await duplicate() }
        case .shared, .changedBeforeCommit: await #expect(throws: OneDriveFailure.changed) { try await duplicate() }
        }
        #expect(await script.remaining == 0)
        #expect(await script.uploadedBodies == (result == .verified || result == .unconfirmed ? 1 : 0))
        let pending = try await session.pendingPublications(in: page, history: history)
        #expect(pending.count == (result == .unconfirmed ? 1 : 0))
        await session.disconnect()
    }

    @Test(arguments: DropboxTargetFixture.Reply.allCases)
    func oneDriveCopyChecksVacancyAndSelectedVersionBeforeDropboxSubmission(_ reply: DropboxTargetFixture.Reply) async throws {
        let bytes = Data("Generated OneDrive note\n".utf8)
        let name = "OneDrive Copy.txt"
        var steps = Self.connection + [.init(Self.rootChildren, Self.list([Self.readableFile])), .init(Self.graphRoot, Self.root)]
        if reply != .occupied {
            steps += Self.contentRead(media: Self.renamePath, entry: Self.readableFile, bytes: bytes)
            if reply != .lateOccupied {
                steps += [.init(Self.graphRoot, Self.root),
                          .init(Self.renamePath, reply == .changedSource ? Self.renameRow(tag: "new-tag") : Self.readableFile)]
            }
        }
        let sourceWire = Script(steps)
        let sourceSession = Self.session(sourceWire)
        let oneDrive = try OneDriveConsent.generated()
        let sourcePage = try await sourceSession.connect(oneDrive.consent, callback: oneDrive.callback)
        let row = try #require(sourcePage.items.first)
        #expect(row.canCopyToDropbox)
        let source = try await sourceSession.dropboxCopySource(row, in: sourcePage)
        let targetWire = try DropboxTargetFixture(reply, name: name, bytes: bytes)
        let targetSession = DropboxSession(generatedRequest: { request, limit in
            try await targetWire.send(request, limit: limit)
        })
        let dropbox = try DropboxConsent.generated(allowingNewItems: true)
        let targetPage = try await targetSession.connect(dropbox.consent, callback: dropbox.callback)
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = DropboxPublicationHistory(stateDirectory: directory)
        switch reply {
        case .occupied, .lateOccupied:
            await #expect(throws: DropboxFailure.nameInUse) {
                try await targetSession.copyFromOneDrive(source, named: name, in: targetPage, history: history) { true }
            }
        case .changedSource:
            await #expect(throws: OneDriveFailure.changed) {
                try await targetSession.copyFromOneDrive(source, named: name, in: targetPage, history: history) { true }
            }
        case .confirmed, .lostResponse:
            let expected: DropboxPublicationOutcome = reply == .confirmed ? .created : .needsReview
            #expect(try await targetSession.copyFromOneDrive(source, named: name, in: targetPage, history: history) { true } == expected)
        }
        #expect(await sourceWire.remaining == 0)
        #expect(await targetWire.writes == (reply == .confirmed || reply == .lostResponse ? 1 : 0))
        #expect(try await targetSession.pendingPublications(in: targetPage, history: history).count == (reply == .lostResponse ? 1 : 0))
    }

    @Test func oneDriveCopyPublishesIntoPersonalDropboxFolder() async throws {
        let bytes = Data("Generated OneDrive note\n".utf8)
        let name = "OneDrive Copy.txt"
        let steps = Self.connection
            + [.init(Self.rootChildren, Self.list([Self.readableFile])), .init(Self.graphRoot, Self.root)]
            + Self.contentRead(media: Self.renamePath, entry: Self.readableFile, bytes: bytes)
            + [.init(Self.graphRoot, Self.root), .init(Self.renamePath, Self.readableFile)]
        let sourceWire = Script(steps)
        let sourceSession = Self.session(sourceWire)
        let oneDrive = try OneDriveConsent.generated()
        let sourcePage = try await sourceSession.connect(oneDrive.consent, callback: oneDrive.callback)
        let row = try #require(sourcePage.items.first)
        let source = try await sourceSession.dropboxCopySource(row, in: sourcePage)

        let targetWire = try DropboxTargetFixture(.confirmed, name: name, bytes: bytes, personalFolder: true)
        let targetSession = DropboxSession(generatedRequest: { request, limit in
            try await targetWire.send(request, limit: limit)
        })
        let dropbox = try DropboxConsent.generated(rememberingSignIn: true, access: .personalDropbox, personalFileAccess: .personalFolders)
        let home = try await targetSession.connect(dropbox.consent, callback: dropbox.callback)
        let folder = try #require(home.items.first)
        let targetPage = try await targetSession.openFolder(folder, from: home)
        #expect(targetPage.canAddPersonalFiles && !targetPage.canCreateFiles)
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = DropboxPublicationHistory(stateDirectory: directory)
        let outcome = try await targetSession.copyFromOneDrive(source, named: name, in: targetPage, history: history) { true }
        #expect(outcome == .created)
        #expect(await sourceWire.remaining == 0)
        #expect(await targetWire.writes == 1)
        #expect(try await targetSession.pendingPublications(in: targetPage, history: history).isEmpty)
    }

    @Test(arguments: [true, false])
    func nextcloudCopySourceRequiresTheSameUnsharedVersionAfterReading(changeTag: Bool) async throws {
        let bytes = Data("Generated OneDrive note\n".utf8)
        let previous = Self.readableFile
        let changed = changeTag ? Self.renameRow(tag: "new-tag")
            : previous.replacingOccurrences(of: #""file":{"#, with: #""shared":{},"file":{"#)
        try #require(changed != previous)
        let steps = Self.connection + [.init(Self.rootChildren, Self.list([previous])), .init(Self.graphRoot, Self.root)]
            + Self.contentRead(media: Self.renamePath, entry: previous, bytes: bytes)
            + [.init(Self.graphRoot, Self.root), .init(Self.renamePath, changed)]
        let script = Script(steps)
        let session = Self.session(script)
        let signIn = try OneDriveConsent.generated()
        let page = try await session.connect(signIn.consent, callback: signIn.callback)
        let item = try #require(page.items.first)
        #expect(item.canCopyToNextcloud)
        let source = try await session.nextcloudCopySource(item, in: page)
        #expect(try await source.read() == bytes)
        await #expect(throws: OneDriveFailure.changed) { try await source.revalidate() }
        #expect(await script.remaining == 0)
        await session.disconnect()
    }

    @Test(arguments: WebDAVCopyFixture.Condition.allCases)
    func webDAVCopyRequiresVacancyAndTheSameOriginal(_ condition: WebDAVCopyFixture.Condition) async throws {
        let bytes = Data("Generated OneDrive note\n".utf8)
        let dav = WebDAVCopyFixture(bytes: bytes, condition: condition)
        let sourceSession = WebDAVSession(generatedRequest: { request, _, limit in try await dav.send(request, limit: limit) })
        let server = try WebDAVServer(address: "https://dav.example.test")
        let sourcePage = try await sourceSession.connectOwnCloud(to: server, username: "generated", appPassword: "test-app-pass")
        let row = try #require(sourcePage.items.first)
        #expect(sourcePage.canCopyToOneDrive(row) == (condition != .shared))
        if condition == .shared {
            await #expect(throws: WebDAVFailure.unsupportedFile) {
                _ = try await sourceSession.oneDriveCopySource(row, in: sourcePage)
            }
            #expect(await dav.downloads == 0)
            return
        }
        let source = try await sourceSession.oneDriveCopySource(row, in: sourcePage)
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = OneDrivePublicationHistory(stateDirectory: directory)
        let name = "DAV Copy.txt"
        let entry = Self.readableFile.replacingOccurrences(of: "Budget.txt", with: name)
        let route = Self.graphRoot + ":/" + name
        var steps = Self.connection(allowingChanges: true) + [.init(Self.rootChildren, Self.list([])), .init(Self.graphRoot, Self.root)]
        if condition == .occupied { steps += [.init(Self.graphRoot, Self.root), .init(route, entry)] }
        else {
            steps += Self.vacantFolder(name)
            if condition != .changedParent {
                steps += Self.vacantFolder(name)
                steps += [.init(Self.uploadSessionRoute(name), Self.uploadTicket(Self.uploadAddress), uploadSessionFor: name)]
            }
            if condition == .stable {
                steps += Self.vacantFolder(name)
                steps += [.init("/up/generated-file", entry, status: 201, payload: bytes), .init(route, entry)]
                steps += Self.contentRead(media: Self.renamePath, entry: entry, bytes: bytes)
                steps += [.init(route, entry), .init(Self.graphRoot, Self.root)]
            }
        }
        let script = Script(steps), receiver = Self.session(script)
        let consent = try OneDriveConsent.generated(allowingChanges: true)
        let target = try await receiver.connect(consent.consent, callback: consent.callback)
        switch condition {
        case .occupied:
            await #expect(throws: OneDriveFailure.nameInUse) {
                try await receiver.copyFromConnectedFolder(.webDAV(source), named: name, in: target, history: history) { true }
            }
        case .changedParent, .changedVersion:
            await #expect(throws: WebDAVFailure.changed) {
                try await receiver.copyFromConnectedFolder(.webDAV(source), named: name, in: target, history: history) { true }
            }
        case .stable:
            #expect(try await receiver.copyFromConnectedFolder(.webDAV(source), named: name, in: target, history: history) { true } == .created)
        case .shared: Issue.record("Shared rows should refuse before the target connects")
        }
        #expect(await dav.downloads == (condition == .stable || condition == .changedVersion ? 1 : 0))
        #expect(await script.uploadedBodies == (condition == .stable ? 1 : 0))
        #expect(await script.remaining == 0)
        #expect(try await receiver.pendingPublications(in: target, history: history).isEmpty)
    }

    @Test func fileGroupUsesSingleRangeCreateOnlyAndVerifiesEachCopiedFile() async throws {
        let folder = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let bytes = Data("Generated OneDrive note\n".utf8)
        let names = ["First.txt", "Second.txt"]
        var selected = [OneDriveUploadSelection]()
        for name in names {
            let file = folder.appendingPathComponent(name)
            try bytes.write(to: file, options: .withoutOverwriting)
            selected.append(try await OneDriveUploadSelection.observe(file, excluding: [], retaining: true))
        }
        var steps = Self.connection(allowingChanges: true) + [.init(Self.rootChildren, Self.list([])), .init(Self.graphRoot, Self.root)]
        for name in names { steps += Self.vacantFolder(name) }
        for (index, name) in names.enumerated() {
            let originalID = "A1100FF6690!102"
            let newID = "A1100FF6690!5" + String(index)
            let entry = Self.readableFile.replacingOccurrences(of: "Budget.txt", with: name)
                .replacingOccurrences(of: originalID, with: newID)
            let path = Self.graphRoot + ":/" + name
            let media = Self.renamePath.replacingOccurrences(of: originalID, with: newID)
            steps += Self.vacantFolder(name) + Self.vacantFolder(name)
            steps.append(.init(Self.uploadSessionRoute(name), Self.uploadTicket(Self.uploadAddress), uploadSessionFor: name))
            steps += Self.vacantFolder(name)
            steps += [.init("/up/generated-file", entry, status: 201, payload: bytes), .init(path, entry)]
            steps += Self.contentRead(media: media, entry: entry, bytes: bytes)
            steps += [.init(path, entry), .init(Self.graphRoot, Self.root)]
        }
        let script = Script(steps)
        let session = Self.session(script)
        let consent = try OneDriveConsent.generated(allowingChanges: true)
        let page = try await session.connect(consent.consent, callback: consent.callback)
        let history = OneDrivePublicationHistory(stateDirectory: folder)
        let report = try await session.uploadNewFiles(selected, excluding: [], in: page, history: history, confirming: { true }) { _, _ in }
        #expect(report.stop == nil && report.verified == 2 && report.total == 2)
        #expect(await script.remaining == 0)
        #expect(await script.uploadedBodies == 2)
        #expect(try await session.pendingPublications(in: page, history: history).isEmpty)
    }

    @Test func refusesContinuationThatLeavesItsGraphHostOrExactFolder() async throws {
        let consent = try OneDriveConsent.generated()
        for invalid in [
            "https://example.test\(Self.rootChildren)?$skiptoken=one",
            "https://graph.microsoft.com\(Self.child)/children?$skiptoken=one",
            "https://graph.microsoft.com\(Self.rootChildren)?$skiptoken=one&$skipToken=two",
            "https://graph.microsoft.com\(Self.rootChildren)?$skiptoken=one&$expand=permissions",
        ] {
            let script = Script(Self.connection + [.init(Self.rootChildren, Self.list([], next: invalid))])
            await #expect(throws: OneDriveFailure.unexpectedReply) {
                try await Self.session(script).connect(consent.consent, callback: consent.callback)
            }
            #expect(await script.remaining == 0)
        }
    }

    @Test func refusesFolderThatChangedParentsDuringItsListing() async throws {
        let moved = Self.folder.replacingOccurrences(of: "\"id\":\"\(Self.rootID)\",\"driveId\"",
                                                       with: "\"id\":\"different-parent\",\"driveId\"")
        let script = Script(Self.connection + [
            .init(Self.rootChildren, Self.list([Self.folder])),
            .init(Self.graphRoot, Self.root),
            .init(Self.graphRoot, Self.root), .init(Self.child, Self.folder),
            .init(Self.child + "/children", Self.list([])),
            .init(Self.graphRoot, Self.root), .init(Self.child, moved),
        ])
        let session = Self.session(script)
        let consent = try OneDriveConsent.generated()
        let root = try await session.connect(consent.consent, callback: consent.callback)
        let row = try #require(root.items.first)
        await #expect(throws: OneDriveFailure.changed) { try await session.openFolder(row, in: root) }
        #expect(await script.remaining == 0)
    }
    #endif

    @Test func quickXorMatchesTheEmptyShortAndWrappedVectors() throws {
        #expect(try OneDriveQuickXor.compute(Data()).base64EncodedString() == "AAAAAAAAAAAAAAAAAAAAAAAAAAA=")
        #expect(try OneDriveQuickXor.compute(Data("abc".utf8)).base64EncodedString() == "YRDDGAAAAAAAAAAAAwAAAAAAAAA=")
        let many = Data((0..<400).map { UInt8(truncatingIfNeeded: $0) })
        #expect(try OneDriveQuickXor.compute(many).base64EncodedString() == "BWrffQPvBVsJElHXbHhLtgZYuIM=")
    }

    #if DEBUG
    @Test func refusesUnsignedOriginsCorruptBytesAndChangedVersion() async throws {
        let auth = try OneDriveConsent.generated()
        let row = Self.readableFile
        let filePath = "/v1.0/drives/\(Self.driveID)/items/A1100FF6690!102"
        let ready = Self.connection + [.init(Self.rootChildren, Self.list([row])), .init(Self.graphRoot, Self.root)]
        let before: [Script.Step] = [.init(Self.graphRoot, Self.root), .init(filePath, row)]
        let gate = filePath + "/content"
        let aliases = [
            "https://files.1drv.com.example.test/generated",
            "http://generated.files.1drv.com/generated",
            "https://generated.files.1drv.com:1234/generated",
            "https://guest@generated.files.1drv.com/generated",
        ]
        for alias in aliases {
            let script = Script(ready + before + [.init(gate, "", status: 302, headers: ["Location": alias])])
            let session = Self.session(script)
            let page = try await session.connect(auth.consent, callback: auth.callback)
            let item = try #require(page.items.first)
            await #expect(throws: OneDriveFailure.unverifiedDownloadAddress) { try await session.readText(item, in: page) }
            #expect(await script.remaining == 0)
        }

        let content = Self.consumerFixtureURL
        let redirect: Script.Step = .init(gate, "", status: 302, headers: ["Location": content])
        let body = "Generated OneDrive note\n"
        let bad = Script(ready + before + [redirect, .init("/generated-content", "generated OneDrive note\n", exactURL: content)])
        let badSession = Self.session(bad)
        let badPage = try await badSession.connect(auth.consent, callback: auth.callback)
        let badItem = try #require(badPage.items.first)
        await #expect(throws: OneDriveFailure.changed) { try await badSession.readText(badItem, in: badPage) }
        #expect(await bad.remaining == 0)

        let after: [Script.Step] = [.init(Self.graphRoot, Self.root),
            .init(filePath, row.replacingOccurrences(of: "content-one", with: "later-content"))]
        let stale = Script(ready + before + [redirect, .init("/generated-content", body, exactURL: content)] + after)
        let staleSession = Self.session(stale)
        let stalePage = try await staleSession.connect(auth.consent, callback: auth.callback)
        let staleItem = try #require(stalePage.items.first)
        await #expect(throws: OneDriveFailure.changed) { try await staleSession.readText(staleItem, in: stalePage) }
        #expect(await stale.remaining == 0)
    }

    @Test func checksOneDriveVersionMetadataAndReadsOnlyTheSelectedHistoricalContent() async throws {
        let path = Self.renamePath
        let versionPath = path + "/versions"
        let currentRoute = versionPath + "/current"
        let oldRoute = versionPath + "/3.0"
        let oldAddress = "https://generated.files.1drv.com/earlier-content?proof=generated"
        let olderText = "Older OneDrive content\n"
        let currentText = "Generated OneDrive note\n"
        let current = #"{"id":"4.0","size":24,"lastModifiedDateTime":"2026-11-24T11:00:00Z"}"#
        let older = #"{"id":"3.0","size":\#(olderText.utf8.count),"lastModifiedDateTime":"2026-11-24T10:00:00Z"}"#
        let listedOlder = String(older.dropLast()) + #","lastModifiedBy":{"user":{"displayName":"Example Editor","email":"omitted@example.test"}}}"#
        let row = Self.readableFile
        let ready: [Script.Step] = Self.connection + [.init(Self.rootChildren, Self.list([row])), .init(Self.graphRoot, Self.root)]
        let selected: [Script.Step] = [.init(Self.graphRoot, Self.root), .init(path, row)]
        let history = selected + [.init(currentRoute, current), .init(versionPath, Self.list([current, listedOlder], next: "unfollowed")),
            .init(currentRoute, current)] + selected
        let before: [Script.Step] = [.init(currentRoute, current), .init(oldRoute, older)] + selected
        let oldBody: [Script.Step] = [.init(oldRoute + "/content", "", status: 302, headers: ["Location": oldAddress]),
            .init("/earlier-content", olderText, exactURL: oldAddress)]
        let currentBody: [Script.Step] = selected + [
            .init(path + "/content", "", status: 302, headers: ["Location": Self.consumerFixtureURL]),
            .init("/generated-content", currentText, exactURL: Self.consumerFixtureURL),
        ] + selected
        let lateChange: [Script.Step] = [.init(currentRoute, current),
            .init(oldRoute, older.replacingOccurrences(of: "10:00:00", with: "09:00:00"))]
        let foreignRedirect = Script.Step(oldRoute + "/content", "", status: 302,
            headers: ["Location": "https://generated.files.1drv.com.example.test/earlier-content"])
        var steps = ready
        for phase in [history, before, oldBody, currentBody, before, before, oldBody, lateChange, before] {
            steps.append(contentsOf: phase)
        }
        steps.append(foreignRedirect)
        let script = Script(steps)
        let session = Self.session(script), auth = try OneDriveConsent.generated()
        let page = try await session.connect(auth.consent, callback: auth.callback)
        let file = try #require(page.items.first)
        let report = try await session.versionHistory(for: file, in: page)
        let version = try #require(report.versions.first)
        #expect(report.versions.count == 1 && report.isIncomplete && report.canCompare)
        #expect(version.canReadText && version.byteCount == Int64(olderText.utf8.count))
        #expect(version.modifiedBy == "Example Editor")
        let pair = try await session.compareTextVersion(version.id, from: report, in: page)
        #expect(pair.left.encoded == Data(olderText.utf8) && pair.right.encoded == Data(currentText.utf8))
        await #expect(throws: OneDriveFailure.changed) { try await session.readTextVersion(version.id, from: report, in: page) }
        await #expect(throws: OneDriveFailure.unverifiedDownloadAddress) {
            try await session.readTextVersion(version.id, from: report, in: page)
        }
        #expect(await script.remaining == 0)
    }

    enum EarlierRestoreResult: CaseIterable, Sendable {
        case verified, stopped, changedBeforeSubmit, lostResponse, previousMissing, storedVerified, storedLostResponse, replacedReceipt

        var storedFile: Bool { self == .storedVerified || self == .storedLostResponse }
        var verified: Bool { self == .verified || self == .storedVerified }
        var lostResponse: Bool { self == .lostResponse || self == .storedLostResponse }
    }

    @Test(arguments: EarlierRestoreResult.allCases)
    func restoresOnlyTheCheckedOneDriveVersionAndCanReviewAnUncertainResult(_ mode: EarlierRestoreResult) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let history = OneDrivePublicationHistory(stateDirectory: state)
        let name = mode.storedFile ? "Budget.bin" : "Budget.txt"
        let itemPath = Self.renamePath, namePath = Self.graphRoot + ":/" + name
        let versions = itemPath + "/versions", earlierPath = versions + "/3.0", currentPath = versions + "/current"
        let priorPath = versions + "/4.0"
        let oldBytes = mode.storedFile ? Data(repeating: 0xFE, count: (64 << 10) + 11) : Data("Checked older note.\n".utf8)
        let originalBytes = mode.storedFile ? Data(repeating: 0xFF, count: (64 << 10) + 23) : Data("Generated OneDrive note\n".utf8)
        func fileRow(_ bytes: Data, tag: String, contentTag: String) throws -> String {
            Self.renameRow(name: name, tag: tag)
                .replacingOccurrences(of: "\"size\":24", with: "\"size\":\(bytes.count)")
                .replacingOccurrences(of: "content-one", with: contentTag)
                .replacingOccurrences(of: "ZiX1M8koW8DWm5glGcET3FAGIsg=", with: try OneDriveQuickXor.compute(bytes).base64EncodedString())
        }
        let file = try fileRow(originalBytes, tag: "item-one", contentTag: "content-one")
        let current = #"{"id":"4.0","size":\#(originalBytes.count),"lastModifiedDateTime":"2026-11-24T11:00:00Z"}"#
        let earlier = #"{"id":"3.0","size":\#(oldBytes.count),"lastModifiedDateTime":"2026-11-24T10:00:00Z"}"#
        let restored = #"{"id":"5.0","size":\#(oldBytes.count),"lastModifiedDateTime":"2026-11-24T12:00:00Z"}"#
        let restoredFile = try fileRow(oldBytes, tag: "item-restored", contentTag: "content-restored")
        let root = Script.Step(Self.graphRoot, Self.root)
        let selection = [root, .init(itemPath, file)]
        let open = Self.connection(allowingChanges: true) + [.init(Self.rootChildren, Self.list([file])), root]
        let catalog: [Script.Step] = [.init(currentPath, current), .init(versions, Self.list([current, earlier])), .init(currentPath, current)]
        let originalCheck: [Script.Step] = [.init(currentPath, current), .init(earlierPath, earlier)] + selection
        let oldAddress = "https://generated.files.1drv.com/earlier-content?proof=chosen"
        let priorAddress = "https://generated.files.1drv.com/earlier-content?proof=previous"
        let chosenBody: [Script.Step] = [.init(earlierPath + "/content", "", status: 302, headers: ["Location": oldAddress]),
            .init("/earlier-content", "", exactURL: oldAddress, responseBody: oldBytes)]
        let currentBody = Self.contentRead(media: itemPath, entry: file, bytes: originalBytes)
        let previousBody: [Script.Step] = [.init(priorPath + "/content", "", status: 302, headers: ["Location": priorAddress]),
            .init("/earlier-content", "", exactURL: priorAddress, responseBody: originalBytes)]
        let restoredCheck: [Script.Step] = [.init(currentPath, restored), .init(priorPath, current), root, .init(itemPath, restoredFile)]
        let readbackStart = [root, .init(namePath, restoredFile), .init(currentPath, restored)]
            + Self.contentRead(media: itemPath, entry: restoredFile, bytes: oldBytes)
        let readback = readbackStart + restoredCheck + previousBody + restoredCheck
            + [.init(currentPath, restored), .init(namePath, restoredFile), root]

        var steps = open + selection + catalog + selection
        if mode != .stopped {
            steps += originalCheck + chosenBody + currentBody + originalCheck
            if mode == .changedBeforeSubmit {
                steps += [.init(currentPath, restored)]
            } else {
                steps += originalCheck
                let status = mode.lostResponse || mode == .replacedReceipt ? 503 : 204
                steps += [.init(earlierPath + "/restoreVersion", "", status: status, restoresVersion: true)]
                if mode.verified { steps += readback }
                if mode == .previousMissing { steps += readbackStart + [.init(currentPath, restored), .init(priorPath, "", status: 404)] }
            }
        }
        let script = Script(steps)
        let auth = try OneDriveConsent.generated(allowingChanges: true)
        let session = OneDriveSession(generatedRequest: { request, limit in
            let reply = try await script.send(request, limit: limit)
            if mode == .replacedReceipt, request.httpMethod == "GET", await script.remaining == 1 {
                try Self.replaceStoredPublication(in: state)
            }
            return reply
        })
        let page = try await session.connect(auth.consent, callback: auth.callback)
        let item = try #require(page.items.first)
        let result = try await session.versionHistory(for: item, in: page)
        let version = try #require(result.versions.first)
        #expect(result.canRestore && version.canRestore)
        if mode.storedFile { #expect(!result.canCompare && !version.canReadText) }
        if mode == .stopped || mode == .changedBeforeSubmit {
            await #expect(throws: OneDriveFailure.changed) {
                try await session.restoreEarlierVersion(version.id, from: result, in: page, history: history) { mode != .stopped }
            }
        } else {
            let outcome = try await session.restoreEarlierVersion(version.id, from: result, in: page, history: history)
            let expected: OneDriveVersionRestoreOutcome = if mode.verified { .restored }
                else if mode == .replacedReceipt { .stoppedWithLocalRecord }
                else { .needsReview }
            #expect(outcome == expected)
        }
        #expect(await script.remaining == (mode == .replacedReceipt ? 1 : 0))
        let noWrite = [.stopped, .changedBeforeSubmit, .replacedReceipt].contains(mode)
        #expect(await script.versionRestores == (noWrite ? 0 : 1))
        let records = try await session.pendingPublications(in: page, history: history)
        if mode.lostResponse || mode == .previousMissing {
            let record = try #require(records.first)
            #expect(records.count == 1 && record.intent.version == (mode.storedFile ? 17 : 15))
            #expect(record.title == "Restore Earlier Version · " + name)
            let coldScript = Script(open + readback), cold = Self.session(coldScript)
            let coldPage = try await cold.connect(auth.consent, callback: auth.callback)
            #expect(try await cold.checkPublication(record, in: coldPage, history: history) == .earlierVersionRestored)
            #expect(await coldScript.remaining == 0)
            #expect(await coldScript.versionRestores == 0)
        } else { #expect(records.count == (mode == .replacedReceipt ? 1 : 0)) }
    }

    enum EarlierCopyResult: CaseIterable, Sendable { case verified, occupied, cancelled, shared, changedBeforeCommit, lostResponse }

    @Test(arguments: EarlierCopyResult.allCases)
    func copiesOnlyTheSelectedEarlierOneDriveVersionUnderANewName(_ result: EarlierCopyResult) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let history = OneDrivePublicationHistory(stateDirectory: state)
        let file = Self.readableFile, path = Self.renamePath
        let versions = path + "/versions", earlierRoute = versions + "/3.0"
        let earlierText = "Earlier OneDrive draft.\n", bytes = Data(earlierText.utf8)
        let earlierURL = "https://generated.files.1drv.com/earlier-content?proof=generated"
        let current = #"{"id":"4.0","size":24,"lastModifiedDateTime":"2026-11-24T11:00:00Z"}"#
        let earlier = #"{"id":"3.0","size":\#(bytes.count),"lastModifiedDateTime":"2026-11-24T10:00:00Z"}"#
        let name = "Earlier Budget.txt", named = Self.graphRoot + ":/" + name
        let hash = try OneDriveQuickXor.compute(bytes).base64EncodedString()
        let output = file.replacingOccurrences(of: "!102", with: "!107")
            .replacingOccurrences(of: "Budget.txt", with: name)
            .replacingOccurrences(of: #""size":24"#, with: "\"size\":\(bytes.count)")
            .replacingOccurrences(of: "ZiX1M8koW8DWm5glGcET3FAGIsg=", with: hash)
        let outputPath = path.replacingOccurrences(of: "!102", with: "!107")
        let selected: [Script.Step] = [.init(Self.graphRoot, Self.root), .init(path, file)]
        let recheck: [Script.Step] = [.init(versions + "/current", current), .init(earlierRoute, earlier)]
        var steps = Self.connection(allowingChanges: true) + [.init(Self.rootChildren, Self.list([file])), .init(Self.graphRoot, Self.root)]
        steps += selected + [.init(versions + "/current", current), .init(versions, Self.list([current, earlier])),
            .init(versions + "/current", current)] + selected
        switch result {
        case .occupied:
            steps += [.init(Self.graphRoot, Self.root), .init(named, output)]
        case .cancelled:
            steps += Self.vacantFolder(name)
        case .shared:
            let shared = file.replacingOccurrences(of: #""size":24"#, with: #""size":24,"shared":{}"#)
            steps += Self.vacantFolder(name) + recheck + [.init(Self.graphRoot, Self.root), .init(path, shared)]
        case .verified, .changedBeforeCommit, .lostResponse:
            steps += Self.vacantFolder(name) + recheck + selected
            steps += [.init(earlierRoute + "/content", "", status: 302, headers: ["Location": earlierURL]),
                .init("/earlier-content", earlierText, exactURL: earlierURL)]
            steps += recheck + selected + Self.vacantFolder(name)
            steps += [.init(Self.uploadSessionRoute(name), Self.uploadTicket(Self.uploadAddress), uploadSessionFor: name)]
            steps += Self.vacantFolder(name)
            if result == .changedBeforeCommit {
                steps += [.init(versions + "/current", current),
                    .init(earlierRoute, earlier.replacingOccurrences(of: "10:00:00", with: "09:00:00"))]
            } else if result == .lostResponse {
                steps += recheck + selected + [.init("/up/generated-file", "", status: 503, payload: bytes)]
            } else {
                steps += recheck + selected + [.init("/up/generated-file", output, status: 201, payload: bytes), .init(named, output)]
                steps += Self.contentRead(media: outputPath, entry: output, bytes: bytes)
                steps += [.init(named, output), .init(Self.graphRoot, Self.root)] + recheck + selected
            }
        }
        let script = Script(steps), session = Self.session(script)
        let consent = try OneDriveConsent.generated(allowingChanges: true)
        let page = try await session.connect(consent.consent, callback: consent.callback)
        let original = try #require(page.items.first)
        let report = try await session.versionHistory(for: original, in: page)
        let version = try #require(report.versions.first)
        #expect(version.canCopyToNewFile && original.canDuplicate)
        let copy = {
            try await session.copyEarlierVersion(version.id, from: report, named: name, in: page, history: history) { result != .cancelled }
        }
        switch result {
        case .verified: #expect(try await copy() == .created)
        case .lostResponse: #expect(try await copy() == .needsReview)
        case .occupied: await #expect(throws: OneDriveFailure.nameInUse) { try await copy() }
        case .cancelled, .shared, .changedBeforeCommit: await #expect(throws: OneDriveFailure.changed) { try await copy() }
        }
        #expect(await script.remaining == 0)
        #expect(await script.uploadedBodies == (result == .verified || result == .lostResponse ? 1 : 0))
        let records = try await session.pendingPublications(in: page, history: OneDrivePublicationHistory(stateDirectory: state))
        #expect(records.map(\.name) == (result == .lostResponse ? [name] : []))
    }

    enum EarlierPaneCopyResult: CaseIterable, Sendable {
        case verified, changedRevision, sharedSource, changedDestinationPage, occupiedAtCommit, reusedSourceID, lostResponse
    }

    @Test(arguments: EarlierPaneCopyResult.allCases)
    func copiesTheCheckedOneDriveEarlierVersionToAnotherPane(_ mode: EarlierPaneCopyResult) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let history = OneDrivePublicationHistory(stateDirectory: state)
        let original = Self.readableFile, originalPath = Self.renamePath
        let versionsPath = originalPath + "/versions", earlierPath = versionsPath + "/3.0"
        let earlierText = "Generated earlier pane version.\n", bytes = Data(earlierText.utf8)
        let earlierURL = "https://generated.files.1drv.com/earlier-content?proof=generated-pane"
        let current = #"{"id":"4.0","size":24,"lastModifiedDateTime":"2026-11-24T11:00:00Z"}"#
        let older = #"{"id":"3.0","size":\#(bytes.count),"lastModifiedDateTime":"2026-11-24T10:00:00Z"}"#
        let root = Script.Step(Self.graphRoot, Self.root)
        let selected = [root, Script.Step(originalPath, original)]
        let version = [Script.Step(versionsPath + "/current", current), .init(earlierPath, older)]
        var sourceSteps = Self.connection + [.init(Self.rootChildren, Self.list([original])), root]
        sourceSteps += selected + [.init(versionsPath + "/current", current), .init(versionsPath, Self.list([current, older])),
            .init(versionsPath + "/current", current)] + selected

        let name = "Earlier Pane.txt", route = Self.child + ":/" + name
        let outputID = "\(Self.driveID)!107", outputPath = "/v1.0/drives/\(Self.driveID)/items/\(outputID)"
        let hash = try OneDriveQuickXor.compute(bytes).base64EncodedString()
        let output = original.replacingOccurrences(of: "\(Self.driveID)!102", with: outputID)
            .replacingOccurrences(of: "Budget.txt", with: name)
            .replacingOccurrences(of: "\"id\":\"\(Self.rootID)\",\"driveId\"", with: "\"id\":\"\(Self.folderID)\",\"driveId\"")
            .replacingOccurrences(of: #""size":24"#, with: "\"size\":\(bytes.count)")
            .replacingOccurrences(of: "ZiX1M8koW8DWm5glGcET3FAGIsg=", with: hash)
        let folder = Self.checkedChild()
        let vacancy = folder + [Script.Step(route, "", status: 404)] + folder
        let readback = folder + [Script.Step(outputPath, output),
            .init(outputPath + "/content", "", status: 302, headers: ["Location": Self.consumerFixtureURL]),
            .init("/generated-content", "", exactURL: Self.consumerFixtureURL, responseBody: bytes)]
            + folder + [Script.Step(outputPath, output)]
        let children = folder + [Script.Step(Self.child + "/children", Self.list([]))] + folder
        var targetSteps = Self.connection(allowingChanges: true) + Self.listingWithChild + children
        if mode == .changedDestinationPage {
            targetSteps += children
        } else {
            targetSteps += vacancy
            sourceSteps += version
            if mode == .sharedSource {
                let shared = original.replacingOccurrences(of: #""size":24"#, with: #""size":24,"shared":{}"#)
                sourceSteps += [root, .init(originalPath, shared)]
            } else {
                sourceSteps += selected + [.init(earlierPath + "/content", "", status: 302, headers: ["Location": earlierURL]),
                    .init("/earlier-content", earlierText, exactURL: earlierURL)] + version + selected
                targetSteps += vacancy + [.init(route + ":/createUploadSession", Self.uploadTicket(Self.uploadAddress),
                    uploadSessionFor: name, uploadLength: bytes.count)]
                if mode == .changedRevision {
                    sourceSteps += [.init(versionsPath + "/current", current),
                        .init(earlierPath, older.replacingOccurrences(of: "10:00:00", with: "09:00:00"))]
                } else {
                    sourceSteps += version + selected
                    targetSteps += vacancy
                    switch mode {
                    case .verified:
                        targetSteps += [.init("/up/generated-file", output, status: 201, payload: bytes), .init(route, output)]
                        targetSteps += readback + [.init(route, output)] + folder
                        sourceSteps += version + selected
                    case .occupiedAtCommit:
                        let occupant = output.replacingOccurrences(of: outputID, with: "\(Self.driveID)!108")
                        targetSteps += [.init("/up/generated-file", #"{"error":{"code":"nameAlreadyExists"}}"#, status: 409, payload: bytes)]
                        targetSteps += folder + [.init(route, occupant)] + folder
                    case .reusedSourceID:
                        let response = output.replacingOccurrences(of: outputID, with: "\(Self.driveID)!102")
                        targetSteps += [.init("/up/generated-file", response, status: 201, payload: bytes)]
                    case .lostResponse:
                        targetSteps += [.init("/up/generated-file", "", status: 503, payload: bytes)]
                    default: break
                    }
                }
            }
        }

        let sourceWire = Script(sourceSteps), source = Self.session(sourceWire)
        let targetWire = Script(targetSteps), receiver = Self.session(targetWire)
        let read = try OneDriveConsent.generated(), write = try OneDriveConsent.generated(allowingChanges: true)
        let page = try await source.connect(read.consent, callback: read.callback)
        let item = try #require(page.items.first)
        let report = try await source.versionHistory(for: item, in: page)
        let earlier = try #require(report.versions.first)
        let catalog = try await receiver.connect(write.consent, callback: write.callback)
        let target = try await receiver.openFolder(try #require(catalog.items.first), in: catalog)
        #expect(!page.canCreateFolder && target.canReceiveFileCopy(from: page))
        let offered = try await source.priorVersionPaneCopySource(earlier.id, from: report, in: page, to: target)
        let currentTarget = mode == .changedDestinationPage ? try await receiver.list(target.folder) : target
        func copy() async throws -> OneDrivePublicationOutcome {
            try await receiver.copyFromConnectedFolder(.oneDrive(offered), named: name, in: currentTarget, history: history) { true }
        }
        switch mode {
        case .verified: #expect(try await copy() == .created)
        case .occupiedAtCommit: #expect(try await copy() == .nameInUse)
        case .lostResponse, .reusedSourceID: #expect(try await copy() == .needsReview)
        case .changedRevision, .sharedSource, .changedDestinationPage:
            await #expect(throws: OneDriveFailure.changed) { try await copy() }
        }
        #expect(await sourceWire.remaining == 0)
        #expect(await sourceWire.uploadedBodies == 0)
        #expect(await sourceWire.versionRestores == 0)
        #expect(await targetWire.remaining == 0)
        let submitted = [EarlierPaneCopyResult.verified, .occupiedAtCommit, .reusedSourceID, .lostResponse].contains(mode)
        #expect(await targetWire.uploadedBodies == (submitted ? 1 : 0))
        let records = try await receiver.pendingPublications(in: currentTarget, history: history)
        #expect(records.count == (mode == .lostResponse || mode == .reusedSourceID ? 1 : 0))
        if mode == .lostResponse {
            var coldSteps: [Script.Step] = Self.connection
            coldSteps += Self.listingWithChild
            coldSteps += folder
            coldSteps.append(.init(route, output))
            coldSteps += folder
            coldSteps += readback
            coldSteps.append(.init(route, output))
            coldSteps += folder
            let coldWire = Script(coldSteps)
            let cold = Self.session(coldWire)
            let reopened = try await cold.connect(read.consent, callback: read.callback)
            let record = try #require(records.first)
            #expect(try await cold.checkPublication(record, in: reopened, history: history) == .matchingFileVisible)
            #expect(await coldWire.remaining == 0)
            #expect(await coldWire.uploadedBodies == 0)
        }
    }

    enum DraftReplacementCase: CaseIterable, Sendable {
        case unchanged, verified, staleEditorRow, staleOriginalTag, checkedOutOriginal, checkedOutAfterCopy, lostRecycleResponse, missingDeletedFacet
        case stoppedAfterRecycleAcknowledgement
        case visitChangedAfterFinalClaim, stoppedAfterFinalClaim
        case preparedCopyMissingBeforeRecycle, preparedCopyChangedBeforeRecycle
        case finalNameConflict, preparedCopyLost, reusedPreparedID, lostFinalResponse
        case copyChangedBeforeColdFinish, lostColdFinalResponse, replacedLocalReceipt
    }

    @Test(arguments: DraftReplacementCase.allCases)
    func replacesOneDriveDraftOnlyAfterVerifyingTheCopyAndRecycleBin(_ mode: DraftReplacementCase) async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = OneDrivePublicationHistory(stateDirectory: directory)
        let originalName = "Budget.txt", preparedName = "Budget Edited Copy.txt"
        let originalID = "\(Self.driveID)!102", preparedID = "\(Self.driveID)!151", finalID = "\(Self.driveID)!152"
        let originalBytes = Data("Generated OneDrive note\n".utf8)
        let editedBytes = mode == .unchanged ? originalBytes : Data("Generated replacement text.\n".utf8)
        let edited = try TextDocumentValue.original(editedBytes)
        let editedHash = try OneDriveQuickXor.compute(editedBytes).base64EncodedString()
        let original = Self.renameRow()
        let root = Script.Step(Self.graphRoot, Self.root)
        let originalRoute = Self.renamePath
        let finalUploadAddress = "https://generated.up.1drv.com/up/generated-file?ticket=replacement"
        func itemRoute(_ id: String) -> String { "/v1.0/drives/\(Self.driveID)/items/\(id)" }
        func nameStep(_ name: String, _ row: String? = nil) -> Script.Step {
            .init(Self.graphRoot + ":/" + name, row ?? "", status: row == nil ? 404 : 200)
        }
        func editedRow(id: String, name: String, tag: String) -> String {
            Self.renameRow(name: name, tag: tag)
                .replacingOccurrences(of: originalID, with: id)
                .replacingOccurrences(of: "\"size\":\(originalBytes.count)", with: "\"size\":\(editedBytes.count)")
                .replacingOccurrences(of: "content-one", with: tag + "-contents")
                .replacingOccurrences(of: "ZiX1M8koW8DWm5glGcET3FAGIsg=", with: editedHash)
        }
        func created(id: String, name: String) -> String {
            // Creation supplies identity. The independent reads supply the strong revision and content witness.
            #"{"id":"\#(id)","name":"\#(name)","size":\#(editedBytes.count),"file":{},"parentReference":{"id":"\#(Self.rootID)","driveId":"\#(Self.driveID)"}}"#
        }
        func ticket(named name: String, at address: String) -> Script.Step {
            .init(Self.uploadSessionRoute(name), Self.uploadTicket(address), uploadSessionFor: name, uploadLength: editedBytes.count)
        }
        func verifiedFile(_ name: String, id: String, row: String, bytes: Data) -> [Script.Step] {
            let named = nameStep(name, row)
            return [named] + Self.contentRead(media: itemRoute(id), entry: row, bytes: bytes) + [named, root]
        }
        func recycled(showing row: String? = nil, includesFacet: Bool = true) -> [Script.Step] {
            let parent = #""parentReference":{"id":"\#(Self.rootID)","driveId":"\#(Self.driveID)","driveType":"personal"}"#
            let deleted = includesFacet ? #", "deleted":{}"# : ""
            let tombstone = #"{"id":"\#(originalID)","name":"\#(originalName)",\#(parent)\#(deleted)}"#
            let lookup = Script.Step(originalRoute, tombstone, deletedItemLookup: true)
            return [root, .init(originalRoute, "", status: 404), nameStep(originalName, row), root, lookup]
                + (includesFacet ? [root] : [])
        }
        let prepared = editedRow(id: preparedID, name: preparedName, tag: "edited-copy")
        let final = editedRow(id: finalID, name: originalName, tag: "new-item")
        let originalChecks = [root, nameStep(originalName, original), root, Script.Step(originalRoute, original)]
        let originalReadback = verifiedFile(originalName, id: originalID, row: original, bytes: originalBytes)
        let checkedOut = String(original.dropLast()) + #", "publication":{"level":"checkout"}}"#
        let checkoutChecks = [root, nameStep(originalName, original), root, Script.Step(originalRoute, checkedOut)]
        let preparedReadback = verifiedFile(preparedName, id: preparedID, row: prepared, bytes: editedBytes)
        let finalReadback = verifiedFile(originalName, id: finalID, row: final, bytes: editedBytes)
        let preparedChecks = [root] + preparedReadback
        let preparedVacancy = Self.vacantFolder(preparedName), originalVacancy = Self.vacantFolder(originalName)
        let initialRows = mode == .unchanged ? [original, editedRow(id: preparedID, name: "budget edited copy.TXT", tag: "occupied")] : [original]
        var steps = Self.connection(allowingChanges: true) + [.init(Self.rootChildren, Self.list(initialRows)), root]
        let sendsFinalBytes = [.verified, .finalNameConflict, .reusedPreparedID, .lostFinalResponse].contains(mode)
        let stopsAfterTicket = [.preparedCopyLost, .copyChangedBeforeColdFinish, .lostColdFinalResponse, .replacedLocalReceipt].contains(mode)
        let stopsAfterClaim = [.visitChangedAfterFinalClaim, .stoppedAfterFinalClaim].contains(mode)
        let checksColdFinish = stopsAfterTicket || stopsAfterClaim || [.missingDeletedFacet, .stoppedAfterRecycleAcknowledgement].contains(mode)
        let editedCopyUnavailable = [.preparedCopyMissingBeforeRecycle, .preparedCopyChangedBeforeRecycle].contains(mode)
        if mode == .staleEditorRow {
            steps += [root, .init(Self.rootChildren, Self.list([Self.renameRow(tag: "external-edit")])), root]
        } else if mode == .checkedOutOriginal {
            steps += checkoutChecks
        } else if mode == .unchanged {
            steps += originalChecks + Self.contentRead(media: originalRoute, entry: original, bytes: originalBytes)
        } else {
            let prepare = Script.Step("/up/generated-file", created(id: preparedID, name: preparedName), status: 201, payload: editedBytes)
            steps += originalChecks + Self.contentRead(media: originalRoute, entry: original, bytes: originalBytes)
            steps += preparedVacancy + preparedVacancy + [ticket(named: preparedName, at: Self.uploadAddress)] + preparedVacancy
            steps += [prepare] + preparedReadback + originalChecks + preparedChecks
            steps += mode == .checkedOutAfterCopy ? checkoutChecks : originalChecks
            let recycleStatus = mode == .staleOriginalTag ? 412 : mode == .lostRecycleResponse ? 503 : 204
            if editedCopyUnavailable {
                let changed = mode == .preparedCopyChangedBeforeRecycle
                    ? editedRow(id: preparedID, name: preparedName, tag: "external-edit") : nil
                steps += [root, nameStep(preparedName, changed)]
            } else if mode != .checkedOutAfterCopy {
                steps += preparedChecks
                steps.append(.init(originalRoute, "", status: recycleStatus, trashTag: "\"item-one\""))
            }
            if recycleStatus == 204, !editedCopyUnavailable, mode != .checkedOutAfterCopy, mode != .stoppedAfterRecycleAcknowledgement {
                steps += recycled(includesFacet: mode != .missingDeletedFacet)
                if mode != .missingDeletedFacet {
                    steps += preparedChecks + originalVacancy + [ticket(named: originalName, at: finalUploadAddress)] + recycled()
                    if stopsAfterTicket { steps += [root, nameStep(preparedName)] }
                    else { steps += preparedChecks + originalVacancy }
                }
            }
            if sendsFinalBytes {
                let (status, response) = switch mode {
                case .finalNameConflict: (409, #"{"error":{"code":"nameAlreadyExists"}}"#)
                case .lostFinalResponse: (503, "")
                case .reusedPreparedID: (201, created(id: preparedID, name: originalName))
                default: (201, created(id: finalID, name: originalName))
                }
                steps.append(.init("/up/generated-file", response, exactURL: finalUploadAddress, status: status, payload: editedBytes))
                if mode == .verified { steps += finalReadback + recycled(showing: final) + preparedChecks + [root] + finalReadback }
            }
        }

        let (acknowledgedTrash, announceTrash) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (deliverReply, releaseReply) = AsyncStream<Void>.makeStream()
        defer { releaseReply.finish() }
        let wire = Script(steps)
        let session: OneDriveSession
        if mode == .stoppedAfterRecycleAcknowledgement {
            session = Self.session(wire, afterAcknowledgedTrash: {
                announceTrash.yield()
                var release = deliverReply.makeAsyncIterator()
                _ = await release.next()
                #expect(Task.isCancelled)
            })
        } else { session = Self.session(wire) }
        let grant = try OneDriveConsent.generated(allowingChanges: true)
        let opened = try await session.connect(grant.consent, callback: grant.callback)
        let selected = try #require(opened.items.first { $0.name == originalName })
        #expect(opened.canReplaceTextDraft(selected))
        let chosenName = try #require(opened.draftReplacementCopyName(for: selected))
        #expect(chosenName == (mode == .unchanged ? "Budget Edited Copy (2).txt" : preparedName))
        let page = mode == .staleEditorRow ? try await session.list(opened.folder) : opened
        let submissionDirectory = directory.appendingPathComponent("draft-replacement-submissions")
        func publish() async throws -> OneDriveDraftReplacementOutcome {
            try await session.replaceTextWithDraft(edited, original: selected, temporaryName: chosenName, in: page, history: history) {
                guard stopsAfterClaim,
                      let entries = try? FileManager.default.contentsOfDirectory(atPath: submissionDirectory.path),
                      entries.contains(where: { $0.hasPrefix("submitted-") }) else { return true }
                if mode == .stoppedAfterFinalClaim {
                    withUnsafeCurrentTask { $0?.cancel() }
                    return true
                }
                return false
            }
        }
        switch mode {
        case .staleEditorRow:
            #expect(!page.canReplaceTextDraft(selected))
            await #expect(throws: OneDriveFailure.changed) { try await publish() }
        case .unchanged: #expect(try await publish() == .unchanged)
        case .verified: #expect(try await publish() == .published)
        case .checkedOutOriginal:
            await #expect(throws: OneDriveFailure.checkedOut) { try await publish() }
        case .staleOriginalTag, .checkedOutAfterCopy: #expect(try await publish() == .verifiedDraftLeft)
        case .preparedCopyMissingBeforeRecycle, .preparedCopyChangedBeforeRecycle:
            #expect(try await publish() == .editedCopyUnavailable)
        case .stoppedAfterRecycleAcknowledgement:
            let worker = Task {
                defer { announceTrash.finish() }
                return try await publish()
            }
            var events = acknowledgedTrash.makeAsyncIterator()
            guard await events.next() != nil else {
                _ = try await worker.value
                Issue.record("The generated replacement did not reach the acknowledged Recycle Bin request")
                return
            }
            worker.cancel()
            releaseReply.finish()
            #expect(try await worker.value == .needsReview)
        default: #expect(try await publish() == .needsReview)
        }
        #expect(await wire.remaining == 0)
        let madeCopy = ![.unchanged, .staleEditorRow, .checkedOutOriginal].contains(mode)
        #expect(await wire.uploadedBodies == (sendsFinalBytes ? 2 : (madeCopy ? 1 : 0)))
        #expect(await wire.trashWrites == (madeCopy && mode != .checkedOutAfterCopy && !editedCopyUnavailable ? 1 : 0))
        #expect(await wire.renameWrites == 0)
        #expect(await wire.versionRestores == 0)
        let records = try await session.pendingPublications(in: page, history: history)
        if editedCopyUnavailable || [.unchanged, .verified, .staleEditorRow, .staleOriginalTag,
            .checkedOutOriginal, .checkedOutAfterCopy].contains(mode) {
            #expect(records.isEmpty)
            return
        }
        let record = try #require(records.first)
        let replacement = try #require(record.intent.draftReplacement)
        #expect(records.count == 1 && record.intent.version == 18)
        #expect(record.title == "Publish Replacement · \(originalName)")
        #expect(replacement.original.itemID == originalID && replacement.prepared.itemID == preparedID)
        #expect(replacement.originalContents == (try OneDriveUploadFingerprint(originalBytes)))
        #expect(replacement.editedContents == (try OneDriveUploadFingerprint(editedBytes)))
        if checksColdFinish {
            await session.disconnect()
            // A new owner reopens the same private history. The earlier upload
            // session never received content.
            let coldStart = Self.connection(allowingChanges: true) + [.init(Self.rootChildren, Self.list([prepared])), root]
            var finishSteps = mode == .replacedLocalReceipt ? [] : recycled()
            if mode == .missingDeletedFacet { finishSteps = recycled(includesFacet: false) + finishSteps }
            if mode == .copyChangedBeforeColdFinish {
                let changed = editedRow(id: preparedID, name: preparedName, tag: "external-edit")
                finishSteps += [root, nameStep(preparedName, changed)]
            } else if mode != .replacedLocalReceipt {
                finishSteps += preparedChecks
                finishSteps += originalVacancy
                finishSteps.append(ticket(named: originalName, at: finalUploadAddress))
                finishSteps += recycled()
                finishSteps += preparedChecks
                finishSteps += originalVacancy
                if mode == .lostColdFinalResponse {
                    finishSteps += [.init("/up/generated-file", "", exactURL: finalUploadAddress, status: 503, payload: editedBytes)]
                } else {
                    finishSteps += [.init("/up/generated-file", created(id: finalID, name: originalName),
                        exactURL: finalUploadAddress, status: 201, payload: editedBytes)]
                    finishSteps += finalReadback + recycled(showing: final) + preparedChecks + [root] + finalReadback
                }
            }
            let writableWire = Script(coldStart + finishSteps), writable = Self.session(writableWire)
            let writableGrant = try OneDriveConsent.generated(allowingChanges: true)
            let coldPage = try await writable.connect(writableGrant.consent, callback: writableGrant.callback)
            let reopenedHistory = OneDrivePublicationHistory(stateDirectory: directory)
            let coldRecord = try #require(try await writable.pendingPublications(in: coldPage, history: reopenedHistory).first)
            #expect(coldRecord.id == record.id)
            if mode == .replacedLocalReceipt {
                let stored = directory.appendingPathComponent("onedrive-folder-activity").appendingPathComponent(record.intent.recordName)
                let held = directory.appendingPathComponent("held generated receipt")
                let fileManager = FileManager.default
                try fileManager.moveItem(at: stored, to: held)
                try fileManager.copyItem(at: held, to: stored)
                await #expect(throws: OneDriveFailure.activityUnavailable) {
                    try await writable.canFinishDraftReplacement(coldRecord, in: coldPage, history: reopenedHistory)
                }
                #expect(try await writable.finishDraftReplacement(coldRecord, in: coldPage, history: reopenedHistory) { true } == .needsReview)
                let counts = await (writableWire.remaining, writableWire.trashWrites, writableWire.uploadedBodies)
                #expect(counts == (0, 0, 0))
                return
            }
            #expect(try await writable.canFinishDraftReplacement(coldRecord, in: coldPage, history: reopenedHistory))
            #expect(try await writable.finishDraftReplacement(coldRecord, in: coldPage, history: reopenedHistory) { false } == .needsReview)
            #expect(try await writable.canFinishDraftReplacement(coldRecord, in: coldPage, history: reopenedHistory))
            if mode == .missingDeletedFacet {
                #expect(try await writable.finishDraftReplacement(coldRecord, in: coldPage, history: reopenedHistory) { true } == .needsReview)
                #expect(try await writable.canFinishDraftReplacement(coldRecord, in: coldPage, history: reopenedHistory))
                #expect(await writableWire.uploadedBodies == 0)
            }
            let result = try await writable.finishDraftReplacement(coldRecord, in: coldPage, history: reopenedHistory) { true }
            switch mode {
            case .preparedCopyLost, .missingDeletedFacet, .stoppedAfterRecycleAcknowledgement,
                 .visitChangedAfterFinalClaim, .stoppedAfterFinalClaim:
                #expect(result == .published)
                #expect(try await writable.pendingPublications(in: coldPage, history: reopenedHistory).isEmpty)
                let successor = OneDrivePublicationIntent(account: record.intent.account, replacing: replacement, in: coldPage.folder)
                let reservation = try await reopenedHistory.add(successor)
                try await reopenedHistory.reserveDraftSubmission(reservation)
                let names = try FileManager.default.contentsOfDirectory(atPath: submissionDirectory.path)
                #expect(Set(names) == [".traverse-onedrive-draft-submissions", "reserved-" + successor.id.uuidString])
            case .lostColdFinalResponse:
                #expect(result == .needsReview)
                #expect(try await !writable.canFinishDraftReplacement(coldRecord, in: coldPage, history: reopenedHistory))
                #expect(try await writable.finishDraftReplacement(coldRecord, in: coldPage, history: reopenedHistory) { true } == .needsReview)
                #expect(try await writable.pendingPublications(in: coldPage, history: reopenedHistory).map(\.id) == [record.id])
            default:
                #expect(result == .needsReview)
                #expect(try await writable.canFinishDraftReplacement(coldRecord, in: coldPage, history: reopenedHistory))
                #expect(try await writable.pendingPublications(in: coldPage, history: reopenedHistory).map(\.id) == [record.id])
            }
            let counts = await (writableWire.remaining, writableWire.trashWrites, writableWire.renameWrites, writableWire.uploadedBodies)
            #expect(counts == (0, 0, 0, mode == .copyChangedBeforeColdFinish ? 0 : 1))
            return
        }
        let answer: OneDrivePublicationState
        let visible: String
        let reviewSteps: [Script.Step]
        switch mode {
        case .lostRecycleResponse:
            visible = original
            reviewSteps = [root] + preparedChecks + [nameStep(originalName, original), root] + originalReadback
            answer = .originalAndDraftVisible
        case .lostFinalResponse:
            visible = final
            reviewSteps = [root] + preparedChecks + [nameStep(originalName, final), root] + finalReadback
            answer = .replacementContentsVisible
        default: return
        }
        await session.disconnect()
        let openCold = Self.connection + [.init(Self.rootChildren, Self.list([visible, prepared])), root]
        let recoverySteps = if mode == .lostRecycleResponse {
            preparedChecks + [root, nameStep(preparedName, editedRow(id: preparedID, name: preparedName, tag: "changed-draft"))]
        } else { [Script.Step]() }
        let coldWire = Script(openCold + reviewSteps + recoverySteps), cold = Self.session(coldWire)
        let readOnly = try OneDriveConsent.generated()
        let reopened = try await cold.connect(readOnly.consent, callback: readOnly.callback)
        #expect(!reopened.canCreateFolder)
        let coldRecord = try #require(try await cold.pendingPublications(in: reopened, history: history).first)
        #expect(coldRecord.id == record.id)
        #expect(try await cold.checkPublication(coldRecord, in: reopened, history: history) == answer)
        #expect(try await cold.pendingPublications(in: reopened, history: history).map(\.id) == [record.id])
        let localState = directory.appendingPathComponent("received-history", isDirectory: true)
        let local = RecoverableFileOperations(journalDirectory: localState, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let recovered = directory.appendingPathComponent("Recovered Edited Copy.txt")
        if mode == .lostRecycleResponse {
            let occupied = directory.appendingPathComponent("Occupied.txt")
            let untouched = Data("Existing local bytes".utf8)
            try untouched.write(to: occupied, options: .withoutOverwriting)
            let remaining = await coldWire.remaining
            await #expect(throws: FileOperationFailure.conflict) {
                try await cold.prepareRecordedDraftDownload(coldRecord, in: reopened, history: history, to: occupied,
                    using: local, chosenCloudRoots: [], retaining: true)
            }
            #expect(await coldWire.remaining == remaining)
            let plan = try await cold.prepareRecordedDraftDownload(coldRecord, in: reopened, history: history, to: recovered,
                using: local, chosenCloudRoots: [], retaining: true)
            let saved = await local.performReceivedFile(plan)
            #expect(saved.result.disposition == .succeeded)
            #expect(try Data(contentsOf: recovered) == editedBytes)
            #expect(try recovered.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
            let reopenedLocal = RecoverableFileOperations(journalDirectory: localState, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
            let undo = await reopenedLocal.undo(recordID: try #require(saved.recordID))
            #expect(undo.result.disposition == .succeeded)
            #expect(!FileManager.default.fileExists(atPath: recovered.path))
            #expect(try Data(contentsOf: occupied) == untouched)
            await #expect(throws: OneDriveFailure.changed) {
                try await cold.prepareRecordedDraftDownload(coldRecord, in: reopened, history: history, to: recovered,
                    using: local, chosenCloudRoots: [], retaining: true)
            }
            #expect(!FileManager.default.fileExists(atPath: recovered.path))
            #expect(try await cold.pendingPublications(in: reopened, history: history).map(\.id) == [record.id])
        }
        #expect(await coldWire.remaining == 0)
        #expect(await coldWire.uploadedBodies == 0)
        #expect(await coldWire.trashWrites == 0)
        let otherDrive = "B2200FF6690"
        let otherSteps = openCold.map { step in
            Script.Step(step.path.replacingOccurrences(of: Self.driveID, with: otherDrive),
                step.json.replacingOccurrences(of: Self.driveID, with: otherDrive), consentScope: step.consentScope)
        }
        let otherWire = Script(otherSteps), other = Self.session(otherWire)
        let otherPage = try await other.connect(readOnly.consent, callback: readOnly.callback)
        #expect(try await other.pendingPublications(in: otherPage, history: history).isEmpty)
        await #expect(throws: OneDriveFailure.changed) {
            try await other.checkPublication(record, in: otherPage, history: history)
        }
        await #expect(throws: OneDriveFailure.changed) {
            try await other.prepareRecordedDraftDownload(record, in: otherPage, history: history, to: recovered,
                using: local, chosenCloudRoots: [], retaining: true)
        }
        #expect(await otherWire.remaining == 0)
        if mode == .lostFinalResponse || mode == .lostRecycleResponse {
            let writableWire = Script(Self.connection(allowingChanges: true)
                + [.init(Self.rootChildren, Self.list([visible, prepared])), root])
            let writable = Self.session(writableWire)
            let writableGrant = try OneDriveConsent.generated(allowingChanges: true)
            let coldPage = try await writable.connect(writableGrant.consent, callback: writableGrant.callback)
            #expect(try await !writable.canFinishDraftReplacement(record, in: coldPage, history: history))
            #expect(try await writable.finishDraftReplacement(record, in: coldPage, history: history) { true } == .needsReview)
            let legacyDirectory = try LocalStorageTestFixtures.directory()
            defer { try? FileManager.default.removeItem(at: legacyDirectory) }
            let legacy = OneDrivePublicationHistory(stateDirectory: legacyDirectory)
            _ = try await legacy.add(record.intent)
            #expect(try await !writable.canFinishDraftReplacement(record, in: coldPage, history: legacy))
            #expect(try await writable.finishDraftReplacement(record, in: coldPage, history: legacy) { true } == .needsReview)
            let counts = await (writableWire.remaining, writableWire.trashWrites, writableWire.uploadedBodies)
            #expect(counts == (0, 0, 0))
        }
    }

    @Test func downloadChecksTheLocalDestinationBeforeGraphContentAndSupportsColdUndo() async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let state = fixture.appendingPathComponent("history")
        let engine = RecoverableFileOperations(journalDirectory: state, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let row = Self.readableFile
        let path = "/v1.0/drives/\(Self.driveID)/items/A1100FF6690!102"
        let body = "Generated OneDrive note\n"
        let content = Self.consumerFixtureURL
        let script = Script(Self.connection + [
            .init(Self.rootChildren, Self.list([row])), .init(Self.graphRoot, Self.root),
            .init(Self.graphRoot, Self.root), .init(path, row),
            .init(path + "/content", "", status: 302, headers: ["Location": content]),
            .init("/generated-content", body, exactURL: content),
            .init(Self.graphRoot, Self.root), .init(path, row),
        ])
        let session = Self.session(script)
        let auth = try OneDriveConsent.generated()
        let page = try await session.connect(auth.consent, callback: auth.callback)
        let item = try #require(page.items.first)
        #expect(item.canDownload && item.canReadText)
        let occupied = fixture.appendingPathComponent("Occupied.txt")
        let previous = Data("Preserve occupied bytes.\n".utf8)
        try previous.write(to: occupied, options: .withoutOverwriting)
        let output = fixture.appendingPathComponent("Checked.txt")
        await #expect(throws: FileOperationFailure.conflict) {
            try await session.prepareDownload(item, in: page, to: occupied, using: engine, chosenCloudRoots: [], retaining: true)
        }
        await #expect(throws: FileOperationFailure.cloudTextDestinationUnsupported) {
            try await session.prepareDownload(item, in: page, to: output, using: engine, chosenCloudRoots: [fixture], retaining: true)
        }
        #expect(await script.remaining == 6)
        let plan = try await session.prepareDownload(item, in: page, to: output, using: engine, chosenCloudRoots: [], retaining: true)
        let saved = await engine.performReceivedFile(plan)
        #expect(saved.result.disposition == .succeeded)
        #expect(try Data(contentsOf: output) == Data(body.utf8))
        #expect(try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
        let cold = RecoverableFileOperations(journalDirectory: state, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let undo = await cold.undo(recordID: try #require(saved.recordID))
        #expect(undo.result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(try Data(contentsOf: occupied) == previous)
        #expect(await script.remaining == 0)
    }

    enum StagedDownloadCase: Sendable, CaseIterable { case checked, foreignRedirect, wrongChecksum, changedAfterRead }

    enum ThumbnailCase: Sendable, CaseIterable { case shown, missing, foreignRedirect, changedAfterRead }

    @Test(arguments: ThumbnailCase.allCases)
    func previewsOnlyTheSelectedLargeOneDriveThumbnail(_ mode: ThumbnailCase) async throws {
        let itemID = "A1100FF6690!102", path = "/v1.0/drives/\(Self.driveID)/items/\(itemID)"
        let image = #"{"id":"\#(itemID)","name":"Large.png","size":16777269,"eTag":"item","cTag":"content","parentReference":{"driveId":"\#(Self.driveID)","id":"\#(Self.rootID)"},"file":{"hashes":{"quickXorHash":"AAAAAAA1qEENalCDL9SgBzWoQQ0="}}}"#
        let address = "https://generated.files.1drv.com/thumbnail-content?proof=qa"
        let redirect = mode == .foreignRedirect ? "https://untrusted.example/thumbnail-content" : address
        let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAQAAAADCAIAAAA7ljmRAAAAD0lEQVR4nGNgcGhAIJwcAKmnCQGuf4SDAAAAAElFTkSuQmCC"))
        var steps = Self.connection + [
            Script.Step(Self.rootChildren, Self.list([image])), .init(Self.graphRoot, Self.root),
            .init(Self.graphRoot, Self.root), .init(path, image),
            .init(path + "/thumbnails/0/large/content", "", status: mode == .missing ? 404 : 302,
                headers: mode == .missing ? [:] : ["Location": redirect]),
        ]
        if mode == .shown || mode == .changedAfterRead {
            let current = mode == .shown ? image : image.replacingOccurrences(of: #""content""#, with: #""later""#)
            steps += [.init("/thumbnail-content", "", exactURL: address, responseBody: png),
                .init(Self.graphRoot, Self.root), .init(path, current)]
        }
        let script = Script(steps), session = Self.session(script)
        let auth = try OneDriveConsent.generated()
        let page = try await session.connect(auth.consent, callback: auth.callback)
        let item = try #require(page.items.first)
        #expect(item.canPreviewImage && item.previewsProviderThumbnail && !item.canDownload && !item.canReadText)
        switch mode {
        case .shown:
            let result = try await session.readImage(item, in: page)
            #expect(result.raster.width == 4 && result.raster.height == 3 && result.pdf == nil)
        case .missing:
            await #expect(throws: ArchiveImagePreviewFailure.invalidImage) { try await session.readImage(item, in: page) }
        case .foreignRedirect, .changedAfterRead:
            let failure: OneDriveFailure = mode == .foreignRedirect ? .unverifiedDownloadAddress : .changed
            await #expect(throws: failure) { try await session.readImage(item, in: page) }
        }
        #expect(await script.remaining == 0)
    }

    @Test(arguments: StagedDownloadCase.allCases)
    func streamsOneDriveWithBothProviderChecksumsAndCheckedTags(_ mode: StagedDownloadCase) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let state = fixture.appendingPathComponent("State", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history = fixture.appendingPathComponent("History")
        let engine = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let length = (mode == .checked ? 64 : 16) * (1 << 20) + 53
        let quickXor = mode == .checked ? "V4961KMe9ahHPepRunrUpx71qEc=" : "AAAAAAA1qEENalCDL9SgBzWoQQ0="
        let sha1 = mode == .checked ? "3bcee782f742d8e6d9aa8f5ad4a8f00f7824862e" : "e8cc4f2ba5910cadd768e348bace8458d549dc8c"
        let itemID = "A1100FF6690!102", path = "/v1.0/drives/\(Self.driveID)/items/\(itemID)"
        let row = #"{"id":"\#(itemID)","name":"Large.txt","size":\#(length),"eTag":"etag","cTag":"content","parentReference":{"driveId":"\#(Self.driveID)","id":"\#(Self.rootID)"},"file":{"hashes":{"quickXorHash":"\#(quickXor)","sha1Hash":"\#(sha1)"}}}"#
        let redirect = mode == .foreignRedirect ? "https://untrusted.example/generated-content" : Self.consumerFixtureURL
        var steps: [Script.Step] = Self.connection + [
            .init(Self.rootChildren, Self.list([row])), .init(Self.graphRoot, Self.root),
            .init(Self.graphRoot, Self.root), .init(path, row),
            .init(path + "/content", "", status: 302, headers: ["Location": redirect]),
        ]
        if mode != .foreignRedirect {
            steps.append(.init("/generated-content", String(repeating: mode == .wrongChecksum ? "k" : "j", count: length),
                exactURL: Self.consumerFixtureURL, headers: ["Content-Length": String(length)]))
        }
        if mode == .checked || mode == .changedAfterRead {
            let checkedRow = mode == .changedAfterRead ? row.replacingOccurrences(of: #""content""#, with: #""later""#) : row
            steps += [.init(Self.graphRoot, Self.root), .init(path, checkedRow)]
        }
        let script = Script(steps), session = Self.session(script)
        let auth = try OneDriveConsent.generated()
        let page = try await session.connect(auth.consent, callback: auth.callback)
        let item = try #require(page.items.first)
        #expect(!item.canDownload && item.requiresDownloadStaging && !item.canReadText && !item.canRename)
        let output = fixture.appendingPathComponent("Received.txt")
        await #expect(throws: OneDriveFailure.downloadStagingUnavailable) {
            try await session.prepareDownload(item, in: page, to: output, using: engine, chosenCloudRoots: [], retaining: true)
        }
        let prepare = {
            try await session.prepareDownload(item, in: page, to: output, using: engine, chosenCloudRoots: [], retaining: true,
                stagingIn: state, receivedBytes: { received, total in #expect((1...length).contains(received) && total == length) })
        }
        if mode == .checked {
            let plan = try await prepare()
            #expect(!FileManager.default.fileExists(atPath: output.path))
            let result = await engine.performReceivedFile(plan)
            let bytes = try Data(contentsOf: output)
            #expect(result.result.disposition == .succeeded && bytes == Data(repeating: 106, count: length))
            #expect(try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
            let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
            #expect(await cold.undo(recordID: try #require(result.recordID)).result.disposition == .succeeded)
        } else {
            let failure: OneDriveFailure = mode == .foreignRedirect ? .unverifiedDownloadAddress : .changed
            await #expect(throws: failure) { try await prepare() }
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(!FileManager.default.fileExists(atPath: state.appendingPathComponent("onedrive-download-staging/.receiving").path))
        #expect(await script.remaining == 0)
    }

    enum EarlierDownloadCase: Sendable, CaseIterable { case staged, bufferedWithLargeCurrent, changedAfterRead, foreignRedirect }

    @Test(arguments: EarlierDownloadCase.allCases)
    func downloadsOnlyTheCheckedEarlierOneDriveVersion(_ mode: EarlierDownloadCase) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("State", isDirectory: true)
        try await PrivateStateDirectory(directory: state).prepare()
        let history = root.appendingPathComponent("History")
        let engine = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let staged = mode != .bufferedWithLargeCurrent
        let length = staged ? (16 << 20) + 53 : 29
        let currentLength = staged ? 24 : (16 << 20) + 53
        let row = Self.readableFile.replacingOccurrences(of: #""size":24"#, with: #""size":\#(currentLength)"#)
        let earlier = #"{"id":"3.0","size":\#(length),"lastModifiedDateTime":"2026-11-24T10:00:00Z"}"#
        let current = #"{"id":"4.0","size":\#(currentLength),"lastModifiedDateTime":"2026-11-24T11:00:00Z"}"#
        let path = Self.renamePath, versions = path + "/versions", earlierPath = versions + "/3.0"
        let content = "https://generated.files.1drv.com/earlier-content?proof=generated"
        let redirect = mode == .foreignRedirect ? "https://generated.files.1drv.com.example.test/earlier-content" : content
        let selected: [Script.Step] = [.init(Self.graphRoot, Self.root), .init(path, row)]
        let currentVersion = Script.Step(versions + "/current", current)
        let catalog: [Script.Step] = selected + [currentVersion, .init(versions, Self.list([current, earlier])), currentVersion] + selected
        let checks = [currentVersion, Script.Step(earlierPath, earlier)] + selected
        var steps = Self.connection + [.init(Self.rootChildren, Self.list([row])), .init(Self.graphRoot, Self.root)] + catalog + checks
        steps.append(.init(earlierPath + "/content", "", status: 302, headers: ["Location": redirect]))
        if mode != .foreignRedirect {
            steps.append(.init("/earlier-content", String(repeating: "e", count: length), exactURL: content,
                headers: ["Content-Length": String(length)]))
            steps += mode == .changedAfterRead
                ? [currentVersion, .init(earlierPath, earlier.replacingOccurrences(of: "10:00:00", with: "09:00:00"))] : checks
        }
        let script = Script(steps), session = Self.session(script)
        let auth = try OneDriveConsent.generated()
        let page = try await session.connect(auth.consent, callback: auth.callback)
        let selectedFile = try #require(page.items.first)
        let report = try await session.versionHistory(for: selectedFile, in: page)
        let version = try #require(report.versions.first)
        #expect(version.canDownload && version.requiresDownloadStaging == staged && report.canCompare == staged)
        let output = root.appendingPathComponent("Earlier.txt")
        if staged {
            await #expect(throws: OneDriveFailure.downloadStagingUnavailable) {
                try await session.prepareVersionDownload(version.id, from: report, in: page, to: output,
                    using: engine, chosenCloudRoots: [], retaining: true)
            }
        }
        func prepare() async throws -> ReceivedFilePlan {
            try await session.prepareVersionDownload(version.id, from: report, in: page, to: output,
                using: engine, chosenCloudRoots: [], retaining: true, stagingIn: staged ? state : nil,
                receivedBytes: { received, total in #expect(staged && (1...length).contains(received) && total == length) })
        }
        switch mode {
        case .staged, .bufferedWithLargeCurrent:
            let plan = try await prepare()
            #expect(!FileManager.default.fileExists(atPath: output.path))
            let result = await engine.performReceivedFile(plan)
            try #require(result.result.disposition == .succeeded)
            #expect(try Data(contentsOf: output) == Data(repeating: 101, count: length))
            #expect(try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
            let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
            #expect(await cold.undo(recordID: try #require(result.recordID)).result.disposition == .succeeded)
        case .changedAfterRead:
            await #expect(throws: OneDriveFailure.changed) { try await prepare() }
        case .foreignRedirect:
            await #expect(throws: OneDriveFailure.unverifiedDownloadAddress) { try await prepare() }
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(await script.remaining == 0)
        if staged {
            let spool = state.appendingPathComponent("onedrive-download-staging", isDirectory: true)
            #expect(try FileManager.default.contentsOfDirectory(atPath: spool.path).sorted()
                == [".record-lock", ".traverse-onedrive-download-v1"])
        }
    }

    enum FolderDownloadCase: Sendable, CaseIterable { case verified, missingTag, sharedChild, changedBeforeBody, changedAfterBody }

    @Test(arguments: FolderDownloadCase.allCases)
    func downloadsOnlyTheCheckedOneDriveFolderRevision(_ mode: FolderDownloadCase) async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let state = fixture.appendingPathComponent("History")
        let engine = RecoverableFileOperations(journalDirectory: state, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let folder = String(Self.folder.dropLast()) + #","eTag":"folder-meta","cTag":"tree-one"}"#
        let changed = folder.replacingOccurrences(of: "tree-one", with: "tree-two")
        let fileID = "A1100FF6690!102"
        let fileURL = "/v1.0/drives/\(Self.driveID)/items/\(fileID)"
        let bytes = Data("An accepted OneDrive folder member.\n".utf8)
        let quickXor = try OneDriveQuickXor.compute(bytes).base64EncodedString()
        let file = """
            {"id":"\(fileID)","name":"Budget.txt","size":\(bytes.count),"eTag":"item","cTag":"content",
             "file":{"hashes":{"quickXorHash":"\(quickXor)"}},"parentReference":{"id":"\(Self.folderID)","driveId":"\(Self.driveID)"}}
            """
        let shared = String(file.dropLast()) + #","shared":{}}"#
        let root: Script.Step = .init(Self.graphRoot, Self.root)
        let exact: Script.Step = .init(Self.child, folder)
        let newer: Script.Step = .init(Self.child, changed)
        let observedFile: Script.Step = .init(fileURL, file)
        let body: [Script.Step] = [root, exact, observedFile,
            .init(fileURL + "/content", "", status: 302, headers: ["Location": Self.consumerFixtureURL]),
            .init("/generated-content", String(decoding: bytes, as: UTF8.self), exactURL: Self.consumerFixtureURL)]
        func inventory(_ row: String, complete: Bool = true) -> [Script.Step] {
            let checks = [root, exact, .init(Self.child + "/children", Self.list([row])), root, exact]
            return complete ? checks + [root, exact] : checks
        }
        var steps = Self.connection + [.init(Self.rootChildren, Self.list([mode == .missingTag ? Self.folder : folder])), root]
        switch mode {
        case .missingTag: break
        case .sharedChild: steps += inventory(shared, complete: false)
        case .changedBeforeBody: steps += inventory(file) + [root, newer]
        case .changedAfterBody: steps += inventory(file) + inventory(file) + body + [root, newer]
        case .verified: steps += inventory(file) + inventory(file) + body + [root, exact, observedFile] + inventory(file)
        }
        let script = Script(steps), session = Self.session(script), auth = try OneDriveConsent.generated()
        let page = try await session.connect(auth.consent, callback: auth.callback), row = try #require(page.items.first)
        #expect(page.canDownloadFolder(row) == (mode != .missingTag) && !page.canCreateFolder)
        if mode == .missingTag || mode == .sharedChild {
            await #expect(throws: OneDriveFailure.folderDownloadUnavailable) {
                try await session.inspectFolderDownload(row, in: page)
            }
        } else {
            let offer = try await session.inspectFolderDownload(row, in: page)
            #expect(offer.name == "Reports" && offer.fileCount == 1 && offer.folderCount == 0 && offer.logicalBytes == bytes.count)
            let output = fixture.appendingPathComponent("Received", isDirectory: true)
            let occupied = fixture.appendingPathComponent("Occupied", isDirectory: true)
            try FileManager.default.createDirectory(at: occupied, withIntermediateDirectories: false)
            await #expect(throws: FileOperationFailure.conflict) {
                try await session.prepareFolderDownload(offer, in: page, to: occupied, using: engine, chosenCloudRoots: [], retaining: true)
            }
            if mode == .verified {
                let plan = try await session.prepareFolderDownload(offer, in: page, to: output, using: engine, chosenCloudRoots: [], retaining: true)
                let result = await engine.performReceivedDirectory(plan)
                #expect(result.result.disposition == .succeeded)
                let file = output.appendingPathComponent("Budget.txt")
                #expect(try Data(contentsOf: file) == bytes)
                for url in [output, file] {
                    #expect(try url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false)
                }
                let cold = RecoverableFileOperations(journalDirectory: state, receivedFolderPublicQuarantinePolicy: .sourceQualification)
                let undone = await cold.undo(recordID: try #require(result.recordID))
                #expect(undone.result.disposition == .succeeded)
            } else {
                await #expect(throws: OneDriveFailure.changed) {
                    try await session.prepareFolderDownload(offer, in: page, to: output, using: engine, chosenCloudRoots: [], retaining: true)
                }
            }
            #expect(!FileManager.default.fileExists(atPath: output.path))
            #expect(FileManager.default.fileExists(atPath: occupied.path))
        }
        #expect(await script.remaining == 0)
    }

    private static let consumerFixtureURL = "https://generated.files.1drv.com/generated-content?ticket=generated"
    private static let uploadAddress = "https://generated.up.1drv.com/up/generated-file?ticket=generated"

    private static func uploadSessionRoute(_ name: String) -> String {
        "/v1.0/drives/\(driveID)/items/\(rootID):/\(name):/createUploadSession"
    }

    private static func uploadTicket(_ address: String) -> String {
        let expiration = Date().addingTimeInterval(600).formatted(.iso8601)
        return #"{"uploadUrl":"\#(address)","expirationDateTime":"\#(expiration)","nextExpectedRanges":["0-"]}"#
    }

    private static func contentRead(media: String, entry: String, bytes: Data) -> [Script.Step] {
        [.init(graphRoot, root), .init(media, entry), .init(media + "/content", "", status: 302, headers: ["Location": consumerFixtureURL]),
         .init("/generated-content", "", exactURL: consumerFixtureURL, responseBody: bytes),
         .init(graphRoot, root), .init(media, entry)]
    }

    private static func vacantFolder(_ name: String) -> [Script.Step] {
        [.init(graphRoot, root), .init(graphRoot + ":/" + name, "", status: 404), .init(graphRoot, root)]
    }

    private static var listingWithChild: [Script.Step] { [.init(rootChildren, list([folder])), .init(graphRoot, root)] }

    private static func checkedChild(_ item: String = folder) -> [Script.Step] {
        [.init(graphRoot, root), .init(child, item)]
    }
    private static var readableFile: String {
        """
        {"id":"A1100FF6690!102","name":"Budget.txt","file":{"hashes":{"quickXorHash":"ZiX1M8koW8DWm5glGcET3FAGIsg="}},
         "size":24,"eTag":"item-one","cTag":"content-one","parentReference":{"id":"\(rootID)","driveId":"\(driveID)"}}
        """
    }

    private static var renamePath: String { "/v1.0/drives/\(driveID)/items/A1100FF6690!102" }
    private static func renameRow(name: String = "Budget.txt", tag: String = "item-one") -> String {
        readableFile.replacingOccurrences(of: "Budget.txt", with: name)
            .replacingOccurrences(of: "item-one", with: #"\"\#(tag)\""#)
    }
    private static func renameChecks(target: String, current: String) -> [Script.Step] {
        [.init(graphRoot, root), .init(graphRoot + ":/Budget.txt", current), .init(graphRoot + ":/" + target, "", status: 404),
         .init(graphRoot, root), .init(renamePath, current)]
    }
    private static func renameReadback(new: String, found: String) -> [Script.Step] {
        [.init(graphRoot, root), .init(graphRoot + ":/Budget.txt", "", status: 404), .init(graphRoot + ":/" + new, found),
         .init(renamePath, found), .init(graphRoot, root)]
    }

    private static func list(_ values: [String], next: String? = nil) -> String {
        "{\"value\":[\(values.joined(separator: ","))]\(next.map { ",\"@odata.nextLink\":\"\($0)\"" } ?? "")}"
    }

    private static func session(_ script: Script, afterAcknowledgedTrash: (@Sendable () async -> Void)? = nil) -> OneDriveSession {
        OneDriveSession(generatedRequest: { request, limit in
            let response = try await script.send(request, limit: limit)
            if request.httpMethod == "DELETE", response.0 == 204 { await afterAcknowledgedTrash?() }
            return response
        })
    }

    private static func replaceStoredPublication(in state: URL) throws {
        let directory = state.appendingPathComponent("onedrive-folder-activity", isDirectory: true)
        let records = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        try #require(records.count == 1)
        let record = try #require(records.first)
        try Data(contentsOf: record).write(to: record, options: .atomic)
    }

    private static func remembered(refresh: String, prior: String?) -> [Script.Step] {
        let reply = """
            {"token_type":"Bearer","scope":"Files.ReadWrite offline_access","expires_in":900,
            "access_token":"generated-token","refresh_token":"\(refresh)"}
            """
        let authorize = Script.Step(OneDriveConsent.tokenEndpoint.path, reply,
            consentScope: OneDriveConsent.changesScope + " offline_access", refreshToken: prior)
        return [authorize, .init("/v1.0/me/drives", #"{"value":[{"id":"\#(driveID)","driveType":"personal","quota":{"used":1000,"total":4000,"remaining":3000}}]}"#),
                .init(graphRoot, root), .init(graphRoot, root)]
    }

    actor DropboxTargetFixture {
        enum Reply: Sendable, CaseIterable { case confirmed, occupied, lateOccupied, changedSource, lostResponse }
        private let reply: Reply
        private let name: String
        private let bytes: Data
        private let hash: String
        private let asset: String
        private let checksPublishedName: Bool
        private let personalFolder: Bool
        private var nameChecks = 0
        private(set) var writes = 0

        init(_ reply: Reply, name: String, bytes: Data, checksPublishedName: Bool = false, personalFolder: Bool = false) throws {
            self.reply = reply
            self.name = name
            self.bytes = bytes
            self.checksPublishedName = checksPublishedName
            self.personalFolder = personalFolder
            hash = try DropboxContentHash.compute(bytes)
            let pathLower = personalFolder ? "/reports/\(name.lowercased())" : "/\(name.lowercased())"
            let sharing = personalFolder ? #","has_explicit_shared_members":false"# : ""
            asset = """
                {"name":"\(name)","id":"id:one-drive-copy","path_lower":"\(pathLower)","size":\(bytes.count),
                 "rev":"0123456789abcdef","content_hash":"\(hash)"\(sharing)}
                """
        }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, String?) {
            let result: (Int, String)
            let row = "{\".tag\":\"file\"," + asset.dropFirst()
            let folderRow = #"{".tag":"folder","id":"id:reports","name":"Reports","path_lower":"/reports"}"#
            let targetPath = personalFolder ? "id:reports/" + name : "/" + name
            switch request.url {
            case DropboxEndpoint.token.url:
                let refresh = personalFolder ? #","refresh_token":"generated-file-grant""# : ""
                result = (200, #"{"access_token":"generated-bearer","token_type":"bearer","expires_in":600,"scope":"account_info.read files.metadata.read files.content.read files.content.write"\#(refresh),"account_id":"dbid:target"}"#)
            case DropboxEndpoint.account.url:
                if personalFolder {
                    result = (200, #"{"account_id":"dbid:target","disabled":false,"team":null,"is_paired":true,"account_type":{".tag":"pro"},"root_info":{".tag":"user","root_namespace_id":"1842","home_namespace_id":"1842"}}"#)
                } else {
                    result = (200, #"{"account_id":"dbid:target","disabled":false}"#)
                }
            case DropboxEndpoint.list.url:
                if personalFolder, let body = request.httpBody,
                   let fields = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                   fields["path"] as? String == "" {
                    result = (200, #"{"entries":[\#(folderRow)],"cursor":"end","has_more":false}"#)
                } else {
                    result = (200, #"{"entries":[],"cursor":"end","has_more":false}"#)
                }
            case DropboxEndpoint.metadata.url:
                let body = try #require(request.httpBody)
                let fields = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
                let path = fields["path"] as? String
                if personalFolder, path == "id:reports" {
                    result = (200, folderRow)
                } else if path == targetPath {
                    nameChecks += 1
                    result = reply == .occupied || reply == .lateOccupied && nameChecks == 2
                        || (checksPublishedName || personalFolder) && reply == .confirmed && writes == 1
                        ? (200, row) : (409, #"{"error":{".tag":"path","path":{".tag":"not_found"}}}"#)
                } else {
                    #expect(path == "id:one-drive-copy" && writes == 1 && reply == .confirmed)
                    result = (200, row)
                }
            case DropboxEndpoint.download.url where personalFolder:
                return (200, bytes, asset)
            case DropboxEndpoint.upload.url:
                writes += 1
                let header = try #require(request.value(forHTTPHeaderField: "Dropbox-API-Arg"))
                let fields = try #require(try JSONSerialization.jsonObject(with: Data(header.utf8)) as? [String: Any])
                let mode = fields["mode"] as? [String: String]
                let path = fields["path"] as? String
                let strictConflict = fields["strict_conflict"] as? Bool
                let autorename = fields["autorename"] as? Bool
                let contentHash = fields["content_hash"] as? String
                #expect(mode == [".tag": "add"] && path == targetPath)
                #expect(strictConflict == true && autorename == false && contentHash == hash && request.httpBody == bytes)
                result = reply == .lostResponse ? (503, "") : (200, asset)
            default:
                Issue.record("An unexpected Dropbox request was made.")
                throw DropboxFailure.unexpectedReply
            }
            #expect(result.1.utf8.count <= limit)
            let reply = Data(result.1.utf8)
            return (result.0, reply, nil)
        }
    }

    actor WebDAVCopyFixture {
        enum Condition: CaseIterable, Sendable { case stable, occupied, shared, changedParent, changedVersion }

        let bytes: Data
        let condition: Condition
        private(set) var downloads = 0
        private var fileChecks = 0

        init(bytes: Data, condition: Condition) {
            self.bytes = bytes
            self.condition = condition
        }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, String?, String?) {
            let path = try #require(request.url?.path)
            let root = "/remote.php/dav/files/generated/", file = root + "Source.txt"
            #expect(request.url?.host == "dav.example.test")
            switch (request.httpMethod, path) {
            case ("GET", "/ocs/v1.php/cloud/user"):
                let reply = #"{"ocs":{"meta":{"status":"ok","statuscode":100},"data":{"id":"generated"}}}"#
                return (200, Data(reply.utf8), nil, nil)
            case ("GET", file):
                downloads += 1
                #expect(request.value(forHTTPHeaderField: "If-Match") == #""original""# && limit == bytes.count)
                return (200, bytes, #""original""#, nil)
            case ("PROPFIND", root), ("PROPFIND", String(root.dropLast())), ("PROPFIND", file):
                let depth = request.value(forHTTPHeaderField: "Depth")
                if path == file { fileChecks += 1 }
                let tag = condition == .changedVersion && fileChecks >= 3 ? #""later""# : #""original""#
                let parentID = condition == .changedParent && depth == "0" ? "9" : "1"
                let parent = "<d:resourcetype><d:collection/></d:resourcetype><o:fileid>\(parentID)</o:fileid><o:id>\(parentID)fixture</o:id><o:permissions>RCK</o:permissions>"
                let permissions = condition == .shared ? "RGS" : "RG"
                let child = "<d:resourcetype/><d:getcontentlength>\(bytes.count)</d:getcontentlength><d:getetag>\(tag)</d:getetag><o:fileid>4</o:fileid><o:id>4fixture</o:id><o:permissions>\(permissions)</o:permissions>"
                func row(_ address: String, _ properties: String) -> String {
                    "<d:response><d:href>\(address)</d:href><d:propstat><d:prop>\(properties)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
                }
                let entries = path == file ? row(file, child) : row(root, parent) + (depth == "1" ? row(file, child) : "")
                let reply = #"<d:multistatus xmlns:d="DAV:" xmlns:o="http://owncloud.org/ns">"# + entries + "</d:multistatus>"
                return (207, Data(reply.utf8), nil, nil)
            default: throw WebDAVFailure.unexpectedReply
            }
        }
    }

    private actor DropboxCopyFixture {
        private let body: Data
        private let changeSource: Bool
        private let row: String
        private(set) var metadataReads = 0
        private(set) var downloads = 0

        init(body: Data, changeSource: Bool) throws {
            self.body = body
            self.changeSource = changeSource
            row = """
                {".tag":"file","id":"id:source","name":"Source.txt","path_lower":"/source.txt","size":\(body.count),
                 "rev":"0123456789abcdef","content_hash":"\(try DropboxContentHash.compute(body))"}
                """
        }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, String?) {
            let path = try #require(request.url?.path)
            let reply: String
            switch path {
            case DropboxEndpoint.token.rawValue:
                reply = #"{"access_token":"generated-dropbox-token","token_type":"bearer","expires_in":600,"scope":"account_info.read files.metadata.read files.content.read","account_id":"dbid:source"}"#
            case DropboxEndpoint.account.rawValue:
                reply = #"{"account_id":"dbid:source","disabled":false}"#
            case DropboxEndpoint.list.rawValue:
                reply = "{\"entries\":[\(row)],\"cursor\":\"end\",\"has_more\":false}"
            case DropboxEndpoint.metadata.rawValue:
                metadataReads += 1
                #expect(request.httpBody.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } == ["path": "id:source"])
                reply = changeSource && metadataReads == 3 ? row.replacingOccurrences(of: "0123456789abcdef", with: "1123456789abcdef") : row
            case DropboxEndpoint.download.rawValue:
                downloads += 1
                let argument = try #require(request.value(forHTTPHeaderField: "Dropbox-API-Arg"))
                #expect(try JSONDecoder().decode([String: String].self, from: Data(argument.utf8)) == ["path": "rev:0123456789abcdef"])
                #expect(body.count == limit)
                return (200, body, row.replacingOccurrences(of: "\".tag\":\"file\",", with: ""))
            default: throw DropboxFailure.unexpectedReply
            }
            #expect(request.url?.host == "api.dropboxapi.com")
            return (200, Data(reply.utf8), nil)
        }
    }

    private actor Script {
        struct Step: Sendable {
            let path: String
            let json: String
            let exactURL: String?
            let status: Int
            let headers: [String: String]
            let folderName: String?
            let consentScope: String?
            let uploadSessionFor: String?
            let payload: Data?
            let uploadLength: Int
            let uploadRange: String?
            let refreshToken: String?
            let renameName: String?
            let moveParent: String?
            let trashTag: String?
            let deletedItemLookup: Bool
            let restoresVersion: Bool
            let responseBody: Data?
            let createsEmptyText: Bool
            init(_ path: String, _ json: String, exactURL: String? = nil, status: Int = 200, headers: [String: String] = [:],
                 folderName: String? = nil, consentScope: String? = nil, uploadSessionFor: String? = nil, payload: Data? = nil,
                 uploadLength: Int = 24, uploadRange: String? = nil,
                 refreshToken: String? = nil, renameName: String? = nil, moveParent: String? = nil,
                 trashTag: String? = nil, deletedItemLookup: Bool = false, restoresVersion: Bool = false,
                 responseBody: Data? = nil, createsEmptyText: Bool = false) {
                self.path = path
                self.json = json
                self.exactURL = exactURL
                self.status = status
                self.headers = headers
                self.folderName = folderName
                self.consentScope = consentScope
                self.uploadSessionFor = uploadSessionFor
                self.payload = payload
                self.uploadLength = uploadLength
                self.uploadRange = uploadRange
                self.refreshToken = refreshToken
                self.renameName = renameName
                self.moveParent = moveParent
                self.trashTag = trashTag
                self.deletedItemLookup = deletedItemLookup
                self.restoresVersion = restoresVersion
                self.responseBody = responseBody
                self.createsEmptyText = createsEmptyText
            }
        }

        private var steps: [Step]
        var remaining: Int { steps.count }
        private(set) var folderWrites = 0
        private(set) var uploadedBodies = 0
        private(set) var renameWrites = 0
        private(set) var moveWrites = 0
        private(set) var trashWrites = 0
        private(set) var versionRestores = 0
        private(set) var emptyTextWrites = 0
        init(_ steps: [Step]) { self.steps = steps }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            guard !steps.isEmpty else {
                Issue.record("Unexpected OneDrive request")
                throw OneDriveFailure.changed
            }
            let step = steps.removeFirst()
            let token = step.path == OneDriveConsent.tokenEndpoint.path
            let content = ["/generated-content", "/earlier-content", "/thumbnail-content"].contains(step.path)
            #expect(request.url?.path == step.path)
            let query = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
            if step.deletedItemLookup {
                #expect(Set(query) == [URLQueryItem(name: "includeDeletedItems", value: "true"),
                     URLQueryItem(name: "$select", value: "id,name,deleted,parentReference,folder,remoteItem,package,root")])
                #expect(limit == 16 << 10)
            } else { #expect(!query.contains { $0.name == "includeDeletedItems" }) }
            if let bytes = step.payload {
                uploadedBodies += 1
                #expect(request.url?.absoluteString == (step.exactURL ?? OneDriveTests.uploadAddress))
                #expect(request.value(forHTTPHeaderField: "Content-Range") == (step.uploadRange ?? "bytes 0-\(bytes.count - 1)/\(bytes.count)"))
                #expect(request.value(forHTTPHeaderField: "Content-Length") == String(bytes.count))
                #expect(request.httpBody == bytes && request.value(forHTTPHeaderField: "Cookie") == nil)
            } else if content {
                #expect(request.url?.host == "generated.files.1drv.com")
                #expect(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
                #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
                if step.path == "/thumbnail-content" { #expect(limit == 2 << 20) }
            } else { #expect(request.url?.host == (token ? "login.microsoftonline.com" : "graph.microsoft.com")) }
            let posts = token || step.folderName != nil || step.uploadSessionFor != nil || step.restoresVersion
            let method = if posts { "POST" } else if step.payload != nil || step.createsEmptyText { "PUT" }
                else if step.renameName != nil || step.moveParent != nil { "PATCH" } else if step.trashTag != nil { "DELETE" } else { "GET" }
            #expect(request.httpMethod == method)
            #expect(request.value(forHTTPHeaderField: "Authorization") == (token || content || step.payload != nil ? nil : "Bearer generated-token"))
            if let name = step.folderName {
                folderWrites += 1
                let data = try #require(request.httpBody)
                let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                #expect(body.count == 3 && body["name"] as? String == name)
                #expect((body["folder"] as? [String: Any])?.isEmpty == true && body["@microsoft.graph.conflictBehavior"] as? String == "fail")
            } else if let name = step.uploadSessionFor {
                let data = try #require(request.httpBody)
                let raw = try #require(String(data: data, encoding: .utf8))
                let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                let item = try #require(body["item"] as? [String: Any])
                #expect(body.count == 1 && item["name"] as? String == name && item["fileSize"] == nil)
                #expect(item["@microsoft.graph.conflictBehavior"] as? String == "fail")
                let conflictRange = try #require(raw.range(of: "@microsoft.graph.conflictBehavior"))
                let nameRange = try #require(raw.range(of: "\"name\""))
                #expect(conflictRange.lowerBound < nameRange.lowerBound)
            } else if let name = step.renameName {
                renameWrites += 1
                let body = try #require(request.httpBody)
                let values = try #require(JSONSerialization.jsonObject(with: body) as? [String: String])
                #expect(values == ["name": name] && request.value(forHTTPHeaderField: "If-Match") == "\"item-one\"")
                #expect(request.url?.query == nil)
            } else if let parent = step.moveParent {
                moveWrites += 1
                let body = try #require(request.httpBody)
                let values = try #require(JSONSerialization.jsonObject(with: body) as? [String: [String: String]])
                #expect(values == ["parentReference": ["id": parent]] && request.value(forHTTPHeaderField: "If-Match") == "\"item-one\"")
                #expect(request.url?.query == nil)
            } else if let tag = step.trashTag {
                trashWrites += 1
                #expect(request.httpBody == nil && request.url?.query == nil)
                #expect(request.value(forHTTPHeaderField: "If-Match") == tag && request.value(forHTTPHeaderField: "Prefer") == nil)
            } else if step.restoresVersion {
                versionRestores += 1
                #expect(request.httpBody == nil && request.httpBodyStream == nil && request.url?.query == nil && limit == 0)
                #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
            } else if step.createsEmptyText {
                emptyTextWrites += 1
                #expect(request.httpBody == Data() && request.value(forHTTPHeaderField: "If-None-Match") == "*")
                #expect(query == [URLQueryItem(name: "@microsoft.graph.conflictBehavior", value: "fail")])
            } else if !token && step.payload == nil { #expect(request.httpBody == nil) }
            if let wanted = step.consentScope {
                let encoded = try #require(request.httpBody.map { String(decoding: $0, as: UTF8.self) })
                let fields = try #require(URLComponents(string: "https://generated.example/?" + encoded)?.queryItems)
                #expect(fields.first(where: { $0.name == "scope" })?.value == wanted)
                #expect(fields.first(where: { $0.name == "grant_type" })?.value == (step.refreshToken == nil ? "authorization_code" : "refresh_token"))
                #expect(fields.first(where: { $0.name == "refresh_token" })?.value == step.refreshToken)
                #expect(!fields.contains { $0.name == "client_secret" })
            }
            if let exactURL = step.exactURL { #expect(request.url?.absoluteString == exactURL) }
            let body = step.responseBody ?? Data(step.json.utf8)
            #expect(body.count <= limit)
            return (step.status, body, step.headers)
        }
    }
    #endif
}
